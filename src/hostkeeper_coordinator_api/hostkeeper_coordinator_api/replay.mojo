# =============================================================================
# replay.mojo -- the engine that replays a recorded sequence of calls against a coordinator and reports every answer that differs.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/tests/support/replay.rs (`Sequence`, `Step`, `replay_on`, `check_changed_list`) and of the rig
# of tests/support/rig.rs that builds the coordinator a sequence runs on: the legacy service `kbf`, the namespaces `urn:kbf:role:` and
# `urn:kbf:host-role:`, no enrollment, the operator token `OPERATOR`, and the clock of the fake store moved to each step's `at_secs`.
#
# A sequence is `{"from", "steps": [...]}` with, where kbf's test used a rollout file of its own, `services_fixture` (a recorded rollout
# file to start from), `services_text` (text added after it, or the whole file when there is no fixture) and `oidc_services` (the services
# the allow-list entry of CI's token names). A step is one call at one time of the fake clock. Its expectations are the status
# (`expect_status`, required) and the body bytes (`expect_body`, required of every step but a `status`, which may hold fragments instead,
# and a `restart`, which has none); any step may also hold fragments that must (`expect_contains`) or must not (`expect_not_contains`) be
# in the body. `{COMMIT}` in an expected body stands for the build commit, and `"agent":{"name":"kbf-updater"},` is taken out of a status
# before it is compared. `kbf_status`, `kbf_body` and `kbf_contains` keep what kbf answered where a cut rule decided; they are never
# compared with an answer, and `check_changed_list` holds the sequences that keep them to a list.
#
# Differences from the Rust:
#   * `replay_one` returns the differences as a list of `Difference(file, step, name, what)` (the Rust joins their texts) and raises
#     `ReplayError` for what the Rust returns as an `Err` before a comparison (an unknown call, a step with no full answer, a heartbeat
#     step with no host or role, a sequence that does not read).
#   * The tokens, the allow-list and the keys of CI come from a `CiMinter` the caller gives (the testkit mints them; this module does not
#     import it), and the rig's CI clock reads `UNIX`, the time the testkit's tokens are valid at.
#   * `from` of a sequence is `source` here (`from` is a keyword).
# =============================================================================

"""What this file holds: the recorded sequence, the replay of one or of many, and the check of the list of changed sequences."""

from std.pathlib import Path

from json import JsonValue

from hostkeeper_wire.identity import SanPrefixes

from hostkeeper_coordinator_store._json import (
    JsonError,
    deny_unknown,
    expect_object,
    field_names,
    parse_document,
    present,
    read_array,
    read_string,
    read_string_list,
    required,
    req_u64,
    opt_string,
    opt_u32,
    opt_u64,
)
from hostkeeper_coordinator_groups.testing import UNIX
from hostkeeper_coordinator_api.route import route
from hostkeeper_coordinator_api.testing import BareRig, RigSetup, make_request
from hostkeeper_coordinator_api.testing_replay import updater_der_in
from hostkeeper_coordinator_api.tokens import OperatorTokens
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Peer, Surface

comptime OPERATOR: StaticString = "operator-token-0123456789abcdef0123456789"
"""The operator token the rig holds, and a step's default credential for `operator` and `status`."""

comptime LEGACY_SERVICE: StaticString = "kbf"
comptime ROLE_PREFIX: StaticString = "urn:kbf:role:"
comptime HOST_ROLE_PREFIX: StaticString = "urn:kbf:host-role:"
comptime AGENT_KEY: StaticString = '"agent":{"name":"kbf-updater"},'
comptime COMMIT_MARKER: StaticString = "{COMMIT}"

comptime _SEQUENCE_KEYS: StaticString = "from services_fixture services_text oidc_services steps"
comptime _STEP_KEYS: StaticString = (
    "at_secs call host role body query auth expect_status expect_body expect_contains expect_not_contains kbf_status kbf_body kbf_contains"
)


struct ReplayError(Copyable, Movable, Writable):
    """Why a sequence could not be replayed: it does not read, or a step names no call or records no full answer."""

    var text: String

    def __init__(out self, var text: String):
        self.text = text^

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


struct Difference(Copyable, Movable):
    """One answer that is not the recorded one."""

    var file: String
    """The sequence's name."""
    var step: Int
    """The step's index, from 0."""
    var name: String
    """The step's call."""
    var what: String
    """What differs, with the answer in full."""

    def __init__(out self, file: String, step: Int, name: String, var what: String):
        self.file = file.copy()
        self.step = step
        self.name = name.copy()
        self.what = what^


