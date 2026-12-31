# =============================================================================
# test_replay_engine.mojo -- the engine that replays a recorded sequence against a coordinator, on small inline sequences.
# =============================================================================
#
# Owned by group G10. What this file proves: the engine can fail (T15: a sequence whose recorded answer is not the coordinator's is
# reported with the file, the step index and the step name, and every differing step is reported, not the first alone); a step with no
# full answer is refused by name; an unknown call and an unknown key are refused; the status step takes out the agent key before it compares;
# `{COMMIT}` stands for the build commit; the default credential of each call and its overrides (`ci`, `operator`, `none`, any other text);
# `restart` builds a new coordinator over the same fake and clock; and the list of changed sequences is checked against what the sequences keep
# of kbf's answers (`check_changed_list`).
#
# Ports `crates/hostkeeper-coordinator/tests/replay.rs`: `the_replay_reports_the_step_that_differs`, `the_replay_reports_every_step_that_differs`,
# `a_step_without_its_full_answer_is_refused`, `the_list_of_changed_sequences_is_checked`. The fifth test of that file,
# `decisions_equal_kbf_except_where_a_cut_rule_decided`, reads the 30 recorded sequences and so lives in `test_frozen_routes` (whose
# `test_data` maps them; this file's maps `recorded/services.toml` alone). The tests of the engine's own behaviour named in the contract
# (the agent key, `{COMMIT}`, the credentials, an unknown key, `restart`) are new.
#
# Differences from the Rust: the Rust `replay` returns one `String` of all the differences joined; the Mojo engine returns a list of
# `Difference(file, step, name, what)` so a test reads the step and the name, and raises `ReplayError` for the refusals that come before
# a comparison (`no call named`, `no expect_status`, `no expect_body`, a status step with no answer). The refusal texts are the Rust's.
# =============================================================================

from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_false, assert_raises, assert_true

from hostkeeper_testkit.oidc_issuer import STATIC_ISSUER, TestKey, config_text, good_claims, jwks_of, mint, test_keys

from hostkeeper_coordinator_api.replay import (
    CiMinter,
    Difference,
    ReplayError,
    Sequence,
    check_changed_list,
    parse_sequence,
    replay_one,
)

comptime SERVICES_TOML: StaticString = "recorded/services.toml"
comptime SERVICES_DIR: StaticString = "recorded"
comptime BEAT: StaticString = '{"platform":"linux-x86_64","version":"1.0","health":"healthy"}'
comptime STATE: StaticString = '{"version":"2.0","max_updating":{"daemon":1},"min_up":{"storage":1,"frontend":1}}'
comptime STATE_ANSWER: StaticString = '{"version":"2.0","max_updating":{"frontend":1,"storage":1,"daemon":1,"mac-daemon":2},"min_up":{"storage":1,"frontend":1}}'


struct KitMinter(CiMinter, Movable):
    """CI's tokens the way the Rust rig mints them: the testkit's first key under its issuer, a fresh token id for each token."""

    var minted: Int

    def __init__(out self):
        self.minted = 0

    def ci(mut self, services: Optional[List[String]]) -> String:
        self.minted += 1
        try:
            return mint(test_keys()[0], good_claims(STATIC_ISSUER, String("replay-", self.minted)))
        except:
            return String()

    def allow_text(self, services: Optional[List[String]]) -> String:
        """The allow-list the rig is built over (contract addition): the testkit's, with `services = [...]` when the sequence names them."""
        var text = config_text(STATIC_ISSUER)
        if services:
            var listed = String()
            for n in range(len(services.value())):
                if n > 0:
                    listed += ", "
                listed += String('"', services.value()[n], '"')
            text += String("services = [", listed, "]\n")
        return text^

    def jwks(self) -> String:
        """The keys document the rig's verifier reads (contract addition)."""
        try:
            var keys = List[TestKey]()
            keys.append(test_keys()[0].copy())
            return jwks_of(keys)
        except:
            return String()


def escaped(text: String) -> String:
    """`text` as the inside of a JSON string."""
    return text.replace("\\", "\\\\").replace('"', '\\"')


def expectation(status: Int, body: String) -> String:
    """The members `expect_status` and `expect_body` of a step."""
    return String('"expect_status":', status, ',"expect_body":"', escaped(body), '"')


