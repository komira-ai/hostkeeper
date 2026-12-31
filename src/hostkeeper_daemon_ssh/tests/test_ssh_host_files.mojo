# =============================================================================
# test_ssh_host_files.mojo -- the real host's reads of `/etc`: the accounts with a key path or a password path, the host key
# fingerprints from `ssh-keygen -lf`, and the list of revoked serials made with `ssh-keygen -k`, all over scratch directories and a
# scripted process port.
# =============================================================================
#
# The port of the third part of crates/hostkeeper-daemon/src/ssh_host_tests.rs. The `/etc` of each test is a scratch directory
# under the test directory: nothing of the host's real `/etc` or of any home is read. The `ssh-keygen -k` player of the Rust tests
# (`keygen`) is `_Keygen` here: it records every run through an `ArgvRunner` and writes the list the `-f` argument names, with a
# counter behind an `ArcPointer` and a spin lock.
#
# Ported: the_accounts_with_a_key_path_or_a_password_path_are_listed, an_unreadable_shadow_file_is_taken_for_passwords,
# the_host_key_fingerprints_are_read_with_ssh_keygen, revoked_serials_are_made_into_a_list_with_ssh_keygen,
# a_list_that_cannot_be_made_is_an_error.
# Not ported: nothing of this part.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir
from sync import SpinMutex

from hostkeeper_observe.error import RunError
from hostkeeper_observe.ports import CommandOutput, CommandRunner
from hostkeeper_steps._sys import join, lstat, mkdir_p, read_text, write_private
from hostkeeper_steps.fakes import scratch

from hostkeeper_daemon_ssh.ssh_host import SystemHost, Tools
from hostkeeper_daemon_ssh.testing_runner import ArgvRunner, ok, out

comptime Host = SystemHost[ArgvRunner]
"""The real host over the scripted port."""


def _tools(etc: String) -> Tools:
    """The tools of the Rust tests: programs under `/x`, and `etc`, the work directory and the privilege separation directory
    below the directory `etc`."""
    var tools = Tools.linux()
    tools.systemctl = "/x/systemctl"
    tools.sshd = "/x/sshd"
    tools.ssh_keygen = "/x/ssh-keygen"
    tools.id = "/x/id"
    tools.etc = etc.copy()
    tools.work = join(etc, "krl-work")
    tools.privsep = join(etc, "run-sshd")
    return tools^


def _host(runner: ArgvRunner, etc: String) -> Host:
    """The real host over `runner`."""
    return Host(runner.copy(), _tools(etc))


def _exit(code: Int) -> CommandOutput:
    """A run that exited with `code` and printed nothing."""
    return out(Optional[Int32](Int32(code)), "")


def _parent(path: String) -> String:
    """The directory of `path`."""
    return String(path[byte = 0 : path.rfind("/").or_else(-1)])


def _write(path: String, text: String) raises:
    """Writes `text` to the file `path`, making the directories above it."""
    mkdir_p(_parent(path))
    write_private(path, text.as_bytes())


def _exists(path: String) raises -> Bool:
    """Whether anything is at `path`."""
    return Bool(lstat(path))


def _text_of(bytes: List[UInt8]) -> String:
    """The text of `bytes`."""
    return String(unsafe_from_utf8=Span(bytes))


# Proves an account matters when its home has a non-empty `authorized_keys` or it has a login shell and a usable password hash: a
# locked, starred, empty or missing hash and a nologin or false shell are no password path; a line that is not a passwd entry is
# skipped. Catches an account listed for a locked or starred hash, an empty `authorized_keys` taken for a key path, and a passwd
# line with no name or too few fields that is read as an account.
def test_the_accounts_with_a_key_path_or_a_password_path_are_listed() raises:
    var etc = scratch(test_tmpdir(), "ssh_host_accounts")
    var homes = join(etc, "home")
    var keyed = join(homes, "keyed")
    var empty = join(homes, "empty")
    var root = join(homes, "root")
    _write(join(keyed, ".ssh/authorized_keys"), "ssh-ed25519 AAAA\n")
    _write(join(empty, ".ssh/authorized_keys"), "")
    var passwd = String()
    passwd += "root:x:0:0:root:" + root + ":/bin/bash\n"
    passwd += "keyed:x:1000:1000::" + keyed + ":/usr/sbin/nologin\n"
    passwd += "empty:x:1001:1001::" + empty + ":/bin/false\n"
    passwd += "pw:x:1002:1002::/nonexistent:/bin/bash\n"
    passwd += "locked:x:1003:1003::/nonexistent:/bin/bash\n"
    passwd += "starred:x:1004:1004::/nonexistent:/bin/bash\n"
    passwd += "blank:x:1005:1005::/nonexistent:/bin/bash\n"
    passwd += "noshell:x:1006:1006::/nonexistent:\n"
    passwd += "absent:x:1007:1007::/nonexistent:/bin/sh\n"
    passwd += ":x:1008:1008::/nonexistent:/bin/sh\n"
    passwd += "short:x:1\n"
    passwd += "noshellfield:x:1:1::/h\n"
    _write(join(etc, "passwd"), passwd)
    _write(
        join(etc, "shadow"),
        "root:$6$abc:19000:0:99999:7:::\npw:$y$def:1::::::\nlocked:!$6$x:1::::::\nstarred:*:1::::::\nblank::1::::::\nkeyed:!:1::::::\n",
    )
    var accounts = _host(ArgvRunner(), etc).accounts()
    assert_equal(len(accounts), 3)
    assert_equal(accounts[0].name, "root")
    assert_false(accounts[0].keyed)
    assert_true(accounts[0].password)
    assert_equal(accounts[1].name, "keyed")
    assert_true(accounts[1].keyed)
    assert_false(accounts[1].password)
    assert_equal(accounts[2].name, "pw")
    assert_false(accounts[2].keyed)
    assert_true(accounts[2].password)


