//! What the job server's metrics say of each host ([`parse`]), the run of reads in which a host
//! refuses the jobs that wait for it ([`Placements`]), and the alert of a host whose run stands
//! ([`refusing_hosts`]). Every read is at an explicit second of a fake clock.

use std::collections::{BTreeMap, BTreeSet};
use std::time::Duration;

use hostkeeper_wire::HostId;

use super::{Placements, Reading, Refusing, parse, refusing_hosts};
use crate::alerts::{Alert, Kind, Said, Subject};
use crate::fleet::{Fleet, QUIET_START};
use crate::testutil::{LEGACY, beat, id, native, role, secs};

/// The window of the tests: the default, 15 minutes.
const WINDOW: Duration = Duration::from_secs(900);

/// The unix second of the clock's 0.
const UNIX: u64 = 1_800_000_000;

/// The metrics of a job server whose host `host` has `refused` refusals of `reason` and
/// `booked` millicores booked, the way the job server writes them.
fn metrics(host: &str, reason: &str, refused: u64, booked: u64) -> String {
    format!(
        "# HELP js_placement_refusals_total Refusals of a host to a queued job.\n\
         # TYPE js_placement_refusals_total counter\n\
         js_placement_refusals_total{{host=\"{host}\",reason=\"{reason}\"}} {refused}\n\
         # TYPE js_host_cpu_booked_millicores gauge\n\
         js_host_cpu_booked_millicores{{host=\"{host}\"}} {booked}\n\
         js_host_memory_booked_bytes{{host=\"{host}\"}} 0\n"
    )
}

/// `placements` after a read of `text` at `at` seconds of the clock.
fn read(placements: &Placements, text: &str, at: u64) {
    placements.read(&parse(text), secs(at), UNIX + at);
}

/// The hosts that stand, by name.
fn standing(placements: &Placements) -> Vec<String> {
    let standing = placements.standing().into_iter();
    standing.map(|(host, _)| host).collect()
}

/// `mac-1` refusing for provider-down with nothing booked: a read every 60 s from 0 to `last`, its
/// refusals growing by 7 at each.
fn refusing_until(placements: &Placements, last: u64) {
    for at in (0..=last).step_by(60) {
        read(
            placements,
            &metrics("mac-1", "provider-down", 7 * at, 0),
            at,
        );
    }
}

/// Proves: the three families are read by host (the refusals by reason, a host with anything
/// booked, the providers down), a label value's escapes are read, every host they name is listed,
/// and comments, blank lines, other families and samples lacking a label they need are passed
/// over.
/// Catches: a reading that takes another family's host as a refusal, misreads an escaped label,
/// or counts a host of a zero booking as booked.
#[test]
fn the_three_families_are_read_by_host_and_nothing_else() {
    let text = "# HELP js_placement_refusals_total Refusals.\n\
        \n\
        js_placement_refusals_total{host=\"mac-1\",reason=\"provider-down\"} 4210\n\
        js_placement_refusals_total{ host = \"mac-1\" , reason=\"cpu\" } 3 1800000000000\n\
        js_placement_refusals_total{host=\"a\\\"b\\\\c\\nd\",reason=\"cpu\"} 1\n\
        js_placement_refusals_total{reason=\"cpu\"} 9\n\
        js_placement_refusals_total 5\n\
        js_placement_refusals_total{host=\"mac-9\"} 9\n\
        js_host_cpu_booked_millicores{host=\"mac-1\"} 0\n\
        js_host_memory_booked_bytes{host=\"mac-1\"} 0\n\
        js_host_cpu_booked_millicores{host=\"node-1\"} 0\n\
        js_host_memory_booked_bytes{host=\"node-1\"} 1048576\n\
        js_host_cpu_booked_millicores{host=\"node-2\"} 1500\n\
        js_host_providers_down{host=\"mac-1\",provider=\"tierstore\"} 1\n\
        js_host_providers_down{host=\"mac-1\",provider=\"lfs\"} 0\n\
        js_host_providers_down{host=\"mac-2\"} 1\n\
        js_job_placements_total{host=\"node-3\"} 12\n\
        js_jobs{state=\"queued\"} 40\n\
        js_placement_refusals_total 5\n";
    let reading = parse(text);
    let refusals: BTreeMap<(String, String), u64> = [
        (("a\"b\\c\nd", "cpu"), 1),
        (("mac-1", "cpu"), 3),
        (("mac-1", "provider-down"), 4210),
    ]
    .into_iter()
    .map(|((host, reason), count)| ((host.to_owned(), reason.to_owned()), count))
    .collect();
    let names = |hosts: &[&str]| -> BTreeSet<String> {
        hosts.iter().map(|host| (*host).to_owned()).collect()
    };
    assert_eq!(
        reading,
        Reading {
            refusals,
            booked: names(&["node-1", "node-2"]),
            listed: names(&["a\"b\\c\nd", "mac-1", "node-1", "node-2"]),
            down: [("mac-1".to_owned(), names(&["tierstore"]))].into(),
        }
    );
}

