//! What the hosts say of their managed services' health, as the alerts `service_unhealthy` and
//! `service_crash_loop` read it (`docs/design/host-health-alerts.md`, section 5.1).
//!
//! The gRPC heartbeat of a host that is not retiring is heard after it is taken
//! ([`Coordinator::hear_services`]): what it says of each service (its health, the health
//! reason and body, how its units restarted, whether it is updating) is kept as the host's last
//! word ([`ServiceReports`], in memory: a restart forgets it until the next heartbeat, as the
//! hosts' last health), and the second each service became unhealthy is kept in the store
//! ([`UnhealthyStore`]: the database's table `service_unhealthy`, or, over files, the file
//! `<state-file>.unhealthy`), so every coordinator over one store, and a restarted one, counts an
//! unhealthy service from the same second. A service is written when it becomes unhealthy (a
//! conditional insert: the first second written stands) and removed when a heartbeat says it is
//! anything else, or no longer lists it; a heartbeat that changes nothing writes nothing.
//!
//! A heartbeat in which the service is updating, or waits for its promotion, does not count as
//! unhealthy: a rollout's own window is judged by its verdict, not by these alerts.
//!
//! The JSON route is frozen: a heartbeat over it is not heard here, and its host raises neither
//! alert.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, PoisonError};

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_wire::HostId;

use crate::identity::Identity;
use crate::service::Coordinator;

/// What a host's last heartbeat said of one service.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ServiceSaid {
    /// Its health.
    pub(crate) health: agent::Health,
    /// The observer's reason token for it (`health_url_status`); none when it gave none.
    pub(crate) reason: Option<String>,
    /// The first bytes of its health URL's reply when it was not 2xx; none when there was none.
    pub(crate) body: Option<String>,
    /// How its units restarted; none where the service manager gives no count.
    pub(crate) restarts: Option<agent::ServiceRestarts>,
    /// Whether it is updating or waits for its promotion.
    pub(crate) moving: bool,
}

impl ServiceSaid {
    /// What `beat` says of its service.
    pub(crate) fn of(beat: &agent::ServiceBeat) -> Self {
        Self {
            health: beat.health(),
            reason: beat.health_reason.clone(),
            body: beat.health_body.clone(),
            restarts: beat.restarts.clone(),
            moving: beat.updating.is_some() || beat.promotion_pending,
        }
    }

    /// Whether it counts as unhealthy: its health is `unhealthy` and it is neither updating nor
    /// waiting for its promotion.
    pub(crate) fn counts_unhealthy(&self) -> bool {
        self.health == agent::Health::Unhealthy && !self.moving
    }
}

/// What each host's last heartbeat said of each service, by service name.
pub(crate) type Services = BTreeMap<String, ServiceSaid>;

/// The last word of each host of its services, in memory.
#[derive(Debug, Default)]
pub(crate) struct ServiceReports(Mutex<BTreeMap<HostId, Services>>);

impl ServiceReports {
    /// The last word of every host that sent one.
    pub(crate) fn all(&self) -> BTreeMap<HostId, Services> {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    /// Keeps `services` as the last word of `host`.
    pub(crate) fn note(&self, host: &HostId, services: Services) {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(host.clone(), services);
    }

    /// Forgets the word of `host`, which is gone.
    pub(crate) fn forget(&self, host: &HostId) {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(host);
    }
}

/// When each service of each host became unhealthy, unix seconds: by host id, then by service.
pub(crate) type Since = BTreeMap<String, BTreeMap<String, u64>>;

/// Where a coordinator keeps when each service of each host became unhealthy.
pub(crate) trait UnhealthyStore: Send + Sync {
    /// When each service of `host` became unhealthy, by service; empty when none is.
    ///
    /// # Errors
    /// Why the store could not be read.
    fn of_host(&self, host: &str) -> Result<BTreeMap<String, u64>, String>;

    /// Every host's, by host id.
    ///
    /// # Errors
    /// Why the store could not be read.
    fn all(&self) -> Result<Since, String>;

