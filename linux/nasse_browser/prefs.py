"""Settings dialog: Server, Browser and Transfers tabs (sized to their content, no scrolling)."""
from __future__ import annotations

import socket
import time

from PySide6.QtCore import Qt, Signal
from PySide6.QtWidgets import (QButtonGroup, QCheckBox, QComboBox, QDialog, QFileDialog, QFormLayout,
                               QGroupBox, QHBoxLayout, QLabel, QLineEdit, QMessageBox, QPushButton, QRadioButton,
                               QSpinBox, QTabWidget, QVBoxLayout, QWidget)

from .connection import CONNECTED, CONNECTING, DISCONNECTED, FAILED, NOT_CONFIGURED, Connection
from .settings import VENDORS, ServerSettings, Settings, detect_player
from .util import DEFAULT_HIDE_PATTERNS, run_async
from .vpn import VPNError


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
        self._saved_password: str | None = None    # the stored server password, once read
        self.setWindowTitle("Settings — nasse-browser")
        tabs = QTabWidget()
        tabs.addTab(self._server_tab(), "Server")
        tabs.addTab(self._vpn_tab(), "VPN")
        tabs.addTab(self._browser_tab(), "Browser")
        tabs.addTab(self._transfers_tab(), "Transfers")
        # Below the tabs, so it's there whichever tab is open: status, Revert and Save.
        self.status = QLabel()
        self.status.setWordWrap(True)
        self.status.setTextInteractionFlags(Qt.TextSelectableByMouse)
        self.disconnect_button = QPushButton("Disconnect")
        self.disconnect_button.clicked.connect(self._disconnect_clicked)
        revert = QPushButton("Revert")
        self.save = QPushButton("Save")   # the app connects with the new settings by itself
        self.save.setDefault(True)
        self.save.setAutoDefault(True)
        row = QHBoxLayout()
        row.addWidget(self.status, 1)
        row.addWidget(self.disconnect_button)
        row.addWidget(revert)
        row.addWidget(self.save)
        revert.clicked.connect(self._revert)
        self.save.clicked.connect(self._save)
        for field in (self.nickname, self.username, self.password):   # (address fields: see _server_tab)
            field.textChanged.connect(self._preview)
        self.vendor.currentIndexChanged.connect(self._preview)
        self.self_signed.toggled.connect(self._preview)

        lay = QVBoxLayout(self)
        lay.addWidget(tabs)
        lay.addLayout(row)
        self._fit(tabs)
        conn.state_changed.connect(self._status)
        conn.health_changed.connect(self._status)
        conn.vpn.changed.connect(self._status)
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
        self.nickname.setPlaceholderText("optional, e.g. Home server")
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
        s.addWidget(_note("Turn on if your server uses HTTPS with its own certificate. "
                          "Only do this on a network you trust."))

        self.status = QLabel()
        self.status.setWordWrap(True)
        self.status.setTextInteractionFlags(Qt.TextSelectableByMouse)
        lay = QVBoxLayout(w)
        for box in (conn_box, login_box, sec_box):
            lay.addWidget(box)
        lay.addStretch()

        for field in (self.host, self.port, self.path):
            field.textChanged.connect(self._preview)
        self.scheme.currentIndexChanged.connect(self._preview)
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
        self._saved_password = None
        self.password.setPlaceholderText("loading…")
        run_async(self.conn.passwords.read, self._password_loaded)
        self._preview()

    def _password_loaded(self, pw: str) -> None:
        self._saved_password = pw
        if not self.password.text():
            self.password.setText(pw)
        self.password.setPlaceholderText("")

    def _server_changed(self) -> bool:
        if self._draft() != self.settings.server().normalized():
            return True
        return self._saved_password is not None and self.password.text() != self._saved_password

    def _revert(self) -> None:
        self._load_server()
        run_async(lambda: (self.conn.passwords.read_secret("vpn-password"),
                           self.conn.passwords.read_secret("vpn-key-password")),
                  lambda pw: (self.vpn_pass.setText(pw[0]), self.vpn_keypass.setText(pw[1])))
        self.vpn_user.setText(self.settings.get("vpn_username"))

    def _preview(self) -> None:
        d = self._draft()
        https = d.scheme == "https"
        self.port.setPlaceholderText("443 (Synology: 5006)" if https else "80 (Synology: 5005)")
        self.self_signed.setEnabled(https)
        self.preview.setText(f"Connects to {d.url}" if d.is_complete else "")
        if hasattr(self, "save"):
            # Changed server settings need an address; the other tabs can always be saved.
            self.save.setEnabled(d.is_complete or not self._server_changed())

    def _save(self) -> None:
        """Saves everything. Only a change to the server settings reconnects (the app does that by itself)."""
        self.settings.set("vpn_username", self.vpn_user.text().strip())
        secrets = (self.vpn_pass.text(), self.vpn_keypass.text())
        run_async(lambda: (self.conn.passwords.save_secret("vpn-password", secrets[0]),
                           self.conn.passwords.save_secret("vpn-key-password", secrets[1])))
        if self._server_changed():
            self.conn.save_and_connect(self._draft(), self.password.text())
            self.saved_and_connecting.emit()
        self.close()

    def _disconnect_clicked(self) -> None:
        c = self.conn
        if c.state == DISCONNECTED:
            c.connect()
            return
        n = c.active_transfers()
        if n and QMessageBox.question(
                self, "Disconnect", f"{n} transfer{' is' if n == 1 else 's are'} still running. "
                f"Disconnecting stops {'it' if n == 1 else 'them'}.",
                QMessageBox.StandardButton.Yes | QMessageBox.StandardButton.Cancel) != QMessageBox.StandardButton.Yes:
            return
        c.disconnect()

    def _status(self, *_) -> None:
        c, vpn = self.conn, self.conn.vpn
        st = c.state
        name = c.server.display_name
        self.disconnect_button.setText("Connect" if st == DISCONNECTED else "Disconnect")
        self.disconnect_button.setToolTip(
            "Connect to the server (and the VPN, if it's used)" if st == DISCONNECTED else
            "Disconnect the server and the VPN. nasse-browser stays disconnected until you connect again.")
        self.disconnect_button.setEnabled(st != NOT_CONFIGURED or vpn.is_up)
        if st == CONNECTED and not c.reachable:
            up = f" (the VPN{' to ' + vpn.server_name if vpn.server_name else ''} is up)" if vpn.is_up else ""
            self.status.setText(f"⚠ {name} isn't answering{up}. Reconnecting automatically…")
            self.status.setStyleSheet("color: #dc2626;")
        elif st == CONNECTED:
            via = f" via {vpn.server_name or 'the VPN'}" if vpn.is_up else ""
            self.status.setText(f"{'🔒' if vpn.is_up else '✔'} Connected to {name}{via}")
            self.status.setStyleSheet("color: #16a34a;")
        elif st == DISCONNECTED:
            self.status.setText("Disconnected")
            self.status.setStyleSheet("")
        elif st == CONNECTING:
            self.status.setText("Connecting…")
            self.status.setStyleSheet("")
        elif st == FAILED:
            self.status.setText("✖ " + self.conn.error)
            self.status.setStyleSheet("color: #dc2626;")
        else:
            self.status.setText("Not configured")
            self.status.setStyleSheet("")

    # ------------------------------------------------------------------ VPN

    def _vpn_tab(self) -> QWidget:
        w = QWidget()
        st, vpn = self.settings, self.conn.vpn

        box = QGroupBox("OpenVPN")
        a = QVBoxLayout(box)
        enabled = QCheckBox("Connect to a VPN before connecting to the server")
        enabled.setChecked(st.get("vpn_enabled"))
        enabled.toggled.connect(lambda on: (st.set("vpn_enabled", on), None if on else vpn.disconnect()))
        self.vpn_file = QLabel(st.get("vpn_config_name") or "None chosen")
        choose = QPushButton("Choose .ovpn…")
        row = QHBoxLayout()
        row.addWidget(QLabel("Config file"))
        row.addWidget(self.vpn_file, 1)
        row.addWidget(choose)
        self.vpn_remotes = _note("")
        mode = QComboBox()
        mode.addItem("Always", "always")
        mode.addItem("Only when the server can't be reached without it", "when_needed")
        mode.setCurrentIndex(max(0, mode.findData(st.get("vpn_mode"))))
        mode.currentIndexChanged.connect(lambda _: st.set("vpn_mode", mode.currentData()))
        mode_row = QHBoxLayout()
        mode_row.addWidget(QLabel("Connect the VPN"))
        mode_row.addWidget(mode, 1)
        quit_off = QCheckBox("Disconnect the VPN when quitting")
        quit_off.setChecked(st.get("vpn_disconnect_on_quit"))
        quit_off.toggled.connect(lambda on: st.set("vpn_disconnect_on_quit", on))
        a.addWidget(enabled)
        a.addLayout(row)
        a.addWidget(self.vpn_remotes)
        a.addLayout(mode_row)
        a.addWidget(quit_off)
        a.addWidget(_note("nasse-browser connects this VPN first, then the server. The VPN and the server each have "
                          "their own section in the connection status (click the status in the toolbar)."))

        self.vpn_login_box = QGroupBox("VPN login")
        g = QFormLayout(self.vpn_login_box)
        self.vpn_same_login = QCheckBox("Use the same username and password as the server login")
        self.vpn_same_login.setChecked(st.get("vpn_use_server_login"))
        self.vpn_same_login.toggled.connect(lambda on: (st.set("vpn_use_server_login", on), self._vpn_refresh()))
        g.addRow(self.vpn_same_login)
        self.vpn_user = QLineEdit(st.get("vpn_username"))
        self.vpn_pass = QLineEdit()
        self.vpn_pass.setEchoMode(QLineEdit.Password)
        self.vpn_keypass = QLineEdit()
        self.vpn_keypass.setEchoMode(QLineEdit.Password)
        g.addRow("Username", self.vpn_user)
        g.addRow("Password", self.vpn_pass)
        g.addRow("Key password", self.vpn_keypass)
        g.addRow("", _note("Kept in your keyring. openvpn asks for these while connecting; they're never written to a file."))
        self.vpn_user.editingFinished.connect(lambda: st.set("vpn_username", self.vpn_user.text().strip()))
        self.vpn_pass.editingFinished.connect(lambda: run_async(
            lambda v=self.vpn_pass.text(): self.conn.passwords.save_secret("vpn-password", v)))
        self.vpn_keypass.editingFinished.connect(lambda: run_async(
            lambda v=self.vpn_keypass.text(): self.conn.passwords.save_secret("vpn-key-password", v)))
        run_async(lambda: (self.conn.passwords.read_secret("vpn-password"),
                           self.conn.passwords.read_secret("vpn-key-password")),
                  lambda pw: (self.vpn_pass.setText(pw[0]), self.vpn_keypass.setText(pw[1])))

        helper = QGroupBox("VPN helper")
        h = QVBoxLayout(helper)
        self.vpn_helper_label = QLabel()
        self.vpn_helper_button = QPushButton()
        hr = QHBoxLayout()
        hr.addWidget(self.vpn_helper_label, 1)
        hr.addWidget(self.vpn_helper_button)
        h.addLayout(hr)
        h.addWidget(_note("Creating a VPN tunnel needs administrator rights. The one-time setup asks for your password "
                          "once (installing openvpn if needed), then installs a small helper owned by the system and "
                          "lets only your account start or stop the VPN without a password. Configs that would run "
                          "scripts or load plugins are refused."))

        status = QGroupBox("Status")
        sr = QHBoxLayout(status)
        self.vpn_state = QLabel()
        self.vpn_state.setWordWrap(True)
        self.vpn_state.setTextInteractionFlags(Qt.TextSelectableByMouse)
        self.vpn_connect = QPushButton("Test")
        self.vpn_connect.setToolTip("Connects the VPN (if it isn't already) and checks that the server answers through it")
        sr.addWidget(self.vpn_state, 1)
        sr.addWidget(self.vpn_connect)

        lay = QVBoxLayout(w)
        for b in (box, self.vpn_login_box, helper, status):
            lay.addWidget(b)
        lay.addStretch()

        choose.clicked.connect(self._choose_ovpn)
        self.vpn_helper_button.clicked.connect(self._helper_clicked)
        self.vpn_connect.clicked.connect(self._vpn_connect_clicked)
        vpn.changed.connect(self._vpn_refresh)
        self._vpn_refresh()
        vpn.check_helper()
        return w

    def _vpn_refresh(self) -> None:
        st, vpn = self.settings, self.conn.vpn
        self.vpn_file.setText(st.get("vpn_config_name") or "None chosen")
        remotes = st.get("vpn_remotes")
        self.vpn_remotes.setText(f"Server: {remotes}" if remotes else "")
        self.vpn_login_box.setVisible(st.get("vpn_needs_login") or st.get("vpn_needs_key_password"))
        needs_login = st.get("vpn_needs_login")
        own_login = needs_login and not st.get("vpn_use_server_login")
        form = self.vpn_login_box.layout()
        self.vpn_same_login.setVisible(needs_login)
        form.setRowVisible(self.vpn_user, own_login)
        form.setRowVisible(self.vpn_pass, own_login)
        form.setRowVisible(self.vpn_keypass, st.get("vpn_needs_key_password"))
        if vpn.helper_outdated:
            self.vpn_helper_label.setText("Set up, but an older version: update it to see openvpn's own error messages")
            self.vpn_helper_label.setStyleSheet("color: #d97706;")
            self.vpn_helper_button.setText("Update VPN Helper…")
        elif vpn.helper_installed:
            self.vpn_helper_label.setText("✔ Set up · " + vpn.helper_status.split("; ")[-1])
            self.vpn_helper_label.setStyleSheet("color: #16a34a;")
            self.vpn_helper_button.setText("Remove Helper…")
        else:
            self.vpn_helper_label.setText("Not set up")
            self.vpn_helper_label.setStyleSheet("color: #d97706;")
            self.vpn_helper_button.setText("Set Up VPN Helper…")
        self.vpn_state.setText(vpn.state_text())
        if not getattr(self, "_vpn_testing", False):
            self.vpn_connect.setEnabled(bool(st.get("vpn_config_name")) and vpn.helper_installed)

    def _choose_ovpn(self) -> None:
        path, _ = QFileDialog.getOpenFileName(self, "Choose your OpenVPN config", "",
                                              "OpenVPN configs (*.ovpn *.conf);;All files (*)")
        if not path:
            return
        try:
            p = self.conn.vpn.import_config(path, self._confirm_server_check)
            text = f"Imported. Server: {', '.join(p.remotes)}."
            if p.needs_credentials:
                text += " This VPN needs a username and password (below)."
            if p.removed:
                text += f" Removed (not used by nasse-browser): {'; '.join(p.removed)}."
            if p.missing_server_check and not p.suggested_server_name:
                text += (" This config doesn’t check the VPN server’s identity. Ask whoever runs the VPN for a "
                         "config with verify-x509-name or remote-cert-tls.")
            QMessageBox.information(self, "VPN config", text)
        except Exception as e:  # noqa: BLE001 - shown to the user
            QMessageBox.warning(self, "VPN config", str(e))
        self._vpn_refresh()

    def _confirm_server_check(self, name: str) -> bool:
        box = QMessageBox(QMessageBox.Question, "VPN config", f"Check that the VPN server is “{name}”?", parent=self)
        box.setInformativeText(
            "This config doesn’t check the server’s identity, so another server could pose as your VPN and get your "
            "login. nasse-browser can add a check for this name.\n\nIf the server’s certificate is for a different "
            "name, the VPN won’t connect. You can then choose the file again without the check.")
        add = box.addButton("Add Check", QMessageBox.AcceptRole)
        box.addButton("Don’t Add", QMessageBox.RejectRole)
        box.setDefaultButton(add)
        box.exec()
        return box.clickedButton() is add

    def _helper_clicked(self) -> None:
        vpn = self.conn.vpn
        self.vpn_helper_button.setEnabled(False)

        def done():
            self.vpn_helper_button.setEnabled(True)
            self._vpn_refresh()

        def failed(e):
            done()
            from .vpn import SetupNeedsTerminal
            if isinstance(e, SetupNeedsTerminal):
                self._offer_terminal_setup(e)
            elif str(e) != "Cancelled.":
                QMessageBox.warning(self, "VPN helper", str(e))

        if vpn.helper_installed and not vpn.helper_outdated:
            vpn.uninstall_helper(done, failed)
        else:
            vpn.install_helper(done, failed)     # set up, or update an older helper

    def _offer_terminal_setup(self, e) -> None:
        """pkexec didn't work: run the same setup in a terminal with sudo instead."""
        from PySide6.QtGui import QGuiApplication
        vpn = self.conn.vpn
        box = QMessageBox(QMessageBox.Warning, "VPN helper", str(e), parent=self)
        box.setInformativeText("You can run the same setup in a terminal instead; it asks for your password there "
                               "(sudo). Afterwards, come back and click “Check Again”.\n\n" + e.command)
        run_btn = box.addButton("Run in Terminal", QMessageBox.AcceptRole)
        copy_btn = box.addButton("Copy Command", QMessageBox.ActionRole)
        box.addButton(QMessageBox.Cancel)
        box.setDefaultButton(run_btn)
        box.exec()
        clicked = box.clickedButton()
        if clicked is copy_btn:
            QGuiApplication.clipboard().setText(e.command)
        elif clicked is run_btn and not vpn.open_terminal(e.command):
            QGuiApplication.clipboard().setText(e.command)
            QMessageBox.information(self, "VPN helper", "No terminal program was found. The command is on the "
                                    "clipboard: paste it into a terminal, then click “Check Again”.")
        if clicked in (run_btn, copy_btn):
            self.vpn_helper_button.setText("Check Again")
            self.vpn_helper_button.clicked.disconnect()
            self.vpn_helper_button.clicked.connect(self._check_again)

    def _check_again(self) -> None:
        self.vpn_helper_button.clicked.disconnect()
        self.vpn_helper_button.clicked.connect(self._helper_clicked)
        self.conn.vpn.check_helper(self._vpn_refresh)

    def _vpn_connect_clicked(self) -> None:
        """Test: connects the VPN if it isn't up, then checks that the server answers through it.
        Afterwards the VPN stays as the app wants it: a test connection is closed again if the VPN
        is turned off."""
        vpn, server = self.conn.vpn, self.conn.server
        self.settings.set("vpn_username", self.vpn_user.text().strip())
        self.conn.passwords.save_secret("vpn-password", self.vpn_pass.text())
        self.conn.passwords.save_secret("vpn-key-password", self.vpn_keypass.text())
        host = server.host
        port = int(server.port) if server.port.isdigit() else (443 if server.scheme == "https" else 80)
        was_up = vpn.is_up
        self._vpn_testing = True
        self.vpn_connect.setEnabled(False)
        self.vpn_connect.setText("Testing…")

        def work():
            if not vpn.is_up:
                vpn.ensure_connected_blocking(host, port, force=True)
            if not vpn.is_up:
                raise VPNError(f"The VPN didn't connect: {vpn.state_text()}")
            address = f" (VPN address {vpn.local_ip})" if vpn.local_ip else ""
            if not host:
                return True, f"✔ The VPN works{address}. Enter the server address (Server tab) to test reaching it."
            t0 = time.monotonic()
            try:
                socket.create_connection((host, port), timeout=6).close()
            except OSError:
                return False, f"The VPN connected{address}, but the server {host} doesn't answer on port {port} through it."
            ms = int((time.monotonic() - t0) * 1000)
            return True, f"✔ The VPN works{address}, and the server {host} answers on port {port} ({ms} ms)."

        def finish():
            if not was_up and not vpn.enabled and vpn.is_up:
                vpn.disconnect()        # only a test: the VPN is turned off
            self._vpn_testing = False
            self.vpn_connect.setText("Test")
            self._vpn_refresh()

        def done(result):
            finish()
            ok, text = result
            (QMessageBox.information if ok else QMessageBox.warning)(self, "VPN test", text)

        def failed(e):
            finish()
            QMessageBox.warning(self, "VPN test", str(e))

        run_async(work, done, failed)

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
        a.addWidget(_note("Files on the server can’t be deleted, renamed, moved, copied or replaced, and folders can’t be "
                          "created. You can still upload new files, after confirming each upload. Downloading, "
                          "streaming and browsing are not affected."))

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
                          "gets a downloaded copy; changes made there are not sent back to the server. "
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
        d.addWidget(_note("Quick search: the search field in the toolbar filters the opened folders by name. Start "
                          "typing in the file list (or press Ctrl+F) to jump to it; press Enter to Deep Search the whole "
                          "server. When it's off, the field is hidden and typing jumps to the first matching name instead."))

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
