# =============================================================================
# test_operator_keys.mojo -- the operators' SSH public keys: the file, its reload, the reports of the daemons and the set a heartbeat carries.
# =============================================================================
#
# Proves that operator_keys.mojo keeps what crates/hostkeeper-coordinator/src/operator_keys_tests.rs pins, in the shape of
# hostkeeper_coordinator_groups' test_prerequisites_file and test_prerequisites_reports (the module is that one's twin).
#
# Ports, under their Rust names: `a_file_of_groups_is_read_as_their_sets`, `keys_are_normalised_before_their_digest`,
# `a_file_with_no_groups_is_read_and_lists_none`, `a_file_that_breaks_a_rule_is_refused_naming_the_flag_the_group_and_the_place`,
# `text_that_is_not_toml_is_refused`, `any_mode_is_read_and_the_size_is_bounded`, `a_file_that_cannot_be_read_is_refused_without_its_path`,
# `a_handle_without_a_file_has_nothing_to_reload`, `a_changed_file_is_applied_and_an_unchanged_one_is_not`,
# `a_file_that_is_refused_on_reload_keeps_the_sets_in_use`, `the_last_report_of_a_daemon_that_announces_the_feature_is_kept`,
# `a_report_of_a_daemon_that_did_not_announce_the_feature_is_ignored`,
# `a_report_that_breaks_a_rule_is_dropped_counted_and_the_last_one_kept`,
# `the_texts_of_a_report_are_cut_at_256_bytes_on_a_character_boundary`, `a_forgotten_host_has_no_report`,
# `a_host_of_a_listed_group_is_sent_its_groups_keys`, `nothing_is_sent_without_the_feature_on_both_sides_and_a_file`,
# `a_host_of_an_unlisted_group_or_of_none_is_sent_the_empty_set`, `a_set_is_sent_until_the_host_reports_it_in_force_or_refused`,
# `a_changed_file_is_sent_at_the_next_heartbeat`, `a_host_whose_record_cannot_be_read_is_sent_nothing_for_that_heartbeat`,
# `the_feature_is_advertised`, `operator_keys_v1_is_acted_on` and `a_report_that_keeps_the_rules_is_kept_as_it_is`.
# Not here: `a_retired_host_has_no_report` needs the retirement of a host and its final report, which are `EnrolledSeams`' (test_enrolled_seams);
# `tests/operator_keys.rs` and the gRPC `grpc/tests/operator_keys.rs` are H14's and test_agent_wires'.
# Differences: the lines a reload logs are not read (the logger has no capture here), so the reload tests assert the `Reload` and the
# sets in use; the text of a file that is not TOML is komira's parser's, so it is asserted to start with the flag and `not TOML: `; a file
# of the Rust's mode 0644 and 0666 is made by `fchmodat`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from encoding import base64_encode
from libc.at_calls import at_cwd, fchmodat

from hostkeeper_proto.agent import HeartbeatRequest, OperatorKeysRefusal, OperatorKeysReport, ServiceBeat
from hostkeeper_wire import HostId
from hostkeeper_wire.operator_keys import KEY_TYPES
from hostkeeper_wire.operator_keys import digest as wire_digest

from hostkeeper_coordinator_fleet.testing import heartbeat_request, who
from hostkeeper_coordinator_groups.prerequisites import Reload
from hostkeeper_coordinator_groups.testing_host_groups import World
from hostkeeper_coordinator_groups.testing_prerequisites import Scratch, names

from hostkeeper_coordinator_api.operator_keys import (
    FACT,
    FEATURE,
    MAX_FILE_BYTES,
    OperatorKeys,
    Set,
    announces,
    hear_operator_keys,
    holds,
    kept,
    operator_keys_for,
    parse,
)

comptime _FLAG = "--operator-keys-file: "
comptime EMPTY_DIGEST = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
comptime _FILE = "operator-keys.toml"


def _blob(kind: String, fill: UInt8) -> String:
    """The base64 of a key blob of `kind`: its length as 4 bytes, the type, then 4 bytes of 32 and 32 bytes of `fill`."""
    var bytes = List[UInt8]()
    bytes.append(0)
    bytes.append(0)
    bytes.append(0)
    bytes.append(UInt8(kind.byte_length()))
    for b in kind.as_bytes():
        bytes.append(b)
    bytes.append(0)
    bytes.append(0)
    bytes.append(0)
    bytes.append(32)
    for _ in range(32):
        bytes.append(fill)
    return base64_encode(Span(bytes))


