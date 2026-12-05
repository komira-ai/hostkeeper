//! The status of every refusal value of `Alerts`: the code the proto's comment on the value
//! names, and a message that is exactly the value's token. The other services' are in
//! `refusal.rs`, which has no room for more rows.

use hostkeeper_proto::hostkeeper::operator::v1::AlertsRefusal;
use tonic::Code;

use super::refusal::assert_table;
use crate::grpc::refusal;

/// Proves that each value of `AlertsRefusal`, the three of `Alerts.List` and the five of
/// `Alerts.Acknowledge` and `Alerts.Rebaseline`, becomes the status its proto comment names:
/// `notes_required` and `invalid_request` `INVALID_ARGUMENT`, `unknown_alert` and `unknown_host`
/// `NOT_FOUND`, `audit_unavailable` `UNAVAILABLE`, each with its token as the whole message and
/// no details; and that `UNSPECIFIED` is `INTERNAL`. A value the enum gains that the table lacks
/// fails the test.
///
/// Catches: a new refusal value answered with the code of another, or with a message that is
/// not its token.
#[test]
fn every_alerts_refusal_value_has_the_code_and_token_its_proto_comment_names() {
    use Code::{
        Internal, InvalidArgument, NotFound, PermissionDenied, Unauthenticated, Unavailable,
    };

    assert_table(
        &[
            (AlertsRefusal::Unspecified, Internal, "unspecified"),
            (AlertsRefusal::Unauthorized, Unauthenticated, "unauthorized"),
            (AlertsRefusal::Forbidden, PermissionDenied, "forbidden"),
            (AlertsRefusal::StoreFailed, Internal, "store_failed"),
            (
                AlertsRefusal::NotesRequired,
                InvalidArgument,
                "notes_required",
            ),
            (
                AlertsRefusal::InvalidRequest,
                InvalidArgument,
                "invalid_request",
            ),
            (AlertsRefusal::UnknownAlert, NotFound, "unknown_alert"),
            (AlertsRefusal::UnknownHost, NotFound, "unknown_host"),
            (
                AlertsRefusal::AuditUnavailable,
                Unavailable,
                "audit_unavailable",
            ),
        ],
        refusal::alerts,
    );
}
