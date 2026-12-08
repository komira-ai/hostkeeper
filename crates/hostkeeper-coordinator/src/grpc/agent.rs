//! `hostkeeper.agent.v1.Coordinator` over [`Coordinator`]: `Heartbeat`, `Enroll`, `Poll` and
//! `Renew`.
//!
//! The adapter has no rule of its own. `Heartbeat` is turned into the JSON the frozen route
//! reads ([`super::beat_map`]) and answered by the same code ([`crate::http::beat`]), with what
//! it says of the host's trusted root, which the JSON has no key for, beside it
//! ([`crate::trusted_root`]); `Enroll`,
//! `Poll` and `Renew` are the handlers of [`crate::enrollment`]. Who calls was settled by the
//! router before the request was read ([`super::admit`]) and arrives in the request's
//! extensions; a refusal is a status whose message is exactly one token of `CoordinatorRefusal`.

use std::sync::Arc;

use hostkeeper_proto::hostkeeper::agent::v1 as proto;
use hostkeeper_proto::hostkeeper::agent::v1::coordinator_server::Coordinator as Api;
use hostkeeper_wire::wire::Answer;
use tonic::{Code, Request, Response, Status};

use super::Admitted;
use super::beat_map;
use super::refusal::token_status;
use crate::enrollment::Enrollment;
use crate::host_health;
use crate::http::{BeatCaller, BeatRefused, PeerAddr, beat};
use crate::identity::Identity;
use crate::orders::Order;
use crate::service::Coordinator;
use crate::trusted_root::TrustedRootSaid;

/// The gRPC status of a refused heartbeat: the code and the token `CoordinatorRefusal` names.
pub(crate) fn beat_status(refused: BeatRefused) -> Status {
    match refused {
        BeatRefused::Forbidden => token_status(Code::PermissionDenied, "forbidden"),
        BeatRefused::Denied => token_status(Code::PermissionDenied, "denied"),
        BeatRefused::BadRequest => token_status(Code::InvalidArgument, "invalid_heartbeat"),
    }
}

/// The `HeartbeatResponse` for `answer`, and the typed order beside it when there is one.
fn response_of(answer: Answer, order: Option<Order>) -> proto::HeartbeatResponse {
    proto::HeartbeatResponse {
        ssh: None,
        order: order.as_ref().map(Order::to_proto),
        features: answer.features.unwrap_or_default(),
        halt_generations: answer.halts.into_iter().collect(),
        acks: crate::verdict_file::to_proto(&answer.acks),
        repositories: None,
        facts: None,
        operator_keys: None,
        prerequisites: None,
        health_written: Vec::new(),
    }
}

/// The service of `hostkeeper.agent.v1.Coordinator`.
pub(crate) struct AgentService {
    coordinator: Arc<Coordinator>,
}

impl AgentService {
    /// The service over `coordinator`.
    pub(crate) fn new(coordinator: Arc<Coordinator>) -> Self {
        Self { coordinator }
    }

    /// The ids of the records of the health `request` carries that were written, heard on a
    /// blocking thread, since the write is store I/O: none unless its daemon announced
    /// `host-health-v1` and this coordinator advertises it ([`Coordinator::hear_health`]). What
    /// `request` says of its services is heard there first, whatever its features
    /// ([`Coordinator::hear_services`]), since it reads and writes the store too.
    async fn health_written(
        &self,
        identity: &Identity,
        request: &proto::HeartbeatRequest,
    ) -> Vec<String> {
        let announced = request
            .features
            .iter()
            .any(|name| name == host_health::FEATURE);
        let coordinator = Arc::clone(&self.coordinator);
        let who = identity.clone();
        let health = request.health.clone();
        let services = request.services.clone();
        tokio::task::spawn_blocking(move || {
            coordinator.hear_services(&who, &services);
            coordinator.hear_health(&who, announced, health)
        })
        .await
        .unwrap_or_default()
    }

    /// The coordinator's enrollment, or the status of a coordinator that has none:
    /// `UNAVAILABLE`, with no token.
    fn enrollment(&self) -> Result<&Arc<Enrollment>, Status> {
        self.coordinator
            .enrollment()
            .ok_or_else(|| Status::unavailable(""))
    }
}