def heartbeat_sequence(call: String, expect: String) -> String:
    """A one-step sequence: a heartbeat of a healthy host at 2000 s, with `expect` as the members that say what is recorded of the answer."""
    return String(
        '{"from":"kbf-coordinator/x","steps":[{"at_secs":2000,"call":"',
        call,
        '","host":"d1","role":"daemon","body":"',
        escaped(BEAT),
        '",',
        expect,
        "}]}",
    )


def run(file: String, text: String) raises ReplayError -> List[Difference]:
    """Replays the sequence `text` named `file` on a fresh coordinator, over the recorded rollout file."""
    var services: String
    try:
        services = Path(String(SERVICES_TOML)).read_text()
    except e:
        raise ReplayError(String(e))
    return replay_one(file, text, services, String(SERVICES_DIR), KitMinter())


def refusal_of(file: String, text: String) -> String:
    """The text of the `ReplayError` the replay of `text` raises; empty when it raises none."""
    try:
        _ = run(file, text)
    except e:
        return String(e.text)
    return String()


# Proves: a replay that can fail: the right recorded reply is no difference; a recorded reply that is not the coordinator's, a fragment it does
# not hold, a fragment it must not hold and a recorded status that is not its status are each reported at step 0 of the file, with the step's call
# as its name; a call that does not exist is refused by name.
# Catches: a replay that cannot fail, so a changed answer passes unseen.
def test_the_replay_reports_the_step_that_differs() raises:
    """Proves: one right sequence is clean and four wrong ones are each a difference of file, step 0 and name `heartbeat`."""
    var right = heartbeat_sequence("heartbeat", expectation(200, '{"reply":"nothing"}'))
    assert_equal(len(run("replay-right", right)), 0)
    var expects = List[String]()
    var words = List[String]()
    expects.append(expectation(200, '{"reply":"update","version":"2.0"}'))
    words.append("recorded")
    expects.append(expectation(200, '{"reply":"nothing"}') + ',"expect_contains":["update"]')
    words.append("lacks")
    expects.append(expectation(200, '{"reply":"nothing"}') + ',"expect_not_contains":["nothing"]')
    words.append("has")
    expects.append(expectation(404, '{"reply":"nothing"}'))
    words.append("status 200, recorded 404")
    for n in range(len(expects)):
        var file = String("replay-wrong-", n)
        var found = run(file, heartbeat_sequence("heartbeat", expects[n]))
        assert_equal(len(found), 1, file)
        assert_equal(found[0].file, file)
        assert_equal(found[0].step, 0, file)
        assert_equal(found[0].name, "heartbeat", file)
        assert_true(words[n] in found[0].what, file + ": " + found[0].what)
    var unknown = refusal_of("replay-call", heartbeat_sequence("teleport", '"expect_status":200'))
    assert_true("no call named teleport" in unknown, unknown)


# Proves: a replay does not stop at the first difference: two steps that both differ are both reported, each with the file's name, its index and
# the actual body in full.
# Catches: a replay that shows one step per run.
def test_the_replay_reports_every_step_that_differs() raises:
    """Proves: steps 0 and 1 are both differences of `replay-two`, and each carries the coordinator's body `{"reply":"nothing"}`."""
    var wrong = expectation(200, '{"reply":"update","version":"9.0"}')
    var steps = String()
    for host in ["d1", "d2"]:
        if steps != "":
            steps += ","
        steps += String('{"at_secs":2000,"call":"heartbeat","host":"', host, '","role":"daemon","body":"', escaped(BEAT), '",', wrong, "}")
    var found = run("replay-two", String('{"from":"kbf-coordinator/x","steps":[', steps, "]}"))
    assert_equal(len(found), 2)
    assert_equal(found[0].file, "replay-two")
    assert_equal(found[0].step, 0)
    assert_equal(found[1].file, "replay-two")
    assert_equal(found[1].step, 1)
    for difference in found:
        assert_true('{"reply":"nothing"}' in difference.what, "the actual body is in full: " + difference.what)


