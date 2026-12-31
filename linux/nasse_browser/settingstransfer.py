""""Export Settings…" and "Import Settings…", and the question at the first start."""
from __future__ import annotations

import tempfile
import time
from pathlib import Path

from PySide6.QtCore import QObject, QTimer, Signal
from PySide6.QtWidgets import (QCheckBox, QDialog, QDialogButtonBox, QFileDialog, QFrame, QLabel, QLineEdit, QMessageBox,
                               QVBoxLayout)

from . import applog
from .connection import Connection
from .settings import ServerSettings, Settings
from .settingsfile import (APP, HIDDEN_FOLDERS, PARTS, SERVER, SYNOLOGY_DRIVE, VPN, Secrets, SettingsFile,
                           SettingsFileError, current_secrets, current_vpn_config)
from .sharing import SynologySharing
from .util import fmt_count, run_thread, tilde
from .vpn_helper import is_self_contained, prepare, without_login

SECRETS = ("vpn-password", "vpn-key-password", "dsm-password", "dsm-device")


class ExportDialog(QDialog):
    """What to include. What is sensitive (the VPN and the logins) has to be ticked."""
    TEXTS = {SERVER: "Server settings", HIDDEN_FOLDERS: "Hidden folders", SYNOLOGY_DRIVE: "Synology Drive settings",
             APP: "App settings (browser, search, transfers)"}

    def __init__(self, has_vpn_config: bool, parent=None) -> None:
        super().__init__(parent)
        self.setWindowTitle("Export Settings")
        box = QVBoxLayout(self)
        box.addWidget(QLabel("Include:"))
        self.checks = {}
        for part, text in self.TEXTS.items():
            self.checks[part] = QCheckBox(text)
            self.checks[part].setChecked(True)
            box.addWidget(self.checks[part])
        line = QFrame()
        line.setFrameShape(QFrame.HLine)
        box.addWidget(line)
        box.addWidget(QLabel("Include sensitive information:"))
        self.checks[VPN] = QCheckBox("VPN settings and keyfile (.ovpn)" if has_vpn_config else "VPN settings")
        self.logins = QCheckBox("Usernames and passwords")
        note = QLabel("Encrypted with a password that you choose next. Usernames and passwords are saved for the server, "
                      "Synology Drive and VPN, if those are ticked.")
        note.setWordWrap(True)
        note.setStyleSheet("color: palette(placeholder-text);")
        note.setMinimumWidth(380)
        self.buttons = QDialogButtonBox(QDialogButtonBox.Cancel)
        self.next = self.buttons.addButton("Export…", QDialogButtonBox.AcceptRole)
        self.buttons.accepted.connect(self.accept)
        self.buttons.rejected.connect(self.reject)
        for w in (self.checks[VPN], self.logins, note, self.buttons):
            box.addWidget(w)
        for c in self.checks.values():
            c.toggled.connect(self._update)

    def _update(self) -> None:
        self.next.setEnabled(bool(self.parts))
        self.logins.setEnabled(bool(self.parts & {SERVER, VPN, SYNOLOGY_DRIVE}))    # the logins go with these

    @property
    def parts(self) -> set[str]:
        return {part for part, c in self.checks.items() if c.isChecked()}

    @property
    def includes_logins(self) -> bool:
        return self.logins.isEnabled() and self.logins.isChecked()


class PasswordDialog(QDialog):
    def __init__(self, title: str, text: str, fields: list[str], button: str, other: str = "", parent=None) -> None:
        super().__init__(parent)
        self.setWindowTitle(title)
        box = QVBoxLayout(self)
        label = QLabel(text)
        label.setWordWrap(True)
        label.setMinimumWidth(380)
        box.addWidget(label)
        self.fields = []
        for placeholder in fields:
            f = QLineEdit()
            f.setEchoMode(QLineEdit.Password)
            f.setPlaceholderText(placeholder)
            box.addWidget(f)
            self.fields.append(f)
        buttons = QDialogButtonBox(QDialogButtonBox.Cancel)
        buttons.addButton(button, QDialogButtonBox.AcceptRole).setDefault(True)
        self.other_chosen = False
        if other:
            buttons.addButton(other, QDialogButtonBox.ActionRole).clicked.connect(self._other)
        buttons.accepted.connect(self.accept)
        buttons.rejected.connect(self.reject)
        box.addWidget(buttons)

    def _other(self) -> None:
        self.other_chosen = True
        self.accept()

    @property
    def typed(self) -> list[str]:
        return [f.text() for f in self.fields]


