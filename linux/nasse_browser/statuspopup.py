"""What opens from the connection status in the toolbar: the VPN, the server and Synology Drive."""
from __future__ import annotations

import time

from PySide6.QtCore import QPoint, Qt, QTimer, Signal
from PySide6.QtWidgets import QFrame, QGridLayout, QHBoxLayout, QLabel, QPushButton, QVBoxLayout, QWidget

from . import sharing as drive
from .connection import CONNECTED, CONNECTING, DISCONNECTED, FAILED, NOT_CONFIGURED, Connection
from .transfers import TransferManager
from .util import fmt_bytes, fmt_bytes_fixed, fmt_speed_fixed
from .vpn import CONNECTED as VPN_CONNECTED, CONNECTING as VPN_CONNECTING, NOT_NEEDED, OFF, RECONNECTING

GREEN, YELLOW, ORANGE, RED, GRAY = "#16a34a", "#eab308", "#d97706", "#dc2626", "#9ca3af"


def _ago(when: float | None) -> str:
    if not when:
        return "—"
    s = max(0, int(time.time() - when))
    if s < 60:
        return "now" if s == 0 else f"{s} second{'' if s == 1 else 's'} ago"
    n, unit = (s // 60, "minute") if s < 3600 else (s // 3600, "hour") if s < 86400 else (s // 86400, "day")
    return f"{n} {unit}{'' if n == 1 else 's'} ago"


class StatusPopup(QFrame):
    show_settings = Signal()
    WIDTH, LABELS = 390, 104        # the labels' column is as wide in every section, so the values line up

    def __init__(self, conn: Connection, tm: TransferManager, sharing: drive.SynologySharing, parent: QWidget) -> None:
        super().__init__(parent, Qt.Popup)
        self.setFrameShape(QFrame.StyledPanel)
        self.conn, self.tm, self.sharing = conn, tm, sharing
        self.setFixedWidth(self.WIDTH)
        self.body: QWidget | None = None
        self.outer = QVBoxLayout(self)
        self.outer.setContentsMargins(14, 14, 14, 12)
        self._shown: tuple = ()
        self._timer = QTimer(self)
        self._timer.setInterval(1000)
        self._timer.timeout.connect(self._fill)

    def open_below(self, w: QWidget) -> None:
        self.sharing.refresh_shared()       # asks now, so the status is current
        self.conn.refresh_storage()
        self._fill()
        self.move(w.mapToGlobal(QPoint(0, w.height() + 4)))
        self.show()
        self._timer.start()

    def hideEvent(self, e) -> None:
        self._timer.stop()
        super().hideEvent(e)

    # ---------------------------------------------------------------- content

    @property
    def _unreachable(self) -> bool:
        return self.conn.is_connected and (not self.conn.reachable or self.tm.waiting_for_connection)

    def sections(self) -> list[tuple[str, str, list]]:
        """(title, color, [(label, text)]) for each; a text that is a web address becomes a link."""
        c, vpn = self.conn, self.conn.vpn
        out = []
        if vpn.enabled or vpn.state != OFF:
            color = {VPN_CONNECTED: GREEN, OFF: GRAY, NOT_NEEDED: GRAY, VPN_CONNECTING: YELLOW, RECONNECTING: YELLOW}
            rows = [("Config", c.settings.get("vpn_config_name") or "—"), ("VPN address", vpn.local_ip or "—"),
                    ("VPN server", vpn.server or c.settings.get("vpn_remotes") or "—")]
            if vpn.is_up:
                rows += [("Traffic", f"↓ {fmt_bytes_fixed(vpn.bytes_in)}   ↑ {fmt_bytes_fixed(vpn.bytes_out)}"),
                         ("Connected", _ago(vpn.connected_since))]
            out.append((f"VPN: {vpn.state_text()}", color.get(vpn.state, RED), rows))

        text, color = {CONNECTED: ("Connected", GREEN), CONNECTING: ("Connecting…", YELLOW), FAILED: ("Not connected", RED),
                       NOT_CONFIGURED: ("No server configured", GRAY), DISCONNECTED: ("Disconnected", GRAY)}[c.state]
        if self._unreachable:
            text, color = "Server not responding (offline)", RED
        rows = [("Server", c.server.url if c.server.is_complete else "—"), ("User", c.server.username or "—")]
        if c.storage:
            rows.append(("Quota", f"{fmt_bytes(c.storage.used)} / {fmt_bytes(c.storage.total)} used"))
        if self.tm.transferring_data:
            rows.append(("Speed", f"↓ {fmt_speed_fixed(self.tm.download_speed)}   ↑ {fmt_speed_fixed(self.tm.upload_speed)}"))
        rows += [("Response time", "slow (busy with transfers)" if c.busy else
                  f"{c.latency_ms} ms" if c.latency_ms is not None else "—"),
                 ("Last checked", _ago(c.last_check)), ("rclone", c.daemon.version or "—")]
        if c.state == FAILED:
            rows.append(("Error", c.error))
        out.append((f"Server: {text}", color, rows))

        s = self.sharing
        if c.server.is_complete and s.enabled and s.status != drive.NOT_SYNOLOGY:      # not for other servers
            text, color = self._drive_state()
            rows = [("DSM", s.lan_url or "—")]
            if s.public_address:
                rows.append(("Public address", s.public_address))
            rows += [("User", s.username or "—"),
                     ("Login", "Logged in" if s.is_logged_in else "Waiting for a 2-factor code"
                      if s.two_factor == drive.CODE_NEEDED else "Refused" if s.login_refused
                      else "Logging in…" if text == "Logging in…" else "Not logged in"),
                     ("2-factor login", {drive.NOT_NEEDED: "Not used", drive.CODE_NEEDED: "Code needed",
                                         drive.REMEMBERED: "This computer is remembered",
                                         drive.ACCEPTED: "Code accepted, asked again next time"}.get(s.two_factor, "—"))]
            if s.is_logged_in:
                n = len(s.shared_items)
                rows.append(("Shared", f"{n} item{'' if n == 1 else 's'}, {sum(s.shared_items.values())} with a public link"))
            if s.problem:
                rows.append(("Error", s.problem))
            out.append((f"Synology Drive: {text}", color, rows))
        return out

    def _drive_state(self) -> tuple[str, str]:
        c, s = self.conn, self.sharing
        if self._unreachable:
            return "Not responding (offline)", RED
        if not c.is_connected:
            return ("Connecting…", YELLOW) if c.state == CONNECTING else ("Not connected", GRAY)
        if s.status in (drive.UNKNOWN, drive.CHECKING):
            return "Connecting…", YELLOW
        if s.status == drive.UNREACHABLE:
            return "DSM isn’t answering", RED
        if not s.has_drive:
            return "Not installed or running", ORANGE
        if s.problem:
            return "Not connected", ORANGE
        if s.not_answering:
            return "DSM isn’t answering", RED
        return ("Connected", GREEN) if s.is_logged_in else ("Logging in…", YELLOW)

    def _fill(self) -> None:
        sections = self.sections()
        now = (tuple((t, c, tuple(r)) for t, c, r in sections), self.conn.state, self.conn.vpn.state)
        if now == self._shown:
            return
        self._shown = now
        body = QWidget()
        lay = QVBoxLayout(body)
        lay.setContentsMargins(0, 0, 0, 0)
        lay.setSpacing(8)
        for i, (title, color, rows) in enumerate(sections):
            if i:
                line = QFrame()
                line.setFrameShape(QFrame.HLine)
                line.setFrameShadow(QFrame.Sunken)
                lay.addWidget(line)
            head = QLabel(f'<span style="color:{color}">●</span>&nbsp; <b>{_escape(title)}</b>')
            head.setWordWrap(True)
            lay.addWidget(head)
            grid = QGridLayout()
            grid.setHorizontalSpacing(12)
            grid.setVerticalSpacing(4)
            grid.setColumnMinimumWidth(0, self.LABELS)
            grid.setColumnStretch(1, 1)
            for r, (label, value) in enumerate(rows):
                k, v = QLabel(label), QLabel(value)
                k.setStyleSheet("color: palette(placeholder-text);")
                v.setWordWrap(True)
                if label == "Public address":
                    v.setText(f'<a href="{_escape(value)}">{_escape(value)}</a>')
                    v.setOpenExternalLinks(True)
                    v.setToolTip("Open Synology Drive’s public address in your web browser")
                else:
                    v.setTextFormat(Qt.PlainText)
                    v.setTextInteractionFlags(Qt.TextSelectableByMouse)
                grid.addWidget(k, r, 0, Qt.AlignRight | Qt.AlignTop)
                grid.addWidget(v, r, 1)
            lay.addLayout(grid)
        buttons = QHBoxLayout()
        vpn = self.conn.vpn
        if vpn.is_up:
            buttons.addWidget(self._button("Disconnect VPN", vpn.disconnect_vpn))
        elif vpn.enabled:
            buttons.addWidget(self._button("Connect VPN", self.conn.connect_server))
        buttons.addStretch()
        buttons.addWidget(self._button("Settings…", self.show_settings.emit))
        lay.addLayout(buttons)
        if self.body is not None:
            self.body.hide()
            self.outer.removeWidget(self.body)
            self.body.deleteLater()
        self.body = body
        self.outer.addWidget(body)
        body.show()
        self.outer.activate()
        # (Wrapped texts need their height worked out at the real width.)
        self.setFixedHeight(self.outer.totalHeightForWidth(self.WIDTH))

    def _button(self, text: str, action) -> QPushButton:
        b = QPushButton(text)
        b.clicked.connect(lambda: (self.hide(), action()))
        return b


def _escape(s: str) -> str:
    import html
    return html.escape(s)
