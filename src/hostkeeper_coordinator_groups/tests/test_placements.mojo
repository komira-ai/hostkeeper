# =============================================================================
# test_placements.mojo -- the job server's metrics read by host, and the run of reads in which a host refuses its jobs.
# =============================================================================
#
# Ports `the_three_families_are_read_by_host_and_nothing_else`, `a_malformed_line_is_passed_over_and_an_odd_count_is_0`,
# `a_host_refusing_for_provider_down_stands_after_15_minutes_and_not_before`, `an_idle_host_with_no_jobs_waiting_never_stands`,
# `the_next_placement_ends_it_and_a_new_run_needs_a_whole_window`,
# `stillness_ends_a_run_only_after_a_window_and_never_one_that_stands`, `a_restarted_counter_and_a_new_reason_count_whole`,
# `a_host_no_longer_listed_is_forgotten` and `the_providers_down_are_those_of_the_last_grown_read` of
# crates/hostkeeper-coordinator/src/placements_tests.rs. Every read is at an explicit second of a clock that is only a number.
# The alert tests of that file (`the_alert_names_the_provider_down_and_how_long`, `the_alert_names_the_reason_of_the_most_refusals`
# and `a_host_the_coordinator_has_not_heard_raises_nothing`) are in test_placements_hosts.mojo, over the facts of the alert, whose
# text is step H12's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_decide.ordered import pair_key

from hostkeeper_coordinator_groups.metrics_text import Reading, parse
from hostkeeper_coordinator_groups.placements import Placements, Standing

comptime WINDOW = 900
comptime UNIX: UInt64 = 1_800_000_000


def metrics(host: String, reason: String, refused: UInt64, booked: UInt64) -> String:
    """The metrics of a job server whose host `host` has `refused` refusals of `reason` and `booked` millicores booked."""
    return (
        String("# HELP js_placement_refusals_total Refusals of a host to a queued job.\n")
        + "# TYPE js_placement_refusals_total counter\n"
        + 'js_placement_refusals_total{host="'
        + host
        + '",reason="'
        + reason
        + '"} '
        + String(refused)
        + "\n"
        + "# TYPE js_host_cpu_booked_millicores gauge\n"
        + 'js_host_cpu_booked_millicores{host="'
        + host
        + '"} '
        + String(booked)
        + "\n"
        + 'js_host_memory_booked_bytes{host="'
        + host
        + '"} 0\n'
    )


def read(placements: Placements, text: String, at: Int):
    """`placements` after a read of `text` at `at` seconds of the clock."""
    placements.read(parse(text), at, UNIX + UInt64(at))


def standing(placements: Placements) -> List[String]:
    """The hosts that stand, by name."""
    var out = List[String]()
    var held = placements.standing()
    for i in range(len(held)):
        out.append(held[i].host.copy())
    return out^


def refusing_until(placements: Placements, last: Int):
    """`mac-1` refusing for provider-down with nothing booked: a read every 60 s from 0 to `last`, its refusals growing by 7
    at each."""
    var at = 0
    while at <= last:
        read(placements, metrics("mac-1", "provider-down", UInt64(7 * at), 0), at)
        at += 60


def test_the_three_families_are_read_by_host_and_nothing_else() raises:
    # Proves: the three families are read by host (the refusals by reason, a host with anything booked, the providers down), a
    # label value's escapes are read, every host they name is listed, and comments, blank lines, other families and samples
    # lacking a label they need are passed over.
    # Catches: a reading that takes another family's host as a refusal, misreads an escaped label, or counts a host of a zero
    # booking as booked.
    var text = String(
        "# HELP js_placement_refusals_total Refusals.\n"
        "\n"
        'js_placement_refusals_total{host="mac-1",reason="provider-down"} 4210\n'
        'js_placement_refusals_total{ host = "mac-1" , reason="cpu" } 3 1800000000000\n'
        'js_placement_refusals_total{host="a\\"b\\\\c\\nd",reason="cpu"} 1\n'
        'js_placement_refusals_total{reason="cpu"} 9\n'
        "js_placement_refusals_total 5\n"
        'js_placement_refusals_total{host="mac-9"} 9\n'
        'js_host_cpu_booked_millicores{host="mac-1"} 0\n'
        'js_host_memory_booked_bytes{host="mac-1"} 0\n'
        'js_host_cpu_booked_millicores{host="node-1"} 0\n'
        'js_host_memory_booked_bytes{host="node-1"} 1048576\n'
        'js_host_cpu_booked_millicores{host="node-2"} 1500\n'
        'js_host_providers_down{host="mac-1",provider="tierstore"} 1\n'
        'js_host_providers_down{host="mac-1",provider="lfs"} 0\n'
        'js_host_providers_down{host="mac-2"} 1\n'
        'js_job_placements_total{host="node-3"} 12\n'
        'js_jobs{state="queued"} 40\n'
        "js_placement_refusals_total 5\n"
    )
    var reading = parse(text)
    var odd = String('a"b\\c\nd')
    assert_equal(len(reading.refusals), 3)
    assert_equal(reading.refusals.get(pair_key(odd, "cpu")).value(), 1)
    assert_equal(reading.refusals.get(pair_key("mac-1", "cpu")).value(), 3)
    assert_equal(reading.refusals.get(pair_key("mac-1", "provider-down")).value(), 4210)
    assert_equal(len(reading.booked), 2)
    assert_true(reading.booked.contains("node-1"))
    assert_true(reading.booked.contains("node-2"))
    assert_equal(len(reading.listed), 4)
    assert_true(reading.listed.contains(odd))
    assert_true(reading.listed.contains("mac-1"))
    assert_true(reading.listed.contains("node-1"))
    assert_true(reading.listed.contains("node-2"))
    assert_equal(len(reading.down), 1)
    var down = reading.down.get("mac-1").value().copy()
    assert_equal(len(down), 1)
    assert_true(down.contains("tierstore"))


