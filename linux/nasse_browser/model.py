"""The remote folder tree: lazily loaded nodes, a sortable/filterable proxy, drag & drop."""
from __future__ import annotations

import json
from datetime import datetime

from PySide6.QtCore import (QAbstractItemModel, QCollator, QMimeData, QModelIndex, QSortFilterProxyModel, QTimer,
                            Qt, Signal)

from . import applog
from .icons import file_icon, kind
from .rclone import RcError
from .util import HiddenItems, fmt_bytes, fmt_count, fmt_date, parse_rfc3339, rdisplay, rfs, rjoin, run_async

MIME_REMOTE = "application/x-nasse-remote-items"
COLUMNS = ["Name", "Date Modified", "Size", "Kind"]
NAME, DATE, SIZE, KIND = range(4)


class Node:
    __slots__ = ("name", "path", "is_dir", "size", "mtime", "parent", "children", "row", "loading", "load_again", "waiters")

    def __init__(self, name: str, path: str, is_dir: bool, size: int = -1,
                 mtime: datetime | None = None, parent: "Node | None" = None) -> None:
        self.name, self.path, self.is_dir = name, path, is_dir
        self.size, self.mtime, self.parent = size, mtime, parent
        self.children: list[Node] | None = None   # None = not loaded yet
        self.row = 0
        self.loading = False
        self.load_again = False                   # it changed while it was loading
        self.waiters: list = []                   # callbacks for when the current load finishes

    @property
    def is_root(self) -> bool:
        return self.parent is None


