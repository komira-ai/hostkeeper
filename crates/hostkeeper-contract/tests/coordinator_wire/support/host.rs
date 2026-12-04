//! A stand-in host: an enrolled host with the certificate the coordinator issued it, which
//! heartbeats to the coordinator's heartbeat listener over gRPC with mutual TLS, as a daemon does.
//!
//! A host is made by [`super::Coordinator::enroll`], which does what a real host and its operator
//! do over the wire: the host posts its request (`Enroll`), the operator approves it into a host
//! group (`Enrollment.Approve`), and the host polls for its certificate (`Poll`, signed by its
//! key).

use std::net::SocketAddr;

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_proto::hostkeeper::agent::v1::coordinator_client::CoordinatorClient;
use tonic::Status;
use tonic::transport::{Certificate, Channel, ClientTlsConfig, Endpoint, Identity, Uri};

use super::PATIENCE;
use super::coordinator::Coordinator;
use super::daemon::Daemon;

/// A channel to the heartbeat listener at `addr`, TLS trusting the CA `ca_pem` for the name the
/// listener's certificate carries, presenting `identity` (a certificate and its key, PEM) when
/// given. It connects when first used, so a handshake the listener refuses is the status of the
/// call.
pub fn dial(addr: SocketAddr, ca_pem: &str, identity: Option<(&str, &str)>) -> Channel {
    let mut tls = ClientTlsConfig::new()
        .ca_certificate(Certificate::from_pem(ca_pem))
        .domain_name("localhost");
    if let Some((cert_pem, key_pem)) = identity {
        tls = tls.identity(Identity::from_pem(cert_pem, key_pem));
    }
    let uri: Uri = format!("https://{addr}").parse().expect("a URI");
    Endpoint::from(uri)
        .connect_timeout(PATIENCE)
        .timeout(PATIENCE)
        .tls_config(tls)
        .expect("a TLS configuration")
        .connect_lazy()
}

/// An enrolled host.
#[derive(Clone, Debug)]
pub struct Host {
    /// Its node id.
    pub id: String,
    /// The host group it was approved into.
    pub group: String,
    /// Its platform.
    pub platform: agent::Platform,
    pub(super) cert_pem: String,
    pub(super) key_pem: String,
    pub(super) ca_pem: String,
}

impl Host {
    /// A [`Daemon`] of this host's platform that lists `hostkeeper` and nothing else.
    pub fn daemon(&self) -> Daemon {
        Daemon::new(self.platform)
    }

    /// The heartbeat `request` of this host to the coordinator, over gRPC with this host's
    /// certificate: the answer, or the status the coordinator refused it with.
    pub async fn try_beat(
        &self,
        coordinator: &Coordinator,
        request: agent::HeartbeatRequest,
    ) -> Result<agent::HeartbeatResponse, Status> {
        let channel = dial(
            coordinator.heartbeat_addr(),
            &self.ca_pem,
            Some((self.cert_pem.as_str(), self.key_pem.as_str())),
        );
        CoordinatorClient::new(channel)
            .heartbeat(request)
            .await
            .map(tonic::Response::into_inner)
    }

    /// [`Host::try_beat`], failing the test when the coordinator refuses the heartbeat.
    pub async fn beat(
        &self,
        coordinator: &Coordinator,
        request: agent::HeartbeatRequest,
    ) -> agent::HeartbeatResponse {
        self.try_beat(coordinator, request)
            .await
            .unwrap_or_else(|status| panic!("the heartbeat of {} was refused: {status}", self.id))
    }

    /// The heartbeat `daemon` says, as [`Host::beat`].
    pub async fn report(
        &self,
        coordinator: &Coordinator,
        daemon: &Daemon,
    ) -> agent::HeartbeatResponse {
        self.beat(coordinator, daemon.request()).await
    }
}
