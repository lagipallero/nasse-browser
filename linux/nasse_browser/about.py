"""The About window."""
from __future__ import annotations

from PySide6.QtCore import Qt
from PySide6.QtGui import QIcon
from PySide6.QtWidgets import QDialog, QDialogButtonBox, QLabel, QVBoxLayout

from . import __version__
from .util import RESOURCES


class AboutDialog(QDialog):
    def __init__(self, parent=None) -> None:
        super().__init__(parent)
        self.setWindowTitle("About nasse-browser")
        icon, name = QLabel(), QLabel("nasse-browser")
        icon.setPixmap(QIcon(str(RESOURCES / "nasse-browser.png")).pixmap(96, 96))
        font = name.font()
        font.setBold(True)
        font.setPointSizeF(font.pointSizeF() * 1.4)
        name.setFont(font)
        credit = QLabel('made with love, by <a href="https://github.com/lagipallero">lagipallero</a>')
        credit.setOpenExternalLinks(True)
        buttons = QDialogButtonBox(QDialogButtonBox.Ok)
        buttons.accepted.connect(self.accept)
        box = QVBoxLayout(self)
        box.setContentsMargins(40, 24, 40, 20)
        box.setSpacing(10)
        for w in (icon, name, QLabel(f"Version {__version__}"), credit, buttons):
            box.addWidget(w, 0, Qt.AlignCenter)