trait CiMinter(Deinitable, Movable):
    """What the rig needs of CI: tokens it accepts, the allow-list that admits them and the keys that verify them."""

    def ci(mut self, services: Optional[List[String]]) -> String:
        """A token CI would send, with a token id no earlier token had."""
        ...

    def allow_text(self, services: Optional[List[String]]) -> String:
        """The allow-list the rig is built over, its entry naming `services` when there are any."""
        ...

    def jwks(self) -> String:
        """The keys document the rig's verifier reads."""
        ...


struct Step(Copyable, Movable):
    """One call."""

    var at_secs: UInt64
    """The clock when the call is made."""
    var call: String
    """`heartbeat`, `desired`, `operator`, `status`, `convergence` or `restart`."""
    var host: Optional[String]
    var role: Optional[String]
    var body: Optional[String]
    """The request body, as text."""
    var query: Optional[String]
    """What follows the `?` of a convergence read."""
    var auth: Optional[String]
    """`ci`, `operator`, `none`, or any other text sent as the bearer token as it is."""
    var expect_status: Optional[Int]
    var expect_body: Optional[String]
    var expect_contains: List[String]
    var expect_not_contains: List[String]
    var kbf_status: Optional[Int]
    var kbf_body: Optional[String]
    var kbf_contains: List[String]

    def __init__(out self, at_secs: UInt64, call: String):
        self.at_secs = at_secs
        self.call = call.copy()
        self.host = Optional[String]()
        self.role = Optional[String]()
        self.body = Optional[String]()
        self.query = Optional[String]()
        self.auth = Optional[String]()
        self.expect_status = Optional[Int]()
        self.expect_body = Optional[String]()
        self.expect_contains = List[String]()
        self.expect_not_contains = List[String]()
        self.kbf_status = Optional[Int]()
        self.kbf_body = Optional[String]()
        self.kbf_contains = List[String]()

    def keeps_kbf(self) -> Bool:
        """Whether the step keeps an answer of kbf's."""
        return Bool(self.kbf_status) or Bool(self.kbf_body) or len(self.kbf_contains) > 0


struct Sequence(Copyable, Movable):
    """One recorded sequence."""

    var source: String
    """The kbf test it was transcribed from, and how."""
    var services_fixture: Optional[String]
    var services_text: Optional[String]
    var oidc_services: Optional[List[String]]
    var steps: List[Step]

    def __init__(out self):
        self.source = String()
        self.services_fixture = Optional[String]()
        self.services_text = Optional[String]()
        self.oidc_services = Optional[List[String]]()
        self.steps = List[Step]()


def _strings(obj: JsonValue, key: String) raises JsonError -> List[String]:
    var found = present(obj, key, True)
    if not found:
        return List[String]()
    return read_string_list(found.value())


def _status(obj: JsonValue, key: String) raises JsonError -> Optional[Int]:
    var found = opt_u32(obj, key, True)
    if not found:
        return Optional[Int]()
    return Optional[Int](Int(found.value()))


def _step_of(value: JsonValue) raises JsonError -> Step:
    expect_object(value, "struct Step")
    deny_unknown(value, field_names(String(_STEP_KEYS)))
    var step = Step(req_u64(value, "at_secs", True), read_string(required(value, "call", True)))
    step.host = opt_string(value, "host", True)
    step.role = opt_string(value, "role", True)
    step.body = opt_string(value, "body", True)
    step.query = opt_string(value, "query", True)
    step.auth = opt_string(value, "auth", True)
    step.expect_status = _status(value, "expect_status")
    step.expect_body = opt_string(value, "expect_body", True)
    step.expect_contains = _strings(value, "expect_contains")
    step.expect_not_contains = _strings(value, "expect_not_contains")
    step.kbf_status = _status(value, "kbf_status")
    step.kbf_body = opt_string(value, "kbf_body", True)
    step.kbf_contains = _strings(value, "kbf_contains")
    return step^


def _sequence_of(text: String) raises JsonError -> Sequence:
    var doc = parse_document(text)
    expect_object(doc, "struct Sequence")
    deny_unknown(doc, field_names(String(_SEQUENCE_KEYS)))
    var out = Sequence()
    out.source = read_string(required(doc, "from", True))
    out.services_fixture = opt_string(doc, "services_fixture", True)
    out.services_text = opt_string(doc, "services_text", True)
    var named = present(doc, "oidc_services", True)
    if named:
        out.oidc_services = Optional[List[String]](read_string_list(named.value()))
    var steps = read_array(required(doc, "steps", True))
    for i in range(len(steps)):
        out.steps.append(_step_of(steps[i]))
    return out^


