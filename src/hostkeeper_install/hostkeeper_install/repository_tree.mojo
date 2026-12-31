# =============================================================================
# repository_tree.mojo -- a repository package's unit files in its extracted tree (packages-native.md section 10.2), and
# what a `run` unit's `[Install]` section asks to be enabled by.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/repository/tree.rs. hostkeeper holds no rule on what else a package installs.
#
# Deviations from the Rust: `UNIT_DIRS` is a function (a `List[String]` cannot be a `comptime`); a `BTreeSet<String>` is a
# `List[String]` sorted by bytes, each text once (`hostkeeper_install._path.insert_sorted`); a path is a `String`.
# =============================================================================

from hostkeeper_install._path import insert_sorted
from hostkeeper_install._sys import join, lstat
from hostkeeper_install._text import trim

from libc.path_calls import FileKind


def UNIT_DIRS() -> List[String]:
    """The directories a package's unit files may be in, relative to the root."""
    var out = List[String]()
    out.append("usr/lib/systemd/system")
    out.append("lib/systemd/system")
    return out^


def unit_file(tree: String, unit: String) -> Optional[String]:
    """The unit file of `unit` in `tree`, relative to it: a regular file (not a link) of one of `UNIT_DIRS`."""
    for dir in UNIT_DIRS():
        var rel = dir + "/" + unit
        try:
            var found = lstat(join(tree, rel))
            if found and found.value().kind == FileKind.REGULAR:
                return Optional[String](rel^)
        except:
            pass
    return None


def _is_unit_name(name: String) -> Bool:
    """Whether `name` is a unit's name: `[A-Za-z0-9:_.@-]` with a dot, at most 255 bytes."""
    var bytes = name.as_bytes()
    if len(bytes) < 1 or len(bytes) > 255:
        return False
    var dot = False
    for b in bytes:
        var c = Int(b)
        if c == ord("."):
            dot = True
        var ok = (
            (c >= ord("a") and c <= ord("z"))
            or (c >= ord("A") and c <= ord("Z"))
            or (c >= ord("0") and c <= ord("9"))
            or c == ord(":")
            or c == ord("_")
            or c == ord(".")
            or c == ord("@")
            or c == ord("-")
        )
        if not ok:
            return False
    return dot


def install_links(unit: String, text: String) -> List[String]:
    """The links that enable a unit: one per target of `WantedBy=` (`<target>.wants/`) and `RequiredBy=`
    (`<target>.requires/`) in its `[Install]` section, as `<target>.<wants|requires>/<unit>` relative to the service
    manager's directory, sorted, each once. An empty assignment drops the targets before it, as systemd reads it. A target
    that is not a unit's name yields no link."""
    var wants = List[String]()
    var requires = List[String]()
    var in_install = False
    for raw in text.split("\n"):
        var line = trim(String(raw))
        if line.startswith("["):
            in_install = line == "[Install]"
            continue
        if not in_install:
            continue
        var cut = line.find("=").or_else(-1)
        if cut < 0:
            continue
        var key = trim(String(line[byte=:cut]))
        var value = trim(String(line[byte = cut + 1 :]))
        if key != "WantedBy" and key != "RequiredBy":
            continue
        if value.byte_length() == 0:
            if key == "WantedBy":
                wants.clear()
            else:
                requires.clear()
            continue
        for word in value.split():
            if key == "WantedBy":
                wants.append(String(word))
            else:
                requires.append(String(word))
    var links = List[String]()
    for target in wants:
        if _is_unit_name(target):
            insert_sorted(links, target + ".wants/" + unit)
    for target in requires:
        if _is_unit_name(target):
            insert_sorted(links, target + ".requires/" + unit)
    return links^