    /// Notes that `service` of `host` became unhealthy at `since`, unless the store holds a second
    /// for it already: that one stands.
    ///
    /// # Errors
    /// Why the store could not be written: what it held is then as it was.
    fn begin(&self, host: &str, service: &str, since: u64) -> Result<(), String>;

    /// Notes that `service` of `host` is no longer unhealthy; nothing for one it holds no second
    /// for.
    ///
    /// # Errors
    /// Why the store could not be written: what it held is then as it was.
    fn end(&self, host: &str, service: &str) -> Result<(), String>;
}

/// The seconds in memory: a coordinator with no state file and no database, and every test.
#[derive(Debug, Default)]
pub(crate) struct MemoryUnhealthy(Mutex<Since>);

impl UnhealthyStore for MemoryUnhealthy {
    fn of_host(&self, host: &str) -> Result<BTreeMap<String, u64>, String> {
        let held = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        Ok(held.get(host).cloned().unwrap_or_default())
    }

    fn all(&self) -> Result<Since, String> {
        Ok(self
            .0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone())
    }

    fn begin(&self, host: &str, service: &str, since: u64) -> Result<(), String> {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .entry(host.to_owned())
            .or_default()
            .entry(service.to_owned())
            .or_insert(since);
        Ok(())
    }

    fn end(&self, host: &str, service: &str) -> Result<(), String> {
        let mut held = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(services) = held.get_mut(host) {
            services.remove(service);
            if services.is_empty() {
                held.remove(host);
            }
        }
        Ok(())
    }
}

/// What the coordinator keeps of the hosts' services for their alerts.
pub(crate) struct ServiceHealth {
    /// The last word of each host of its services.
    pub(crate) reports: ServiceReports,
    /// When each service became unhealthy.
    pub(crate) unhealthy: Arc<dyn UnhealthyStore>,
}

impl Default for ServiceHealth {
    /// Nothing heard, the seconds in memory.
    fn default() -> Self {
        Self {
            reports: ServiceReports::default(),
            unhealthy: Arc::new(MemoryUnhealthy::default()),
        }
    }
}

impl Coordinator {
    /// The same coordinator keeping when its hosts' services became unhealthy in `store` instead
    /// of in its memory.
    #[must_use]
    pub(crate) fn with_unhealthy_store(mut self, store: Arc<dyn UnhealthyStore>) -> Self {
        self.service_health.unhealthy = store;
        self
    }

    /// Hears what the gRPC heartbeat of `who` says of its services (`services`): keeps it as the
    /// host's last word, and writes to the store each service that became unhealthy and removes
    /// each that is no longer, read against what the store holds of the host. A store that cannot
    /// be read or written is logged, and the next heartbeat tries again.
    pub(crate) fn hear_services(&self, who: &Identity, services: &[agent::ServiceBeat]) {
        let host = &who.host_id;
        let heard: Services = services
            .iter()
            .map(|beat| (beat.name.clone(), ServiceSaid::of(beat)))
            .collect();
        self.sync_unhealthy(host, &heard);
        self.service_health.reports.note(host, heard);
    }

    /// Brings the store's seconds of `host` in line with `heard`.
    fn sync_unhealthy(&self, host: &HostId, heard: &Services) {
        let store = &self.service_health.unhealthy;
        let held = match store.of_host(host.as_str()) {
            Ok(held) => held,
            Err(why) => {
                tracing::warn!(host_id = %host, %why, "when a host's services became unhealthy could not be read");
                return;
            }
        };
        let now = self.ops.unix_now();
        for (service, said) in heard {
            if said.counts_unhealthy() && !held.contains_key(service) {
                if let Err(why) = store.begin(host.as_str(), service, now) {
                    tracing::warn!(host_id = %host, %service, %why, "that a service became unhealthy could not be written");
                }
            }
        }
        for service in held.keys() {
            let unhealthy = heard
                .get(service)
                .is_some_and(ServiceSaid::counts_unhealthy);
            if !unhealthy {
                if let Err(why) = store.end(host.as_str(), service) {
                    tracing::warn!(host_id = %host, %service, %why, "that a service is no longer unhealthy could not be written");
                }
            }
        }
    }
}

#[cfg(test)]
#[path = "service_health_tests.rs"]
pub(crate) mod tests;
