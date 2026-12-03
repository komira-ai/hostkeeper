//! The coordinator's gRPC: `hostkeeper.agent.v1.Coordinator` on the heartbeat listener,
//! `hostkeeper.operator.v1.{Hosts, Releases, Services, Enrollment, Audit, Alerts, Rollouts,
//! Repositories, HostGroups, Users, ApiTokens, Maintenance, Hardware}` on the private one (the `Mdm` service
//! is no longer served: a call of it is `UNIMPLEMENTED`; a method of an operator service with no
//! handler yet is listed in [`PENDING`], which is empty now),
//! and the JSON gateway of the operator API ([`gateway`]), all beside the frozen JSON routes of
//! [`crate::http`].
//!
//! [`route`] is the one entry point of a request. A call over HTTP/2 with a gRPC content type
//! is [`grpc`]; a `POST` of a method of the operator API on the private listener is the
//! gateway's; a request for a path under `/repositories/` on the heartbeat listener is the serving of
//! a private repository to a host (a `GET`; any other method is a 405) ([`crate::repository_serve`]), its body streamed; anything else is
//! a JSON route. A gRPC call is served by the tonic server of its
//! service, called in process, so a message limit and a status are tonic's. The adapters of
//! the services ([`agent`], [`operator`]) call the same [`Coordinator`] functions the JSON
//! routes call and have no rule of their own.
//!
//! The caller is checked before the request is read ([`admit`]): a heartbeat by the host its
//! client certificate names, `SetDesired`, `Converge`, `WaitConverged` and `GetRelease` by CI's
//! token or the operator's (an operator's token is told first, so it spends no CI token), every
//! other operator method by the
//! operator's token, and `Enroll`, `Poll` and `Renew` by nothing here (the key a
//! host proves, or the certificate `Renew` checks itself). What the check learns goes to the
//! adapter as [`Admitted`] in the request's extensions, so a bearer is resolved once: a CI token
//! is good once.
//!
//! Every request the router answers tells the held `WaitConverged` calls to read their
//! convergence again ([`crate::wait`]): a heartbeat, an operator's change and CI's set all come
//! this way.
//!
//! A service is served on one surface only: the agent's on the heartbeat listener (and on the
//! LAN listener of `--lan-listen`, a second listener of the same surface), the operator's on the
//! private one. A path of any other service (the daemon's local one among
//! them) is `UNIMPLEMENTED`.

use std::convert::Infallible;
use std::fmt;
use std::sync::Arc;
use std::time::Duration;

use bytes::Bytes;
use hostkeeper_oidc::Verified;
use hostkeeper_proto::hostkeeper::agent::v1::coordinator_server::CoordinatorServer;
use hostkeeper_proto::hostkeeper::operator::v1::alerts_server::AlertsServer;
use hostkeeper_proto::hostkeeper::operator::v1::api_tokens_server::ApiTokensServer;
use hostkeeper_proto::hostkeeper::operator::v1::audit_server::AuditServer;
use hostkeeper_proto::hostkeeper::operator::v1::console_server::ConsoleServer;
use hostkeeper_proto::hostkeeper::operator::v1::enrollment_server::EnrollmentServer;
use hostkeeper_proto::hostkeeper::operator::v1::hardware_server::HardwareServer;
use hostkeeper_proto::hostkeeper::operator::v1::host_groups_server::HostGroupsServer;
use hostkeeper_proto::hostkeeper::operator::v1::hosts_server::HostsServer;
use hostkeeper_proto::hostkeeper::operator::v1::layout_server::LayoutServer;
use hostkeeper_proto::hostkeeper::operator::v1::maintenance_server::MaintenanceServer;
use hostkeeper_proto::hostkeeper::operator::v1::releases_server::ReleasesServer;
use hostkeeper_proto::hostkeeper::operator::v1::repositories_server::RepositoriesServer;
use hostkeeper_proto::hostkeeper::operator::v1::rollouts_server::RolloutsServer;
use hostkeeper_proto::hostkeeper::operator::v1::services_server::ServicesServer;
use hostkeeper_proto::hostkeeper::operator::v1::ssh_server::SshServer;
use hostkeeper_proto::hostkeeper::operator::v1::users_server::UsersServer;
use hostkeeper_proto::hostkeeper::operator::v1::xcode_server::XcodeServer;
use hostkeeper_wire::wire::MAX_HEARTBEAT_BYTES;
use http_body_util::{Either, Full};
use hyper::body::Body;
use hyper::header::CONTENT_TYPE;
use hyper::{HeaderMap, Method, Request, Response, StatusCode, Version};
use tonic::body::Body as GrpcBody;
use tonic::codegen::Service;
use tonic::{Code, Status};

