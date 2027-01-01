# =============================================================================
# test_job_server.mojo -- the coordinator's turns that read the job server, and the hosts it finds refusing.
# =============================================================================
#
# Ports the tests of crates/hostkeeper-coordinator/src/job_server_tests.rs that run the alert flow over a coordinator:
# `a_host_refusing_for_provider_down_for_15_minutes_is_an_alert_until_it_takes_a_job`,
# `an_idle_host_with_no_jobs_waiting_raises_nothing`, `a_failed_read_keeps_the_runs_as_they_were` and, in place of
# `the_loop_reads_at_once_and_every_minute_and_never_without_an_address`, a test of `tick`. The coordinator is the groups' rig,
# its clock the manual clock, and the stand-in job server is `FakeFetch`, which answers what it is told and keeps the addresses
# it was asked for; what goes on the wire is in test_job_server_read.mojo.
#
# The Rust tests list the alert through `Alerts.List`: the alert and its message are step H12's, so these tests read the hosts
# that stand (`refusing_hosts`) and the facts of their alerts (`placements.refusing_hosts`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_groups.job_server import READ_EVERY_SECS, read_job_server, refusing_hosts, tick
from hostkeeper_coordinator_groups.metrics_url import MetricsUrl
from hostkeeper_coordinator_groups.placements import DEFAULT_REFUSES_JOBS_SECS
from hostkeeper_coordinator_groups.placements import refusing_hosts as alerts_of
from hostkeeper_coordinator_groups.seams import ReadError
from hostkeeper_coordinator_groups.testing import FakeFetch, GroupsRig, hear

comptime WINDOW = 900
comptime URL = "http://192.0.2.5:9100/metrics"


def mac_1(refused: Int, booked: Int) -> String:
    """The metrics of a job server whose host `mac-1` has `refused` provider-down refusals, `booked` millicores booked and the
    provider tierstore down."""
    return (
        'js_placement_refusals_total{host="mac-1",reason="provider-down"} '
        + String(refused)
        + "\n"
        + 'js_host_cpu_booked_millicores{host="mac-1"} '
        + String(booked)
        + "\n"
        + 'js_host_memory_booked_bytes{host="mac-1"} 0\n'
        + 'js_host_providers_down{host="mac-1",provider="tierstore"} 1\n'
    )


def reading_rig() raises -> GroupsRig:
    """A coordinator that heard `mac-1` at 1000 s and reads the job server at `URL`."""
    var rig = GroupsRig()
    rig.c = rig.c^.with_job_server(Optional[MetricsUrl](MetricsUrl.parse(String(URL))), WINDOW)
    hear(rig, "mac-1")
    return rig^


def read_at(rig: GroupsRig, mut fetch: FakeFetch, text: String, at: Int) raises:
    """Reads the stand-in serving `text` at `at` seconds of the rig's clock: one host is listed."""
    rig.at(at)
    fetch.serve(text)
    assert_equal(read_job_server(rig.c, fetch, MetricsUrl.parse(String(URL))), 1)


def standing(rig: GroupsRig) raises -> Int:
    """How many hosts the coordinator finds refusing, as the alerts of `host_refuses_jobs` of the heard ones."""
    var runs = refusing_hosts(rig.c)
    return len(alerts_of(rig.c.core.fleet_state().fleet, runs, rig.c.core.now()))


# Proves: a host the coordinator heard, which the stand-in job server refuses jobs for provider-down at every read with nothing
# booked on it, raises no alert for 15 minutes of the clock and one `host_refuses_jobs` at the read that completes them: the
# host, the provider down, the time and the refusals, with the reason provider-down and the second its run began; and the
# host's next placement (something booked at the next read) ends it.
# Catches: a host that refuses every job for hours and nobody is told (the four Macs whose trees mount was gone), an alert raised
# early, and one that outlives the host's next placement.
def test_a_host_refusing_for_provider_down_for_15_minutes_is_an_alert_until_it_takes_a_job() raises:
    var rig = reading_rig()
    var fetch = FakeFetch()
    var at = 1000
    while at <= 1900:
        read_at(rig, fetch, mac_1(7 * (at - 1000), 0), at)
        at += 60
    assert_equal(standing(rig), 0)
    read_at(rig, fetch, mac_1(7 * 960, 0), 1960)
    var runs = refusing_hosts(rig.c)
    var found = alerts_of(rig.c.core.fleet_state().fleet, runs, rig.c.core.now())
    assert_equal(len(found), 1)
    assert_equal(found[0].host, "mac-1")
    assert_equal(found[0].reason, "provider-down")
    assert_equal(found[0].count, 6720)
    assert_equal(found[0].minutes, 15)
    assert_equal(found[0].since_unix, 1_800_000_000 + 1060)
    assert_equal(len(found[0].down), 1)
    assert_equal(found[0].down[0], "tierstore")
    read_at(rig, fetch, mac_1(7 * 960, 1000), 2020)
    assert_equal(standing(rig), 0)
    for i in range(len(fetch.urls)):
        assert_equal(fetch.urls[i], URL)


