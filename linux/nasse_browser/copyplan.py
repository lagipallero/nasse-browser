"""How a folder is copied, so that everything ends up in the folders that are there already.

"ä" can be stored in two ways that look the same: as one character, which is what Windows, Linux and Synology's
apps write, or as "a" and two dots, which is common on a Mac. On most servers, and on Linux, they're two
different names.

rclone finds a folder that's written differently in the copy, but puts new files into one named as in the source:
a second folder, which looks the same. And if a folder has two such names, it copies only one of them, without a
word. So these parts are copied by themselves, from one folder to the other.

(The same as CopyPlan.swift in the Mac version.)
"""
from __future__ import annotations

import os
import tempfile
import unicodedata
from dataclasses import dataclass, field

from .checks import filter_rule
from .util import nfc, rjoin, rname, rparent


def takes_names_for_same(folder: str) -> bool:
    """Whether a disk takes "ä" for the same name in both ways. (Usually not on Linux.) Tries it out."""
    try:
        with tempfile.TemporaryDirectory(prefix=".nasse-ä", dir=folder) as d:
            return os.path.exists(os.path.join(os.path.dirname(d), unicodedata.normalize("NFD", os.path.basename(d))))
    except OSError:
        return False


def ignores_case(folder: str) -> bool:
    """Whether a disk takes "Photo.JPG" and "photo.jpg" for the same file. (Usually not on Linux, except on USB sticks,
    memory cards and shares.) Tries it out."""
    try:
        with tempfile.TemporaryDirectory(prefix=".nasse-a", dir=folder) as d:
            return os.path.exists(os.path.join(os.path.dirname(d), os.path.basename(d).swapcase()))
    except OSError:
        return False


class LocalLinks:
    """The symbolic links in a folder on this computer: rclone doesn't see them, and would write through them. Made from
    the filter rules for them (see link_rules()): "/link" and "/link/**"."""

    def __init__(self, filters: dict | None) -> None:
        self.ignore_case = bool((filters or {}).get("IgnoreCase"))
        self._links = [self._parts(r[1:-3]) for r in (filters or {}).get("ExcludeRule") or []
                       if r.startswith("/") and r.endswith("/**")]

    def _parts(self, rule: str) -> list[str]:
        return [nfc(nfc(p).casefold()) if self.ignore_case else nfc(p) for p in rule.split("/")]

    def cover(self, path: str) -> bool:
        """Whether a path in the folder is a link, or behind one."""
        parts = self._parts(filter_rule(path)[1:])
        return any(parts[:len(link)] == link for link in self._links)

    def rule_inside(self, rule: str, folder: str) -> str | None:
        """A rule for the whole folder, as one for a folder in it. None if it's about something else."""
        if not rule.startswith("/"):
            return rule
        root = filter_rule(folder)[1:].split("/") if folder else []
        parts = rule[1:].split("/")
        if len(parts) <= len(root) or self._parts("/".join(parts[:len(root)])) != self._parts("/".join(root)):
            return None
        rest = "/" + "/".join(parts[len(root):])
        if not self.ignore_case:
            return rest
        # (rclone's own option for this would be for all the rules.)
        return "".join(c if c == c.swapcase() or len(c.swapcase()) > 1 else f"[{c}{c.swapcase()}]" for c in rest)


def link_rules(links: list[str]) -> list[str]:
    return [r for link in links for v in variants(link) for r in (filter_rule(v), filter_rule(v) + "/**")]


def variants(path: str) -> list[str]:
    """The ways a path can be written that a copy can have."""
    if path.isascii():
        return [path]
    folder, name = rparent(path), rname(path)
    return list(dict.fromkeys(rjoin(f, n) for f in (folder, nfc(folder), unicodedata.normalize("NFD", folder))
                              for n in (name, nfc(name), unicodedata.normalize("NFD", name))))