class RemoteModel(QAbstractItemModel):
    rename_requested = Signal(object, str)       # node, new name
    drop_remote = Signal(list, str, bool)        # [(path, is_dir)], target dir, copy
    drop_local = Signal(list, str)               # [local paths], target dir
    load_failed = Signal(object, str)            # node, message
    loading_changed = Signal(bool)

    def __init__(self, connection, sizes) -> None:
        super().__init__()
        self.conn = connection
        self.root = Node("", "", True)
        self._loading = 0
        self.names_editable = True               # off in read-only mode
        self.sizes = sizes
        sizes.changed.connect(self.repaint)

    # ---------------------------------------------------------------- tree access

    def node(self, index: QModelIndex) -> Node:
        return index.internalPointer() if index.isValid() else self.root

    def index_for(self, node: Node, column: int = 0) -> QModelIndex:
        return QModelIndex() if node.is_root else self.createIndex(node.row, column, node)

    def find(self, path: str) -> Node | None:
        cur = self.root
        for part in [p for p in path.split("/") if p]:
            nxt = next((c for c in cur.children or [] if c.name == part), None)
            if nxt is None:
                return None
            cur = nxt
        return cur

    def reset(self) -> None:
        self.beginResetModel()
        self.root = Node("", "", True)
        self.endResetModel()

    def known_size(self, n: Node) -> int:
        """Of a folder, if it was calculated; else -1."""
        if not n.is_dir:
            return n.size
        size = self.sizes.size(n.path)
        return size.bytes if size else -1

    def repaint(self) -> None:
        """What a folder's size is, or how items are marked, changed: also sorts again."""
        def walk(node: Node):
            if node.children:
                self.dataChanged.emit(self.createIndex(0, 0, node.children[0]),
                                      self.createIndex(len(node.children) - 1, len(COLUMNS) - 1, node.children[-1]))
                for c in node.children:
                    walk(c)
        walk(self.root)

    # ---------------------------------------------------------------- Qt model API

    def index(self, row: int, column: int, parent: QModelIndex = QModelIndex()) -> QModelIndex:
        p = self.node(parent)
        if p.children is None or not 0 <= row < len(p.children):
            return QModelIndex()
        return self.createIndex(row, column, p.children[row])

    def parent(self, index: QModelIndex) -> QModelIndex:  # noqa: A003 - Qt API
        if not index.isValid():
            return QModelIndex()
        n: Node = index.internalPointer()
        p = n.parent
        if p is None or p.is_root:
            return QModelIndex()
        return self.createIndex(p.row, 0, p)

    def rowCount(self, parent: QModelIndex = QModelIndex()) -> int:
        if parent.isValid() and parent.column() != 0:
            return 0
        return len(self.node(parent).children or [])

    def columnCount(self, parent: QModelIndex = QModelIndex()) -> int:
        return len(COLUMNS)

    def hasChildren(self, parent: QModelIndex = QModelIndex()) -> bool:
        n = self.node(parent)
        if not n.is_dir:
            return False
        return True if n.children is None else bool(n.children)

    def canFetchMore(self, parent: QModelIndex) -> bool:
        n = self.node(parent)
        return n.is_dir and n.children is None and not n.loading

    def fetchMore(self, parent: QModelIndex) -> None:
        self.load(self.node(parent))

    def headerData(self, section: int, orientation, role=Qt.DisplayRole):
        if orientation == Qt.Horizontal and role == Qt.DisplayRole:
            return COLUMNS[section]
        if orientation == Qt.Horizontal and role == Qt.TextAlignmentRole and section == SIZE:
            return int(Qt.AlignRight | Qt.AlignVCenter)
        return None

    def data(self, index: QModelIndex, role=Qt.DisplayRole):
        if not index.isValid():
            return None
        n: Node = index.internalPointer()
        col = index.column()
        if role == Qt.DisplayRole:
            if col == NAME:
                return n.name
            if col == DATE:
                return fmt_date(n.mtime)
            if col == SIZE:
                if n.is_dir and self.sizes.is_calculating(n.path):
                    return "Calculating…"
                size = self.known_size(n)
                return "--" if n.is_dir and size < 0 else fmt_bytes(size)
            return kind(n.name, n.is_dir)
        if role == Qt.EditRole and col == NAME:
            return n.name
        if role == Qt.DecorationRole and col == NAME:
            return file_icon(n.name, n.is_dir)
        if role == Qt.TextAlignmentRole and col == SIZE:
            return int(Qt.AlignRight | Qt.AlignVCenter)
        if role == Qt.ToolTipRole and col == NAME:
            return rdisplay(n.path)
        if role == Qt.ToolTipRole and col == SIZE and n.is_dir:
            size = self.sizes.size(n.path)
            return size and (f"{fmt_count(size.files, 'file')}, calculated {fmt_date(datetime.fromtimestamp(size.date))}"
                             + (". Something changed since; it will be updated." if size.outdated else ""))
        return None

    def flags(self, index: QModelIndex):
        base = Qt.ItemIsDropEnabled
        if not index.isValid():
            return base
        f = base | Qt.ItemIsEnabled | Qt.ItemIsSelectable | Qt.ItemIsDragEnabled
        if index.column() == NAME and self.names_editable:
            f |= Qt.ItemIsEditable
        return f

    def setData(self, index: QModelIndex, value, role=Qt.EditRole) -> bool:
        if role == Qt.EditRole and index.column() == NAME:
            new = str(value).strip()
            n: Node = index.internalPointer()
            if new and new != n.name:
                self.rename_requested.emit(n, new)
        return False  # the tree updates after the server has renamed it

    # ---------------------------------------------------------------- drag & drop

    def supportedDropActions(self):
        return Qt.CopyAction | Qt.MoveAction

    def supportedDragActions(self):
        return Qt.CopyAction | Qt.MoveAction

    def mimeTypes(self):
        return [MIME_REMOTE, "text/uri-list"]

    def mimeData(self, indexes):
        seen, items = set(), []
        for i in indexes:
            n = self.node(i)
            if not n.is_root and n.path not in seen:
                seen.add(n.path)
                items.append({"path": n.path, "dir": n.is_dir})
        md = QMimeData()
        md.setData(MIME_REMOTE, json.dumps(items).encode())
        return md

    def canDropMimeData(self, data, action, row, column, parent) -> bool:
        return data.hasFormat(MIME_REMOTE) or data.hasUrls()

    def _drop_target(self, row: int, parent: QModelIndex) -> Node:
        # On an item: row == -1, parent = item. Between items: parent = the container.
        target = self.node(parent)
        if not target.is_dir:
            target = target.parent or self.root
        return target

    def dropMimeData(self, data, action, row, column, parent) -> bool:
        target = self._drop_target(row, parent).path
        # The work (and any dialog it shows) starts after the drop has finished: some desktops,
        # Wayland especially, cancel or stall a drop whose target doesn't answer right away.
        if data.hasFormat(MIME_REMOTE):
            items = [(i["path"], i["dir"]) for i in json.loads(bytes(data.data(MIME_REMOTE)).decode())]
            copy = action == Qt.CopyAction
            QTimer.singleShot(0, lambda: self.drop_remote.emit(items, target, copy))
            return False  # never let the view remove rows itself; the tree refreshes from the server
        if data.hasUrls():
            paths = [u.toLocalFile() for u in data.urls() if u.isLocalFile()]
            if paths:
                QTimer.singleShot(0, lambda: self.drop_local.emit(paths, target))
                return True   # accepted as a copy (see RemoteTree), so the file manager knows it worked
        return False

    # ---------------------------------------------------------------- loading

    def load(self, node: Node, callback=None, changed: bool = False) -> None:
        """Lists `node` on the server and merges the result in (keeps expansion and selection).
        `callback(ok)` runs when done. `changed`: it's not the same any more as when a listing began that isn't
        done yet."""
        if callback:
            node.waiters.append(callback)
        if node.loading:
            node.load_again = node.load_again or changed
            return
        client = self.conn.client
        if client is None or not self.conn.is_connected:
            self._finish_load(node, False)
            return
        node.loading, node.load_again = True, False
        self._set_loading(+1)
        path = node.path

        def work():
            return client.call("operations/list", {"fs": rfs(), "remote": path}).get("list") or []

        def done(entries):
            node.loading = False
            self._set_loading(-1)
            if not self._attached(node):
                # The list was reset (e.g. reconnected) while this folder loaded: the node is gone,
                # and inserting rows for it would leave blank rows in the view.
                self._finish_load(node, False)
                return
            self._merge(node, entries)
            self._finish_load(node, True)
            if node.load_again:
                self.load(node)

        def failed(e):
            node.loading = False
            self._set_loading(-1)
            if not self._attached(node):
                self._finish_load(node, False)
                return
            if isinstance(e, RcError) and e.not_found and node.parent is not None:
                self.load(node.parent)       # the folder vanished: refresh its parent
            elif node.children is None:
                self._merge(node, [])
            msg = f"Could not list {rdisplay(node.path)}: {e}"
            applog.log.error(msg)
            self.load_failed.emit(node, msg)
            self._finish_load(node, False)

        run_async(work, done, failed)

    def _attached(self, node: Node) -> bool:
        """True if `node` is still part of the current tree (not of one replaced by reset())."""
        while node.parent is not None:
            node = node.parent
        return node is self.root

    def _finish_load(self, node: Node, ok: bool) -> None:
        waiters, node.waiters = node.waiters, []
        for cb in waiters:
            cb(ok)

    def _set_loading(self, delta: int) -> None:
        before = self._loading > 0
        self._loading += delta
        if (self._loading > 0) != before:
            self.loading_changed.emit(self._loading > 0)

    def _merge(self, node: Node, entries: list[dict]) -> None:
        new = []
        for e in entries:
            name = e.get("Name")
            if not name:
                continue
            is_dir = bool(e.get("IsDir"))
            new.append((name, is_dir, -1 if is_dir else int(e.get("Size") or 0), parse_rfc3339(e.get("ModTime"))))
        parent_index = self.index_for(node)

        if node.children is None:
            kids = [Node(n, rjoin(node.path, n), d, s, m, node) for n, d, s, m in new]
            for i, k in enumerate(kids):
                k.row = i
            if kids:
                self.beginInsertRows(parent_index, 0, len(kids) - 1)
                node.children = kids
                self.endInsertRows()
            else:
                node.children = []
                self.layoutChanged.emit()   # lets the view drop the expander
            return

        wanted = {(n, d): (s, m) for n, d, s, m in new}
        # Remove what is gone (from the end, so rows stay valid).
        for i in range(len(node.children) - 1, -1, -1):
            c = node.children[i]
            if (c.name, c.is_dir) not in wanted:
                self.beginRemoveRows(parent_index, i, i)
                node.children.pop(i)
                self.endRemoveRows()
        for i, c in enumerate(node.children):
            c.row = i
            s, m = wanted[(c.name, c.is_dir)]
            if (s, m) != (c.size, c.mtime):
                c.size, c.mtime = s, m
                self.dataChanged.emit(self.createIndex(i, 0, c), self.createIndex(i, len(COLUMNS) - 1, c))
        have = {(c.name, c.is_dir) for c in node.children}
        added = [Node(n, rjoin(node.path, n), d, s, m, node) for n, d, s, m in new if (n, d) not in have]
        if added:
            first = len(node.children)
            self.beginInsertRows(parent_index, first, first + len(added) - 1)
            for i, k in enumerate(added):
                k.row = first + i
                node.children.append(k)
            self.endInsertRows()

    def forget_children(self, node: Node) -> None:
        """Marks a folder as not loaded (it reloads when next opened)."""
        if not node.children:
            node.children = None
            return
        self.beginRemoveRows(self.index_for(node), 0, len(node.children) - 1)
        node.children = None
        self.endRemoveRows()


