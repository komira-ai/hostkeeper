# =============================================================================
# test_operator_keys_sets.mojo -- the operator-keys sink over real files in a scratch home: a set is put in force, refused or failed, and
# the report, the reasons and the log lines say which, by equality.
# =============================================================================
#
# Ports the tests of crates/hostkeeper-daemon/src/operator_keys_tests.rs that need no Mac program: the sink runs over a real file in a
# scratch home owned by the test's own user, a scripted account source (`Scripted`, a handle over the answer last given) and a captured
# log (`AlertSink.into(Notes)`). The Mac tests are in test_operator_keys_mac.mojo.
#
# Ported: a_set_is_put_in_force_and_reported_by_its_digest, the_empty_set_is_in_force_with_no_file,
# a_file_changed_by_hand_reports_no_digest_until_the_set_is_put_back, a_digest_that_is_not_the_digest_of_the_keys_is_refused,
# a_set_that_breaks_a_rule_is_refused_without_its_key_text, an_account_that_is_refused_refuses_the_set_and_one_that_fails_fails_it,
# a_file_that_cannot_be_written_fails_the_set, a_long_reason_is_cut_at_a_character_boundary.
# Not ported, in this file: a_poisoned_lock_does_not_stop_the_sink (the Mojo sink holds its state in plain fields behind `mut self`, with no
# mutex a panicking thread could poison, so there is no poisoned state to survive).
# Deviations: the Rust `Rig` file path is `home/.ssh/authorized_keys`, built by string join; the file's mode is opened with `chmod`.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.alerts import AlertSink
from hostkeeper_steps._sys import chmod, lstat, read_text, write_private
from hostkeeper_steps.fakes import Notes
from hostkeeper_wire.operator_keys import digest

from hostkeeper_daemon_ssh.authorized_keys import BEGIN, END
from hostkeeper_daemon_ssh.link_seam import KeysRefusal, KeysReport, PushedKeys
from hostkeeper_daemon_ssh.login_account import Account, AccountError, AccountSource
from hostkeeper_daemon_ssh.mac_ssh import MacSsh
from hostkeeper_daemon_ssh.operator_keys import OperatorKeys, clip
from hostkeeper_daemon_ssh.testing_account import scratch_account
from hostkeeper_daemon_ssh.testing_keys import key
from hostkeeper_daemon_ssh.testing_tools import ArgsToolRunner

comptime Sink = OperatorKeys[Scripted, ArgsToolRunner, AlertSink]
"""The sink under test: scripted accounts, scripted Mac programs, a captured log."""


struct _Answer(Movable):
    var account: Account
    var error: Optional[AccountError]

    def __init__(out self, account: Account):
        self.account = account.copy()
        self.error = None


struct Scripted(AccountSource, Copyable, Movable):
    """An account source that answers what it was last told; copies share the answer."""

    var _cell: ArcPointer[_Answer]

    def __init__(out self, account: Account):
        self._cell = ArcPointer[_Answer](_Answer(account))

    def login_account(self) raises AccountError -> Account:
        if self._cell[].error:
            raise self._cell[].error.value().copy()
        return self._cell[].account.copy()

    def refuse(self, reason: String):
        """The next answers are a refusal."""
        self._cell[].error = Optional[AccountError](AccountError.refused(reason))

    def fail(self, reason: String):
        """The next answers are a failure."""
        self._cell[].error = Optional[AccountError](AccountError.failed(reason))

    def accept(self, account: Account):
        """The next answers are `account`."""
        self._cell[].account = account.copy()
        self._cell[].error = None


struct Rig(Movable):
    """A sink over a scratch home, and what it is made of."""

    var sink: Sink
    var account: Account
    var accounts: Scripted
    var log: Notes

    def __init__(out self, name: String, var mac: Optional[MacSsh[ArgsToolRunner]]) raises:
        self.account = scratch_account(name)
        self.accounts = Scripted(self.account)
        self.log = Notes()
        self.sink = Sink(self.accounts.copy(), mac^, AlertSink.into(self.log))

    def file(self) -> String:
        return self.account.home + "/.ssh/authorized_keys"

    def text(self) raises -> String:
        return read_text(self.file())

    def lines(self) -> List[String]:
        return self.log.lines()

    def last(self) -> String:
        var lines = self.log.lines()
        return lines[len(lines) - 1].copy()


def _rig(name: String) raises -> Rig:
    return Rig(name, Optional[MacSsh[ArgsToolRunner]]())


def _push(keys: List[String]) -> PushedKeys:
    return PushedKeys(digest(keys), keys.copy())