class NameTree:
    """The names in a folder and its subfolders, exactly as they're stored."""

    def __init__(self, paths) -> None:
        self._folders: dict[str, dict[str, list[str]]] = {}
        self.has_lookalikes = False         # some folder has two names that look the same
        for path in paths:
            while path:         # (also the folders it's in, if they aren't in the list)
                folder, name = rparent(path), rname(path)
                names = self._folders.setdefault(folder, {}).setdefault(nfc(name), [])
                if name in names:
                    break
                names.append(name)
                if len(names) > 1:
                    self.has_lookalikes = True
                    names.sort(key=lambda n: (n != nfc(n), n.encode("utf-8", "surrogateescape")))
                path = folder

    def named(self, name: str, folder: str) -> list[str]:
        """Those that look like `name`, the standard one first."""
        return self._folders.get(folder, {}).get(nfc(name), [])

    def resolve(self, path: str, prefer_standard: bool) -> str:
        """How a path is written here. What isn't here stays as it is."""
        out = ""
        for name in path.split("/"):
            there, first = self.named(name, out), nfc(name) if prefer_standard else name
            out = rjoin(out, first if first in there else there[0] if there else name)
        return out


@dataclass
class Part:
    """One run of rclone. The paths are in the copied folder, as they're written on each side."""
    source: str = ""
    copy: str = ""
    is_new: bool = False        # the folder may not be there yet (rclone makes it only when there's something to put in)
    excluded: list[str] = field(default_factory=list)       # not these: other parts have them. Folders end with "/".
    only: list[str] = field(default_factory=list)           # only these files, inside this part
    list: str | None = None     # only the files that this file lists