# Proves: an idle host the coordinator heard, with no job waiting for it (the stand-in's refusal counter the same at every read,
# nothing booked), raises nothing over two hours of reads.
# Catches: an alert on a host that takes no job only because none is asked of it.
def test_an_idle_host_with_no_jobs_waiting_raises_nothing() raises:
    var rig = reading_rig()
    var fetch = FakeFetch()
    var at = 1000
    while at <= 8200:
        read_at(rig, fetch, mac_1(12, 0), at)
        at += 60
    assert_equal(standing(rig), 0)


# Proves: a read that fails changes nothing: a host's run stands as the last read left it, and the next good read counts what
# grew meanwhile, so the host stands at the read that completes its window.
# Catches: a failed read taken as no host refusing, which would end the run and hide the host for another 15 minutes.
def test_a_failed_read_keeps_the_runs_as_they_were() raises:
    var rig = reading_rig()
    var fetch = FakeFetch()
    read_at(rig, fetch, mac_1(0, 0), 1000)
    read_at(rig, fetch, mac_1(7, 0), 1060)
    rig.at(1500)
    fetch.fail(ReadError.status(503))
    var failure = Optional[ReadError]()
    var url = MetricsUrl.parse(String(URL))
    try:
        _ = read_job_server(rig.c, fetch, url)
    except e:
        failure = Optional[ReadError](e.copy())
    assert_true(failure.value() == ReadError.status(503))
    read_at(rig, fetch, mac_1(70, 0), 1960)
    assert_equal(standing(rig), 1)


# Proves: a text that is not UTF-8 is `NOT_TEXT` and takes nothing; a tick reads the address the coordinator holds, once per
# call, and a read that failed is no stop of the next one; without an address a tick never dials; a host the job server names by
# no host id is left out of the hosts that stand.
# Catches: a loop that reads once and stops, stops at a failure, or reads a job server no one named.
def test_a_tick_reads_the_address_and_never_without_one() raises:
    var rig = reading_rig()
    var fetch = FakeFetch()
    fetch.serve(mac_1(0, 0))
    tick(rig.c, fetch)
    assert_equal(len(fetch.urls), 1)
    fetch.fail(ReadError.status(500))
    tick(rig.c, fetch)
    assert_equal(len(fetch.urls), 2)
    fetch.serve(mac_1(0, 0))
    tick(rig.c, fetch)
    assert_equal(len(fetch.urls), 3)
    assert_equal(READ_EVERY_SECS, 60)

    var bytes = List[UInt8]()
    bytes.append(0xFF)
    fetch.serve_bytes(bytes^)
    var url = MetricsUrl.parse(String(URL))
    var failure = Optional[ReadError]()
    try:
        _ = read_job_server(rig.c, fetch, url)
    except e:
        failure = Optional[ReadError](e.copy())
    assert_true(failure.value() == ReadError(ReadError.NOT_TEXT))

    var silent = GroupsRig()
    var quiet = FakeFetch()
    quiet.serve(mac_1(0, 0))
    tick(silent.c, quiet)
    assert_equal(len(quiet.urls), 0)

    # A job server's host that is no host id is no host the coordinator can know.
    var odd = reading_rig()
    var other = FakeFetch()
    var at = 1000
    while at <= 1960:
        other.serve('js_placement_refusals_total{host="not a host",reason="cpu"} ' + String(at) + "\n")
        odd.at(at)
        _ = read_job_server(odd.c, other, url)
        at += 60
    assert_equal(len(odd.c.placements.standing()), 1)
    assert_equal(len(refusing_hosts(odd.c)), 0)
    assert_equal(DEFAULT_REFUSES_JOBS_SECS, 900)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
