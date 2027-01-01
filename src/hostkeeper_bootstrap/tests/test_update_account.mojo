# =============================================================================
# test_update_account.mojo -- the update account's four keys: how a source gives them, what refuses them, the update-account file a
# run writes from them, and where neither password goes.
# =============================================================================
#
# The port of crates/hostkeeper-bootstrap/tests/bootstrap/update_account.rs (all fifteen tests, under the same names). The Rust
# `Debug` print of the keys is the `Writable` text of `UpdateAccountKeys`. A property list that carries the keys is written as
# XML text.
# =============================================================================

from libc.process_calls import geteuid
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_bootstrap.files import FileError, Written
from hostkeeper_bootstrap.run import Paths, RunError
from hostkeeper_bootstrap.settings import SettingsError, Sources
from hostkeeper_bootstrap.testing import (
    PKG_URL,
    VERSION,
    World,
    exists,
    farm_plist,
    mode_of,
    paths_in,
    plist_entry,
    plist_string,
    read,
    repeat,
    write_mode,
)
from hostkeeper_bootstrap.update_account import UPDATE_ACCOUNT_FILE
from hostkeeper_install.tools import Tool
from hostkeeper_steps._sys import join, list_names, lstat, mkdir_p, read_file
from hostkeeper_steps.fakes import scratch
from libc.path_calls import FileKind

# The update account's password: a space, an `=`, a quote, a `$` and a backslash, which a shell, an argument list or a `key=value`
# reader would treat specially.
comptime UPDATE_PASSWORD = 'Up date=pa"ss$1\\x'
comptime ADMIN_PASSWORD = "Adm1n pass=word"


def _keys_text() -> String:
    """The four keys as TOML, the passwords as literal strings (their bytes as they are)."""
    return (
        'update_account_name = "hkupdate"\nupdate_account_password = \''
        + UPDATE_PASSWORD
        + '\'\nadmin_name = "admin"\nadmin_password = \''
        + ADMIN_PASSWORD
        + "'\n"
    )


def _file_bytes() -> String:
    """The update-account file of `_keys_text`, byte for byte."""
    return "name=hkupdate\npassword=" + UPDATE_PASSWORD + "\n"


def _no_wait() -> String:
    return "[bounds]\nwait_secs = 0\n"


def _dir(name: String) raises -> String:
    return scratch(test_tmpdir(), "bootstrap_account_" + name)


def _refused(name: String, extra: String) raises -> Tuple[String, String]:
    """What loading a source of `extra` is refused with, as text, and the source's path."""
    var paths = paths_in(_dir(name), extra)
    var text = String()
    try:
        _ = paths.sources.load()
    except e:
        text = String(e)
    return (text^, paths.sources.fallback.copy())


def _holding(dir: String, except_path: String, needle: String) raises -> List[String]:
    """The files under `dir` but `except_path` that hold `needle`."""
    var found = List[String]()
    var todo = List[String]()
    todo.append(dir.copy())
    while len(todo) > 0:
        var next = todo.pop()
        for name in list_names(next):
            var path = join(next, name)
            if lstat(path).value().kind == FileKind.DIRECTORY:
                todo.append(path^)
            elif path != except_path and needle in String(unsafe_from_utf8=Span(read_file(path))):
                found.append(path^)
    return found^


def _line_with(key: String, value: String) -> String:
    """`_keys_text` with the key `key` given the TOML `value`."""
    var out = String()
    for line in _keys_text().split("\n"):
        if line.byte_length() == 0:
            continue
        if line.startswith(key + " "):
            out += key + " = " + value + "\n"
        else:
            out += String(line) + "\n"
    return out^


# Proves the keys make the update-account file before the installer runs, whole, owned by the trusted user with mode 0600. Catches the
# file not being written, being written after `installer` (the daemon's first start, in its postinstall, would not find it), or holding
# other bytes, another owner or another mode than the daemon's reader takes.
def test_the_keys_make_the_update_account_file_before_the_installer_runs() raises:
    var dir = _dir("file")
    var paths = paths_in(dir, _keys_text())
    var world = World()
    world.tools.watch_path(paths.update_account)
    var outcome = world.run(paths)
    assert_equal(String(outcome), "installed hostkeeper 1.2.3 (hostkeeper.toml Made, macos-pkg.toml Made, update-account Made)")
    assert_equal(read(paths.update_account), _file_bytes())
    var meta = lstat(paths.update_account).value()
    assert_equal(meta.uid, geteuid())
    assert_equal(meta.mode & 0o7777, 0o600)
    assert_true(meta.kind == FileKind.REGULAR)
    var seen = world.tools.at_installer()
    assert_equal(len(seen), 1)
    assert_equal(len(seen[0]), 1)
    assert_equal(seen[0][0].value(), _file_bytes())


