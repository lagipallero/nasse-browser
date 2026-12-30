"""Sharing an item of the browser with a public link: the questions and the result."""
from __future__ import annotations

from datetime import datetime, timezone

from PySide6.QtCore import QUrl
from PySide6.QtGui import QDesktopServices, QGuiApplication
from PySide6.QtWidgets import QDialogButtonBox, QLineEdit, QMessageBox

from . import applog
from .dsm import APIError, DriveLink, DSMError, Stopped
from .sharing import SynologySharing
from .util import fmt_date, rdisplay


class ShareLinks:
    def __init__(self, window, sharing: SynologySharing, busy, copied) -> None:
        """`busy(+1/-1)`: something is loading. `copied(path)`: a link was copied from the list."""
        self.window, self.sharing, self.busy, self.copied = window, sharing, busy, copied

    def _ask(self, call, *args, done, title: str) -> None:
        """Runs one of the sharing service's calls, showing that it's busy and what went wrong."""
        self.busy(+1)

        def finished(*result):
            self.busy(-1)
            done(*result)

        def failed(e):
            self.busy(-1)
            if not isinstance(e, Stopped):          # (the 2-factor code prompt was cancelled)
                self._error(title, e)

        call(*args, finished, failed)

    def share(self, path: str, name: str, is_dir: bool) -> None:
        """Shows the item's public link, making one first (after confirming) if it has none. Works in read-only
        mode too: the files themselves don't change."""
        title = f"Could not share “{name}”"
        try:
            drive_path = self.sharing.drive_path(path)
        except DSMError as e:
            self._error(title, e)
            return

        def created(link: DriveLink):
            applog.log.info(f"Created a public link to {rdisplay(path)}")
            QGuiApplication.clipboard().setText(link.url)
            self._show_link(link, path, name, drive_path, is_new=True)

        def got(link: DriveLink | None):
            if link:
                self._show_link(link, path, name, drive_path)
                return
            box = QMessageBox(QMessageBox.Question, "Share", f"Share “{name}” with a public link?", parent=self.window)
            box.setInformativeText(f"Anyone who has the link can view and download "
                                   f"{'everything in this folder' if is_dir else 'this file'}, without logging in. You can "
                                   "stop sharing at any time.")
            create = box.addButton("Create Link", QMessageBox.AcceptRole)
            box.addButton(QMessageBox.Cancel)
            box.setDefaultButton(create)
            box.exec()
            if box.clickedButton() is create:
                self._ask(self.sharing.create_link, drive_path, done=created, title=title)

        self._ask(self.sharing.existing_link, drive_path, done=got, title=title)

    def copy(self, path: str, name: str) -> None:
        """Copies the link as it is on the NAS right now, and shows a checkmark in the list."""
        title = f"Could not copy the public link to “{name}”"
        try:
            drive_path = self.sharing.drive_path(path)
        except DSMError as e:
            self._error(title, e)
            return

        def got(link: DriveLink | None):
            if link is None:
                self._error(title, DSMError("It no longer has a public link. To make a new one, choose “Share…”."))
                return
            QGuiApplication.clipboard().setText(link.url)
            self.copied(path)
            if link.is_private:             # not silently if the link wouldn't work for others
                self._show_link(link, path, name, drive_path, was_copied=True)

        self._ask(self.sharing.existing_link, drive_path, done=got, title=title)

    def _show_link(self, link: DriveLink, path: str, name: str, drive_path: str, is_new: bool = False,
                   was_copied: bool = False) -> None:
        notes = []
        if is_new or was_copied:
            notes.append("The link has been copied.")
        if link.role in ("editor", "organizer"):
            notes.append("Anyone who has the link can also edit it.")
        if link.has_password:
            notes.append("The link is protected with a password.")
        if link.expires:
            word = "expired" if link.expires < datetime.now(timezone.utc) else "expires"
            notes.append(f"The link {word}: {fmt_date(link.expires)}.")
        info = " ".join(notes)
        if link.is_private:
            info += ("\n\n" if info else "") + ("This link only works in your own network or VPN, because it uses the "
                                                "server’s private address. Set the public address of your NAS in "
                                                "Settings → Sharing.")
        box = QMessageBox(QMessageBox.Warning if link.is_private else QMessageBox.Information, "Share",
                          f"“{name}” is now shared" if is_new else f"“{name}” is shared with a public link",
                          parent=self.window)
        box.setInformativeText(info)
        field = QLineEdit(link.url)
        field.setReadOnly(True)
        field.setMinimumWidth(360)
        field.setCursorPosition(0)
        copy = box.addButton("Copy Link", QMessageBox.AcceptRole)
        done = box.addButton("Done", QMessageBox.RejectRole)
        stop = box.addButton("Stop Sharing", QMessageBox.DestructiveRole)
        box.setDefaultButton(copy)
        box.setEscapeButton(done)
        grid = box.layout()                 # below the texts, above the buttons
        buttons = box.findChild(QDialogButtonBox)
        grid.removeWidget(buttons)
        row = grid.rowCount()
        grid.addWidget(field, row, 0, 1, grid.columnCount())
        grid.addWidget(buttons, row + 1, 0, 1, grid.columnCount())
        box.exec()
        if box.clickedButton() is copy:
            QGuiApplication.clipboard().setText(link.url)
        elif box.clickedButton() is stop:
            self._ask(self.sharing.remove_link, link, drive_path, title=f"Could not stop sharing “{name}”",
                      done=lambda: applog.log.info(f"Removed the public link to {rdisplay(path)}"))

    def _error(self, title: str, e: Exception) -> None:
        """If the item has to be set up in DSM first, the message has a button that opens DSM."""
        applog.log.error(f"{title}: {e}")
        box = QMessageBox(QMessageBox.Warning, "Share", title, QMessageBox.Ok, self.window)
        box.setInformativeText(str(e) or type(e).__name__)
        dsm = self.sharing.dsm_url if isinstance(e, APIError) and e.unknown_item else None
        open_dsm = box.addButton("Open DSM in Browser", QMessageBox.ActionRole) if dsm else None
        box.exec()
        if open_dsm and box.clickedButton() is open_dsm:
            QDesktopServices.openUrl(QUrl(dsm))
