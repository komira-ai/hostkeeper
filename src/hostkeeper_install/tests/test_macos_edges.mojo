# =============================================================================
# test_macos_edges.mojo -- the edges of the `macos-pkg` installer's readers and steps the other tests of it do not reach: a Bom
# line with a bad number, the spelling of an error, a character reference in hexadecimal, a record whose member has the wrong
# type, a listing the installer cannot read, and the checks of an installed file against its copy.
# =============================================================================
#
# New in the Mojo port: the Rust crate reaches these through `serde`, `std::fmt` and its own derives, which Mojo's modules write
# out by hand; each case here is a case of the Rust behaviour those stand for.
#
# Deviations from the Rust: none; there is no Rust test to differ from.
#
# Not ported: nothing.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import chmod, mkdir_p, write_atomic
from hostkeeper_steps.fakes import scratch

from hostkeeper_install._sys import join, lstat, symlink
from hostkeeper_install.fakes_apt_verbs import write_text
from hostkeeper_install.fakes_mac import Fault, IDENTIFIER
from hostkeeper_install.fakes_mac_rig import Rig, installed, replaces, v1
from hostkeeper_install.host import Kind, logical
from hostkeeper_install.macos_activate import Activated, Replaced, same
from hostkeeper_install.macos_order import Order
from hostkeeper_install.macos_payload import PayloadError, parse_bom
from hostkeeper_install.macos_ports import code_debug
from hostkeeper_install.macos_record import PkgRecord
from hostkeeper_install.macos_shape import ShapeError, _first, check
from hostkeeper_install.macos_signature import SignatureError, leaf_fingerprint
from hostkeeper_install.macos_signers import SignersError
from hostkeeper_install.macos_tree import kind_debug
from hostkeeper_install.macos_xml import XmlError, elements
from hostkeeper_install.outcome import Failure, Reason
from hostkeeper_install.program import ProgramError, check as check_program
from hostkeeper_install.tools import OUTPUT_MAX, Tool


def _bad_line(listing: String) raises -> String:
    """The text of the error `parse_bom` raises for `listing`; raises when it accepts it."""
    try:
        _ = parse_bom(listing)
    except e:
        return String(e)
    raise Error("taken: parse_bom accepted a bad listing")


def _entity(text: String) raises -> String:
    """The text of the error `elements` raises for `text`; raises when it accepts it."""
    try:
        _ = elements(text)
    except e:
        return String(e)
    raise Error("taken: elements accepted a bad reference")


def _record_error(text: String) raises -> String:
    try:
        _ = PkgRecord.from_json(text)
    except e:
        return String(e)
    raise Error("taken: from_json accepted a bad record")


def _shape_error(expanded: String) raises -> String:
    try:
        _ = check(expanded, "com.example.hello", "1.2.0")
    except e:
        return String(e)
    raise Error("taken: check accepted a bad expansion")


def _failure(rig: Rig, order: Order, dir: String, from_: Optional[Replaced]) raises -> Failure:
    try:
        _ = rig.activate(order, dir, from_)
    except e:
        return e.copy()
    raise Error("taken: activate succeeded")


# Proves a Bom line whose uid is empty or past 32 bits is a bad line, and a mode of zero is written as `0`. Catches a number read
# from nothing as zero, a uid that wraps past 32 bits, or a mode of zero written as nothing.
def test_a_bom_line_with_an_empty_or_an_oversized_number_is_a_bad_line_and_mode_zero_reads_as_zero() raises:
    var empty = "./a\t100644\t\t0"
    assert_equal(_bad_line(empty), 'the Bom\'s listing line "' + empty + '" is not path, mode, uid and gid')
    var wide = "./a\t100644\t4294967296\t0"
    assert_equal(_bad_line(wide), 'the Bom\'s listing line "' + wide + '" is not path, mode, uid and gid')
    assert_equal(
        String(PayloadError.mode("/p", 0)),
        "/p has mode 0: a setuid, setgid or sticky bit, or writable by group or others",
    )


# Proves the signers file's size refusal and a mode of zero are written as the Rust writes them. Catches a refusal that names no
# size, or a mode of zero written as nothing.
def test_the_signers_files_refusals_are_written_with_their_numbers() raises:
    assert_equal(String(SignersError.too_large()), "is larger than 16384 bytes")
    assert_equal(String(SignersError.writable_by_others(0)), "has mode 0, which a group or others can write")


# Proves two signature errors are equal only when their kind, text and exit code all are. Catches an equality that ignores the
# text or the exit code.
def test_signature_errors_differ_by_kind_text_and_exit_code() raises:
    var one = SignatureError.exit(Optional[Int](1), "a")
    assert_true(one == SignatureError.exit(Optional[Int](1), "a"))
    assert_true(one != SignatureError.exit(Optional[Int](1), "b"))
    assert_true(one != SignatureError.exit(Optional[Int](), "a"))
    assert_true(one != SignatureError.exit(Optional[Int](2), "a"))
    assert_true(one != SignatureError.no_status())