class FilterProxy(QSortFilterProxyModel):
    """Sorting (natural, like file managers), hidden-name patterns and the quick-search filter."""

    def __init__(self, source: RemoteModel) -> None:
        super().__init__()
        self.setSourceModel(source)
        self.setRecursiveFilteringEnabled(True)   # parents of matches stay visible
        self.setDynamicSortFilter(True)
        self.hidden = HiddenItems()
        self.query = ""
        self.collator = QCollator()
        self.collator.setNumericMode(True)
        self.collator.setCaseSensitivity(Qt.CaseInsensitive)

    def source(self) -> RemoteModel:
        return self.sourceModel()  # type: ignore[return-value]

    def node(self, proxy_index: QModelIndex) -> Node:
        return self.source().node(self.mapToSource(proxy_index))

    def index_for(self, node: Node) -> QModelIndex:
        return self.mapFromSource(self.source().index_for(node))

    def set_hidden(self, hidden: HiddenItems) -> None:
        if hidden != self.hidden:
            self.hidden = hidden
            self.invalidateFilter()

    def set_query(self, query: str) -> None:
        q = query.strip().casefold()
        if q != self.query:
            self.query = q
            self.invalidateFilter()

    def matches(self, node: Node) -> bool:
        return bool(self.query) and self.query in node.name.casefold()

    def filterAcceptsRow(self, source_row: int, source_parent: QModelIndex) -> bool:
        parent = self.source().node(source_parent)
        if parent.children is None or source_row >= len(parent.children):
            return True
        n = parent.children[source_row]
        # Hidden names hide everything inside them too.
        cur = n
        while cur is not None and not cur.is_root:
            if self.hidden.contains(cur.name, cur.path, cur.is_dir):
                return False
            cur = cur.parent
        if not self.query:
            return True
        # A match, or inside a matching folder (its contents stay visible).
        cur = n
        while cur is not None and not cur.is_root:
            if self.query in cur.name.casefold():
                return True
            cur = cur.parent
        return False  # recursive filtering still shows it if something inside matches

    def lessThan(self, left: QModelIndex, right: QModelIndex) -> bool:
        a, b = self.source().node(left), self.source().node(right)
        col = left.column()
        if col == SIZE:
            sa, sb = self.source().known_size(a), self.source().known_size(b)
            r = (sa > sb) - (sa < sb)
        elif col == DATE:
            ta = a.mtime.timestamp() if a.mtime else 0
            tb = b.mtime.timestamp() if b.mtime else 0
            r = (ta > tb) - (ta < tb)
        elif col == KIND:
            r = self.collator.compare(kind(a.name, a.is_dir), kind(b.name, b.is_dir))
        else:
            r = 0
        if r == 0:
            r = self.collator.compare(a.name, b.name)
        return r < 0
