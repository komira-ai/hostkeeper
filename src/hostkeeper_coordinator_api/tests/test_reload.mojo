# =============================================================================
# test_reload.mojo -- one look of the tick: the tokens file, the operator keys file and each TLS source are read again by `reload_all`.
# =============================================================================
#
# The port of the `reload_all` tests of crates/hostkeeper-coordinator/src/listen_tests.rs:
#
#   one_look_of_the_tick_reads_the_tokens_file_again                   -> same name
#   one_look_of_the_tick_reads_the_operator_keys_file_again            -> same name
#   (the console's `reload` at the end of `reload_all`)                  -> one_look_of_the_tick_reads_the_console_files_again
#   the_tick_loop_reads_the_files_again_each_interval                   -> a_second_look_at_files_that_did_not_change_reads_nothing_new (difference, below)
#
# and tests of its own for what the Rust `reload_all` did with `let _ = ...await` and what the Mojo report says: each TLS source is looked at in order,
# and one that fails does not stop the rest.
#
# Differences from the Rust, stated:
#
# - The periodic driver (`reload_every`: the first tick passes at once, then one look per interval) is step H14's, with the lane that runs it; this
#   package has the look. The Rust test of the loop waited on the files changing under a paused clock; here a second look is the second call.
# - The look of the host prerequisites file and of the enrollment's server certificate are not in `reload_all` of this package:
#   `HostPrerequisites` is a value of the program (step H14) and the enrollment renews its own file (its tests are in
#   src/hostkeeper_coordinator_enrollment). Their tests are in those packages (`test_prerequisites_file`, `test_renew`). The look of the
#   console files is (`one_look_of_the_tick_reads_the_console_files_again`; what a look does with each file is hostkeeper_coordinator_console's
#   test_files).
# - The log lines of a look (`the tokens file changed: its tokens are in use`, ...) are not read: the logger has no capture here; the `Reload`
#   each look reports is what is held.
# =============================================================================

from std.os import makedirs, remove
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto import hex_lower, sha256
from libc.at_calls import OpenFlags, at_cwd, openat
from libc.fd_write_all import write_all_fd
from runtime_paths import test_tmpdir

from hostkeeper_console.operators import Need
from hostkeeper_coordinator_groups.prerequisites import Reload
from hostkeeper_testkit.tls_pki import ServerIdentity, TestPki

from hostkeeper_coordinator_api.operator_keys import OperatorKeys
from hostkeeper_coordinator_api.reload import reload_all
from hostkeeper_coordinator_api.testing import ApiRig
from hostkeeper_coordinator_api.testing_attach import attach_console
from hostkeeper_coordinator_api.tls_source import Outcome, TlsSource
from hostkeeper_coordinator_api.tokens import OperatorTokens

comptime _FIRST = "first-token-0123456789abcdef0123456789"
comptime _SECOND = "second-token-0123456789abcdef0123456789"


def _scratch(name: String) raises -> String:
    var dir = test_tmpdir() + "/reload_" + name
    makedirs(dir, exist_ok=True)
    return dir^


def _write(path: String, text: String, mode: Int) raises:
    """Writes `text` to `path` (created with `mode`), replacing what is there."""
    var flags = OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE
    var fd = openat(at_cwd(), path, flags, mode)
    _ = write_all_fd(fd.raw(), text.as_bytes(), "the test file")
    _ = fd^


def _tokens_file(path: String, token: String) raises:
    """A tokens file naming `ci-ops` with the hash of `token`, mode 0600."""
    var digest = sha256(token.as_bytes())
    _write(path, '[[token]]\nname = "ci-ops"\nsha256 = "' + hex_lower(Span(digest)) + '"\n', 0o600)


def _keys_file(path: String, group: String) raises:
    """An operator keys file with one group that holds no key, mode 0644."""
    _write(path, "[host-groups." + group + "]\nkeys = []\n", 0o644)


def _known(rig: ApiRig, token: String) -> Bool:
    """Whether the tokens file in use names `token`."""
    var none = List[Tuple[String, String]]()
    return Bool(rig.api.tokens.name_of_among(token, none))


def _localhost() -> List[String]:
    var out = List[String]()
    out.append("localhost")
    return out^