# Proves that when the shadow file cannot be read an account with a login shell is taken to have a password, and with no passwd
# file there is no account. Catches an unknown taken for no password, which would let the lockout rule pass a host that logs in
# by password.
def test_an_unreadable_shadow_file_is_taken_for_passwords() raises:
    var dir = scratch(test_tmpdir(), "ssh_host_accounts_blind")
    _write(
        join(dir, "passwd"),
        "pw:x:1002:1002::/nonexistent:/bin/bash\nsvc:x:5:5::/nonexistent:/sbin/nologin\n",
    )
    var runner = ArgvRunner()
    var accounts = _host(runner, dir).accounts()
    assert_equal(len(accounts), 1)
    assert_true(accounts[0].password)
    assert_false(accounts[0].keyed)
    var none = scratch(test_tmpdir(), "ssh_host_accounts_none")
    assert_equal(len(_host(runner, none).accounts()), 0)


# Proves the host key fingerprints are those `ssh-keygen -lf` prints of each `ssh_host_*_key.pub` in name order, a key it cannot
# read or prints no `SHA256:` for is left out, and a host with no `ssh` directory has none. Catches a private key or another file
# of the directory asked about, an MD5 fingerprint reported, and a failed read that ends the list.
def test_the_host_key_fingerprints_are_read_with_ssh_keygen() raises:
    var dir = scratch(test_tmpdir(), "ssh_host_fingerprints")
    var ssh = join(dir, "ssh")
    for name in [
        "ssh_host_rsa_key.pub",
        "ssh_host_ed25519_key.pub",
        "ssh_host_ecdsa_key.pub",
        "ssh_host_dsa_key.pub",
        "ssh_host_ed25519_key",
        "moduli",
    ]:
        _write(join(ssh, name), "x")
    var runner = ArgvRunner()
    runner.on(
        ["/x/ssh-keygen", "-lf", join(ssh, "ssh_host_ed25519_key.pub")], ok("256 SHA256:eee root@h (ED25519)\n")
    )
    runner.on(["/x/ssh-keygen", "-lf", join(ssh, "ssh_host_rsa_key.pub")], ok("3072 SHA256:rrr root@h (RSA)\n"))
    runner.on(["/x/ssh-keygen", "-lf", join(ssh, "ssh_host_ecdsa_key.pub")], ok("256 MD5:aa:bb root@h (ECDSA)\n"))
    runner.otherwise(_exit(1))
    var prints = _host(runner, dir).host_key_fingerprints()
    assert_equal(len(prints), 2)
    assert_equal(prints[0], "SHA256:eee")
    assert_equal(prints[1], "SHA256:rrr")

    var none = scratch(test_tmpdir(), "ssh_host_fingerprints_none")
    assert_equal(len(_host(runner, none).host_key_fingerprints()), 0)


struct _Runs(Movable):
    """How many `ssh-keygen -k` runs the player has made."""

    var lock: SpinMutex
    """Held while the count is read or written."""
    var count: Int
    """The runs made."""

    def __init__(out self):
        self.lock = SpinMutex()
        self.count = 0


