# =============================================================================
# test_proto_map_heartbeat.mojo -- the loop's heartbeat as the protobuf
# request: each conversion on fixed inputs.
# =============================================================================
#
# The port of the request-side tests of crates/hostkeeper-link/src/
# proto_map_tests.rs (the response-side ones are in test_proto_map_reply.mojo,
# the facts, deferral and halt ones in test_proto_map_facts.mojo). The Rust
# tests compare whole messages; the generated Mojo messages have no equality,
# so each field the Rust message names is read and compared.
#
# Not ported with the capability words the first Mojo daemon does not announce:
# the BMC, serial console, health, maintenance, operator keys, prerequisites,
# ssh, remote login probe and full disk access reports (README, "Not ported").
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import ServiceName, Version
from hostkeeper_hook import Class, Phase
from hostkeeper_proto.agent import (
    FailureClass,
    FailurePhase,
    Health as PbHealth,
    Outcome as PbOutcome,
    Platform as PbPlatform,
    TrustedRootReason,
)

from hostkeeper_link.beat import (
    AGENT_NAME,
    ANNOUNCED,
    Heartbeat,
    Observed,
    Platform,
    Renewal,
    RootReason,
    ServiceFacts,
    TrustedRootFacts,
)
from hostkeeper_link.names import OrderId, Reason
from hostkeeper_link.order import DeferredReport, OrderRef, OrderResult, Outcome
from hostkeeper_link.ports import Drift, Unsendable
from hostkeeper_link.proto_map import heartbeat
from hostkeeper_link.repositories import RepositoriesReport, RepositoryRefusal
from hostkeeper_link.words import Health, Liveness
from hostkeeper_proto.agent import HeartbeatRequest, UpdateResult as PbUpdateResult


# =============================================================================
# What the tests build.
# =============================================================================


def _service(text: String) raises -> ServiceName:
    return ServiceName.parse(text)


def _version(text: String) raises -> Version:
    return Version.parse(text)


def _reason(text: String) raises -> Reason:
    return Reason.new(text)


def _facts(name: String, at: String) raises -> ServiceFacts:
    return ServiceFacts(_service(name), _version(at), Health.HEALTHY)


def _beat(platform: Platform, var services: List[ServiceFacts]) raises -> Heartbeat:
    return Heartbeat(platform, _version("0.9.0"), ANNOUNCED(), services^, UInt64(0))


def _one(var facts: ServiceFacts) raises -> Heartbeat:
    var services = List[ServiceFacts]()
    services.append(facts^)
    return _beat(Platform.LINUX_X86_64, services^)


def _verdict(target: String, outcome: Outcome) raises -> OrderResult:
    """The verdict of the order `o-9`, try 3, to `target`."""
    return OrderResult(OrderRef(OrderId.new("o-9"), UInt64(3)), _version(target), outcome)


def _sent(beat: Heartbeat) raises -> HeartbeatRequest:
    return heartbeat(beat)


def _last(var result: OrderResult) raises -> PbUpdateResult:
    """The verdict of the only service of a heartbeat that holds `result`, as the request carries it."""
    var web = _facts("web", "1.0")
    web.last_update = Optional[OrderResult](result^)
    var request = _sent(_one(web^))
    return request.services[0].last_update.value().copy()


def _refused(beat: Heartbeat) -> Optional[Unsendable]:
    try:
        _ = heartbeat(beat)
    except e:
        return Optional[Unsendable](e^)
    return Optional[Unsendable]()


