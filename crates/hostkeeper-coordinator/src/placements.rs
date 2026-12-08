//! A host that is up but takes no job: the alert `host_refuses_jobs`, from what the job server's
//! metrics say of each host's placements (docs/design/host-health-alerts.md, section 5.4).
//!
//! The job server serves its metrics on a private address (`GET /metrics`, plain HTTP, no token);
//! the coordinator reads them every [`crate::job_server::READ_EVERY`] when
//! `--job-server-metrics-url` names them ([`crate::job_server`]). Of the text it reads three
//! families, by host, and nothing else ([`parse`]):
//!
//! - `js_placement_refusals_total{host,reason}`: each refusal of the host to a queued job by the
//!   placement, by the predicate that refused (`provider-down`, `cpu`, ...). The placement walks
//!   only the hosts that are live and open, and counts a refusal only for a job the host could
//!   run but for that predicate, so a count that grows is a host that is live while jobs it could
//!   otherwise run wait;
//! - `js_host_cpu_booked_millicores{host}` and `js_host_memory_booked_bytes{host}`: what is booked
//!   on the host now. Above 0, the host holds a job: it took one, so it is not refusing them all;
//! - `js_host_providers_down{host,provider}`, when the job server lists it: the mount providers
//!   the host's agent reports down, so the alert can name the provider.
//!
//! [`Placements`] keeps, per host, the run of reads in which its refusals grew while nothing was
//! booked on it ([`Refusing`]): from the first such read (`since`) to the last (`last_refused`).
//! The run ends at the first read that finds something booked on the host (its next placement),
//! or that no longer lists the host; and, before it has lasted the window, at a read that finds
//! its refusals still for a whole window (no job waits for it any more). Once its refusals have
//! grown over a whole window (`--alert-refuses-jobs-secs`, 15 minutes by default) with nothing
//! booked, it stands, and [`refusing_hosts`] raises `host_refuses_jobs` for the host until its
//! next placement, whatever the queue does meanwhile.
//!
//! A counter that went down is a job server that restarted: its value is what was counted since.
//! The first read counts nothing, as nothing says when its counts were made; so after a
//! coordinator's restart a host's alert is raised again one window after the restart.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use hostkeeper_wire::HostId;

use crate::alerts::{Alert, Kind, Said, Subject};
use crate::fleet::Fleet;

/// The default of `--alert-refuses-jobs-secs`: 15 minutes.
pub const DEFAULT_REFUSES_JOBS_SECS: u64 = 15 * 60;

/// The counter of the placement's refusals, by host and reason.
const REFUSALS: &str = "js_placement_refusals_total";

/// The gauges of what is booked on each host.
const BOOKED: [&str; 2] = [
    "js_host_cpu_booked_millicores",
    "js_host_memory_booked_bytes",
];

/// The gauge of the mount providers each host's agent reports down, by host and provider.
const DOWN: &str = "js_host_providers_down";

/// The refusal of a job naming a mount provider its host reports down.
const PROVIDER_DOWN: &str = "provider-down";

/// What one read of the job server's metrics says of the hosts.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Reading {
    /// The refusals counted so far, by host and reason.
    pub(crate) refusals: BTreeMap<(String, String), u64>,
    /// The hosts something is booked on.
    pub(crate) booked: BTreeSet<String>,
    /// Every host any of the three families names.
    pub(crate) listed: BTreeSet<String>,
    /// The mount providers down, by host.
    pub(crate) down: BTreeMap<String, BTreeSet<String>>,
}

/// One sample line: its family's name, its labels and its value.
struct Sample<'a> {
    name: &'a str,
    labels: Vec<(String, String)>,
    value: f64,
}

impl Sample<'_> {
    /// The value of the label `key`, if the line has it.
    fn label(&self, key: &str) -> Option<&str> {
        let mut found = self.labels.iter().filter(|(name, _)| name == key);
        found.next().map(|(_, value)| value.as_str())
    }
}

/// What the Prometheus text `text` says of the hosts. A line that is not a sample of the three
/// families, or that lacks one of its labels, is passed over.
pub(crate) fn parse(text: &str) -> Reading {
    let mut reading = Reading::default();
    for sample in text.lines().filter_map(sample) {
        let Some(host) = sample.label("host").map(str::to_owned) else {
            continue;
        };
        if sample.name == REFUSALS {
            let Some(reason) = sample.label("reason") else {
                continue;
            };
            let key = (host.clone(), reason.to_owned());
            reading.refusals.insert(key, count(sample.value));
        } else if BOOKED.contains(&sample.name) {
            if sample.value > 0.0 {
                reading.booked.insert(host.clone());
            }
        } else if sample.name == DOWN {
            let Some(provider) = sample.label("provider") else {
                continue;
            };
            if sample.value > 0.0 {
                let providers = reading.down.entry(host.clone()).or_default();
                providers.insert(provider.to_owned());
            }
        } else {
            continue;
        }
        reading.listed.insert(host);
    }
    reading
}

