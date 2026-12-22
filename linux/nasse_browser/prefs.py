"""Settings dialog: Server, Browser and Transfers tabs (sized to their content, no scrolling)."""
from __future__ import annotations

from PySide6.QtCore import Qt, Signal
from PySide6.QtWidgets import (QButtonGroup, QCheckBox, QComboBox, QDialog, QFileDialog, QFormLayout,
                               QGroupBox, QHBoxLayout, QLabel, QLineEdit, QPushButton, QRadioButton,
                               QSpinBox, QTabWidget, QVBoxLayout, QWidget)

from .connection import CONNECTED, CONNECTING, FAILED, Connection
from .settings import VENDORS, ServerSettings, Settings, detect_player
from .util import DEFAULT_HIDE_PATTERNS, run_async


def _note(text: str) -> QLabel:
    lbl = QLabel(text)
    lbl.setWordWrap(True)
    f = lbl.font()
    f.setPointSizeF(max(7.5, f.pointSizeF() - 1))
    lbl.setFont(f)
    lbl.setStyleSheet("color: palette(placeholder-text);")
    return lbl


class SettingsDialog(QDialog):
    saved_and_connecting = Signal()

    def __init__(self, conn: Connection, settings: Settings, parent=None) -> None:
        super().__init__(parent)
        self.conn, self.settings = conn, settings
        self.setWindowTitle("Settings — nasse-browser")
        tabs = QTabWidget()
        tabs.addTab(self._server_tab(), "Server")
        tabs.addTab(self._browser_tab(), "Browser")
        tabs.addTab(self._transfers_tab(), "Transfers")
        lay = QVBoxLayout(self)
        lay.addWidget(tabs)
        self._fit(tabs)
        conn.state_changed.connect(self._status)
        self._load_server()
        self._status()

    WIDTH = 600

    def _fit(self, tabs: QTabWidget) -> None:
        """Wrapped notes need their height worked out at the real width, or Qt cuts them off.
        Every tab gets the height it needs, so nothing scrolls or clips."""
        tabs.setMinimumWidth(self.WIDTH)
        page_width = self.WIDTH - 24
        tallest = 0
        for i in range(tabs.count()):
            page = tabs.widget(i)
            lay = page.layout()
            lay.activate()
            h = lay.totalHeightForWidth(page_width) if lay.hasHeightForWidth() else lay.totalSizeHint().height()
            page.setMinimumHeight(h)
            tallest = max(tallest, h)
        self.setMinimumSize(self.WIDTH + 24, tallest + 80)
        self.adjustSize()

    # ------------------------------------------------------------------ Server

    def _server_tab(self) -> QWidget:
        w = QWidget()
        self.nickname = QLineEdit()
        self.nickname.setPlaceholderText("optional, e.g. Home NAS")
        self.scheme = QComboBox()
        self.scheme.addItems(["HTTP", "HTTPS"])
        self.host = QLineEdit()
        self.host.setPlaceholderText("192.168.1.20 or nas.local")
        self.port = QLineEdit()
        self.path = QLineEdit()
        self.path.setPlaceholderText("optional, e.g. /webdav")
        self.vendor = QComboBox()
        for key, label in VENDORS:
            self.vendor.addItem(label, key)
        self.username = QLineEdit()
        self.username.setPlaceholderText("optional")
        self.password = QLineEdit()
        self.password.setEchoMode(QLineEdit.Password)
        self.self_signed = QCheckBox("Allow self-signed certificates")
        self.preview = _note("")

        conn_box = QGroupBox("Connection")
        f = QFormLayout(conn_box)
        f.addRow("Nickname", self.nickname)
        f.addRow("Protocol", self.scheme)
        f.addRow("Server address", self.host)
        f.addRow("Port", self.port)
        f.addRow("WebDAV path", self.path)
        f.addRow("Server type", self.vendor)
        f.addRow("", self.preview)

        login_box = QGroupBox("Login")
        g = QFormLayout(login_box)
        g.addRow("Username", self.username)
        g.addRow("Password", self.password)
        g.addRow("", _note(self.conn.passwords.description()))

        sec_box = QGroupBox("Security")
        s = QVBoxLayout(sec_box)
        s.addWidget(self.self_signed)
        s.addWidget(_note("Turn on if your NAS uses HTTPS with its own certificate. "
                          "Only do this on a network you trust."))

        self.status = QLabel()
        self.status.setWordWrap(True)
        self.status.setTextInteractionFlags(Qt.TextSelectableByMouse)
        revert = QPushButton("Revert")
        self.save = QPushButton("Save && Connect")
        self.save.setDefault(True)
        row = QHBoxLayout()
        row.addWidget(self.status, 1)
        row.addWidget(revert)
        row.addWidget(self.save)

        lay = QVBoxLayout(w)
        for box in (conn_box, login_box, sec_box):
            lay.addWidget(box)
        lay.addLayout(row)

        for field in (self.host, self.port, self.path):
            field.textChanged.connect(self._preview)
        self.scheme.currentIndexChanged.connect(self._preview)
        revert.clicked.connect(self._load_server)
        self.save.clicked.connect(self._save)
        return w

    def _draft(self) -> ServerSettings:
        return ServerSettings(
            nickname=self.nickname.text(), scheme=self.scheme.currentText().lower(), host=self.host.text(),
            port=self.port.text(), path=self.path.text(), username=self.username.text(),
            vendor=self.vendor.currentData(), allow_self_signed=self.self_signed.isChecked()).normalized()

    def _load_server(self) -> None:
        s = self.settings.server()
        self.nickname.setText(s.nickname)
        self.scheme.setCurrentIndex(1 if s.scheme == "https" else 0)
        self.host.setText(s.host)
        self.port.setText(s.port)
        self.path.setText(s.path)
        self.username.setText(s.username)
        idx = self.vendor.findData(s.vendor)
        self.vendor.setCurrentIndex(max(0, idx))
        self.self_signed.setChecked(s.allow_self_signed)
        self.password.setText("")
        self.password.setPlaceholderText("loading…")
        run_async(self.conn.passwords.read, self._password_loaded)
        self._preview()

    def _password_loaded(self, pw: str) -> None:
        if not self.password.text():
            self.password.setText(pw)
        self.password.setPlaceholderText("")

    def _preview(self) -> None:
        d = self._draft()
        https = d.scheme == "https"
        self.port.setPlaceholderText("443 (Synology: 5006)" if https else "80 (Synology: 5005)")
        self.self_signed.setEnabled(https)
        self.preview.setText(f"Connects to {d.url}" if d.is_complete else "")
        self.save.setEnabled(d.is_complete)

    def _save(self) -> None:
        self.conn.save_and_connect(self._draft(), self.password.text())
        self.saved_and_connecting.emit()
        self.close()

    def _status(self, *_) -> None:
        st = self.conn.state
        if st == CONNECTED:
            self.status.setText(f"✔ Connected to {self.conn.server.display_name}")
            self.status.setStyleSheet("color: #16a34a;")
        elif st == CONNECTING:
            self.status.setText("Connecting…")
            self.status.setStyleSheet("")
        elif st == FAILED:
            self.status.setText("✖ " + self.conn.error)
            self.status.setStyleSheet("color: #dc2626;")
        else:
            self.status.setText("Not configured")
            self.status.setStyleSheet("")

    # ------------------------------------------------------------------ Browser

    def _browser_tab(self) -> QWidget:
        w = QWidget()
        st = self.settings

        safety = QGroupBox("Safety")
        a = QVBoxLayout(safety)
        read_only = QCheckBox("Read-only mode")
        read_only.setChecked(st.get("read_only"))
        read_only.toggled.connect(lambda on: st.set("read_only", on))
        a.addWidget(read_only)
        a.addWidget(_note("Separately confirm every write to the server: uploads, moves and copies, renames, "
                          "new folders and deletions. Downloading, streaming and browsing are not affected."))

        opening = QGroupBox("Opening files")
        b = QVBoxLayout(opening)
        self.player_radio = QRadioButton("Stream to a media player")
        default_radio = QRadioButton("Use the system default app (downloads the file first)")
        group = QButtonGroup(w)
        group.addButton(self.player_radio)
        group.addButton(default_radio)
        (default_radio if st.get("open_mode") == "default" else self.player_radio).setChecked(True)
        detected = detect_player()
        self.player_cmd = QLineEdit(st.get("player_command"))
        self.player_cmd.setPlaceholderText(" ".join(detected) if detected else "e.g. vlc, mpv, celluloid")
        choose = QPushButton("Choose…")
        cmd_row = QHBoxLayout()
        cmd_row.addSpacing(22)
        cmd_row.addWidget(QLabel("Player command"))
        cmd_row.addWidget(self.player_cmd, 1)
        cmd_row.addWidget(choose)
        b.addWidget(self.player_radio)
        b.addLayout(cmd_row)
        b.addWidget(default_radio)
        b.addWidget(_note("A player gets a stream URL, so videos play and seek without downloading first "
                          "(VLC, mpv, Celluloid, …). Leave the command empty to detect one. The system default app "
                          "gets a downloaded copy; changes made there are not sent back to the NAS. "
                          "“Open with Default App” is always in the right-click menu."))
        self.player_radio.toggled.connect(lambda on: st.set("open_mode", "player" if on else "default"))
        self.player_cmd.editingFinished.connect(lambda: st.set("player_command", self.player_cmd.text().strip()))
        choose.clicked.connect(self._choose_player)

        hidden = QGroupBox("Hidden items")
        c = QVBoxLayout(hidden)
        hide = QCheckBox("Hide files and folders matching:")
        hide.setChecked(st.get("hide_enabled"))
        patterns = QLineEdit(st.get("hide_patterns"))
        patterns.setPlaceholderText(DEFAULT_HIDE_PATTERNS)
        patterns.setEnabled(hide.isChecked())
        hide.toggled.connect(lambda on: (st.set("hide_enabled", on), patterns.setEnabled(on)))
        patterns.textChanged.connect(lambda t: st.set("hide_patterns", t))
        c.addWidget(hide)
        c.addWidget(patterns)
        c.addWidget(_note("Comma-separated patterns: * matches any text, ? one character. The default “.*, #*” hides "
                          "names that start with a dot or a hashtag, such as .DS_Store or #recycle. Add “@*” to hide "
                          "Synology’s @eaDir folders. Hidden items still move, upload and download with their folders."))

        search = QGroupBox("Search")
        d = QVBoxLayout(search)
        quick = QCheckBox("Enable quick search")
        quick.setChecked(st.get("quick_search"))
        quick.toggled.connect(lambda on: st.set("quick_search", on))
        d.addWidget(quick)
        d.addWidget(_note("Quick search: start typing in the file list (or press Ctrl+F) to filter the opened folders "
                          "by name; press Enter to Deep Search the whole NAS. When it's off, typing jumps to the first "
                          "matching name instead."))

        lay = QVBoxLayout(w)
        for box in (safety, opening, hidden, search):
            lay.addWidget(box)
        lay.addStretch()
        return w

    def _choose_player(self) -> None:
        path, _ = QFileDialog.getOpenFileName(self, "Choose a media player", "/usr/bin")
        if path:
            self.player_cmd.setText(path)
            self.settings.set("player_command", path)
            self.player_radio.setChecked(True)

    # ------------------------------------------------------------------ Transfers

    def _transfers_tab(self) -> QWidget:
        w = QWidget()
        st = self.settings

        downloads = QGroupBox("Downloads")
        a = QHBoxLayout(downloads)
        folder = QLabel(str(st.download_folder()))
        folder.setTextInteractionFlags(Qt.TextSelectableByMouse)
        choose = QPushButton("Choose…")
        a.addWidget(QLabel("Save downloads to"))
        a.addWidget(folder, 1)
        a.addWidget(choose)

        def pick():
            path = QFileDialog.getExistingDirectory(self, "Download folder", str(st.download_folder()))
            if path:
                st.set("download_folder", path)
                folder.setText(path)

        choose.clicked.connect(pick)

        transfers = QGroupBox("Transfers")
        f = QFormLayout(transfers)
        parallel = QSpinBox()
        parallel.setRange(1, 16)
        parallel.setValue(st.get("transfers"))
        parallel.valueChanged.connect(self._parallel)
        auto_show = QCheckBox("Show the Transfers window when a transfer starts")
        auto_show.setChecked(st.get("auto_show_transfers"))
        auto_show.toggled.connect(lambda on: st.set("auto_show_transfers", on))
        hide_moves = QCheckBox("Hide move and rename operations")
        hide_moves.setChecked(st.get("hide_moves"))
        hide_moves.toggled.connect(lambda on: st.set("hide_moves", on))
        f.addRow("Parallel file transfers", parallel)
        drag_out = QCheckBox("Dragging items out of the window downloads them to the download folder")
        drag_out.setChecked(st.get("drag_out_downloads"))
        drag_out.toggled.connect(lambda on: st.set("drag_out_downloads", on))
        f.addRow("", auto_show)
        f.addRow("", hide_moves)
        f.addRow("", drag_out)

        lay = QVBoxLayout(w)
        lay.addWidget(downloads)
        lay.addWidget(transfers)
        lay.addStretch()
        return w

    def _parallel(self, n: int) -> None:
        self.settings.set("transfers", n)
        client = self.conn.client
        if client is not None:
            run_async(lambda: client.call("options/set", {"main": {"Transfers": n}}, quiet=True))