use self::agent::{AgentService, beat_status};
use self::operator::{
    AuditService, EnrollmentService, HostsService, ReleasesService, RolloutsService,
    ServicesService,
};
use self::operator_accounts::{ApiTokensService, UsersService};
use self::operator_alerts::AlertsService;
use self::operator_console::ConsoleService;
use self::operator_hardware::HardwareService;
use self::operator_host_groups::HostGroupsService;
use self::operator_layout::LayoutService;
use self::operator_maintenance::MaintenanceService;
use self::operator_repositories::RepositoriesService;
use self::operator_ssh::SshService;
use self::operator_xcode::XcodeService;
use self::refusal::token_status;
use crate::enrollment::MAX_MESSAGE_BYTES;
use crate::http::{
    BoxError, MAX_HOST_GROUPS_PUT_BYTES, MAX_OPERATOR_BYTES, MAX_SET_DESIRED_BYTES,
    MAX_TUNNEL_FRAME_BYTES, Peer, Surface, bearer_in, beat_caller, error, handle,
};
use crate::identity::Identity;
use crate::operator::Caller;
use crate::repository_serve::{PREFIX, serve};
use crate::service::{CiRefused, Coordinator, MAX_BEARER_BYTES};
use crate::tokens::Operator;
use crate::wait::CallLimit;

pub(crate) mod agent;
mod beat_map;
pub(crate) mod gateway;
mod not_yet;
pub(crate) mod operator;
mod operator_accounts;
mod operator_alerts;
mod operator_console;
mod operator_hardware;
mod operator_host_groups;
mod operator_layout;
mod operator_maintenance;
mod operator_repositories;
mod operator_ssh;
mod operator_xcode;
pub(crate) mod refusal;
pub(crate) mod report;

#[cfg(test)]
mod tests;

/// The feature an agent announces to say it may send its heartbeat as a gRPC call. The
/// coordinator advertises it ([`crate::service::FEATURES`]) to an agent that announced it.
pub const GRPC_FEATURE: &str = "grpc-v1";

/// The gRPC path of every method of the operator API that no handler serves yet: each is
/// answered `UNIMPLEMENTED`, with no message, until the coordinator has the handler. A method
/// added to a proto is listed here until its handler lands, and the router answers it before it
/// reads any credential ([`admit_via`]). Every method has its handler now: the list is empty.
pub const PENDING: &[&str] = &[];

/// The body of an answer: the bytes of a JSON route or the gateway, or a gRPC response or the
/// streamed bytes of a private repository's file.
pub type RouteBody = Either<Full<Bytes>, GrpcBody>;

/// The full name of the agent's service.
const AGENT: &str = "hostkeeper.agent.v1.Coordinator";
/// The full name of the operator API's `Hosts`.
const HOSTS: &str = "hostkeeper.operator.v1.Hosts";
/// The full name of the operator API's `Releases`.
const RELEASES: &str = "hostkeeper.operator.v1.Releases";
/// The full name of the operator API's `Services`.
const SERVICES: &str = "hostkeeper.operator.v1.Services";
/// The full name of the operator API's `Enrollment`.
const ENROLLMENT: &str = "hostkeeper.operator.v1.Enrollment";
/// The full name of the operator API's `Audit`.
const AUDIT: &str = "hostkeeper.operator.v1.Audit";
/// The full name of the operator API's `Alerts`.
const ALERTS: &str = "hostkeeper.operator.v1.Alerts";
/// The full name of the operator API's `Rollouts`.
const ROLLOUTS: &str = "hostkeeper.operator.v1.Rollouts";
/// The full name of the operator API's `Repositories`.
const REPOSITORIES: &str = "hostkeeper.operator.v1.Repositories";
/// The full name of the operator API's `HostGroups`.
const HOST_GROUPS: &str = "hostkeeper.operator.v1.HostGroups";
/// The full name of the operator API's `Users`.
const USERS: &str = "hostkeeper.operator.v1.Users";
/// The full name of the operator API's `ApiTokens`.
const API_TOKENS: &str = "hostkeeper.operator.v1.ApiTokens";
/// The full name of the operator API's `Layout`.
const LAYOUT: &str = "hostkeeper.operator.v1.Layout";
/// The full name of the operator API's `Ssh`.
const SSH: &str = "hostkeeper.operator.v1.Ssh";
/// The full name of the operator API's `Console`.
const CONSOLE: &str = "hostkeeper.operator.v1.Console";
/// The full name of the operator API's `Xcode`.
const XCODE: &str = "hostkeeper.operator.v1.Xcode";
/// The full name of the operator API's `Maintenance`.
const MAINTENANCE: &str = "hostkeeper.operator.v1.Maintenance";
/// The full name of the operator API's `Hardware`.
const HARDWARE: &str = "hostkeeper.operator.v1.Hardware";

