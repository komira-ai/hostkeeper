# =============================================================================
# test_macos_receipt.mojo -- the reading of receipts and of `pkgutil`'s answers.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/macos_pkg/receipt_tests.rs (all its tests, under the same names). The plists are
# written with komira's `plist` (XML) and, for the binary form a Mac's receipt file has, by `_binary_dict` below, which lays out
# the objects, the offset table and the trailer of a binary property list of strings.
#
# New in the Mojo port: the text of each error by exact equality.
#
# No fixture file is read.
# =============================================================================

from plist import PlistKind, PlistValue, write_plist_xml
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_install.macos_receipt import (
    NO_RECEIPT,
    Receipt,
    ReceiptError,
    file_info_args,
    files_args,
    forget_args,
    join,
    parse_file_info,
    parse_files,
    parse_pkg_info,
    parse_receipt_file,
    pkg_info_args,
    receipt_file,
)


def _text(s: String) -> PlistValue:
    return PlistValue(string=s)


def _xml(var value: PlistValue) raises -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(write_plist_xml(value).as_bytes())
    return out^


def _info(keys: List[String], var values: List[PlistValue]) raises -> List[UInt8]:
    var dict = PlistValue(PlistKind.DICTIONARY)
    for i in range(len(keys)):
        dict.insert(keys[i], values[i].copy())
    return _xml(dict^)


def _strings(keys: List[String], values: List[String]) raises -> List[UInt8]:
    var plists = List[PlistValue]()
    for v in values:
        plists.append(_text(v))
    return _info(keys, plists^)


def _bstr(text: String) -> List[UInt8]:
    """A binary plist ASCII string object."""
    var out = List[UInt8]()
    var n = text.byte_length()
    if n < 15:
        out.append(UInt8(0x50 + n))
    else:
        out.append(UInt8(0x5F))
        out.append(UInt8(0x10))
        out.append(UInt8(n))
    out.extend(text.as_bytes())
    return out^


def _binary_dict(keys: List[String], values: List[String]) -> List[UInt8]:
    """A binary property list: a dictionary of strings to strings (fewer than 15 entries, strings shorter than 256 bytes)."""
    var n = len(keys)
    var objects = List[List[UInt8]]()
    var head = List[UInt8]()
    head.append(UInt8(0xD0 + n))
    for i in range(n):
        head.append(UInt8(1 + i))
    for i in range(n):
        head.append(UInt8(1 + n + i))
    objects.append(head^)
    for k in keys:
        objects.append(_bstr(k))
    for v in values:
        objects.append(_bstr(v))
    var out = List[UInt8]()
    out.extend("bplist00".as_bytes())
    var offsets = List[Int]()
    for o in objects:
        offsets.append(len(out))
        out.extend(o.copy())
    var table = len(out)
    for off in offsets:
        out.append(UInt8(off))
    for _ in range(6):
        out.append(UInt8(0))
    out.append(UInt8(0))
    out.append(UInt8(1))
    out.append(UInt8(1))
    for value in [len(objects), 0, table]:
        for shift in range(7, -1, -1):
            out.append(UInt8((value >> (shift * 8)) & 0xFF))
    return out^


def _names(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item)
    return out^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def _refused(call: String, bytes: List[UInt8]) raises -> ReceiptError:
    try:
        if call == "pkg_info":
            _ = parse_pkg_info(Span(bytes))
        elif call == "receipt_file":
            _ = parse_receipt_file(Span(bytes))
        else:
            _ = parse_file_info(Span(bytes))
    except e:
        return e.copy()
    raise Error("taken: the answer was read")


# Proves the pkg-info of a receipt with a volume and a location joins them. Catches a prefix of the location alone.
def test_the_pkg_info_of_a_receipt_with_a_volume_and_a_location_joins_them() raises:
    var out = _strings(
        _names("pkgid", "pkg-version", "volume", "install-location"),
        _names("com.example.hello", "1.2.0", "/", "Library/Application Support"),
    )
    assert_true(
        parse_pkg_info(Span(out)) == Receipt("com.example.hello", "1.2.0", "/Library/Application Support")
    )


# Proves a pkg-info without a volume is relative to `/`. Catches a missing volume refused.
def test_the_pkg_info_without_a_volume_is_relative_to_slash() raises:
    var out = _strings(_names("pkgid", "pkg-version", "install-location"), _names("a.b", "1", "/"))
    assert_equal(parse_pkg_info(Span(out)).prefix, "/")


