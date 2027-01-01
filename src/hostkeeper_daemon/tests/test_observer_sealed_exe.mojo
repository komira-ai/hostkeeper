# =============================================================================
# test_observer_sealed_exe.mojo -- the executable the observer confirms a repository version by: the program the first `run` unit
# of the version starts, found through its unit file in the extracted tree, and what makes a version have none.
# =============================================================================
#
# The port of the behaviour of `repository_exe`, `exec_start`, `is_plain` and `SealedExe::digest` of
# crates/hostkeeper-daemon/src/observer.rs. The Rust has no test of its own for them (its integration tests reach them only through
# a version that does start a program: apt_orders.rs and own_service.rs, ported in test_apt_orders.mojo and test_own_service.mojo),
# so every test here is written for what the code does: the path it gives, the none it gives, and the digest it gives or does not.
#
# The `.pkg` branch of `repository_exe` (a unit file that is not in the tree is read from the job's plist under
# `Library/LaunchDaemons`) is tested by the last two tests.
#
# Deviations from the Rust: a version is staged by `testing_versions` (`entry_of`, `Versions.add_entry`) and its seal is a file of
# `{}`, as the observer only asks that `<version>.seal` is a regular file; the unit files are written by the test.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import join, mkdir_p, write_private

from hostkeeper_daemon.observer import SealedExe, exec_start, is_plain
from hostkeeper_daemon.repository_ports import parent_path
from hostkeeper_daemon.testing_manifest import manifest_text
from hostkeeper_daemon.testing_orders import own_version
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_daemon.testing_versions import Versions, entry_of

comptime UNITS = "usr/lib/systemd/system"
"""Where a package of the tests puts its unit files in its tree."""
comptime OTHER_UNITS = "lib/systemd/system"
"""The other directory of unit files the observer looks in."""


# The tree of `web` at `version` whose `[units] run` is `run` (TOML text of an array), with its `target.json` and its seal.
def _stage(packages: String, version: String, run: String) raises -> String:
    var made = entry_of("web", version, manifest_text("web", version) + '\n[units]\nrun = ' + run + "\n")
    var dir = Versions(packages).add_entry("web", version, made.entry, made.hook)
    write_private(join(join(packages, "web"), version + ".seal"), String("{}").as_bytes())
    return join(dir, "tree")


# The file `rel` of `tree`, holding `text`.
def _put(tree: String, rel: String, text: String) raises:
    var path = join(tree, rel)
    mkdir_p(parent_path(path))
    write_private(path, text.as_bytes())


# A unit file that starts `program`.
def _unit(program: String) -> String:
    return "[Unit]\nDescription=web\n\n[Service]\nExecStart=" + program + "\n"


def _exe(packages: String, version: String) -> Optional[String]:
    return SealedExe(packages, own_version()).exe_path("web", version)


# Proves the executable of a version is the file under its tree that the `ExecStart=` of its first run unit names, whichever of the two
# unit directories the unit file is in, with the prefixes systemd reads before the command and its arguments left off, and `.`
# components skipped; and that an instance of a template is found through the template's file, and a run unit that is not the
# service's own through its file as well. Catches a program taken from the host instead of the tree, a prefix kept in the path, and an
# instance whose template is not looked for.
def test_the_executable_of_a_version_is_the_program_its_first_run_unit_starts_in_the_tree() raises:
    var scratch = Scratch.new("observer-sealed-exe-path")
    var packages = scratch.path.copy()

    var plain = _stage(packages, "1.0.0", '["web.service"]')
    _put(plain, join(UNITS, "web.service"), _unit("-@/usr/./bin/web --flag"))
    assert_equal(_exe(packages, "1.0.0").value(), join(plain, "usr/bin/web"))

    var other_dir = _stage(packages, "1.1.0", '["web.service"]')
    _put(other_dir, join(OTHER_UNITS, "web.service"), _unit("/usr/sbin/web"))
    assert_equal(_exe(packages, "1.1.0").value(), join(other_dir, "usr/sbin/web"))

    var instance = _stage(packages, "1.2.0", '["web@1.service"]')
    _put(instance, join(UNITS, "web@.service"), _unit("/usr/bin/web-instance"))
    assert_equal(_exe(packages, "1.2.0").value(), join(instance, "usr/bin/web-instance"))

    var foreign = _stage(packages, "1.3.0", '["other.service"]')
    _put(foreign, join(OTHER_UNITS, "other.service"), _unit("/usr/bin/other"))
    assert_equal(_exe(packages, "1.3.0").value(), join(foreign, "usr/bin/other"))
    assert_true(scratch.path.byte_length() > 0, "the scratch directory is kept to here")