/// The path of `Coordinator.Heartbeat`, which needs a client certificate that names a host.
const HEARTBEAT: &str = "/hostkeeper.agent.v1.Coordinator/Heartbeat";
/// The path of `Repositories.Put`, which takes the operator's token and a keyring of up to 64 KiB.
const REPOSITORIES_PUT: &str = "/hostkeeper.operator.v1.Repositories/Put";
/// The path of `HostGroups.Put`, which takes the operator's token and a body of up to 64 KiB.
const HOST_GROUPS_PUT: &str = "/hostkeeper.operator.v1.HostGroups/Put";
/// The path of `Ssh.Tunnel`, whose frames carry up to 16 KiB of data.
const SSH_TUNNEL: &str = "/hostkeeper.operator.v1.Ssh/Tunnel";
/// The path of `Releases.SetDesired`, which takes CI's token or the operator's.
const SET_DESIRED: &str = "/hostkeeper.operator.v1.Releases/SetDesired";
/// The path of `Releases.Converge`, which takes CI's token or the operator's: it changes nothing.
const CONVERGE: &str = "/hostkeeper.operator.v1.Releases/Converge";
/// The path of `Releases.WaitConverged`, which takes CI's token or the operator's, as `Converge`.
const WAIT_CONVERGED: &str = "/hostkeeper.operator.v1.Releases/WaitConverged";
/// The path of `Releases.GetRelease`, which takes CI's token or the operator's: it changes
/// nothing.
const GET_RELEASE: &str = "/hostkeeper.operator.v1.Releases/GetRelease";

/// What the router learned of a caller before it read the request; the adapter finds it in the
/// request's extensions.
#[derive(Clone)]
pub(crate) enum Admitted {
    /// `Enroll` and `Poll`, which take no credential here, and `Renew`, which takes the
    /// peer's certificate (none when the peer presented none).
    Peer(Peer),
    /// `Heartbeat`: the host the certificate names, and whether it retires.
    Host {
        /// The host and its role.
        identity: Identity,
        /// Whether its heartbeat is heard for its final report only.
        retiring: bool,
    },
    /// `SetDesired`, `Converge` and `WaitConverged` with CI's token: the verified token.
    Ci(Verified),
    /// An operator method with the operator's token, or, on the JSON gateway, the session of a
    /// signed-in user (`SetDesired`, `Converge` and `WaitConverged` among them): the operator.
    Operator {
        /// Who calls.
        caller: Caller,
    },
}

impl fmt::Debug for Admitted {
    /// Names the variant and who is admitted; never the bearer token.
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Peer(peer) => f
                .debug_tuple("Peer")
                .field(&peer.as_ref().map(|der| der.len()))
                .finish(),
            Self::Host { identity, retiring } => f
                .debug_struct("Host")
                .field("identity", identity)
                .field("retiring", retiring)
                .finish(),
            Self::Ci(verified) => f.debug_tuple("Ci").field(verified).finish(),
            Self::Operator { caller } => {
                f.debug_struct("Operator").field("caller", caller).finish()
            }
        }
    }
}

/// The full name of the service `path` (`/<package>.<Service>/<Method>`) names.
fn service_of(path: &str) -> Option<&str> {
    Some(path.strip_prefix('/')?.split_once('/')?.0)
}

/// The bearer token of `headers`, if it is no longer than the most the coordinator looks at.
fn bearer(headers: &HeaderMap) -> Option<&str> {
    bearer_in(headers).filter(|token| token.len() <= MAX_BEARER_BYTES)
}

/// Which listener's services a path names.
#[derive(Clone, Copy)]
enum Served {
    /// The agent's service, on the heartbeat listener.
    Agent,
    /// One of the operator API's, on the private listener.
    Operator,
}