@dataclass
class CopyPlan:
    # The last one is the folder itself: when moving, it's removed when it's empty.
    parts: list[Part] = field(default_factory=lambda: [Part()])
    standard_names: bool = False        # write new names in the standard way
    has_lookalikes: bool = False        # the source has names that look the same. All of them are copied, except to
    left_out: list[str] = field(default_factory=list)       # a disk that takes them for one: there, not these.

    @staticmethod
    def make(source: list[tuple[str, bool]], there: NameTree, standard_names: bool, same_names: bool,
             files_there: NameTree | None = None) -> CopyPlan:
        """`source`: everything in the folder: (path, is it a folder). `there`: the folders that the copy has already,
        and with `same_names` also the files. `files_there`: everything it has. `same_names`: "ä" is the same there in both ways, as on a Mac."""
        names = NameTree(p for p, _ in source)
        plan = CopyPlan(standard_names=standard_names and not names.has_lookalikes, has_lookalikes=names.has_lookalikes)
        parts, later = [Part()], {}
        # By a folder's path in the source: where it's copied to, and in which part.
        target, part_of = {"": ""}, {"": 0}

        def exclude(path: str, part: int, end: str = "") -> None:
            parts[part].excluded.append(inside(parts[part].source, path) + end)

        for folder in sorted((p for p, is_dir in source if is_dir), key=lambda p: p.count("/")):
            up, name = rparent(folder), rname(folder)
            if up not in target:
                continue
            into, part, alike = target[up], part_of[up], names.named(name, up)
            found = [] if same_names else there.named(name, into)
            new = nfc(name) if plan.standard_names else name
            actual = alike[0] if same_names else new if new in found else None
            if actual is None:
                if len(alike) == 1:
                    actual = found[0] if found else None
                elif name == alike[0]:          # the others stay apart
                    actual = next((f for f in found if f not in alike), None)
            to = target[folder] = rjoin(into, new if actual is None else actual)
            # (All of those that look the same: rclone's filters are for both sides, so excluding just one could
            # hide the folder that is there.)
            if len(alike) > 1 or len(found) > 1 or actual not in (None, new):
                exclude(folder, part, "/")
                part_of[folder] = len(parts)
                parts.append(Part(folder, to, is_new=same_names or actual is None))
            else:
                part_of[folder] = part

        if names.has_lookalikes:
            def rank(file: str) -> int:
                """Among names that look the same: the one that is there, or the standard one, is first."""
                up, name = rparent(file), rname(file)
                alike = list(names.named(name, up))
                if same_names and len(alike) > 1:
                    here = there.named(name, there.resolve(target.get(up, up), False))
                    first = next((a for a in alike if a in here), alike[0])
                    alike.remove(first)
                    alike.insert(0, first)
                return alike.index(name)

            taken = set()
            for n, file in sorted(((rank(p), p) for p, is_dir in source if not is_dir), key=lambda x: x[0]):
                up = rparent(file)
                if up not in part_of:
                    continue
                part = part_of[up]
                if same_names:
                    key = nfc(rjoin(target[up], rname(file)))
                    if key in taken:
                        exclude(file, part)
                        plan.left_out.append(file)
                    taken.add(key)
                elif n > 0:
                    exclude(file, part)
                    extra = later.setdefault((part, n), Part(parts[part].source, parts[part].copy))
                    extra.only.append(inside(parts[part].source, file))
        if not same_names and files_there and files_there.has_lookalikes:
            # The copy has two files that look the same: rclone would take any of them for this one.
            for file in (p for p, is_dir in source if not is_dir and not p.isascii()):
                up, name = rparent(file), rname(file)
                found = files_there.named(name, target[up]) if up in part_of else []
                if len(found) > 1 and name in found and len(names.named(name, up)) == 1 \
                        and (not plan.standard_names or name == nfc(name)):
                    part = part_of[up]
                    exclude(file, part)
                    later.setdefault((part, 0), Part(parts[part].source, parts[part].copy)).only.append(
                        inside(parts[part].source, file))
        plan.parts = parts[:0:-1] + [later[k] for k in sorted(later)] + parts[:1]
        return plan

    def runs(self, params: dict, files: list[str] | None = None) -> list[tuple[Part, dict]]:
        """The parameters of each run of rclone, made from those for the whole folder. `files`: only these."""
        def path(fs: str, name: str) -> str:
            return fs + name if not name or fs.endswith((":", "/")) else f"{fs}/{name}"

        excluded = (params.get("_filter") or {}).get("ExcludeRule") or []
        links = LocalLinks(params.get("_filter"))
        left, out = list(files or []), []
        for part in self.parts:
            if part.copy and links.cover(part.copy):
                continue            # behind a symbolic link that's left out
            p = {**params, "srcFs": path(params["srcFs"], part.source), "dstFs": path(params["dstFs"], part.copy)}
            p.pop("_filter", None)
            if links.ignore_case and p["dstFs"].startswith("/"):
                # (On Linux, rclone takes every disk for one that tells them apart.)
                p["dstFs"] = ":local,case_sensitive=false,case_insensitive=true:" + p["dstFs"]
            if files:
                # (The deepest folders come first, and the whole one last.)
                mine = []
                for f in left:
                    if not part.source or f.startswith(part.source + "/"):
                        name = inside(part.source, f)
                        if name in part.only if part.only else not any(
                                name.startswith(e) if e.endswith("/") else name == e for e in part.excluded):
                            mine.append(f)
                if not mine:
                    continue
                left = [f for f in left if f not in mine]
                mine = [f for f in mine if not links.cover(rjoin(part.copy, inside(part.source, f)))]
                if not mine:
                    continue
                names = [inside(part.source, f) for f in mine]
                p["_filter"] = {"IncludeRule": [filter_rule(v) for n in names
                                                for v in ([n] if self.has_lookalikes or part.only else variants(n))]}
            elif part.list:
                p["_filter"] = {"FilesFromRaw": [part.list]}
            elif part.only:
                p["_filter"] = {"IncludeRule": [filter_rule(n) for n in part.only]}
                p.pop("createEmptySrcDirs", None)
            else:
                rules = [r for r in (links.rule_inside(r, part.copy) for r in excluded) if r]
                rules += [filter_rule(e) + ("**" if e.endswith("/") else "") for e in part.excluded]
                if rules:
                    p["_filter"] = {"ExcludeRule": rules}
            out.append((part, p))
        return out


def inside(folder: str, path: str) -> str:
    return path[len(folder) + 1:] if folder else path
