# =============================================================================
# test_health.mojo -- `/healthz` and `/readyz`: liveness, readiness, the one reason token, `Serving` and what it shares.
# =============================================================================
#
# Proves that health.mojo keeps what crates/hostkeeper-coordinator/src/health_tests.rs pins of the answer, the verdicts and `Serving`.
#
# Ports, under their Rust names: `a_serving_coordinator_on_a_store_that_takes_writes_is_200_ok`,
# `each_state_that_is_not_serving_is_503_with_its_one_reason_token`, `each_verdict_has_its_status_and_token`,
# `a_drained_coordinator_is_503_draining_whatever_else_holds`, `healthz_is_liveness_and_readyz_is_readiness_in_every_state`,
# `a_probe_answered_after_the_stop_is_told_draining` (the verdict is taken when the request is answered: here, through a copy of
# `Serving` made before the drain) and `any_other_path_or_method_is_404`.
# Differences: `health_answer` answers `none` for every path and method that is not a probe (GET or HEAD of `/healthz` or `/readyz`): the
# `404 not_found` and the connection that answers one request and closes (`a_connection_answers_one_request_and_is_closed`), the patience
# of an idle connection, the cap of connections, and `drain_on` are the listener's and the program's (steps H9's listener tests and H14), not
# this file's. A HEAD is answered as a GET (the listener leaves the body out). "Writes nothing" is `fake.commits()` and
# `len(fake.audit())` unchanged, as the Rust reads `fake.commits()` and `fake.audit()`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_store.backend import Health
from hostkeeper_coordinator_store.fake import Fake

from hostkeeper_coordinator_api.health import Serving, health_answer, liveness, verdict
from hostkeeper_coordinator_api.testing import ApiRig
from hostkeeper_coordinator_api.types import ApiResponse

comptime _TEXT = "text/plain; charset=utf-8"


def _ask(core: Core[Fake], serving: Serving, method: String, path: String) raises -> ApiResponse:
    """The probe's answer; raises when the function says it is not a probe."""
    var answered = health_answer(rig.api.coordinator.core, serving, method, path)
    if not answered:
        raise Error(String("no health answer for ", method, " ", path))
    return answered.take()


def _says(response: ApiResponse, status: Int, body: String) -> Bool:
    return response.status == status and response.text() == body


def _ready(core: Core[Fake], serving: Serving, method: String = "GET") raises -> ApiResponse:
    return _ask(core, serving, method, "/readyz")


# Catches: a healthy coordinator a probe reads as down, a body that says more than `ok`, an answer a cache in front of the probe could
# serve stale, and an answer that writes.
def test_a_serving_coordinator_on_a_store_that_takes_writes_is_200_ok() raises:
    """Proves: a serving coordinator answers GET and HEAD of `/healthz` and `/readyz` 200 `ok`, plain text, `no-store`, and writes nothing."""
    var rig = ApiRig()
    var serving = Serving()
    serving.set()
    var commits = rig.fake.commits()
    var lines = len(rig.fake.audit())
    var response = _ask(rig.api.coordinator.core, serving, "GET", "/healthz")
    assert_equal(response.status, 200)
    assert_equal(response.text(), "ok")
    assert_equal(response.header("content-type").value(), String(_TEXT))
    assert_equal(response.header("cache-control").value(), "no-store")
    var head = _ask(rig.api.coordinator.core, serving, "HEAD", "/healthz")
    assert_true(_says(head, 200, "ok"))
    assert_true(_says(_ready(rig.api.coordinator.core, serving), 200, "ok"))
    assert_equal(String(verdict(rig.api.coordinator.core, serving).token()), "ok")
    assert_equal(rig.fake.commits(), commits)
    assert_equal(len(rig.fake.audit()), lines)


# Catches: a coordinator that cannot write read as healthy, a reason token other than these or with more beside it, a start read as a
# store failure, a recovery the probe never sees.
def test_each_state_that_is_not_serving_is_503_with_its_one_reason_token() raises:
    """Proves: `/readyz` is 503 `starting` before `set` (even with the store lost), 503 `store_unreachable` after `set` with the store lost (GET and HEAD), 200 `ok` when it is back."""
    var rig = ApiRig()
    var serving = Serving()
    assert_true(_says(_ready(rig.api.coordinator.core, serving), 503, "starting"))
    rig.fake.set_health(Health.LOST)
    assert_true(_says(_ready(rig.api.coordinator.core, serving), 503, "starting"))
    serving.set()
    assert_true(_says(_ready(rig.api.coordinator.core, serving), 503, "store_unreachable"))
    assert_true(_says(_ready(rig.api.coordinator.core, serving, "HEAD"), 503, "store_unreachable"))
    rig.fake.set_health(Health.UP)
    assert_true(_says(_ready(rig.api.coordinator.core, serving), 200, "ok"))


