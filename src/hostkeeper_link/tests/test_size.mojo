# =============================================================================
# test_size.mojo -- the bound of a heartbeat: the service limit and the 16 KiB.
# =============================================================================
#
# The port of crates/hostkeeper-link/tests/heartbeat/size.rs and of the size-measure tests of
# the Rust proto_map tests (a service's installer is counted). Not ported: the Rust test of the
# Remote Login probe (`a_remote_login_probe_over_the_bound_is_dropped_first_and_alone`), which
# belongs to a cut port. The loop halves of `a_heartbeat_still_too_big_is_refused_logged_and_not_sent`
# and `a_heartbeat_over_the_service_limit_is_refused_not_truncated` (the loop makes no call and
# logs why) are in the loop's test files; the halves that need no loop (what `fit` raises, with its
# text) are here under the same names. `a_service_restarts_counts_toward_the_bound` has no Rust
# counterpart: it holds the restarts, which the Rust crate counted through its health module.
#
# In Rust `DROP_ORDER` has seven groups; the five that exist here are the second to the last
# of them, so the indices of the Rust test shift by two.
# =============================================================================

from hostkeeper_config import ServiceName, Version
from hostkeeper_proto.host_health import ServiceRestarts
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_link.beat import (
    DROP_ORDER,
    Fitted,
    Heartbeat,
    MAX_HEARTBEAT_BYTES,
    MAX_SERVICES_PER_HEARTBEAT,
    Observed,
    OptionalFact,
    Platform,
    ServiceFacts,
    fit,
)
from hostkeeper_link.names import OrderId, Reason
from hostkeeper_link.order import DeferredReport, OrderRef, OrderResult, Outcome
from hostkeeper_link.ports import Drift, Oversize
from hostkeeper_link.words import ANNOUNCED, Health, Liveness


def _version(text: String) raises -> Version:
    return Version.parse(text)


def _required(name: String, detail_len: Int) raises -> ServiceFacts:
    """The facts that are never dropped, with a verdict whose detail is `detail_len` bytes."""
    var result = OrderResult(OrderRef(OrderId.new("o-1"), 1), _version("2.0"), Outcome.failed())
    result.detail = Optional[String](String("d") * detail_len)
    return ServiceFacts(
        ServiceName.parse(name),
        _version("1.0"),
        Health.HEALTHY,
        updating=Optional[Version](_version("2.0")),
        last_update=Optional[OrderResult](result^),
    )


def _observed() raises -> Optional[Observed]:
    return Optional[Observed](Observed(Liveness.RUNNING, Optional[Version](_version("1.0"))))


def _report() raises -> Optional[DeferredReport]:
    return Optional[DeferredReport](DeferredReport(_version("2.0"), Reason.new("drain_bound"), 60))


def _with_optional(var facts: ServiceFacts, health_len: Int) raises -> ServiceFacts:
    """`facts` with every optional fact, the health detail `health_len` bytes."""
    facts.health_detail = Optional[String](String("h") * health_len)
    facts.deferred = _report()
    facts.observed = _observed()
    return facts^


def _with_log_tail(var facts: ServiceFacts) -> ServiceFacts:
    """`facts` whose verdict carries the end of a hook's standard error."""
    if facts.last_update:
        facts.last_update.value().log_tail.append("GET /readyz: 503")
        facts.last_update.value().log_tail.append("cache lock held")
    return facts^


def _beat(var services: List[ServiceFacts]) raises -> Heartbeat:
    return Heartbeat(Platform.LINUX_X86_64, _version("0.9.0"), ANNOUNCED(), services^, 0)


def _one(var facts: ServiceFacts) raises -> Heartbeat:
    var services = List[ServiceFacts]()
    services.append(facts^)
    return _beat(services^)


def _sized(detail: String) raises -> Int:
    var facts = _required("x", 0)
    facts.health_detail = Optional[String](detail)
    return _one(facts^).encoded_len()


def _fit_error(var beat: Heartbeat) raises -> Oversize:
    """What `fit` refuses `beat` with; raises when it fits."""
    try:
        _ = fit(beat^)
    except e:
        return e.copy()
    raise Error("it fits")


def _same_dropped(fitted: Fitted, expected: List[OptionalFact]) -> Bool:
    if len(fitted.dropped) != len(expected):
        return False
    for i in range(len(expected)):
        if fitted.dropped[i] != expected[i]:
            return False
    return True


