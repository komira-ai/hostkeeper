# =============================================================================
# test_macos_payload.mojo -- the `Bom` listing, the entry rules and the jobs' plists.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/macos_pkg/payload_tests.rs (all its tests, under the same names). A tree of entries
# is `Tree` of `macos_tree` (the Rust `BTreeMap<String, Meta>`); an error is one struct with a kind and the Rust `Display`
# text, which is asserted whole.
#
# No fixture file is read.
# =============================================================================

from plist import PlistKind, PlistValue, write_plist_xml
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import mkdir_p, write_atomic
from hostkeeper_steps.fakes import scratch

from hostkeeper_install._sys import join
from hostkeeper_install.host import GID_ADMIN, GID_WHEEL, Kind, Meta
from hostkeeper_install.macos_payload import PayloadError, check, check_jobs, owned, parse_bom, plist_path
from hostkeeper_install.macos_tree import Tree
from hostkeeper_launchd.label import Label

comptime LABEL = "com.example.hello"
comptime HOME = "/Library/Application Support/hello"
comptime BIN = "/Library/Application Support/hello/bin/hello"
comptime PLIST = "/Library/LaunchDaemons/com.example.hello.plist"


def _label() raises -> Label:
    return Label.parse(LABEL)


def _meta(kind: Kind, mode: Int, gid: Int) -> Meta:
    return Meta(kind, mode, UInt32(0), UInt32(gid))


def _dir() -> Meta:
    return _meta(Kind.DIR, 0o755, GID_WHEEL)


def _file(mode: Int) -> Meta:
    return _meta(Kind.FILE, mode, GID_WHEEL)


def _valid() -> Tree:
    var tree = Tree()
    var dirs: List[String] = [
        "/Library",
        "/Library/Application Support",
        "/Library/LaunchDaemons",
        HOME,
        "/Library/Application Support/hello/bin",
    ]
    for path in dirs:
        tree.insert(path, _dir())
    tree.insert(BIN, _file(0o755))
    tree.insert(PLIST, _file(0o644))
    return tree^


def _checked(bom: Tree, payload: Tree) raises -> PayloadError:
    try:
        check(bom, payload)
    except e:
        return e.copy()
    raise Error("taken: the check passed")


def _verdict(tree: Tree) raises -> PayloadError:
    return _checked(tree, tree)


def _bom_refused(line: String) raises -> PayloadError:
    try:
        _ = parse_bom(line)
    except e:
        return e.copy()
    raise Error("taken: the listing was read")


# Proves the expected path of a label's plist. Catches a job plist looked for elsewhere.
def test_the_expected_path_of_a_labels_plist() raises:
    assert_equal(plist_path(_label()), PLIST)


# Proves `parse_bom` reads dot and dot-slash paths with mode, uid and gid. Catches a path read with its dot, or a mode read
# as decimal.
def test_parse_bom_reads_dot_and_dot_slash_paths_with_mode_uid_and_gid() raises:
    var listing = ".\t40755\t0\t0\n./Library\t40755\t0\t80\n\n./Library/x\t100644\t0\t0\n./Library/l\t120755\t0\t0\n"
    var bom = parse_bom(listing)
    assert_equal(len(bom), 3)
    assert_true(bom.get("/Library").value() == _meta(Kind.DIR, 0o755, GID_ADMIN))
    assert_true(bom.get("/Library/x").value() == _file(0o644))
    assert_true(bom.get("/Library/l").value().kind == Kind.LINK)


# Proves `parse_bom` keeps the setuid bit of a listed file. Catches the special bits dropped, so a setuid file passes.
def test_parse_bom_keeps_the_setuid_bit_of_a_listed_file() raises:
    assert_equal(parse_bom("./x\t104755\t0\t0\n").get("/x").value().mode, 0o4755)


# Proves `parse_bom` of nothing is empty. Catches a root entry listed.
def test_parse_bom_of_nothing_is_empty() raises:
    assert_equal(len(parse_bom("")), 0)
    assert_equal(len(parse_bom(".\t40755\t0\t0\n")), 0)