def _keys(fills: List[Int]) -> List[String]:
    var out = List[String]()
    for fill in fills:
        out.append(key(fill, "ops laptop"))
    return out^


def _short(set: PushedKeys) -> String:
    return String(set.digest[byte=:12])


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _report(digest: String, refused: Optional[KeysRefusal], failed: String) -> KeysReport:
    return KeysReport(digest, refused.copy(), failed)


def _none() -> Optional[KeysRefusal]:
    return Optional[KeysRefusal]()


def _refusal(digest: String, reason: String) -> Optional[KeysRefusal]:
    return Optional[KeysRefusal](KeysRefusal(digest, reason))


def _exists(path: String) raises -> Bool:
    return Bool(lstat(path))


# Proves a set is written into the login account's file and reported by its digest, the log says how many keys are in force, and the
# same set sent again is "already in force" and writes nothing; a set of one key says "key". Catches a sink that reports before the
# file holds the set, that writes again a set already in force, or that pluralizes "key" wrongly.
def test_a_set_is_put_in_force_and_reported_by_its_digest() raises:
    var rig = _rig("ok_force")
    assert_equal(rig.sink.report(), _report("", _none(), ""))
    var set = _push(_keys([1, 2]))
    rig.sink.apply(set)
    assert_equal(rig.text(), BEGIN + "\n" + set.keys[0] + "\n" + set.keys[1] + "\n" + END + "\n")
    assert_equal(rig.sink.report(), _report(set.digest, _none(), ""))
    rig.sink.apply(set)
    var one = _push(_keys([3]))
    rig.sink.apply(one)
    var lines = rig.lines()
    assert_equal(len(lines), 3)
    assert_equal(lines[0], "operator keys " + _short(set) + ": 2 keys in force in the login account's authorized_keys")
    assert_equal(lines[1], "operator keys " + _short(set) + ": 2 keys already in force in the login account's authorized_keys")
    assert_equal(lines[2], "operator keys " + _short(one) + ": 1 key in force in the login account's authorized_keys")
    assert_equal(rig.sink.report().digest, one.digest)


# Proves the empty set is in force with no file (nothing is made, the report holds the digest of no keys), and after a set it takes the
# block away. Catches a sink that creates a file for no keys, or leaves the block of the last set when the empty set comes.
def test_the_empty_set_is_in_force_with_no_file() raises:
    var rig = _rig("ok_empty")
    var none = _push(List[String]())
    rig.sink.apply(none)
    assert_false(_exists(rig.file()))
    assert_equal(rig.sink.report().digest, none.digest)
    var lines = rig.lines()
    assert_equal(len(lines), 1)
    assert_equal(lines[0], "operator keys " + _short(none) + ": 0 keys already in force in the login account's authorized_keys")
    var set = _push(_keys([1]))
    rig.sink.apply(set)
    rig.sink.apply(none)
    assert_equal(rig.text(), "")
    assert_equal(rig.sink.report().digest, none.digest)


# Proves a block edited by hand makes the next report's digest empty, the coordinator's next send of the set restores it, and so does a
# block taken away or a file whose mode was opened. Catches a report that trusts what it applied and does not read the file back.
def test_a_file_changed_by_hand_reports_no_digest_until_the_set_is_put_back() raises:
    var rig = _rig("ok_hand")
    var set = _push(_keys([1, 2]))
    rig.sink.apply(set)
    var good = rig.text()

    write_private(rig.file(), good.replace(set.keys[0], key(9, "ops laptop")).as_bytes())
    assert_equal(rig.sink.report().digest, "")
    rig.sink.apply(set)
    assert_equal(rig.text(), good)
    assert_equal(rig.sink.report().digest, set.digest)

    write_private(rig.file(), String("ssh-rsa HAND\n").as_bytes())
    assert_equal(rig.sink.report().digest, "")
    rig.sink.apply(set)
    assert_true(BEGIN in rig.text())
    assert_equal(rig.sink.report().digest, set.digest)

    chmod(rig.file(), 0o644)
    assert_equal(rig.sink.report().digest, "")
    rig.sink.apply(set)
    assert_equal(rig.sink.report().digest, set.digest)


