//! The log tokens of the alert kinds, pinned: each `AlertKind` value's name without its prefix,
//! in lower case, is the `alert=` field of the coordinator's log line of that kind, and the
//! operator API's JSON spells the kind the same way. Moved here from `wire.rs`, unchanged but for
//! host health's kinds (25 to 32), to keep that file under 1000 lines.
//!
//! Also what `ALERT_KIND_HOST_REFUSES_JOBS` (34) adds, rule B8 in both directions: a reader of the
//! release before (this build's descriptor set with the value 34 taken out) keeps an alert of the
//! new kind as the number it does not name and writes it back byte for byte, and this build reads
//! an alert of the release before as written.

use prost::Message as _;
use prost_reflect::{DescriptorPool, DynamicMessage, MessageDescriptor, Value};
use prost_types::FileDescriptorSet;

use hostkeeper_proto::hostkeeper::operator::v1 as op;

/// Catches: a kind renamed, renumbered or inserted before the others, which would change a log
/// token operators search for.
#[test]
fn alert_kind_tokens_are_pinned() {
    let pool = DescriptorPool::decode(hostkeeper_proto::FILE_DESCRIPTOR_SET).expect("decodes");
    let kinds = pool
        .get_enum_by_name("hostkeeper.operator.v1.AlertKind")
        .expect("the enum");
    let tokens: Vec<(String, i32)> = kinds
        .values()
        .filter(|v| v.number() != 0)
        .map(|v| {
            let token = v.name().strip_prefix("ALERT_KIND_").expect("the prefix");
            (token.to_ascii_lowercase(), v.number())
        })
        .collect();
    let want: Vec<(String, i32)> = [
        "halt",
        "waiting_for_operator",
        "duplicate",
        "duplicate_claim_pending",
        "failed_canary",
        "held_on_bad_version",
        "abandoned_while_updating",
        "silent_host",
        "cert_near_expiry",
        "store_unreachable",
        "trusted_root",
        "push_cert_near_expiry",
        "mdm_tls_renewal_failed",
        "mdm_dns_credential_rejected",
        "mdm_identity_near_expiry",
        "prerequisite_failed",
        "xcode_release_waiting",
        "xcode_version_taken",
        "updates_due",
        "failed_update",
        "host_halt",
        "maintenance_halted",
        "maintenance_not_back",
        "repeated_deferral",
        "hardware_fault",
        "capacity_regressed",
        "storage_failing",
        "unexpected_reboot",
        "service_unhealthy",
        "service_crash_loop",
        "host_not_monitored",
        "bmc_missing",
        "silent_while_updating",
        "host_refuses_jobs",
    ]
    .iter()
    .zip(1..)
    .map(|(token, number)| ((*token).to_owned(), number))
    .collect();
    assert_eq!(tokens, want);
}

/// The message `Alert` of the release before `ALERT_KIND_HOST_REFUSES_JOBS`: this build's
/// descriptor set with the value 34 of `AlertKind` taken out, every other message and value as it
/// is.
fn alert_before_refuses_jobs() -> MessageDescriptor {
    let mut set =
        FileDescriptorSet::decode(hostkeeper_proto::FILE_DESCRIPTOR_SET).expect("decodes");
    let mut values = 0;
    for file in &mut set.file {
        if file.package() != "hostkeeper.operator.v1" {
            continue;
        }
        for kind in &mut file.enum_type {
            if kind.name() == "AlertKind" {
                let before = kind.value.len();
                kind.value.retain(|v| v.number() != 34);
                values += before - kind.value.len();
            }
        }
    }
    assert_eq!(
        values, 1,
        "this build has the value 34 the release before has not"
    );
    let pool = DescriptorPool::from_file_descriptor_set(set).expect("the release before's set");
    pool.get_message_by_name("hostkeeper.operator.v1.Alert")
        .expect("Alert")
}

/// Proves: a reader of the release before reads an alert of kind 34 as the number it does not
/// name, its host, reason, message and since as written, and writes back the bytes it read.
/// Catches: the alert of a host refusing jobs that a client of the release before refuses, reads
/// as another kind, or writes back changed.
#[test]
fn an_older_reader_keeps_a_host_refuses_jobs_alert_and_writes_it_back() {
    let alert = op::Alert {
        kind: op::AlertKind::HostRefusesJobs.into(),
        severity: op::AlertSeverity::Warning.into(),
        host_id: "mac-1".to_owned(),
        reason: "provider-down".to_owned(),
        since_unix: 1_800_000_000,
        message: "mac-1 has taken no job for 15 minutes".to_owned(),
        ..op::Alert::default()
    };
    let bytes = alert.encode_to_vec();
    let read = DynamicMessage::decode(alert_before_refuses_jobs(), bytes.as_slice())
        .expect("the release before reads it");
    assert_eq!(
        read.get_field_by_name("kind").as_deref(),
        Some(&Value::EnumNumber(34))
    );
    for (field, want) in [("host_id", "mac-1"), ("reason", "provider-down")] {
        assert_eq!(
            read.get_field_by_name(field).as_deref(),
            Some(&Value::String(want.to_owned())),
            "{field}"
        );
    }
    assert_eq!(
        read.get_field_by_name("since_unix").as_deref(),
        Some(&Value::U64(1_800_000_000))
    );
    assert_eq!(read.encode_to_vec(), bytes, "written back byte for byte");
}

/// Proves: this build reads an alert the release before wrote (a `silent_while_updating`, its
/// newest kind) as written, and `ALERT_KIND_HOST_REFUSES_JOBS` is 34 by name in the descriptors
/// and in the generated type.
/// Catches: a kind of the release before renumbered or read as the new one, and the new value given
/// another number than the schema says.
#[test]
fn this_build_reads_the_release_before_and_host_refuses_jobs_is_34() {
    let mut written = DynamicMessage::new(alert_before_refuses_jobs());
    written.set_field_by_name("kind", Value::EnumNumber(33));
    written.set_field_by_name("host_id", Value::String("d1".to_owned()));
    let read = op::Alert::decode(written.encode_to_vec().as_slice()).expect("decodes");
    let want = op::Alert {
        kind: op::AlertKind::SilentWhileUpdating.into(),
        host_id: "d1".to_owned(),
        ..op::Alert::default()
    };
    assert_eq!(read, want);
    let now = DescriptorPool::decode(hostkeeper_proto::FILE_DESCRIPTOR_SET).expect("decodes");
    let kinds = now
        .get_enum_by_name("hostkeeper.operator.v1.AlertKind")
        .expect("AlertKind");
    let value = kinds.get_value_by_name("ALERT_KIND_HOST_REFUSES_JOBS");
    assert_eq!(value.map(|value| value.number()), Some(34));
    assert_eq!(op::AlertKind::HostRefusesJobs as i32, 34);
}