# Proves: a step that records no full answer is refused, naming the sequence and the step: a heartbeat with a status but no `expect_body` is
# refused (`no expect_body`), a status step with neither `expect_body` nor `expect_contains` is refused, a status with a fragment is accepted, and a
# step with no `expect_status` is refused.
# Catches: a recorded step that keeps only its status or a fragment, so that a changed answer passes unseen.
def test_a_step_without_its_full_answer_is_refused() raises:
    """Proves: four refusals with the exact texts, one accepted fragment."""
    var bare = refusal_of("replay-bare", heartbeat_sequence("heartbeat", '"expect_status":200'))
    assert_true("replay-bare: step 0 (heartbeat at 2000): no expect_body" in bare, bare)
    var status = refusal_of("replay-status", '{"from":"kbf-coordinator/x","steps":[{"at_secs":1,"call":"status","expect_status":200}]}')
    assert_true(
        "replay-status: step 0 (status at 1): a status step has neither expect_body nor expect_contains" in status, status
    )
    var fragment = '{"from":"kbf-coordinator/x","steps":[{"at_secs":1,"call":"status","expect_status":200,"expect_contains":["{\\""]}]}'
    assert_equal(len(run("replay-status-fragment", fragment)), 0)
    var no_status = refusal_of("replay-no-status", heartbeat_sequence("heartbeat", '"expect_body":"x"'))
    assert_true("replay-no-status: step 0 (heartbeat at 2000): no expect_status" in no_status, no_status)


def named(stem: String, steps: String) raises ReplayError -> Tuple[String, Sequence]:
    """A sequence of `steps` named `stem`."""
    return (stem.copy(), parse_sequence(String('{"from":"kbf-coordinator/x","steps":[', steps, "]}")))


comptime PLAIN: StaticString = '{"at_secs":1,"call":"status","expect_status":200,"expect_body":"b"}'
comptime KEPT: StaticString = '{"at_secs":1,"call":"status","expect_status":200,"expect_body":"b","kbf_body":"a"}'
comptime SAME: StaticString = '{"at_secs":1,"call":"status","expect_status":200,"expect_body":"b","kbf_body":"b"}'