class Plan:
    """A checked file, and what importing it means here. Making one changes nothing (but blocks while the
    keyring is unlocked)."""

    def __init__(self, file: SettingsFile, secrets: Secrets | None, settings: Settings, passwords, connected: bool) -> None:
        self.file, self.values = file, file.values()
        self.logins = secrets.logins if secrets else {}
        plain = file.plain_vpn or ("", "")
        self.vpn_config = without_login(secrets.vpn_config) if secrets and secrets.vpn_config else plain[1]
        self.vpn_name = Path((secrets.vpn_name if secrets else "") or plain[0]).name or "imported.ovpn"
        self.vpn_changes = False
        if self.vpn_config:
            if not is_self_contained(self.vpn_config):
                raise SettingsFileError("The VPN config in this file refers to other files, so it can’t be imported.")
            text = self._prepared(self.vpn_config)
            try:
                self.vpn_changes = self._prepared(without_login(current_vpn_config())) != text
            except Exception:  # noqa: BLE001 - there is none, or it can't be used
                self.vpn_changes = True

        old = settings.server()
        new = file.server or old
        same_server = (old.scheme, old.host, old.port) == (new.scheme, new.host, new.port) and \
            (old.allow_self_signed or not new.allow_self_signed)
        same_dsm = self.values.get("lan_address", settings.get("lan_address")) == settings.get("lan_address")
        elsewhere = not (same_server and same_dsm and not self.vpn_changes)
        # The file sends the saved logins somewhere else than where they were entered for.
        self.forgets_logins = elsewhere and bool(
            old.username or settings.get("vpn_username") or settings.get("dsm_username") or passwords.read()
            or any(passwords.read_secret(s) for s in SECRETS[:3]))
        kept = ServerSettings(**{**new.__dict__, "username": "" if self.forgets_logins else old.username})
        # What is connected now has to be connected again.
        self.reconnects = bool(
            kept != old or self.vpn_changes or self.forgets_logins or self.logins or not connected
            or any(self.values.get(k, settings.get(k)) != settings.get(k) for k in ("vpn_enabled", "vpn_mode")))

    @staticmethod
    def _prepared(text: str) -> str:
        with tempfile.TemporaryDirectory() as empty:
            return prepare(text, empty).text.strip()


