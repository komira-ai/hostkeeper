//! What the `probe` kind adds to the maintenance wire (`hostkeeper/agent/v1/maintenance.proto`):
//! `MaintenanceKind.PROBE` (5), `MaintenanceReport.probe` (10) and `MaintenanceReport.on_demand`
//! (11), with the messages `MaintenanceProbe` and `MaintenanceProbeStep`. The committed baseline
//! (`proto/compat/baseline.binpb`) predates the maintenance messages, so the release before is
//! this build's schema with those three additions taken out ([`release_before`]): a reader of that
//! release keeps a new report's fields as ones it does not know and writes them back byte for
//! byte, reads the kind as a number it does not know, and this build reads that release's report
//! with no probe and no kind on demand. These are the tests of rule B8 in both directions.
//!
//! So too what a daemon's refusal of a `maintain` order adds: `MaintenanceReport.refused` (12)
//! with the message `MaintainRefusal`, and the operator API's `MAINTENANCE_HOST_STEP_REFUSED`
//! (14), against [`before_refusal`]: this build's schema with exactly those taken out.

use prost::Message as _;
use prost_reflect::{DescriptorPool, DynamicMessage, Value};
use prost_types::FileDescriptorSet;

use hostkeeper_proto::hostkeeper::agent::v1 as agent;

/// The file of the maintenance messages.
const MAINTENANCE_FILE: &str = "hostkeeper/agent/v1/maintenance.proto";

/// This build's schema.
fn current_pool() -> DescriptorPool {
    DescriptorPool::decode(hostkeeper_proto::FILE_DESCRIPTOR_SET).expect("the set decodes")
}

/// This build's schema without what the probe adds: no `PROBE` value, no fields 10 and 11 of
/// `MaintenanceReport` (nor 12, `refused`, which came later), and neither of the probe's
/// messages. What a reader of the release before knows.
fn release_before() -> DescriptorPool {
    let mut set =
        FileDescriptorSet::decode(hostkeeper_proto::FILE_DESCRIPTOR_SET).expect("the set decodes");
    let file = set
        .file
        .iter_mut()
        .find(|file| file.name() == MAINTENANCE_FILE)
        .expect("the maintenance file");
    file.message_type
        .retain(|message| !["MaintenanceProbe", "MaintenanceProbeStep"].contains(&message.name()));
    let report = file
        .message_type
        .iter_mut()
        .find(|message| message.name() == "MaintenanceReport")
        .expect("MaintenanceReport");
    let before = report.field.len();
    report.field.retain(|field| field.number() < 10);
    assert_eq!(
        before - report.field.len(),
        3,
        "fields 10, 11 and 12 taken out"
    );
    let kind = file
        .enum_type
        .iter_mut()
        .find(|kind| kind.name() == "MaintenanceKind")
        .expect("MaintenanceKind");
    kind.value.retain(|value| value.number() != 5);
    DescriptorPool::decode(set.encode_to_vec().as_slice()).expect("the older set decodes")
}

/// The numbers of the fields `read` kept as unknown, each once.
fn kept(read: &DynamicMessage) -> Vec<u32> {
    let mut kept: Vec<u32> = read.unknown_fields().map(|f| f.number()).collect();
    kept.dedup();
    kept
}

/// A Mac's report after a probe, as this build's daemon sends it.
fn probed() -> agent::MaintenanceReport {
    agent::MaintenanceReport {
        looked_unix: 1_800_000_000,
        probe: Some(agent::MaintenanceProbe {
            run_id: "run-1800000000-1".to_owned(),
            probed_unix: 1_800_000_100,
            steps: vec![
                agent::MaintenanceProbeStep {
                    name: "console".to_owned(),
                    exit_code: Some(0),
                    output: "root".to_owned(),
                    cut: false,
                },
                agent::MaintenanceProbeStep {
                    name: "who".to_owned(),
                    exit_code: None,
                    output: String::new(),
                    cut: false,
                },
            ],
        }),
        on_demand: vec![agent::MaintenanceKind::Probe.into()],
        ..agent::MaintenanceReport::default()
    }
}

