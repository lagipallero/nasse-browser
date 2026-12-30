"""Splash window: "Connecting…", or the "Can't connect" screen with Try Again / Settings /
Show Browser while the app keeps retrying in the background."""
from __future__ import annotations

from PySide6.QtCore import QElapsedTimer, Qt, QTimer, Signal
from PySide6.QtGui import QIcon
from PySide6.QtWidgets import (QFrame, QHBoxLayout, QLabel, QProgressBar, QPushButton, QStackedLayout,
                               QVBoxLayout, QWidget)

from .connection import CONNECTED, CONNECTING, DISCONNECTED, FAILED, NOT_CONFIGURED, Connection
from .util import RESOURCES


class Splash(QWidget):
    finished = Signal()            # connected (or nothing to connect to): show the browser
    open_settings = Signal()
    show_browser = Signal()

    def __init__(self, conn: Connection) -> None:
        super().__init__(None, Qt.FramelessWindowHint | Qt.Window)
        self.conn = conn
        self.setAttribute(Qt.WA_TranslucentBackground)
        self.setWindowTitle("nasse-browser")
        self.setFixedSize(440, 340)

        card = QFrame(self)
        card.setObjectName("card")
        card.setStyleSheet("#card { background: palette(window); border: 1px solid palette(mid);"
                           " border-radius: 14px; }")
        outer = QVBoxLayout(self)
        outer.setContentsMargins(0, 0, 0, 0)
        outer.addWidget(card)

        icon = QIcon(str(RESOURCES / "nasse-browser.png"))

        # Page 1: connecting
        connecting = QWidget()
        c = QVBoxLayout(connecting)
        c.setAlignment(Qt.AlignCenter)
        logo = QLabel()
        logo.setPixmap(icon.pixmap(96, 96))
        logo.setAlignment(Qt.AlignCenter)
        title = QLabel("nasse-browser")
        f = title.font()
        f.setPointSizeF(f.pointSizeF() * 1.5)
        f.setBold(True)
        title.setFont(f)
        title.setAlignment(Qt.AlignCenter)
        self.connecting_text = QLabel()
        self.connecting_text.setAlignment(Qt.AlignCenter)
        self.connecting_text.setStyleSheet("color: palette(placeholder-text);")
        busy = QProgressBar()
        busy.setRange(0, 0)
        busy.setMaximumWidth(180)
        busy.setMaximumHeight(6)
        busy.setTextVisible(False)
        for w in (logo, title, self.connecting_text):
            c.addWidget(w)
        c.addWidget(busy, 0, Qt.AlignHCenter)

        # Page 2: can't connect
        failed = QWidget()
        v = QVBoxLayout(failed)
        v.setContentsMargins(24, 18, 24, 18)
        small = QLabel()
        small.setPixmap(icon.pixmap(64, 64))
        small.setAlignment(Qt.AlignCenter)
        self.fail_title = QLabel()
        tf = self.fail_title.font()
        tf.setBold(True)
        tf.setPointSizeF(tf.pointSizeF() * 1.2)
        self.fail_title.setFont(tf)
        self.fail_title.setAlignment(Qt.AlignCenter)
        self.fail_text = QLabel()
        self.fail_text.setWordWrap(True)
        self.fail_text.setAlignment(Qt.AlignCenter)
        self.fail_text.setTextInteractionFlags(Qt.TextSelectableByMouse)
        self.fail_text.setStyleSheet("color: palette(placeholder-text);")
        self.retry_text = QLabel("Trying again automatically…")
        self.retry_text.setAlignment(Qt.AlignCenter)
        rf = self.retry_text.font()
        rf.setPointSizeF(max(7.5, rf.pointSizeF() - 1))
        self.retry_text.setFont(rf)
        settings_btn = QPushButton("Settings…")
        browser_btn = QPushButton("Show Browser")
        retry_btn = QPushButton("Try Again")
        retry_btn.setDefault(True)
        buttons = QHBoxLayout()
        buttons.addStretch()
        for b in (settings_btn, browser_btn, retry_btn):
            buttons.addWidget(b)
        buttons.addStretch()
        for w in (small, self.fail_title, self.fail_text, self.retry_text):
            v.addWidget(w)
        v.addStretch()
        v.addLayout(buttons)

        self.pages = QStackedLayout(card)
        self.pages.addWidget(connecting)
        self.pages.addWidget(failed)

        settings_btn.clicked.connect(self.open_settings)
        browser_btn.clicked.connect(self._show_browser)
        retry_btn.clicked.connect(lambda: conn.connect_server())
        conn.state_changed.connect(self._state)
        conn.step_changed.connect(lambda text: self.connecting_text.setText(text))
        self._shown = QElapsedTimer()

    def start(self) -> None:
        self._center()
        self._state(self.conn.state)
        self.show()
        self.raise_()
        self.activateWindow()
        self._shown.start()

    def _center(self) -> None:
        screen = self.screen().availableGeometry()
        self.move(screen.center() - self.rect().center())

    def _state(self, state: str) -> None:
        name = self.conn.server.display_name
        if state == CONNECTING:
            self.connecting_text.setText(self.conn.step or f"Connecting to {name}…")
            self.pages.setCurrentIndex(0)
        elif state == FAILED:
            self.fail_title.setText(f"Can’t Connect to {name}")
            self.fail_text.setText(self.conn.error)
            self.retry_text.setVisible(self.conn.retrying)
            self.pages.setCurrentIndex(1)
            if self.isVisible():
                self.raise_()
                self.activateWindow()
        elif state in (CONNECTED, NOT_CONFIGURED, DISCONNECTED) and self.isVisible():
            # Stay up for a moment so a fast connection doesn't just flicker.
            wait = max(0, 700 - (self._shown.elapsed() if self._shown.isValid() else 700))
            QTimer.singleShot(wait, self._done)

    def _done(self) -> None:
        if self.isVisible():
            self.hide()
            self.finished.emit()

    def _show_browser(self) -> None:
        self.hide()
        self.show_browser.emit()

    def keyPressEvent(self, e) -> None:
        if e.key() in (Qt.Key_Return, Qt.Key_Enter) and self.pages.currentIndex() == 1:
            self.conn.connect_server()
        else:
            super().keyPressEvent(e)