# Proves a fingerprint block that holds a word of two characters that are not both hex digits ends the fingerprint, so it is none.
# Catches a word such as `0g` read as a hex pair.
def test_a_word_of_two_characters_that_are_not_hex_digits_ends_the_fingerprint() raises:
    assert_false(Bool(leaf_fingerprint("SHA256 Fingerprint:\n   0g 12\n")))
    assert_false(Bool(leaf_fingerprint("SHA256 Fingerprint:\n   1g\n")))


# Proves an exit code is written as the Rust writes an `Option<i32>`, and a kind other than file, directory or link is `Other`.
# Catches a missing code written as a number.
def test_an_exit_code_and_a_special_kind_are_written_as_rust_writes_them() raises:
    assert_equal(code_debug(Optional[Int](1)), "Some(1)")
    assert_equal(code_debug(Optional[Int]()), "None")
    assert_equal(kind_debug(Kind.OTHER), "Other")
    assert_equal(kind_debug(Kind.LINK), "Link")


# Proves a character reference is read in lower-case or upper-case hexadecimal, and one with no digit or past the last code point
# is refused. Catches `&#xa9;` refused, `&#x;` read as nothing, or a code point past U+10FFFF accepted.
def test_a_hexadecimal_character_reference_is_read_and_a_bad_one_refused() raises:
    var lower = elements("<a>&#xa9;</a>")
    assert_equal(lower[0].text, String(chr(0xA9)))
    var upper = elements("<a>&#xA9;</a>")
    assert_equal(upper[0].text, String(chr(0xA9)))
    assert_equal(_entity("<a>&#x;</a>"), String(XmlError.entity("#x")))
    assert_equal(_entity("<a>&#x110000;</a>"), String(XmlError.entity("#x110000")))


# Proves a record whose member has the wrong type is refused naming the member. Catches a record read with a `created_dirs`
# that is no list, a directory that is no text, a `pending` that is no boolean, or an identifier that is no text.
def test_a_record_whose_member_has_the_wrong_type_is_refused_naming_it() raises:
    var head = '{"installer":"macos-pkg","identifier":"i","version":"1"'
    assert_equal(
        _record_error(head + ',"created_dirs":5}'),
        "the installed record: invalid type: `created_dirs` is not a sequence",
    )
    assert_equal(
        _record_error(head + ',"created_dirs":[1]}'),
        "the installed record: invalid type: a directory is not a string",
    )
    assert_equal(
        _record_error(head + ',"pending":"yes"}'),
        "the installed record: invalid type: `pending` is not a boolean",
    )
    assert_equal(
        _record_error('{"installer":"macos-pkg","identifier":7,"version":"1"}'),
        "the installed record: invalid type: `identifier` is not a string, expected a string",
    )


# Proves a refusal to read a file of the expansion is written naming it, an expansion that is not there is refused, and an
# unreadable Distribution is refused (when the test's user is not root, which can read it). Catches an unreadable file taken for
# an absent one, or an expansion that is not there taken for an empty one.
def test_an_expansion_or_a_distribution_that_cannot_be_read_is_refused_naming_it() raises:
    assert_equal(String(ShapeError.read("the Distribution", "denied")), "cannot read the Distribution: denied")
    var dir = scratch(test_tmpdir(), "edge-shape")
    var missing = _shape_error(join(dir, "absent"))
    assert_true(missing.startswith("cannot read the expansion: "), missing)
    var expanded = join(dir, "expanded")
    mkdir_p(expanded)
    write_atomic(expanded, "Distribution", "<installer-gui-script/>".as_bytes())
    chmod(join(expanded, "Distribution"), 0o000)
    var denied = lstat(expanded).value().uid != 0
    if denied:
        var refused = _shape_error(expanded)
        assert_true(refused.startswith("cannot read the Distribution: "), refused)
    else:
        _ = check(expanded, "com.example.hello", "1.2.0")
    chmod(join(expanded, "Distribution"), 0o644)


# Proves the first stray entry is the first in byte order whatever the order it is given in. Catches a stray entry reported
# by position in a list the caller did not sort.
def test_the_first_stray_entry_is_the_first_in_byte_order() raises:
    var names: List[String] = ["b", "a", "c"]
    assert_equal(_first(names).value(), "a")
    assert_false(Bool(_first(List[String]())))


# Proves a path below a directory is the logical path with a `.` component dropped. Catches a `.` kept in a logical path.
def test_a_dot_component_below_the_directory_is_dropped_from_a_logical_path() raises:
    assert_equal(logical("/root", "/root/a/./b"), "/a/b")


# Proves a hook program of `/` is the tree itself, which is no file. Catches the tree's root taken for a program.
def test_a_hook_program_that_is_the_root_is_no_file() raises:
    var dir = scratch(test_tmpdir(), "edge-program")
    var failed = False
    try:
        _ = check_program(dir, "/")
    except e:
        failed = True
        assert_equal(String(e), String(ProgramError.not_file("/")))
    assert_true(failed)


