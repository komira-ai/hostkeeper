# =============================================================================
# test_config_load_trust.mojo -- reading the daemon config from a file the host trusts: a regular file, not a link, owned by the
# trusted uid and not writable by the group or others; a file that is not UTF-8 text; the texts of each refusal.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-config/tests/trust.rs (a_file_of_the_trusted_account_is_read,
# a_file_of_another_account_is_not, a_file_others_can_write_is_not_read, a_link_a_directory_and_a_missing_file_are_not_read) and of
# crates/hostkeeper-config/tests/daemon.rs (file_not_owned_by_trusted_uid_is_refused, group_writable_file_is_refused,
# other_writable_file_is_refused, symlinked_file_is_refused, fifo_is_refused_without_blocking,
# a_file_that_is_not_text_or_is_missing_is_refused), run over `read_trusted` and `load_daemon_config`.
#
# Changes from the Rust: the refusals are `ConfigLoadError` values read by their `kind` and `why` and by their text (the Rust
# `TrustError` variants are the `why` text: `not a regular file`, `owned by uid F, not the trusted uid W`,
# `mode M lets the group or others write it`); an open failure is `UNTRUSTED` with the `IoError` text, which the tests compare only
# by its start since it names the operating system's error. The directory check of the Rust (`check_dir`) is not ported: the Mojo
# module does not have it. Not ported: the parse tests of daemon.rs, which are the tests of `hostkeeper_config`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_steps._sys import chmod, mkdir_p, mkfifo, symlink, write_private

from hostkeeper_daemon.config_load import ConfigLoadError, _octal, load_daemon_config, read_trusted
from hostkeeper_daemon.testing_orders import CONFIG
from hostkeeper_daemon.testing_rig import my_uid
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime _PREFIX = "the daemon config is not a file the host trusts: "


def _file(scratch: Scratch, name: String, text: String, mode: Int) raises -> String:
    """A file `name` in the scratch directory holding `text`, at permission bits `mode`."""
    var path = scratch.join(name)
    write_private(path, text.as_bytes())
    chmod(path, mode)
    return path^


def _untrusted(path: String, uid: UInt32) raises -> ConfigLoadError:
    """The refusal of `read_trusted(path, uid)`; the test fails when the file is read."""
    try:
        _ = read_trusted(path, uid)
    except e:
        return e^
    raise Error("the file was read")


# Proves the file of the trusted account is read as it is: a file the trusted uid owns that only its owner can write (modes 644,
# 600, 444 and 755) gives its bytes, and the config it holds loads to the config its text parses to. Catches a trusted file refused.
def test_a_file_of_the_trusted_account_is_read() raises:
    var scratch = Scratch.new("config-load-trusted")
    var modes: List[Int] = [0o644, 0o600, 0o444, 0o755]
    for i in range(len(modes)):
        var path = _file(scratch, "f" + String(i), "contents", modes[i])
        var bytes = read_trusted(path, my_uid())
        assert_equal(String(unsafe_from_utf8=Span(bytes)), "contents", "mode " + _octal(modes[i]))
    var config = _file(scratch, "hostkeeper.toml", String(CONFIG), 0o644)
    assert_true(load_daemon_config(config, my_uid()) == DaemonConfig.parse(String(CONFIG)), msg="the config loads")
    assert_equal(scratch.join("hostkeeper.toml"), config)


# Proves a file of another account is refused and says whose it is: with the trusted uid one more than the file's owner, the
# refusal is `UNTRUSTED`, its `why` names both uids and its text is the Display text of the Rust error. Catches a file of another
# owner being read, or a refusal that does not say whose the file is.
def test_a_file_of_another_account_is_refused_naming_both_uids() raises:
    var scratch = Scratch.new("config-load-owner")
    var path = _file(scratch, "f", "x", 0o644)
    var wanted = my_uid() + 1
    var error = _untrusted(path, wanted)
    var why = "owned by uid " + String(my_uid()) + ", not the trusted uid " + String(wanted)
    assert_equal(error.kind, ConfigLoadError.UNTRUSTED)
    assert_equal(error.why, why)
    assert_equal(String(error), _PREFIX + why)
    var loaded = Optional[ConfigLoadError]()
    var config = _file(scratch, "hostkeeper.toml", String(CONFIG), 0o644)
    try:
        _ = load_daemon_config(config, wanted)
    except e:
        loaded = Optional[ConfigLoadError](e^)
    assert_true(Bool(loaded), msg="load_daemon_config refuses it too")
    assert_equal(String(loaded.value()), _PREFIX + why)
    assert_equal(scratch.join("f"), path)  # keeps the directory until here


