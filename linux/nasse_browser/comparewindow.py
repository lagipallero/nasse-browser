"""The window of "Compare & Verify…": one for each comparison."""
from __future__ import annotations

from PySide6.QtCore import QSize, Qt, QTimer
from PySide6.QtGui import QFontDatabase
from PySide6.QtWidgets import (QFileDialog, QFrame, QGridLayout, QHBoxLayout, QLabel, QMessageBox, QProgressBar, QPushButton,
                               QStyle, QTreeWidget, QTreeWidgetItem, QVBoxLayout, QWidget)

from .compare import (COMPARING, CONTENTS, DONE, KIND, LISTING, NOT_COMPARED, ONLY_LOCAL, ONLY_SERVER, PROBLEM, SIZE,
                      SYNC_BOTH, TO_LOCAL, TO_SERVER, Comparison, Difference, Report, UpdatePlan, date_text)
from .icons import file_icon, theme_icon
from .transfers import ElidedLabel
from .util import fmt_bytes, fmt_count, fmt_duration, link_options, rdisplay, rname, tilde

GREEN, ORANGE, RED = "#16a34a", "#d97706", "#dc2626"
ROWS = 300          # shown at first in each section, and added by "Show more"
SECTIONS = {CONTENTS: "Different contents", SIZE: "Different size", KIND: "File on one side, folder on the other",
            ONLY_SERVER: "Only on the server", ONLY_LOCAL: "Only on this computer", NOT_COMPARED: "Couldn’t be compared"}
DATE_NOTE = "Modified dates don’t count as a difference: most servers set them when a file is uploaded."


def _label(text: str, small: bool = False, muted: bool = False, center: bool = False, color: str = "") -> QLabel:
    w = QLabel(text)
    w.setTextFormat(Qt.PlainText)
    w.setWordWrap(True)
    if small:
        f = w.font()
        f.setPointSizeF(max(7.5, f.pointSizeF() - 1))
        w.setFont(f)
    if muted or color:
        w.setStyleSheet(f"color: {color or 'palette(placeholder-text)'};")
    if center:
        w.setAlignment(Qt.AlignCenter)
    return w


def _clear(layout) -> None:
    while layout.count():
        item = layout.takeAt(0)
        if item.widget():
            item.widget().hide()
            item.widget().deleteLater()
        elif item.layout():
            _clear(item.layout())