# Proves a version whose manifest cannot be read, whose run unit has no unit file in its tree, or whose unit file is not UTF-8 text
# has no executable. Catches an executable invented for a version the daemon cannot read the unit of.
def test_a_version_whose_manifest_or_unit_file_cannot_be_read_has_no_executable() raises:
    var scratch = Scratch.new("observer-sealed-exe-unreadable")
    var packages = scratch.path.copy()

    # A sealed version directory that holds no `target.json`.
    mkdir_p(join(join(packages, "web"), "2.0.0"))
    write_private(join(join(packages, "web"), "2.0.0.seal"), String("{}").as_bytes())
    assert_false(Bool(_exe(packages, "2.0.0")), "no target.json")

    # A run unit with no file in the tree.
    var missing = _stage(packages, "2.1.0", '["web.service"]')
    _put(missing, "usr/bin/web", "program")
    assert_false(Bool(_exe(packages, "2.1.0")), "no unit file")

    # A unit file that is not UTF-8 text.
    var binary = _stage(packages, "2.2.0", '["web.service"]')
    var bytes = List[UInt8]()
    bytes.append(UInt8(0xFF))
    bytes.append(UInt8(0xFE))
    var path = join(binary, join(UNITS, "web.service"))
    mkdir_p(parent_path(path))
    write_private(path, Span(bytes))
    assert_false(Bool(_exe(packages, "2.2.0")), "a unit file that is not text")
    assert_true(scratch.path.byte_length() > 0, "the scratch directory is kept to here")


# Proves a version whose unit file names no program of the tree has no executable: no `ExecStart=`, an empty one, a program that is
# not an absolute path, and an absolute path that climbs out of the tree. Catches a path outside the tree being opened and hashed.
def test_a_unit_file_that_names_no_program_of_the_tree_gives_no_executable() raises:
    var scratch = Scratch.new("observer-sealed-exe-no-program")
    var packages = scratch.path.copy()
    var texts = List[String]()
    texts.append("[Service]\nType=simple\n")
    texts.append("[Service]\nExecStart=\n")
    texts.append("[Service]\nExecStart=-\n")
    texts.append(_unit("bin/web"))
    texts.append(_unit("/usr/../etc/shadow"))
    texts.append(_unit("/"))
    for i in range(len(texts)):
        var version = "3." + String(i) + ".0"
        var tree = _stage(packages, version, '["web.service"]')
        _put(tree, join(UNITS, "web.service"), texts[i])
        assert_false(Bool(_exe(packages, version)), "the unit file " + String(i))
    assert_true(scratch.path.byte_length() > 0, "the scratch directory is kept to here")


# Proves the digest of a version is that of its program when it can be read, and none when the program is a directory, which
# opens and cannot be read. Catches a directory hashed as a file, and a digest for a program that is not there.
def test_the_digest_of_a_program_that_cannot_be_read_is_none() raises:
    var scratch = Scratch.new("observer-sealed-exe-digest")
    var packages = scratch.path.copy()
    var exe = SealedExe(packages, own_version())

    var readable = _stage(packages, "4.0.0", '["web.service"]')
    _put(readable, join(UNITS, "web.service"), _unit("/usr/bin/web"))
    _put(readable, "usr/bin/web", "program")
    assert_true(Bool(exe.digest("web", "4.0.0")), "a file is hashed")

    var directory = _stage(packages, "4.1.0", '["web.service"]')
    _put(directory, join(UNITS, "web.service"), _unit("/usr/bin/web"))
    mkdir_p(join(directory, "usr/bin/web"))
    assert_false(Bool(exe.digest("web", "4.1.0")), "a directory is not")

    var absent = _stage(packages, "4.2.0", '["web.service"]')
    _put(absent, join(UNITS, "web.service"), _unit("/usr/bin/web"))
    assert_false(Bool(exe.digest("web", "4.2.0")), "a program that is not there")
    assert_true(scratch.path.byte_length() > 0, "the scratch directory is kept to here")


# Proves the program of a unit is its first `ExecStart=` line's first word, read after every prefix character systemd allows and
# trimmed, with a line ending in CR LF read as one ending in LF, and that a first `ExecStart=` with no word gives none whatever the
# lines after it say. Catches a prefix kept in the program, a later line taking the place of an empty first one, and a CR kept.
def test_the_program_of_a_unit_is_the_first_word_of_its_first_exec_start() raises:
    assert_equal(exec_start("[Service]\nExecStart=/usr/bin/web\n").value(), "/usr/bin/web")
    assert_equal(exec_start("[Service]\nExecStart=-/usr/bin/web --a b\n").value(), "/usr/bin/web")
    assert_equal(exec_start("ExecStart=@+!:-/bin/x\n").value(), "/bin/x")
    assert_equal(exec_start("  ExecStart=/bin/y\t--z\r\n").value(), "/bin/y")
    assert_equal(exec_start("ExecStart=/bin/first\nExecStart=/bin/second\n").value(), "/bin/first")
    assert_equal(exec_start("ExecStartPre=/bin/pre\nExecStart=/bin/main").value(), "/bin/main")
    assert_false(Bool(exec_start("")))
    assert_false(Bool(exec_start("[Service]\nExecStop=/bin/stop\n")))
    assert_false(Bool(exec_start("ExecStart=\nExecStart=/bin/second\n")))
    assert_false(Bool(exec_start("ExecStart=-@ \n")))


