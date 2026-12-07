//! The operator's and CI's side of the coordinator: the generated gRPC clients over TLS to the
//! private listener with a bearer token, and one-call helpers for what the scenarios do with
//! them (put a host group, set a package's desired version, read why a host is not ordered, halt,
//! exclude, schedule maintenance).
//!
//! An [`Api`] holds no connection: each call connects anew, as `hk` and CI's job do. CI's token
//! is a new one for every call, since the coordinator takes each token's id once.

use std::net::SocketAddr;

use hostkeeper_oidc::testkit::{STATIC_ISSUER, good_claims, keys, mint};
use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_proto::hostkeeper::operator::v1::alerts_client::AlertsClient;
use hostkeeper_proto::hostkeeper::operator::v1::enrollment_client::EnrollmentClient;
use hostkeeper_proto::hostkeeper::operator::v1::host_groups_client::HostGroupsClient;
use hostkeeper_proto::hostkeeper::operator::v1::hosts_client::HostsClient;
use hostkeeper_proto::hostkeeper::operator::v1::maintenance_client::MaintenanceClient;
use hostkeeper_proto::hostkeeper::operator::v1::releases_client::ReleasesClient;
use hostkeeper_proto::hostkeeper::release::v1::TargetList;
use tonic::metadata::{Ascii, MetadataValue};
use tonic::service::Interceptor;
use tonic::service::interceptor::InterceptedService;
use tonic::transport::{Certificate, Channel, ClientTlsConfig, Endpoint, Uri};
use tonic::{Request, Status};

use super::PATIENCE;
use super::daemon::SELF;
use super::releases::set_request;

/// The reason of the operator's calls that take one.
pub const REASON: &str = "a contract test";

/// The channel a generated client is built on: TLS to the private listener, with the bearer on
/// every request.
pub type Wire = InterceptedService<Channel, Bearer>;

/// Adds `authorization: Bearer <token>` to every request.
#[derive(Clone)]
pub enum Bearer {
    /// This token on every request.
    Token(MetadataValue<Ascii>),
    /// A token CI would send, made anew for each request.
    Ci,
}

/// `Bearer <token>` as a header value.
fn header_of(token: &str) -> MetadataValue<Ascii> {
    let mut value: MetadataValue<Ascii> =
        MetadataValue::try_from(format!("Bearer {token}")).expect("a token is a header value");
    value.set_sensitive(true);
    value
}

impl Bearer {
    /// The bearer of the token `token`.
    pub fn of(token: &str) -> Self {
        Self::Token(header_of(token))
    }
}

impl Interceptor for Bearer {
    fn call(&mut self, mut request: Request<()>) -> Result<Request<()>, Status> {
        let value = match self {
            Self::Token(value) => value.clone(),
            Self::Ci => header_of(&mint(&keys()[0], &good_claims(STATIC_ISSUER))),
        };
        request.metadata_mut().insert("authorization", value);
        Ok(request)
    }
}

/// How one host group rolls out and what it lists: a builder for `HostGroups.Put`. Its packages
/// are listed after `hostkeeper`, which every group lists first, in the order given: the order
/// the group's hosts install them in.
#[derive(Clone, Debug)]
pub struct Group {
    name: String,
    packages: Vec<String>,
    policy: proto::RolloutPolicy,
}

impl Group {
    /// The group `name` listing `packages` after `hostkeeper`, with one stage of every host and
    /// every other key of the policy at its default.
    pub fn new(name: &str, packages: &[&str]) -> Self {
        let listed = std::iter::once(SELF)
            .chain(packages.iter().copied())
            .map(str::to_owned)
            .collect();
        Self {
            name: name.to_owned(),
            packages: listed,
            policy: proto::RolloutPolicy::default(),
        }
        .stages(&[100])
    }

    /// The same group with the update plan of `percents`, each stage entered by itself.
    pub fn stages(mut self, percents: &[u32]) -> Self {
        self.policy.stages = percents
            .iter()
            .map(|percent| proto::PolicyStage {
                percent: *percent,
                advance: proto::StageAdvance::Auto as i32,
            })
            .collect();
        self
    }

    /// The same group letting `n` of its hosts update one package at once.
    pub fn max_updating(self, n: u32) -> Self {
        self.policy(|policy| policy.max_updating = Some(n))
    }