#[tonic::async_trait]
impl Api for AgentService {
    async fn heartbeat(
        &self,
        request: Request<proto::HeartbeatRequest>,
    ) -> Result<Response<proto::HeartbeatResponse>, Status> {
        let Some(Admitted::Host { identity, retiring }) =
            request.extensions().get::<Admitted>().cloned()
        else {
            return Err(beat_status(BeatRefused::Forbidden));
        };
        let bytes = beat_map::json(request.get_ref(), self.coordinator.legacy_service());
        let root = Some(TrustedRootSaid::of(request.get_ref()));
        // The installers have no key on the JSON route: read here, before the heartbeat is
        // decided, so this heartbeat's own order is picked from them.
        if !retiring {
            self.coordinator
                .hear_installers(&identity, request.get_ref());
            self.coordinator
                .hear_repositories(&identity, request.get_ref());
            self.coordinator.hear_facts(&identity, request.get_ref());
            self.coordinator
                .hear_remote_login_probe(&identity, request.get_ref());
            self.coordinator
                .hear_full_disk_access(&identity, request.get_ref());
            self.coordinator
                .hear_operator_keys(&identity, request.get_ref());
            self.coordinator
                .hear_ssh_report(&identity, request.get_ref());
            self.coordinator
                .hear_serial_console_report(&identity, request.get_ref());
            // Where the host was heard from and the host keys it reports, for the tunnels.
            let from = request
                .extensions()
                .get::<PeerAddr>()
                .map(|peer| peer.0.ip());
            let keys = request
                .get_ref()
                .ssh
                .as_ref()
                .map(|report| report.host_key_fingerprints.clone())
                .unwrap_or_default();
            self.coordinator
                .hear_ssh(identity.host_id.as_str(), from, keys)
                .await;
            self.coordinator
                .hear_prerequisites(&identity, request.get_ref());
        }
        let host_id = identity.host_id.clone();
        let facts = (!retiring)
            .then(|| self.coordinator.host_facts(&identity, request.get_ref()))
            .flatten();
        let caller = BeatCaller {
            identity: identity.clone(),
            retiring,
        };
        let (answer, order) = beat(&self.coordinator, caller, &bytes, root).map_err(beat_status)?;
        // The BMC is kept with what the host runs, which the heartbeat has just recorded, and the
        // health of the host is written, kept and judged after it.
        let mut health_written = Vec::new();
        if !retiring {
            self.coordinator.hear_bmc(&identity, request.get_ref());
            health_written = self.health_written(&identity, request.get_ref()).await;
        }
        // The sets are made once the heartbeat is taken (a retiring host's is refused, so it is
        // sent none): the host's announced features are the ones this heartbeat said.
        let mut response = response_of(answer, order);
        response.health_written = health_written;
        // The features it offers go to every agent that announces features, named or not
        // ([`crate::features::OFFERED`]; `ssh-v1` only while it holds an SSH user CA).
        response.features = self
            .coordinator
            .offering(&request.get_ref().features, &response.features);
        response.repositories = self.coordinator.repository_set(&host_id);
        response.facts = facts;
        response.operator_keys = self
            .coordinator
            .operator_keys_for(&identity, request.get_ref());
        if !retiring {
            response.ssh = self
                .coordinator
                .ssh_access_for(&identity, request.get_ref())
                .await;
        }
        response.prerequisites = self
            .coordinator
            .prerequisites_for(&identity, request.get_ref());
        Ok(Response::new(response))
    }

    async fn enroll(
        &self,
        request: Request<proto::EnrollRequest>,
    ) -> Result<Response<proto::EnrollResponse>, Status> {
        let enrollment = self.enrollment()?;
        self.coordinator
            .enroll(enrollment, request.into_inner())
            .map(Response::new)
            .map_err(|why| why.status())
    }

    async fn poll(
        &self,
        request: Request<proto::PollRequest>,
    ) -> Result<Response<proto::PollResponse>, Status> {
        self.enrollment()?
            .poll(request.into_inner())
            .map(Response::new)
            .map_err(|why| why.status())
    }

    async fn renew(
        &self,
        request: Request<proto::RenewRequest>,
    ) -> Result<Response<proto::RenewResponse>, Status> {
        let peer = match request.extensions().get::<Admitted>() {
            Some(Admitted::Peer(peer)) => peer.clone(),
            _ => None,
        };
        self.enrollment()?
            .renew(peer.as_deref(), request.into_inner())
            .map(Response::new)
            .map_err(|why| why.status())
    }
}