/// How a call reached the credential step: over gRPC, which reads the `Authorization` header
/// and nothing else, or over the JSON gateway, the one place the session cookie of a signed-in
/// browser is read (`docs/design/operator-login.md`, section 5.3).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Transport<'a> {
    /// A gRPC call.
    Grpc,
    /// A call of the JSON gateway, made to `authority` (the `Host` of the request), which a
    /// session's call is checked against.
    Gateway {
        /// The authority the request was made to.
        authority: Option<&'a str>,
    },
}

/// The methods only a signed-in person's session may call: a bearer is refused them as
/// `PERMISSION_DENIED` `session_required`. A method is named here, beside the others of its
/// service, when it must not be done by a token a script holds. None is, now that the `Mdm`
/// service, whose credential writes were the ones, is no longer served.
pub(crate) const SESSION_ONLY: &[&str] = &[];

/// The credential step of a gRPC call, or a gateway call, of `path` on `surface` from `peer`
/// with `headers`: who the caller is, before any of the request is read. A gRPC call never has
/// the cookie read; for the gateway see [`admit_via`].
///
/// # Errors
/// `UNIMPLEMENTED` for a path whose service this surface does not serve. Otherwise the
/// refusal of the service the path names, as a status whose message is its token: a
/// heartbeat's `forbidden` or `denied`; for `SetDesired`, `Converge`, `WaitConverged` and
/// `GetRelease` with no operator token,
/// CI's `unauthorized` or `keys_unavailable`; the operator's `unauthorized` or `forbidden`.
pub(crate) async fn admit(
    coordinator: &Coordinator,
    surface: Surface,
    path: &str,
    peer: &Peer,
    headers: &HeaderMap,
) -> Result<Admitted, Status> {
    admit_via(
        coordinator,
        surface,
        path,
        peer,
        headers,
        Transport::Grpc,
        SESSION_ONLY,
    )
    .await
}

/// [`admit`] for a call that came by `transport`, with the methods `session_only` held back from
/// a bearer.
///
/// On the gateway, a request with no `Authorization` header and the cookie of a live session is
/// the session's call: its user is the operator. It is refused `PERMISSION_DENIED` with `csrf`
/// unless it passes the checks of a session's call ([`crate::login::session_request_ok`]), and
/// with `password_change_required` while the session's user must choose a new password. A
/// request with an `Authorization` header never has its cookie read, and a cookie that names no
/// live session is no credential. A method of `session_only` refuses a bearer
/// `PERMISSION_DENIED` `session_required`. A method of [`PENDING`] is `UNIMPLEMENTED`, with no
/// message, before anything else is read.
///
/// # Errors
/// As [`admit`], and the two refusals of a session's call.
pub(crate) async fn admit_via(
    coordinator: &Coordinator,
    surface: Surface,
    path: &str,
    peer: &Peer,
    headers: &HeaderMap,
    transport: Transport<'_>,
    session_only: &[&str],
) -> Result<Admitted, Status> {
    if PENDING.contains(&path) {
        return Err(Status::unimplemented(""));
    }
    let served = match (surface, service_of(path)) {
        (Surface::Heartbeat, Some(AGENT)) => Served::Agent,
        (
            Surface::Control,
            Some(
                HOSTS | RELEASES | SERVICES | ENROLLMENT | AUDIT | ALERTS | ROLLOUTS | REPOSITORIES
                | HOST_GROUPS | USERS | API_TOKENS | LAYOUT | SSH | CONSOLE | XCODE | MAINTENANCE
                | HARDWARE,
            ),
        ) => Served::Operator,
        _ => return Err(Status::unimplemented("")),
    };
    match served {
        Served::Agent if path == HEARTBEAT => {
            let caller = beat_caller(coordinator, peer).map_err(beat_status)?;
            Ok(Admitted::Host {
                identity: caller.identity,
                retiring: caller.retiring,
            })
        }
        Served::Agent => Ok(Admitted::Peer(peer.clone())),
        Served::Operator => {
            if let Some(admitted) = session_call(coordinator, headers, transport)? {
                return Ok(admitted);
            }
            let admitted = if [SET_DESIRED, CONVERGE, WAIT_CONVERGED, GET_RELEASE].contains(&path) {
                // An operator's token is told before CI's is verified: it is no CI token and
                // spends none.
                match coordinator.operator(bearer(headers)) {
                    Ok(name) => Admitted::Operator {
                        caller: Caller::Operator(name),
                    },
                    Err(_) => Admitted::Ci(ci_token(coordinator, headers).await?),
                }
            } else {
                operator_token(coordinator, headers).await?
            };
            match admitted {
                Admitted::Operator { .. } | Admitted::Ci(_) if session_only.contains(&path) => {
                    Err(token_status(Code::PermissionDenied, "session_required"))
                }
                admitted => Ok(admitted),
            }
        }
    }
}