def _key(fill: Int, comment: String) -> String:
    var blob = _blob("ssh-ed25519", UInt8(fill))
    if comment == "":
        return String("ssh-ed25519 ", blob)
    return String("ssh-ed25519 ", blob, " ", comment)


def _group(name: String, keys: List[String]) -> String:
    var listed_keys = String()
    for i in range(len(keys)):
        if i > 0:
            listed_keys += ", "
        listed_keys += String('"', keys[i], '"')
    return String("[host-groups.", name, "]\nkeys = [", listed_keys, "]\n")


def _keys(*of: String) -> List[String]:
    var out = List[String]()
    for key in of:
        out.append(String(key))
    return out^


def _refusal(text: String) -> String:
    """What `parse` of `text` refuses with, or `ok`."""
    try:
        _ = parse(text)
    except why:
        return String(why)
    return String("ok")


def _in_build(why: String) -> String:
    return String(_FLAG, "host group farm-linux: ", why)


def _held_of(text: String, mut dir: Scratch) raises -> OperatorKeys:
    return OperatorKeys.from_file(dir.write(_FILE, text))


def _a() -> String:
    return String("a") * 64


def _b() -> String:
    return String("b") * 64


def _holding(digest: String) -> OperatorKeysReport:
    return OperatorKeysReport(digest.copy(), Optional[OperatorKeysRefusal](), String())


def _refusing(held: String, refused: String, reason: String) -> OperatorKeysReport:
    return OperatorKeysReport(held.copy(), Optional[OperatorKeysRefusal](OperatorKeysRefusal(refused.copy(), reason.copy())), String())


def _same(a: OperatorKeysReport, b: OperatorKeysReport) -> Bool:
    var same = a.digest == b.digest and a.failed == b.failed and Bool(a.refused) == Bool(b.refused)
    if same and a.refused:
        same = a.refused.value().digest == b.refused.value().digest and a.refused.value().reason == b.refused.value().reason
    return same


def _none() -> Optional[OperatorKeysReport]:
    return Optional[OperatorKeysReport]()


def _some(var report: OperatorKeysReport) -> Optional[OperatorKeysReport]:
    return Optional[OperatorKeysReport](report^)


def _said(features: List[String], report: Optional[OperatorKeysReport]) -> HeartbeatRequest:
    var request = heartbeat_request(features.copy(), List[String](), List[ServiceBeat](), Optional[UInt64]())
    request.operator_keys = report.copy()
    return request^


def _announcing(report: Optional[OperatorKeysReport]) -> HeartbeatRequest:
    return _said(names("heartbeat-v2", String(FEATURE)), report)


def _hear(
    mut world: World, mut held: OperatorKeys, host: String, role: String, report: Optional[OperatorKeysReport]
) raises:
    hear_operator_keys(world.rig.c, held, who(host, role), _announcing(report))


def _sent(
    mut world: World, held: OperatorKeys, host: String, role: String, request: HeartbeatRequest
) raises -> Optional[Set]:
    var proto = operator_keys_for(world.rig.c, world.seams, held, world.enrolled, who(host, role), request)
    if not proto:
        return Optional[Set]()
    var set = Set(proto.value().keys.copy())
    if set.digest != proto.value().digest:
        raise Error("the digest sent is not the digest of the keys")
    return Optional[Set](set^)


# ---- the file ---------------------------------------------------------------------------------------------------------


# Catches: a key lost, a set filed under another group, a digest of another rule than the daemon's.
def test_a_file_of_groups_is_read_as_their_sets() raises:
    """Proves: two groups (two keys, none) are read as two sets whose digests are the daemon's; the empty one has the digest of no bytes; a group the file does not name has no set."""
    var keys = _keys(_key(1, "ops laptop"), _key(2, ""))
    var sets = parse(_group("farm-linux", keys) + _group("farm-mac", List[String]()))
    assert_equal(len(sets), 2)
    assert_true(sets.get("farm-linux").value() == Set(keys.copy()))
    assert_equal(sets.get("farm-linux").value().digest, wire_digest(keys))
    assert_equal(len(sets.get("farm-mac").value().keys), 0)
    assert_equal(sets.get("farm-mac").value().digest, EMPTY_DIGEST)
    assert_false(Bool(sets.get("other")))