# Proves a set whose digest is not the digest of its keys is refused with that reason and written nowhere, the report says which digest
# was refused, and what was in force stays in force and reported. Catches a sink that writes a set whose digest does not match, or drops
# the held set when one is refused.
def test_a_digest_that_is_not_the_digest_of_the_keys_is_refused() raises:
    var rig = _rig("refuse_digest")
    var good = _push(_keys([1]))
    rig.sink.apply(good)
    var before = rig.text()
    var bad = PushedKeys(digest(_keys([7])), _keys([2]))
    rig.sink.apply(bad)
    var reason = "the coordinator's digest is not the digest of its keys"
    assert_equal(rig.sink.report(), _report(good.digest, _refusal(bad.digest, reason), ""))
    assert_equal(rig.text(), before)
    assert_equal(rig.last(), "error: operator keys " + _short(bad) + " are refused: " + reason)


# Proves a set that breaks a rule of a set is refused with the rule's own text, which names the key's place and never its text, and a
# later good set takes the refusal away. Catches a refusal that quotes the key, or one that stays after a good set.
def test_a_set_that_breaks_a_rule_is_refused_without_its_key_text() raises:
    var rig = _rig("refuse_set")
    var bad = _push(["ssh-rsa SECRETTEXT"])
    rig.sink.apply(bad)
    var reason = "key 1: a key blob that is not base64 of its key type"
    assert_equal(rig.sink.report(), _report("", _refusal(bad.digest, reason), ""))
    assert_false(_exists(rig.file()))
    var lines = rig.lines()
    assert_equal(len(lines), 1)
    assert_equal(lines[0], "error: operator keys " + _short(bad) + " are refused: " + reason)
    rig.sink.apply(_push(_keys([1])))
    assert_false(Bool(rig.sink.report().refused))


# Proves a host with no account the rule picks refuses the set with the source's reason, keeping what is in force, while a source that
# cannot read its file fails it: the report then holds no digest and says why, and a later set that works clears the failure. Catches
# a refusal treated as a failure (or the reverse), and a failure that leaves the old digest reported.
def test_an_account_that_is_refused_refuses_the_set_and_one_that_fails_fails_it() raises:
    var rig = _rig("account")
    var good = _push(_keys([1]))
    rig.sink.apply(good)
    var next = _push(_keys([2]))
    rig.accounts.refuse("no local administrator account")
    rig.sink.apply(next)
    assert_equal(rig.sink.report(), _report(good.digest, _refusal(next.digest, "no local administrator account"), ""))

    rig.accounts.fail("dscl list of users failed with exit code 70")
    rig.sink.apply(next)
    assert_equal(rig.sink.report(), _report("", _none(), "dscl list of users failed with exit code 70"))
    assert_equal(
        rig.last(),
        "error: operator keys " + _short(next) + " are not in force: dscl list of users failed with exit code 70",
    )

    rig.accounts.accept(rig.account)
    rig.sink.apply(next)
    assert_equal(rig.sink.report(), _report(next.digest, _none(), ""))


# Proves a file that cannot be written fails the set with the file's error: a file whose markers make no block is left as it is, and
# the report holds no digest, so the coordinator sends the set again. The reason writes the home `~`. Catches a Mac's home path, which
# names its account, in a report that goes to the coordinator.
def test_a_file_that_cannot_be_written_fails_the_set() raises:
    var rig = _rig("file_fails")
    var good = _push(_keys([1]))
    rig.sink.apply(good)
    var broken = BEGIN + "\nhand\n"
    write_private(rig.file(), broken.as_bytes())
    var next = _push(_keys([2]))
    rig.sink.apply(next)
    assert_equal(rig.text(), broken)
    # The home is written `~`: a Mac's home names its account, which no report carries.
    var failed = "~/.ssh/authorized_keys: the block that begins at line 1 has no end line"
    assert_false(rig.account.home in rig.sink.report().failed)
    assert_equal(rig.sink.report(), _report("", _none(), failed))
    assert_equal(rig.last(), "error: operator keys " + _short(next) + " are not in force: " + failed)


# Proves a reason is cut to 256 bytes at a character boundary, in the report and in the log. Catches a cut in the middle of a two-byte
# character, a cut that is off by one, and a cut of a reason that is short enough.
def test_a_long_reason_is_cut_at_a_character_boundary() raises:
    var rig = _rig("clip")
    var reason = _repeat("a", 255) + _repeat("é", 10)
    rig.accounts.fail(reason)
    var set = _push(_keys([1]))
    rig.sink.apply(set)
    assert_equal(rig.sink.report().failed, _repeat("a", 255))
    assert_equal(rig.last(), "error: operator keys " + _short(set) + " are not in force: " + _repeat("a", 255))
    assert_equal(clip(reason), _repeat("a", 255))
    assert_equal(clip("short"), "short")
    assert_equal(clip(_repeat("b", 300)), _repeat("b", 256))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