/// The operator the session of a gateway call is, if the call is a session's: it has no
/// `Authorization` header and its cookie names a live session.
///
/// # Errors
/// `PERMISSION_DENIED`: `csrf` for a call that fails the checks of a session's call, and
/// `password_change_required` for one of a user who must change the password first.
fn session_call(
    coordinator: &Coordinator,
    headers: &HeaderMap,
    transport: Transport<'_>,
) -> Result<Option<Admitted>, Status> {
    let Transport::Gateway { authority } = transport else {
        return Ok(None);
    };
    let Some(held) = coordinator
        .login()
        .and_then(|login| crate::login::held(login, headers))
    else {
        return Ok(None);
    };
    if !crate::login::session_request_ok(&held.view, headers, authority) {
        return Err(token_status(Code::PermissionDenied, "csrf"));
    }
    if held.view.must_change {
        return Err(token_status(
            Code::PermissionDenied,
            "password_change_required",
        ));
    }
    // A user's name is a token's name, so this holds for every user the store can make.
    Ok(held
        .view
        .username
        .parse()
        .ok()
        .map(|name| Admitted::Operator {
            caller: Caller::Operator(Operator::named(name)),
        }))
}

/// CI's token in `headers`, verified.
async fn ci_token(coordinator: &Coordinator, headers: &HeaderMap) -> Result<Verified, Status> {
    coordinator
        .ci(bearer(headers))
        .await
        .map_err(|why| match why {
            CiRefused::Unauthorized(_) => token_status(Code::Unauthenticated, "unauthorized"),
            CiRefused::Unavailable => token_status(Code::Unavailable, "keys_unavailable"),
        })
}

/// The operator `headers` name. CI's token is no operator's: it is `forbidden`.
async fn operator_token(
    coordinator: &Coordinator,
    headers: &HeaderMap,
) -> Result<Admitted, Status> {
    match coordinator.caller(bearer(headers)).await {
        caller @ Caller::Operator(_) => Ok(Admitted::Operator { caller }),
        Caller::Ci => Err(token_status(Code::PermissionDenied, "forbidden")),
        Caller::Anonymous => Err(token_status(Code::Unauthenticated, "unauthorized")),
    }
}

/// Calls the tonic server `server` with `request`, in process. A generated server is always
/// ready and never fails: a refusal is in the response.
async fn call<S, B>(mut server: S, request: Request<B>) -> Response<GrpcBody>
where
    S: Service<Request<B>, Response = Response<GrpcBody>, Error = Infallible> + Send,
    S::Future: Send,
    B: Send,
{
    let Ok(()) = std::future::poll_fn(|cx| server.poll_ready(cx)).await;
    let Ok(response) = server.call(request).await;
    response
}

/// The most bytes an operator's call of `path` reads: [`MAX_SET_DESIRED_BYTES`] for
/// `SetDesired` and `Repositories.Put`, [`MAX_HOST_GROUPS_PUT_BYTES`] for `HostGroups.Put`,
/// [`MAX_TUNNEL_FRAME_BYTES`] for each frame of `Ssh.Tunnel`, [`MAX_OPERATOR_BYTES`] for every
/// other method.
pub(crate) fn operator_limit(path: &str) -> usize {
    if path == SET_DESIRED || path == REPOSITORIES_PUT {
        MAX_SET_DESIRED_BYTES
    } else if path == HOST_GROUPS_PUT {
        MAX_HOST_GROUPS_PUT_BYTES
    } else if path == SSH_TUNNEL {
        MAX_TUNNEL_FRAME_BYTES
    } else {
        MAX_OPERATOR_BYTES
    }
}