# Proves a file the group or others can write is refused with its mode in octal: modes 620, 602, 666, 775 and 664 each give
# `mode M lets the group or others write it` with their own M. Catches a writable file being read, or a mode written in another base.
def test_a_file_others_can_write_is_refused_with_its_mode() raises:
    var scratch = Scratch.new("config-load-mode")
    var modes: List[Int] = [0o620, 0o602, 0o666, 0o775, 0o664, 0o646]
    for i in range(len(modes)):
        var path = _file(scratch, "m" + String(i), "x", modes[i])
        var error = _untrusted(path, my_uid())
        var why = "mode " + _octal(modes[i]) + " lets the group or others write it"
        assert_equal(error.kind, ConfigLoadError.UNTRUSTED)
        assert_equal(error.why, why)
        assert_equal(String(error), _PREFIX + why)
    assert_equal(_untrusted(_file(scratch, "g", "x", 0o666), my_uid()).why, "mode 666 lets the group or others write it")
    assert_equal(_untrusted(_file(scratch, "h", "x", 0o664), my_uid()).why, "mode 664 lets the group or others write it")
    assert_equal(scratch.join("g").byte_length() > 0, True)  # keeps the directory until here


# Proves the octal text of a mode is the one Rust's `{:o}` writes: zero is `0`, and a mode is its digits from the top, with no
# leading zero. Catches a mode written in decimal, or backwards.
def test_a_mode_is_written_in_octal() raises:
    assert_equal(_octal(0), "0")
    assert_equal(_octal(0o7), "7")
    assert_equal(_octal(0o10), "10")
    assert_equal(_octal(0o664), "664")
    assert_equal(_octal(0o7777), "7777")


# Proves a link, a directory, a pipe and a missing file are not read: a link is not followed (an open failure, `UNTRUSTED`), a
# directory and a named pipe are `not a regular file` (the pipe is not waited on), and a missing file is an open failure. Catches a
# link being followed, a directory read as a file, a pipe waited on, or a missing file reported as anything but untrusted.
def test_a_link_a_directory_a_pipe_and_a_missing_file_are_not_read() raises:
    var scratch = Scratch.new("config-load-kinds")
    var file = _file(scratch, "f", "x", 0o644)
    var link = scratch.join("link")
    symlink(file, link)
    var followed = _untrusted(link, my_uid())
    assert_equal(followed.kind, ConfigLoadError.UNTRUSTED)
    assert_true(String(followed).startswith(_PREFIX), msg=String(followed))
    assert_true(followed.why != "", msg="the open failure is told")

    var directory = scratch.join("dir")
    mkdir_p(directory)
    var as_file = _untrusted(directory, my_uid())
    assert_equal(as_file.kind, ConfigLoadError.UNTRUSTED)
    assert_equal(as_file.why, "not a regular file")
    assert_equal(String(as_file), _PREFIX + "not a regular file")

    var pipe = scratch.join("pipe")
    mkfifo(pipe, 0o644)
    var piped = _untrusted(pipe, my_uid())
    assert_equal(piped.why, "not a regular file")

    var missing = _untrusted(scratch.join("missing.toml"), my_uid())
    assert_equal(missing.kind, ConfigLoadError.UNTRUSTED)
    assert_true(String(missing).startswith(_PREFIX), msg=String(missing))
    assert_true(missing.why != "", msg="the open failure is told")


# Proves bytes that are not text are not read as a config: a trusted file holding a byte that is not UTF-8 is `NOT_UTF8`, with the
# text `the daemon config is not UTF-8 text`, and is not the same refusal as one that names a trust failure. Catches bytes that are
# not text parsed as a config, and a refusal that reads as a trust failure.
def test_a_file_that_is_not_text_is_refused() raises:
    var scratch = Scratch.new("config-load-bytes")
    var path = scratch.join("hostkeeper.toml")
    var bytes = List[UInt8]()
    bytes.extend(String('coordinator = "').as_bytes())
    bytes.append(UInt8(0xFF))
    bytes.extend(String('"\n').as_bytes())
    write_private(path, Span(bytes))
    chmod(path, 0o644)
    var refused = Optional[ConfigLoadError]()
    try:
        _ = load_daemon_config(path, my_uid())
    except e:
        refused = Optional[ConfigLoadError](e^)
    assert_true(Bool(refused), msg="refused")
    assert_equal(refused.value().kind, ConfigLoadError.NOT_UTF8)
    assert_equal(String(refused.value()), "the daemon config is not UTF-8 text")
    assert_true(refused.value() == ConfigLoadError.not_utf8(), msg="the same refusal as not_utf8()")
    assert_true(refused.value() != ConfigLoadError.untrusted("not a regular file"), msg="not a trust failure")
    assert_equal(scratch.join("hostkeeper.toml"), path)  # keeps the directory until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