def changed_list(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(String(name))
    return out^


def checked(changed: List[String], sequences: List[Tuple[String, Sequence]]) -> String:
    """What `check_changed_list` says is wrong, empty when it agrees."""
    try:
        check_changed_list(changed, sequences)
    except e:
        return String(e.text)
    return String()


# Proves: a list of changed sequences that agrees with nothing is refused, naming the sequence: a name that is no recorded sequence, a listed
# sequence that keeps no answer of kbf's, an unlisted one that keeps one, and a kept answer equal to the coordinator's; a list that agrees is
# accepted.
# Catches: a CHANGED list that drifts from the files, which would let a changed answer pass as a cut rule's.
def test_the_list_of_changed_sequences_is_checked() raises:
    """Proves: the four disagreements are named with the Rust's texts and the agreement is clean."""
    var agree = List[Tuple[String, Sequence]]()
    agree.append(named("one", KEPT))
    agree.append(named("two", PLAIN))
    assert_equal(checked(changed_list("one"), agree), "")

    var only = List[Tuple[String, Sequence]]()
    only.append(named("one", PLAIN))
    var missing = checked(changed_list("nope"), only)
    assert_true("nope" in missing and "no recorded sequence" in missing, missing)
    var bare = checked(changed_list("one"), only)
    assert_true("one is in CHANGED but no step keeps" in bare, bare)

    var kept = List[Tuple[String, Sequence]]()
    kept.append(named("one", KEPT))
    var stray = checked(changed_list(), kept)
    assert_true("one keeps kbf's answer in a step but is not in CHANGED" in stray, stray)

    var same = List[Tuple[String, Sequence]]()
    same.append(named("one", SAME))
    var equal = checked(changed_list("one"), same)
    assert_true("kbf_body is the same as this coordinator's" in equal, equal)


# Proves: a sequence with a key the engine does not know, at its top or in a step, is refused (the Rust `deny_unknown_fields`), and a
# well-formed one is read with its steps.
# Catches: a misspelt `expect_*` key that the engine ignores, so that a step compares nothing.
def test_an_unknown_key_of_a_sequence_is_refused() raises:
    """Proves: `bogus` at the top and in a step each raise; a good sequence has its steps."""
    var good = parse_sequence('{"from":"kbf-coordinator/x","steps":[{"at_secs":1,"call":"restart"}]}')
    assert_equal(len(good.steps), 1)
    assert_equal(good.steps[0].call, "restart")
    with assert_raises():
        _ = parse_sequence('{"from":"kbf-coordinator/x","steps":[],"bogus":1}')
    with assert_raises():
        _ = parse_sequence('{"from":"kbf-coordinator/x","steps":[{"at_secs":1,"call":"restart","bogus":1}]}')


# Proves: the status step takes `"agent":{"name":"kbf-updater"},` out of the answer before it compares: a status with `expect_not_contains` of
# `"agent"` passes after a heartbeat, where the coordinator's own status holds that key for the host.
# Catches: a replay that compares this build's added key to a recording that does not have it.
def test_a_status_step_removes_the_agent_key_before_comparing() raises:
    """Proves: no difference for a status that must not contain `"agent"` after a host beat."""
    var beat = String('{"at_secs":2000,"call":"heartbeat","host":"d1","role":"daemon","body":"', escaped(BEAT), '",', expectation(200, '{"reply":"nothing"}'), "}")
    var status = '{"at_secs":2000,"call":"status","expect_status":200,"expect_contains":["\\"node_id\\":\\"d1\\""],"expect_not_contains":["\\"agent\\""]}'
    assert_equal(len(run("replay-agent", String('{"from":"kbf-coordinator/x","steps":[', beat, ",", status, "]}"))), 0)


# Proves: `{COMMIT}` in an expected body stands for the build commit: a recorded body with it that differs is reported with the marker replaced,
# so the report shows the commit and not the marker.
# Catches: a marker compared literally, which no coordinator ever answers.
def test_the_commit_marker_stands_for_the_build_commit() raises:
    """Proves: the difference's text holds the replaced body and not the marker."""
    var step = '{"at_secs":1,"call":"convergence","expect_status":200,"expect_body":"x{COMMIT}"}'
    var found = run("replay-commit", String('{"from":"kbf-coordinator/x","steps":[', step, "]}"))
    assert_equal(len(found), 1)
    assert_false("x{COMMIT}" in found[0].what, found[0].what)
    assert_true("recorded" in found[0].what, found[0].what)


# Proves: the credential of each call is the engine's: `desired` and `convergence` default to CI's token and `operator` and `status` to the
# operator's; `auth` overrides it with `ci`, `operator`, `none` or any other text sent as the bearer; the refusals are 401
# `{"error":"unauthorized"}`.
# Catches: a replay that sends the wrong credential, so a refusal is recorded as an answer or an answer as a refusal.
def test_the_credential_of_a_step_is_its_default_or_its_override() raises:
    """Proves: seven steps whose recorded answer is the 401 or the 200 their credential gives, with no difference."""
    var unauthorized = expectation(401, '{"error":"unauthorized"}')
    var steps = List[String]()
    steps.append(String('{"at_secs":1000,"call":"desired","body":"', escaped(STATE), '",', expectation(200, STATE_ANSWER), "}"))
    steps.append(String('{"at_secs":1000,"call":"desired","auth":"operator","body":"', escaped(STATE), '",', unauthorized, "}"))
    steps.append(String('{"at_secs":1000,"call":"operator","auth":"none","body":"{}",', unauthorized, "}"))
    steps.append(String('{"at_secs":1000,"call":"operator","auth":"ci","body":"{}",', unauthorized, "}"))
    steps.append(String('{"at_secs":1000,"call":"operator","auth":"nope","body":"{}",', unauthorized, "}"))
    steps.append(String('{"at_secs":1000,"call":"status","auth":"ci",', unauthorized, "}"))
    steps.append(String('{"at_secs":1000,"call":"convergence","auth":"none",', unauthorized, "}"))
    var text = String('{"from":"kbf-coordinator/x","steps":[')
    for n in range(len(steps)):
        if n > 0:
            text += ","
        text += steps[n]
    text += "]}"
    var found = run("replay-auth", text)
    for difference in found:
        assert_true(False, String("step ", difference.step, ": ", difference.what))


# Proves: `restart` builds a new coordinator over the same fake and the same clock: the desired state set before it is still the status's after
# it, and a `restart` step is answered nothing and needs no recorded answer.
# Catches: a restart that starts from an empty store, which would hide a state lost across a restart.
def test_a_restart_step_keeps_the_state_and_the_clock() raises:
    """Proves: after `desired` and `restart` the status holds the desired 2.0."""
    var steps = String('{"at_secs":1000,"call":"desired","body":"', escaped(STATE), '",', expectation(200, STATE_ANSWER), "}")
    steps += ',{"at_secs":5000,"call":"restart"}'
    steps += ',{"at_secs":5000,"call":"status","expect_status":200,"expect_contains":["\\"desired\\":{\\"version\\":\\"2.0\\""]}'
    assert_equal(len(run("replay-restart", String('{"from":"kbf-coordinator/x","steps":[', steps, "]}"))), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