# Proves settings that name no update account write no update-account file, and load with none. Catches a file written for a Mac that
# has none, as before the keys existed.
def test_settings_without_the_keys_write_no_update_account_file() raises:
    var dir = _dir("none")
    var paths = paths_in(dir, "")
    var world = World()
    world.tools.watch_path(paths.update_account)
    var outcome = world.run(paths)
    assert_true(not Bool(outcome.update_account))
    assert_false(exists(paths.update_account))
    assert_false(Bool(world.tools.at_installer()[0][0]))
    assert_true(not Bool(paths.sources.load().update_account))


# Proves a source with some of the four keys is refused: each one left out is named, in the order of the keys, and the error holds no
# value of the keys that were given. Catches a partial set being taken, or a password in an error.
def test_a_partial_set_of_keys_is_refused_naming_the_first_missing_key() raises:
    var lines = List[String]()
    for line in _keys_text().split("\n"):
        if line.byte_length() > 0:
            lines.append(String(line))
    var names = List[String]()
    names.append("update_account_name")
    names.append("update_account_password")
    names.append("admin_name")
    names.append("admin_password")
    for left_out in range(4):
        var given = String()
        for at in range(4):
            if at != left_out:
                given += lines[at] + "\n"
        var got = _refused("partial", given)
        assert_equal(
            got[0],
            got[1] + " has no " + names[left_out] + ": the update account's four keys are given together or not at all",
        )
    var one = _refused("one", "admin_password = '" + ADMIN_PASSWORD + "'\n")
    assert_equal(
        one[0],
        one[1] + " has no update_account_name: the update account's four keys are given together or not at all",
    )


# Proves a value that breaks its key's rule is refused by its key's name and the rule, by exact equality, and the error quotes no value.
# Catches a bad name or password being taken, or an error that prints a password.
def test_a_bad_value_is_refused_by_its_key_without_its_value() raises:
    var name_rule = "is not an account name: ASCII letters, digits, `_`, `.` and `-`, not starting with `-`"
    var line_break = "holds a line break, which a password line cannot hold"
    var extras = List[String]()
    var keys = List[String]()
    var whys = List[String]()
    extras.append(_line_with("update_account_name", '"-hkupdate"'))
    keys.append("update_account_name")
    whys.append(name_rule)
    extras.append(_line_with("update_account_name", '"hk update"'))
    keys.append("update_account_name")
    whys.append(name_rule)
    extras.append(_line_with("update_account_name", '""'))
    keys.append("update_account_name")
    whys.append(name_rule)
    extras.append(_line_with("admin_name", '"ad/min"'))
    keys.append("admin_name")
    whys.append(name_rule)
    extras.append(_line_with("update_account_password", "''"))
    keys.append("update_account_password")
    whys.append("is empty")
    extras.append(_line_with("admin_password", "''"))
    keys.append("admin_password")
    whys.append("is empty")
    extras.append(_line_with("update_account_password", '"Secret\\nline"'))
    keys.append("update_account_password")
    whys.append(line_break)
    extras.append(_line_with("admin_password", '"Secret\\nline"'))
    keys.append("admin_password")
    whys.append(line_break)
    extras.append(_line_with("update_account_password", "12345678"))
    keys.append("update_account_password")
    whys.append("is not a string")
    extras.append(_line_with("admin_password", "12345678"))
    keys.append("admin_password")
    whys.append("is not a string")
    extras.append(_line_with("admin_name", '["admin"]'))
    keys.append("admin_name")
    whys.append("is not a string")
    extras.append(_line_with("admin_name", '"hkupdate"'))
    keys.append("admin_name")
    whys.append("is the update account's own name: the account is given its Secure Token by another administrator")
    for i in range(len(extras)):
        var got = _refused("bad", extras[i])
        assert_equal(got[0], got[1] + " " + keys[i] + " " + whys[i])


# Proves the bound of the daemon's reader (4096 bytes) is kept: a file of exactly 4096 bytes is taken, one byte more is refused, naming
# the password's key. Catches an update-account file the daemon would refuse to read.
def test_the_file_is_held_to_the_readers_bound() raises:
    # "name=hkupdate\n" is 14 bytes, "password=" 9 and the last newline 1: 24 besides the password.
    var at_bound = _line_with("update_account_password", "'" + repeat("p", 4096 - 24) + "'")
    var paths = paths_in(_dir("bound"), at_bound)
    var keys = paths.sources.load().update_account.copy()
    assert_equal(keys.value().file_text().byte_length(), 4096)
    var over = _line_with("update_account_password", "'" + repeat("p", 4096 - 23) + "'")
    var got = _refused("over", over)
    assert_equal(
        got[0],
        got[1] + " update_account_password makes, with the name, an update-account file larger than 4096 bytes",
    )


