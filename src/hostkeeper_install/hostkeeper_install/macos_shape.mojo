# =============================================================================
# macos_shape.mojo -- the shape of an expanded `.pkg` (packages-repositories.md section 4.7, `stage` step 4): a component
# package, or a product archive whose `Distribution` names one component, selected by default, with no `script`,
# `installation-check` or `volume-check` (these decide what installs, so the pin stays meaningful); the component holds its
# `Bom`, `PackageInfo` and `Payload` and may hold a `Scripts` directory; its `PackageInfo` has the order's identifier and
# version, installs at `/`, and names no `bundle` (so nothing is relocated, and `installer` writes exactly what its `Bom`
# lists).
#
# The scripts of a package (a `Scripts` entry beside the component or in it, the script elements of its `PackageInfo`) are not
# examined: `installer` runs them at `activate`. The empty `<scripts/>` and `<relocate/>` that `pkgbuild` writes into every
# `PackageInfo` name nothing and are accepted.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/macos_pkg/shape.rs.
#
# Deviations from the Rust: an error is one struct with a kind and the Rust `Display` text, and holds an XML error as its text;
# the `Debug` quoting of a name in a message is a plain double quote pair (a name holding a quote or a backslash prints
# unescaped); the constants that are arrays in the Rust are functions here.
# =============================================================================

from hostkeeper_steps._sys import IoError

from hostkeeper_install._sys import fstat_fd, is_file, join, list_names, open_path, read_file
from hostkeeper_install._text import is_utf8, utf8_lossy
from hostkeeper_install.macos_xml import Element, XmlError, elements
from libc.at_calls import OpenFlags
from libc.path_calls import FileKind


def REFUSED_DISTRIBUTION() -> List[String]:
    """The elements of a `Distribution` that run or decide anything at install time."""
    return ["script", "installation-check", "volume-check"]


def CHOICE_SWITCHES() -> List[String]:
    """The attributes of a `choice` that select or enable it by a value other than `true`."""
    return ["start_selected", "selected", "start_enabled", "enabled"]


def REFUSED_PACKAGE_INFO() -> List[String]:
    """The element of a `PackageInfo` that makes `installer` write elsewhere than the `Bom` says."""
    return ["bundle"]


comptime SCRIPTS = "Scripts"
"""The entry of an expansion that holds a package's scripts."""


def PRODUCT_EXTRAS() -> List[String]:
    """The entries a product archive's expansion may hold beside its component."""
    return ["Distribution", "Resources", "Scripts"]


def COMPONENT_ENTRIES() -> List[String]:
    """The entries a component's expansion holds."""
    return ["Bom", "PackageInfo", "Payload", "Scripts"]


struct Component(Copyable, Equatable, Movable):
    """The component of an expanded package: its directory and the three entries `stage` reads."""

    var dir: String

    def __init__(out self, dir: String):
        self.dir = dir.copy()

    def package_info(self) -> String:
        return join(self.dir, "PackageInfo")

    def bom(self) -> String:
        return join(self.dir, "Bom")

    def payload(self) -> String:
        return join(self.dir, "Payload")

    def __eq__(self, other: Self) -> Bool:
        return self.dir == other.dir

    def __ne__(self, other: Self) -> Bool:
        return self.dir != other.dir


