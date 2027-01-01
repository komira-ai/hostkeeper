# =============================================================================
# macos_receipt.mojo -- what macOS records of an installed package (packages-repositories.md section 4.7): its receipt, as
# `pkgutil --pkg-info-plist <identifier>` prints it and as `/var/db/receipts/<identifier>.plist` holds it (read with no tool
# run, by the observer); the receipts that list a file (`pkgutil --file-info-plist <path>`); and the files a receipt lists
# (`pkgutil --only-files --files <identifier>`, relative to its install location).
# =============================================================================
#
# The port of crates/hostkeeper-install/src/macos_pkg/receipt.rs.
#
# Deviations from the Rust: a plist is read with komira's `plist` (XML or binary), whose error text is komira's; an error is one
# struct with a kind and the Rust `Display` text; a `Missing` names its key as a `String`.
# =============================================================================

from plist import PlistKind, PlistValue, read_plist

from hostkeeper_install._text import lines, utf8_lossy

comptime NO_RECEIPT = "No receipt for"
"""What `pkgutil` prints, exiting 1, for an identifier macOS has no receipt of: `No receipt for 'x' found at '/'.`"""


struct Receipt(Copyable, Equatable, Movable):
    """A package's receipt: its identifier, its version, and the logical directory its files are relative to (the volume joined
    with the install location)."""

    var identifier: String
    var version: String
    var prefix: String

    def __init__(out self, identifier: String, version: String, prefix: String):
        self.identifier = identifier.copy()
        self.version = version.copy()
        self.prefix = prefix.copy()

    def path_of(self, listed: String) -> String:
        """The logical absolute path of a file the receipt lists relative to its prefix."""
        return join(self.prefix, listed)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.identifier == other.identifier and self.version == other.version and self.prefix == other.prefix
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct ReceiptError(Copyable, Equatable, Movable, Writable):
    """Why an answer of `pkgutil` or a receipt file was not read."""

    comptime PLIST: Int = 0
    comptime MISSING: Int = 1
    comptime CUT: Int = 2
    var kind: Int
    var text: String
    """`PLIST`: why it is no plist; `MISSING`: the key."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    @staticmethod
    def plist(why: String) -> Self:
        return Self(Self.PLIST, why)

    @staticmethod
    def missing(what: String) -> Self:
        return Self(Self.MISSING, what)

    @staticmethod
    def cut() -> Self:
        return Self(Self.CUT, String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.PLIST:
            writer.write("is no property list: ", self.text)
        elif self.kind == Self.MISSING:
            writer.write("has no ", self.text)
        else:
            writer.write("is longer than a tool's output may be, so it may be cut")


def pkg_info_args(identifier: String) -> List[String]:
    """The `pkgutil` arguments of a receipt."""
    var out = List[String]()
    out.append("--pkg-info-plist")
    out.append(identifier)
    return out^


def file_info_args(path: String) -> List[String]:
    """The `pkgutil` arguments of the receipts that list a file."""
    var out = List[String]()
    out.append("--file-info-plist")
    out.append(path)
    return out^


def files_args(identifier: String) -> List[String]:
    """The `pkgutil` arguments of the files a receipt lists."""
    var out = List[String]()
    out.append("--only-files")
    out.append("--files")
    out.append(identifier)
    return out^


def forget_args(identifier: String) -> List[String]:
    """The `pkgutil` arguments that forget a receipt."""
    var out = List[String]()
    out.append("--forget")
    out.append(identifier)
    return out^


def _dictionary(bytes: Span[UInt8, _]) raises ReceiptError -> PlistValue:
    var value: PlistValue
    try:
        value = read_plist(bytes)
    except e:
        raise ReceiptError.plist(String(e))
    if value.kind() != PlistKind.DICTIONARY:
        raise ReceiptError.plist("not a dictionary")
    return value^


def _text_of(dict: PlistValue, key: String) -> Optional[String]:
    """The text of the key `key`; `None` when it is absent or no text."""
    try:
        if dict.has(key):
            ref value = dict.get(key)
            if value.kind() == PlistKind.STRING:
                return Optional[String](value.as_string())
    except:
        pass
    return None


def parse_pkg_info(stdout: Span[UInt8, _]) raises ReceiptError -> Receipt:
    """The receipt of `pkgutil --pkg-info-plist`'s output (`pkgid`, `pkg-version`, `volume`, `install-location`)."""
    var dict = _dictionary(stdout)
    var id = _text_of(dict, "pkgid")
    if not id:
        raise ReceiptError.missing("pkgid")
    var version = _text_of(dict, "pkg-version")
    if not version:
        raise ReceiptError.missing("pkg-version")
    var location = _text_of(dict, "install-location")
    if not location:
        raise ReceiptError.missing("install-location")
    var volume = _text_of(dict, "volume").or_else("/")
    return Receipt(id.value(), version.value(), join(volume, location.value()))