class CompareWindow(QWidget):
    def __init__(self, comparison: Comparison) -> None:
        super().__init__()
        self.c = c = comparison
        self.setAttribute(Qt.WA_DeleteOnClose)
        self.setAcceptDrops(True)
        self.setWindowTitle(f"Compare & Verify “{c.name}”")
        self.setMinimumSize(520, 400)
        self.resize(680, 560)
        self.asking = False
        self.show_dates = False
        self.shown: tuple | None = None
        self.tree: QTreeWidget | None = None
        self.fix_rows: dict[str, tuple[Difference, QTreeWidgetItem]] = {}

        self.sides = QWidget()
        self.sides_box = QHBoxLayout(self.sides)
        self.sides_box.setContentsMargins(16, 16, 16, 8)
        self.problem = _label("", center=True, color=ORANGE)
        line = QFrame()
        line.setFrameShape(QFrame.HLine)
        line.setFrameShadow(QFrame.Sunken)
        self.content = QWidget()
        self.content_box = QVBoxLayout(self.content)
        self.stop = QPushButton("Stop")
        self.stop.clicked.connect(c.stop)
        self.update_buttons = {}
        self.footer = QWidget()
        bottom = QGridLayout(self.footer)
        for column, (direction, align, icon, tip) in enumerate((
                (TO_SERVER, Qt.AlignLeft, QStyle.SP_ArrowLeft,
                 "Copies what is missing or different from this computer to the server"),
                (SYNC_BOTH, Qt.AlignCenter, None,
                 "Copies what is missing in both directions; where files differ, the newer one replaces the older one"),
                (TO_LOCAL, Qt.AlignRight, QStyle.SP_ArrowRight,
                 "Copies what is missing or different from the server to this computer"))):
            b = QPushButton(UpdatePlan.TITLES[direction])
            if icon:
                b.setIcon(self.style().standardIcon(icon))
            b.setToolTip(tip)
            b.clicked.connect(lambda _=False, d=direction: self._ask(c.plans[d]))
            bottom.addWidget(b, 0, column, align)
            bottom.setColumnStretch(column, 1)
            self.update_buttons[direction] = b
        bottom.addWidget(self.stop, 0, 1, Qt.AlignCenter)

        lay = QVBoxLayout(self)
        lay.setContentsMargins(0, 0, 0, 0)
        lay.setSpacing(4)
        lay.addWidget(self.sides)
        lay.addWidget(self.problem)
        lay.addWidget(line)
        lay.addWidget(self.content, 1)
        lay.addWidget(self.footer)
        self.timer = QTimer(self)
        self.timer.setInterval(500)
        self.timer.timeout.connect(self._show_progress)
        c.changed.connect(self.refresh)
        c.finished.connect(self.close)
        c.settings.changed.connect(self._setting_changed)
        self.refresh()

    def _setting_changed(self, key: str) -> None:
        if key == "read_only":
            self.refresh()

    def closeEvent(self, e) -> None:
        self.timer.stop()
        self.c.changed.disconnect(self.refresh)
        self.c.settings.changed.disconnect(self._setting_changed)
        self.c.leave()
        super().closeEvent(e)

    def keyPressEvent(self, e) -> None:
        if e.key() == Qt.Key_Escape:
            self.close()
        else:
            super().keyPressEvent(e)

    # ---------------------------------------------------------------- choosing the local side

    def dragEnterEvent(self, e) -> None:
        if not self.asking and any(u.isLocalFile() for u in e.mimeData().urls()):
            e.setDropAction(Qt.CopyAction)
            e.accept()

    def dropEvent(self, e) -> None:
        paths = [u.toLocalFile() for u in e.mimeData().urls() if u.isLocalFile()]
        e.setDropAction(Qt.CopyAction)
        e.accept()
        QTimer.singleShot(0, lambda: self.c.use(paths))

    def _choose(self) -> None:
        text = f"Choose the {'folder' if self.c.is_dir else 'file'} to compare with “{self.c.name}”"
        options = link_options(self.c.settings)
        path = QFileDialog.getExistingDirectory(self, text, options=QFileDialog.ShowDirsOnly | options) if self.c.is_dir else \
            QFileDialog.getOpenFileName(self, text, options=options)[0]
        if path:
            self.c.use([path])

    def _side(self, title: str, name: str, detail: str) -> QWidget:
        w = QWidget()
        box = QVBoxLayout(w)
        box.setSpacing(3)
        icon = QLabel()
        icon.setPixmap(file_icon(name, self.c.is_dir).pixmap(40, 40))
        icon.setAlignment(Qt.AlignCenter)
        shown = _label(name, center=True)
        font = shown.font()
        font.setBold(True)
        shown.setFont(font)
        box.addWidget(_label(title, small=True, muted=True, center=True))
        box.addWidget(icon)
        box.addWidget(shown)
        box.addWidget(_label(detail, small=True, muted=True, center=True))
        return w

    def _fill_sides(self) -> None:
        c = self.c
        _clear(self.sides_box)
        arrow = QLabel("⇄")
        arrow.setStyleSheet("color: palette(placeholder-text);")
        if c.state == DONE:                 # in one line, to leave room for the result
            icon = QLabel()
            icon.setPixmap(file_icon(c.name, c.is_dir).pixmap(16, 16))
            here = ElidedLabel(tilde(c.local))
            here.setToolTip(f"On this computer: {tilde(c.local)}")
            there = ElidedLabel(rdisplay(c.path))
            there.setToolTip(f"On the server: {rdisplay(c.path)}")
            self.sides_box.addWidget(icon)
            self.sides_box.addWidget(there, 1)
            self.sides_box.addWidget(arrow)
            self.sides_box.addWidget(here, 1)
            return
        self.sides_box.addWidget(self._side("On the server", c.name, rdisplay(c.path)), 1)
        self.sides_box.addWidget(arrow)
        if c.local:
            self.sides_box.addWidget(self._side("On this computer", rname(c.local), tilde(c.local)), 1)
            return
        drop = QFrame()
        drop.setObjectName("drop")
        drop.setStyleSheet("#drop { border: 2px dashed palette(mid); border-radius: 10px; }")
        box = QVBoxLayout(drop)
        box.addStretch()
        box.addWidget(_label(f"Drag the {'folder' if c.is_dir else 'file'} on this computer here", muted=True, center=True))
        choose = QPushButton("Choose…")
        choose.clicked.connect(self._choose)
        box.addWidget(choose, 0, Qt.AlignCenter)
        box.addStretch()
        self.sides_box.addWidget(drop, 1)

    # ---------------------------------------------------------------- content

    def refresh(self) -> None:
        c = self.c
        self.problem.setText(c.problem)
        self.problem.setVisible(bool(c.problem))
        now = (c.state, c.message, c.local, id(c.report))
        if now != self.shown:               # (while single files are copied, only their rows change)
            self.shown = now
            self._fill_sides()
            self._fill_content()
        for path, (d, row) in self.fix_rows.items():
            self._fill_fix(d, row)
        done = c.state == DONE
        for direction, b in self.update_buttons.items():
            b.setVisible(done and self._can_update(direction))
            b.setEnabled(not c.is_fixing)
        self.stop.setVisible(c.is_running)
        self.footer.setVisible(c.is_running or any(not b.isHidden() for b in self.update_buttons.values()))
        if c.state == COMPARING:
            self.timer.start()
            self._show_progress()
        else:
            self.timer.stop()

    def _can_update(self, direction: str) -> bool:
        """There's something to copy, and it's allowed."""
        p = self.c.plans.get(direction)
        return p is not None and not p.is_empty and not (p.changes_server and self.c.settings.get("read_only"))

    def _fill_content(self) -> None:
        c, box = self.c, self.content_box
        # (A list keeps its place when it's compared again.)
        scrolled = self.tree.verticalScrollBar().value() if self.tree is not None else 0
        _clear(box)
        self.tree, self.fix_rows = None, {}
        if c.state == DONE and c.is_dir and (c.report.differences or (self.show_dates and c.report.dates)):
            self._summary(c.report, small=True)
            self._fill_list(c.report)
            QTimer.singleShot(0, lambda t=self.tree: t is self.tree and t.verticalScrollBar().setValue(scrolled))
            return
        box.addStretch()
        if c.state == DONE:
            r = c.report
            self._summary(r)
            if not c.is_dir:
                self._file_details(r)
            elif r.dates:
                link = QPushButton(f"Show {fmt_count(len(r.dates), 'different modified date')}")
                link.setFlat(True)
                link.clicked.connect(self._show_the_dates)
                box.addWidget(link, 0, Qt.AlignCenter)
            if c.is_dir and r.links:
                box.addWidget(_label(self._links_text(r), small=True, muted=True, center=True))
        elif c.state == PROBLEM:
            self._verdict("⚠", ORANGE, "That didn’t work", c.message)
            self._try_again()
        elif c.state == LISTING:
            box.addWidget(_label("Listing the files…" if c.is_dir else "Comparing…", muted=True, center=True))
        elif c.state == COMPARING:
            self._progress_widgets()
        elif c.local:
            box.addWidget(_label("Stopped", muted=True, center=True))
            self._try_again()
        else:
            box.addWidget(_label(f"{self._methods()}Nothing is copied until you choose to.", muted=True, center=True))
        box.addStretch()

    def _methods(self) -> str:
        """What it will compare, as chosen in the settings."""
        st, folder = self.c.settings, self.c.is_dir
        # (Files in folders are always matched by name.)
        found = [text for on, text in ((folder or st.get("compare_names"), "names"), (st.get("compare_sizes"), "sizes"),
                                       (st.get("compare_contents"), "contents (MD5)"), (st.get("compare_dates"), "modified dates"))
                 if on]
        if not found:
            return ""
        return "Compares " + " and ".join(filter(None, (", ".join(found[:-1]), found[-1]))) + ".\n"

    def _try_again(self) -> None:
        b = QPushButton("Try Again")
        b.clicked.connect(self.c.start)
        self.content_box.addWidget(b, 0, Qt.AlignCenter)

    def _show_the_dates(self) -> None:
        self.show_dates = True
        self._fill_content()

    # Progress

    def _progress_widgets(self) -> None:
        self.p_file = ElidedLabel("")
        self.p_bar = QProgressBar()
        self.p_bar.setTextVisible(False)
        self.p_bar.setMaximumHeight(10)
        self.p_done, self.p_left = QLabel(), QLabel()
        self.p_count = _label("", muted=True, center=True)
        self.p_note = _label("", small=True, muted=True, center=True)
        inner = QWidget()
        inner.setMaximumWidth(420)
        box = QVBoxLayout(inner)
        row = QHBoxLayout()
        row.addWidget(self.p_done)
        row.addStretch()
        row.addWidget(self.p_left)
        box.addWidget(self.p_file)
        box.addWidget(self.p_bar)
        box.addLayout(row)
        box.addWidget(self.p_count)
        box.addWidget(self.p_note)
        outer = QHBoxLayout()
        outer.addStretch(1)
        outer.addWidget(inner, 8)
        outer.addStretch(1)
        self.content_box.addLayout(outer)

    def _show_progress(self) -> None:
        c = self.c
        if c.state != COMPARING:
            return
        p = c.progress()
        self.p_file.setText(p.file)
        self.p_file.setToolTip(p.file)
        self.p_bar.setRange(0, 0 if p.fraction is None else 1000)
        if p.fraction is not None:
            self.p_bar.setValue(int(p.fraction * 1000))
        self.p_done.setText(f"{fmt_duration(p.elapsed)} so far" if p.fraction is None else f"{int(p.fraction * 100)} %")
        self.p_left.setText(f"About {fmt_duration(max(1, p.seconds_left + 0.99))} left" if p.seconds_left else
                            "Estimating the time left…" if p.fraction is None else "Waiting for the server…")
        size = fmt_bytes(c.bytes_total)
        self.p_count.setText(f"Comparing contents: {fmt_count(c.files_done)} of {fmt_count(c.files_total, 'file')} · {size}"
                             if c.files_total > 1 else f"Comparing contents · {size}")
        self.p_note.setText(f"This computer has read {int(p.local * 100)} %. The server doesn’t tell how far it is; next time "
                            "its speed is known." if p.fraction is None and c.files_total == 1 else "")

    # Result

    def _verdict(self, symbol: str, color: str, title: str, detail: str, small: bool = False) -> None:
        icon, head = QLabel(symbol), _label(title, center=True)
        icon.setStyleSheet(f"color: {color}; font-size: {18 if small else 36}pt;")
        icon.setAlignment(Qt.AlignCenter)
        font = head.font()
        font.setBold(True)
        if not small:
            font.setPointSizeF(font.pointSizeF() + 2)
        head.setFont(font)
        for w in (icon, head, _label(detail, muted=True, center=True)):
            self.content_box.addWidget(w)

    def _summary(self, r: Report, small: bool = False) -> None:
        """The result in words, the numbers, and a button to close the window."""
        symbol, color = {"same": ("✔", GREEN), "unsure": ("?", ORANGE)}.get(
            r.verdict, ("≠", RED if r.really_different else ORANGE))
        n = r.really_different if self.c.is_dir else 0
        numbers = (f"{fmt_count(n, 'difference')} · " if n else "") + (
            f"{fmt_count(r.files, 'file')}, " if self.c.is_dir else "") + fmt_bytes(r.bytes) + (
            " compared" if r.contents and not r.no_checksums else "")
        self._verdict(symbol, color, self.title(r), numbers, small)
        close = QPushButton("Close")
        close.clicked.connect(self.close)
        self.content_box.addWidget(close, 0, Qt.AlignCenter)

    def title(self, r: Report) -> str:
        both = "folders" if self.c.is_dir else "files"
        unknown = sum(1 for d in r.differences if d.kind == NOT_COMPARED)
        unknown_items = f"{fmt_count(unknown, 'item')} couldn’t be compared"
        # Why the contents weren't compared, if so.
        no_contents = f"the contents couldn’t be compared: {r.no_checksums}" if r.no_checksums else \
            "" if r.contents else "the contents weren’t compared (turned off in Settings)"
        if r.verdict == "same":
            if no_contents:
                return f"The {both} look the same, but {no_contents}"
            dates = "" if not r.dates else f", only the modified date{' differs' if len(r.dates) == 1 else 's differ'}"
            return f"The {both} are the same{dates}"
        if r.verdict == "unsure":
            if unknown:
                return f"Everything else matches, but {unknown_items}"
            if r.no_checksums:
                return f"The {both} look the same, but {no_contents}"
            return "Nothing was compared: everything is turned off in Settings → Compare & Verify"
        if not r.really_different:
            names = "The names are different"
            return f"{names}, and {no_contents}" if no_contents else f"{names}, and {unknown_items}" if unknown else \
                f"{names}, but the contents are the same"
        if self.c.is_dir:
            return "The folders are different" + (", and so are their names" if r.name_differs else "") + (
                f". Also, {no_contents}" if no_contents else "")
        same_size = r.on_server[""].size == r.on_local[""].size
        return ("The names and " if r.name_differs else "The ") + (
            "contents are different, but the sizes match" if same_size else "sizes are different")

    def _file_details(self, r: Report) -> None:
        s, m = r.on_server[""], r.on_local[""]
        sizes_match = s.size == m.size
        no_md5 = "not compared" if not r.contents else "not available" if sizes_match else "not needed"
        # (title, on the server, here, the same (None: not compared), whether a difference matters)
        rows = [("Name", self.c.name, rname(self.c.local), None if not r.names else not r.name_differs, True),
                ("Size", fmt_count(s.size, "byte"), fmt_count(m.size, "byte"),
                 sizes_match if r.sizes or r.contents else None, True),
                ("MD5", r.server_md5 or no_md5, r.local_md5 or no_md5,
                 r.server_md5 == r.local_md5 if r.server_md5 else None, True),
                ("Modified", date_text(s.modified), date_text(m.modified), not r.dates if r.compared_dates else None, False)]
        w = QWidget()
        grid = QGridLayout(w)
        grid.setHorizontalSpacing(14)
        for column, text in ((2, "On the server"), (3, "On this computer")):
            grid.addWidget(_label(text, small=True, muted=True), 0, column)
            grid.setColumnStretch(column, 1)
        for i, (title, a, b, same, counts) in enumerate(rows, 1):
            grid.addWidget(_label(title, muted=True), i, 0, Qt.AlignRight | Qt.AlignTop)
            mark = QLabel("–" if same is None else "✔" if same else "≠")
            mark.setToolTip("Not compared" if same is None else "The same" if same else "Different")
            if same is not None and (same or counts):
                mark.setStyleSheet(f"color: {GREEN if same else RED};")
            grid.addWidget(mark, i, 1, Qt.AlignTop)
            for column, text in ((2, a), (3, b)):
                v = _label(text)
                v.setTextInteractionFlags(Qt.TextSelectableByMouse)
                if title == "MD5" and r.server_md5:
                    font = QFontDatabase.systemFont(QFontDatabase.FixedFont)
                    font.setPointSizeF(max(7, font.pointSizeF() - 2))
                    v.setFont(font)
                    v.setMinimumWidth(v.fontMetrics().horizontalAdvance("0" * 33))
                grid.addWidget(v, i, column)
        if r.dates:
            grid.addWidget(_label(DATE_NOTE, small=True, muted=True), len(rows) + 1, 0, 1, 4)
        self.content_box.addWidget(w)

    @staticmethod
    def _links_text(r: Report) -> str:
        n = len(r.links)
        return f"{fmt_count(n, 'symbolic link')} on this computer {'wasn’t' if n == 1 else 'weren’t'} compared."

    # The list of differences

    def _fill_list(self, r: Report) -> None:
        tree = QTreeWidget()
        self.tree = tree
        tree.setColumnCount(2)
        tree.setHeaderHidden(True)
        tree.setSelectionMode(QTreeWidget.NoSelection)
        tree.setFocusPolicy(Qt.NoFocus)
        tree.setIconSize(QSize(16, 16))
        tree.setTextElideMode(Qt.ElideMiddle)
        tree.header().setStretchLastSection(False)
        tree.header().setSectionResizeMode(0, tree.header().ResizeMode.Stretch)
        tree.header().setSectionResizeMode(1, tree.header().ResizeMode.ResizeToContents)
        for kind, title in SECTIONS.items():
            items = [d for d in r.differences if d.kind == kind]
            if items:
                self._section(f"{title} ({fmt_count(len(items))})", items, self._add_difference)
        if r.dates:
            section = self._section(f"Different modified date ({fmt_count(len(r.dates))})", r.dates, self._add_date,
                                    expanded=self.show_dates)
            section.setToolTip(0, DATE_NOTE)
            tree.itemExpanded.connect(lambda i: i is section and setattr(self, "show_dates", True))
            tree.itemCollapsed.connect(lambda i: i is section and setattr(self, "show_dates", False))
        if r.links:
            QTreeWidgetItem(tree, [self._links_text(r)]).setFirstColumnSpanned(True)
        self.content_box.addWidget(tree, 1)

    def _section(self, title: str, items: list, add, expanded: bool = True) -> QTreeWidgetItem:
        section = QTreeWidgetItem(self.tree, [title])
        section.setFirstColumnSpanned(True)
        font = section.font(0)
        font.setBold(True)
        section.setFont(0, font)

        def more(start: int) -> None:
            for item in items[start:start + ROWS]:
                add(section, item)
            left = len(items) - start - ROWS
            if left > 0:
                row = QTreeWidgetItem(section)
                b = QPushButton(f"Show more ({fmt_count(left)} left)")
                b.setFlat(True)

                def clicked():
                    section.removeChild(row)
                    more(start + ROWS)

                b.clicked.connect(lambda: QTimer.singleShot(0, clicked))
                self.tree.setItemWidget(row, 0, b)

        more(0)
        section.setExpanded(expanded)
        return section

    def _row(self, section: QTreeWidgetItem, path: str, is_dir: bool, detail: str) -> QTreeWidgetItem:
        row = QTreeWidgetItem(section, [f"{path}\n{detail}"])
        row.setIcon(0, file_icon(rname(path), is_dir))
        row.setToolTip(0, f"{path}\n{detail}")
        return row

    def _add_date(self, section: QTreeWidgetItem, d: tuple[str, float, float]) -> None:
        self._row(section, d[0], False, f"{date_text(d[1])} on the server, {date_text(d[2])} on this computer")

    def _add_difference(self, section: QTreeWidgetItem, d: Difference) -> None:
        row = self._row(section, d.path or self.c.name, d.is_dir, d.detail)
        if d.kind not in (KIND, NOT_COMPARED):
            self.fix_rows[d.path] = (d, row)
            self._fill_fix(d, row)

    def _fill_fix(self, d: Difference, row: QTreeWidgetItem) -> None:
        """Resolve one difference: to the server on the left, to this computer on the right."""
        fix = self.c.fixes.get(d.path)
        read_only = self.c.settings.get("read_only")
        state = (fix, read_only)
        if row.data(1, Qt.UserRole) == state:
            return
        row.setData(1, Qt.UserRole, state)
        w = QWidget()
        box = QHBoxLayout(w)
        box.setContentsMargins(4, 2, 4, 2)
        box.addStretch()
        if fix == "copying":
            text = _label("Copying…", muted=True)
            text.setToolTip("The Transfers window shows how far it is.")
            box.addWidget(text)
        elif fix == "done":
            box.addWidget(_label("✔ Copied", color=GREEN))
        else:
            if fix:
                warning = _label("⚠", color=ORANGE)
                warning.setToolTip(fix)
                box.addWidget(warning)
            replaces = d.kind in (CONTENTS, SIZE)
            for direction, title, tip in (
                    (TO_SERVER, "Put to server", "Replace the one on the server with the one from this computer" if replaces
                     else "Copy it to the server"),
                    (TO_LOCAL, "Put to local", "Replace the one on this computer with the one from the server" if replaces
                     else "Copy it to this computer")):
                plan = self.c.plans.get(direction)
                if plan and d.path in plan.touched and not (direction == TO_SERVER and read_only):
                    b = QPushButton(title)
                    b.setIcon(theme_icon("go-previous" if direction == TO_SERVER else "go-next",
                                         QStyle.SP_ArrowLeft if direction == TO_SERVER else QStyle.SP_ArrowRight))
                    b.setToolTip(tip)
                    b.clicked.connect(lambda _=False, p=plan: self._fix(p.only(d.path, self.c.report)))
                    box.addWidget(b)
        self.tree.setItemWidget(row, 1, w)

    # ---------------------------------------------------------------- copying

    def _fix(self, plan: UpdatePlan) -> None:
        if plan.replaced_on_server or plan.replaced_on_local:
            self._ask(plan)
        else:
            self.c.fix(plan)

    def _ask(self, plan: UpdatePlan) -> None:
        report = self.c.report
        box = QMessageBox(QMessageBox.Question, "Compare & Verify", plan.question, parent=self)
        box.setInformativeText(plan.explanation(self.c.name))
        yes = box.addButton(UpdatePlan.TITLES[plan.direction] if plan.item is None else "Replace", QMessageBox.AcceptRole)
        cancel = box.addButton(QMessageBox.Cancel)
        box.setDefaultButton(cancel if plan.replaced_on_server or plan.replaced_on_local else yes)
        self.asking = True                  # (the question is about what is compared now)
        try:
            box.exec()
        finally:
            self.asking = False
        if box.clickedButton() is yes and report is self.c.report:
            (self.c.update if plan.item is None else self.c.fix)(plan)