struct ShapeError(Copyable, Equatable, Movable, Writable):
    """What the shape check found wrong; each is `manifest_invalid`."""

    comptime READ: Int = 0
    comptime XML: Int = 1
    comptime REFUSED_ELEMENT: Int = 2
    comptime COMPONENTS: Int = 3
    comptime PATHS: Int = 4
    comptime BAD_PATH: Int = 5
    comptime NOT_SELECTED: Int = 6
    comptime EXTRA: Int = 7
    comptime COMPONENT_EXTRA: Int = 8
    comptime MISSING: Int = 9
    comptime NO_PKG_INFO: Int = 10
    comptime MISMATCH: Int = 11
    comptime REFUSED_PACKAGE_INFO: Int = 12
    var kind: Int
    """Which refusal this is."""
    var a: String
    var b: String
    var c: String
    var n: Int

    def __init__(out self, kind: Int, a: String, b: String, c: String, n: Int):
        self.kind = kind
        self.a = a.copy()
        self.b = b.copy()
        self.c = c.copy()
        self.n = n

    @staticmethod
    def read(what: String, why: String) -> Self:
        return Self(Self.READ, what, why, String(), 0)

    @staticmethod
    def xml(what: String, error: XmlError) -> Self:
        return Self(Self.XML, what, String(error), String(), 0)

    @staticmethod
    def refused_element(name: String) -> Self:
        return Self(Self.REFUSED_ELEMENT, name, String(), String(), 0)

    @staticmethod
    def components(count: Int) -> Self:
        return Self(Self.COMPONENTS, String(), String(), String(), count)

    @staticmethod
    def paths(count: Int) -> Self:
        return Self(Self.PATHS, String(), String(), String(), count)

    @staticmethod
    def bad_path(path: String) -> Self:
        return Self(Self.BAD_PATH, path, String(), String(), 0)

    @staticmethod
    def not_selected(switch: String, value: String) -> Self:
        return Self(Self.NOT_SELECTED, switch, value, String(), 0)

    @staticmethod
    def extra(name: String) -> Self:
        return Self(Self.EXTRA, name, String(), String(), 0)

    @staticmethod
    def component_extra(name: String) -> Self:
        return Self(Self.COMPONENT_EXTRA, name, String(), String(), 0)

    @staticmethod
    def missing(name: String) -> Self:
        return Self(Self.MISSING, name, String(), String(), 0)

    @staticmethod
    def no_pkg_info() -> Self:
        return Self(Self.NO_PKG_INFO, String(), String(), String(), 0)

    @staticmethod
    def mismatch(key: String, found: String, wanted: String) -> Self:
        return Self(Self.MISMATCH, key, found, wanted, 0)

    @staticmethod
    def refused_package_info(name: String) -> Self:
        return Self(Self.REFUSED_PACKAGE_INFO, name, String(), String(), 0)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.a == other.a
            and self.b == other.b
            and self.c == other.c
            and self.n == other.n
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.READ:
            writer.write("cannot read ", self.a, ": ", self.b)
        elif self.kind == Self.XML:
            writer.write(self.a, " is not XML that can be read: ", self.b)
        elif self.kind == Self.REFUSED_ELEMENT:
            writer.write("the Distribution has a <", self.a, "> element")
        elif self.kind == Self.COMPONENTS:
            writer.write("the Distribution names ", self.n, " components, not one")
        elif self.kind == Self.PATHS:
            writer.write("the Distribution names the component at ", self.n, " paths, not one")
        elif self.kind == Self.BAD_PATH:
            writer.write(
                'the Distribution\'s component path "', self.a, '" is not #<name> of a directory beside it'
            )
        elif self.kind == Self.NOT_SELECTED:
            writer.write("a choice is not selected by default: ", self.a, '="', self.b, '"')
        elif self.kind == Self.EXTRA:
            writer.write('the product archive holds "', self.a, '", beside its one component')
        elif self.kind == Self.COMPONENT_EXTRA:
            writer.write('the component holds "', self.a, '", beside its Bom, PackageInfo, Payload and Scripts')
        elif self.kind == Self.MISSING:
            writer.write("the component has no ", self.a)
        elif self.kind == Self.NO_PKG_INFO:
            writer.write("the PackageInfo has no <pkg-info> element first")
        elif self.kind == Self.MISMATCH:
            writer.write("the PackageInfo's ", self.a, ' is "', self.b, '", not "', self.c, '"')
        else:
            writer.write("the PackageInfo has a <", self.a, "> element")


def _is_dir(path: String) -> Bool:
    """Whether `path`, a link followed, is a directory: `Path::is_dir`."""
    try:
        var fd = open_path(path, OpenFlags.PATH)
        return fstat_fd(fd).kind == FileKind.DIRECTORY
    except:
        return False


def check(expanded: String, identifier: String, version: String) raises ShapeError -> Component:
    """Checks the expansion at `expanded` against the order's `identifier` and `version`, and finds its component."""
    var top = _names(expanded, "the expansion")
    var distribution = join(expanded, "Distribution")
    var component: Component
    var entries: List[String]
    if is_file(distribution):
        component = _product(expanded, _read_xml(distribution, "the Distribution"), top)
        entries = _names(component.dir, "the component")
    else:
        component = Component(expanded)
        entries = top^
    var info = Optional[List[Element]]()
    if is_file(component.package_info()):
        info = Optional[List[Element]](_read_xml(component.package_info(), "the PackageInfo"))
    var allowed = COMPONENT_ENTRIES()
    var extras = List[String]()
    for name in entries:
        var known = False
        for one in allowed:
            if one == name:
                known = True
        if not known:
            extras.append(name.copy())
    var first = _first(extras)
    if first:
        raise ShapeError.component_extra(first.value())
    if not info:
        raise ShapeError.missing("PackageInfo")
    if not is_file(component.bom()):
        raise ShapeError.missing("Bom")
    if not _is_dir(component.payload()):
        raise ShapeError.missing("Payload")
    _package_info(info.value(), identifier, version)
    return component^


def _first(names: List[String]) -> Optional[String]:
    """The first of `names` in byte order."""
    if len(names) == 0:
        return None
    var best = names[0].copy()
    for name in names:
        if name < best:
            best = name.copy()
    return Optional[String](best^)