def _drops(*facts: OptionalFact) -> List[OptionalFact]:
    var out = List[OptionalFact]()
    for fact in facts:
        out.append(fact)
    return out^


# Proves a fact is dropped out of the documented order, no required fact (the service, its version, health and running
# update, the verdict) is dropped, a heartbeat loses no more than it had to, and one over the bound is refused. Three sizes: one
# that fits once the health detail is gone, one that fits only once every optional fact is gone, and one that does not fit.
# Catches a fact dropped out of order, a required fact dropped, a heartbeat that lost more than it had to, and one sent over the
# bound.
def test_heartbeat_over_16_kib_drops_optional_facts_first_in_order_and_refuses_if_still_too_big() raises:
    assert_equal(MAX_HEARTBEAT_BYTES, 16 * 1024)

    # Within the bound: nothing is dropped.
    var small = _one(_with_optional(_required("x", 10), 10))
    var fitted = fit(small.copy())
    assert_true(fitted.beat == small)
    assert_equal(len(fitted.dropped), 0)

    # Over it by the health detail alone: only that is dropped (it holds no health body to drop).
    var whole = _with_optional(_required("x", 0), MAX_HEARTBEAT_BYTES)
    var kept = whole.copy()
    kept.health_detail = None
    fitted = fit(_one(whole^))
    assert_true(fitted.beat == _one(kept^))
    assert_true(_same_dropped(fitted, _drops(OptionalFact.HEALTH_DETAIL)))

    # The bytes of the required facts, and what the observer's detail adds to them.
    var base = _one(_required("x", 0)).encoded_len()
    var with_observed = _required("x", 0)
    with_observed.observed = _observed()
    var observer = _one(with_observed^).encoded_len() - base
    assert_true(observer >= 2)

    # Required facts that fit only without the observer's detail: everything optional goes.
    var pad = MAX_HEARTBEAT_BYTES - base - observer // 2
    fitted = fit(_one(_with_optional(_required("x", pad), 100)))
    # It holds no health body: that group is passed over, and so is the log tail.
    assert_true(
        _same_dropped(
            fitted, _drops(OptionalFact.HEALTH_DETAIL, OptionalFact.DEFERRAL_DETAIL, OptionalFact.OBSERVER_DETAIL)
        )
    )
    assert_true(fitted.beat == _one(_required("x", pad)))
    assert_equal(fitted.beat.encoded_len(), MAX_HEARTBEAT_BYTES - observer // 2)

    # Required facts one byte over the bound: refused, never cut.
    pad = MAX_HEARTBEAT_BYTES - base + 1
    var refused = _fit_error(_one(_with_optional(_required("x", pad), 100)))
    assert_true(refused == Oversize.bytes(MAX_HEARTBEAT_BYTES + 1))


# Proves the end of a failed step's standard error is dropped after the other optional facts (it says why the update failed),
# kept in a heartbeat that fits once every other optional fact is gone, and dropped, listed, from one that fits only without
# it, keeping the rest of the verdict. Catches a log tail dropped before the other optional facts, or kept in a heartbeat over
# the bound, or dropped when within it.
def test_the_log_tail_of_an_update_is_dropped_last() raises:
    var base = _one(_required("x", 0)).encoded_len()
    var tail = _one(_with_log_tail(_required("x", 0))).encoded_len() - base
    var with_observed = _required("x", 0)
    with_observed.observed = _observed()
    var observer = _one(with_observed^).encoded_len() - base

    # Fits with the lines once the observer's detail is gone.
    var pad = MAX_HEARTBEAT_BYTES - base - tail - observer // 2
    var fitted = fit(_one(_with_optional(_with_log_tail(_required("x", pad)), 100)))
    assert_true(
        _same_dropped(
            fitted, _drops(OptionalFact.HEALTH_DETAIL, OptionalFact.DEFERRAL_DETAIL, OptionalFact.OBSERVER_DETAIL)
        )
    )
    assert_true(fitted.beat == _one(_with_log_tail(_required("x", pad))))

    # Fits only without the lines.
    pad = MAX_HEARTBEAT_BYTES - base - tail // 2
    fitted = fit(_one(_with_optional(_with_log_tail(_required("x", pad)), 100)))
    assert_true(
        _same_dropped(
            fitted,
            _drops(
                OptionalFact.HEALTH_DETAIL,
                OptionalFact.DEFERRAL_DETAIL,
                OptionalFact.OBSERVER_DETAIL,
                OptionalFact.UPDATE_LOG_TAIL,
            ),
        )
    )
    assert_equal(len(fitted.beat.services[0].last_update.value().log_tail), 0)
    assert_true(fitted.beat == _one(_required("x", pad)))


# Proves a heartbeat still too big is refused with the length it has and the words the loop logs: no optional fact is left to
# drop. (The loop makes no call and logs this line: the loop's test files hold that half.) Catches a heartbeat over the bound
# sent anyway, or refused without a word.
def test_a_heartbeat_still_too_big_is_refused_logged_and_not_sent() raises:
    var result = OrderResult(OrderRef(OrderId.new("o-1"), 1), _version("2.0"), Outcome.failed())
    result.detail = Optional[String](String("d") * MAX_HEARTBEAT_BYTES)
    var facts = ServiceFacts(
        ServiceName.parse("x"), _version("1.0"), Health.HEALTHY, last_update=Optional[OrderResult](result^)
    )
    var refused = _fit_error(_one(facts^))
    assert_equal(refused.kind, Oversize.BYTES)
    assert_true(refused.len > MAX_HEARTBEAT_BYTES)
    assert_equal(
        "error: the heartbeat is not sent: " + String(refused),
        "error: the heartbeat is not sent: it is "
        + String(refused.len)
        + " bytes with every optional fact dropped, more than 16384",
    )


# Proves a heartbeat that lists more than the limit is refused, not cut to its first services, and one at the limit is kept
# whole. (The loop's half, that it makes no call, is in the loop's test files.) Catches a heartbeat that lists the first
# services and leaves the others out, or that refuses one at the limit.
def test_a_heartbeat_over_the_service_limit_is_refused_not_truncated() raises:
    var services = List[ServiceFacts]()
    for n in range(MAX_SERVICES_PER_HEARTBEAT + 1):
        services.append(
            ServiceFacts(ServiceName.parse("s" + String(n)), _version("1.0"), Health.HEALTHY)
        )
    var refused = _fit_error(_beat(services.copy()))
    assert_true(refused == Oversize.services(17))
    assert_equal(String(refused), "it lists 17 services, more than 16")

    _ = services.pop()
    var fitted = fit(_beat(services^))
    assert_equal(len(fitted.beat.services), MAX_SERVICES_PER_HEARTBEAT)
    assert_equal(len(fitted.dropped), 0)


# Proves the bound is exact (a heartbeat of exactly 16384 bytes is sent whole), dropping stops as soon as the heartbeat fits
# (the observer's detail is kept when dropping the deferral detail is enough), bytes are counted as bytes (an escaped quote is
# two, an e with an acute accent two), and a group is dropped from every service at once. Catches a bound off by one, a drop
# that goes on after the heartbeat fits, bytes counted as characters, and a group dropped from one service only.
def test_the_bound_is_exact_and_dropping_stops_as_soon_as_the_heartbeat_fits() raises:
    var base = _one(_required("x", 0)).encoded_len()
    var exact = _one(_required("x", MAX_HEARTBEAT_BYTES - base))
    assert_equal(exact.encoded_len(), MAX_HEARTBEAT_BYTES)
    var fitted = fit(exact.copy())
    assert_true(fitted.beat == exact)
    assert_equal(len(fitted.dropped), 0)

    # Fits once the deferral detail is gone, with the observer's detail kept.
    var observed_only = _required("x", 0)
    observed_only.observed = _observed()
    var pad = MAX_HEARTBEAT_BYTES - _one(observed_only^).encoded_len()
    fitted = fit(_one(_with_optional(_required("x", pad), 10)))
    assert_true(_same_dropped(fitted, _drops(OptionalFact.HEALTH_DETAIL, OptionalFact.DEFERRAL_DETAIL)))
    var kept = _required("x", pad)
    kept.observed = _observed()
    assert_true(fitted.beat == _one(kept^))
    assert_equal(fitted.beat.encoded_len(), MAX_HEARTBEAT_BYTES)

    # Bytes of the JSON text: escapes and multibyte characters count as what they take.
    var plain = String("")
    var sized_plain = _sized(plain)
    assert_equal(_sized(String('"') * 10) - sized_plain, 20)
    assert_equal(_sized(String(chr(0xE9)) * 10) - sized_plain, 20)
    assert_equal(_sized(String("a") * 10) - sized_plain, 10)

    # Several services: each group goes from every service at once.
    var many = List[ServiceFacts]()
    for n in range(16):
        many.append(_with_optional(_required("s" + String(n), 0), MAX_HEARTBEAT_BYTES // 16))
    fitted = fit(_beat(many^))
    assert_true(_same_dropped(fitted, _drops(OptionalFact.HEALTH_DETAIL)))
    for i in range(len(fitted.beat.services)):
        assert_false(Bool(fitted.beat.services[i].health_detail))
        assert_true(Bool(fitted.beat.services[i].deferred))
        assert_true(Bool(fitted.beat.services[i].observed))


# Proves the installers count toward the heartbeat's bound as the trusted root does: a heartbeat whose only excess is its
# installers is refused with the length it has with them, and the same heartbeat with none fits. Catches installers sent on the
# gRPC route that the bound never measured, so a heartbeat over the coordinator's limit leaves the host.
def test_installers_count_toward_the_bound() raises:
    var plain = _one(_required("web", 0))
    assert_equal(len(fit(plain.copy()).dropped), 0)
    var crowded = plain.copy()
    crowded.installers.append(String("i") * MAX_HEARTBEAT_BYTES)
    var counted = crowded.encoded_len()
    assert_equal(counted, plain.encoded_len() + MAX_HEARTBEAT_BYTES + 18)
    assert_true(_fit_error(crowded^) == Oversize.bytes(counted))


# Proves a service's drift counts toward the bound: a drift adds the bytes of its strings, none adds nothing, and a heartbeat
# whose only excess is a drift is refused with the length it has with it (the drift is not one of the facts dropped to fit).
# Catches a drift sent on the gRPC route that the bound never measured, so a heartbeat over the coordinator's limit leaves the
# host.
def test_a_drift_counts_toward_the_bound() raises:
    var plain = _one(_required("web", 0))
    var drifting = plain.copy()
    drifting.services[0].drift = Optional[Drift](Drift(Optional[String]("2.0"), None))
    assert_equal(
        drifting.encoded_len(), plain.encoded_len() + String(',"drift":{"found":"2.0","recorded":null}').byte_length()
    )
    var crowded = plain.copy()
    crowded.services[0].drift = Optional[Drift](Drift(Optional[String](String("f") * MAX_HEARTBEAT_BYTES), None))
    var counted = crowded.encoded_len()
    assert_true(_fit_error(crowded^) == Oversize.bytes(counted))


# Proves the size measure counts a service's installer: the heartbeat that names one is longer than the same heartbeat with
# none by the text, its quotes, less the `null` it replaces. Catches the installer left out of the bytes the bound measures.
def test_the_size_measure_counts_a_services_installer() raises:
    var plain = _one(_required("web", 0))
    var named = plain.copy()
    named.services[0].installer = Optional[String]("tarball")
    assert_equal(named.encoded_len() - plain.encoded_len(), String("tarball").byte_length() + 2 - String("null").byte_length())


# Proves a service's restarts count toward the bound, and are dropped with the health body, first of the optional groups and
# listed only when the heartbeat holds one of them. Catches restarts that the bound never measured, kept in a heartbeat over the
# bound, or a group listed that the heartbeat did not hold.
def test_a_service_restarts_counts_toward_the_bound() raises:
    var plain = _one(_required("web", 0))
    var counted = plain.copy()
    counted.services[0].restarts = Optional[ServiceRestarts](ServiceRestarts(2, 1, "failed", None))
    var added = String(
        ',"restarts":{"count":2,"exit_status":null,"last_result":"failed","recent":1}'
    ).byte_length()
    assert_equal(counted.encoded_len(), plain.encoded_len() + added)

    var crowded = plain.copy()
    crowded.services[0].restarts = Optional[ServiceRestarts](
        ServiceRestarts(1, 1, String("r") * MAX_HEARTBEAT_BYTES, Optional[Int32](Int32(1)))
    )
    var fitted = fit(crowded^)
    assert_true(_same_dropped(fitted, _drops(OptionalFact.SERVICE_HEALTH_BODY)))
    assert_false(Bool(fitted.beat.services[0].restarts))
    assert_true(fitted.beat == plain)

    var body = plain.copy()
    body.services[0].health_body = Optional[String](String("b") * MAX_HEARTBEAT_BYTES)
    fitted = fit(body^)
    assert_true(_same_dropped(fitted, _drops(OptionalFact.SERVICE_HEALTH_BODY)))
    assert_true(fitted.beat == plain)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