struct _Pair(Movable):
    """The two files of a TLS source and the source over them."""

    var cert: String
    var key: String

    def __init__(out self, dir: String, name: String, leaf: ServerIdentity) raises:
        self.cert = dir + "/" + name + ".pem"
        self.key = dir + "/" + name + ".key"
        self.install(leaf)

    def install(self, leaf: ServerIdentity) raises:
        _write(self.cert, leaf.cert_pem, 0o644)
        _write(self.key, leaf.key_pem, 0o600)

    def source(self, name: String) raises -> TlsSource:
        return TlsSource.files(name, self.cert, self.key, Optional[String](), True)


# Catches: the tick that looks at the TLS files leaving the tokens file alone.
def test_one_look_of_the_tick_reads_the_tokens_file_again() raises:
    """Proves: one look reads the tokens file again: after `reload_all` a token replaced in the file is refused and the new one accepted, with no TLS source and no operator keys in play, and the report says the tokens were applied and the keys (there is no file) unchanged."""
    var dir = _scratch("tokens")
    var path = dir + "/tokens.toml"
    _tokens_file(path, _FIRST)
    var rig = ApiRig()
    rig.api.tokens = OperatorTokens.from_file(path)
    assert_true(_known(rig, _FIRST))
    _tokens_file(path, _SECOND)
    var sources = List[TlsSource]()
    var report = reload_all(rig.api, sources)
    assert_false(_known(rig, _FIRST))
    assert_true(_known(rig, _SECOND))
    assert_equal(report.tokens, Reload.APPLIED)
    assert_equal(report.keys, Reload.UNCHANGED)
    assert_equal(len(report.tls), 0)


# Catches: the tick that looks at the TLS files and the tokens leaving the operator keys file alone, so that a change of the keys reaches no host until
# the coordinator restarts.
def test_one_look_of_the_tick_reads_the_operator_keys_file_again() raises:
    """Proves: one look reads the operator keys file again: after `reload_all` the group written in the file is the one listed and the group it replaced is gone, with no TLS source and no tokens in play."""
    var dir = _scratch("keys")
    var path = dir + "/operator-keys.toml"
    _keys_file(path, "build")
    var rig = ApiRig()
    rig.api.keys = OperatorKeys.from_file(path)
    assert_true(Bool(rig.api.keys.set_of("build")))
    _keys_file(path, "farm")
    var sources = List[TlsSource]()
    var report = reload_all(rig.api, sources)
    assert_false(Bool(rig.api.keys.set_of("build")))
    assert_true(Bool(rig.api.keys.set_of("farm")))
    assert_equal(report.keys, Reload.APPLIED)
    assert_equal(report.tokens, Reload.UNCHANGED)


# Catches: a look that stops at the first source, or reports the outcomes in another order than the sources.
def test_each_tls_source_is_looked_at_in_order() raises:
    """Proves: every TLS source is looked at, in the order the list gives, and the report names the outcome of each in that order: an unchanged one, one whose files were renewed and one whose files were damaged."""
    var dir = _scratch("order")
    var pki = TestPki()
    var one = _Pair(dir, "one", pki.server_identity(_localhost()))
    var two = _Pair(dir, "two", pki.server_identity(_localhost()))
    var three = _Pair(dir, "three", pki.server_identity(_localhost()))
    var sources = List[TlsSource]()
    sources.append(one.source("first"))
    sources.append(two.source("second"))
    sources.append(three.source("third"))
    two.install(pki.server_identity(_localhost()))
    _write(three.cert, "garbage", 0o644)
    var rig = ApiRig()
    var report = reload_all(rig.api, sources)
    assert_equal(len(report.tls), 3)
    assert_equal(report.tls[0].kind, Outcome.UNCHANGED)
    assert_equal(report.tls[1].kind, Outcome.APPLIED)
    assert_equal(report.tls[2].kind, Outcome.REJECTED)
    assert_equal(sources[0].reloads().unchanged, UInt64(1))
    assert_equal(sources[1].reloads().applied, UInt64(1))
    assert_equal(sources[2].reloads().rejected, UInt64(1))