/// A counter's value as a count: a value that is no finite count (negative, `NaN`, infinite) is 0.
fn count(value: f64) -> u64 {
    if value.is_finite() && value >= 0.0 {
        // A counter of the text format is a whole number written as a float.
        value as u64
    } else {
        0
    }
}

/// The sample of `line`: none for a comment, a blank line or a line that is no sample.
fn sample(line: &str) -> Option<Sample<'_>> {
    let line = line.trim();
    if line.starts_with('#') {
        return None;
    }
    let end = line.find(|c: char| c == '{' || c.is_whitespace())?;
    let (name, rest) = line.split_at(end);
    let (labels, rest) = match rest.strip_prefix('{') {
        Some(inside) => labels(inside)?,
        None => (Vec::new(), rest),
    };
    let value = rest.split_whitespace().next()?.parse().ok()?;
    Some(Sample {
        name,
        labels,
        value,
    })
}

/// The labels of `text`, which follows a sample's `{`, and what follows its `}`: none when they
/// are not `name="value"` pairs separated by commas (a value's `\\`, `\"` and `\n` read as the
/// text format escapes them).
fn labels(mut text: &str) -> Option<(Vec<(String, String)>, &str)> {
    let mut labels = Vec::new();
    loop {
        text = text.trim_start();
        if let Some(rest) = text.strip_prefix('}') {
            return Some((labels, rest));
        }
        let (name, rest) = text.split_once('=')?;
        let rest = rest.trim_start().strip_prefix('"')?;
        let mut value = String::new();
        let mut chars = rest.char_indices();
        let end = loop {
            match chars.next()? {
                (at, '"') => break at,
                (_, '\\') => value.push(match chars.next()?.1 {
                    'n' => '\n',
                    other => other,
                }),
                (_, other) => value.push(other),
            }
        };
        labels.push((name.trim().to_owned(), value));
        let rest = rest[end + 1..].trim_start();
        text = rest.strip_prefix(',').unwrap_or(rest);
    }
}

/// A host whose refusals grew, read after read, with nothing booked on it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Refusing {
    /// The first read that found its refusals grown, by the coordinator's clock.
    pub(crate) since: Duration,
    /// The same, in unix seconds.
    pub(crate) since_unix: u64,
    /// The last read that found them grown.
    pub(crate) last_refused: Duration,
    /// The refusals counted since `since`, by reason.
    pub(crate) refusals: BTreeMap<String, u64>,
    /// The mount providers down on the host, as the last read that found its refusals grown
    /// listed them.
    pub(crate) down: BTreeSet<String>,
}

impl Refusing {
    /// Whether its refusals grew over a whole `window`: then it stands until its next placement.
    fn stands(&self, window: Duration) -> bool {
        self.last_refused.saturating_sub(self.since) >= window
    }
}

/// The hosts that refuse the jobs waiting for them, read after read ([`Placements::read`]).
#[derive(Debug)]
pub(crate) struct Placements {
    window: Duration,
    tracked: Mutex<Tracked>,
}

/// What [`Placements`] keeps between reads.
#[derive(Debug, Default)]
struct Tracked {
    /// The refusals of the last read; none before the first.
    last: Option<BTreeMap<(String, String), u64>>,
    /// The hosts refusing, by host.
    hosts: BTreeMap<String, Refusing>,
}

impl Default for Placements {
    fn default() -> Self {
        Self::new(Duration::from_secs(DEFAULT_REFUSES_JOBS_SECS))
    }
}

impl Placements {
    /// No host refusing yet; a host stands once its refusals grew over `window`.
    pub(crate) fn new(window: Duration) -> Self {
        Self {
            window,
            tracked: Mutex::new(Tracked::default()),
        }
    }

