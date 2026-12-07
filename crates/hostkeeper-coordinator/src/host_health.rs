//! Host health (docs/design/host-health-alerts.md): the feature by which a daemon reports its
//! host's hardware health (the heartbeat's field `health`) and is answered the records written
//! (`HeartbeatResponse.health_written`).
//!
//! This coordinator advertises [`FEATURE`] ([`crate::features::FEATURES`] and `OFFERED`, so a
//! daemon names it once a reply advertised it) and reads the health of every gRPC heartbeat whose
//! daemon announces it, after the heartbeat is taken ([`Coordinator::hear_health`]): the records
//! of the health are written to the host's hardware event log
//! ([`Coordinator::write_hardware_events`]), the health is kept as the host's last
//! ([`HealthReports`], in memory: a restart forgets it until the next heartbeat), its capacity and
//! boot are judged against the host's baseline ([`crate::baseline`]), and the answer names the ids
//! of the records written. A health that breaks a bound of `hostkeeper.agent.v1.HostHealth` is
//! dropped whole, counted as the dropped fact [`FACT`], and none of its records is named written.
//! A coordinator that does not advertise the feature, and a daemon that does not announce it, keep
//! and write nothing.
//!
//! [`Coordinator::write_hardware_events`]: crate::service::Coordinator::write_hardware_events

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, PoisonError};

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_wire::HostId;

use crate::baseline::{BaselineStore, MemoryBaselines};
use crate::hardware_log::HardwareLogError;
use crate::identity::Identity;
use crate::service::Coordinator;

/// The feature a daemon announces to report its host's hardware health, once a coordinator
/// advertises it.
pub const FEATURE: &str = "host-health-v1";

/// The name a health that breaks a bound is counted under among the dropped facts of a heartbeat.
const FACT: &str = "health";

/// The last health each host sent, in memory (a restart forgets it until the next heartbeat),
/// like the host prerequisites' reports.
#[derive(Debug, Default)]
pub(crate) struct HealthReports {
    reports: Mutex<BTreeMap<HostId, agent::HostHealth>>,
}

impl HealthReports {
    /// The last health `host` sent; none when it has sent none.
    pub(crate) fn last(&self, host: &HostId) -> Option<agent::HostHealth> {
        self.reports
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(host)
            .cloned()
    }

    /// The last health of every host that sent one.
    pub(crate) fn all(&self) -> BTreeMap<HostId, agent::HostHealth> {
        self.reports
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    /// Keeps `health` as the last of `host`. A health that lists no source (a heartbeat that left
    /// them out to keep its bound) keeps the sources of the health before it: it says nothing of
    /// them, and a source not monitored is not monitored until a health says it is read.
    pub(crate) fn note(&self, host: &HostId, mut health: agent::HostHealth) {
        let mut reports = self.reports.lock().unwrap_or_else(PoisonError::into_inner);
        if health.sources.is_empty()
            && let Some(before) = reports.get_mut(host)
        {
            health.sources = std::mem::take(&mut before.sources);
        }
        reports.insert(host.clone(), health);
    }

    /// Forgets the health of `host`, which is gone.
    pub(crate) fn forget(&self, host: &HostId) {
        self.reports
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(host);
    }
}

/// What the coordinator keeps for host health: the hosts' last health and their baselines.
pub(crate) struct HealthState {
    /// The last health of each host.
    pub(crate) reports: HealthReports,
    /// Each host's capacity baseline.
    pub(crate) baselines: Arc<dyn BaselineStore>,
    /// Held across each read, change and write of a baseline, so that a heard health, a
    /// rebaseline and an inventory update do not write over each other's change.
    pub(crate) changing: Mutex<()>,
}

impl Default for HealthState {
    /// No health heard, the baselines in memory.
    fn default() -> Self {
        Self {
            reports: HealthReports::default(),
            baselines: Arc::new(MemoryBaselines::default()),
            changing: Mutex::new(()),
        }
    }
}

impl Coordinator {
    /// The health a gRPC heartbeat of `who` carried, heard after the heartbeat was taken (a
    /// retiring host's is not): nothing unless its daemon `announced` [`FEATURE`] and this
    /// coordinator advertises it, and nothing for a heartbeat that carries none. A health that
    /// breaks a bound is dropped whole and counted as a dropped fact. Otherwise its records are
    /// written to the host's log, it is kept as the host's last health, and its capacity and boot
    /// are judged ([`crate::baseline`]); a failure of either is logged and does not fail the
    /// heartbeat. Returns the event ids of the health's records for `health_written`: every one
    /// when they were written, none when they were not (the daemon sends them again).
    pub(crate) fn hear_health(
        &self,
        who: &Identity,
        announced: bool,
        health: Option<agent::HostHealth>,
    ) -> Vec<String> {
        let Some(health) = health.filter(|_| announced && self.advertises(FEATURE)) else {
            return Vec::new();
        };
        let host = &who.host_id;
        let written = match self.write_hardware_events(host, &health) {
            Ok(()) => health
                .events
                .iter()
                .map(|event| event.event_id.clone())
                .collect(),
            Err(HardwareLogError::Refused(why)) => {
                self.note_extras_dropped(
                    who,
                    &format!("the host health is refused: {why}"),
                    &[FACT],
                );
                return Vec::new();
            }
            Err(HardwareLogError::Store(why)) => {
                tracing::warn!(host_id = %host, %why, "the records of a host's health were not written");
                Vec::new()
            }
        };
        if let Err(why) = self.judge_health(host, &health) {
            tracing::warn!(host_id = %host, %why, "the capacity of a host's health was not judged");
        }
        self.health.reports.note(host, health);
        written
    }

    /// Whether this coordinator advertises the feature `name`.
    fn advertises(&self, name: &str) -> bool {
        self.features.iter().any(|feature| feature == name)
    }
}

#[cfg(test)]
#[path = "host_health_tests.rs"]
pub(crate) mod tests;