# Proves a path is plain when it is made of names, with empty parts and `.` after the first name skipped as `Path::components`
# skips them, and not plain when it is empty, has `..`, or starts with `.`. Catches a path that climbs out of the tree being taken for
# one inside it.
def test_a_path_is_plain_when_it_is_made_of_names() raises:
    assert_true(is_plain("usr/bin/web"))
    assert_true(is_plain("usr//bin/./web/"))
    assert_true(is_plain("/usr/bin/web"))
    assert_false(is_plain("./usr/bin"))
    assert_false(is_plain("/./usr"))
    assert_false(is_plain("usr/../etc"))
    assert_false(is_plain(".."))
    assert_false(is_plain(""))
    assert_false(is_plain("/"))
    assert_false(is_plain("//"))


comptime LAUNCH_DAEMONS = "Library/LaunchDaemons"
"""Where a `.pkg` puts its jobs' plists in its tree."""


# A launchd plist whose `ProgramArguments` start `program`.
def _plist(program: String) -> String:
    return (
        '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>Label</key><string>web</string>'
        + "<key>ProgramArguments</key><array><string>"
        + program
        + "</string><string>--flag</string></array></dict></plist>\n"
    )


# Proves a `.pkg` version, which has no unit file, has the executable its first run job's plist starts, found under its tree by the
# plist's `Program` (which launchd prefers) or else the first of its `ProgramArguments`, and a plist whose program is not a plain path
# of the tree gives none. Catches a `.pkg` version with no executable to confirm it by, and a program outside the tree being hashed.
def test_the_executable_of_a_pkg_version_is_the_program_of_its_jobs_plist() raises:
    var scratch = Scratch.new("observer-sealed-exe-pkg")
    var packages = scratch.path.copy()

    var arguments = _stage(packages, "4.0.0", '["web.plist"]')
    _put(arguments, join(LAUNCH_DAEMONS, "web.plist.plist"), _plist("/usr/local/bin/web"))
    assert_equal(_exe(packages, "4.0.0").value(), join(arguments, "usr/local/bin/web"))

    var program = _stage(packages, "4.1.0", '["web.plist"]')
    _put(
        program,
        join(LAUNCH_DAEMONS, "web.plist.plist"),
        '<plist version="1.0"><dict><key>Program</key><string>/opt/web/run</string>'
        + "<key>ProgramArguments</key><array><string>/bin/other</string></array></dict></plist>",
    )
    assert_equal(_exe(packages, "4.1.0").value(), join(program, "opt/web/run"))

    var climbing = _stage(packages, "4.2.0", '["web.plist"]')
    _put(climbing, join(LAUNCH_DAEMONS, "web.plist.plist"), _plist("/usr/../etc/passwd"))
    assert_false(Bool(_exe(packages, "4.2.0")), "a program that climbs out of the tree")

    var relative = _stage(packages, "4.3.0", '["web.plist"]')
    _put(relative, join(LAUNCH_DAEMONS, "web.plist.plist"), _plist("bin/web"))
    assert_false(Bool(_exe(packages, "4.3.0")), "a program that is not absolute")


# Proves a `.pkg` version whose plist names no program, or whose plist is not text, has no executable. Catches an executable
# invented for a job launchd would not load.
def test_a_pkg_version_whose_plist_names_no_program_has_no_executable() raises:
    var scratch = Scratch.new("observer-sealed-exe-pkg-none")
    var packages = scratch.path.copy()
    var empty = _stage(packages, "5.0.0", '["web.plist"]')
    _put(empty, join(LAUNCH_DAEMONS, "web.plist.plist"), '<plist version="1.0"><dict><key>Label</key><string>web</string></dict></plist>')
    assert_false(Bool(_exe(packages, "5.0.0")), "no program in the plist")
    var binary = _stage(packages, "5.1.0", '["web.plist"]')
    var bytes = List[UInt8]()
    bytes.append(UInt8(0xFF))
    var path = join(binary, join(LAUNCH_DAEMONS, "web.plist.plist"))
    mkdir_p(parent_path(path))
    write_private(path, Span(bytes))
    assert_false(Bool(_exe(packages, "5.1.0")), "a plist that is not text")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