/// Proves: a line that is no sample is passed over, whatever is wrong with it: no value, a value
/// that is no number, a label with no `=`, a label value with no opening or closing quote, an
/// escape at the end of the line, a name alone; and a count that is negative, not a number or
/// infinite is 0.
/// Catches: a malformed line that stops the read or is taken as a refusal of some host, and a
/// counter's odd value read as a huge count.
#[test]
fn a_malformed_line_is_passed_over_and_an_odd_count_is_0() {
    let text = "js_placement_refusals_total{host=\"h1\",reason=\"cpu\"}\n\
        js_placement_refusals_total{host=\"h2\",reason=\"cpu\"} many\n\
        js_placement_refusals_total{host\"h3\",reason=\"cpu\"} 1\n\
        js_placement_refusals_total{host=h4,reason=\"cpu\"} 1\n\
        js_placement_refusals_total{host=\"h5,reason=\"cpu\" 1\n\
        js_placement_refusals_total{host=\"h6\\\n\
        js_placement_refusals_total{host=\"h7\n\
        js_placement_refusals_total\n\
        js_placement_refusals_total{host=\"n1\",reason=\"cpu\"} -4\n\
        js_placement_refusals_total{host=\"n2\",reason=\"cpu\"} NaN\n\
        js_placement_refusals_total{host=\"n3\",reason=\"cpu\"} +Inf\n\
        js_placement_refusals_total{host=\"n4\",reason=\"cpu\"} 12.0\n";
    let reading = parse(text);
    let counts: Vec<(&str, u64)> = reading
        .refusals
        .iter()
        .map(|((host, _), count)| (host.as_str(), *count))
        .collect();
    assert_eq!(counts, [("n1", 0), ("n2", 0), ("n3", 0), ("n4", 12)]);
}

/// Proves: a host whose refusals grow by provider-down at every read with nothing booked stands
/// once they have grown over the whole window (15 minutes of the fake clock: from the first read
/// that found them grown, at 60 s, to the read at 960 s), and not one read before.
/// Catches: a host raised before its 15 minutes, or never; and a first read that counts what the
/// job server counted before the coordinator looked.
#[test]
fn a_host_refusing_for_provider_down_stands_after_15_minutes_and_not_before() {
    let placements = Placements::new(WINDOW);
    refusing_until(&placements, 900);
    assert_eq!(standing(&placements), Vec::<String>::new());
    read(
        &placements,
        &metrics("mac-1", "provider-down", 7 * 960, 0),
        960,
    );
    let [(host, refusing)] = placements.standing().try_into().expect("one host stands");
    assert_eq!(host, "mac-1");
    assert_eq!(
        refusing,
        Refusing {
            since: secs(60),
            since_unix: UNIX + 60,
            last_refused: secs(960),
            refusals: [("provider-down".to_owned(), 7 * 960)].into(),
            down: BTreeSet::new(),
        }
    );
}

/// Proves: an idle host with no jobs waiting for it (its refusal counter the same at every read,
/// nothing booked) never stands, over two hours of reads.
/// Catches: an alert on a host that is idle only because nothing asks for it.
#[test]
fn an_idle_host_with_no_jobs_waiting_never_stands() {
    let placements = Placements::new(WINDOW);
    for at in (0..=7200).step_by(60) {
        read(&placements, &metrics("node-1", "cpu", 31, 0), at);
    }
    assert_eq!(standing(&placements), Vec::<String>::new());
}

/// Proves: a host that stands stops standing at the first read that finds something booked on it
/// (its next placement); refusing again after that, it stands only after another whole window.
/// Catches: an alert that outlives the host's next placement, and a run that keeps its old start
/// after a placement.
#[test]
fn the_next_placement_ends_it_and_a_new_run_needs_a_whole_window() {
    let placements = Placements::new(WINDOW);
    refusing_until(&placements, 960);
    assert_eq!(standing(&placements), ["mac-1"]);
    read(
        &placements,
        &metrics("mac-1", "provider-down", 7 * 960, 2000),
        1020,
    );
    assert_eq!(standing(&placements), Vec::<String>::new());
    for at in (1080..=1920).step_by(60) {
        read(
            &placements,
            &metrics("mac-1", "provider-down", 7 * at, 0),
            at,
        );
    }
    assert_eq!(standing(&placements), Vec::<String>::new());
    read(
        &placements,
        &metrics("mac-1", "provider-down", 7 * 1980, 0),
        1980,
    );
    assert_eq!(standing(&placements), ["mac-1"]);
}

