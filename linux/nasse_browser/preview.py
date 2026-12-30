"""Space-bar previews: images, text, PDF, video and audio. The file is first downloaded to a temporary folder,
which is emptied when the app quits. While the preview is open, it follows the selection in the list it was
opened from."""
from __future__ import annotations

import shutil
import uuid
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path

from PySide6.QtCore import QMimeDatabase, QObject, QSize, Qt, QTimer, QUrl
from PySide6.QtGui import QDesktopServices, QFontDatabase, QImageReader, QKeyEvent, QMovie, QPixmap
from PySide6.QtWidgets import (QApplication, QHBoxLayout, QLabel, QPlainTextEdit, QPushButton, QSlider, QStyle,
                               QToolButton, QVBoxLayout, QWidget)

from .transfers import FAILED, Transfer, TransferManager
from .util import CACHE_DIR, fmt_bytes

TEMP_FOLDER = CACHE_DIR / "preview"
TEXT_LIMIT = 1_000_000          # characters shown of a long text


@dataclass(frozen=True)
class PreviewFile:
    path: str
    name: str
    is_dir: bool
    size: int
    mtime: datetime | None


def delete_temp_files() -> None:
    """On quit, and at the start in case the app crashed."""
    shutil.rmtree(TEMP_FOLDER, ignore_errors=True)


def file_type(name: str) -> str | None:
    """"image", "pdf", "media", "text", "unknown" (its content tells), or None if there's no preview for it."""
    mime = QMimeDatabase().mimeTypeForFile(name, QMimeDatabase.MatchExtension)
    if mime.name().startswith("image/"):
        return "image" if mime.name().encode() in [bytes(m) for m in QImageReader.supportedMimeTypes()] else None
    if mime.name() == "application/pdf":
        return "pdf"
    if mime.name().startswith(("video/", "audio/")):
        return "media"
    if mime.inherits("text/plain"):
        return "text"
    return "unknown" if mime.isDefault() else None