# Catches: a failure in one part of the tick (the Rust `let _ = ...`) ending the look, so a deleted tokens file keeps the keys and the certificates from renewing.
def test_a_part_that_fails_does_not_stop_the_rest() raises:
    """Proves: a tokens file that cannot be read is reported rejected and the tokens in use stay, and the look goes on: the operator keys file and the TLS sources are still read again."""
    var dir = _scratch("isolated")
    var tokens_path = dir + "/tokens.toml"
    var keys_path = dir + "/operator-keys.toml"
    _tokens_file(tokens_path, _FIRST)
    _keys_file(keys_path, "build")
    var pki = TestPki()
    var pair = _Pair(dir, "tls", pki.server_identity(_localhost()))
    var rig = ApiRig()
    rig.api.tokens = OperatorTokens.from_file(tokens_path)
    rig.api.keys = OperatorKeys.from_file(keys_path)
    var sources = List[TlsSource]()
    sources.append(pair.source("test"))

    remove(tokens_path)
    _keys_file(keys_path, "farm")
    pair.install(pki.server_identity(_localhost()))
    var report = reload_all(rig.api, sources)
    assert_equal(report.tokens, Reload.REJECTED)
    assert_true(_known(rig, _FIRST), "the tokens in use stay")
    assert_equal(report.keys, Reload.APPLIED)
    assert_true(Bool(rig.api.keys.set_of("farm")))
    assert_equal(len(report.tls), 1)
    assert_equal(report.tls[0].kind, Outcome.APPLIED)


# Catches: a look that reports applied for a file it has already applied, so every tick restarts what it applied the last.
def test_a_second_look_at_files_that_did_not_change_reads_nothing_new() raises:
    """Proves: a second look at files that did not change since the first reads nothing new (every part unchanged), and a look with no file and no source at all reports unchanged and an empty list: the loop of the Rust tick, one call at a time."""
    var dir = _scratch("again")
    var tokens_path = dir + "/tokens.toml"
    var keys_path = dir + "/operator-keys.toml"
    _tokens_file(tokens_path, _FIRST)
    _keys_file(keys_path, "build")
    var rig = ApiRig()
    rig.api.tokens = OperatorTokens.from_file(tokens_path)
    rig.api.keys = OperatorKeys.from_file(keys_path)
    var sources = List[TlsSource]()
    _tokens_file(tokens_path, _SECOND)
    _keys_file(keys_path, "farm")
    var first = reload_all(rig.api, sources)
    assert_equal(first.tokens, Reload.APPLIED)
    assert_equal(first.keys, Reload.APPLIED)
    var second = reload_all(rig.api, sources)
    assert_equal(second.tokens, Reload.UNCHANGED)
    assert_equal(second.keys, Reload.UNCHANGED)

    var bare = ApiRig()
    var nothing = reload_all(bare.api, sources)
    assert_equal(nothing.tokens, Reload.UNCHANGED)
    assert_equal(nothing.keys, Reload.UNCHANGED)
    assert_equal(len(nothing.tls), 0)



# Proves: one look of the tick reads the console files again: an operator added to the console operators file is granted console access after `reload_all`, and
# was refused before it; a look with no console files given changes nothing.
# Catches: a tick that reads the tokens and the keys and leaves the console's operators as they were at start, so that a change of who may use a console reaches
# no one until the coordinator restarts.
def test_one_look_of_the_tick_reads_the_console_files_again() raises:
    """Proves: `carol` is refused, then named in the file, then granted after one look."""
    var rig = ApiRig()
    var sources = List[TlsSource]()
    _ = reload_all(rig.api, sources)
    var none_given = False
    try:
        _ = rig.api.console.files.grant("carol", Need.CONSOLE)
    except:
        none_given = True
    assert_true(none_given, "no console files are given to a default console")
    var world = attach_console(rig, "reload-console")
    var refused = False
    try:
        _ = rig.api.console.files.grant("carol", Need.CONSOLE)
    except:
        refused = True
    assert_true(refused)
    _write(world.files.operators, '[[operator]]\nname = "alice"\n\n[[operator]]\nname = "carol"\n', 0o644)
    _ = reload_all(rig.api, sources)
    _ = rig.api.console.files.grant("carol", Need.CONSOLE)
    _ = world^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