# Catches: a key stored as written, so two spellings of one key have two digests and a host rewrites its file for nothing.
def test_keys_are_normalised_before_their_digest() raises:
    """Proves: for each of the key types, `  <type>   <blob>   ops<TAB> laptop  ` is read as `<type> <blob> ops laptop` and its digest is that of the normalised key."""
    var kinds = KEY_TYPES()
    assert_true(len(kinds) > 0)
    for i in range(len(kinds)):
        var blob = _blob(kinds[i], 9)
        var written = String("  ", kinds[i], "   ", blob, "   ops\t laptop  ")
        var sets = parse(_group("farm-linux", _keys(written)))
        var normal = _keys(String(kinds[i], " ", blob, " ops laptop"))
        assert_true(sets.get("farm-linux").value().keys == normal)
        assert_equal(sets.get("farm-linux").value().digest, wire_digest(normal))


# Catches: an empty file refused, so an operator who has no key to give yet cannot start the coordinator with the flag.
def test_a_file_with_no_groups_is_read_and_lists_none() raises:
    """Proves: an empty file, a comment-only file and `[host-groups]` read as no group, and a handle over the file is given a file and lists no set."""
    for text in names("", "# no keys yet\n", "[host-groups]\n"):
        assert_equal(len(parse(text)), 0)
    var dir = Scratch()
    var held = _held_of("", dir)
    assert_true(held.is_given())
    assert_false(Bool(held.set_of("farm-linux")))
    dir.finish()


# Catches: a rule of the file that is not checked, a refusal that gives the reader nothing to find the line by, and a refusal that
# shows a key or a blob.
def test_a_file_that_breaks_a_rule_is_refused_naming_the_flag_the_group_and_the_place() raises:
    """Proves: the fourteen refusals of the file are exact (unknown top-level key, host-groups not a table, a bad group name, a group not a table, an unknown group key, no keys, keys not an array, a key not a string, not a key, a bad blob, a comment off ASCII, 65 keys, a key twice, a key over 4096 bytes) and none shows a key or a blob."""
    var first = _key(1, "ops laptop")
    var second = _key(2, "")
    var ed = _blob("ssh-ed25519", 3)
    var many = List[String]()
    for n in range(65):
        many.append(_key(n, ""))
    var long = _key(4, String("c") * 4100)
    var texts = List[String]()
    var said = List[String]()
    texts.append(String('[tokens]\nname = "', first, '"\n'))
    said.append(String(_FLAG, 'the key "tokens" is not known; the file holds only host-groups'))
    texts.append('host-groups = ["build"]\n')
    said.append(String(_FLAG, "host-groups is not a table of host groups"))
    texts.append(String('[host-groups.Farm-linux]\nkeys = ["', first, '"]\n'))
    said.append(
        String(
            _FLAG,
            '"Farm-linux" is not a host group name (1 to 32 bytes of a-z, 0-9 and -, starting with a letter, not ending with - or holding --)',
        )
    )
    texts.append(String('[host-groups]\nfarm-linux = ["', first, '"]\n'))
    said.append(_in_build("it is not a table holding keys"))
    texts.append(String('[host-groups.farm-linux]\nkeys = []\nuser = "', first, '"\n'))
    said.append(_in_build('the key "user" is not known; it holds only keys'))
    texts.append("[host-groups.farm-linux]\n")
    said.append(_in_build("keys is missing (write keys = [] for none)"))
    texts.append(String('[host-groups.farm-linux]\nkeys = "', first, '"\n'))
    said.append(_in_build("keys is not an array of strings"))
    texts.append(String('[host-groups.farm-linux]\nkeys = ["', first, '", 7]\n'))
    said.append(_in_build("key 2 is not a string"))
    texts.append(String('[host-groups.farm-linux]\nkeys = ["', first, '", "not a key"]\n'))
    said.append(_in_build("key 2: not <type> <base64> [comment] with a known key type first"))
    texts.append('[host-groups.farm-linux]\nkeys = ["ssh-ed25519 AAAA"]\n')
    said.append(_in_build("key 1: a key blob that is not base64 of its key type"))
    texts.append(String('[host-groups.farm-linux]\nkeys = ["ssh-ed25519 ', ed, ' caf\u00e9"]\n'))
    said.append(_in_build("key 1: a comment that is not printable ASCII"))
    texts.append(_group("farm-linux", many))
    said.append(_in_build("65 keys, more than the 64 a set may hold"))
    texts.append(_group("farm-linux", _keys(first, second, String(first, " again"))))
    said.append(_in_build("key 3 has the type and blob of key 1"))
    texts.append(_group("farm-linux", _keys(long)))
    said.append(_in_build("key 1 is longer than 4096 bytes"))
    var secrets = _keys(first, second, long, ed, _blob("ssh-ed25519", 1))
    for i in range(len(texts)):
        var why = _refusal(texts[i])
        assert_equal(why, said[i])
        for s in range(len(secrets)):
            assert_equal(why.find(secrets[s]).or_else(-1), -1)