def _names(dir: String, what: String) raises ShapeError -> List[String]:
    """The names of the entries of `dir`."""
    try:
        return list_names(dir)
    except e:
        raise ShapeError.read(what, String(e))


def _read_xml(path: String, what: String) raises ShapeError -> List[Element]:
    var bytes: List[UInt8]
    try:
        bytes = read_file(path)
    except e:
        raise ShapeError.read(what, String(e))
    if not is_utf8(Span(bytes)):
        raise ShapeError.read(what, "stream did not contain valid UTF-8")
    try:
        return elements(utf8_lossy(Span(bytes)))
    except e:
        raise ShapeError.xml(what, e)


def _product(expanded: String, found: List[Element], top: List[String]) raises ShapeError -> Component:
    """The one component a product archive's `Distribution` names; `top` is the expansion's entries."""
    var refused = REFUSED_DISTRIBUTION()
    for element in found:
        for name in refused:
            if element.name == name:
                raise ShapeError.refused_element(element.name)
    for choice in found:
        if choice.name != "choice":
            continue
        for switch in CHOICE_SWITCHES():
            var value = choice.attribute(switch)
            if value and value.value() != "true":
                raise ShapeError.not_selected(switch, value.value())
    var ids = List[String]()
    var paths = List[String]()
    for element in found:
        if element.name != "pkg-ref":
            continue
        var id = element.attribute("id")
        if id:
            _add(ids, id.value())
        if element.text.byte_length() > 0:
            _add(paths, element.text)
    if len(ids) != 1:
        raise ShapeError.components(len(ids))
    if len(paths) != 1:
        raise ShapeError.paths(len(paths))
    var path = paths[0].copy()
    var decoded = Optional[String]()
    if path.startswith("#"):
        decoded = _percent_decoded(String(path[byte=1:]))
    if not decoded or not _is_plain_name(decoded.value()):
        raise ShapeError.bad_path(path)
    var name = decoded.take()
    var dir = join(expanded, name)
    if not _is_dir(dir):
        raise ShapeError.bad_path(path)
    var extras = List[String]()
    var allowed = PRODUCT_EXTRAS()
    for found_name in top:
        if found_name == name:
            continue
        var known = False
        for one in allowed:
            if one == found_name:
                known = True
        if not known:
            extras.append(found_name.copy())
    var first = _first(extras)
    if first:
        raise ShapeError.extra(first.value())
    return Component(dir)


def _add(mut set: List[String], item: String):
    """Puts `item` in `set` unless it is there."""
    for other in set:
        if other == item:
            return
    set.append(item.copy())


def _is_plain_name(name: String) -> Bool:
    if name.byte_length() == 0 or name == "." or name == "..":
        return False
    for b in name.as_bytes():
        if b == UInt8(ord("/")) or b == 0:
            return False
    return True


def _hex(b: UInt8) -> Int:
    if b >= UInt8(ord("0")) and b <= UInt8(ord("9")):
        return Int(b) - ord("0")
    if b >= UInt8(ord("a")) and b <= UInt8(ord("f")):
        return Int(b) - ord("a") + 10
    if b >= UInt8(ord("A")) and b <= UInt8(ord("F")):
        return Int(b) - ord("A") + 10
    return -1


def _percent_decoded(text: String) -> Optional[String]:
    """`text` with its `%XX` escapes decoded, when they are all whole and the result is UTF-8."""
    var bytes = text.as_bytes()
    var out = List[UInt8]()
    var at = 0
    while at < len(bytes):
        if bytes[at] == UInt8(ord("%")):
            if at + 2 >= len(bytes):
                return None
            var high = _hex(bytes[at + 1])
            var low = _hex(bytes[at + 2])
            if high < 0 or low < 0:
                return None
            out.append(UInt8(high * 16 + low))
            at += 3
        else:
            out.append(bytes[at])
            at += 1
    if not is_utf8(Span(out)):
        return None
    return Optional[String](utf8_lossy(Span(out)))


def _package_info(found: List[Element], identifier: String, version: String) raises ShapeError:
    if len(found) == 0 or found[0].name != "pkg-info":
        raise ShapeError.no_pkg_info()
    ref info = found[0]
    var keys: List[String] = ["identifier", "version", "install-location"]
    var wants: List[String] = [identifier, version, "/"]
    for i in range(3):
        var seen = info.attribute(keys[i]).or_else("")
        if seen != wants[i]:
            raise ShapeError.mismatch(keys[i], seen, wants[i])
    var refused = REFUSED_PACKAGE_INFO()
    for element in found:
        for name in refused:
            if element.name == name:
                raise ShapeError.refused_package_info(element.name)