    /// The same group letting `n` of its packages have a live rollout at once (it can only lower
    /// the coordinator's `--live-rollouts`).
    pub fn live_rollouts(self, n: u32) -> Self {
        self.policy(|policy| policy.live_rollouts = Some(n))
    }

    /// The same group with the coordinator's own repair of its hosts paused
    /// (`self_heal_paused`).
    pub fn self_heal_paused(self) -> Self {
        self.policy(|policy| policy.self_heal_paused = true)
    }

    /// The same group with the maintenance settings `maintenance`.
    pub fn maintenance(self, maintenance: proto::MaintenancePolicy) -> Self {
        self.policy(|policy| policy.maintenance = Some(maintenance))
    }

    /// The same group whose policy `edit` changed.
    pub fn policy(mut self, edit: impl FnOnce(&mut proto::RolloutPolicy)) -> Self {
        edit(&mut self.policy);
        self
    }

    /// The group's name.
    pub fn name(&self) -> &str {
        &self.name
    }

    fn body(&self) -> proto::HostGroup {
        proto::HostGroup {
            name: self.name.clone(),
            packages: self.packages.clone(),
            policy: Some(self.policy.clone()),
        }
    }
}

/// A caller of the private listener: the operator, or CI.
#[derive(Clone)]
pub struct Api {
    addr: SocketAddr,
    ca_pem: String,
    bearer: Bearer,
}

impl Api {
    pub(super) fn new(addr: SocketAddr, ca_pem: &str, bearer: Bearer) -> Self {
        Self {
            addr,
            ca_pem: ca_pem.to_owned(),
            bearer,
        }
    }

    /// The same listener called with the token `token` instead.
    pub fn with_token(&self, token: &str) -> Self {
        Self {
            bearer: Bearer::of(token),
            ..self.clone()
        }
    }

    fn channel(&self) -> Channel {
        let tls = ClientTlsConfig::new()
            .ca_certificate(Certificate::from_pem(&self.ca_pem))
            .domain_name("localhost");
        let uri: Uri = format!("https://{}", self.addr).parse().expect("a URI");
        Endpoint::from(uri)
            .connect_timeout(PATIENCE)
            .timeout(PATIENCE)
            .tls_config(tls)
            .expect("a TLS configuration")
            .connect_lazy()
    }

    /// The generated `Releases` client (`SetDesired`, `Status`, `Halt`, `ClearHalt`, `Converge`,
    /// `Force`, ...).
    pub fn releases(&self) -> ReleasesClient<Wire> {
        ReleasesClient::with_interceptor(self.channel(), self.bearer.clone())
    }

    /// The generated `Hosts` client (`Get`, `List`, `Exclude`, `Include`, `Abort`, `Retry`, ...).
    pub fn hosts(&self) -> HostsClient<Wire> {
        HostsClient::with_interceptor(self.channel(), self.bearer.clone())
    }

    /// The generated `HostGroups` client (`Put`, `Get`, `List`, `Remove`, `Move`).
    pub fn host_groups(&self) -> HostGroupsClient<Wire> {
        HostGroupsClient::with_interceptor(self.channel(), self.bearer.clone())
    }

    /// The generated `Enrollment` client (`List`, `Approve`, `Reject`, ...).
    pub fn enrollment(&self) -> EnrollmentClient<Wire> {
        EnrollmentClient::with_interceptor(self.channel(), self.bearer.clone())
    }

    /// The generated `Maintenance` client (`Schedule`, `Get`, `List`, `Cancel`, ...).
    pub fn maintenance(&self) -> MaintenanceClient<Wire> {
        MaintenanceClient::with_interceptor(self.channel(), self.bearer.clone())
    }

    /// The generated `Alerts` client (`List`).
    pub fn alerts_client(&self) -> AlertsClient<Wire> {
        AlertsClient::with_interceptor(self.channel(), self.bearer.clone())
    }

    /// The generation of the host group `name`; none when the coordinator holds no such group.
    pub async fn group_generation(&self, name: &str) -> Option<u64> {
        let listed = self
            .host_groups()
            .list(proto::ListHostGroupsRequest::default())
            .await
            .expect("HostGroups.List")
            .into_inner();
        listed
            .host_groups
            .iter()
            .find(|state| state.group.as_ref().is_some_and(|g| g.name == name))
            .map(|state| state.generation)
    }