# Catches: a file of another format read as empty, and a refusal that quotes the file.
def test_text_that_is_not_toml_is_refused() raises:
    """Proves: text that is not TOML is refused starting `--operator-keys-file: not TOML: ` and without the key it held."""
    var first = _key(1, "ops laptop")
    var said = _refusal(String("host-groups.farm-linux = [", first, "\n"))
    assert_true(said.startswith(String(_FLAG, "not TOML: ")))
    assert_equal(said.find(first).or_else(-1), -1)


# Catches: a size bound off by one, a file refused for its mode, and a refusal that names the path.
def test_any_mode_is_read_and_the_size_is_bounded() raises:
    """Proves: a file of exactly 262144 bytes and mode 0666 is read and one byte more is refused `262145 bytes, more than the 262144 the file may hold`."""
    assert_equal(MAX_FILE_BYTES, 262144)
    var dir = Scratch()
    var rest = MAX_FILE_BYTES - 1
    var path = dir.write(_FILE, "#" + String("x") * rest)
    fchmodat(at_cwd(), path, 0o666)
    _ = OperatorKeys.from_file(path)
    path = dir.write(_FILE, "#" + String("x") * (rest + 1))
    var said = String()
    try:
        _ = OperatorKeys.from_file(path)
    except why:
        said = String(why)
    assert_equal(said, String(_FLAG, "262145 bytes, more than the 262144 the file may hold"))
    assert_equal(said.find(dir.dir).or_else(-1), -1)
    dir.finish()


# Catches: a directory read as a file, and a refusal that leaves out the flag or shows the path.
def test_a_file_that_cannot_be_read_is_refused_without_its_path() raises:
    """Proves: a directory is `not a regular file`, a missing file is `No such file or directory (os error 2)` and bytes ff fe are `stream did not contain valid UTF-8`, each after the flag and without the path."""
    var dir = Scratch()
    var bytes = List[UInt8]()
    bytes.append(UInt8(0xFF))
    bytes.append(UInt8(0xFE))
    var damaged = dir.write_bytes("bytes.toml", bytes)
    var paths = List[String]()
    paths.append(dir.dir.copy())
    paths.append(dir.path("absent.toml"))
    paths.append(damaged.copy())
    var wanted = List[String]()
    wanted.append(String(_FLAG, "not a regular file"))
    wanted.append(String(_FLAG, "No such file or directory (os error 2)"))
    wanted.append(String(_FLAG, "stream did not contain valid UTF-8"))
    for i in range(len(paths)):
        var said = String()
        try:
            _ = OperatorKeys.from_file(paths[i])
        except why:
            said = String(why)
        assert_equal(said, wanted[i])
        assert_false(dir.dir in said)
    dir.finish()


# Catches: a reload of a coordinator started without the flag that reads or logs anything.
def test_a_handle_without_a_file_has_nothing_to_reload() raises:
    """Proves: `OperatorKeys()` is not given a file, reloads UNCHANGED and lists no set."""
    var held = OperatorKeys()
    assert_false(held.is_given())
    assert_true(held.reload() == Reload.UNCHANGED)
    assert_false(Bool(held.set_of("farm-linux")))