# Proves the managed preferences carry the keys as the fallback file does, and a number given for a password there is refused by its key
# without being quoted. Catches the property-list path dropping the keys.
def test_the_managed_preferences_carry_the_keys() raises:
    var dir = _dir("managed")
    var sources = Sources(join(dir, "managed.plist"), join(dir, "bootstrap.toml"), geteuid())
    var extra = (
        plist_entry("update_account_name", plist_string("hkupdate"))
        + plist_entry("update_account_password", plist_string(UPDATE_PASSWORD))
        + plist_entry("admin_name", plist_string("admin"))
        + plist_entry("admin_password", plist_string(ADMIN_PASSWORD))
    )
    write_mode(sources.managed, farm_plist("https://managed.example", extra), 0o600)
    var keys = sources.load().update_account.value().copy()
    assert_equal(keys.account.name, "hkupdate")
    assert_equal(keys.account.password.expose(), UPDATE_PASSWORD)
    assert_equal(keys.admin.name, "admin")
    assert_equal(keys.admin.password.expose(), ADMIN_PASSWORD)
    var number = (
        plist_entry("update_account_name", plist_string("hkupdate"))
        + plist_entry("update_account_password", plist_string(UPDATE_PASSWORD))
        + plist_entry("admin_name", plist_string("admin"))
        + plist_entry("admin_password", "<integer>12345678</integer>")
    )
    write_mode(sources.managed, farm_plist("https://managed.example", number), 0o600)
    var text = String()
    var kind = -1
    try:
        _ = sources.load()
    except e:
        text = String(e)
        kind = e.kind
    assert_equal(text, sources.managed + " admin_password is not a string")
    assert_equal(kind, SettingsError.INVALID)


# Proves a password is in nothing a run prints: every log line of a run that installs and of one that fails, the outcome, the error it
# gave up with and the printed form of the settings, by exact equality. Catches a password leaking into a log or an error.
def test_what_a_run_prints_holds_no_password() raises:
    var dir = _dir("printed")
    var paths = paths_in(dir, _keys_text())
    var world = World()
    var outcome = world.run(paths)
    var lines = world.log.lines()
    assert_equal(len(lines), 1)
    assert_equal(lines[0], "fetching hostkeeper " + VERSION + " from " + PKG_URL)
    assert_equal(
        String(outcome),
        "installed hostkeeper 1.2.3 (hostkeeper.toml Made, macos-pkg.toml Made, update-account Made)",
    )
    var failed_dir = _dir("printed_failed")
    var failed = paths_in(failed_dir, _keys_text() + _no_wait())
    var other = World()
    other.tools.set_installer_code(Optional[Int](1))
    var gave_up = other.gave_up(failed)
    var seen = other.log.lines()
    assert_equal(len(seen), 2)
    assert_equal(seen[0], "fetching hostkeeper " + VERSION + " from " + PKG_URL)
    assert_equal(seen[1], "attempt 1 failed: installer exited Some(1): installer: the install failed")
    assert_equal(
        String(gave_up),
        "gave up after 1 attempt(s); the last failed: installer exited Some(1): installer: the install failed",
    )
    var settings = failed.sources.load()
    assert_equal(
        String(settings.update_account.value()),
        'UpdateAccountKeys { account: Account { name: "hkupdate", password: Password(withheld) }, admin: Account { name: "admin", password: Password(withheld) } }',
    )


# Proves the administrator's password is written nowhere by a run, whether it installs or fails: no file the run leaves but the settings
# source holds it. Catches the administrator's password copied to disk.
def test_the_administrators_password_is_not_left_on_disk() raises:
    var codes = List[Int]()
    codes.append(0)
    codes.append(1)
    for code in codes:
        var dir = _dir("admin")
        var paths = paths_in(dir, _keys_text() + _no_wait())
        var world = World()
        world.tools.set_installer_code(Optional[Int](code))
        try:
            _ = world.run(paths)
        except:
            pass
        var ran = world.tools.ran()
        assert_equal(len(ran), 2)
        assert_true(ran[0] == Tool.PKGUTIL and ran[1] == Tool.INSTALLER)
        assert_equal(len(_holding(dir, paths.sources.fallback, ADMIN_PASSWORD)), 0)