    /// Takes `reading`, made at `now` by the coordinator's clock and at `unix`.
    pub(crate) fn read(&self, reading: &Reading, now: Duration, unix: u64) {
        let mut tracked = self.tracked.lock().unwrap_or_else(PoisonError::into_inner);
        let grown = grown(tracked.last.as_ref(), &reading.refusals);
        tracked.last = Some(reading.refusals.clone());
        let hosts: BTreeSet<String> = grown.keys().chain(tracked.hosts.keys()).cloned().collect();
        for host in hosts {
            if reading.booked.contains(&host) || !reading.listed.contains(&host) {
                tracked.hosts.remove(&host);
            } else if let Some(refused) = grown.get(&host) {
                let refusing = tracked.hosts.entry(host.clone()).or_insert(Refusing {
                    since: now,
                    since_unix: unix,
                    last_refused: now,
                    refusals: BTreeMap::new(),
                    down: BTreeSet::new(),
                });
                refusing.last_refused = now;
                for (reason, more) in refused {
                    *refusing.refusals.entry(reason.clone()).or_default() += more;
                }
                refusing.down = reading.down.get(&host).cloned().unwrap_or_default();
            } else if tracked.hosts.get(&host).is_some_and(|refusing| {
                !refusing.stands(self.window)
                    && now.saturating_sub(refusing.last_refused) >= self.window
            }) {
                tracked.hosts.remove(&host);
            }
        }
    }

    /// The hosts that stand refusing, by host.
    pub(crate) fn standing(&self) -> Vec<(String, Refusing)> {
        let tracked = self.tracked.lock().unwrap_or_else(PoisonError::into_inner);
        let hosts = tracked.hosts.iter();
        let standing = hosts.filter(|(_, refusing)| refusing.stands(self.window));
        standing
            .map(|(host, refusing)| (host.clone(), refusing.clone()))
            .collect()
    }
}

/// How much each host's refusals grew from `last` to `now`, by host and reason, the reasons that
/// did not grow left out: nothing on a first read (`last` none); a count `last` has not is new
/// since it, and a count lower than `last`'s was counted since the job server's restart.
fn grown(
    last: Option<&BTreeMap<(String, String), u64>>,
    now: &BTreeMap<(String, String), u64>,
) -> BTreeMap<String, BTreeMap<String, u64>> {
    let mut grown: BTreeMap<String, BTreeMap<String, u64>> = BTreeMap::new();
    let Some(last) = last else {
        return grown;
    };
    for ((host, reason), count) in now {
        let before = last.get(&(host.clone(), reason.clone())).copied();
        let more = match before {
            Some(before) if before <= *count => count - before,
            _ => *count,
        };
        if more > 0 {
            grown
                .entry(host.clone())
                .or_default()
                .insert(reason.clone(), more);
        }
    }
    grown
}

/// The alert `host_refuses_jobs` of each host of `refusing` the coordinator has heard, at `now`
/// by its clock.
pub(crate) fn refusing_hosts(
    fleet: &Fleet,
    refusing: &[(HostId, Refusing)],
    now: Duration,
) -> Vec<Alert> {
    let heard = refusing.iter().filter(|(id, _)| fleet.node(id).is_some());
    heard
        .map(|(id, refusing)| alert(id, refusing, now))
        .collect()
}

/// The alert of `id`, refusing as `refusing` says, at `now`.
fn alert(id: &HostId, refusing: &Refusing, now: Duration) -> Alert {
    // The reason of the most refusals; of two with as many, the first by name (the map's order).
    let (reason, count) = refusing
        .refusals
        .iter()
        .fold(("", 0), |most, (reason, &count)| {
            if count > most.1 {
                (reason.as_str(), count)
            } else {
                most
            }
        });
    let (why, tag) = match (reason, refusing.down.is_empty()) {
        (PROVIDER_DOWN, true) => (
            "because a mount provider its jobs name is down on the host".to_owned(),
            "provider-down, ",
        ),
        (PROVIDER_DOWN, false) => {
            let providers: Vec<&str> = refusing.down.iter().map(String::as_str).collect();
            let names = providers.join(", ");
            let why = match providers.len() {
                1 => format!("because the mount provider {names} is down on the host"),
                _ => format!("because the mount providers {names} are down on the host"),
            };
            (why, "provider-down, ")
        }
        _ => (format!("for the reason {reason}"), ""),
    };
    let minutes = now.saturating_sub(refusing.since).as_secs() / 60;
    let unit = if minutes == 1 { "minute" } else { "minutes" };
    let refusals = if count == 1 { "refusal" } else { "refusals" };
    Alert {
        subject: Subject {
            host: id.to_string(),
            ..Subject::of(Kind::HostRefusesJobs)
        },
        message: format!(
            "{id} has taken no job for {minutes} {unit} while jobs wait that it could run: the job \
             server refuses it {why} ({tag}{count} {refusals} in that time). It ends at the \
             host's next placement"
        ),
        said: Said {
            reason: reason.to_owned(),
            since_unix: refusing.since_unix,
            ..Said::default()
        },
    }
}

#[cfg(test)]
#[path = "placements_tests.rs"]
mod tests;
