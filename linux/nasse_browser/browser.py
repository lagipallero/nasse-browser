"""The main browser window: folder tree, toolbar with live status, quick search, file actions."""
from __future__ import annotations

import os
import uuid
from pathlib import Path

from PySide6.QtCore import QEvent, QItemSelectionModel, QModelIndex, QRect, QSize, Qt, QTimer, QUrl, Signal
from PySide6.QtGui import QAction, QColor, QDesktopServices, QGuiApplication, QIcon, QKeySequence, QPainter, \
    QPixmap
from PySide6.QtWidgets import (QGraphicsOpacityEffect, QAbstractItemView, QCheckBox, QFileDialog, QHBoxLayout, QHeaderView, QLabel,
                               QLineEdit, QMainWindow, QMenu, QMessageBox, QProgressBar, QPushButton, QSizePolicy,
                               QStyle, QStyledItemDelegate, QToolBar, QToolButton, QToolTip, QTreeView, QVBoxLayout,
                               QWidget)

from . import applog
from .checks import SERVER, Copies, Place, existing_local, local_copies, symbolic_links
from .connection import CONNECTED, CONNECTING, DISCONNECTED, FAILED, NOT_CONFIGURED, Connection
from .copyplan import ignores_case, link_rules
from .foldersizes import FolderSizes
from .icons import kind, link_mark, theme_icon
from .model import DATE, KIND, MIME_REMOTE, NAME, SIZE, FilterProxy, Node, RemoteModel
from .preview import Preview, PreviewFile
from .rclone import RcError
from .settings import Settings
from .sharelinks import ShareLinks
from .sharing import SynologySharing
from .statuspopup import StatusPopup
from .transfers import COPY, DOWNLOAD, MOVE, UPLOAD, TransferManager
from .util import (CACHE_DIR, fmt_bytes, fmt_count, fmt_date, fmt_speed_fixed, has_lookalike, link_options, new_name, nfc,
                   rdisplay, rfs, rjoin, rname, rparent, run_async, rwithin, tilde, unique_path, url_encode_path)

EXPAND_LIMIT = 500

# For rclone, when an item is there already. (Without the second one it would skip files that have the same size, and
# when moving, delete the original.)
CONFIGS = {"merge": {"IgnoreExisting": True}, "replace": {"IgnoreTimes": True}}


def _dot(color: str) -> QIcon:
    pm = QPixmap(12, 12)
    pm.fill(Qt.transparent)
    p = QPainter(pm)
    p.setRenderHint(QPainter.Antialiasing)
    p.setBrush(QColor(color))
    p.setPen(Qt.NoPen)
    p.drawEllipse(1, 1, 10, 10)
    p.end()
    return QIcon(pm)