# Catches: a change that is not picked up, and a reload that reports a change when there is none.
def test_a_changed_file_is_applied_and_an_unchanged_one_is_not() raises:
    """Proves: the same file reloads UNCHANGED; a file with new keys for `farm-linux` and a new group `farm-mac` reloads APPLIED and those are the sets listed from then on."""
    var dir = Scratch()
    var first = _keys(_key(1, "ops laptop"))
    var held = _held_of(_group("farm-linux", first), dir)
    assert_true(held.reload() == Reload.UNCHANGED)
    var second = _keys(_key(2, "ops laptop"))
    _ = dir.write(_FILE, _group("farm-linux", second) + _group("farm-mac", List[String]()))
    assert_true(held.reload() == Reload.APPLIED)
    assert_true(held.set_of("farm-linux").value().keys == second)
    assert_true(Bool(held.set_of("farm-mac")))
    dir.finish()


# Catches: a bad edit that takes every host group's keys away from its hosts, and a file made right again that is not applied.
def test_a_file_that_is_refused_on_reload_keeps_the_sets_in_use() raises:
    """Proves: a file naming a key twice, a file that is not TOML and a deleted file each reload REJECTED and leave the set in use; a good file reloads APPLIED."""
    var dir = Scratch()
    var held_keys = _keys(_key(1, "ops laptop"))
    var held = _held_of(_group("farm-linux", held_keys), dir)
    var before = held.set_of("farm-linux").value().copy()
    _ = dir.write(_FILE, _group("farm-linux", _keys(held_keys[0], String(held_keys[0], " again"))))
    assert_true(held.reload() == Reload.REJECTED)
    assert_true(held.set_of("farm-linux").value() == before)
    _ = dir.write(_FILE, "[host-groups")
    assert_true(held.reload() == Reload.REJECTED)
    dir.delete(_FILE)
    assert_true(held.reload() == Reload.REJECTED)
    assert_true(held.set_of("farm-linux").value() == before)
    var again = _keys(_key(5, "ops laptop"))
    _ = dir.write(_FILE, _group("farm-linux", again))
    assert_true(held.reload() == Reload.APPLIED)
    assert_true(held.set_of("farm-linux").value().keys == again)
    dir.finish()


# ---- the reports ------------------------------------------------------------------------------------------------------


# Catches: a report lost, one that does not replace the older, and a daemon that announced the feature and sent no report held as one
# that sent nothing.
def test_the_last_report_of_a_daemon_that_announces_the_feature_is_kept() raises:
    """Proves: the report of an announcing daemon is kept as it says, replaced by the next, and a heartbeat that carries none is the empty report; another host has none; nothing is counted dropped."""
    var world = World()
    var held = OperatorKeys()
    var refused = OperatorKeysReport(
        _a(),
        Optional[OperatorKeysRefusal](OperatorKeysRefusal(_b(), "key 2 has the type and blob of key 1")),
        "the file could not be written",
    )
    _hear(world, held, "d1", "daemon", _some(refused.copy()))
    assert_true(_same(held.report_of(HostId.parse("d1")).value(), refused))
    _hear(world, held, "d1", "daemon", _some(_holding(String("c") * 64)))
    assert_true(_same(held.report_of(HostId.parse("d1")).value(), _holding(String("c") * 64)))
    _hear(world, held, "d1", "daemon", _none())
    assert_true(_same(held.report_of(HostId.parse("d1")).value(), _holding("")))
    assert_false(Bool(held.report_of(HostId.parse("d2"))))
    assert_equal(world.rig.c.core.extras_dropped(FACT), UInt64(0))


# Catches: a report of an older daemon or of a different protocol kept and used to hold a set back.
def test_a_report_of_a_daemon_that_did_not_announce_the_feature_is_ignored() raises:
    """Proves: a report of a daemon announcing only `heartbeat-v2`, or no feature, is not kept and not counted."""
    var world = World()
    var held = OperatorKeys()
    hear_operator_keys(world.rig.c, held, who("d1", "daemon"), _said(names("heartbeat-v2"), _some(_holding(_a()))))
    hear_operator_keys(world.rig.c, held, who("d1", "daemon"), _said(List[String](), _some(_holding(_a()))))
    assert_false(Bool(held.report_of(HostId.parse("d1"))))
    assert_equal(world.rig.c.core.extras_dropped(FACT), UInt64(0))


