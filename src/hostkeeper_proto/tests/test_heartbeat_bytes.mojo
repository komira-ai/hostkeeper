# =============================================================================
# test_heartbeat_bytes.mojo: a heartbeat encodes, through komira's proto_codec,
# to the bytes prost writes for it in Rust, and a heartbeat with fields this
# schema does not have reads as the heartbeat without them.
#
# The fixture is crates/hostkeeper-proto/tests/fixtures/agent_wire.hex, which
# the Rust tests of crates/hostkeeper-proto/tests/agent_wire.rs hold prost to:
# so this heartbeat, as a Mojo daemon sends it, is the one a Rust daemon sends,
# byte for byte, and a heartbeat a newer daemon sends is read by this one as the Rust
# coordinator reads it.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from proto_codec import decode_proto, encode_proto

from hostkeeper_proto.agent import (
    AgentInfo,
    CommitState,
    FailureClass,
    FailurePhase,
    FullDiskAccess,
    Health,
    HeartbeatRequest,
    Outcome,
    Platform,
    RepositoriesReport,
    ServiceBeat,
    SshReport,
    StepRun,
    TrustedRootReason,
    UpdateResult,
)

comptime GOLDEN = "golden/agent_wire.hex"


@fieldwise_init
struct _Entry(Copyable, Movable):
    """One entry of the fixture: its name and its bytes."""

    var name: String
    var bytes: List[UInt8]


def _hex_digit(c: UInt8) raises -> Int:
    var n = Int(c)
    if n >= ord("0") and n <= ord("9"):
        return n - ord("0")
    if n >= ord("a") and n <= ord("f"):
        return n - ord("a") + 10
    if n >= ord("A") and n <= ord("F"):
        return n - ord("A") + 10
    raise Error(String("not a hex digit: ") + chr(n))


def _golden(path: String) raises -> List[_Entry]:
    """The entries of the fixture `path`, as crates/hostkeeper-proto reads it
    (tests/agent_wire.rs): an entry starts at a line `Name:`, the hex pairs
    after the colon and on the lines below it, up to the next entry, are its
    bytes, and what follows `#` on a line is a comment."""
    var text: String
    with open(path, "r") as f:
        text = f.read()
    var b = text.as_bytes()
    var n = len(b)
    var entries = List[_Entry]()
    var i = 0
    while i < n:
        var end = i
        while end < n and Int(b[end]) != ord("\n"):
            end += 1
        var stop = i
        while stop < end and Int(b[stop]) != ord("#"):
            stop += 1
        var start = i
        for k in range(i, stop):
            if Int(b[k]) == ord(":"):
                var name = String()
                for c in range(i, k):
                    if Int(b[c]) != ord(" "):
                        name += chr(Int(b[c]))
                entries.append(_Entry(name^, List[UInt8]()))
                start = k + 1
                break
        var high = -1
        for k in range(start, stop):
            var c = Int(b[k])
            if c == ord(" ") or c == ord("\t") or c == ord("\r"):
                if high >= 0:
                    raise Error(String("half a byte in ") + path)
                continue
            if len(entries) == 0:
                raise Error(String("bytes before the first entry of ") + path)
            if high < 0:
                high = _hex_digit(b[k])
            else:
                entries[len(entries) - 1].bytes.append(UInt8(high * 16 + _hex_digit(b[k])))
                high = -1
        if high >= 0:
            raise Error(String("half a byte in ") + path)
        i = end + 1
    return entries^


def _entry(name: String) raises -> List[UInt8]:
    var entries = _golden(GOLDEN)
    for i in range(len(entries)):
        if entries[i].name == name:
            return entries[i].bytes.copy()
    raise Error(String("no entry ") + name + " in " + GOLDEN)