/// Serves the gRPC call `request` with the tonic server of its service, in process, with
/// `admitted` in its extensions for the adapter. The service's message limit applies to the
/// request: 16 KiB for a heartbeat, 8 KiB for `Enroll`, `Poll` and `Renew`, 256 KiB for
/// `SetDesired` and `Repositories.Put`, 64 KiB for `HostGroups.Put`, 16 KiB and 64 bytes for each
/// frame of `Ssh.Tunnel` ([`operator_limit`]), 4 KiB for every other operator's call. A path of a
/// service this coordinator does not serve is `UNIMPLEMENTED`.
pub(crate) async fn serve_admitted<B>(
    coordinator: &Arc<Coordinator>,
    admitted: Admitted,
    mut request: Request<B>,
) -> Response<GrpcBody>
where
    B: Body + Send + 'static,
    B::Error: Into<BoxError> + Send + 'static,
{
    request.extensions_mut().insert(admitted);
    let coordinator = Arc::clone(coordinator);
    let path = request.uri().path();
    match service_of(path) {
        Some(AGENT) => {
            let limit = if path == HEARTBEAT {
                MAX_HEARTBEAT_BYTES
            } else {
                MAX_MESSAGE_BYTES
            };
            let server = CoordinatorServer::new(AgentService::new(coordinator))
                .max_decoding_message_size(limit);
            call(server, request).await
        }
        Some(HOSTS) => {
            let server = HostsServer::new(HostsService::new(coordinator))
                .max_decoding_message_size(MAX_OPERATOR_BYTES);
            call(server, request).await
        }
        Some(RELEASES) => {
            let server = ReleasesServer::new(ReleasesService::new(coordinator))
                .max_decoding_message_size(operator_limit(path));
            call(server, request).await
        }
        Some(SERVICES) => {
            let server = ServicesServer::new(ServicesService::new(coordinator))
                .max_decoding_message_size(MAX_OPERATOR_BYTES);
            call(server, request).await
        }
        Some(ENROLLMENT) => {
            let server = EnrollmentServer::new(EnrollmentService::new(coordinator))
                .max_decoding_message_size(MAX_OPERATOR_BYTES);
            call(server, request).await
        }
        Some(AUDIT) => {
            let server = AuditServer::new(AuditService::new(coordinator))
                .max_decoding_message_size(MAX_OPERATOR_BYTES);
            call(server, request).await
        }
        Some(ALERTS) => {
            let server = AlertsServer::new(AlertsService::new(coordinator))
                .max_decoding_message_size(MAX_OPERATOR_BYTES);
            call(server, request).await
        }
        Some(ROLLOUTS) => {
            let server = RolloutsServer::new(RolloutsService::new(coordinator))
                .max_decoding_message_size(MAX_OPERATOR_BYTES);
            call(server, request).await
        }
        Some(REPOSITORIES) => {
            let server = RepositoriesServer::new(RepositoriesService::new(coordinator))
                .max_decoding_message_size(operator_limit(path));
            call(server, request).await
        }
        Some(HOST_GROUPS) => {
            let server = HostGroupsServer::new(HostGroupsService::new(coordinator))
                .max_decoding_message_size(operator_limit(path));
            call(server, request).await
        }
        Some(USERS) => {
            let server = UsersServer::new(UsersService::new(coordinator))
                .max_decoding_message_size(MAX_OPERATOR_BYTES);
            call(server, request).await
        }
        Some(API_TOKENS) => {
            let server = ApiTokensServer::new(ApiTokensService::new(coordinator))
                .max_decoding_message_size(MAX_OPERATOR_BYTES);
            call(server, request).await
        }
        Some(LAYOUT) => {
            let server = LayoutServer::new(LayoutService::new(coordinator))
                .max_decoding_message_size(MAX_OPERATOR_BYTES);
            call(server, request).await
        }
        Some(SSH) => {
            let server = SshServer::new(SshService::new(coordinator))
                .max_decoding_message_size(operator_limit(path));
            call(server, request).await
        }
        Some(CONSOLE) => {
            let server = ConsoleServer::new(ConsoleService::new(coordinator))
                .max_decoding_message_size(MAX_OPERATOR_BYTES);
            call(server, request).await
        }
        Some(XCODE) => {
            let server = XcodeServer::new(XcodeService::new(coordinator))
                .max_decoding_message_size(MAX_OPERATOR_BYTES);
            call(server, request).await
        }
        Some(MAINTENANCE) => {
            let server = MaintenanceServer::new(MaintenanceService::new(coordinator))
                .max_decoding_message_size(MAX_OPERATOR_BYTES);
            call(server, request).await
        }
        Some(HARDWARE) => {
            let server = HardwareServer::new(HardwareService::new(coordinator))
                .max_decoding_message_size(MAX_OPERATOR_BYTES);
            call(server, request).await
        }
        _ => Status::unimplemented("").into_http(),
    }
}

