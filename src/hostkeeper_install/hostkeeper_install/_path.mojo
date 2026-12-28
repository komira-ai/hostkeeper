# =============================================================================
# _path.mojo -- what Rust's `Path` and `BTreeSet<String>` have that Mojo's `String` and `List` have not.
# =============================================================================
#
# The repository installer compares paths as Rust's `Path` does, by their components (a trailing slash, a doubled slash
# and a `.` between two components do not count), takes a path's parent and file name, and keeps sets of texts sorted by
# their bytes, each once. Paths are `String`s here; these are the few operations the modules need.
# =============================================================================


def components(path: String) -> List[String]:
    """The components of `path` as `Path::components` gives them: `/` first for an absolute path, then each name, with no
    empty component and no `.` but a leading one of a relative path."""
    var out = List[String]()
    if path.startswith("/"):
        out.append("/")
    var first = True
    for piece in path.split("/"):
        var name = String(piece)
        if name.byte_length() == 0:
            first = False
            continue
        if name == "." and not (first and not path.startswith("/")):
            continue
        first = False
        out.append(name^)
    return out^


def is_absolute(path: String) -> Bool:
    """Whether `path` starts at the root."""
    return path.startswith("/")


def same_path(a: String, b: String) -> Bool:
    """Whether two paths have the same components: `Path == Path`."""
    var left = components(a)
    var right = components(b)
    if len(left) != len(right):
        return False
    for i in range(len(left)):
        if left[i] != right[i]:
            return False
    return True


def parent_components(path: String) -> Optional[List[String]]:
    """The components of the parent of `path`, `None` for a root or a path with no component."""
    var all = components(path)
    if len(all) == 0 or (len(all) == 1 and all[0] == "/"):
        return None
    var out = List[String]()
    for i in range(len(all) - 1):
        out.append(all[i])
    return Optional[List[String]](out^)


def parent_is(path: String, dir: String) -> Bool:
    """Whether the parent of `path` is `dir`: `path.parent() == Some(dir)`."""
    var parent = parent_components(path)
    if not parent:
        return False
    var want = components(dir)
    ref found = parent.value()
    if len(found) != len(want):
        return False
    for i in range(len(want)):
        if found[i] != want[i]:
            return False
    return True


def file_name(path: String) -> Optional[String]:
    """The last component of `path` when it is a name (not the root and not `..`): `Path::file_name`."""
    var all = components(path)
    if len(all) == 0:
        return None
    var last = all[len(all) - 1]
    if last == "/" or last == ".." or last == ".":
        return None
    return Optional[String](last^)


def insert_sorted(mut set: List[String], item: String):
    """Puts `item` in the list of texts sorted by their bytes, unless it is there: `BTreeSet::insert`."""
    var at = 0
    while at < len(set) and set[at] < item:
        at += 1
    if at < len(set) and set[at] == item:
        return
    set.insert(at, item)


def sorted_unique(items: List[String]) -> List[String]:
    """The texts of `items` sorted by their bytes, each once: `items.into_iter().collect::<BTreeSet<_>>()`."""
    var out = List[String]()
    for item in items:
        insert_sorted(out, item)
    return out^


def contains(items: List[String], item: String) -> Bool:
    """Whether `item` is one of `items`."""
    for other in items:
        if other == item:
            return True
    return False