# Proves an installed file or link is the copy only when its bytes or target are: the same, a different one, one that is gone, a
# copy that is gone. Catches a file taken for its copy when it is gone, or a link whose target is another.
def test_an_installed_entry_is_its_copy_only_when_its_bytes_or_target_are() raises:
    var dir = scratch(test_tmpdir(), "edge-same")
    write_text(join(dir, "copy"), "bytes")
    write_text(join(dir, "same"), "bytes")
    write_text(join(dir, "other"), "bytes!")
    assert_true(same(join(dir, "copy"), join(dir, "same"), Kind.FILE))
    assert_false(same(join(dir, "copy"), join(dir, "other"), Kind.FILE))
    assert_false(same(join(dir, "copy"), join(dir, "gone"), Kind.FILE))
    assert_false(same(join(dir, "gone"), join(dir, "same"), Kind.FILE))
    symlink("target", join(dir, "link"))
    symlink("target", join(dir, "same-link"))
    symlink("elsewhere", join(dir, "other-link"))
    assert_true(same(join(dir, "link"), join(dir, "same-link"), Kind.LINK))
    assert_false(same(join(dir, "link"), join(dir, "other-link"), Kind.LINK))
    assert_false(same(join(dir, "link"), join(dir, "gone"), Kind.LINK))
    assert_false(same(join(dir, "link"), join(dir, "same"), Kind.LINK))


# Proves what an activate reports is equal only when both fields are. Catches a report that ignores whether the installed version
# was seen, or which.
def test_activated_reports_differ_by_drift_and_by_version() raises:
    assert_true(Activated.none() == Activated(False, Optional[String]()))
    assert_true(Activated.none() != Activated(True, Optional[String]()))
    assert_true(Activated(True, Optional[String]()) != Activated(True, Optional[String]("1")))
    assert_true(Activated(True, Optional[String]("1")) != Activated(True, Optional[String]("2")))
    assert_true(Activated(True, Optional[String]("1")) == Activated(True, Optional[String]("1")))


# Proves a receipt at another version than the record's is drift an activate reports with that version, and the files it lists
# are found through `pkgutil --files`. Catches a receipt at another version taken for no drift.
def test_an_activate_reports_a_receipt_at_another_version_as_drift() raises:
    var i = installed("edge-drift-version")
    i.rig.mac.set_receipt(IDENTIFIER, "0.9", v1().receipt_files())
    var next = i.stage_v2()
    i.rig.mac.clear_calls()
    var done = i.rig.activate(next.order, next.dir, replaces(i.dir1, i.order1))
    assert_true(done == Activated(True, Optional[String]("0.9")))
    assert_equal(i.rig.mac.runs_of(Tool.PKGUTIL, "--only-files"), 1)
    assert_equal(i.rig.mac.receipt(IDENTIFIER).value().version, "2.0")


# Proves a listing of the receipt's files that fails or is cut short ends the activate as `io_error` before anything installs.
# Catches a listing that fails or may be cut being taken as a complete one, which would leave files of the old version behind.
def test_an_activate_refuses_a_listing_of_the_receipts_files_that_fails_or_may_be_cut() raises:
    var failing = installed("edge-files-exit")
    failing.rig.mac.set_receipt(IDENTIFIER, "0.9", v1().receipt_files())
    var next = failing.stage_v2()
    failing.rig.mac.fault(Tool.PKGUTIL, ["--only-files"], Fault.output(1, "", "boom"))
    var err = _failure(failing.rig, next.order, next.dir, replaces(failing.dir1, failing.order1))
    assert_true(err.reason() == Reason.IO_ERROR)
    assert_equal(err.detail(), "pkgutil --files exited Some(1)")

    var cut = installed("edge-files-cut")
    cut.rig.mac.set_receipt(IDENTIFIER, "0.9", v1().receipt_files())
    var again = cut.stage_v2()
    cut.rig.mac.fault(Tool.PKGUTIL, ["--only-files"], Fault.output(0, String("x") * OUTPUT_MAX, ""))
    var err2 = _failure(cut.rig, again.order, again.dir, replaces(cut.dir1, cut.order1))
    assert_true(err2.reason() == Reason.IO_ERROR)
    assert_true(err2.detail().startswith("pkgutil --files "), err2.detail())
    assert_equal(len(cut.rig.mac.calls_of(Tool.INSTALLER)), 1, "2.0 was not installed")


# Proves a version's seal that cannot be deleted is `io_error` (when the test's user is not root, which can delete it). Catches a
# seal left behind being reported as a retired version.
def test_retire_reports_io_error_when_the_seal_cannot_be_deleted() raises:
    var rig = Rig("edge-retire-seal")
    var dir = join(rig.packages, "locked")
    mkdir_p(dir)
    write_text(join(dir, "1.0.seal"), "seal")
    chmod(dir, 0o555)
    var failed = False
    try:
        rig.pkg().retire(join(dir, "1.0"))
    except e:
        failed = True
        assert_true(e.reason() == Reason.IO_ERROR, String(e))
        assert_true(e.detail().startswith("the version's seal: "), e.detail())
    chmod(dir, 0o755)
    assert_equal(failed, rig.euid != 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