/// Catches: a report with a probe and the kinds on demand that a coordinator of the release
/// before refuses, drops, reads its other fields of differently, or writes back changed (it keeps
/// the report it read, and shows it). Proves the tags on the wire: field 10 (`0x52`) and field 11
/// (`0x5a`, packed) of `MaintenanceReport`.
#[test]
fn an_older_reader_keeps_a_probe_and_the_kinds_on_demand() {
    let older = release_before();
    let report_d = older
        .get_message_by_name("hostkeeper.agent.v1.MaintenanceReport")
        .expect("MaintenanceReport");
    assert!(report_d.get_field_by_name("probe").is_none());
    assert!(report_d.get_field_by_name("on_demand").is_none());
    let report = probed();
    let bytes = report.encode_to_vec();
    assert_eq!(
        agent::MaintenanceReport::decode(bytes.as_slice()).expect("decodes"),
        report
    );
    assert!(bytes.contains(&0x52));
    assert!(bytes.windows(3).any(|w| w == [0x5a, 1, 5]));
    let read = DynamicMessage::decode(report_d, bytes.as_slice()).expect("decodes");
    assert_eq!(kept(&read), [10, 11]);
    assert_eq!(
        read.get_field_by_name("looked_unix").as_deref(),
        Some(&Value::U64(1_800_000_000))
    );
    assert_eq!(read.encode_to_vec(), bytes, "written back byte for byte");
}

/// Catches: an order of the new kind that a daemon of the release before reads as another kind:
/// it reads the number 5, which its `MaintenanceKind` does not name, so its hook refuses the
/// parameters (`UnknownKind`) rather than apply something else. The coordinator never sends it
/// one: such a daemon lists no `on_demand`.
#[test]
fn an_older_reader_reads_the_probe_kind_as_a_number_it_does_not_know() {
    let older = release_before();
    let kind = older
        .get_enum_by_name("hostkeeper.agent.v1.MaintenanceKind")
        .expect("MaintenanceKind");
    assert!(kind.get_value(5).is_none());
    let maintain = agent::Maintain {
        run_id: "run-1".to_owned(),
        kinds: vec![agent::MaintenanceKind::Probe.into()],
        ..agent::Maintain::default()
    };
    let bytes = maintain.encode_to_vec();
    let read = DynamicMessage::decode(
        older
            .get_message_by_name("hostkeeper.agent.v1.Maintain")
            .expect("Maintain"),
        bytes.as_slice(),
    )
    .expect("decodes");
    assert_eq!(
        read.get_field_by_name("kinds").as_deref(),
        Some(&Value::List(vec![Value::EnumNumber(5)]))
    );
}

/// Catches: a report of the release before read with a probe or a kind on demand nobody wrote:
/// it reads with none, and the fields it had as they were written.
#[test]
fn the_release_befores_reports_read_without_a_probe() {
    let older = release_before();
    let mut report = DynamicMessage::new(
        older
            .get_message_by_name("hostkeeper.agent.v1.MaintenanceReport")
            .expect("MaintenanceReport"),
    );
    report.set_field_by_name("looked_unix", Value::U64(1_800_000_000));
    report.set_field_by_name("look_failed", Value::String("boot: exit 1".to_owned()));
    let read =
        agent::MaintenanceReport::decode(report.encode_to_vec().as_slice()).expect("decodes");
    assert_eq!(read.probe, None);
    assert!(read.on_demand.is_empty());
    assert_eq!(read.looked_unix, 1_800_000_000);
    assert_eq!(read.look_failed, "boot: exit 1");
}

/// Catches: a step that did not exit by itself read as one that exited 0, or a 0 lost on the
/// wire: `exit_code` keeps presence, so an exit of 0 is written and an absent one is not.
#[test]
fn an_exit_of_zero_is_distinct_from_none() {
    let exited = agent::MaintenanceProbeStep {
        exit_code: Some(0),
        ..agent::MaintenanceProbeStep::default()
    };
    assert_eq!(exited.encode_to_vec(), [0x10, 0]);
    assert_eq!(
        agent::MaintenanceProbeStep::decode(&[][..])
            .expect("decodes")
            .exit_code,
        None
    );
}