# Proves a pkg-info on another volume has that volume in its prefix. Catches a prefix that drops the volume.
def test_the_pkg_info_on_another_volume_has_that_volume_in_its_prefix() raises:
    var out = _strings(
        _names("pkgid", "pkg-version", "volume", "install-location"), _names("a.b", "1", "/Volumes/Data", "opt")
    )
    var receipt = parse_pkg_info(Span(out))
    assert_equal(receipt.prefix, "/Volumes/Data/opt")
    assert_equal(receipt.path_of("x/./y"), "/Volumes/Data/opt/x/y")


# Proves a pkg-info missing a key names the key. Catches a missing key reported without its name.
def test_the_pkg_info_missing_a_key_names_the_key() raises:
    var keys = _names("pkgid", "pkg-version", "install-location")
    var values = _names("a.b", "1", "/")
    for skip in range(3):
        var kept_keys = List[String]()
        var kept_values = List[String]()
        for at in range(3):
            if at != skip:
                kept_keys.append(keys[at])
                kept_values.append(values[at])
        var out = _strings(kept_keys, kept_values)
        assert_true(_refused("pkg_info", out^) == ReceiptError.missing(keys[skip]))
    assert_equal(String(ReceiptError.missing("pkgid")), "has no pkgid")


# Proves a pkg-info with a key that is not text is missing it. Catches a boolean read as a name.
def test_the_pkg_info_with_a_key_that_is_not_text_is_missing_it() raises:
    var values = List[PlistValue]()
    values.append(PlistValue(boolean=True))
    values.append(_text("1"))
    values.append(_text("/"))
    var out = _info(_names("pkgid", "pkg-version", "install-location"), values^)
    assert_true(_refused("pkg_info", out^) == ReceiptError.missing("pkgid"))


# Proves an answer that is not a plist or not a dictionary is refused. Catches the text of a failed tool read as a receipt.
def test_an_answer_that_is_not_a_plist_or_not_a_dictionary_is_refused() raises:
    assert_equal(_refused("pkg_info", _bytes("No receipt")).kind, ReceiptError.PLIST)
    var array = _xml(PlistValue(PlistKind.ARRAY))
    var not_dict = _refused("pkg_info", array^)
    assert_true(not_dict == ReceiptError.plist("not a dictionary"))
    assert_equal(String(not_dict), "is no property list: not a dictionary")
    assert_equal(_refused("receipt_file", List[UInt8]()).kind, ReceiptError.PLIST)
    assert_equal(_refused("file_info", _bytes("x")).kind, ReceiptError.PLIST)


# Proves a receipt file is read in binary and in XML. Catches a receipt file read in one form only.
def test_a_receipt_file_is_read_in_binary_and_in_xml() raises:
    var keys = _names("PackageIdentifier", "PackageVersion", "InstallPrefixPath")
    var values = _names("com.example.hello", "1.2.0", "Library")
    var want = Receipt("com.example.hello", "1.2.0", "/Library")
    var binary = _binary_dict(keys, values)
    var xml = _strings(keys, values)
    assert_true(parse_receipt_file(Span(binary)) == want)
    assert_true(parse_receipt_file(Span(xml)) == want)


# Proves a receipt file without a prefix installs at `/`. Catches an absent prefix refused or read as relative.
def test_a_receipt_file_without_a_prefix_installs_at_slash() raises:
    var out = _binary_dict(_names("PackageIdentifier", "PackageVersion"), _names("a.b", "1"))
    assert_equal(parse_receipt_file(Span(out)).prefix, "/")


# Proves a receipt file missing its identifier or version names it. Catches a receipt with no identity accepted.
def test_a_receipt_file_missing_its_identifier_or_version_names_it() raises:
    var no_id = _strings(_names("PackageVersion"), _names("1"))
    assert_true(_refused("receipt_file", no_id^) == ReceiptError.missing("PackageIdentifier"))
    var no_version = _strings(_names("PackageIdentifier"), _names("a"))
    assert_true(_refused("receipt_file", no_version^) == ReceiptError.missing("PackageVersion"))


def _path_info(pkgids: List[String]) raises -> PlistValue:
    var array = PlistValue(PlistKind.ARRAY)
    for id in pkgids:
        var d = PlistValue(PlistKind.DICTIONARY)
        d.insert("pkgid", _text(id))
        array.append(d^)
    return array^