/// Answers the gRPC call `request` that came in on `surface` from `peer`: the caller is
/// checked ([`admit`]) before the request is read, then the service of the path answers. A
/// call that has not been answered after `patience` is `DEADLINE_EXCEEDED`: the bound covers the
/// read of the request and the adapter, whose handlers do not await but one, so the bound cuts
/// only a request that has not arrived. That one is a held `WaitConverged`, whose bound is moved
/// to its `wait_secs` plus one patience once it is held ([`CallLimit`]).
pub(crate) async fn grpc<B>(
    coordinator: &Arc<Coordinator>,
    surface: Surface,
    peer: &Peer,
    mut request: Request<B>,
    patience: Duration,
) -> Response<GrpcBody>
where
    B: Body + Send + 'static,
    B::Error: Into<BoxError> + Send + 'static,
{
    let admitted = match admit(
        coordinator,
        surface,
        request.uri().path(),
        peer,
        request.headers(),
    )
    .await
    {
        Ok(admitted) => admitted,
        Err(status) => return status.into_http(),
    };
    let limit = CallLimit::new(patience);
    request.extensions_mut().insert(limit.clone());
    match limit
        .bound(serve_admitted(coordinator, admitted, request))
        .await
    {
        Some(response) => response,
        None => Status::new(Code::DeadlineExceeded, "").into_http(),
    }
}

/// Whether `headers` say the body is gRPC.
fn is_grpc(headers: &HeaderMap) -> bool {
    headers
        .get(CONTENT_TYPE)
        .is_some_and(|value| value.as_bytes().starts_with(b"application/grpc"))
}

/// Answers one request that came in on `surface` from `peer`.
///
/// A call over HTTP/2 with a gRPC content type is a gRPC call ([`grpc`]). Otherwise, on the
/// private listener, a `POST` of a path that names a method of the operator API is the
/// gateway's ([`gateway::answer`]), and any other method of such a path is a 405. On the
/// heartbeat listener a path under `/repositories/` is a private repository's
/// ([`crate::repository_serve`]), whose body is streamed. With an Xcode store (`--xcode-dir`), a
/// path under `/v1/xcode/` is the store's: an operator's upload on the private listener
/// ([`crate::xcode_put`]) and a Mac's read on the heartbeat listener ([`crate::xcode_get`]), each
/// streamed. Everything else is a JSON route ([`handle`]). A body that has not arrived whole after `patience` is a
/// bad request, or a deadline exceeded for gRPC. Before it is answered, the parts of the state
/// another coordinator changed are read again ([`Coordinator::refresh_caches`]); once it is
/// answered, the held waits read again.
pub async fn route<B>(
    coordinator: &Arc<Coordinator>,
    surface: Surface,
    peer: &Peer,
    request: Request<B>,
    patience: Duration,
) -> Response<RouteBody>
where
    B: Body + Send + 'static,
    B::Data: Send,
    B::Error: Into<BoxError> + Send + 'static,
{
    coordinator.refresh_caches();
    let answered = if request.version() == Version::HTTP_2 && is_grpc(request.headers()) {
        grpc(coordinator, surface, peer, request, patience)
            .await
            .map(Either::Right)
    } else if surface == Surface::Control && gateway::is_method(request.uri().path()).is_some() {
        let answered = if request.method() == Method::POST {
            gateway::answer(coordinator, peer, request, patience).await
        } else {
            error(StatusCode::METHOD_NOT_ALLOWED, "method_not_allowed")
        };
        answered.map(Either::Left)
    } else if surface == Surface::Heartbeat && request.uri().path().starts_with(PREFIX) {
        serve(coordinator, peer, request).await
    } else if let Some(store) = coordinator.xcode.store.clone()
        && request.uri().path().starts_with(crate::xcode_store::PREFIX)
    {
        match surface {
            Surface::Control => {
                crate::xcode_put::answer(coordinator, &store, peer, request, patience)
                    .await
                    .map(Either::Left)
            }
            Surface::Heartbeat => {
                crate::xcode_get::answer(coordinator, &store, peer, request).await
            }
        }
    } else {
        handle(coordinator, surface, peer, request, patience)
            .await
            .map(Either::Left)
    };
    coordinator.waits.changed();
    answered
}