class Preview(QObject):
    def __init__(self, transfers: TransferManager, settings) -> None:
        super().__init__()
        self.tm, self.settings = transfers, settings
        self.window: PreviewWindow | None = None
        self.source: QWidget | None = None          # the list it was opened from; it gets the arrow keys
        self.current: PreviewFile | None = None     # what the preview is about: shown, loading, or explained why not
        self._pending: tuple[PreviewFile, Transfer] | None = None
        self._downloaded: list[tuple[PreviewFile, Path]] = []       # to show them again without another download
        self._next: PreviewFile | None = None
        self._follow = QTimer(self)
        self._follow.setSingleShot(True)
        self._follow.setInterval(250)       # don't download every file that is passed on the way
        self._follow.timeout.connect(lambda: self.is_open and self._next and self._open(self._next))

    @property
    def is_open(self) -> bool:
        return self.window is not None and self.window.isVisible()

    def _refusal(self, f: PreviewFile) -> str | None:
        """Why a file can't be previewed, or None if it can."""
        limit = self.settings.get("preview_limit_mb") * 1_000_000
        if f.is_dir:
            return f"“{f.name}” is a folder. Only files can be previewed."
        if file_type(f.name) is None:
            return f"There’s no preview for this type of file.\n\nTo open “{f.name}”, right-click it and choose “Open with " \
                   "Default App”."
        if f.size < 0:
            return f"The server doesn’t say how large “{f.name}” is, so it isn’t downloaded for a preview."
        if f.size > limit:
            return f"“{f.name}” is {fmt_bytes(f.size)}. Files over {fmt_bytes(limit)} aren’t downloaded for a preview.\n\n" \
                   "You can change the limit in Settings → Browser."
        return None

    # ---------------------------------------------------------------- from the lists

    def toggle(self, f: PreviewFile | None, source: QWidget) -> None:
        """Space in a list: opens the preview, or closes it. While the file is still downloading, a second
        press cancels."""
        if self.is_open:
            self.window.close()
        elif self._pending and self._pending[0] == f:
            self._cancel_pending()
        elif f is not None:
            self.source = source
            self._open(f)

    def selection_changed(self, f: PreviewFile | None, source: QWidget) -> None:
        # (Selecting a search result also selects it in the browser: only the preview's own list counts.)
        if source is not self.source or f is None:
            return
        self._follow.stop()
        if not self.is_open:
            if self.current is not None and self.current != f:
                self._cancel_pending()      # moved on before it had opened: don't let it pop up later
        elif f != self.current:             # (the list also reports the selection when it reloads)
            self._next = f
            self._follow.start()

    # ---------------------------------------------------------------- opening

    def _open(self, f: PreviewFile) -> None:
        if self._pending and self._pending[0] == f:
            return
        self._cancel_pending()
        self.current = f
        refusal = self._refusal(f)
        if refusal:
            self._show().show_note(f.name, refusal)
            return
        hit = next((p for g, p in self._downloaded if g == f and p.exists()), None)
        if hit:
            self._show().show_file(f.name, hit)
            return
        dest = TEMP_FOLDER / uuid.uuid4().hex / f.name
        try:
            TEMP_FOLDER.mkdir(parents=True, exist_ok=True, mode=0o700)
            dest.parent.mkdir(mode=0o700)
        except OSError as e:
            self._show().show_note(f.name, f"Could not create a temporary folder for the preview: {e.strerror}")
            return
        t = self.tm.start_file_download(f.path, dest, lambda ok: self._ended(f, dest, ok), is_preview=True)
        self._pending = (f, t)
        if self.is_open:
            self.window.show_note(f.name, "Loading…")
        else:
            # Not instantly there: open the window now and let it say that it's loading, instead of having it
            # appear out of nowhere when the download is done.
            QTimer.singleShot(300, lambda: self._pending and self._pending[1] is t and not self.is_open
                              and self._show().show_note(f.name, "Loading…"))

    def _ended(self, f: PreviewFile, path: Path, ok: bool) -> None:
        t = self._pending[1] if self._pending and self._pending[1].local_path == path else None
        # Without a pending file, this one was stopped in the Transfers window and resumed there.
        wanted = t is not None or self._pending is None
        if t:
            self._pending = None
        if ok:
            self._downloaded.append((f, path))
            if wanted:
                self.current = f
                self._show().show_file(f.name, path)
        elif t and t.status == FAILED:
            self._show().show_note(f.name, f"“{f.name}” could not be downloaded.\n\n{t.error}")
        elif t and self.is_open:
            self.window.close()             # stopped in the Transfers window

    def _cancel_pending(self) -> None:
        self._follow.stop()
        pending, self._pending = self._pending, None
        if pending:
            self.tm.cancel_and_remove(pending[1])

    def _show(self) -> "PreviewWindow":
        if self.window is None:
            self.window = PreviewWindow(self)
        if not self.window.isVisible():
            self.window.show()
            self.window.raise_()
            self.window.activateWindow()
        return self.window

    def closed(self) -> None:
        self._cancel_pending()
        self.current = None


