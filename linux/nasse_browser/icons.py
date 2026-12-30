"""File-type icons and kind names from the freedesktop icon theme and MIME database."""
from __future__ import annotations

from PySide6.QtCore import QMimeDatabase, QPointF, QRectF, Qt
from PySide6.QtGui import QColor, QIcon, QPainter, QPen, QPixmap
from PySide6.QtWidgets import QApplication, QStyle

_mime_db: QMimeDatabase | None = None
_icons: dict[str, QIcon] = {}
_kinds: dict[str, str] = {}
_marks: dict[tuple, QPixmap] = {}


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


def link_mark(kind_: str, size: int, ratio: float) -> QPixmap:
    """The symbol of a shared item: "link", "people" (shared with certain people only) or "copied". Drawn here, as
    icon themes don't have them."""
    key = (kind_, size, ratio)
    if key in _marks:
        return _marks[key]
    pm = QPixmap(int(size * ratio), int(size * ratio))
    pm.fill(Qt.transparent)
    p = QPainter(pm)
    p.setRenderHint(QPainter.Antialiasing)
    p.scale(pm.width() / 16, pm.height() / 16)
    color = QColor("#e5484d")
    p.setPen(QPen(color, 1.7, Qt.SolidLine, Qt.RoundCap, Qt.RoundJoin))
    if kind_ == "copied":
        p.drawPolyline([QPointF(3, 8.5), QPointF(6.5, 12), QPointF(13, 4.5)])
    elif kind_ == "link":
        p.translate(8, 8)
        p.rotate(-45)
        p.drawRoundedRect(QRectF(-7, -2.4, 7.6, 4.8), 2.4, 2.4)
        p.drawRoundedRect(QRectF(-0.6, -2.4, 7.6, 4.8), 2.4, 2.4)
    else:
        p.setPen(Qt.NoPen)
        p.setBrush(color)
        for x, y, r in ((5.5, 5.5, 2.4), (11, 6, 2)):
            p.drawEllipse(QPointF(x, y), r, r)
        p.drawChord(QRectF(1, 9, 9, 8), 0, 180 * 16)
        p.drawChord(QRectF(8, 9.6, 6.6, 6.8), 0, 180 * 16)
    p.end()
    pm.setDevicePixelRatio(ratio)
    _marks[key] = pm
    return pm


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