def parse_sequence(text: String) raises ReplayError -> Sequence:
    """The sequence in `text`; a key it does not know, at its top or in a step, is refused."""
    try:
        return _sequence_of(text)
    except e:
        raise ReplayError(String(e.text))


def _services_of(sequence: Sequence, services_toml: String, services_dir: String) raises ReplayError -> String:
    """The rollout file a coordinator replaying `sequence` is built over."""
    var base = services_toml.copy()
    if sequence.services_fixture:
        try:
            base = Path(String(services_dir, "/", sequence.services_fixture.value())).read_text()
        except e:
            raise ReplayError(String(e))
    if sequence.services_text:
        if sequence.services_fixture:
            return String(base, "\n", sequence.services_text.value())
        return sequence.services_text.value().copy()
    return base^


def _bearer[
    M: CiMinter
](step: Step, default: String, mut minter: M, services: Optional[List[String]]) -> Optional[String]:
    var which = default.copy()
    if step.auth:
        which = step.auth.value().copy()
    if which == "ci":
        return Optional[String](minter.ci(services))
    if which == "operator":
        return Optional[String](String(OPERATOR))
    if which == "none":
        return Optional[String]()
    return Optional[String](which^)


def _built[M: CiMinter](sequence: Sequence, services: String, minter: M) raises -> BareRig:
    var setup = RigSetup()
    setup.services_text = services.copy()
    setup.legacy = Optional[String](String(LEGACY_SERVICE))
    setup.role_prefix = String(ROLE_PREFIX)
    setup.host_role_prefix = String(HOST_ROLE_PREFIX)
    setup.allow_text = minter.allow_text(sequence.oidc_services)
    setup.jwks_text = minter.jwks()
    setup.ci_now = UNIX
    var rig = BareRig(setup^)
    rig.api.tokens = OperatorTokens.single(String(OPERATOR))
    return rig^


def _answer(mut rig: BareRig, var request: ApiRequest) -> Tuple[Int, String]:
    var response = route(rig.api, request^)
    return (response.status, response.text())


def _heartbeat(mut rig: BareRig, step: Step, body: String) raises ReplayError -> Tuple[Int, String]:
    if not step.host:
        raise ReplayError(String("a heartbeat step has no host"))
    if not step.role:
        raise ReplayError(String("a heartbeat step has no role"))
    var prefixes: SanPrefixes
    try:
        prefixes = SanPrefixes.new(String(ROLE_PREFIX), String(HOST_ROLE_PREFIX))
    except e:
        raise ReplayError(String(e))
    var der: List[UInt8]
    try:
        der = updater_der_in(step.role.value(), step.host.value(), prefixes)
    except e:
        raise ReplayError(String(e))
    var peer = Peer(Optional[List[UInt8]](der^), Optional[String]())
    var request = make_request("POST", "/v1/heartbeat", Surface(Surface.HEARTBEAT), body, Optional[String](), "", peer^)
    return _answer(rig, request^)


def _control(
    mut rig: BareRig, method: String, path: String, bearer: Optional[String], body: String, query: String = ""
) -> Tuple[Int, String]:
    return _answer(rig, make_request(method, path, Surface(Surface.CONTROL), body, bearer, query))