/// Proves: before a run has lasted the window, reads that find the refusals still end it only once
/// they span a whole window (no job waits for the host any more); a stillness shorter than that
/// keeps the run's start. Once a run stands, stillness never ends it: only a placement does.
/// Catches: a run reset by one read that missed a placement pass, a run that joins two bursts an
/// hour apart into one, and an alert that clears when the queue empties while the host still
/// takes nothing.
#[test]
fn stillness_ends_a_run_only_after_a_window_and_never_one_that_stands() {
    let placements = Placements::new(WINDOW);
    read(&placements, &metrics("h", "provider-down", 0, 0), 0);
    read(&placements, &metrics("h", "provider-down", 5, 0), 60);
    read(&placements, &metrics("h", "provider-down", 5, 0), 900);
    read(&placements, &metrics("h", "provider-down", 9, 0), 960);
    assert_eq!(standing(&placements), ["h"], "a gap under the window");

    let placements = Placements::new(WINDOW);
    read(&placements, &metrics("h", "provider-down", 0, 0), 0);
    read(&placements, &metrics("h", "provider-down", 5, 0), 60);
    read(&placements, &metrics("h", "provider-down", 5, 0), 960);
    read(&placements, &metrics("h", "provider-down", 9, 0), 1020);
    assert_eq!(standing(&placements), Vec::<String>::new(), "a run reset");
    read(&placements, &metrics("h", "provider-down", 12, 0), 1920);
    assert_eq!(standing(&placements), ["h"], "the new run, a window later");
    read(&placements, &metrics("h", "provider-down", 12, 0), 9000);
    assert_eq!(standing(&placements), ["h"], "standing, the queue empty");
}

/// Proves: a counter lower than at the last read is a job server that restarted, and its whole
/// value was counted since; a counter of a reason the last read had not is new since it; both
/// count toward the run, by reason.
/// Catches: a restart of the job server read as no refusal (a host whose counter went from 900 to
/// 4 looks idle), and a new reason's count lost.
#[test]
fn a_restarted_counter_and_a_new_reason_count_whole() {
    let placements = Placements::new(WINDOW);
    read(&placements, &metrics("h", "provider-down", 900, 0), 0);
    read(&placements, &metrics("h", "provider-down", 4, 0), 60);
    let both = format!(
        "{}js_placement_refusals_total{{host=\"h\",reason=\"cpu\"}} 2\n",
        metrics("h", "provider-down", 10, 0)
    );
    read(&placements, &both, 960);
    let [(_, refusing)] = placements.standing().try_into().expect("h stands");
    let want: BTreeMap<String, u64> = [("cpu".to_owned(), 2), ("provider-down".to_owned(), 10)]
        .into_iter()
        .collect();
    assert_eq!(refusing.refusals, want);
}

/// Proves: a host the job server no longer names in any family is forgotten, standing or not.
/// Catches: an alert that stays for good on a host the job server retired.
#[test]
fn a_host_no_longer_listed_is_forgotten() {
    let placements = Placements::new(WINDOW);
    refusing_until(&placements, 960);
    assert_eq!(standing(&placements), ["mac-1"]);
    read(&placements, &metrics("node-1", "cpu", 0, 0), 1020);
    assert_eq!(standing(&placements), Vec::<String>::new());
}

/// Proves: the providers down are those of the last read that found the refusals grown.
/// Catches: an alert naming a provider that came back, or none of those down.
#[test]
fn the_providers_down_are_those_of_the_last_grown_read() {
    let placements = Placements::new(WINDOW);
    let down = |providers: &[&str], refused: u64| {
        let lines = providers.iter().map(|provider| {
            format!("js_host_providers_down{{host=\"mac-1\",provider=\"{provider}\"}} 1\n")
        });
        let lines: String = lines.collect();
        format!("{}{lines}", metrics("mac-1", "provider-down", refused, 0))
    };
    read(&placements, &down(&["lfs"], 0), 0);
    read(&placements, &down(&["lfs", "tierstore"], 5), 60);
    read(&placements, &down(&["tierstore"], 9), 960);
    let [(_, refusing)] = placements.standing().try_into().expect("mac-1 stands");
    assert_eq!(refusing.down, BTreeSet::from(["tierstore".to_owned()]));
}

/// `mac-1` refusing since 60 s with `refusals`, `down`, as [`Refusing`] holds it.
fn refusing(refusals: &[(&str, u64)], down: &[&str]) -> Refusing {
    Refusing {
        since: secs(60),
        since_unix: UNIX + 60,
        last_refused: secs(960),
        refusals: refusals
            .iter()
            .map(|(reason, count)| ((*reason).to_owned(), *count))
            .collect(),
        down: down.iter().map(|provider| (*provider).to_owned()).collect(),
    }
}