# Proves `parse_bom` refuses a line that is not path, mode, uid and gid. Catches a malformed listing line skipped, so the Bom
# reads as listing less.
def test_parse_bom_refuses_a_line_that_is_not_path_mode_uid_gid() raises:
    var lines: List[String] = [
        "./x\t100644\t0",
        "./x\t100644\t0\t0\textra",
        "x\t100644\t0\t0",
        "./x\tzz\t0\t0",
        "./x\t100644\troot\t0",
        "./x\t100644\t0\twheel",
        "./x\t100644\t-1\t0",
        "no tabs here",
    ]
    for line in lines:
        assert_true(_bom_refused(line) == PayloadError.bad_line(line))
    assert_equal(
        String(PayloadError.bad_line("x")), 'the Bom\'s listing line "x" is not path, mode, uid and gid'
    )


# Proves `parse_bom` refuses a path listed twice. Catches the second entry silently winning.
def test_parse_bom_refuses_a_path_listed_twice() raises:
    var refusal = _bom_refused("./x\t100644\t0\t0\n./x\t100644\t0\t0\n")
    assert_true(refusal == PayloadError.twice("/x"))
    assert_equal(String(refusal), "the Bom lists /x twice")


# Proves a valid payload passes, and a payload with no job needs no plist. Catches a valid payload refused.
def test_a_valid_payload_passes_and_a_payload_with_no_job_needs_no_plist() raises:
    var tree = _valid()
    check(tree, tree)
    tree.remove(PLIST)
    check(tree, tree)


# Proves a Bom entry the payload lacks is refused. Catches a Bom that lists a file the payload lacks passing, so `installer`
# writes less.
def test_a_bom_entry_the_payload_lacks_is_refused() raises:
    var payload = _valid()
    payload.remove(BIN)
    var refusal = _checked(_valid(), payload)
    assert_true(refusal == PayloadError.not_in_payload(BIN))
    assert_equal(String(refusal), "the Bom lists " + BIN + ", which the payload lacks")


# Proves a payload entry the Bom does not list is refused. Catches a payload that holds more than the Bom says.
def test_a_payload_entry_the_bom_does_not_list_is_refused() raises:
    var bom = _valid()
    bom.remove(BIN)
    var refusal = _checked(bom, _valid())
    assert_true(refusal == PayloadError.not_in_bom(BIN))
    assert_equal(String(refusal), "the payload holds " + BIN + ", which the Bom does not list")


# Proves a payload file whose mode differs from the Bom's is refused, with both entries in the text. Catches a payload file
# with a setuid bit that the Bom does not show.
def test_a_payload_file_whose_mode_differs_from_the_boms_is_refused() raises:
    var payload = _valid()
    payload.insert(BIN, _file(0o4755))
    var refusal = _checked(_valid(), payload)
    assert_true(refusal == PayloadError.differs(BIN, _file(0o755), _file(0o4755)))
    assert_equal(
        String(refusal),
        BIN
        + " is Meta { kind: File, mode: 493, uid: 0, gid: 0 } in the Bom and Meta { kind: File, mode: 2541, uid: 0, gid: 0"
        " } in the payload",
    )


# Proves an entry not owned by root is refused. Catches a user's file installed as the package's own.
def test_an_entry_not_owned_by_root_is_refused() raises:
    var tree = _valid()
    tree.insert(BIN, Meta(Kind.FILE, 0o755, UInt32(501), UInt32(GID_WHEEL)))
    var refusal = _verdict(tree)
    assert_true(refusal == PayloadError.not_root(BIN, 501))
    assert_equal(String(refusal), BIN + " is owned by uid 501, not root")


# Proves an entry of group staff is refused. Catches group staff (20) accepted, so any admin-less login can rewrite the file.
def test_an_entry_of_group_staff_is_refused() raises:
    var tree = _valid()
    tree.insert(BIN, _meta(Kind.FILE, 0o755, 20))
    var refusal = _verdict(tree)
    assert_true(refusal == PayloadError.group(BIN, 20))
    assert_equal(String(refusal), BIN + " is of group 20, neither wheel nor admin")


# Proves an entry of group admin is accepted. Catches the admin group refused.
def test_an_entry_of_group_admin_is_accepted() raises:
    var tree = _valid()
    tree.insert(BIN, _meta(Kind.FILE, 0o755, GID_ADMIN))
    check(tree, tree)