def parse_receipt_file(bytes: Span[UInt8, _]) raises ReceiptError -> Receipt:
    """The receipt file `/var/db/receipts/<identifier>.plist`'s reading (`PackageIdentifier`, `PackageVersion`,
    `InstallPrefixPath`), binary or XML."""
    var dict = _dictionary(bytes)
    var id = _text_of(dict, "PackageIdentifier")
    if not id:
        raise ReceiptError.missing("PackageIdentifier")
    var version = _text_of(dict, "PackageVersion")
    if not version:
        raise ReceiptError.missing("PackageVersion")
    var prefix = _text_of(dict, "InstallPrefixPath").or_else("")
    return Receipt(id.value(), version.value(), join("/", prefix))


def receipt_file(identifier: String) -> String:
    """The logical path of a package's receipt file."""
    return "/var/db/receipts/" + identifier + ".plist"


def _member(dict: PlistValue, key: String) -> Optional[PlistValue]:
    """A copy of the member `key` of the dictionary `dict`; `None` when it has none."""
    try:
        if dict.has(key):
            return Optional[PlistValue](dict.get(key).copy())
    except:
        pass
    return None


def _element(array: PlistValue, at: Int) -> Optional[PlistValue]:
    """A copy of the element `at` of the array `array`."""
    try:
        return Optional[PlistValue](array.at(at).copy())
    except:
        return None


def parse_file_info(stdout: Span[UInt8, _]) raises ReceiptError -> List[String]:
    """The identifiers of the receipts `pkgutil --file-info-plist` says list the file: the `pkgid` of each entry of its
    `path-info`. No `path-info`: no receipt lists it."""
    var dict = _dictionary(stdout)
    var out = List[String]()
    var infos = _member(dict, "path-info")
    if not infos:
        return out^
    if infos.value().kind() != PlistKind.ARRAY:
        raise ReceiptError.missing("path-info array")
    for i in range(len(infos.value())):
        var info = _element(infos.value(), i)
        if not info or info.value().kind() != PlistKind.DICTIONARY:
            raise ReceiptError.missing("pkgid")
        var id = _text_of(info.value(), "pkgid")
        if not id:
            raise ReceiptError.missing("pkgid")
        out.append(id.value())
    return out^


def parse_files(stdout: Span[UInt8, _], cut: Bool) raises ReceiptError -> List[String]:
    """The files of `pkgutil --only-files --files`' output, one a line, relative to the prefix."""
    if cut:
        raise ReceiptError.cut()
    var out = List[String]()
    for line in lines(utf8_lossy(stdout)):
        if line.byte_length() > 0:
            out.append(line.copy())
    return out^


def join(base: String, rest: String) -> String:
    """`rest` below the logical directory `base`, as one logical absolute path."""
    var parts = List[String]()
    for piece in base.split("/"):
        var part = String(piece)
        if part.byte_length() > 0 and part != ".":
            parts.append(part^)
    for piece in rest.split("/"):
        var part = String(piece)
        if part.byte_length() > 0 and part != ".":
            parts.append(part^)
    var out = String()
    for part in parts:
        out += "/" + part
    if out.byte_length() == 0:
        return "/"
    return out^