class ItemDelegate(QStyledItemDelegate):
    """Draws the link symbol of shared items at the end of the name, and hidden items (while they are shown)
    fainter than the others."""
    MARK = 16

    def __init__(self, browser: "BrowserWindow") -> None:
        super().__init__(browser)
        self.browser = browser

    def _mark(self, index: QModelIndex) -> bool | None:
        """None: no symbol; True: has a public link."""
        return self.browser.shared_mark(self.browser.proxy.node(index)) if index.column() == NAME else None

    def _mark_rect(self, rect: QRect) -> QRect:
        return QRect(rect.right() - self.MARK - 4, rect.center().y() - self.MARK // 2 + 1, self.MARK, self.MARK)

    def paint(self, painter: QPainter, option, index: QModelIndex) -> None:
        b = self.browser
        node = b.proxy.node(index)
        painter.save()
        if b.settings.get("show_hidden") and b.is_hidden(node):
            painter.setOpacity(0.45 * painter.opacity())
        state = self._mark(index)
        if state is None:
            super().paint(painter, option, index)
        else:
            whole = QRect(option.rect)
            painter.save()
            # The selection's background goes behind the symbol too.
            style = b.tree.style()
            style.drawPrimitive(QStyle.PE_PanelItemViewItem, option, painter, b.tree)
            painter.restore()
            option.rect = whole.adjusted(0, 0, -self.MARK - 8, 0)
            super().paint(painter, option, index)
            option.rect = whole
            kind_ = "copied" if b.just_copied == node.path else "link" if state else "people"
            painter.drawPixmap(self._mark_rect(whole), link_mark(kind_, self.MARK, b.devicePixelRatioF()))
        painter.restore()

    def editorEvent(self, event, model, option, index) -> bool:
        if event.type() in (QEvent.MouseButtonPress, QEvent.MouseButtonRelease, QEvent.MouseButtonDblClick) \
                and event.button() == Qt.LeftButton and self._mark(index) \
                and self._mark_rect(option.rect).contains(event.position().toPoint()):
            if event.type() == QEvent.MouseButtonRelease:
                node = self.browser.proxy.node(index)
                self.browser.links.copy(node.path, node.name)
            return True
        return super().editorEvent(event, model, option, index)

    def helpEvent(self, event, view, option, index) -> bool:
        state = self._mark(index)
        if state is not None and event.type() == QEvent.ToolTip and self._mark_rect(option.rect).contains(event.pos()):
            QToolTip.showText(event.globalPos(), "Copy the public link" if state else
                              "Shared with certain people in Synology Drive", view)
            return True
        return super().helpEvent(event, view, option, index)


class RemoteTree(QTreeView):
    """Tree with file-manager keys: typing starts the quick search, Enter opens, Delete deletes."""
    type_to_search = Signal(str)
    open_requested = Signal()
    delete_requested = Signal()
    preview_requested = Signal()
    escape = Signal()
    dragged_out = Signal(list)   # nodes dropped outside the browser window

    def __init__(self) -> None:
        super().__init__()
        self.quick_search_enabled = True
        # Drag-out tracking. Linux has no common way to hand a not-yet-downloaded file to the
        # file manager, so a drag that ends outside the window means "download these".
        self.drag_outside = False
        self.dropped_inside = False
        self._drag_nodes: list = []

    def startDrag(self, actions) -> None:
        proxy = self.model()
        self._drag_nodes = [proxy.node(i) for i in self.selectionModel().selectedRows(0)]
        self.drag_outside = False
        self.dropped_inside = False
        super().startDrag(actions)        # runs the whole drag; returns when it's over
        nodes, self._drag_nodes = self._drag_nodes, []
        if nodes and self.drag_outside and not self.dropped_inside:
            self.dragged_out.emit(nodes)

    # Files dragged in from a file manager (or any other app) are always uploaded as a *copy*.
    # Accepting a "move" (e.g. Shift held) could make the file manager delete the originals,
    # while the upload still needs to read them.
    def _from_other_app(self, e) -> bool:
        return e.source() is None and e.mimeData().hasUrls()

    def dragEnterEvent(self, e) -> None:
        self.drag_outside = False
        super().dragEnterEvent(e)
        if self._from_other_app(e) and e.isAccepted():
            e.setDropAction(Qt.CopyAction)
            e.accept()

    def dragMoveEvent(self, e) -> None:
        super().dragMoveEvent(e)
        if self._from_other_app(e) and e.isAccepted():
            e.setDropAction(Qt.CopyAction)
            e.accept()

    def dragLeaveEvent(self, e) -> None:
        self.drag_outside = True
        super().dragLeaveEvent(e)

    def dropEvent(self, e) -> None:
        self.dropped_inside = True
        external = self._from_other_app(e)
        if external:
            e.setDropAction(Qt.CopyAction)
        super().dropEvent(e)
        # Qt's handler ends with acceptProposedAction(), which would turn this back into the
        # file manager's "move"; the answer the file manager sees is what's set last.
        if external and e.isAccepted():
            e.setDropAction(Qt.CopyAction)
            e.accept()

    def keyPressEvent(self, e) -> None:
        if self.state() == QAbstractItemView.EditingState:
            super().keyPressEvent(e)
            return
        key, mods = e.key(), e.modifiers()
        if key in (Qt.Key_Return, Qt.Key_Enter):
            self.open_requested.emit()
            return
        if key == Qt.Key_Delete:
            self.delete_requested.emit()
            return
        if key == Qt.Key_Escape:
            self.escape.emit()
            return
        if key == Qt.Key_Space and not mods & (Qt.ControlModifier | Qt.ShiftModifier | Qt.AltModifier):
            if not e.isAutoRepeat():
                self.preview_requested.emit()
            return
        text = e.text()
        if (self.quick_search_enabled and text and text.isprintable() and not text.isspace()
                and not mods & (Qt.ControlModifier | Qt.MetaModifier | Qt.AltModifier)):
            self.type_to_search.emit(text)
            return
        super().keyPressEvent(e)


class BrowserWindow(QMainWindow):
    show_transfers = Signal()
    show_log = Signal()
    show_settings = Signal()
    deep_search = Signal(str)
    compare = Signal(str, str, bool)            # path, name, is it a folder
    check_for_updates = Signal()
    import_settings = Signal()
    export_settings = Signal()
    show_about = Signal()

    def __init__(self, conn: Connection, settings: Settings, transfers: TransferManager, sizes: FolderSizes,
                 sharing: SynologySharing, preview: Preview) -> None:
        super().__init__()
        self.conn, self.settings, self.tm = conn, settings, transfers
        self.sizes, self.sharing, self.preview = sizes, sharing, preview
        self.hidden = settings.hidden()
        self.just_copied = ""           # path of the item whose link was copied just now
        self._busy_count = 0
        self.quit_without_asking = False
        self.setWindowTitle("nasse-browser")
        self.resize(1000, 640)
        self.setAcceptDrops(True)   # only to notice drags leaving the window (see dragEnterEvent)

        self.model = RemoteModel(conn, sizes)
        self.proxy = FilterProxy(self.model)
        self.proxy.set_hidden(settings.active_hidden())
        self.links = ShareLinks(self, sharing, self._set_busy, self._link_copied)
        self._expanded_before_search: list[str] | None = None
        self._expand_generation = 0

        self._build_tree()
        self._build_search_bar()
        central = QWidget()
        lay = QVBoxLayout(central)
        lay.setContentsMargins(0, 0, 0, 0)
        lay.setSpacing(0)
        lay.addWidget(self.tree, 1)
        self.placeholder = QLabel()
        self.placeholder.setAlignment(Qt.AlignCenter)
        self.placeholder.setWordWrap(True)
        self.placeholder.setTextInteractionFlags(Qt.TextSelectableByMouse)
        self.placeholder_buttons = QWidget()
        pb = QHBoxLayout(self.placeholder_buttons)
        pb.addStretch()
        self.try_again = QPushButton("Try Again")
        self.open_settings_btn = QPushButton("Settings…")
        pb.addWidget(self.try_again)
        pb.addWidget(self.open_settings_btn)
        pb.addStretch()
        lay.addWidget(self.placeholder, 1)
        lay.addWidget(self.placeholder_buttons)
        lay.addSpacing(24)
        self.setCentralWidget(central)

        self._build_actions()
        self._build_menus()
        self._build_toolbar()
        self._build_status_bar()

        self.try_again.clicked.connect(lambda: conn.connect_server())
        self.open_settings_btn.clicked.connect(self.show_settings)
        conn.state_changed.connect(self._on_state)
        conn.health_changed.connect(self._update_pill)
        conn.health_changed.connect(self._update_status)
        conn.vpn.changed.connect(self._update_pill)
        conn.connected.connect(self._on_connected)
        transfers.totals_changed.connect(self._update_transfer_summary)
        transfers.totals_changed.connect(self._update_status)
        transfers.connection_restored.connect(self.refresh_all)
        settings.changed.connect(self._on_setting)
        sizes.changed.connect(self._update_status)
        sizes.problem.connect(lambda path, text: self._error(f"Could not calculate the size of “{rname(path)}”", text))
        sharing.changed.connect(self._on_sharing)
        sharing.shared_changed.connect(self.tree.viewport().update)
        self.popup = StatusPopup(conn, transfers, sharing, self)
        self.popup.show_settings.connect(self.show_settings)
        self._on_state(conn.state)
        self._on_sharing()

    # ================================================================ construction

    def _build_tree(self) -> None:
        t = RemoteTree()
        t.setModel(self.proxy)
        t.setSortingEnabled(True)
        t.sortByColumn(NAME, Qt.AscendingOrder)
        t.setAlternatingRowColors(True)
        t.setUniformRowHeights(True)
        t.setSelectionMode(QAbstractItemView.ExtendedSelection)
        t.setSelectionBehavior(QAbstractItemView.SelectRows)
        t.setDragDropMode(QAbstractItemView.DragDrop)
        t.setDefaultDropAction(Qt.MoveAction)
        t.setDropIndicatorShown(True)
        t.setAutoExpandDelay(700)    # hover over a folder while dragging to open it
        t.setEditTriggers(QAbstractItemView.EditKeyPressed | QAbstractItemView.SelectedClicked)
        t.setContextMenuPolicy(Qt.CustomContextMenu)
        t.setIconSize(QSize(18, 18))
        h = t.header()
        h.setStretchLastSection(False)
        h.setSectionResizeMode(NAME, QHeaderView.Stretch)
        for col, width in ((DATE, 170), (SIZE, 90), (KIND, 150)):
            h.setSectionResizeMode(col, QHeaderView.Interactive)
            t.setColumnWidth(col, width)
        t.quick_search_enabled = self.settings.get("quick_search")

        t.setItemDelegate(ItemDelegate(self))
        t.preview_requested.connect(lambda: self.preview.toggle(self._preview_file(), t))
        t.customContextMenuRequested.connect(self._context_menu)
        t.doubleClicked.connect(self._double_clicked)
        t.type_to_search.connect(self.begin_quick_search)
        t.open_requested.connect(self.open_selection)
        t.delete_requested.connect(self.delete_selection)
        t.escape.connect(self.end_quick_search)
        t.dragged_out.connect(self._dragged_out)
        t.expanded.connect(lambda _: self.sharing.refresh_shared())
        t.selectionModel().selectionChanged.connect(lambda *_: self._update_status())
        t.selectionModel().currentChanged.connect(lambda *_: self.preview.selection_changed(self._preview_file(), t))
        self.model.rename_requested.connect(self.rename)
        self.model.drop_remote.connect(self.transfer_remote)
        self.model.drop_local.connect(self.upload)
        self.model.load_failed.connect(lambda node, msg: self._show_error_text(msg))
        self.model.loading_changed.connect(lambda busy: self._set_busy(+1 if busy else -1))
        self.model.rowsInserted.connect(lambda *_: self._update_status())
        self.tree = t

    def _build_search_bar(self) -> None:
        """The always-visible search field in the toolbar: filters the opened folders by name."""
        self.search_field = QLineEdit()
        self.search_field.setPlaceholderText("Filter · Enter: Deep Search")
        self.search_field.setToolTip("Filter the opened folders by name (Ctrl+F; typing in the list starts here too). "
                                     "Enter searches the whole server (Deep Search, Ctrl+Shift+F). "
                                     "Down arrow moves to the list, Esc clears.")
        self.search_field.setClearButtonEnabled(True)
        self.search_field.addAction(theme_icon("edit-find", QStyle.SP_FileDialogContentsView),
                                    QLineEdit.LeadingPosition)
        self.search_field.setFixedWidth(260)
        self.search_field.textChanged.connect(self._apply_quick_search)
        self.search_field.returnPressed.connect(lambda: self.deep_search.emit(self.search_field.text().strip()))
        self.search_field.installEventFilter(self)

    def eventFilter(self, obj, e) -> bool:
        if obj is self.search_field and e.type() == e.Type.KeyPress:
            if e.key() == Qt.Key_Escape:
                self.end_quick_search()
                return True
            if e.key() == Qt.Key_Down:
                self._focus_first_match()
                return True
        return super().eventFilter(obj, e)

    def _act(self, text: str, slot, shortcut=None, icon: QIcon | None = None) -> QAction:
        a = QAction(text, self)
        if shortcut:
            a.setShortcut(QKeySequence(shortcut))
            a.setShortcutContext(Qt.WindowShortcut)
        if icon is not None:
            a.setIcon(icon)
        a.triggered.connect(lambda *_: slot())
        return a

    def _toggle(self, text: str, key: str, shortcut=None) -> QAction:
        a = self._act(text, lambda: self.settings.set(key, a.isChecked()), shortcut)
        a.setCheckable(True)
        a.setChecked(self.settings.get(key))
        self.settings.changed.connect(lambda k: k == key and a.setChecked(self.settings.get(key)))
        return a

    def _build_actions(self) -> None:
        self.a_new_folder = self._act("New Folder", self.new_folder, "Ctrl+Shift+N",
                                      theme_icon("folder-new", QStyle.SP_FileDialogNewFolder))
        self.a_upload = self._act("Upload Files…", lambda: self.choose_and_upload(False), "Ctrl+U",
                                  theme_icon("document-send", QStyle.SP_ArrowUp))
        self.a_upload_dir = self._act("Upload Folder…", lambda: self.choose_and_upload(True), "Ctrl+Shift+U")
        self.a_download = self._act("Download", self.download_selection, "Ctrl+D",
                                    theme_icon("document-save", QStyle.SP_ArrowDown))
        self.a_download_to = self._act("Download To…", self.download_selection_to, "Ctrl+Shift+D")
        self.a_open_player = self._act("Open in Media Player", lambda: self.open_in_player(self.selected()),
                                       "Ctrl+Return", theme_icon("media-playback-start", QStyle.SP_MediaPlay))
        self.a_open_default = self._act("Open with Default App", lambda: self.open_with_default(self.selected()))
        self.a_rename = self._act("Rename", self.begin_rename, "F2")
        self.a_delete = self._act("Delete…", self.delete_selection, None,
                                  theme_icon("edit-delete", QStyle.SP_TrashIcon))
        self.a_compare = self._act("Compare && Verify…", self.compare_selection)
        self.a_share = self._act("Share…", self.share_selection)
        self.a_import = self._act("Import Settings…", self.import_settings.emit)
        self.a_export = self._act("Export Settings…", self.export_settings.emit)
        self.a_updates = self._act("Check for Updates…", self.check_for_updates.emit)
        self.a_about = self._act("About nasse-browser", self.show_about.emit)
        self.a_quit = self._act("Quit", lambda: self.close_app(), "Ctrl+Q")
        self.a_settings = self._act("Settings…", self.show_settings.emit, "Ctrl+,",
                                    theme_icon("preferences-system", QStyle.SP_FileDialogDetailedView))
        self.a_quick = self._act("Search", lambda: self.begin_quick_search(""), "Ctrl+F")
        self.a_deep = self._act("Deep Search…", lambda: self.deep_search.emit(self.search_field.text().strip()),
                                "Ctrl+Shift+F", theme_icon("system-search", QStyle.SP_FileDialogContentsView))
        self.a_refresh = self._act("Refresh", self.refresh_all, QKeySequence.Refresh,
                                   theme_icon("view-refresh", QStyle.SP_BrowserReload))
        self.a_reconnect = self._act("Reconnect", self.sharing.reconnect, "Ctrl+Shift+R",
                                     theme_icon("network-connect", QStyle.SP_ComputerIcon))
        self.a_reconnect.setToolTip("Reconnect to the server (Ctrl+Shift+R)")
        self.a_expand = self._act("Expand Selected Folder and Subfolders",
                                  lambda: [self.expand_tree(n) for n in self.selected()[:1]])
        self.a_collapse = self._act("Collapse Selected Folder and Subfolders",
                                    lambda: [self.collapse_tree(n) for n in self.selected()[:1]])
        self.a_expand_all = self._act("Expand All Folders", lambda: self.expand_tree(None), "Ctrl+Alt+Right")
        self.a_collapse_all = self._act("Collapse All Folders", lambda: self.collapse_tree(None), "Ctrl+Alt+Left")
        self.a_show_hidden = self._toggle("Show Hidden Items", "show_hidden", "Ctrl+Shift+.")
        self.a_link_symbols = self._toggle("Show Link Symbols on Shared Items", "show_link_symbols")
        self.a_transfers = self._act("Transfers", self.show_transfers.emit, "Ctrl+Shift+T",
                                     theme_icon("network-transmit-receive", QStyle.SP_DriveNetIcon))
        self.a_log = self._act("Log", self.show_log.emit, "Ctrl+Shift+L")
        self.close_app = self.close

    def _build_menus(self) -> None:
        mb = self.menuBar()
        m = mb.addMenu("&File")
        for a in (self.a_new_folder, self.a_upload, self.a_upload_dir, None, self.a_download, self.a_download_to,
                  self.a_compare, self.a_share, None, self.a_open_player, self.a_open_default, None, self.a_rename,
                  self.a_delete, None, self.a_quit):
            m.addSeparator() if a is None else m.addAction(a)
        e = mb.addMenu("&Edit")
        for a in (self.a_settings, None, self.a_import, self.a_export):
            e.addSeparator() if a is None else e.addAction(a)
        v = mb.addMenu("&View")
        for a in (self.a_quick, self.a_deep, None, self.a_expand, self.a_collapse, self.a_expand_all, self.a_collapse_all,
                  None, self.a_refresh, self.a_reconnect, None, self.a_show_hidden, self.a_link_symbols):
            v.addSeparator() if a is None else v.addAction(a)
        w = mb.addMenu("&Window")
        w.addAction(self.a_transfers)
        w.addAction(self.a_log)
        h = mb.addMenu("&Help")
        h.addAction(self.a_updates)
        h.addAction(self.a_about)

    def _build_toolbar(self) -> None:
        tb = QToolBar("Main")
        tb.setMovable(False)
        tb.setIconSize(QSize(20, 20))
        tb.setToolButtonStyle(Qt.ToolButtonIconOnly)
        self.addToolBar(tb)

        self.pill = QToolButton()
        self.pill.setToolButtonStyle(Qt.ToolButtonTextBesideIcon)
        self.pill.setAutoRaise(True)
        self.pill.setToolTip("Server connection: click for details")
        self.pill.clicked.connect(lambda: self.popup.open_below(self.pill))
        tb.addWidget(self.pill)
        spacer = QWidget()
        spacer.setSizePolicy(QSizePolicy.Expanding, QSizePolicy.Preferred)
        tb.addWidget(spacer)
        self.search_action = tb.addWidget(self.search_field)
        self.search_action.setVisible(self.settings.get("quick_search"))
        gap = QWidget()
        gap.setFixedWidth(6)
        tb.addWidget(gap)
        tb.addAction(self.a_refresh)
        tb.addAction(self.a_reconnect)
        tb.addAction(self.a_transfers)
        tb.addAction(self.a_settings)
        self.search_field.setFont(self.pill.font())     # the same text size as the connection status
        self.toolbar = tb

    def _build_status_bar(self) -> None:
        sb = self.statusBar()
        self.status_label = QLabel()
        self.status_label.setTextInteractionFlags(Qt.TextSelectableByMouse)
        self.busy = QProgressBar()
        self.busy.setRange(0, 0)
        self.busy.setMaximumWidth(80)
        self.busy.setMaximumHeight(10)
        self.busy.setTextVisible(False)
        self.busy.hide()
        self.read_only_label = QLabel("🔒 Read-only")
        self.read_only_label.setStyleSheet("color: #d97706;")
        self.read_only_label.setToolTip(
            "<b>Read-only mode is on</b><br>Files on the server can’t be deleted, renamed, moved, copied or replaced, "
            "and folders can’t be created. You can still download, and upload new files after confirming.<br>"
            "Turn it off in Settings → Browser.")
        self.transfer_button = QPushButton()
        self.transfer_button.setFlat(True)
        self.transfer_button.clicked.connect(self.show_transfers)
        sb.addWidget(self.busy)
        sb.addWidget(self.status_label, 1)
        sb.addPermanentWidget(self.read_only_label)
        sb.addPermanentWidget(self.transfer_button)
        self.read_only_label.setVisible(self.settings.get("read_only"))
        self.transfer_button.hide()

    # ================================================================ connection state

    def _on_state(self, state: str) -> None:
        connected = state == CONNECTED
        self.tree.setVisible(connected)
        self.placeholder.setVisible(state in (FAILED, NOT_CONFIGURED, DISCONNECTED))
        self.placeholder_buttons.setVisible(state in (FAILED, NOT_CONFIGURED, DISCONNECTED))
        self.try_again.setVisible(state in (FAILED, DISCONNECTED))
        self.try_again.setText("Connect" if state == DISCONNECTED else "Try Again")
        if state == DISCONNECTED:
            self.placeholder.setText(f"<b>Disconnected</b><br><br>You disconnected from {self.conn.server.display_name}. "
                                     "nasse-browser doesn’t reconnect by itself until you connect again.")
        elif state == FAILED:
            note = "\n\nTrying again automatically…" if self.conn.retrying else ""
            self.placeholder.setText(f"<b>Can’t Connect</b><br><br>{self.conn.error}{note}".replace("\n", "<br>"))
        elif state == NOT_CONFIGURED:
            self.placeholder.setText("<b>No Server Configured</b><br><br>Enter your server address and login in Settings.")
        if not connected:
            self.model.reset()
        for a in (self.a_new_folder, self.a_upload, self.a_upload_dir, self.a_refresh, self.a_quick, self.a_deep,
                  self.a_expand_all, self.a_collapse_all):
            a.setEnabled(connected)
        self.a_reconnect.setEnabled(self.conn.can_reconnect)
        self._apply_read_only()
        self.search_field.setEnabled(connected)
        self.setWindowTitle(f"nasse-browser — {self.conn.server.display_name}" if self.conn.server.is_complete
                            else "nasse-browser")
        self._update_pill()
        self._update_status()

    def _on_connected(self) -> None:
        self.model.reset()
        self.status_label.setStyleSheet("")
        self.model.load(self.model.root)

    def _update_pill(self) -> None:
        c = self.conn
        host = c.server.account_name       # "anna @ Home server"
        offline = c.is_connected and (not c.reachable or self.tm.waiting_for_connection)
        if c.vpn.is_up:
            host = "🔒 " + host            # connected through the VPN
        if c.state == DISCONNECTED:
            color, text = "#9ca3af", f"{host} · disconnected"
        elif offline:
            color, text = "#dc2626", f"{host} · offline"
        elif c.vpn.problem and c.state != FAILED:
            color, text = "#d97706", f"{host} · VPN: {c.vpn.state_text()}"
        elif c.state == CONNECTED:
            color, text = "#16a34a", f"{host} · online"
        elif c.state == CONNECTING:
            color, text = "#eab308", f"Connecting to {c.server.display_name}…"
        elif c.state == FAILED:
            color, text = "#dc2626", f"{host} · not connected"
        else:
            color, text = "#9ca3af", "No server"
        self.pill.setIcon(_dot(color))
        self.pill.setText(text)
        self._set_grayed(offline)

    def _set_grayed(self, grayed: bool) -> None:
        """Grays out the list while the server is offline (the app keeps trying by itself)."""
        if grayed == (self.tree.viewport().graphicsEffect() is not None):
            return
        if grayed:
            effect = QGraphicsOpacityEffect(self.tree.viewport())
            effect.setOpacity(0.4)
            self.tree.viewport().setGraphicsEffect(effect)
        else:
            self.tree.viewport().setGraphicsEffect(None)

    def _on_sharing(self) -> None:
        """Sharing is only there with a Synology NAS."""
        self.a_share.setVisible(self.sharing.is_synology)
        self.a_link_symbols.setVisible(self.sharing.is_synology)

    def _set_busy(self, change: int) -> None:
        self._busy_count += change
        self.busy.setVisible(self._busy_count > 0)

    def _link_copied(self, path: str) -> None:
        """A checkmark in the list for a moment."""
        self.just_copied = path
        self.tree.viewport().update()

        def over():
            if self.just_copied == path:
                self.just_copied = ""
                self.tree.viewport().update()

        QTimer.singleShot(1500, over)

    def shared_mark(self, node: Node) -> bool | None:
        """What the link symbol shows: None for none (not shared, or hidden in the View menu)."""
        return self.sharing.shared_state(node.path) if self.settings.get("show_link_symbols") else None

    def is_hidden(self, node: Node) -> bool:
        """It, or a folder it's in, would be hidden."""
        while not node.is_root:
            if self.hidden.contains(node.name, node.path, node.is_dir):
                return True
            node = node.parent
        return False

    def _update_transfer_summary(self) -> None:
        n = self.tm.active_count + self.tm.stream_count
        self.transfer_button.setVisible(n > 0)
        if self.tm.waiting_for_connection:
            self.transfer_button.setText("Transfers waiting for the connection")
        elif n:
            self.transfer_button.setText(f"{self.tm.active_summary} · " + (
                "verifying…" if self.tm.only_verifying else fmt_speed_fixed(self.tm.total_speed)))
        self.a_transfers.setText(f"Transfers ({n})" if n else "Transfers")
        self._update_pill()

    def _on_setting(self, key: str) -> None:
        if key in ("hide_enabled", "hide_patterns", "hidden_folders", "show_hidden"):
            self.hidden = self.settings.hidden()
            self.proxy.set_hidden(self.settings.active_hidden())
            self.tree.viewport().update()
            self._update_status()
        elif key == "show_link_symbols":
            self.tree.viewport().update()
        elif key == "quick_search":
            on = self.settings.get("quick_search")
            self.tree.quick_search_enabled = on
            self.a_quick.setEnabled(on and self.conn.is_connected)
            self.search_action.setVisible(on)
            if not on:
                self.end_quick_search()
        elif key == "read_only":
            self._apply_read_only()
        elif key == "server":
            self._on_state(self.conn.state)

    # ================================================================ read-only mode

    @property
    def read_only(self) -> bool:
        return self.settings.get("read_only")

    def _apply_read_only(self) -> None:
        """Grays out what read-only mode blocks: everything that changes the server except uploads."""
        on, n = self.read_only, len(self.selected())
        self.read_only_label.setVisible(on)
        self.model.names_editable = not on
        self.a_new_folder.setEnabled(self.conn.is_connected and not on)
        self.a_rename.setEnabled(n == 1 and not on)
        self.a_delete.setEnabled(n > 0 and not on)

    def _changes_allowed(self) -> bool:
        if self.read_only:
            self.statusBar().showMessage("Read-only mode is on: files on the server can’t be changed "
                                         "(Settings → Browser).", 5000)
        return not self.read_only

    # ================================================================ selection & status

    def selected(self) -> list[Node]:
        rows = self.tree.selectionModel().selectedRows(NAME)
        return [self.proxy.node(i) for i in rows]

    @staticmethod
    def top_level(nodes: list[Node]) -> list[Node]:
        dirs = [n.path for n in nodes if n.is_dir]
        return [n for n in nodes if not any(d != n.path and rwithin(n.path, d) for d in dirs)]

    def target_folder(self) -> Node:
        sel = self.selected()
        if len(sel) == 1:
            return sel[0] if sel[0].is_dir else (sel[0].parent or self.model.root)
        return self.model.root

    def _show_error_text(self, msg: str) -> None:
        self.status_label.setText(msg)
        self.status_label.setStyleSheet("color: #dc2626;")

    def _update_status(self) -> None:
        self.status_label.setStyleSheet("")
        if not self.conn.is_connected:
            self.status_label.setText("")
            return
        if self.tm.waiting_for_connection:
            self.status_label.setText("Connection to the server lost. Transfers resume automatically when it’s back.")
            self.status_label.setStyleSheet("color: #dc2626;")
            return
        if not self.conn.reachable:
            self.status_label.setText("The server isn’t answering. Checking again every few seconds…")
            self.status_label.setStyleSheet("color: #dc2626;")
            return
        sel = self.selected()
        enabled = bool(sel)
        for a in (self.a_download, self.a_download_to, self.a_open_default):
            a.setEnabled(enabled)
        self.a_delete.setEnabled(enabled and not self.read_only)
        self.a_open_player.setEnabled(any(not n.is_dir for n in sel))
        self.a_compare.setEnabled(len(sel) == 1)
        self.a_share.setEnabled(len(sel) == 1)
        for a in (self.a_expand, self.a_collapse):
            a.setEnabled(len(sel) == 1 and sel[0].is_dir)
        self.a_rename.setEnabled(len(sel) == 1 and not self.read_only)
        q = self.proxy.query
        if q and not sel:
            n = self._count_matches(QModelIndex())
            self.status_label.setText(f"{n} match{'es' if n != 1 else ''} for “{self.search_field.text().strip()}” "
                                      "in opened folders · Enter searches the whole server")
        elif not sel:
            n = self.proxy.rowCount()
            self.status_label.setText(f"{n} item{'s' if n != 1 else ''} in {self.conn.server.url}")
        elif len(sel) == 1:
            n = sel[0]
            parts = [n.name]
            parts.append(kind(n.name, n.is_dir))
            if n.is_dir:
                if n.children is not None:
                    shown = self.proxy.rowCount(self.proxy.index_for(n))
                    parts.append(fmt_count(shown, "item"))
                size = self.sizes.size(n.path)
                if size:
                    parts.append(f"{fmt_bytes(size.bytes)} in {fmt_count(size.files, 'file')}")
            else:
                parts.append(fmt_bytes(n.size))
            if n.mtime:
                parts.append("Modified " + fmt_date(n.mtime))
            self.status_label.setText("  ·  ".join(parts))
        else:
            files = [n for n in sel if not n.is_dir]
            total = sum(max(0, n.size) for n in files)
            text = f"{len(sel)} items selected"
            if files:
                text += f"  ·  {fmt_bytes(total)} in {len(files)} file{'s' if len(files) != 1 else ''}"
            self.status_label.setText(text)

    def _count_matches(self, parent: QModelIndex) -> int:
        n = 0
        for r in range(self.proxy.rowCount(parent)):
            idx = self.proxy.index(r, 0, parent)
            if self.proxy.matches(self.proxy.node(idx)):
                n += 1
            n += self._count_matches(idx)
        return n

    # ================================================================ quick search

    def begin_quick_search(self, text: str) -> None:
        """Typing in the list (or Ctrl+F with no text): the search field takes the focus."""
        if not self.settings.get("quick_search") or not self.conn.is_connected:
            return
        self.search_field.setFocus()
        if text:
            self.search_field.setText(self.search_field.text() + text)
            self.search_field.end(False)
        else:
            self.search_field.selectAll()

    def end_quick_search(self) -> None:
        """Clears the filter and gives the focus back to the list."""
        if self.search_field.text():
            self.search_field.clear()   # → _apply_quick_search("")
        self.tree.setFocus()

    def _apply_quick_search(self, text: str) -> None:
        if text.strip() and self._expanded_before_search is None:
            self._expanded_before_search = self._expanded_paths()   # restored when the filter is cleared
        self.proxy.set_query(text)
        if self.proxy.query:
            self._expand_matches(QModelIndex())
        elif self._expanded_before_search is not None:
            self.tree.collapseAll()
            for p in self._expanded_before_search:
                node = self.model.find(p)
                if node is not None and node.children is not None:
                    self.tree.expand(self.proxy.index_for(node))
            self._expanded_before_search = None
        self._update_status()

    def _expand_matches(self, parent: QModelIndex) -> None:
        """Opens loaded folders that contain matches (not folders that only match by name)."""
        for r in range(self.proxy.rowCount(parent)):
            idx = self.proxy.index(r, 0, parent)
            node = self.proxy.node(idx)
            if node.is_dir and node.children is not None and self.proxy.rowCount(idx) > 0 \
                    and not self.proxy.matches(node):
                self.tree.expand(idx)
                self._expand_matches(idx)

    def _focus_first_match(self) -> None:
        self.tree.setFocus()
        if self.tree.selectionModel().hasSelection():
            return
        stack = [QModelIndex()]
        while stack:
            parent = stack.pop(0)
            for r in range(self.proxy.rowCount(parent)):
                idx = self.proxy.index(r, 0, parent)
                if not self.proxy.query or self.proxy.matches(self.proxy.node(idx)):
                    self.tree.setCurrentIndex(idx)
                    self.tree.scrollTo(idx)
                    return
                stack.append(idx)

    def _expanded_paths(self) -> list[str]:
        out: list[str] = []

        def walk(parent: QModelIndex):
            for r in range(self.proxy.rowCount(parent)):
                idx = self.proxy.index(r, 0, parent)
                if self.tree.isExpanded(idx):
                    out.append(self.proxy.node(idx).path)
                    walk(idx)

        walk(QModelIndex())
        return out

    # ================================================================ loading, refresh, expand

    def refresh(self, path: str, subfolders: bool = False) -> None:
        """`subfolders`: also those in it, e.g. after merging into it."""
        node = self.model.find(path)
        if node is None or not node.is_dir or (node.children is None and not node.loading):
            return
        if subfolders:
            self._refresh_tree(node)
        else:
            self.model.load(node, changed=True)

    def refresh_all(self) -> None:
        if not self.conn.is_connected:
            return
        self.sharing.refresh_shared()
        self._refresh_tree(self.model.root)

    def _refresh_tree(self, top: Node) -> None:
        """Lists a folder and the open ones in it again. The closed ones reload when they're next opened."""
        expanded = set(self._expanded_paths())

        def walk(node: Node):
            if not node.is_root and node.path not in expanded and not node.loading:
                self.model.forget_children(node)
                return
            self.model.load(node, changed=True)
            for c in node.children or []:
                if c.is_dir and (c.children is not None or c.loading):
                    walk(c)

        walk(top)

    def collapse_tree(self, node: Node | None) -> None:
        self._expand_generation += 1   # stops an expansion in progress
        if node is None:
            self.tree.collapseAll()
            return
        idx = self.proxy.index_for(node)
        self.tree.collapse(idx)

        def walk(i: QModelIndex):
            for r in range(self.proxy.rowCount(i)):
                c = self.proxy.index(r, 0, i)
                self.tree.collapse(c)
                walk(c)

        walk(idx)

    def expand_tree(self, node: Node | None) -> None:
        """Expands a folder and all folders inside it, listing unopened ones level by level,
        and stops after EXPAND_LIMIT folders so a huge server isn't crawled by accident."""
        self._expand_generation += 1
        gen = self._expand_generation
        state = {"listed": 0}

        def do_level(level: list[Node]):
            if gen != self._expand_generation or not level:
                return
            unloaded = [n for n in level if n.children is None]
            stopped = False
            if state["listed"] + len(unloaded) > EXPAND_LIMIT:
                unloaded = unloaded[:max(0, EXPAND_LIMIT - state["listed"])]
                stopped = True
            pending = {"n": len(unloaded)}

            def after_loads():
                if gen != self._expand_generation:
                    return
                state["listed"] += len(unloaded)
                for n in level:
                    if not n.is_root and n.children is not None:
                        self.tree.expand(self.proxy.index_for(n))
                if stopped:
                    QMessageBox.information(self, "Expand", f"Stopped after opening {EXPAND_LIMIT} folders. "
                                            "Expand deeper folders one at a time, or choose Expand again.")
                    return
                nxt = []
                for n in level:
                    idx = self.proxy.index_for(n) if not n.is_root else QModelIndex()
                    for r in range(self.proxy.rowCount(idx)):
                        c = self.proxy.node(self.proxy.index(r, 0, idx))
                        if c.is_dir:
                            nxt.append(c)
                do_level(nxt)

            if not unloaded:
                after_loads()
                return

            def one_done(_ok):
                pending["n"] -= 1
                if pending["n"] == 0:
                    after_loads()

            for n in unloaded:
                self.model.load(n, one_done)

        do_level([node or self.model.root])

    def reveal(self, path: str, activate: bool) -> None:
        """Opens the folders leading to `path`, then selects and scrolls to it."""
        if not self.conn.is_connected:
            return
        self.end_quick_search()
        parts = [p for p in path.split("/") if p]
        if not parts:
            return

        def select(folder: Node, retried: bool = False):
            item = next((c for c in folder.children or [] if c.name == parts[-1]), None)
            if item is None and not retried:
                self.model.load(folder, lambda ok: select(folder, True))
                return
            if item is None:
                return
            idx = self.proxy.index_for(item)
            if not idx.isValid():
                return   # hidden by the name filter
            self.tree.selectionModel().setCurrentIndex(
                idx, QItemSelectionModel.ClearAndSelect | QItemSelectionModel.Rows)
            self.tree.scrollTo(idx, QAbstractItemView.PositionAtCenter)
            if activate:
                self.show()
                self.raise_()
                self.activateWindow()
                self.tree.setFocus()
            elif not self.isVisible():
                self.show()

        def step(folder: Node, i: int, retried: bool = False):
            if folder.children is None:
                self.model.load(folder, lambda ok: step(folder, i, retried))
                return
            if i == len(parts) - 1:
                select(folder)
                return
            child = next((c for c in folder.children if c.is_dir and c.name == parts[i]), None)
            if child is None:
                if not retried:
                    self.model.load(folder, lambda ok: step(folder, i, True))
                return

            def go(_ok=True):
                self.tree.expand(self.proxy.index_for(child))
                step(child, i + 1)

            if child.children is None:
                self.model.load(child, go)
            else:
                go()

        step(self.model.root, 0)

    # ================================================================ context menu & opening

    def _context_menu(self, pos) -> None:
        if not self.conn.is_connected:
            return
        idx = self.tree.indexAt(pos)
        self.context_menu(self.selected() if idx.isValid() else []).exec(self.tree.viewport().mapToGlobal(pos))

    def context_menu(self, items: list[Node]) -> QMenu:
        m = QMenu(self)
        m.setAttribute(Qt.WA_DeleteOnClose)
        if items:
            one = items[0] if len(items) == 1 else None
            all_folders = all(n.is_dir for n in items)
            if not all_folders:
                if self.settings.get("open_mode") == "player":
                    m.addAction(self.a_open_player.icon(), "Open in Media Player", lambda: self.open_in_player(items))
                m.addAction("Open with Default App", lambda: self.open_with_default(items))
                m.addSeparator()
            m.addAction(self.a_download.icon(), "Download", lambda: self.download(self.top_level(items)))
            m.addAction("Download To…", lambda: self.download_to(self.top_level(items)))
            if one:
                m.addAction("Compare && Verify…", lambda: self.compare.emit(one.path, one.name, one.is_dir))
            if all_folders:
                paths, s = [n.path for n in items], "" if one else "s"
                if all(self.sizes.is_calculating(p) for p in paths):
                    m.addAction(f"Stop Calculating Size{s}", lambda: self.sizes.stop(paths))
                else:
                    known = all(self.sizes.size(p) for p in paths)
                    m.addAction(f"{'Update' if known else 'Get'} Folder Size{s}", lambda: self.sizes.calculate(paths))
            m.addSeparator()
            if one:
                m.addAction("Copy Local Link", lambda: self.copy_address(one))
                if self.sharing.shared_state(one.path):
                    m.addAction("Copy Public Link", lambda: self.links.copy(one.path, one.name))
                if self.sharing.is_synology:
                    m.addAction("Share…", lambda: self.links.share(one.path, one.name, one.is_dir))
                m.addSeparator()
                m.addAction("Rename", self.begin_rename).setEnabled(not self.read_only)
            if all_folders:
                folders, paths = "Folder" if one else f"{len(items)} Folders", [n.path for n in items]
                hide = not all(p in self.hidden.folders for p in paths)
                m.addAction(f"{'Hide' if hide else 'Unhide'} {folders}", lambda: self.settings.hide_folders(paths, hide))
            m.addAction(self.a_delete.icon(), "Delete…" if one else f"Delete {len(items)} Items…",
                        lambda: self.delete(self.top_level(items))).setEnabled(not self.read_only)
            m.addSeparator()
        m.addAction(self.a_new_folder)
        m.addAction(self.a_upload)
        m.addAction(self.a_upload_dir)
        return m

    def compare_selection(self) -> None:
        for n in self.selected()[:1]:
            self.compare.emit(n.path, n.name, n.is_dir)

    def share_selection(self) -> None:
        for n in self.selected()[:1]:
            self.links.share(n.path, n.name, n.is_dir)

    def _preview_file(self) -> PreviewFile | None:
        """The current file: the last clicked one, if several are selected."""
        idx = self.tree.currentIndex()
        if not idx.isValid():
            return None
        n = self.proxy.node(idx)
        return PreviewFile(n.path, n.name, n.is_dir, n.size, n.mtime)

    def _double_clicked(self, idx: QModelIndex) -> None:
        node = self.proxy.node(idx)
        if not node.is_dir:
            self._open_file(node)
        # folders: QTreeView expands/collapses them on double-click itself

    def open_selection(self) -> None:
        for n in self.selected():
            if n.is_dir:
                idx = self.proxy.index_for(n)
                self.tree.setExpanded(idx, not self.tree.isExpanded(idx))
        files = [n for n in self.selected() if not n.is_dir]
        if len(files) == 1:
            self._open_file(files[0])
        elif files:
            self.download(files)

    def _open_file(self, node: Node) -> None:
        if self.settings.get("open_mode") == "player":
            self.open_in_player([node])
        else:
            self.open_with_default([node])

    def open_in_player(self, nodes: list[Node]) -> None:
        files = [n for n in nodes if not n.is_dir]
        if not files:
            return
        cmd = self.settings.player_command()
        if not cmd:
            QMessageBox.information(self, "No media player found",
                                    "Install VLC or mpv (e.g. “sudo apt install vlc”), or set a player command in "
                                    "Settings → Browser. Opening with the default app instead.")
            self.open_with_default(files)
            return
        if not self.conn.streaming_supported:
            self.open_with_default(files)
            return

        self.tm.stream([f.path for f in files], cmd, lambda e: self._error("Could not stream", e))

    def open_with_default(self, nodes: list[Node]) -> None:
        """Downloads to a temporary folder, then opens with the desktop's default app for the type."""
        for f in [n for n in nodes if not n.is_dir]:
            directory = CACHE_DIR / "opened" / uuid.uuid4().hex
            directory.mkdir(parents=True, exist_ok=True)
            dest = directory / f.name
            self.tm.start_file_download(
                f.path, dest, on_finish=lambda ok, d=dest: ok and QDesktopServices.openUrl(QUrl.fromLocalFile(str(d))))

    def copy_address(self, node: Node) -> None:
        QGuiApplication.clipboard().setText(self.conn.server.url + "/" + url_encode_path(node.path))

    # ================================================================ downloads & uploads

    def download_selection(self) -> None:
        self.download(self.top_level(self.selected()))

    def download_selection_to(self) -> None:
        self.download_to(self.top_level(self.selected()))

    def download_to(self, nodes: list[Node]) -> None:
        if not nodes:
            return
        folder = QFileDialog.getExistingDirectory(self, "Download to", str(self.settings.download_folder()))
        if folder:
            self.download(nodes, Path(folder))

    def download(self, nodes: list[Node], folder: Path | None = None) -> None:
        """Picks "name (2)" etc. instead of overwriting. Folders that are there already can be merged or
        replaced."""
        folder = folder or self.settings.download_folder()
        folder.mkdir(parents=True, exist_ok=True)

        def existing(n: Node) -> Path | None:
            there = Path(existing_local(str(folder / n.name)))
            if there.is_symlink() and not self.settings.get("follow_links"):
                return None
            return there if n.is_dir and there.is_dir() else None

        conflicts = [n for n in nodes if existing(n)]
        choices: dict[str, str] = {}
        for i, n in enumerate(conflicts):
            box = QMessageBox(QMessageBox.Question, "Folder exists", f"A folder named “{n.name}” already exists in "
                              f"“{folder.name}” on this computer.", parent=self)
            box.setInformativeText("Merge copies only the files that aren’t there yet, and then checks that all of them are "
                                   "there. Replace also overwrites the files that are there. Keep Both downloads it as a new "
                                   "folder. Nothing is deleted.")
            merge = box.addButton("Merge", QMessageBox.AcceptRole)
            buttons = {merge: "merge", box.addButton("Replace", QMessageBox.DestructiveRole): "replace",
                       box.addButton("Keep Both", QMessageBox.ActionRole): "both"}
            box.setEscapeButton(box.addButton("Stop", QMessageBox.RejectRole))
            box.setDefaultButton(merge)
            # (Kept in a variable: Python would delete the checkbox while the dialog still shows it.)
            to_all = QCheckBox("Apply to all", box)
            if len(conflicts) > 1:
                box.setCheckBox(to_all)
            else:
                to_all.hide()
            box.exec()
            choice = buttons.get(box.clickedButton())
            if choice is None:
                return
            rest = conflicts[i:] if to_all.isChecked() else [n]
            choices.update((x.path, choice) for x in rest)
            if len(rest) > 1:
                break
        used = set()
        for n in nodes:
            choice, there = choices.get(n.path, "both"), existing(n)
            # (Of two folders with the same name, only the first one goes into the one that's there.)
            if choice != "both" and there and there not in used:
                used.add(there)
                self._start_download(n, there, choice)
            else:
                # A leftover <name>.nassepart from an interrupted download is continued, not duplicated.
                self._start_download(n, unique_path(folder, n.name, lambda p, n=n: self.tm.is_taken(p, n.path)))

    def _start_download(self, n: Node, dest: Path, existing: str = "") -> None:
        """`existing`: "merge" or "replace", for a folder that's there already."""
        copies = local_copies(dest, n.path, upload=False)
        if not n.is_dir:
            self.tm.start_file_download(n.path, dest, copies=copies)
            return
        dest.mkdir(parents=True, exist_ok=True)
        params = {"srcFs": rfs(n.path), "dstFs": str(dest), "createEmptySrcDirs": True}
        if existing:
            params["_config"] = CONFIGS[existing]
            # rclone doesn't see what's behind symbolic links on this computer, and would write through them.
            links = link_rules(symbolic_links(str(dest)))
            if links:
                params["_filter"] = {"ExcludeRule": links}
        if ignores_case(str(dest)):
            params.setdefault("_filter", {})["IgnoreCase"] = True       # see CopyPlan.runs()
        self.tm.start_job(DOWNLOAD, n.name, True, rdisplay(n.path), tilde(dest), "sync/copy", params, local_path=dest,
                          copies=copies)

    def choose_and_upload(self, folders: bool) -> None:
        if not self.conn.is_connected:
            return
        target = self.target_folder()
        if folders:
            d = QFileDialog.getExistingDirectory(self, f"Upload a folder to {rdisplay(target.path)}",
                                                 options=QFileDialog.ShowDirsOnly | link_options(self.settings))
            paths = [d] if d else []
        else:
            paths, _ = QFileDialog.getOpenFileNames(self, f"Upload files to {rdisplay(target.path)}",
                                                    options=link_options(self.settings))
        if paths:
            self.upload(paths, target.path)

    def _leave_out(self, left: list[str], others: bool, title: str, text: str, verb: str = "Upload",
                   done: str = "uploaded") -> bool:
        """Whether the user wants to go on with the others."""
        box = QMessageBox(QMessageBox.Warning, title, text, parent=self)
        box.setInformativeText(f"These won’t be {done}:\n\n" + "\n".join(f"• {p}" for p in left[:6])
                               + (f"\n• … and {len(left) - 6} more" if len(left) > 6 else ""))
        go_on = box.addButton(f"{verb} the others", QMessageBox.AcceptRole) if others else None
        box.addButton(QMessageBox.Cancel if others else QMessageBox.Ok)
        box.exec()
        return others and box.clickedButton() is go_on

    def upload(self, paths: list[str], dir_path: str) -> None:
        if not self.settings.get("follow_links"):
            links = [p for p in map(Path, paths) if p.is_symlink()]
            paths = [p for p in paths if not Path(p).is_symlink()]
            if links and not self._leave_out(list(map(tilde, links)), bool(paths), "Symbolic links", "Symbolic links aren’t uploaded, because following "
                                       "them is turned off in Settings → Transfers."):
                return
        # Of items with the same name, from different folders, one would replace the other.
        by_name = {p.name: p for p in map(Path, reversed(paths))}
        local = [p for p in dict.fromkeys(map(Path, paths)) if by_name[p.name] == p]
        if not local:
            return
        left = [p for p in map(Path, paths) if p not in local]
        if left and not self._leave_out(list(map(tilde, left)), True, "Same names", "Some items have the same name. Only the first one of each name "
                                  "will be uploaded."):
            return

        def go(allowed: dict[str, tuple[str, str]]):
            for p in local:
                if p.name not in allowed:
                    continue
                name, existing = allowed[p.name]
                dest = rjoin(dir_path, name)
                # What a link points to. (rclone doesn't follow links to files.)
                source = Path(os.path.realpath(p)) if p.is_symlink() else p

                def refresh(_ok, dest=dest):
                    self.refresh(dir_path)
                    self.refresh(dest, subfolders=True)

                if p.is_dir():
                    method = "sync/copy"
                    params = {"srcFs": str(source), "dstFs": rfs(dest), "createEmptySrcDirs": True,
                              "_filter": {"ExcludeRule": [".DS_Store", "._*"]}}
                else:
                    method = "operations/copyfile"
                    params = {"srcFs": str(source.parent), "srcRemote": source.name, "dstFs": rfs(), "dstRemote": dest}
                if existing:
                    params["_config"] = CONFIGS[existing]
                self.tm.start_job(UPLOAD, p.name, p.is_dir(), tilde(p), rdisplay(dir_path), method, params,
                                  on_finish=refresh, copies=local_copies(source, dest, upload=True))

        if self.read_only:
            self._confirm_read_only_upload([p.name for p in local], dir_path, go)
        else:
            self._resolve_conflicts([(p.name, p.is_dir()) for p in local], dir_path, True, go, upload=True)

    def transfer_remote(self, items: list[tuple[str, bool]], dir_path: str, copy: bool) -> None:
        """Server-side move/copy (drag & drop inside the browser)."""
        if not self._changes_allowed():
            return
        if any(is_dir and rwithin(dir_path, path) for path, is_dir in items):
            self.statusBar().showMessage("A folder can’t be moved into itself.", 4000)
            return
        items = [(p, d) for p, d in items if rparent(p) != dir_path]
        if not items:
            return
        # Of items with the same name, from different folders, one would replace the other.
        first: dict[str, tuple[str, bool]] = {}
        for item in items:
            first.setdefault(rname(item[0]), item)
        left = [rdisplay(i[0]) for i in items if first[rname(i[0])] != i]
        verb, done = ("Copy", "copied") if copy else ("Move", "moved")
        if left and not self._leave_out(left, True, "Same names", "Some items have the same name. Only the first one of each "
                                        f"name will be {done}.", verb, done):
            return
        items = list(first.values())

        def go(allowed: dict[str, tuple[str, str]]):
            for path, is_dir in items:
                if rname(path) in allowed:
                    name, existing = allowed[rname(path)]
                    self._move_or_copy(path, is_dir, rjoin(dir_path, name), copy, existing)

        self._resolve_conflicts([(rname(p), d) for p, d in items], dir_path, copy, go)

    def _move_or_copy(self, path: str, is_dir: bool, dest: str, copy: bool, existing: str = "") -> None:
        if is_dir:
            method = "sync/copy" if copy else "sync/move"
            params = {"srcFs": rfs(path), "dstFs": rfs(dest), "createEmptySrcDirs": True}
            if not copy:
                params["deleteEmptySrcDirs"] = True
        else:
            method = "operations/copyfile" if copy else "operations/movefile"
            params = {"srcFs": rfs(), "srcRemote": path, "dstFs": rfs(), "dstRemote": dest}
        if existing:
            params["_config"] = CONFIGS[existing]
        src_dir, dst_dir = rparent(path), rparent(dest)

        def refresh(ok):
            if ok and is_dir and not copy:
                self.settings.folder_moved(path, dest)
                self.sizes.moved(path, dest)
            self.refresh(src_dir)
            if dst_dir != src_dir:
                self.refresh(dst_dir)
            if is_dir:
                self.refresh(dest, subfolders=True)

        self.tm.start_job(COPY if copy else MOVE, rname(path), is_dir, rdisplay(path), rdisplay(dest),
                          method, params, on_finish=refresh,
                          copies=Copies(Place(SERVER, path), Place(SERVER, dest)) if copy else None)

    # ================================================================ rename, delete, new folder

    def begin_rename(self) -> None:
        if not self._changes_allowed():
            return
        sel = self.tree.selectionModel().selectedRows(NAME)
        if len(sel) == 1:
            self.tree.edit(sel[0])

    def rename(self, node: Node, name: str) -> None:
        if not self._changes_allowed():
            return
        if "/" in name or name in (".", ".."):
            QMessageBox.warning(self, "Invalid name", "Names can’t contain “/”.")
            return
        if any(c is not node and nfc(c.name) == nfc(name) for c in (node.parent.children if node.parent else []) or []):
            QMessageBox.warning(self, "Name taken", f"The name “{name}” is already taken.")
            return
        client, folder = self.conn.client, rparent(node.path)
        if client is None:
            return

        def listed(entries: list[dict]) -> None:
            if any(e.get("Name") != node.name and nfc(e.get("Name") or "") == nfc(name) for e in entries):
                QMessageBox.warning(self, "Name taken", f"The name “{name}” is already taken.")
                self.refresh(folder)
            else:
                self._move_or_copy(node.path, node.is_dir, rjoin(folder, nfc(name)), False)

        # Always ask the server: the list on screen may be out of date, and the other item would be overwritten.
        run_async(lambda: client.call("operations/list", {"fs": rfs(), "remote": folder}).get("list") or [], listed,
                  lambda e: self._error("Could not rename", e))

    def delete_selection(self) -> None:
        self.delete(self.top_level(self.selected()))

    def delete(self, nodes: list[Node]) -> None:
        if not nodes or self.conn.client is None or not self._changes_allowed():
            return
        msg = f"Delete “{nodes[0].name}” from the server?" if len(nodes) == 1 else \
            f"Delete {len(nodes)} items from the server?"
        info = "This can’t be undone." + (" Folders are deleted with all their contents."
                                         if any(n.is_dir for n in nodes) else "")
        box = QMessageBox(QMessageBox.Warning, "Delete", msg, parent=self)
        box.setInformativeText(info)
        delete_btn = box.addButton("Delete", QMessageBox.DestructiveRole)
        cancel = box.addButton(QMessageBox.Cancel)
        box.setDefaultButton(cancel)
        box.exec()
        if box.clickedButton() is not delete_btn:
            return
        client = self.conn.client

        def work():
            errors, deleted = [], []
            for n in nodes:
                try:
                    if n.is_dir:
                        client.call("operations/purge", {"fs": rfs(), "remote": n.path})
                        deleted.append(n.path)
                    else:
                        client.call("operations/deletefile", {"fs": rfs(), "remote": n.path})
                except RcError as e:
                    errors.append(f"{n.name}: {e}")
            return errors, deleted

        parents = {rparent(n.path) for n in nodes}

        def done(result):
            errors, deleted = result
            for p in deleted:
                self.settings.folder_deleted(p)
                self.sizes.deleted(p)
            self.sizes.touched([n.path for n in nodes])
            for p in parents:
                self.refresh(p)
            if errors:
                QMessageBox.warning(self, "Could not delete", "\n".join(errors))

        run_async(work, done, lambda e: self._error("Could not delete", e))

    def new_folder(self) -> None:
        if not self.conn.is_connected or not self._changes_allowed():
            return
        self.end_quick_search()
        parent = self.target_folder()

        def with_children(_ok=True):
            names = {c.name for c in parent.children or []}
            name, n = "untitled folder", 2
            while name in names:
                name, n = f"untitled folder {n}", n + 1
            path = rjoin(parent.path, name)
            client = self.conn.client

            def created(_):
                if not parent.is_root:
                    self.tree.expand(self.proxy.index_for(parent))

                def select(_ok):
                    node = self.model.find(path)
                    if node is not None:
                        idx = self.proxy.index_for(node)
                        self.tree.selectionModel().setCurrentIndex(
                            idx, QItemSelectionModel.ClearAndSelect | QItemSelectionModel.Rows)
                        self.tree.scrollTo(idx)
                        self.tree.edit(idx)

                self.model.load(parent, select)

            run_async(lambda: client.call("operations/mkdir", {"fs": rfs(), "remote": path}), created,
                      lambda e: self._error("Could not create folder", e))

        if parent.children is None:
            self.model.load(parent, with_children)
        else:
            with_children()

    # ================================================================ dragging out of the window

    # The window itself takes part in the drag (without accepting drops) so the tree knows
    # whether the pointer is still over the browser, e.g. over the toolbar, or has left it.
    def dragEnterEvent(self, e) -> None:
        if e.mimeData().hasFormat(MIME_REMOTE):
            self.tree.drag_outside = False
            e.accept()
        else:
            e.ignore()

    def dragMoveEvent(self, e) -> None:
        e.ignore()   # nothing to drop on outside the file list

    def dragLeaveEvent(self, e) -> None:
        self.tree.drag_outside = True

    def dropEvent(self, e) -> None:
        self.tree.dropped_inside = True
        e.ignore()

    def _dragged_out(self, nodes: list[Node]) -> None:
        if not self.settings.get("drag_out_downloads") or not self.conn.is_connected:
            return
        items = self.top_level(nodes)
        folder = self.settings.download_folder()
        applog.log.info(f"Dragged {self._count([n.name for n in items])} out of the window: downloading to {folder}")
        self.statusBar().showMessage(f"Downloading {self._count([n.name for n in items])} to {folder}", 6000)
        self.download(items, folder)

    # ================================================================ closing

    def closeEvent(self, e) -> None:
        """Closing the browser quits the app (after a warning if transfers are running)."""
        n = 0 if self.quit_without_asking else self.conn.active_transfers()
        if n:
            box = QMessageBox(QMessageBox.Warning, "Quit",
                              f"{n} transfer{' is' if n == 1 else 's are'} still running.", parent=self)
            box.setInformativeText("Quitting stops them. Downloads continue from where they stopped when you "
                                   "download the same file again.")
            quit_btn = box.addButton("Quit Anyway", QMessageBox.DestructiveRole)
            cancel = box.addButton(QMessageBox.Cancel)
            box.setDefaultButton(cancel)
            box.exec()
            if box.clickedButton() is not quit_btn:
                e.ignore()
                return
        e.accept()
        from PySide6.QtWidgets import QApplication
        QApplication.quit()

    # ================================================================ dialogs

    @staticmethod
    def _count(names: list[str]) -> str:
        return "1 item" if len(names) == 1 else f"{len(names)} items"

    @staticmethod
    def _folder_label(dir_path: str) -> str:
        return "the top folder" if not dir_path else f"“{rdisplay(dir_path)}”"

    def _confirm_read_only_upload(self, names: list[str], dir_path: str, proceed) -> None:
        """Read-only mode: asks before adding files (Cancel is the default), then calls proceed(allowed).
        Items that already exist on the server are left out, so nothing is replaced."""
        client = self.conn.client
        if client is None:
            return

        def bullets(items: list[str]) -> str:
            more = f"\n• … and {len(items) - 6} more" if len(items) > 6 else ""
            return "\n".join(f"• {n}" for n in items[:6]) + more

        def ask(existing: set[str]) -> None:
            new = [n for n in names if nfc(n) not in existing]
            skipped = [n for n in names if nfc(n) in existing]
            note = "\n\nRead-only mode is on (Settings → Browser)."
            if not new:
                QMessageBox.information(
                    self, "Nothing to upload", f"Already in {self._folder_label(dir_path)}, and read-only mode "
                    f"doesn’t replace existing items:\n\n{bullets(skipped)}{note}")
                return
            what = "this item" if len(new) == 1 else f"these {len(new)} items"
            box = QMessageBox(QMessageBox.Warning, "Read-only mode",
                              f"Read-only mode: add {what} to the server?", parent=self)
            box.setInformativeText(
                f"Upload to {self._folder_label(dir_path)}:\n\n{bullets(new)}"
                + (f"\n\nAlready there, so not uploaded:\n\n{bullets(skipped)}" if skipped else "") + note)
            upload = box.addButton("Upload", QMessageBox.AcceptRole)
            cancel = box.addButton(QMessageBox.Cancel)
            box.setDefaultButton(cancel)
            box.exec()
            if box.clickedButton() is upload:
                proceed({n: (new_name(n, new), "") for n in new})

        # Always ask the server: the list on screen may be out of date.
        run_async(lambda: {nfc(e.get("Name") or "") for e in
                           client.call("operations/list", {"fs": rfs(), "remote": dir_path}).get("list") or []},
                  ask, lambda e: self._error("Could not check what’s already in the folder", e))

    def _resolve_conflicts(self, items: list[tuple[str, bool]], dir_path: str, can_merge: bool, proceed,
                           upload: bool = False) -> None:
        """Asks what to do with names that already exist, then calls proceed({name: (name there, "merge",
        "replace" or "")}) with the items to go ahead with. `items`: (name, is it a folder)."""
        client = self.conn.client
        if client is None:
            return

        def ask(entries: list[dict]) -> None:
            names = [n for n, _ in items]
            allowed, existing = {}, {}
            for name in names:
                # As it's written on the server: "ä" can be stored in two ways, and a folder with the other one would
                # be a second folder. (If both ways are copied at once, they stay two items.)
                new = new_name(name, names) if upload else name
                alike = sorted((e for e in entries if nfc(e.get("Name") or "") == nfc(name)), key=lambda e: e["Name"] != nfc(name))
                found = next((e for e in alike if e["Name"] == new), None)
                if found is None and alike and not has_lookalike(name, names):
                    found = alike[0]
                if found:
                    existing[name] = (found["Name"], bool(found.get("IsDir")))
                else:
                    allowed[name] = (new, "")
            self._ask_conflicts(items, existing, allowed, dir_path, can_merge, proceed)

        def on_screen(_e) -> None:
            node = self.model.find(dir_path)
            ask([{"Name": c.name, "IsDir": c.is_dir} for c in (node.children if node else None) or []])

        # Always ask the server: the list on screen may be out of date.
        run_async(lambda: client.call("operations/list", {"fs": rfs(), "remote": dir_path}).get("list") or [],
                  ask, on_screen)

    def _ask_conflicts(self, items: list[tuple[str, bool]], existing: dict[str, tuple[str, bool]],
                       allowed: dict[str, tuple[str, str]], dir_path: str, can_merge: bool, proceed) -> None:
        conflicts = [i for i in items if i[0] in existing]
        # Separate, so that replacing all files doesn't replace folders that should be merged.
        for_all: dict[bool, str] = {}
        place = "the server’s top folder" if not dir_path else f"“{rname(dir_path)}”"
        for name, is_dir in conflicts:
            there, there_is_dir = existing[name]
            merges = can_merge and is_dir and there_is_dir
            choice = for_all.get(merges)
            if choice is None:
                box = QMessageBox(QMessageBox.Question, "Item exists",
                                  f"{'A folder' if merges else 'An item'} named “{name}” already exists in {place}.",
                                  parent=self)
                box.setInformativeText(
                    "Merge copies only the files that aren’t there yet, and then checks that all of them are there. "
                    "Replace also overwrites the files that are there. Nothing is deleted." if merges else
                    "Replacing it overwrites the existing file. Folders are merged, replacing files with the same name.")
                buttons = {}
                if merges:
                    buttons[box.addButton("Merge", QMessageBox.AcceptRole)] = "merge"
                buttons[box.addButton("Replace", QMessageBox.DestructiveRole)] = "replace"
                skip = box.addButton("Skip", QMessageBox.ActionRole)
                buttons[skip] = "skip"
                stop = box.addButton("Stop", QMessageBox.RejectRole)
                box.setDefaultButton(next(iter(buttons)) if merges else skip)
                box.setEscapeButton(stop)
                to_all = QCheckBox("Apply to all", box)     # (in a variable, see download())
                if len(conflicts) > 1:
                    box.setCheckBox(to_all)
                else:
                    to_all.hide()
                box.exec()
                choice = buttons.get(box.clickedButton(), "stop")
                if to_all.isChecked():
                    for_all[merges] = choice
                    if choice != "merge":
                        for_all.setdefault(not merges, choice)
            if choice == "stop":
                return
            if choice != "skip":
                allowed[name] = (there, choice)
        proceed(allowed)

    def _error(self, title: str, e: Exception | str) -> None:
        applog.log.error(f"{title}: {e}")
        QMessageBox.warning(self, title, str(e))