class PreviewWindow(QWidget):
    def __init__(self, preview: Preview) -> None:
        super().__init__()
        self.p = preview
        self.setFocusPolicy(Qt.StrongFocus)
        self.resize(760, 560)
        self.box = QVBoxLayout(self)
        self.box.setContentsMargins(0, 0, 0, 0)
        self.content: QWidget | None = None

    def closeEvent(self, e) -> None:
        self._set(None)
        super().closeEvent(e)
        self.p.closed()

    def keyPressEvent(self, e: QKeyEvent) -> None:
        # (The content never has the focus, so all keys arrive here.)
        key, source = e.key(), self.p.source
        bar = self.content.verticalScrollBar() if hasattr(self.content, "verticalScrollBar") else None
        if key in (Qt.Key_Space, Qt.Key_Escape):
            if not e.isAutoRepeat():
                self.close()
        elif key in (Qt.Key_Up, Qt.Key_Down) and source is not None:
            QApplication.sendEvent(source, QKeyEvent(e.type(), key, Qt.NoModifier))     # moves the selection in the list
        elif key in (Qt.Key_PageUp, Qt.Key_PageDown) and bar:
            bar.setValue(bar.value() + (bar.pageStep() if key == Qt.Key_PageDown else -bar.pageStep()))
        else:
            super().keyPressEvent(e)

    def _set(self, w: QWidget | None) -> None:
        if self.content is not None:
            if hasattr(self.content, "stop"):
                self.content.stop()
            self.content.hide()
            self.box.removeWidget(self.content)
            self.content.deleteLater()
        self.content = w
        if w is not None:
            for child in [w, *w.findChildren(QWidget)]:
                child.setFocusPolicy(Qt.NoFocus)
            self.box.addWidget(w)
            self.setFocus()

    def show_note(self, title: str, text: str) -> None:
        self.setWindowTitle(f"{title} — Preview")
        label = QLabel(text)
        label.setTextFormat(Qt.PlainText)
        label.setAlignment(Qt.AlignCenter)
        label.setWordWrap(True)
        label.setMargin(40)
        self._set(label)

    def show_file(self, title: str, path: Path) -> None:
        self.setWindowTitle(f"{title} — Preview")
        try:
            kind = file_type(title)
            self._set({"image": ImageView, "pdf": pdf_view, "media": MediaView}.get(kind, text_view)(path))
        except (ImportError, ValueError, OSError) as e:
            missing = "This computer’s PySide6 doesn’t have the part that shows this type of file." \
                if isinstance(e, ImportError) else str(e)
            self._set(NoPreview(missing, path))


class NoPreview(QWidget):
    def __init__(self, text: str, path: Path) -> None:
        super().__init__()
        label = QLabel(f"There’s no preview for this file.\n\n{text}")
        label.setTextFormat(Qt.PlainText)
        label.setAlignment(Qt.AlignCenter)
        label.setWordWrap(True)
        button = QPushButton("Open with Default App")
        button.clicked.connect(lambda: QDesktopServices.openUrl(QUrl.fromLocalFile(str(path))))
        lay = QVBoxLayout(self)
        lay.addStretch()
        lay.addWidget(label)
        lay.addWidget(button, 0, Qt.AlignCenter)
        lay.addStretch()


class ImageView(QLabel):
    """Scaled down to fit the window, never up."""

    def __init__(self, path: Path) -> None:
        super().__init__()
        self.setAlignment(Qt.AlignCenter)
        self.setMinimumSize(1, 1)
        self.pixmap_, self.movie_ = QPixmap(), None
        reader = QImageReader(str(path))
        reader.setAutoTransform(True)       # photos taken with the camera turned
        if reader.supportsAnimation() and reader.imageCount() != 1:
            self.movie_ = QMovie(str(path))
            self.size_ = reader.size()
            self.setMovie(self.movie_)
            self.movie_.start()
            return
        # Photos can be larger than any screen: no need to unpack all of it.
        size = reader.size()
        if size.isValid() and max(size.width(), size.height()) > 4096:
            reader.setScaledSize(size.scaled(QSize(4096, 4096), Qt.KeepAspectRatio))
        image = reader.read()
        if image.isNull():
            raise ValueError(f"The image can’t be read: {reader.errorString()}")
        self.pixmap_ = QPixmap.fromImage(image)

    def resizeEvent(self, e) -> None:
        super().resizeEvent(e)
        if self.movie_:
            fits = self.size_.width() <= self.width() and self.size_.height() <= self.height()
            if self.size_.isValid():
                self.movie_.setScaledSize(self.size_ if fits else self.size_.scaled(self.size(), Qt.KeepAspectRatio))
            return
        ratio = self.devicePixelRatioF()
        area = self.size() * ratio
        pm = self.pixmap_
        if pm.width() > area.width() or pm.height() > area.height():
            pm = pm.scaled(area, Qt.KeepAspectRatio, Qt.SmoothTransformation)
        pm.setDevicePixelRatio(ratio)
        self.setPixmap(pm)