# Catches: a malformed report that replaces a good one, so a host is sent a set it holds again and again, or one that is not counted
# under `operator_keys`.
def test_a_report_that_breaks_a_rule_is_dropped_counted_and_the_last_one_kept() raises:
    """Proves: a short digest, an upper-case digest, a refusal whose digest is no digest and a refusal with no reason are each dropped, counted 1, 2, 3, 4 under `operator_keys`, and the report read before is kept; a later valid report is kept."""
    assert_equal(String(FACT), "operator_keys")
    var world = World()
    var held = OperatorKeys()
    var good = _holding(_a())
    _hear(world, held, "d1", "daemon", _some(good.copy()))
    var bad = List[OperatorKeysReport]()
    bad.append(_holding("abc"))
    bad.append(_holding(String("A") * 64))
    bad.append(_refusing(_a(), "short", "a reason"))
    bad.append(_refusing(_a(), _b(), ""))
    for n in range(len(bad)):
        _hear(world, held, "d1", "daemon", _some(bad[n].copy()))
        assert_true(_same(held.report_of(HostId.parse("d1")).value(), good))
        assert_equal(world.rig.c.core.extras_dropped(FACT), UInt64(n + 1))
    var next = _holding(String("c") * 64)
    _hear(world, held, "d1", "daemon", _some(next.copy()))
    assert_true(_same(held.report_of(HostId.parse("d1")).value(), next))


# Catches: a reader that keeps a long text a daemon wrote, and a cut that splits a character.
def test_the_texts_of_a_report_are_cut_at_256_bytes_on_a_character_boundary() raises:
    """Proves: a refusal's reason and the `failed` text of 255 `x` and two two-byte characters are cut to the 255 `x`; a text of exactly 256 bytes is kept whole."""
    var long = String("x") * 255 + "\u00e9\u00e9"
    var said = OperatorKeysReport(_a(), Optional[OperatorKeysRefusal](OperatorKeysRefusal(_b(), long.copy())), long.copy())
    var report = kept(said).value().copy()
    assert_equal(report.failed, String("x") * 255)
    assert_equal(report.refused.value().reason, String("x") * 255)
    var exact = String("y") * 256
    var whole = kept(OperatorKeysReport(_a(), said.refused.copy(), exact.copy())).value().copy()
    assert_equal(whole.failed, exact)


# Catches: unknown data refused, and a valid report changed on its way in.
def test_a_report_that_keeps_the_rules_is_kept_as_it_is() raises:
    """Proves: the empty report, a digest of 64 lower-case hex characters, a report with `failed` text and a report with a refusal are each kept unchanged."""
    var reports = List[OperatorKeysReport]()
    reports.append(_holding(""))
    reports.append(_holding(String("0123456789abcdef") * 4))
    reports.append(OperatorKeysReport(String(), Optional[OperatorKeysRefusal](), "Remote Login did not start"))
    reports.append(_refusing(_a(), _b(), "no single local administrator account"))
    for i in range(len(reports)):
        var found = kept(reports[i])
        assert_true(Bool(found))
        assert_true(_same(found.value(), reports[i]))


# Catches: the reports of retired hosts kept for as long as the coordinator runs.
def test_a_forgotten_host_has_no_report() raises:
    """Proves: after `forget(d1)` the report of d1 is gone and that of d2 stays."""
    var world = World()
    var held = OperatorKeys()
    _hear(world, held, "d1", "daemon", _none())
    _hear(world, held, "d2", "daemon", _none())
    held.forget(HostId.parse("d1"))
    assert_false(Bool(held.report_of(HostId.parse("d1"))))
    assert_true(Bool(held.report_of(HostId.parse("d2"))))


# Catches: a `holds` that reads only the digest of the report and so sends a set again to a host that refused it, or the reverse.
def test_a_report_holds_a_digest_in_force_or_refused() raises:
    """Proves: new. `holds` is true for the digest a report holds and for the one it refused, false for another; `announces` is true only for a request whose features name `operator-keys-v1`."""
    assert_true(holds(_holding(_a()), _a()))
    assert_false(holds(_holding(_a()), _b()))
    assert_true(holds(_refusing(_a(), _b(), "r"), _b()))
    assert_true(holds(_refusing(_a(), _b(), "r"), _a()))
    assert_false(holds(_refusing(_a(), _b(), "r"), String("c") * 64))
    assert_true(announces(_announcing(_none())))
    assert_false(announces(_said(names("heartbeat-v2"), _none())))
    assert_false(announces(_said(List[String](), _none())))


