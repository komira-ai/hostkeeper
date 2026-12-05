//! `Alerts` of `hostkeeper.operator.v1` over [`Coordinator`]: `List`, `Acknowledge` and
//! `Rebaseline`.
//!
//! The adapter has no rule of its own: each method calls its handler ([`Coordinator::list_alerts`]
//! in [`crate::alerts`], [`Coordinator::acknowledge_alert`] and [`Coordinator::rebaseline_host`]
//! in [`crate::alerts_notes`]) with the caller the router admitted, and a refusal is the status
//! [`refusal::alerts`] makes of it. `Acknowledge` and `Rebaseline` write the audit and the host's
//! hardware event log, so each runs off the runtime's threads; a handler that did not finish is
//! `store_failed`.

use std::sync::Arc;

use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_proto::hostkeeper::operator::v1::AlertsRefusal;
use hostkeeper_proto::hostkeeper::operator::v1::alerts_server::Alerts as AlertsApi;
use tonic::{Request, Response, Status};

use super::operator::caller_of;
use super::refusal;
use crate::operator::Caller;
use crate::service::Coordinator;

/// The service of `Alerts`.
pub(crate) struct AlertsService {
    coordinator: Arc<Coordinator>,
}

impl AlertsService {
    /// The service over `coordinator`.
    pub(crate) fn new(coordinator: Arc<Coordinator>) -> Self {
        Self { coordinator }
    }

    /// `call` of `request`, off the runtime's threads.
    async fn run<Q, A>(
        &self,
        request: Request<Q>,
        call: fn(&Coordinator, &Caller, Q) -> Result<A, AlertsRefusal>,
    ) -> Result<Response<A>, Status>
    where
        Q: Send + 'static,
        A: Send + 'static,
    {
        let caller = caller_of(&request);
        let coordinator = Arc::clone(&self.coordinator);
        let message = request.into_inner();
        tokio::task::spawn_blocking(move || call(&coordinator, &caller, message))
            .await
            .unwrap_or(Err(AlertsRefusal::StoreFailed))
            .map(Response::new)
            .map_err(refusal::alerts)
    }
}

#[tonic::async_trait]
impl AlertsApi for AlertsService {
    async fn list(
        &self,
        request: Request<proto::ListAlertsRequest>,
    ) -> Result<Response<proto::ListAlertsResponse>, Status> {
        let caller = caller_of(&request);
        self.coordinator
            .list_alerts(&caller, request.into_inner())
            .map(Response::new)
            .map_err(refusal::alerts)
    }

    async fn acknowledge(
        &self,
        request: Request<proto::AcknowledgeAlertRequest>,
    ) -> Result<Response<proto::AcknowledgeAlertResponse>, Status> {
        self.run(request, Coordinator::acknowledge_alert).await
    }

    async fn rebaseline(
        &self,
        request: Request<proto::RebaselineHostRequest>,
    ) -> Result<Response<proto::RebaselineHostResponse>, Status> {
        self.run(request, Coordinator::rebaseline_host).await
    }
}