struct _Keygen(CommandRunner, Copyable, Movable):
    """A process port that plays `ssh-keygen -k`: it writes the list the `-f` argument names, and keeps what it was asked
    (through an `ArgvRunner`, which answers every run with exit 0)."""

    var record: ArgvRunner
    """Every run, as the `ArgvRunner` records it."""
    var runs: ArcPointer[_Runs]
    """The count of runs."""
    var fail_at: Int
    """The run (counted from 1) that exits 1 and writes nothing; 0 for none."""

    def __init__(out self, fail_at: Int):
        self.record = ArgvRunner()
        self.runs = ArcPointer[_Runs](_Runs())
        self.fail_at = fail_at

    def run(self, argv: List[String], deadline_ms: UInt64) raises RunError -> CommandOutput:
        var made = self.record.run(argv, deadline_ms)
        self.runs[].lock.lock()
        self.runs[].count += 1
        var n = self.runs[].count
        self.runs[].lock.unlock()
        if self.fail_at == n:
            return _exit(1)
        var at = -1
        for i in range(len(argv)):
            if argv[i] == "-f":
                at = i
                break
        if at < 0:
            raise RunError.failed(argv[0], "no -f argument")
        try:
            var spec = read_text(argv[len(argv) - 1])
            var ca = read_text(argv[at + 3])
            var list = "krl run " + String(n) + "\n" + spec + ca
            write_private(argv[at + 1], list.as_bytes())
        except e:
            raise RunError.failed(argv[0], String(e))
        return made^


def _made_error(host: SystemHost[_Keygen], ca: List[String], serials: List[UInt64]) raises -> String:
    """What the list of `serials` says failed; the test fails when it is made."""
    try:
        _ = host.revocations(ca, serials)
    except e:
        return e
    raise Error("a list was made")


def _made_error_of(host: Host, ca: List[String], serials: List[UInt64]) raises -> String:
    """What the list of `serials` says failed over the scripted port; the test fails when it is made."""
    try:
        _ = host.revocations(ca, serials)
    except e:
        return e
    raise Error("a list was made")


def _made(host: SystemHost[_Keygen], ca: List[String], serials: List[UInt64]) raises -> List[UInt8]:
    """The list of `serials`; the test fails when it is refused."""
    try:
        return host.revocations(ca, serials)
    except e:
        raise Error("revocations failed: " + e)


# Proves no revoked serial is an empty list with no program run; serials are written one per line to the spec, each CA key signs a
# run of its own (the later runs update the list), the work directory is removed after, and the bytes returned are the list
# `ssh-keygen` made. Catches a list built from one CA key only, a later run that starts the list again (no `-u`), serials in
# another form, and a work directory left behind.
def test_revoked_serials_are_made_into_a_list_with_ssh_keygen() raises:
    var dir = scratch(test_tmpdir(), "ssh_host_krl")
    var runner = _Keygen(0)
    var host = SystemHost[_Keygen](runner.copy(), _tools(dir))
    var one: List[String] = ["ssh-ed25519 AAAA"]
    var nothing = List[UInt64]()
    assert_equal(len(_made(host, one, nothing)), 0)
    assert_equal(len(runner.record.lines()), 0)

    var two: List[String] = ["ssh-ed25519 AAAA", "ssh-ed25519 BBBB"]
    var serials: List[UInt64] = [UInt64(3), UInt64(9)]
    var made = _made(host, two, serials)
    assert_equal(_text_of(made), "krl run 2\nserial: 3\nserial: 9\nssh-ed25519 BBBB\n")
    var lines = runner.record.lines()
    assert_equal(len(lines), 2)
    assert_true(lines[0].startswith("ssh-keygen -k -f "), lines[0])
    assert_false(" -u " in lines[0], lines[0])
    assert_true(lines[1].startswith("ssh-keygen -k -u -f "), lines[1])
    assert_false(_exists(join(dir, "krl-work")))


# Proves a failing `ssh-keygen`, a work directory that cannot be made and a list it never wrote are errors, with the work
# directory removed after. Catches a failed run that is taken for a list, a list read that is not there, and a work directory
# left behind by a failure.
def test_a_list_that_cannot_be_made_is_an_error() raises:
    var dir = scratch(test_tmpdir(), "ssh_host_krl_fail")
    var ca: List[String] = ["ssh-ed25519 AAAA"]
    var one: List[UInt64] = [UInt64(1)]
    var failing = SystemHost[_Keygen](_Keygen(1), _tools(dir))
    assert_equal(_made_error(failing, ca, one), "ssh-keygen ended with exit 1")
    assert_false(_exists(join(dir, "krl-work")))

    var silent = ArgvRunner()
    var no_list = _made_error_of(_host(silent, dir), ca, one)
    assert_true(no_list.startswith("the revocation list"), no_list)

    var blocked = scratch(test_tmpdir(), "ssh_host_krl_blocked")
    _write(join(blocked, "krl-work"), "a file")
    var no_directory = _made_error_of(_host(silent, blocked), ca, one)
    assert_true(no_directory.startswith("the work directory"), no_directory)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