# ---- the set a heartbeat's answer carries -----------------------------------------------------------------------------


# Catches: a set that is not sent, or sent with the digest of another set.
def test_a_host_of_a_listed_group_is_sent_its_groups_keys() raises:
    """Proves: a daemon announcing the feature of a listed group is sent that group's keys and their digest whole, and another listed group's host is sent its own."""
    var world = World()
    var dir = Scratch()
    var keys = _keys(_key(1, "ops laptop"), _key(2, ""))
    var other = _keys(_key(3, ""))
    var held = _held_of(_group("farm-linux", keys) + _group("web", other), dir)
    var one = _sent(world, held, "d1", "farm-linux", _announcing(_none()))
    assert_true(one.value() == Set(keys.copy()))
    assert_equal(one.value().digest, wire_digest(keys))
    var web = _sent(world, held, "d2", "web", _announcing(_none()))
    assert_true(web.value().keys == other)
    dir.finish()


# Catches: a field an older daemon refuses, a feature acted on without being offered, and a set sent by a coordinator no one gave a file.
def test_nothing_is_sent_without_the_feature_on_both_sides_and_a_file() raises:
    """Proves: nothing is sent to a daemon not announcing the feature (the same daemon announcing it is sent the set), to any daemon when the coordinator advertises only `heartbeat-v2`, and to any daemon when no file was given."""
    var world = World()
    var dir = Scratch()
    var held = _held_of(_group("farm-linux", _keys(_key(1, "ops laptop"))), dir)
    assert_true(Bool(_sent(world, held, "d1", "farm-linux", _announcing(_none()))))
    assert_false(Bool(_sent(world, held, "d1", "farm-linux", _said(names("heartbeat-v2"), _none()))))
    assert_false(Bool(_sent(world, held, "d1", "farm-linux", _said(List[String](), _none()))))
    world.rig.c.core.features = names("heartbeat-v2")
    assert_false(Bool(_sent(world, held, "d1", "farm-linux", _announcing(_none()))))
    var none = World()
    assert_false(Bool(_sent(none, OperatorKeys(), "d1", "farm-linux", _announcing(_none()))))
    dir.finish()


# Catches: a group taken out of the file that keeps its keys on its hosts, and a host in no group sent another group's keys.
def test_a_host_of_an_unlisted_group_or_of_none_is_sent_the_empty_set() raises:
    """Proves: a host of a group the file does not list, of one listed with no keys, and one approved in no group (whatever its certificate says) is sent the empty set with the digest of no bytes."""
    var world = World()
    var dir = Scratch()
    var held = _held_of(_group("farm-linux", _keys(_key(1, "ops laptop"))) + _group("farm-mac", List[String]()), dir)
    var unlisted = _sent(world, held, "d1", "storage", _announcing(_none()))
    assert_equal(len(unlisted.value().keys), 0)
    assert_equal(unlisted.value().digest, EMPTY_DIGEST)
    var listed_none = _sent(world, held, "d1", "farm-mac", _announcing(_none()))
    assert_equal(len(listed_none.value().keys), 0)
    assert_equal(listed_none.value().digest, EMPTY_DIGEST)
    world.enrolled.enroll("s1", "ungrouped", "")
    var ungrouped = _sent(world, held, "s1", "farm-linux", _announcing(_none()))
    assert_equal(len(ungrouped.value().keys), 0)
    assert_equal(ungrouped.value().digest, EMPTY_DIGEST)
    dir.finish()