    /// `HostGroups.Put` of `group`, replacing the group of that name when there is one, as the
    /// coordinator answers it.
    pub async fn try_put_group(
        &self,
        group: &Group,
    ) -> Result<proto::PutHostGroupResponse, Status> {
        let request = proto::PutHostGroupRequest {
            host_group: Some(group.body()),
            if_generation: self.group_generation(group.name()).await,
            reason: REASON.to_owned(),
        };
        self.host_groups()
            .put(request)
            .await
            .map(tonic::Response::into_inner)
    }

    /// [`Api::try_put_group`], failing the test when the coordinator refuses the group.
    pub async fn put_group(&self, group: &Group) -> proto::PutHostGroupResponse {
        self.try_put_group(group)
            .await
            .unwrap_or_else(|status| panic!("HostGroups.Put of {}: {status}", group.name()))
    }

    /// `HostGroups.Move` of the enrolled host `node_id` into `group` (empty: into none).
    pub async fn move_host(&self, node_id: &str, group: &str) {
        let request = proto::MoveHostRequest {
            node_id: node_id.to_owned(),
            host_group: group.to_owned(),
            reason: REASON.to_owned(),
        };
        self.host_groups()
            .r#move(request)
            .await
            .unwrap_or_else(|status| panic!("HostGroups.Move of {node_id}: {status}"));
    }

    /// `Releases.SetDesired` of `request`, as the coordinator answers it.
    pub async fn try_set_desired(
        &self,
        request: proto::SetDesiredRequest,
    ) -> Result<proto::SetDesiredResponse, Status> {
        self.releases()
            .set_desired(request)
            .await
            .map(tonic::Response::into_inner)
    }

    /// Sets `package` to `version` in the host group `group` (empty: in every group that lists
    /// it) with the release `targets` ([`super::service_release`], [`super::config_release`]),
    /// failing the test when the coordinator refuses.
    pub async fn deploy(
        &self,
        package: &str,
        version: &str,
        targets: std::collections::BTreeMap<String, TargetList>,
        group: &str,
    ) -> proto::SetDesiredResponse {
        self.try_set_desired(set_request(package, version, targets, group))
            .await
            .unwrap_or_else(|status| panic!("SetDesired of {package} {version}: {status}"))
    }

    /// `Releases.Status` of `service` (empty: every service): one entry per host group and
    /// service, each with its hosts.
    pub async fn status(&self, service: &str) -> proto::StatusResponse {
        self.releases()
            .status(proto::StatusRequest {
                service: service.to_owned(),
            })
            .await
            .expect("Releases.Status")
            .into_inner()
    }

    /// `Hosts.Get` of `node_id`.
    pub async fn host(&self, node_id: &str) -> proto::Host {
        self.hosts()
            .get(proto::GetHostRequest {
                node_id: node_id.to_owned(),
            })
            .await
            .expect("Hosts.Get")
            .into_inner()
            .host
            .expect("a host")
    }

    /// The gate reason of `node_id` for `service`: the one `Releases.Status` gives a host that
    /// reports the service, else the one `Hosts.Get` shows; `Unspecified` when neither lists it.
    pub async fn reason(&self, service: &str, node_id: &str) -> proto::GateReason {
        let status = self.status(service).await;
        let listed = status
            .services
            .iter()
            .filter(|one| one.service == service)
            .flat_map(|one| &one.hosts)
            .find(|h| h.node_id == node_id)
            .and_then(|found| found.view.as_ref())
            .map(proto::HostService::gate_reason);
        match listed {
            Some(reason) => reason,
            None => self
                .host(node_id)
                .await
                .services
                .iter()
                .find(|one| one.service == service)
                .map_or(
                    proto::GateReason::Unspecified,
                    proto::HostService::gate_reason,
                ),
        }
    }

    /// `Releases.Halt` of `service`: an operator's halt, which holds every host of the service.
    pub async fn halt(&self, service: &str) {
        self.releases()
            .halt(proto::HaltRequest {
                service: service.to_owned(),
                reason: REASON.to_owned(),
            })
            .await
            .unwrap_or_else(|status| panic!("Releases.Halt of {service}: {status}"));
    }