def test_a_malformed_line_is_passed_over_and_an_odd_count_is_0() raises:
    # Proves: a line that is no sample is passed over, whatever is wrong with it: no value, a value that is no number, a label
    # with no `=`, a label value with no opening or closing quote, an escape at the end of the line, a name alone; and a count
    # that is negative, not a number or infinite is 0.
    # Catches: a malformed line that stops the read or is taken as a refusal of some host, and a counter's odd value read as a
    # huge count.
    var text = String(
        'js_placement_refusals_total{host="h1",reason="cpu"}\n'
        'js_placement_refusals_total{host="h2",reason="cpu"} many\n'
        'js_placement_refusals_total{host"h3",reason="cpu"} 1\n'
        'js_placement_refusals_total{host=h4,reason="cpu"} 1\n'
        'js_placement_refusals_total{host="h5,reason="cpu" 1\n'
        'js_placement_refusals_total{host="h6\\\n'
        'js_placement_refusals_total{host="h7\n'
        "js_placement_refusals_total\n"
        'js_placement_refusals_total{host="n1",reason="cpu"} -4\n'
        'js_placement_refusals_total{host="n2",reason="cpu"} NaN\n'
        'js_placement_refusals_total{host="n3",reason="cpu"} +Inf\n'
        'js_placement_refusals_total{host="n4",reason="cpu"} 12.0\n'
    )
    var reading = parse(text)
    assert_equal(len(reading.refusals), 4)
    assert_equal(reading.refusals.key_at(0), pair_key("n1", "cpu"))
    assert_equal(reading.refusals.value_at(0), 0)
    assert_equal(reading.refusals.key_at(1), pair_key("n2", "cpu"))
    assert_equal(reading.refusals.value_at(1), 0)
    assert_equal(reading.refusals.key_at(2), pair_key("n3", "cpu"))
    assert_equal(reading.refusals.value_at(2), 0)
    assert_equal(reading.refusals.key_at(3), pair_key("n4", "cpu"))
    assert_equal(reading.refusals.value_at(3), 12)


def test_a_host_refusing_for_provider_down_stands_after_15_minutes_and_not_before() raises:
    # Proves: a host whose refusals grow by provider-down at every read with nothing booked stands once they have grown over
    # the whole window (15 minutes of the clock: from the first read that found them grown, at 60 s, to the read at 960 s), and
    # not one read before.
    # Catches: a host raised before its 15 minutes, or never; and a first read that counts what the job server counted before
    # the coordinator looked.
    var placements = Placements(WINDOW)
    refusing_until(placements, 900)
    assert_equal(len(standing(placements)), 0)
    read(placements, metrics("mac-1", "provider-down", UInt64(7 * 960), 0), 960)
    var held = placements.standing()
    assert_equal(len(held), 1)
    assert_equal(held[0].host, "mac-1")
    var run = held[0].refusing.copy()
    assert_equal(run.since, 60)
    assert_equal(run.since_unix, UNIX + 60)
    assert_equal(run.last_refused, 960)
    assert_equal(len(run.refusals), 1)
    assert_equal(run.refusals.get("provider-down").value(), 7 * 960)
    assert_equal(len(run.down), 0)


def test_an_idle_host_with_no_jobs_waiting_never_stands() raises:
    # Proves: an idle host with no jobs waiting for it (its refusal counter the same at every read, nothing booked) never
    # stands, over two hours of reads.
    # Catches: an alert on a host that is idle only because nothing asks for it.
    var placements = Placements(WINDOW)
    var at = 0
    while at <= 7200:
        read(placements, metrics("node-1", "cpu", 31, 0), at)
        at += 60
    assert_equal(len(standing(placements)), 0)