def _strings(a: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    return out^


def _service() -> ServiceBeat:
    """The service of the entry `HeartbeatRequest`: `hello` at 2.0, healthy,
    whose update to 2.1 failed before its commit."""
    var step_secs = Dict[String, UInt64]()
    step_secs["prepare"] = 3
    return ServiceBeat(
        String("hello"),  # name
        String("2.0"),  # version
        Health(Health.HEALTH_HEALTHY),
        Optional[UpdateResult](
            UpdateResult(
                String("2.1"),  # target
                Outcome(Outcome.OUTCOME_FAILED),
                FailurePhase(FailurePhase.FAILURE_PHASE_BEFORE_COMMIT),
                FailureClass(FailureClass.FAILURE_CLASS_RELEASE),
                String("hook_failed"),  # reason
                None,  # started_unix
                Optional[UInt64](2),  # order_try
                Optional[String]("o-1"),  # order_id
                True,  # forced
                None,  # detail
                _strings("exit 1"),  # log_tail
            )
        ),
        Optional[String]("2.1"),  # updating
        Optional[StepRun](StepRun(String("verify"), UInt32(2), None)),
        CommitState(CommitState.COMMIT_STATE_UNCOMMITTED),
        step_secs^,
        True,  # promotion_pending
        None,  # deferred
        None,  # pinned
        None,  # record_try
        Optional[String]("deb"),  # installer
        None,  # drift
        None,  # local_halt
        None,  # health_reason
        None,  # health_body
        None,  # restarts
    )


def _heartbeat() -> HeartbeatRequest:
    """The heartbeat of the entry `HeartbeatRequest`, as the Rust test builds
    it: every field without presence of its own set to a value other than its
    default."""
    var features = List[String]()
    features.append("halt-v1")
    features.append("forced-v1")
    var services = List[ServiceBeat]()
    services.append(_service())
    return HeartbeatRequest(
        Platform(Platform.PLATFORM_LINUX_X86_64),
        Optional[AgentInfo](AgentInfo(String("hostkeeper"), String("1.4.0"))),
        features^,
        services^,
        Optional[UInt64](1800000000),  # sent_unix
        Optional[UInt64](1800604800),  # cert_not_after_unix
        None,  # last_renew_error
        Optional[UInt64](30),  # trusted_root_age_secs
        TrustedRootReason(TrustedRootReason.TRUSTED_ROOT_REASON_NONE),
        _strings("deb"),  # installers
        Optional[RepositoriesReport](RepositoriesReport(UInt64(3), String("sha256:ab"), None)),
        Optional[UInt64](7),  # facts_generation
        None,  # remote_login_probe
        None,  # operator_keys
        None,  # prerequisites
        Optional[SshReport](
            SshReport(UInt64(2), String("applied"), _strings("SHA256:hostkey"), String("ok"))
        ),
        None,  # bmc
        None,  # maintenance
        FullDiskAccess(FullDiskAccess.FULL_DISK_ACCESS_NOT_APPLICABLE),
        None,  # serial_console
        None,  # health
    )


def _assert_is_the_heartbeat(decoded: HeartbeatRequest) raises:
    """Asserts that `decoded` holds every field of `_heartbeat()`."""
    assert_equal(decoded.platform.value, Platform.PLATFORM_LINUX_X86_64)
    assert_equal(decoded.agent.value().name, "hostkeeper")
    assert_equal(decoded.agent.value().version, "1.4.0")
    assert_equal(len(decoded.features), 2)
    assert_equal(decoded.features[0], "halt-v1")
    assert_equal(decoded.features[1], "forced-v1")
    assert_equal(len(decoded.services), 1)
    var service = decoded.services[0].copy()
    assert_equal(service.name, "hello")
    assert_equal(service.version, "2.0")
    assert_equal(service.health.value, Health.HEALTH_HEALTHY)
    var last = service.last_update.value().copy()
    assert_equal(last.target, "2.1")
    assert_equal(last.outcome.value, Outcome.OUTCOME_FAILED)
    assert_equal(last.phase.value, FailurePhase.FAILURE_PHASE_BEFORE_COMMIT)
    assert_equal(last.class_.value, FailureClass.FAILURE_CLASS_RELEASE)
    assert_equal(last.reason, "hook_failed")
    assert_false(Bool(last.started_unix))
    assert_equal(last.order_try.value(), UInt64(2))
    assert_equal(last.order_id.value(), "o-1")
    assert_true(last.forced)
    assert_false(Bool(last.detail))
    assert_equal(len(last.log_tail), 1)
    assert_equal(last.log_tail[0], "exit 1")
    assert_equal(service.updating.value(), "2.1")
    assert_equal(service.step.value().name, "verify")
    assert_equal(service.step.value().attempt, UInt32(2))
    assert_equal(service.commit.value, CommitState.COMMIT_STATE_UNCOMMITTED)
    assert_equal(len(service.step_secs), 1)
    assert_equal(service.step_secs["prepare"], UInt64(3))
    assert_true(service.promotion_pending)
    assert_equal(service.installer.value(), "deb")
    assert_equal(decoded.sent_unix.value(), UInt64(1800000000))
    assert_equal(decoded.cert_not_after_unix.value(), UInt64(1800604800))
    assert_false(Bool(decoded.last_renew_error))
    assert_equal(decoded.trusted_root_age_secs.value(), UInt64(30))
    assert_equal(decoded.trusted_root_reason.value, TrustedRootReason.TRUSTED_ROOT_REASON_NONE)
    assert_equal(len(decoded.installers), 1)
    assert_equal(decoded.installers[0], "deb")
    assert_equal(decoded.repositories.value().generation, UInt64(3))
    assert_equal(decoded.repositories.value().digest, "sha256:ab")
    assert_equal(decoded.facts_generation.value(), UInt64(7))
    assert_false(Bool(decoded.prerequisites))
    assert_equal(decoded.ssh.value().applied_generation, UInt64(2))
    assert_equal(decoded.ssh.value().state, "applied")
    assert_equal(decoded.ssh.value().host_key_fingerprints[0], "SHA256:hostkey")
    assert_equal(decoded.ssh.value().detail, "ok")
    assert_equal(decoded.full_disk_access.value, FullDiskAccess.FULL_DISK_ACCESS_NOT_APPLICABLE)
    assert_false(Bool(decoded.health))


def test_a_heartbeat_is_the_rust_bytes() raises:
    assert_equal(encode_proto(_heartbeat()), _entry("HeartbeatRequest"))


def test_the_rust_heartbeat_reads_back() raises:
    _assert_is_the_heartbeat(decode_proto[HeartbeatRequest](_entry("HeartbeatRequest")))


def test_unknown_fields_of_every_wire_type_are_skipped() raises:
    # Fields 99 to 102 (varint, length-delimited, 64-bit, 32-bit) at the top,
    # in `agent` (between its two fields) and at the end of the service.
    var with_unknown = _entry("HeartbeatRequestUnknownFields")
    var plain = _entry("HeartbeatRequest")
    assert_true(len(with_unknown) > len(plain))
    var decoded = decode_proto[HeartbeatRequest](with_unknown^)
    _assert_is_the_heartbeat(decoded)
    # Nothing of the unknown fields is kept: the heartbeat writes the bytes
    # of the one without them.
    assert_equal(encode_proto(decoded), plain)


def main() raises:
    test_a_heartbeat_is_the_rust_bytes()
    test_the_rust_heartbeat_reads_back()
    test_unknown_fields_of_every_wire_type_are_skipped()
    print("test_heartbeat_bytes: PASS")