# Proves modes with a setid, sticky or write bit for group or others are refused. Catches a writable or setid file passing.
def test_modes_with_a_setid_sticky_or_write_bit_for_group_or_others_are_refused() raises:
    var modes: List[Int] = [0o775, 0o757, 0o4755, 0o2755, 0o1755, 0o4000, 0o020, 0o002]
    for mode in modes:
        var tree = _valid()
        tree.insert(BIN, _file(mode))
        assert_true(_verdict(tree) == PayloadError.mode(BIN, mode))
    assert_equal(
        String(PayloadError.mode(BIN, 0o4755)),
        BIN + " has mode 4755: a setuid, setgid or sticky bit, or writable by group or others",
    )


# Proves a fifo or a device is refused. Catches a special file installed.
def test_a_fifo_or_a_device_is_refused() raises:
    var tree = _valid()
    tree.insert(BIN, _meta(Kind.OTHER, 0o644, GID_WHEEL))
    var refusal = _verdict(tree)
    assert_true(refusal == PayloadError.special(BIN))
    assert_equal(String(refusal), BIN + " is a device, a fifo or a socket")
    var unowned = False
    try:
        owned(BIN, _meta(Kind.OTHER, 0o644, GID_WHEEL))
    except e:
        unowned = e == PayloadError.special(BIN)
    assert_true(unowned)


# Proves the paths of a package are its own to choose. Catches a path rule that refuses a package for where its files go.
def test_paths_are_the_packages_own_to_choose() raises:
    var paths: List[String] = [
        "/usr/local/bin/hello",
        "/Library/Application Support/other/x",
        "/Library/LaunchDaemons/other.plist",
        "/etc/hello.conf",
        "/Library/Application Support/hello/deep/er/file",
    ]
    for path in paths:
        var tree = _valid()
        tree.insert(path, _file(0o644))
        check(tree, tree)
    var tree = _valid()
    tree.insert(PLIST, _meta(Kind.LINK, 0o755, GID_WHEEL))
    tree.insert("/Library", _file(0o644))
    check(tree, tree)


def _job(label: String, program: Optional[String], args: Optional[String], disabled: Int, program_first: Bool) raises -> String:
    """A job plist's text: `disabled` is 0 for no key, 1 for false, 2 for true, 3 for a text."""
    var d = PlistValue(PlistKind.DICTIONARY)
    if label.byte_length() > 0:
        d.insert("Label", PlistValue(string=label))
    if disabled == 1:
        d.insert("Disabled", PlistValue(boolean=False))
    elif disabled == 2:
        d.insert("Disabled", PlistValue(boolean=True))
    elif disabled == 3:
        d.insert("Disabled", PlistValue(string="true"))
    if program:
        d.insert("Program", PlistValue(string=program.value()))
    if args:
        var array = PlistValue(PlistKind.ARRAY)
        array.append(PlistValue(string=args.value()))
        array.append(PlistValue(string="--flag"))
        d.insert("ProgramArguments", array^)
    return write_plist_xml(d)


def _good(label: String = LABEL, program: String = BIN) raises -> String:
    return _job(label, Optional[String](program), None, 2, True)


def _jobs_verdict(name: String, text: Optional[String]) raises -> Optional[PayloadError]:
    """The refusal of `check_jobs` for the label's plist `text` in a payload directory, `None` when it passes."""
    var dir = scratch(test_tmpdir(), "payload_" + name)
    if text:
        var real = join(dir, "Library/LaunchDaemons")
        mkdir_p(real)
        write_atomic(real, LABEL + ".plist", text.value().as_bytes())
    var run = List[Label]()
    run.append(_label())
    try:
        check_jobs(dir, _valid(), run)
    except e:
        return Optional[PayloadError](e.copy())
    return None


# Proves a job of the label's name with a payload program passes. Catches a good job refused.
def test_a_job_of_the_labels_name_with_a_payload_program_passes() raises:
    assert_true(not _jobs_verdict("good", Optional[String](_good())))


# Proves no run label needs no plist. Catches a plist demanded of a package that runs no job.
def test_no_run_label_needs_no_plist() raises:
    var dir = scratch(test_tmpdir(), "payload_none")
    check_jobs(dir, _valid(), List[Label]())