# Catches: a verdict whose status or token differs from the design's table.
def test_each_verdict_has_its_status_and_token() raises:
    """Proves: the four verdicts are (200, ok), (503, starting), (503, store_unreachable) and (503, draining) in token and status."""
    var rig = ApiRig()
    var serving = Serving()
    var starting = verdict(rig.api.coordinator.core, serving)
    assert_equal(String(starting.token()), "starting")
    assert_equal(starting.status(), 503)
    serving.set()
    var ok = verdict(rig.api.coordinator.core, serving)
    assert_equal(String(ok.token()), "ok")
    assert_equal(ok.status(), 200)
    rig.fake.set_health(Health.LOST)
    var lost = verdict(rig.api.coordinator.core, serving)
    assert_equal(String(lost.token()), "store_unreachable")
    assert_equal(lost.status(), 503)
    serving.drain()
    var draining = verdict(rig.api.coordinator.core, serving)
    assert_equal(String(draining.token()), "draining")
    assert_equal(draining.status(), 503)
    assert_true(ok != starting and ok != lost and ok != draining and starting != lost and lost != draining)


# Catches: a draining coordinator that a store coming back, or a `set` made late, turns into `ok` again, so a load balancer sends
# traffic to a process that is stopping.
def test_a_drained_coordinator_is_503_draining_whatever_else_holds() raises:
    """Proves: after `drain` `/readyz` is 503 `draining` when never set, when serving, when the store is lost, for HEAD too, and a later `set` or a store that is back does not bring 200 back."""
    var rig = ApiRig()
    var commits = rig.fake.commits()
    var lines = len(rig.fake.audit())
    var never_set = Serving()
    never_set.drain()
    assert_true(_says(_ready(rig.api.coordinator.core, never_set), 503, "draining"))
    assert_true(_says(_ready(rig.api.coordinator.core, never_set, "HEAD"), 503, "draining"))
    var serving = Serving()
    serving.set()
    serving.drain()
    assert_true(_says(_ready(rig.api.coordinator.core, serving), 503, "draining"))
    rig.fake.set_health(Health.LOST)
    assert_true(_says(_ready(rig.api.coordinator.core, serving), 503, "draining"))
    assert_true(_says(_ready(rig.api.coordinator.core, serving, "HEAD"), 503, "draining"))
    rig.fake.set_health(Health.UP)
    serving.set()
    assert_true(_says(_ready(rig.api.coordinator.core, serving), 503, "draining"))
    assert_true(serving.is_draining())
    assert_true(serving.is_set())
    assert_equal(rig.fake.commits(), commits)
    assert_equal(len(rig.fake.audit()), lines)
    assert_false(Bool(health_answer(rig.api.coordinator.core, serving, "GET", "/v1/status")))