    /// `Releases.ClearHalt` of `service`.
    pub async fn clear_halt(&self, service: &str) {
        self.releases()
            .clear_halt(proto::ClearHaltRequest {
                service: service.to_owned(),
                reason: REASON.to_owned(),
            })
            .await
            .unwrap_or_else(|status| panic!("Releases.ClearHalt of {service}: {status}"));
    }

    /// `Releases.Force` of `service` to `version` on the hosts `node_ids`, in whichever host group
    /// each is in, as the coordinator answers it.
    pub async fn try_force(
        &self,
        service: &str,
        version: &str,
        node_ids: &[&str],
    ) -> Result<proto::ForceResponse, Status> {
        let request = proto::ForceRequest {
            service: service.to_owned(),
            version: version.to_owned(),
            reason: REASON.to_owned(),
            targets: Some(proto::force_request::Targets::Hosts(proto::HostList {
                node_ids: node_ids.iter().map(|id| (*id).to_owned()).collect(),
            })),
            ..proto::ForceRequest::default()
        };
        self.releases()
            .force(request)
            .await
            .map(tonic::Response::into_inner)
    }

    /// [`Api::try_force`], failing the test when the coordinator refuses the force.
    pub async fn force(
        &self,
        service: &str,
        version: &str,
        node_ids: &[&str],
    ) -> proto::ForceResponse {
        self.try_force(service, version, node_ids)
            .await
            .unwrap_or_else(|status| panic!("Releases.Force of {service} {version}: {status}"))
    }

    /// `Hosts.Exclude` of `node_id` from `service`.
    pub async fn exclude(&self, service: &str, node_id: &str) {
        self.hosts()
            .exclude(proto::ExcludeRequest {
                service: service.to_owned(),
                node_id: node_id.to_owned(),
                reason: REASON.to_owned(),
                abandon: false,
            })
            .await
            .unwrap_or_else(|status| panic!("Hosts.Exclude of {node_id}: {status}"));
    }

    /// `Hosts.Include` of `node_id` in `service`.
    pub async fn include(&self, service: &str, node_id: &str) {
        self.hosts()
            .include(proto::IncludeRequest {
                service: service.to_owned(),
                node_id: node_id.to_owned(),
            })
            .await
            .unwrap_or_else(|status| panic!("Hosts.Include of {node_id}: {status}"));
    }

    /// `Maintenance.Schedule` of `request`, confirmed, with a reason when it names none, as the
    /// coordinator answers it.
    pub async fn try_schedule(
        &self,
        request: proto::ScheduleMaintenanceRequest,
    ) -> Result<proto::ScheduleMaintenanceResponse, Status> {
        let reason = if request.reason.is_empty() {
            REASON.to_owned()
        } else {
            request.reason.clone()
        };
        let request = proto::ScheduleMaintenanceRequest {
            reason,
            confirm: true,
            ..request
        };
        self.maintenance()
            .schedule(request)
            .await
            .map(tonic::Response::into_inner)
    }

    /// [`Api::try_schedule`], failing the test when the coordinator refuses; the id of the run.
    pub async fn schedule(&self, request: proto::ScheduleMaintenanceRequest) -> String {
        self.try_schedule(request)
            .await
            .unwrap_or_else(|status| panic!("Maintenance.Schedule: {status}"))
            .run
            .expect("the run")
            .id
    }

    /// `Maintenance.Get` of the run `run_id`: the run and each host's turn.
    pub async fn maintenance_run(&self, run_id: &str) -> proto::GetMaintenanceRunResponse {
        self.maintenance()
            .get(proto::GetMaintenanceRunRequest {
                run_id: run_id.to_owned(),
            })
            .await
            .expect("Maintenance.Get")
            .into_inner()
    }

    /// `Alerts.List`: every alert the coordinator derives now.
    pub async fn alerts(&self) -> Vec<proto::Alert> {
        self.alerts_client()
            .list(proto::ListAlertsRequest::default())
            .await
            .expect("Alerts.List")
            .into_inner()
            .alerts
    }
}