# Proves a second run does not rewrite a file that is right: the file and its inode are the ones it had, and a file of the right owner and
# mode is kept even when its bytes differ (the account it names may already have that password). Catches a reinstall rewriting the file.
def test_an_existing_private_file_is_kept_unchanged() raises:
    var existing = List[String]()
    existing.append(_file_bytes())
    existing.append("name=hkupdate\npassword=an earlier one\n")
    for text in existing:
        var dir = _dir("kept")
        var paths = paths_in(dir, _keys_text())
        write_mode(paths.update_account, text, 0o600)
        var before = lstat(paths.update_account).value()
        var outcome = World().run(paths)
        assert_true(outcome.update_account.value() == Written.KEPT)
        var after = lstat(paths.update_account).value()
        assert_equal(read(paths.update_account), text)
        assert_equal(after.inode, before.inode)
        assert_equal(after.mode, before.mode)


# Proves a file there with another mode is refused and left: the daemon would refuse it, so the attempt fails naming it, `installer` does
# not run and the configs this attempt made are removed. Catches a loose update-account file being kept or replaced.
def test_an_existing_file_of_another_mode_is_refused_and_left() raises:
    var dir = _dir("mode")
    var paths = paths_in(dir, _keys_text() + _no_wait())
    write_mode(paths.update_account, "name=other\n", 0o644)
    var world = World()
    var gave_up = world.gave_up(paths)
    var uid = String(geteuid())
    assert_equal(
        String(gave_up.last),
        paths.update_account + " is owned by uid " + uid + " with mode 0644, not by uid " + uid + " with mode 0600; it is not replaced",
    )
    assert_equal(read(paths.update_account), "name=other\n")
    assert_equal(mode_of(paths.update_account), 0o644)
    var ran = world.tools.ran()
    assert_equal(len(ran), 1)
    assert_true(ran[0] == Tool.PKGUTIL)
    assert_false(exists(join(paths.config_dir, "hostkeeper.toml")))
    assert_false(exists(join(paths.config_dir, "macos-pkg.toml")))


# Proves an update-account file that cannot be written (a directory in its place) removes the configs the attempt made, so a corrected
# setting is read on the next attempt, and `installer` does not run. Catches stale configs left by a failed attempt.
def test_an_unwritable_update_account_file_removes_the_configs_the_attempt_made() raises:
    var dir = _dir("dir")
    var paths = paths_in(dir, _keys_text() + _no_wait())
    mkdir_p(paths.update_account)
    var world = World()
    var gave_up = world.gave_up(paths)
    assert_equal(gave_up.last.kind, RunError.FILE)
    assert_equal(gave_up.last.file_kind, FileError.NOT_A_FILE)
    var ran = world.tools.ran()
    assert_equal(len(ran), 1)
    assert_false(exists(join(paths.config_dir, "hostkeeper.toml")))
    assert_false(exists(join(paths.config_dir, "macos-pkg.toml")))


# Proves a failed install removes the update-account file it made, which would hold a password the next attempt's settings may have
# corrected; a file that was there before is left. Catches a stale password file after a failed install.
def test_a_failed_install_removes_the_update_account_file_it_made() raises:
    var dir = _dir("rollback")
    var paths = paths_in(dir, _keys_text() + _no_wait())
    var world = World()
    world.tools.set_installer_code(Optional[Int](1))
    _ = world.gave_up(paths)
    assert_false(exists(paths.update_account))
    var kept_dir = _dir("rollback_kept")
    var kept = paths_in(kept_dir, _keys_text() + _no_wait())
    write_mode(kept.update_account, _file_bytes(), 0o600)
    var other = World()
    other.tools.set_installer_spawn_fails(True)
    _ = other.gave_up(kept)
    assert_equal(read(kept.update_account), _file_bytes())


# Proves the host's path is the one the daemon reads, and a password prints as withheld. Catches a path that drifts from the daemon's, and a
# password type that prints its text.
def test_the_host_path_is_the_daemons_and_a_password_prints_as_withheld() raises:
    assert_equal(
        Paths.host().update_account,
        "/Library/Application Support/hostkeeper/update-account",
    )
    assert_equal(UPDATE_ACCOUNT_FILE, "/Library/Application Support/hostkeeper/update-account")
    var paths = paths_in(_dir("debug"), _keys_text())
    var keys = paths.sources.load().update_account.value().copy()
    assert_equal(keys.admin.name, "admin")
    assert_equal(String(keys.admin.password), "Password(withheld)")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