def _strings_equal(a: List[String], b: List[String]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


# =============================================================================
# Tests.
# =============================================================================


# Proves the host's clock and certificate go out in `sent_unix`, `cert_not_after_unix` and `last_renew_error`, and the two the
# enrollment loop did not give are left unset. Catches the host's clock or certificate left out of the request, or put in another
# field.
def test_the_host_clock_and_certificate_go_out_in_their_fields() raises:
    var full = _beat(Platform.LINUX_X86_64, List[ServiceFacts]())
    full.sent_unix = UInt64(2000000123)
    full.renewal = Renewal(
        Optional[UInt64](UInt64(2000600000)), Optional[String]("renewal refused: host_excluded")
    )
    var request = _sent(full)
    assert_equal(request.sent_unix.value(), UInt64(2000000123))
    assert_equal(request.cert_not_after_unix.value(), UInt64(2000600000))
    assert_equal(request.last_renew_error.value(), "renewal refused: host_excluded")
    var bare = _sent(_beat(Platform.LINUX_X86_64, List[ServiceFacts]()))
    assert_equal(bare.sent_unix.value(), UInt64(0))
    assert_false(Bool(bare.cert_not_after_unix))
    assert_false(Bool(bare.last_renew_error))


# Proves each reason of the trusted root goes out as its own value with the age the report gave, a report with no reason as NONE,
# and no report as no age and UNSPECIFIED. Catches a trusted root that goes out in another field or with another reason, a root that
# needs no attention sent as unknown (or unknown as one that needs none), and an age sent for a root whose file is missing.
def test_the_trusted_root_goes_out_as_its_age_and_reason() raises:
    var ages = List[Optional[UInt64]]()
    var reasons = List[Optional[RootReason]]()
    var present = List[Bool]()
    var wanted_ages = List[Optional[UInt64]]()
    var wanted = List[Int]()
    # Stale, 91 days old.
    present.append(True)
    ages.append(Optional[UInt64](UInt64(91 * 86400)))
    reasons.append(Optional[RootReason](RootReason.STALE))
    wanted_ages.append(Optional[UInt64](UInt64(91 * 86400)))
    wanted.append(TrustedRootReason.TRUSTED_ROOT_REASON_STALE)
    # Missing, with no age.
    present.append(True)
    ages.append(Optional[UInt64]())
    reasons.append(Optional[RootReason](RootReason.MISSING))
    wanted_ages.append(Optional[UInt64]())
    wanted.append(TrustedRootReason.TRUSTED_ROOT_REASON_MISSING)
    # Unparseable, 5 seconds old.
    present.append(True)
    ages.append(Optional[UInt64](UInt64(5)))
    reasons.append(Optional[RootReason](RootReason.UNPARSEABLE))
    wanted_ages.append(Optional[UInt64](UInt64(5)))
    wanted.append(TrustedRootReason.TRUSTED_ROOT_REASON_UNPARSEABLE)
    # A root that needs no attention.
    present.append(True)
    ages.append(Optional[UInt64](UInt64(0)))
    reasons.append(Optional[RootReason]())
    wanted_ages.append(Optional[UInt64](UInt64(0)))
    wanted.append(TrustedRootReason.TRUSTED_ROOT_REASON_NONE)
    # No report of the root.
    present.append(False)
    ages.append(Optional[UInt64]())
    reasons.append(Optional[RootReason]())
    wanted_ages.append(Optional[UInt64]())
    wanted.append(TrustedRootReason.TRUSTED_ROOT_REASON_UNSPECIFIED)
    for i in range(len(wanted)):
        var one = _beat(Platform.LINUX_X86_64, List[ServiceFacts]())
        if present[i]:
            one.trusted_root = Optional[TrustedRootFacts](TrustedRootFacts(ages[i].copy(), reasons[i].copy()))
        var request = _sent(one)
        assert_equal(request.trusted_root_reason.value, wanted[i], "case " + String(i))
        assert_equal(Bool(request.trusted_root_age_secs), Bool(wanted_ages[i]), "case " + String(i))
        if wanted_ages[i]:
            assert_equal(request.trusted_root_age_secs.value(), wanted_ages[i].value())


# Proves every fact the request has a field for goes out in it, and the ones it has none for do not: the platform, the agent's name
# and version, the announced features by name, and for a service its name, version, health, running update, verdict (target,
# outcome, phase, class, reason, try, order id, forced, detail), deferral and the try its step record holds (none for a service
# whose record holds none), but not the health detail or the observer's detail. Catches a fact dropped, put in another field, or
# sent though the message has no field for it.
def test_a_heartbeat_with_every_fact_maps_to_the_request_field_for_field() raises:
    var busy = _facts("web", "1.0")
    busy.health = Health.UNHEALTHY
    busy.updating = Optional[Version](_version("2.1"))
    busy.health_detail = Optional[String]("probe refused")
    busy.observed = Optional[Observed](Observed(Liveness.STOPPED, Optional[Version](_version("1.0"))))
    var result = _verdict("2.0", Outcome.failed())
    result.phase = Optional[Phase](Phase.GATE_RELEASE)
    result.class_ = Optional[Class](Class.RELEASE)
    result.reason = Optional[Reason](_reason("drain_bound"))
    result.forced = True
    result.detail = Optional[String]("the drain took too long")
    busy.last_update = Optional[OrderResult](result^)
    busy.deferred = Optional[DeferredReport](
        DeferredReport(_version("2.2"), _reason("busy"), UInt64(90))
    )
    busy.record_try = Optional[UInt64](UInt64(4))
    var services = List[ServiceFacts]()
    services.append(busy^)
    services.append(_facts("api", "3.1"))
    var request = _sent(_beat(Platform.LINUX_ARM64, services^))

    assert_equal(request.platform.value, PbPlatform.PLATFORM_LINUX_ARM64)
    assert_equal(request.agent.value().name, String(AGENT_NAME))
    assert_equal(request.agent.value().version, "0.9.0")
    var names = List[String]()
    for feature in ANNOUNCED():
        names.append(String(feature.as_str()))
    assert_true(_strings_equal(request.features, names))
    assert_equal(len(request.features), 11)
    assert_equal(request.features[0], "deferred-v1")
    assert_equal(request.features[10], "target-v1")
    assert_equal(request.sent_unix.value(), UInt64(0))
    assert_false(Bool(request.cert_not_after_unix))
    assert_false(Bool(request.last_renew_error))
    assert_false(Bool(request.trusted_root_age_secs))
    assert_equal(request.trusted_root_reason.value, TrustedRootReason.TRUSTED_ROOT_REASON_UNSPECIFIED)
    assert_equal(len(request.installers), 0)
    assert_false(Bool(request.repositories))
    assert_false(Bool(request.facts_generation))

    assert_equal(len(request.services), 2)
    var web = request.services[0].copy()
    assert_equal(web.name, "web")
    assert_equal(web.version, "1.0")
    assert_equal(web.health.value, PbHealth.HEALTH_UNHEALTHY)
    var last = web.last_update.value().copy()
    assert_equal(last.target, "2.0")
    assert_equal(last.outcome.value, PbOutcome.OUTCOME_FAILED)
    assert_equal(last.phase.value, FailurePhase.FAILURE_PHASE_GATE_RELEASE)
    assert_equal(last.class_.value, FailureClass.FAILURE_CLASS_RELEASE)
    assert_equal(last.reason, "drain_bound")
    assert_equal(last.order_try.value(), UInt64(3))
    assert_equal(last.order_id.value(), "o-9")
    assert_true(last.forced)
    assert_equal(last.detail.value(), "the drain took too long")
    assert_false(Bool(last.started_unix))
    assert_equal(len(last.log_tail), 0)
    assert_equal(web.updating.value(), "2.1")
    var deferred = web.deferred.value().copy()
    assert_equal(deferred.target, "2.2")
    assert_equal(deferred.reason, "busy")
    assert_equal(deferred.retry_after_secs, UInt64(90))
    assert_equal(web.record_try.value(), UInt64(4))
    assert_false(Bool(web.step))
    assert_false(Bool(web.installer))
    assert_false(Bool(web.drift))
    assert_false(Bool(web.local_halt))
    assert_false(Bool(web.health_reason))
    assert_false(Bool(web.health_body))
    assert_false(Bool(web.restarts))
    assert_equal(len(web.step_secs), 0)
    assert_false(web.promotion_pending)

    var api = request.services[1].copy()
    assert_equal(api.name, "api")
    assert_equal(api.version, "3.1")
    assert_equal(api.health.value, PbHealth.HEALTH_HEALTHY)
    assert_false(Bool(api.last_update))
    assert_false(Bool(api.updating))
    assert_false(Bool(api.deferred))
    assert_false(Bool(api.record_try))


# Proves a heartbeat of a host with no service still lists them: an empty list, with the platform and agent. Catches a host with
# nothing installed sending no list, which the coordinator reads as an agent that predates lists.
def test_a_heartbeat_with_no_service_sends_an_empty_list() raises:
    var request = _sent(_beat(Platform.DARWIN_ARM64, List[ServiceFacts]()))
    assert_equal(len(request.services), 0)
    assert_equal(request.platform.value, PbPlatform.PLATFORM_DARWIN_ARM64)
    assert_true(Bool(request.agent))


# Proves each platform, health, phase, class and succeeded outcome has its own word, and a failure that reports no phase, class or
# reason sends the unspecified ones and no reason. Catches a word mapped to a neighbour's.
def test_every_platform_health_phase_and_class_maps_to_its_own_word() raises:
    var platforms = List[Platform]()
    var platform_words = List[Int]()
    platforms.append(Platform.LINUX_X86_64)
    platform_words.append(PbPlatform.PLATFORM_LINUX_X86_64)
    platforms.append(Platform.LINUX_ARM64)
    platform_words.append(PbPlatform.PLATFORM_LINUX_ARM64)
    platforms.append(Platform.DARWIN_ARM64)
    platform_words.append(PbPlatform.PLATFORM_DARWIN_ARM64)
    for i in range(len(platforms)):
        assert_equal(_sent(_beat(platforms[i], List[ServiceFacts]())).platform.value, platform_words[i])

    var healths = List[Health]()
    var health_words = List[Int]()
    healths.append(Health.HEALTHY)
    health_words.append(PbHealth.HEALTH_HEALTHY)
    healths.append(Health.UNHEALTHY)
    health_words.append(PbHealth.HEALTH_UNHEALTHY)
    healths.append(Health.ABSENT)
    health_words.append(PbHealth.HEALTH_ABSENT)
    for i in range(len(healths)):
        var web = _facts("web", "1.0")
        web.health = healths[i]
        var request = _sent(_one(web^))
        assert_equal(request.services[0].health.value, health_words[i])

    var phases = List[Phase]()
    var phase_words = List[Int]()
    phases.append(Phase.BEFORE_COMMIT)
    phase_words.append(FailurePhase.FAILURE_PHASE_BEFORE_COMMIT)
    phases.append(Phase.GATE_RELEASE)
    phase_words.append(FailurePhase.FAILURE_PHASE_GATE_RELEASE)
    phases.append(Phase.GATE_ENVIRONMENT)
    phase_words.append(FailurePhase.FAILURE_PHASE_GATE_ENVIRONMENT)
    phases.append(Phase.AFTER_COMMIT)
    phase_words.append(FailurePhase.FAILURE_PHASE_AFTER_COMMIT)
    phases.append(Phase.HALT)
    phase_words.append(FailurePhase.FAILURE_PHASE_HALT)
    for i in range(len(phases)):
        var failed = _verdict("2.0", Outcome.failed())
        failed.phase = Optional[Phase](phases[i])
        assert_equal(_last(failed^).phase.value, phase_words[i])

    var classes = List[Class]()
    var class_words = List[Int]()
    classes.append(Class.RELEASE)
    class_words.append(FailureClass.FAILURE_CLASS_RELEASE)
    classes.append(Class.ENVIRONMENT)
    class_words.append(FailureClass.FAILURE_CLASS_ENVIRONMENT)
    for i in range(len(classes)):
        var failed = _verdict("2.0", Outcome.failed())
        failed.class_ = Optional[Class](classes[i])
        assert_equal(_last(failed^).class_.value, class_words[i])

    var bare = _last(_verdict("2.0", Outcome.failed()))
    assert_equal(bare.phase.value, FailurePhase.FAILURE_PHASE_UNSPECIFIED)
    assert_equal(bare.class_.value, FailureClass.FAILURE_CLASS_UNSPECIFIED)
    assert_equal(bare.reason, "")
    assert_false(Bool(bare.detail))
    var done = _last(_verdict("2.0", Outcome.succeeded()))
    assert_equal(done.outcome.value, PbOutcome.OUTCOME_SUCCEEDED)
    assert_false(done.forced)


# Proves a deferral is reported by the service's `deferred` and not as a verdict: a deferred outcome leaves `last_update` out.
# Catches a deferral sent as an outcome the coordinator counts as a failure.
def test_a_deferred_verdict_is_not_a_last_update() raises:
    var web = _facts("web", "1.0")
    web.last_update = Optional[OrderResult](_verdict("2.0", Outcome.deferred(UInt64(30))))
    var request = _sent(_one(web^))
    assert_false(Bool(request.services[0].last_update))


# Proves a name or a version outside the wire's grammar is refused by name wherever it is: the service's name, the agent's version,
# a service's version, its running update, its verdict's target and its deferral's target. Catches a heartbeat sent without a fact
# it cannot carry, or a refusal that does not name it.
def test_a_fact_the_wire_has_no_word_for_is_refused_by_name() raises:
    var running = _facts("web", "1.0")
    running.updating = Optional[Version](_version("v2"))
    var verdict_of = _facts("web", "1.0")
    verdict_of.last_update = Optional[OrderResult](_verdict("v2", Outcome.failed()))
    var deferral = _facts("web", "1.0")
    deferral.deferred = Optional[DeferredReport](
        DeferredReport(_version("v2"), _reason("busy"), UInt64(1))
    )
    var agent = _beat(Platform.LINUX_X86_64, List[ServiceFacts]())
    agent.agent_version = _version("v2")
    var bad = List[Heartbeat]()
    bad.append(agent^)
    bad.append(_one(_facts("web", "v2")))
    bad.append(_one(running^))
    bad.append(_one(verdict_of^))
    bad.append(_one(deferral^))
    for i in range(len(bad)):
        var refused = _refused(bad[i])
        assert_true(Bool(refused), "heartbeat " + String(i) + " is mapped")
        assert_true(refused.value() == Unsendable.version("v2"))
    var named = _refused(_one(_facts("Web_1", "1.0")))
    assert_true(named.value() == Unsendable.service_name("Web_1"))


# Proves the installers of the heartbeat go out as `installers` of the request, in order, and that a heartbeat with none sends none.
# Catches the installers left out of the request, or reordered.
def test_the_installers_go_out_in_the_request() raises:
    var full = _beat(Platform.LINUX_X86_64, List[ServiceFacts]())
    full.installers.append("hostkeeper-archive")
    full.installers.append("tarball")
    var request = _sent(full)
    assert_equal(len(request.installers), 2)
    assert_equal(request.installers[0], "hostkeeper-archive")
    assert_equal(request.installers[1], "tarball")
    var none = _sent(_beat(Platform.LINUX_X86_64, List[ServiceFacts]()))
    assert_equal(len(none.installers), 0)


# Proves a service's installer goes out as `installer` of its service entry on the gRPC route when it has one and is left absent
# when it has none. Catches the installer dropped on the way to the message, or sent as an empty text for a service that has none.
def test_a_services_installer_goes_out_as_installer_when_it_has_one() raises:
    var tarball = _facts("web", "1.0")
    tarball.installer = Optional[String]("tarball")
    var services = List[ServiceFacts]()
    services.append(tarball^)
    services.append(_facts("db", "1.0"))
    var request = _sent(_beat(Platform.LINUX_X86_64, services^))
    assert_equal(request.services[0].installer.value(), "tarball")
    assert_false(Bool(request.services[1].installer))


# Proves the size measure counts a service's installer: the heartbeat that names one is longer than the same heartbeat with none by
# the text, its quotes, less the null it replaces. Catches the installer left out of the bytes the bound measures.
def test_the_size_measure_counts_a_services_installer() raises:
    var plain = _one(_facts("web", "1.0"))
    var named = plain.copy()
    named.services[0].installer = Optional[String]("tarball")
    assert_equal(named.encoded_len() - plain.encoded_len(), String("tarball").byte_length() + 2 - String("null").byte_length())


def _drifting(found: Optional[String], recorded: Optional[String]) raises -> Optional[String]:
    """The drift a heartbeat of one service with that drift sends, as `found|recorded` with `-` for an absent string,
    or `none` when the request carries no drift."""
    var one = _facts("web", "1.0")
    one.drift = Optional[Drift](Drift(found.copy(), recorded.copy()))
    var request = _sent(_one(one^))
    var drift = request.services[0].drift.copy()
    if not drift:
        return Optional[String]()
    var seen = drift.value().copy()
    var text = String("")
    text += seen.found.value().copy() if seen.found else String("-")
    text += "|"
    text += seen.recorded.value().copy() if seen.recorded else String("-")
    return Optional[String](text^)


# Proves a service's drift goes out as `drift` with its strings as they are, a drift with one string absent keeps it absent (`found`
# absent: the package is not installed), a service with no drift sends none, and a drift with a string outside the grammar of a
# package version (empty, 129 bytes, a space) is sent as none while the heartbeat still goes out. Catches a drift left out of the
# beat, an absent string sent as an empty one, a bad version sent to a coordinator that shows it, or a bad drift that refuses the
# beat.
def test_a_services_drift_goes_out_when_its_strings_are_package_versions() raises:
    var none = Optional[String]()
    assert_equal(_drifting(Optional[String]("2:1.0~rc1-1"), Optional[String]("1.0-1")).value(), "2:1.0~rc1-1|1.0-1")
    assert_equal(_drifting(none, Optional[String]("1.0-1")).value(), "-|1.0-1")
    var longest = String("")
    for _ in range(128):
        longest += "9"
    assert_equal(_drifting(Optional[String](longest), none).value(), longest + "|-")
    var too_long = longest + "9"
    assert_false(Bool(_drifting(Optional[String](""), none)))
    assert_false(Bool(_drifting(Optional[String](too_long), none)))
    assert_false(Bool(_drifting(none, Optional[String]("1 0"))))
    assert_false(Bool(_drifting(Optional[String]("2.0"), Optional[String]("1/0"))))
    var plain = _sent(_one(_facts("web", "1.0")))
    assert_false(Bool(plain.services[0].drift))


# Proves the repositories report goes out as `repositories` field for field, with its refusal when it has one and without when it
# has none, and that a heartbeat with no report leaves the field absent (not an empty report). Catches a report dropped, a refusal
# lost, or an absent report sent as an empty one.
def test_the_repositories_report_goes_out_as_its_field() raises:
    var digest_ab = String("")
    var digest_cd = String("")
    for _ in range(32):
        digest_ab += "ab"
        digest_cd += "cd"
    var withit = _beat(Platform.LINUX_X86_64, List[ServiceFacts]())
    withit.repositories = Optional[RepositoriesReport](
        RepositoriesReport(
            UInt64(4),
            digest_ab.copy(),
            Optional[RepositoryRefusal](
                RepositoryRefusal(UInt64(5), digest_cd.copy(), String("the keyring lacks the fingerprint"))
            ),
        )
    )
    var report = _sent(withit).repositories.value().copy()
    assert_equal(report.generation, UInt64(4))
    assert_equal(report.digest, digest_ab)
    var refusal = report.refused.value().copy()
    assert_equal(refusal.generation, UInt64(5))
    assert_equal(refusal.digest, digest_cd)
    assert_equal(refusal.reason, "the keyring lacks the fingerprint")

    withit.repositories = Optional[RepositoriesReport](RepositoriesReport(UInt64(0), String(""), None))
    var empty = _sent(withit).repositories.value().copy()
    assert_equal(empty.generation, UInt64(0))
    assert_equal(empty.digest, "")
    assert_false(Bool(empty.refused))

    withit.repositories = Optional[RepositoriesReport]()
    assert_false(Bool(_sent(withit).repositories))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