# Catches: a set sent at every heartbeat, one never sent to a host that holds another, and a refused set sent again and again.
def test_a_set_is_sent_until_the_host_reports_it_in_force_or_refused() raises:
    """Proves: with a set of one key, a report holding nothing or another digest or refusing another set is sent it again; one holding the set, one refusing the set, and one holding it while refusing another are sent nothing."""
    var world = World()
    var dir = Scratch()
    var keys = _keys(_key(1, "ops laptop"))
    var held = _held_of(_group("farm-linux", keys), dir)
    var set = wire_digest(keys)
    var reports = List[OperatorKeysReport]()
    var resent = List[Bool]()
    reports.append(_holding(""))
    resent.append(True)
    reports.append(_holding(_a()))
    resent.append(True)
    reports.append(_holding(set))
    resent.append(False)
    reports.append(_refusing("", _a(), "key 1 breaks a rule"))
    resent.append(True)
    reports.append(_refusing("", set, "key 1 breaks a rule"))
    resent.append(False)
    reports.append(_refusing(set, _a(), "key 1 breaks a rule"))
    resent.append(False)
    for n in range(len(reports)):
        _hear(world, held, "d1", "farm-linux", _some(reports[n].copy()))
        var answer = _sent(world, held, "d1", "farm-linux", _announcing(_none()))
        assert_equal(Bool(answer), resent[n])
    dir.finish()


# Catches: a change of the file that no host hears of until the coordinator restarts, and a group taken out of the file whose hosts keep
# their keys.
def test_a_changed_file_is_sent_at_the_next_heartbeat() raises:
    """Proves: a host that reported the old set is sent nothing; after a reload APPLIED with a second key it is sent the new set; once it reports the new digest it is sent nothing; an emptied file sends it the empty set."""
    var world = World()
    var dir = Scratch()
    var first = _keys(_key(1, "ops laptop"))
    var held = _held_of(_group("farm-linux", first), dir)
    _hear(world, held, "d1", "farm-linux", _some(_holding(wire_digest(first))))
    assert_false(Bool(_sent(world, held, "d1", "farm-linux", _announcing(_none()))))
    var second = _keys(_key(1, "ops laptop"), _key(2, "ci"))
    _ = dir.write(_FILE, _group("farm-linux", second))
    assert_true(held.reload() == Reload.APPLIED)
    var answer = _sent(world, held, "d1", "farm-linux", _announcing(_none()))
    assert_true(answer.value().keys == second)
    _hear(world, held, "d1", "farm-linux", _some(_holding(answer.value().digest)))
    assert_false(Bool(_sent(world, held, "d1", "farm-linux", _announcing(_none()))))
    _ = dir.write(_FILE, "")
    assert_true(held.reload() == Reload.APPLIED)
    var taken = _sent(world, held, "d1", "farm-linux", _announcing(_none()))
    assert_equal(len(taken.value().keys), 0)
    assert_equal(taken.value().digest, EMPTY_DIGEST)
    dir.finish()


# Catches: a set sent to a group guessed from the certificate, or a heartbeat failed, when the record cannot be read.
def test_a_host_whose_record_cannot_be_read_is_sent_nothing_for_that_heartbeat() raises:
    """Proves: an enrolled host whose record cannot be read is sent nothing at that heartbeat, and the set once it reads again."""
    var world = World()
    var dir = Scratch()
    var held = _held_of(_group("storage", _keys(_key(1, "ops laptop"))), dir)
    world.enroll("s1")
    assert_true(Bool(_sent(world, held, "s1", "storage", _announcing(_none()))))
    world.enrolled.break_reads()
    assert_false(Bool(_sent(world, held, "s1", "storage", _announcing(_none()))))
    world.enrolled.mend()
    assert_true(Bool(_sent(world, held, "s1", "storage", _announcing(_none()))))
    dir.finish()


# Catches: `operator-keys-v1` advertised and not acted on, or acted on without being advertised.
def test_the_feature_is_advertised() raises:
    """Proves: the feature is `operator-keys-v1` and the coordinator's features list it."""
    var world = World()
    assert_equal(String(FEATURE), "operator-keys-v1")
    var advertised = False
    for i in range(len(world.rig.c.core.features)):
        if world.rig.c.core.features[i] == String(FEATURE):
            advertised = True
    assert_true(advertised)


# Catches: `operator-keys-v1` advertised and not acted on.
def test_operator_keys_v1_is_acted_on() raises:
    """Proves: a daemon announcing `operator-keys-v1` is sent its group's keys and the same daemon not announcing it is sent none."""
    var world = World()
    var dir = Scratch()
    var held = _held_of(_group("farm-linux", _keys(_key(1, "ops laptop"))), dir)
    assert_true(Bool(_sent(world, held, "d1", "farm-linux", _announcing(_none()))))
    assert_false(Bool(_sent(world, held, "d1", "farm-linux", _said(names("heartbeat-v2"), _none()))))
    dir.finish()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