def _replayed[
    M: CiMinter
](
    file: String, text: String, services_toml: String, services_dir: String, mut minter: M
) raises ReplayError -> List[Difference]:
    var sequence = parse_sequence(text)
    var services = _services_of(sequence, services_toml, services_dir)
    var rig: BareRig
    try:
        rig = _built(sequence, services, minter)
    except e:
        raise ReplayError(String(e))
    var differences = List[Difference]()
    for n in range(len(sequence.steps)):
        ref step = sequence.steps[n]
        rig.at(Int(step.at_secs))
        var body = String()
        if step.body:
            body = step.body.value().copy()
        var answer = (0, String())
        if step.call == "restart":
            try:
                rig.restart()
                rig.api.tokens = OperatorTokens.single(String(OPERATOR))
            except e:
                raise ReplayError(String(e))
            continue
        elif step.call == "heartbeat":
            answer = _heartbeat(rig, step, body)
        elif step.call == "desired":
            answer = _control(rig, "POST", "/v1/desired", _bearer(step, "ci", minter, sequence.oidc_services), body)
        elif step.call == "operator":
            answer = _control(rig, "POST", "/v1/operator", _bearer(step, "operator", minter, sequence.oidc_services), body)
        elif step.call == "status":
            answer = _control(rig, "GET", "/v1/status", _bearer(step, "operator", minter, sequence.oidc_services), "")
            answer = (answer[0], answer[1].replace(String(AGENT_KEY), ""))
        elif step.call == "convergence":
            var query = String()
            if step.query:
                query = step.query.value().copy()
            answer = _control(
                rig, "GET", "/v1/convergence", _bearer(step, "ci", minter, sequence.oidc_services), "", query
            )
        else:
            raise ReplayError(String(file, ": step ", n, ": no call named ", step.call))
        var code = answer[0]
        var got = answer[1].copy()
        var at = String(file, ": step ", n, " (", step.call, " at ", step.at_secs, ")")
        if not step.expect_status:
            raise ReplayError(String(at, ": no expect_status"))
        var want_status = step.expect_status.value()
        if step.call == "status":
            if not step.expect_body and len(step.expect_contains) == 0:
                raise ReplayError(String(at, ": a status step has neither expect_body nor expect_contains"))
        elif not step.expect_body:
            raise ReplayError(String(at, ": no expect_body"))
        if code != want_status:
            differences.append(
                Difference(file, n, step.call, String(at, ": status ", code, ", recorded ", want_status, ": ", got))
            )
        if step.expect_body:
            var want = step.expect_body.value().replace(String(COMMIT_MARKER), rig.api.coordinator.core.commit)
            if got != want:
                differences.append(
                    Difference(
                        file, n, step.call, String(at, ": body (status ", code, ")\n  ", got, "\nrecorded\n  ", want)
                    )
                )
        for i in range(len(step.expect_contains)):
            if step.expect_contains[i] not in got:
                differences.append(
                    Difference(file, n, step.call, String(at, ": the body lacks ", step.expect_contains[i], ": ", got))
                )
        for i in range(len(step.expect_not_contains)):
            if step.expect_not_contains[i] in got:
                differences.append(
                    Difference(file, n, step.call, String(at, ": the body has ", step.expect_not_contains[i], ": ", got))
                )
    return differences^


def replay_one[
    M: CiMinter
](
    file: String, text: String, services_toml: String, services_dir: String, var minter: M
) raises ReplayError -> List[Difference]:
    """Replays the sequence `text`, named `file`, on a fresh coordinator whose rollout file is `services_toml` (or what the sequence
    names, read below `services_dir`); the differences are every answer that is not the recorded one."""
    return _replayed(file, text, services_toml, services_dir, minter)


def replay_all[
    M: CiMinter
](
    files: List[Tuple[String, String]], services_toml: String, services_dir: String, var minter: M
) raises ReplayError -> List[Difference]:
    """Replays every sequence of `files` (a name and the sequence's text), each on its own coordinator, and gathers every difference."""
    var out = List[Difference]()
    for i in range(len(files)):
        var found = _replayed(files[i][0], files[i][1], services_toml, services_dir, minter)
        for j in range(len(found)):
            out.append(found[j].copy())
    return out^


def check_changed_list(changed: List[String], sequences: List[Tuple[String, Sequence]]) raises ReplayError:
    """Whether the list `changed` agrees with what the sequences keep of kbf's answers: every name is a recorded sequence; a listed
    sequence has a step that keeps kbf's answer and each answer kept differs from this coordinator's; an unlisted sequence keeps none.
    The refusal says every disagreement, one per line."""
    var problems = List[String]()
    for i in range(len(changed)):
        var found = False
        for j in range(len(sequences)):
            if sequences[j][0] == changed[i]:
                found = True
        if not found:
            problems.append(String("CHANGED names ", changed[i], ", which is no recorded sequence"))
    for j in range(len(sequences)):
        ref stem = sequences[j][0]
        ref sequence = sequences[j][1]
        var kept = List[Int]()
        for n in range(len(sequence.steps)):
            if sequence.steps[n].keeps_kbf():
                kept.append(n)
        var listed = False
        for i in range(len(changed)):
            if changed[i] == stem:
                listed = True
        if listed and len(kept) == 0:
            problems.append(
                String(stem, " is in CHANGED but no step keeps kbf's answer (kbf_status, kbf_body or kbf_contains)")
            )
        if not listed and len(kept) > 0:
            problems.append(String(stem, " keeps kbf's answer in a step but is not in CHANGED"))
        for k in range(len(kept)):
            ref step = sequence.steps[kept[k]]
            if step.kbf_status and step.expect_status and step.kbf_status.value() == step.expect_status.value():
                problems.append(String(stem, ": step ", kept[k], ": kbf_status is the same as this coordinator's"))
            if step.kbf_body and step.expect_body and step.kbf_body.value() == step.expect_body.value():
                problems.append(String(stem, ": step ", kept[k], ": kbf_body is the same as this coordinator's"))
    if len(problems) > 0:
        var text = String()
        for i in range(len(problems)):
            if i > 0:
                text += "\n"
            text += problems[i]
        raise ReplayError(text^)