def text_view(path: Path) -> QWidget:
    with open(path, "rb") as f:
        data = f.read(4 * TEXT_LIMIT)
    if data[:2] in (b"\xff\xfe", b"\xfe\xff"):
        text = data.decode("utf-16", errors="replace")
    elif b"\0" in data[:8192]:
        raise ValueError("It isn’t a text, image, video or PDF.")
    else:
        try:
            text = data.decode("utf-8-sig")
        except UnicodeDecodeError as e:
            # (Cut in the middle of a character is still UTF-8.)
            text = data.decode("utf-8-sig", errors="replace") if e.start > len(data) - 4 else data.decode("latin-1")
    view = QPlainTextEdit(text[:TEXT_LIMIT] + ("\n\n… (only the beginning is shown)" if len(text) > TEXT_LIMIT else ""))
    view.setReadOnly(True)
    view.setFrameShape(QPlainTextEdit.NoFrame)
    view.setFont(QFontDatabase.systemFont(QFontDatabase.FixedFont))
    return view


def pdf_view(path: Path) -> QWidget:
    from PySide6.QtPdf import QPdfDocument
    from PySide6.QtPdfWidgets import QPdfView
    document = QPdfDocument(None)
    document.load(str(path))
    if document.status() == QPdfDocument.Status.Error:
        locked = document.error() == QPdfDocument.Error.IncorrectPassword
        raise ValueError("The PDF is protected with a password." if locked else "The PDF can’t be read.")
    view = QPdfView(None)
    view.setDocument(document)
    view.setPageMode(QPdfView.PageMode.MultiPage)
    view.setZoomMode(QPdfView.ZoomMode.FitToWidth)

    def stop() -> None:
        # The view lets go of the document first: Qt 6.5 crashes if they're deleted together.
        view.setDocument(None)
        document.deleteLater()

    view.stop = stop
    return view


class MediaView(QWidget):
    def __init__(self, path: Path) -> None:
        super().__init__()
        from PySide6.QtMultimedia import QAudioOutput, QMediaPlayer
        from PySide6.QtMultimediaWidgets import QVideoWidget
        self.player = QMediaPlayer(self)
        self.sound = QAudioOutput(self)
        self.player.setAudioOutput(self.sound)
        video = QVideoWidget()
        self.player.setVideoOutput(video)
        self.message = QLabel()
        self.message.setAlignment(Qt.AlignCenter)
        self.message.setWordWrap(True)
        self.message.hide()
        self.button = QToolButton()
        self.button.setAutoRaise(True)
        self.position = QSlider(Qt.Horizontal)
        self.time = QLabel("0:00")
        controls = QHBoxLayout()
        controls.setContentsMargins(8, 4, 8, 8)
        for w in (self.button, self.position, self.time):
            controls.addWidget(w)
        lay = QVBoxLayout(self)
        lay.setContentsMargins(0, 0, 0, 0)
        lay.addWidget(video, 1)
        lay.addWidget(self.message)
        lay.addLayout(controls)

        playing = QMediaPlayer.PlaybackState.PlayingState
        self.button.clicked.connect(
            lambda: self.player.pause() if self.player.playbackState() == playing else self.player.play())
        self.player.playbackStateChanged.connect(lambda state: self.button.setIcon(self.style().standardIcon(
            QStyle.SP_MediaPause if state == playing else QStyle.SP_MediaPlay)))
        self.player.durationChanged.connect(lambda ms: self.position.setRange(0, ms))
        self.player.positionChanged.connect(self._moved)
        self.player.errorOccurred.connect(self._failed)
        self.position.sliderMoved.connect(self.player.setPosition)
        self.player.setSource(QUrl.fromLocalFile(str(path)))
        self.player.play()

    def _moved(self, ms: int) -> None:
        if not self.position.isSliderDown():
            self.position.setValue(ms)
        self.time.setText(f"{ms // 60000}:{ms // 1000 % 60:02} / {self.player.duration() // 60000}:"
                          f"{self.player.duration() // 1000 % 60:02}")

    def _failed(self, _error, text: str) -> None:
        self.message.setText(f"It can’t be played: {text}")
        self.message.show()

    def stop(self) -> None:
        # (Without setSource(QUrl()): Qt 6.5 can hang in it. The file is let go when the player is deleted.)
        self.player.stop()