# Catches: a liveness probe that fails when the store is down (which would restart a coordinator that only waits for its store) or
# when the process drains, and a readiness probe that does not.
def test_healthz_is_liveness_and_readyz_is_readiness_in_every_state() raises:
    """Proves: for GET and HEAD, `/healthz` is [503 starting, 200 ok, 200 ok, 200 ok] and `/readyz` is [503 starting, 200 ok, 503 store_unreachable, 503 draining] across start, set, store lost, drain."""
    var methods = List[String]()
    methods.append("GET")
    methods.append("HEAD")
    for m in range(len(methods)):
        var method = methods[m]
        var rig = ApiRig()
        var serving = Serving()
        var live_status = List[Int]()
        var live_body = List[String]()
        var ready_status = List[Int]()
        var ready_body = List[String]()
        for step in range(4):
            if step == 1:
                serving.set()
            elif step == 2:
                rig.fake.set_health(Health.LOST)
            elif step == 3:
                serving.drain()
            var live = _ask(rig.api.coordinator.core, serving, method, "/healthz")
            var ready = _ask(rig.api.coordinator.core, serving, method, "/readyz")
            live_status.append(live.status)
            live_body.append(live.text())
            ready_status.append(ready.status)
            ready_body.append(ready.text())
        assert_equal(live_status[0], 503)
        assert_equal(live_body[0], "starting")
        for step in range(1, 4):
            assert_equal(live_status[step], 200)
            assert_equal(live_body[step], "ok")
        assert_equal(ready_status[0], 503)
        assert_equal(ready_body[0], "starting")
        assert_equal(ready_status[1], 200)
        assert_equal(ready_body[1], "ok")
        assert_equal(ready_status[2], 503)
        assert_equal(ready_body[2], "store_unreachable")
        assert_equal(ready_status[3], 503)
        assert_equal(ready_body[3], "draining")
        # Another method of either path is not a probe.
        assert_false(Bool(health_answer(rig.api.coordinator.core, serving, "POST", "/healthz")))
        assert_false(Bool(health_answer(rig.api.coordinator.core, serving, "POST", "/readyz")))


# Catches: a verdict taken when the connection is accepted, so a probe that connected before the stop and sends its request after it is
# told `ok` by a coordinator that is draining.
def test_a_probe_answered_after_the_stop_is_told_draining() raises:
    """Proves: a copy of `Serving` made before `drain` answers `/readyz` 200 `ok` before it and 503 `draining` after it; a copy made after says `draining` too."""
    var rig = ApiRig()
    var serving = Serving()
    serving.set()
    var connected_before = serving.copy()
    assert_true(_says(_ready(rig.api.coordinator.core, connected_before), 200, "ok"))
    serving.drain()
    assert_true(_says(_ready(rig.api.coordinator.core, connected_before), 503, "draining"))
    var connected_after = serving.copy()
    assert_true(_says(_ready(rig.api.coordinator.core, connected_after), 503, "draining"))


# Catches: a probe path that is answered under another method or a look-alike path, which would make the health listener a second
# surface to attack.
def test_any_other_path_or_method_is_404() raises:
    """Proves: `health_answer` is none (the listener's `404 not_found`) for POST, PUT, DELETE, PATCH and OPTIONS of `/healthz` and for the paths `/`, `/healthz/`, `/HEALTHZ`, `/healthz/more`, `/health`, `/v1/status`, `/v1/operator`, `/ui/` (store lost), and for HEAD of `/v1/status`."""
    var rig = ApiRig()
    rig.fake.set_health(Health.LOST)
    var serving = Serving()
    serving.set()
    for method in ["POST", "PUT", "DELETE", "PATCH", "OPTIONS"]:
        assert_false(Bool(health_answer(rig.api.coordinator.core, serving, String(method), "/healthz")))
        assert_false(Bool(health_answer(rig.api.coordinator.core, serving, String(method), "/readyz")))
    for path in ["/", "/healthz/", "/HEALTHZ", "/healthz/more", "/health", "/v1/status", "/v1/operator", "/ui/"]:
        assert_false(Bool(health_answer(rig.api.coordinator.core, serving, "GET", String(path))))
        assert_false(Bool(health_answer(rig.api.coordinator.core, serving, "HEAD", String(path))))


# Catches: a `Serving` whose copies do not share what the program sets, so the listener never sees the program's `set`.
def test_serving_copies_share_state_and_only_move_forward() raises:
    """Proves: new. `set` and `drain` made on one copy are seen by the other; `liveness` ignores the drain; a `set` after a drain leaves it draining; `is_set` is false only while starting."""
    var serving = Serving()
    var copy = serving.copy()
    assert_false(serving.is_set())
    assert_false(serving.is_draining())
    assert_equal(String(liveness(copy).token()), "starting")
    serving.set()
    assert_true(copy.is_set())
    assert_false(copy.is_draining())
    assert_equal(String(liveness(copy).token()), "ok")
    copy.drain()
    assert_true(serving.is_draining())
    assert_true(serving.is_set())
    assert_equal(String(liveness(serving).token()), "ok")
    serving.set()
    assert_true(copy.is_draining())
    var fresh = Serving()
    fresh.set()
    fresh.set()
    assert_true(fresh.is_set())
    assert_false(fresh.is_draining())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