/// Catches: a new field or value given another number, label or type than the schema says, which
/// a peer built apart would read as something else.
#[test]
fn the_new_fields_and_the_kind_have_their_numbers_and_types() {
    let now = current_pool();
    let report = now
        .get_message_by_name("hostkeeper.agent.v1.MaintenanceReport")
        .expect("MaintenanceReport");
    let probe = report.get_field_by_name("probe").expect("probe");
    assert_eq!(
        (probe.number(), probe.supports_presence(), probe.is_list()),
        (10, true, false)
    );
    let on_demand = report.get_field_by_name("on_demand").expect("on_demand");
    assert_eq!((on_demand.number(), on_demand.is_list()), (11, true));
    let step = now
        .get_message_by_name("hostkeeper.agent.v1.MaintenanceProbeStep")
        .expect("MaintenanceProbeStep");
    let fields: Vec<(String, u32, bool)> = step
        .fields()
        .map(|f| (f.name().to_owned(), f.number(), f.supports_presence()))
        .collect();
    assert_eq!(
        fields,
        [
            ("name".to_owned(), 1, false),
            ("exit_code".to_owned(), 2, true),
            ("output".to_owned(), 3, false),
            ("cut".to_owned(), 4, false),
        ]
    );
    let kind = now
        .get_enum_by_name("hostkeeper.agent.v1.MaintenanceKind")
        .expect("MaintenanceKind");
    assert_eq!(
        kind.get_value_by_name("MAINTENANCE_KIND_PROBE")
            .expect("PROBE")
            .number(),
        5
    );
    assert_eq!(agent::MaintenanceKind::Probe as i32, 5);
}

/// The file of the operator API's maintenance messages.
const OPERATOR_FILE: &str = "hostkeeper/operator/v1/maintenance.proto";

/// This build's schema without what the refusal adds: no field 12 of `MaintenanceReport`, no
/// `MaintainRefusal`, and no `MAINTENANCE_HOST_STEP_REFUSED`. What a reader of the release before
/// knows.
fn before_refusal() -> DescriptorPool {
    let mut set =
        FileDescriptorSet::decode(hostkeeper_proto::FILE_DESCRIPTOR_SET).expect("the set decodes");
    let agent_file = set
        .file
        .iter_mut()
        .find(|file| file.name() == MAINTENANCE_FILE)
        .expect("the maintenance file");
    agent_file
        .message_type
        .retain(|message| message.name() != "MaintainRefusal");
    let report = agent_file
        .message_type
        .iter_mut()
        .find(|message| message.name() == "MaintenanceReport")
        .expect("MaintenanceReport");
    let before = report.field.len();
    report.field.retain(|field| field.number() != 12);
    assert_eq!(before - report.field.len(), 1, "field 12 taken out");
    let operator_file = set
        .file
        .iter_mut()
        .find(|file| file.name() == OPERATOR_FILE)
        .expect("the operator's maintenance file");
    let step = operator_file
        .enum_type
        .iter_mut()
        .find(|kind| kind.name() == "MaintenanceHostStep")
        .expect("MaintenanceHostStep");
    let before = step.value.len();
    step.value.retain(|value| value.number() != 14);
    assert_eq!(before - step.value.len(), 1, "14 taken out");
    DescriptorPool::decode(set.encode_to_vec().as_slice()).expect("the older set decodes")
}

/// A Linux report whose daemon refused a repair's order, as this build's daemon sends it.
fn refused() -> agent::MaintenanceReport {
    agent::MaintenanceReport {
        looked_unix: 1_800_000_000,
        on_demand: vec![agent::MaintenanceKind::Repair.into()],
        refused: Some(agent::MaintainRefusal {
            run_id: "run-1800000000-1".to_owned(),
            order_id: "maintain-run-1800000000-1".to_owned(),
            order_try: 1,
            refusal: "release_unreadable".to_owned(),
            detail: "hello: the manifest cannot be read".to_owned(),
        }),
        ..agent::MaintenanceReport::default()
    }
}