def test_the_next_placement_ends_it_and_a_new_run_needs_a_whole_window() raises:
    # Proves: a host that stands stops standing at the first read that finds something booked on it (its next placement);
    # refusing again after that, it stands only after another whole window.
    # Catches: an alert that outlives the host's next placement, and a run that keeps its old start after a placement.
    var placements = Placements(WINDOW)
    refusing_until(placements, 960)
    assert_equal(standing(placements)[0], "mac-1")
    read(placements, metrics("mac-1", "provider-down", UInt64(7 * 960), 2000), 1020)
    assert_equal(len(standing(placements)), 0)
    var at = 1080
    while at <= 1920:
        read(placements, metrics("mac-1", "provider-down", UInt64(7 * at), 0), at)
        at += 60
    assert_equal(len(standing(placements)), 0)
    read(placements, metrics("mac-1", "provider-down", UInt64(7 * 1980), 0), 1980)
    var held = standing(placements)
    assert_equal(len(held), 1)
    assert_equal(held[0], "mac-1")


def test_stillness_ends_a_run_only_after_a_window_and_never_one_that_stands() raises:
    # Proves: before a run has lasted the window, reads that find the refusals still end it only once they span a whole window
    # (no job waits for the host any more); a stillness shorter than that keeps the run's start. Once a run stands, stillness
    # never ends it: only a placement does.
    # Catches: a run reset by one read that missed a placement pass, a run that joins two bursts an hour apart into one, and an
    # alert that clears when the queue empties while the host still takes nothing.
    var placements = Placements(WINDOW)
    read(placements, metrics("h", "provider-down", 0, 0), 0)
    read(placements, metrics("h", "provider-down", 5, 0), 60)
    read(placements, metrics("h", "provider-down", 5, 0), 900)
    read(placements, metrics("h", "provider-down", 9, 0), 960)
    var gap = standing(placements)
    assert_equal(len(gap), 1)
    assert_equal(gap[0], "h")

    var other = Placements(WINDOW)
    read(other, metrics("h", "provider-down", 0, 0), 0)
    read(other, metrics("h", "provider-down", 5, 0), 60)
    read(other, metrics("h", "provider-down", 5, 0), 960)
    read(other, metrics("h", "provider-down", 9, 0), 1020)
    assert_equal(len(standing(other)), 0)
    read(other, metrics("h", "provider-down", 12, 0), 1920)
    assert_equal(len(standing(other)), 1)
    read(other, metrics("h", "provider-down", 12, 0), 9000)
    assert_equal(len(standing(other)), 1)


def test_a_restarted_counter_and_a_new_reason_count_whole() raises:
    # Proves: a counter lower than at the last read is a job server that restarted, and its whole value was counted since; a
    # counter of a reason the last read had not is new since it; both count toward the run, by reason.
    # Catches: a restart of the job server read as no refusal (a host whose counter went from 900 to 4 looks idle), and a new
    # reason's count lost.
    var placements = Placements(WINDOW)
    read(placements, metrics("h", "provider-down", 900, 0), 0)
    read(placements, metrics("h", "provider-down", 4, 0), 60)
    var both = metrics("h", "provider-down", 10, 0) + 'js_placement_refusals_total{host="h",reason="cpu"} 2\n'
    read(placements, both, 960)
    var held = placements.standing()
    assert_equal(len(held), 1)
    var refusals = held[0].refusing.refusals.copy()
    assert_equal(len(refusals), 2)
    assert_equal(refusals.key_at(0), "cpu")
    assert_equal(refusals.value_at(0), 2)
    assert_equal(refusals.key_at(1), "provider-down")
    assert_equal(refusals.value_at(1), 10)


def test_a_host_no_longer_listed_is_forgotten() raises:
    # Proves: a host the job server no longer names in any family is forgotten, standing or not.
    # Catches: an alert that stays for good on a host the job server retired.
    var placements = Placements(WINDOW)
    refusing_until(placements, 960)
    assert_equal(len(standing(placements)), 1)
    read(placements, metrics("node-1", "cpu", 0, 0), 1020)
    assert_equal(len(standing(placements)), 0)


def _down(providers: List[String], refused: UInt64) -> String:
    var text = metrics("mac-1", "provider-down", refused, 0)
    for i in range(len(providers)):
        text += 'js_host_providers_down{host="mac-1",provider="' + providers[i] + '"} 1\n'
    return text^


def test_the_providers_down_are_those_of_the_last_grown_read() raises:
    # Proves: the providers down are those of the last read that found the refusals grown.
    # Catches: an alert naming a provider that came back, or none of those down.
    var placements = Placements(WINDOW)
    var lfs = List[String]()
    lfs.append("lfs")
    var both = List[String]()
    both.append("lfs")
    both.append("tierstore")
    var tier = List[String]()
    tier.append("tierstore")
    read(placements, _down(lfs, 0), 0)
    read(placements, _down(both, 5), 60)
    read(placements, _down(tier, 9), 960)
    var held = placements.standing()
    assert_equal(len(held), 1)
    var down = held[0].refusing.down.copy()
    assert_equal(len(down), 1)
    assert_true(down.contains("tierstore"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