/// A fleet that heard `mac-1`: its daemon's beat, and the node it beat as.
fn heard() -> Fleet {
    let mut fleet = Fleet::new(Duration::ZERO, QUIET_START);
    fleet.record_in(LEGACY, id("mac-1"), role("daemon"), beat("1.0"), secs(900));
    native(&fleet, &BTreeMap::new())
}

/// The alerts of `mac-1` refusing as `refusing` says, at `at` seconds.
fn derived(refusing: Refusing, at: u64) -> Vec<Alert> {
    refusing_hosts(&heard(), &[(id("mac-1"), refusing)], secs(at))
}

/// The alert of `mac-1` with `message`, refusing for `reason`.
fn alert(message: &str, reason: &str) -> Alert {
    Alert {
        subject: Subject {
            host: "mac-1".to_owned(),
            ..Subject::of(Kind::HostRefusesJobs)
        },
        message: message.to_owned(),
        said: Said {
            reason: reason.to_owned(),
            since_unix: UNIX + 60,
            ..Said::default()
        },
    }
}

/// Proves: the alert of a host refusing for provider-down names the provider the job server lists
/// as down, how long it has taken no job and the refusals in that time, in plain words, and says
/// when it ends; with no provider listed it says a mount provider is down; with two, it names both.
/// Catches: an alert text that drops the reason, the provider or the duration.
#[test]
fn the_alert_names_the_provider_down_and_how_long() {
    let named = derived(refusing(&[("provider-down", 840)], &["tierstore"]), 1020);
    let want = "mac-1 has taken no job for 16 minutes while jobs wait that it could run: the job \
                server refuses it because the mount provider tierstore is down on the host \
                (provider-down, 840 refusals in that time). It ends at the host's next placement";
    assert_eq!(named, [alert(want, "provider-down")]);

    let unnamed = derived(refusing(&[("provider-down", 840)], &[]), 1020);
    let want = "mac-1 has taken no job for 16 minutes while jobs wait that it could run: the job \
                server refuses it because a mount provider its jobs name is down on the host \
                (provider-down, 840 refusals in that time). It ends at the host's next placement";
    assert_eq!(unnamed, [alert(want, "provider-down")]);

    let two = derived(
        refusing(&[("provider-down", 3)], &["lfs", "tierstore"]),
        960,
    );
    assert!(
        two[0]
            .message
            .contains("the mount providers lfs, tierstore are down on the host"),
        "{}",
        two[0].message
    );
}

/// Proves: of several reasons the alert names the one of the most refusals, the first by name of
/// two with as many; another reason than provider-down is named as the job server spells it; one
/// minute and one refusal are singular.
/// Catches: an alert naming the reason of the fewest refusals, or the reason given at random
/// between two of as many.
#[test]
fn the_alert_names_the_reason_of_the_most_refusals() {
    let most = derived(refusing(&[("cpu", 2), ("provider-down", 9)], &[]), 960);
    assert_eq!(most[0].said.reason, "provider-down");
    let tie = derived(refusing(&[("cpu", 1), ("predicted-memory", 1)], &[]), 120);
    let want = "mac-1 has taken no job for 1 minute while jobs wait that it could run: the job \
                server refuses it for the reason cpu (1 refusal in that time). It ends at the \
                host's next placement";
    assert_eq!(tie, [alert(want, "cpu")]);
}

/// Proves: a host the coordinator has not heard raises nothing, whatever the job server says of
/// it, while a heard host refusing as long raises its alert; and a host the fleet knows only by a
/// service's beat, with no node, is not heard.
/// Catches: alerts on the job server's other hosts (a cloud pool's), which hostkeeper does not
/// manage, and a filter that drops every host.
#[test]
fn a_host_the_coordinator_has_not_heard_raises_nothing() {
    let other: HostId = id("ec2-1");
    let alerts = refusing_hosts(
        &heard(),
        &[
            (other, refusing(&[("cpu", 9)], &[])),
            (id("mac-1"), refusing(&[("cpu", 9)], &[])),
        ],
        secs(960),
    );
    let hosts: Vec<&str> = alerts.iter().map(|a| a.subject.host.as_str()).collect();
    assert_eq!(hosts, ["mac-1"]);
    let mut beat_only = Fleet::new(Duration::ZERO, QUIET_START);
    beat_only.record_in(LEGACY, id("mac-1"), role("daemon"), beat("1.0"), secs(900));
    let alerts = refusing_hosts(
        &beat_only,
        &[(id("mac-1"), refusing(&[("cpu", 9)], &[]))],
        secs(960),
    );
    assert_eq!(alerts, Vec::<Alert>::new());
}