class SettingsTransfer(QObject):
    imported = Signal()             # an open Settings window shows the old ones

    def __init__(self, conn: Connection, settings: Settings, sharing: SynologySharing, parent_window, open_settings) -> None:
        super().__init__()
        self.conn, self.settings, self.sharing = conn, settings, sharing
        self.window, self.open_settings = parent_window, open_settings
        self._busy = False

    def _show(self, title: str, text: str) -> None:
        box = QMessageBox(QMessageBox.Information, "Settings", title, parent=self.window)
        box.setInformativeText(text)
        box.exec()

    # ---------------------------------------------------------------- export

    def export(self) -> None:
        if self._busy:
            return
        d = ExportDialog(bool(current_vpn_config()), self.window)
        if d.exec() != QDialog.Accepted:
            return
        parts, logins = d.parts, d.includes_logins
        path, _ = QFileDialog.getSaveFileName(self.window, "Export Settings", str(Path.home() / "nasse-browser settings.json"),
                                              "Settings (*.json)")
        if not path:
            return
        # (The name is completed by hand: Qt doesn't ask about replacing that file.)
        target = Path(path)
        if not target.suffix:
            target = target.with_name(target.name + ".json")
            if target.exists() and QMessageBox.question(
                    self.window, "Export Settings", f"“{target.name}” already exists. Replace it?") != QMessageBox.Yes:
                return

        def failed(e):
            self._busy = False
            self._show("The settings couldn’t be exported.", str(e))

        def got(secrets: Secrets):
            self._busy = False
            password = self._new_password(secrets) if secrets else ""
            if password is None:
                return

            def work():
                f = SettingsFile.current(parts, self.settings)
                if secrets:
                    f.encrypt(secrets, password)
                f.write(target)

            run_thread(work, lambda _: applog.log.info(f"Exported the settings to “{target.name}”"), failed)

        self._busy = True
        run_thread(lambda: current_secrets(parts, logins, self.settings, self.conn.passwords), got, failed)

    def _new_password(self, secrets: Secrets) -> str | None:
        """Asks for the password that encrypts the secrets in an exported file. None: cancelled."""
        what = "usernames and passwords" if not secrets.vpn_config else \
            "VPN config, usernames and passwords" if secrets.logins else "VPN config"
        problem = ""
        while True:
            d = PasswordDialog("Choose a password for the file", f"{problem}The {what} in the file "
                               f"{'are' if secrets.logins else 'is'} encrypted with it. You need it when you import the file, "
                               "and it can’t be recovered.", ["Password (at least 8 characters)", "The same password again"],
                               "Export", parent=self.window)
            if d.exec() != QDialog.Accepted:
                return None
            password, again = d.typed
            if len(password) < 8:
                problem = "That password is too short.\n\n"
            elif password != again:
                problem = "The passwords weren’t the same.\n\n"
            else:
                return password

    # ---------------------------------------------------------------- import

    def ask_at_first_start(self) -> None:
        """Import settings, or enter them?"""
        if self.settings.get("asked_to_import"):
            self.open_settings()
            return
        self.settings.set("asked_to_import", True)
        box = QMessageBox(QMessageBox.Question, "nasse-browser", "Welcome to nasse-browser", parent=self.window)
        box.setInformativeText(
            "Do you want to import your settings from a file?\n\nYou can make one on another computer with Export Settings… "
            "(in the Edit menu, or on a Mac in the nasse-browser menu). You can also import settings later, from the Edit menu.")
        yes = box.addButton("Import Settings…", QMessageBox.AcceptRole)
        box.addButton("Set Up by Hand", QMessageBox.RejectRole)
        box.setDefaultButton(yes)
        box.exec()
        if box.clickedButton() is yes:
            self.choose_and_import(self.open_settings)
        else:
            self.open_settings()

    def choose_and_import(self, or_else=lambda: None) -> None:
        """`or_else` runs if nothing was imported, or there's still no server."""
        if self._busy:
            return
        path, _ = QFileDialog.getOpenFileName(self.window, "Import Settings", str(Path.home()),
                                              "Settings (*.json);;All files (*)")
        if not path:
            or_else()
            return

        def failed(e):
            self._busy = False
            self._show("The settings couldn’t be imported.", str(e))
            or_else()

        try:
            file = SettingsFile.read(Path(path))
        except (SettingsFileError, OSError) as e:
            failed(e)
            return
        secrets = None
        problem = ""
        while file.encrypted and secrets is None:
            d = PasswordDialog("Enter the file’s password", f"{problem}Part of the file (the VPN config, or usernames and "
                               "passwords) is encrypted with the password that was chosen when it was exported.", ["Password"],
                               "Continue", "Import Without Them", self.window)
            if d.exec() != QDialog.Accepted:
                or_else()
                return
            if d.other_chosen:
                break
            try:
                secrets = file.decrypt(d.typed[0])
            except SettingsFileError as e:
                problem = f"{e}\n\n"

        def planned(plan: Plan):
            self._busy = False
            if self._confirm(plan):
                self._busy = True
                self.apply(plan, done, failed)
            else:
                or_else()

        def done(missing: list[str]):
            self._busy = False
            if missing:
                self._show("The settings were imported.", "\n\n".join(missing))
                self.open_settings()
            elif not self.settings.server().is_complete:
                or_else()

        self._busy = True
        connected = self.conn.is_connected
        run_thread(lambda: Plan(file, secrets, self.settings, self.conn.passwords, connected), planned, failed)

    def _confirm(self, plan: Plan) -> bool:
        f, parts = plan.file, plan.file.parts
        lines = []
        if f.server:
            lines.append("Server: " + (f.server.url if f.server.is_complete else "none"))
        if VPN in parts or plan.vpn_config:
            lines.append("VPN: " + ("settings only, no config file" if not plan.vpn_config else
                                    plan.vpn_name + ("" if plan.vpn_changes else " (the same as now)")))
        if isinstance(f.options.get("hiddenFolders"), list):
            lines.append(f"Hidden folders: {len(f.options['hiddenFolders'])}")
        if SYNOLOGY_DRIVE in parts:
            lines.append("Synology Drive settings")
        if APP in parts:
            folder = plan.values.get("download_folder")
            lines.append("App settings" + (f" (downloads go to {tilde(folder)})" if folder else ""))
        if plan.logins:
            lines.append("Usernames and passwords")
        text = ["\n".join(lines)]
        if self.settings.server().is_complete or current_vpn_config():      # (nothing to lose when the app is new)
            text.append("These replace your current ones." + (" Other settings stay as they are." if len(parts) < len(PARTS)
                                                              else "")
                        + " To be able to go back, export your settings first.")
        if plan.forgets_logins:
            text.append("The file is for another server, VPN or address than you use now, so your saved usernames and "
                        "passwords are removed." + ("" if plan.logins else " Enter them again after importing."))
        n = self.conn.active_transfers() if plan.reconnects else 0
        if n:
            text.append(f"{fmt_count(n, 'running transfer')} {'is' if n == 1 else 'are'} stopped.")
        box = QMessageBox(QMessageBox.Question, "Import Settings", "Import these settings?", parent=self.window)
        box.setInformativeText("\n\n".join(text))
        yes = box.addButton("Import", QMessageBox.AcceptRole)
        box.addButton(QMessageBox.Cancel)
        box.setDefaultButton(yes)
        box.exec()
        return box.clickedButton() is yes

    def apply(self, plan: Plan, done, failed) -> None:
        """Calls `done` with what the user still has to do, if anything."""
        st, conn, vpn, logins = self.settings, self.conn, self.conn.vpn, plan.logins
        # First what can fail.
        if plan.vpn_changes:
            try:
                with tempfile.TemporaryDirectory() as empty:
                    vpn.import_text(plan.vpn_config, plan.vpn_name, empty, lambda name: False)
            except Exception as e:  # noqa: BLE001 - shown to the user
                failed(e)
                return
        if plan.reconnects:
            conn.pause(vpn_too=plan.vpn_changes)
        if plan.forgets_logins:
            st.set("vpn_username", "")
            st.set("dsm_username", "")
        for key, value in plan.values.items():
            st.set(key, value)
        for part, key in ((VPN, "vpn_username"), (SYNOLOGY_DRIVE, "dsm_username")):
            if part in logins:
                st.set(key, logins[part].username)

        old = st.server()
        server = plan.file.server or st.server()
        used_login = plan.file.uses_login if plan.file.server else bool(old.username) or st.get("login_missing")
        server.username = logins[SERVER].username if SERVER in logins else "" if plan.forgets_logins else old.username
        st.set("login_missing", used_login and not server.username)
        st.set_server(server)
        conn.server = st.server()
        applog.log.info("Imported settings" + ("; the saved logins were for other addresses and were removed"
                                               if plan.forgets_logins else ""))

        def save_passwords() -> bool:
            store = conn.passwords
            if plan.forgets_logins:
                store.save("")
                for name in SECRETS:
                    store.save_secret(name, "")
            if SERVER in logins:
                store.save(logins[SERVER].password)
            if VPN in logins:
                store.save_secret("vpn-password", logins[VPN].password)
                store.save_secret("vpn-key-password", logins[VPN].key_password)
            if SYNOLOGY_DRIVE in logins:
                store.save_secret("dsm-password", logins[SYNOLOGY_DRIVE].password)
            return bool(store.read_secret("vpn-key-password")) if st.get("vpn_needs_key_password") else True

        def saved(has_key_password: bool):
            self.imported.emit()
            if plan.reconnects:
                since = time.monotonic()

                def connect():
                    # (The old tunnel closes first, or it would be used for the new server too.)
                    if plan.vpn_changes and vpn.is_up and time.monotonic() - since < 10:
                        QTimer.singleShot(200, connect)
                    else:
                        conn.connect_server()

                connect()
            else:
                conn.apply_transfer_settings()
                self.sharing.reset()
                self.sharing.refresh()
            if vpn.enabled:
                vpn.check_helper(lambda: done(self._missing(server, has_key_password)))
            else:
                done(self._missing(server, True))

        def not_saved(e: Exception):
            if plan.reconnects:
                conn.connect_server()       # (or it would stay at "Connecting…")
            failed(e)

        run_thread(save_passwords, saved, not_saved)

    def _missing(self, server: ServerSettings, has_key_password: bool) -> list[str]:
        st, vpn, missing = self.settings, self.conn.vpn, []
        if st.get("login_missing"):
            missing.append("Enter your username and password in Settings → Server.")
        if vpn.enabled:
            if not current_vpn_config():
                missing.append("Choose your .ovpn file in Settings → VPN.")
            if st.get("vpn_needs_login") and not vpn.uses_server_login and not vpn.vpn_username():
                missing.append("Enter the VPN’s username and password in Settings → VPN.")
            if not has_key_password:
                missing.append("Enter the password of the VPN’s private key in Settings → VPN.")
            if not vpn.helper_installed:
                missing.append("Set up the VPN helper in Settings → VPN.")
        if server.is_complete and self.sharing.enabled and not self.sharing.uses_server_login and not self.sharing.username:
            missing.append("Enter the DSM username and password in Settings → Sharing.")
        return missing