def _file_info(path_info: PlistValue) raises -> List[UInt8]:
    var d = PlistValue(PlistKind.DICTIONARY)
    d.insert("path", _text("/Library/x"))
    d.insert("path-info", path_info.copy())
    return _xml(d^)


# Proves file-info lists the pkgid of each receipt. Catches a receipt left out of the owners.
def test_file_info_lists_the_pkgid_of_each_receipt() raises:
    var out = _file_info(_path_info(_names("a.b", "c.d")))
    var got = parse_file_info(Span(out))
    assert_true(got == _names("a.b", "c.d"))


# Proves file-info without `path-info`, or with an empty one, has no receipt. Catches a file with no owner reported owned.
def test_file_info_without_path_info_has_no_receipt() raises:
    var d = PlistValue(PlistKind.DICTIONARY)
    d.insert("path", _text("/Library/x"))
    var out = _xml(d^)
    assert_equal(len(parse_file_info(Span(out))), 0)
    var empty = _file_info(_path_info(List[String]()))
    assert_equal(len(parse_file_info(Span(empty))), 0)


# Proves a `path-info` that is not an array is refused. Catches an unreadable `path-info` read as "no receipt lists the
# file", so a conflict passes.
def test_file_info_with_a_path_info_that_is_not_an_array_is_refused() raises:
    var out = _file_info(_text("x"))
    var refusal = _refused("file_info", out^)
    assert_true(refusal == ReceiptError.missing("path-info array"))


# Proves an entry lacking a pkgid, or not a dictionary, is refused. Catches a malformed owner skipped.
def test_file_info_with_an_entry_lacking_a_pkgid_is_refused() raises:
    var entries = PlistValue(PlistKind.ARRAY)
    var good = PlistValue(PlistKind.DICTIONARY)
    good.insert("pkgid", _text("a.b"))
    entries.append(good^)
    var other = PlistValue(PlistKind.DICTIONARY)
    other.insert("other", _text("x"))
    entries.append(other^)
    assert_true(_refused("file_info", _file_info(entries)) == ReceiptError.missing("pkgid"))
    var not_dict = PlistValue(PlistKind.ARRAY)
    not_dict.append(_text("x"))
    assert_true(_refused("file_info", _file_info(not_dict)) == ReceiptError.missing("pkgid"))


# Proves `parse_files` gives one path a line and skips blank lines. Catches a blank line read as a path.
def test_parse_files_gives_one_path_a_line_and_skips_blank_lines() raises:
    var listing = _bytes("a/b\n\nc\n")
    assert_true(parse_files(Span(listing), False) == _names("a/b", "c"))
    var nothing = List[UInt8]()
    assert_equal(len(parse_files(Span(nothing), False)), 0)


# Proves a cut listing is refused. Catches a listing cut at the output cap read as the whole list, so files are left behind.
def test_parse_files_of_a_cut_listing_is_refused() raises:
    var refused = False
    var refusal = ReceiptError.missing("x")
    var listing = _bytes("a\n")
    try:
        _ = parse_files(Span(listing), True)
    except e:
        refusal = e.copy()
        refused = True
    assert_true(refused)
    assert_true(refusal == ReceiptError.cut())
    assert_equal(String(refusal), "is longer than a tool's output may be, so it may be cut")


# Proves `join` makes one absolute path and drops empty and dot parts. Catches a doubled slash or a dot kept.
def test_join_makes_one_absolute_path_and_drops_empty_and_dot_parts() raises:
    assert_equal(join("/", ""), "/")
    assert_equal(join("/", "a/b"), "/a/b")
    assert_equal(join("/Library//", "./x//y"), "/Library/x/y")
    assert_equal(join("", "x"), "/x")


# Proves the `pkgutil` arguments and the receipt file path. Catches a changed argument list.
def test_the_pkgutil_arguments_and_the_receipt_file_path() raises:
    assert_true(pkg_info_args("a.b") == _names("--pkg-info-plist", "a.b"))
    assert_true(file_info_args("/x") == _names("--file-info-plist", "/x"))
    assert_true(files_args("a.b") == _names("--only-files", "--files", "a.b"))
    assert_true(forget_args("a.b") == _names("--forget", "a.b"))
    assert_equal(receipt_file("a.b"), "/var/db/receipts/a.b.plist")
    assert_equal(NO_RECEIPT, "No receipt for")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