# Proves a run label whose plist the Bom does not list, or lists as a directory, is refused. Catches a job whose plist the
# install would not write.
def test_a_run_label_whose_plist_the_bom_does_not_list_is_refused() raises:
    var dir = scratch(test_tmpdir(), "payload_nolist")
    var run = List[Label]()
    run.append(_label())
    var bom = _valid()
    bom.remove(PLIST)
    var refused = False
    try:
        check_jobs(dir, bom, run)
    except e:
        refused = e == PayloadError.no_plist(LABEL, PLIST)
        assert_equal(String(e), "the run label " + LABEL + " has no plist " + PLIST + " in the payload")
    assert_true(refused)
    bom.insert(PLIST, _dir())
    refused = False
    try:
        check_jobs(dir, bom, run)
    except e:
        refused = e == PayloadError.no_plist(LABEL, PLIST)
    assert_true(refused)


# Proves a plist the payload lacks on disk is no job. Catches a missing plist file passing.
def test_a_plist_the_payload_lacks_on_disk_is_no_job() raises:
    var got = _jobs_verdict("missing", None)
    assert_true(Bool(got))
    assert_equal(got.value().kind, PayloadError.BAD_PLIST)
    assert_equal(got.value().a, PLIST)


# Proves a plist that is not a dictionary is refused. Catches an array plist read as a job.
def test_a_plist_that_is_not_a_dictionary_is_refused() raises:
    var array = write_plist_xml(PlistValue(PlistKind.ARRAY))
    var got = _jobs_verdict("array", Optional[String](array))
    assert_true(got.value() == PayloadError.bad_plist(PLIST, "not a dictionary"))
    assert_equal(String(got.value()), PLIST + " is no property list of a job: not a dictionary")


# Proves a plist that is not a plist is refused. Catches garbage read as a job.
def test_a_plist_that_is_not_a_plist_is_refused() raises:
    var got = _jobs_verdict("garbage", Optional[String]("not a plist at all"))
    assert_equal(got.value().kind, PayloadError.BAD_PLIST)
    assert_equal(got.value().a, PLIST)


# Proves a plist whose label differs or is missing is refused. Catches a plist whose `Label` differs from the run label,
# which would enable another job.
def test_a_plist_whose_label_differs_or_is_missing_is_refused() raises:
    var other = _jobs_verdict("label", Optional[String](_good("com.example.other")))
    assert_true(other.value() == PayloadError.label(PLIST, "com.example.other", LABEL))
    assert_equal(
        String(other.value()), PLIST + ' has the Label "com.example.other", not "' + LABEL + '"'
    )
    var none = _jobs_verdict("nolabel", Optional[String](_job("", Optional[String](BIN), None, 2, True)))
    assert_true(none.value() == PayloadError.label(PLIST, "", LABEL))


# Proves a job need not be disabled: no key, false and a text all pass. Catches the package's choice of what runs at load
# taken from it.
def test_a_job_need_not_be_disabled() raises:
    for disabled in [0, 1, 3]:
        assert_true(not _jobs_verdict("disabled", Optional[String](_job(LABEL, Optional[String](BIN), None, disabled, True))))


# Proves program arguments name the program when `Program` is absent. Catches a job with only arguments refused.
def test_program_arguments_name_the_program_when_program_is_absent() raises:
    assert_true(not _jobs_verdict("args", Optional[String](_job(LABEL, None, Optional[String](BIN), 2, True))))


# Proves `Program` wins over the program arguments. Catches the arguments read before `Program`.
def test_program_wins_over_program_arguments() raises:
    assert_true(
        not _jobs_verdict(
            "both", Optional[String](_job(LABEL, Optional[String](BIN), Optional[String]("/not/in/payload"), 2, True))
        )
    )
    var wrong = _jobs_verdict(
        "wrong", Optional[String](_job(LABEL, Optional[String]("/not/in/payload"), Optional[String](BIN), 2, True))
    )
    assert_true(wrong.value() == PayloadError.program(PLIST, "/not/in/payload"))
    assert_equal(String(wrong.value()), PLIST + ' names the program "/not/in/payload", which is no file of the payload')


# Proves a program that is no file of the payload is refused. Catches a program outside the payload, which the install would
# not have put there.
def test_a_program_that_is_no_file_of_the_payload_is_refused() raises:
    var as_dir = _jobs_verdict("dir", Optional[String](_job(LABEL, Optional[String](HOME), None, 2, True)))
    assert_true(as_dir.value() == PayloadError.program(PLIST, HOME))
    var none = _jobs_verdict("noprog", Optional[String](_job(LABEL, None, None, 2, True)))
    assert_true(none.value() == PayloadError.program(PLIST, ""))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