/// Catches: a report with a refusal that a coordinator of the release before refuses, drops,
/// reads its other fields of differently, or writes back changed: it keeps field 12 (`0x62`) as
/// one it does not know, and the report it read writes back byte for byte.
#[test]
fn an_older_reader_keeps_a_refusal_as_a_field_it_does_not_know() {
    let older = before_refusal();
    let report_d = older
        .get_message_by_name("hostkeeper.agent.v1.MaintenanceReport")
        .expect("MaintenanceReport");
    assert!(report_d.get_field_by_name("refused").is_none());
    assert!(
        older
            .get_message_by_name("hostkeeper.agent.v1.MaintainRefusal")
            .is_none()
    );
    let report = refused();
    let bytes = report.encode_to_vec();
    assert_eq!(
        agent::MaintenanceReport::decode(bytes.as_slice()).expect("decodes"),
        report
    );
    assert!(bytes.contains(&0x62));
    let read = DynamicMessage::decode(report_d, bytes.as_slice()).expect("decodes");
    assert_eq!(kept(&read), [12]);
    assert_eq!(
        read.get_field_by_name("looked_unix").as_deref(),
        Some(&Value::U64(1_800_000_000))
    );
    assert_eq!(read.encode_to_vec(), bytes, "written back byte for byte");
}

/// Catches: a report of the release before read with a refusal nobody wrote: it reads with none,
/// and an operator client of the release before reads a refused host's step as the number 14,
/// which it does not name, kept and written back, not as another step.
#[test]
fn the_release_befores_reports_read_without_a_refusal_and_its_clients_keep_the_step() {
    let older = before_refusal();
    let mut report = DynamicMessage::new(
        older
            .get_message_by_name("hostkeeper.agent.v1.MaintenanceReport")
            .expect("MaintenanceReport"),
    );
    report.set_field_by_name("looked_unix", Value::U64(1_800_000_000));
    let read =
        agent::MaintenanceReport::decode(report.encode_to_vec().as_slice()).expect("decodes");
    assert_eq!(read.refused, None);
    assert_eq!(read.looked_unix, 1_800_000_000);

    let step = older
        .get_enum_by_name("hostkeeper.operator.v1.MaintenanceHostStep")
        .expect("MaintenanceHostStep");
    assert!(step.get_value(14).is_none());
    let host = hostkeeper_proto::hostkeeper::operator::v1::MaintenanceHost {
        host_id: "node-03".to_owned(),
        step: hostkeeper_proto::hostkeeper::operator::v1::MaintenanceHostStep::Refused.into(),
        reason: "release_unreadable: hello".to_owned(),
        ..Default::default()
    };
    let bytes = host.encode_to_vec();
    let read = DynamicMessage::decode(
        older
            .get_message_by_name("hostkeeper.operator.v1.MaintenanceHost")
            .expect("MaintenanceHost"),
        bytes.as_slice(),
    )
    .expect("decodes");
    assert_eq!(
        read.get_field_by_name("step").as_deref(),
        Some(&Value::EnumNumber(14))
    );
    assert_eq!(read.encode_to_vec(), bytes, "written back byte for byte");
}

/// Catches: the refusal's field or message given another number, label or type than the schema
/// says, which a peer built apart would read as something else.
#[test]
fn the_refusal_has_its_numbers_and_types() {
    let now = current_pool();
    let report = now
        .get_message_by_name("hostkeeper.agent.v1.MaintenanceReport")
        .expect("MaintenanceReport");
    let field = report.get_field_by_name("refused").expect("refused");
    assert_eq!(
        (field.number(), field.supports_presence(), field.is_list()),
        (12, true, false)
    );
    let refusal = now
        .get_message_by_name("hostkeeper.agent.v1.MaintainRefusal")
        .expect("MaintainRefusal");
    let fields: Vec<(String, u32)> = refusal
        .fields()
        .map(|f| (f.name().to_owned(), f.number()))
        .collect();
    assert_eq!(
        fields,
        [
            ("run_id".to_owned(), 1),
            ("order_id".to_owned(), 2),
            ("order_try".to_owned(), 3),
            ("refusal".to_owned(), 4),
            ("detail".to_owned(), 5),
        ]
    );
}
