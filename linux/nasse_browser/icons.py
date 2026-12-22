"""File-type icons and kind names from the freedesktop icon theme and MIME database."""
from __future__ import annotations

from PySide6.QtCore import QMimeDatabase
from PySide6.QtGui import QIcon
from PySide6.QtWidgets import QApplication, QStyle

_mime_db: QMimeDatabase | None = None
_icons: dict[str, QIcon] = {}
_kinds: dict[str, str] = {}


def _db() -> QMimeDatabase:
    global _mime_db
    if _mime_db is None:
        _mime_db = QMimeDatabase()
    return _mime_db


def _key(name: str, is_dir: bool) -> str:
    if is_dir:
        return "/"
    return name.rsplit(".", 1)[-1].lower() if "." in name else ""


def theme_icon(name: str, fallback: QStyle.StandardPixmap) -> QIcon:
    icon = QIcon.fromTheme(name)
    return icon if not icon.isNull() else QApplication.style().standardIcon(fallback)


def file_icon(name: str, is_dir: bool) -> QIcon:
    k = _key(name, is_dir)
    if k in _icons:
        return _icons[k]
    if is_dir:
        icon = theme_icon("folder", QStyle.SP_DirIcon)
    else:
        mt = _db().mimeTypeForFile(name, QMimeDatabase.MatchExtension)
        icon = QIcon.fromTheme(mt.iconName())
        if icon.isNull():
            icon = QIcon.fromTheme(mt.genericIconName())
        if icon.isNull():
            icon = QApplication.style().standardIcon(QStyle.SP_FileIcon)
    _icons[k] = icon
    return icon


def kind(name: str, is_dir: bool) -> str:
    k = _key(name, is_dir)
    if k in _kinds:
        return _kinds[k]
    if is_dir:
        text = "Folder"
    else:
        mt = _db().mimeTypeForFile(name, QMimeDatabase.MatchExtension)
        text = mt.comment() if not mt.isDefault() else "Document"
        text = text[:1].upper() + text[1:] if text else "Document"
    _kinds[k] = text
    return text
