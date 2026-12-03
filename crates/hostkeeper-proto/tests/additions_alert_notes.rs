//! What acknowledging an alert and rebaselining a host add to the wire, new since the committed
//! baseline (`proto/compat/baseline.binpb`, the release before): the calls `Alerts.Acknowledge`
//! and `Alerts.Rebaseline` with their messages (`proto/hostkeeper/operator/v1/alert_notes.proto`),
//! five values of `AlertsRefusal` (numbers 4 to 8), and the installed memory of
//! `Enrollment.UpdateRecordRequest` (two optional fields, numbers 5 and 6;
//! docs/design/host-health-alerts.md sections 4.3 and 5.2).
//!
//! Nothing existing changed: the release before knows none of the new names, a reader of it that
//! meets one of the new messages keeps every byte, and this build reads what that release could
//! send (a request of the shapes it knew) as the default of each new field. Those are the tests of
//! rule B8 in both directions.

use prost::Message as _;
use prost_reflect::{DescriptorPool, DynamicMessage};

use hostkeeper_proto::ctl::{COMMANDS, Command, FieldKind, Input, Label};
use hostkeeper_proto::hostkeeper::operator::v1 as op;

/// The descriptor set the last release committed: what a reader of that release knows.
fn baseline_pool() -> DescriptorPool {
    let bytes = include_bytes!("../proto/compat/baseline.binpb");
    DescriptorPool::decode(&bytes[..]).expect("the baseline decodes")
}

/// The descriptor set of this build.
fn current_pool() -> DescriptorPool {
    DescriptorPool::decode(hostkeeper_proto::FILE_DESCRIPTOR_SET).expect("this build's set decodes")
}

/// `message` encoded, after checking that the generated type reads it back as it was.
fn round_trip<M: prost::Message + Default + PartialEq + std::fmt::Debug>(message: &M) -> Vec<u8> {
    let bytes = message.encode_to_vec();
    assert_eq!(&M::decode(bytes.as_slice()).expect("decodes"), message);
    bytes
}

/// The command of `service` and `method`, from the generated table.
fn command_of(service: &str, method: &str) -> &'static Command {
    COMMANDS
        .iter()
        .find(|c| c.service == service && c.method == method)
        .expect("the command table lists the call")
}

/// The audit entry a call answers with.
fn entry(action: &str) -> op::AuditEntry {
    op::AuditEntry {
        seq: 7,
        action: action.to_owned(),
        node_id: Some("db-1".to_owned()),
        reason: Some("DIMM D1 swapped, ticket HW-12".to_owned()),
        ..op::AuditEntry::default()
    }
}

/// Proves: the four messages of the two calls are new since the release before, read back as
/// written, and kept byte for byte by a reader of that release.
/// Catches: a name the release before already knows (so not an addition), a message that does not
/// read back as written, and a reader of the release before that drops a byte of one.
#[test]
fn the_alert_note_messages_are_new_and_an_older_reader_keeps_their_bytes() {
    let older = baseline_pool();
    let blind = older
        .get_message_by_name("hostkeeper.operator.v1.ListHostsRequest")
        .expect("a message of the release before");
    assert_eq!(blind.fields().count(), 0);
    let messages = [
        (
            "hostkeeper.operator.v1.AcknowledgeAlertRequest",
            round_trip(&op::AcknowledgeAlertRequest {
                host_id: "db-1".to_owned(),
                finding: "memory_uncorrectable/DIMM D1".to_owned(),
                notes: "DIMM D1 swapped, ticket HW-12".to_owned(),
            }),
        ),
        (
            "hostkeeper.operator.v1.AcknowledgeAlertResponse",
            round_trip(&op::AcknowledgeAlertResponse {
                entry: Some(entry("alert_acknowledge")),
            }),
        ),
        (
            "hostkeeper.operator.v1.RebaselineHostRequest",
            round_trip(&op::RebaselineHostRequest {
                host_id: "db-1".to_owned(),
                notes: "16 GiB of DIMMs removed on purpose".to_owned(),
            }),
        ),
        (
            "hostkeeper.operator.v1.RebaselineHostResponse",
            round_trip(&op::RebaselineHostResponse {
                entry: Some(entry("alert_rebaseline")),
            }),
        ),
    ];
    for (name, bytes) in messages {
        assert!(older.get_message_by_name(name).is_none(), "{name} is new");
        assert!(
            current_pool().get_message_by_name(name).is_some(),
            "{name} is in this build"
        );
        let read = DynamicMessage::decode(blind.clone(), bytes.as_slice()).expect("decodes");
        assert_eq!(read.encode_to_vec(), bytes, "{name}");
    }
}

/// Proves: the numbers of the messages' fields are the ones the proto fixes (a field's tag byte is
/// its number shifted left three, plus the wire type 2 of a string or a message), and an empty
/// message reads as no host, no finding and no notes.
/// Catches: a field renumbered, which would turn a finding into notes for an older client.
#[test]
fn the_alert_note_fields_keep_their_numbers_and_an_empty_message_reads_as_defaults() {
    let acknowledge = op::AcknowledgeAlertRequest {
        host_id: "h".to_owned(),
        finding: "f".to_owned(),
        notes: "n".to_owned(),
    };
    assert_eq!(
        acknowledge.encode_to_vec(),
        [0x0a, 1, b'h', 0x12, 1, b'f', 0x1a, 1, b'n']
    );
    let rebaseline = op::RebaselineHostRequest {
        host_id: "h".to_owned(),
        notes: "n".to_owned(),
    };
    assert_eq!(rebaseline.encode_to_vec(), [0x0a, 1, b'h', 0x12, 1, b'n']);
    let response = op::RebaselineHostResponse {
        entry: Some(op::AuditEntry::default()),
    };
    assert_eq!(response.encode_to_vec(), [0x0a, 0]);

    assert_eq!(
        op::AcknowledgeAlertRequest::decode(&[][..]).expect("decodes"),
        op::AcknowledgeAlertRequest::default()
    );
    assert_eq!(
        op::RebaselineHostRequest::decode(&[][..]).expect("decodes"),
        op::RebaselineHostRequest::default()
    );
    assert!(
        op::AcknowledgeAlertResponse::decode(&[][..])
            .expect("decodes")
            .entry
            .is_none()
    );
}

/// Proves: the numbers of the refusal values are the ones the proto fixes, the values the release
/// before's enum (if it has one) lacks are exactly the new ones (4 to 8), and the tokens callers
/// branch on (the value's name without its prefix, in lower case) are the operator API's.
/// Catches: a value renumbered, renamed or dropped, which would turn one refusal into another for
/// an older client, and a new value that reuses a number the release before has.
#[test]
fn the_new_alert_refusals_have_fixed_numbers_and_tokens() {
    assert_eq!(
        [
            op::AlertsRefusal::Unspecified as i32,
            op::AlertsRefusal::Unauthorized as i32,
            op::AlertsRefusal::Forbidden as i32,
            op::AlertsRefusal::StoreFailed as i32,
            op::AlertsRefusal::NotesRequired as i32,
            op::AlertsRefusal::InvalidRequest as i32,
            op::AlertsRefusal::UnknownAlert as i32,
            op::AlertsRefusal::UnknownHost as i32,
            op::AlertsRefusal::AuditUnavailable as i32,
        ],
        [0, 1, 2, 3, 4, 5, 6, 7, 8]
    );
    let name = "hostkeeper.operator.v1.AlertsRefusal";
    if let Some(older) = baseline_pool().get_enum_by_name(name) {
        assert!(older.values().all(|value| value.number() < 4));
    }
    let current = current_pool();
    let refusal = current.get_enum_by_name(name).expect("the enum");
    let tokens: Vec<(i32, String)> = refusal
        .values()
        .skip(1)
        .map(|v| {
            (
                v.number(),
                v.name()
                    .trim_start_matches("ALERTS_REFUSAL_")
                    .to_ascii_lowercase(),
            )
        })
        .collect();
    let want: Vec<(i32, String)> = [
        "unauthorized",
        "forbidden",
        "store_failed",
        "notes_required",
        "invalid_request",
        "unknown_alert",
        "unknown_host",
        "audit_unavailable",
    ]
    .iter()
    .zip(1..)
    .map(|(token, number)| (number, (*token).to_owned()))
    .collect();
    assert_eq!(tokens, want);
}

/// Proves: the `Alerts` service now has `List`, `Acknowledge` and `Rebaseline`, all unary, with the
/// messages the design names, and neither new call is in the release before; the command table
/// (so `hk` and the web app's client) lists them as `alerts acknowledge` with the flags
/// `--host-id`, `--finding` and `--notes`, and `alerts rebaseline` with `--host-id` and
/// `--notes`, every one a plain string flag and none secret.
/// Catches: a call missing, renamed or streaming, one the command table does not list, and a
/// field `hk` would not take as a flag.
#[test]
fn the_alerts_service_has_its_two_new_unary_calls_in_the_command_table() {
    if let Some(older) = baseline_pool().get_service_by_name("hostkeeper.operator.v1.Alerts") {
        assert!(
            older
                .methods()
                .all(|m| m.name() != "Acknowledge" && m.name() != "Rebaseline")
        );
    }
    let pool = current_pool();
    let service = pool
        .get_service_by_name("hostkeeper.operator.v1.Alerts")
        .expect("this build serves Alerts");
    let methods: Vec<(String, String, String, bool)> = service
        .methods()
        .map(|method| {
            (
                method.name().to_owned(),
                method.input().name().to_owned(),
                method.output().name().to_owned(),
                method.is_client_streaming() || method.is_server_streaming(),
            )
        })
        .collect();
    let want = |name: &str, input: &str, output: &str| {
        (name.to_owned(), input.to_owned(), output.to_owned(), false)
    };
    assert_eq!(
        methods,
        [
            want("List", "ListAlertsRequest", "ListAlertsResponse"),
            want(
                "Acknowledge",
                "AcknowledgeAlertRequest",
                "AcknowledgeAlertResponse"
            ),
            want(
                "Rebaseline",
                "RebaselineHostRequest",
                "RebaselineHostResponse"
            ),
        ]
    );

    let cases: [(&str, &str, &[&str]); 2] = [
        (
            "Acknowledge",
            "acknowledge",
            &["host-id", "finding", "notes"],
        ),
        ("Rebaseline", "rebaseline", &["host-id", "notes"]),
    ];
    for (method, word, flags) in cases {
        let command = command_of("Alerts", method);
        assert_eq!(
            (
                command.service_command,
                command.method_command,
                command.path
            ),
            (
                "alerts",
                word,
                format!("/hostkeeper.operator.v1.Alerts/{method}").as_str()
            )
        );
        for field in command.fields {
            assert!(!field.secret, "{}", field.name);
            assert_eq!(field.input, Input::Flag, "{}", field.name);
            assert_eq!(field.kind, FieldKind::String, "{}", field.name);
        }
        let given: Vec<&str> = command.fields.iter().map(|field| field.flag).collect();
        assert_eq!(given, flags, "{method}");
    }
}

/// Proves: the installed memory of `UpdateRecordRequest` is two optional fields, 5 (bytes) and 6
/// (modules), that keep absent and zero apart on the wire (`0` and `0` clears the memory, none
/// leaves it), that a request of the shape before them reads with both absent and writes back
/// with neither, and that a reader of the release before keeps every byte of one that carries
/// them.
/// Catches: a field that is not optional (zero then reads as left as it is), a number moved, and a
/// request that an old client sent read as a request to clear the memory.
#[test]
fn the_installed_memory_fields_of_update_record_are_optional_and_additive() {
    let older = baseline_pool();
    let blind = older
        .get_message_by_name("hostkeeper.operator.v1.ListHostsRequest")
        .expect("a message of the release before");

    // Field 5 is a varint (tag 0x28), field 6 a varint (tag 0x30); given as zero, both are written.
    let cleared = op::UpdateRecordRequest {
        installed_memory_bytes: Some(0),
        memory_modules: Some(0),
        ..op::UpdateRecordRequest::default()
    };
    assert_eq!(round_trip(&cleared), [0x28, 0, 0x30, 0]);
    let set = op::UpdateRecordRequest {
        host_id: "db-1".to_owned(),
        installed_memory_bytes: Some(274_877_906_944),
        memory_modules: Some(16),
        ..op::UpdateRecordRequest::default()
    };
    let bytes = round_trip(&set);
    // 274877906944 is 2^38: five bytes of zero payload with the continuation bit, then 8.
    assert_eq!(
        bytes,
        [
            0x0a, 4, b'd', b'b', b'-', b'1', 0x28, 0x80, 0x80, 0x80, 0x80, 0x80, 0x08, 0x30, 16
        ]
    );
    let read = DynamicMessage::decode(blind, bytes.as_slice()).expect("decodes");
    assert_eq!(read.encode_to_vec(), bytes);

    // What the release before's callers sent: fields 1 and 4 only.
    let before = [0x0a, 4, b'd', b'b', b'-', b'1', 0x22, 1, b'n'];
    let request = op::UpdateRecordRequest::decode(&before[..]).expect("decodes");
    assert_eq!(
        request,
        op::UpdateRecordRequest {
            host_id: "db-1".to_owned(),
            notes: "n".to_owned(),
            ..op::UpdateRecordRequest::default()
        }
    );
    assert_eq!(
        (request.installed_memory_bytes, request.memory_modules),
        (None, None)
    );
    assert_eq!(request.encode_to_vec(), before);
}

/// Proves: the command table gives `hk enrollment update-record` the flags
/// `--installed-memory-bytes` and `--memory-modules`, optional 64-bit and 32-bit unsigned flags,
/// after the four it had, and the record's own fields 18 and 19 are the numbers `InventoryRecord`
/// pins.
/// Catches: a field the command line cannot give, and one given the wrong width.
#[test]
fn update_record_takes_the_installed_memory_as_flags() {
    let command = command_of("Enrollment", "UpdateRecord");
    assert_eq!(command.method_command, "update-record");
    let flags: Vec<&str> = command.fields.iter().map(|field| field.flag).collect();
    assert_eq!(
        flags,
        [
            "host-id",
            "data-macs",
            "bmc-mac",
            "notes",
            "installed-memory-bytes",
            "memory-modules"
        ]
    );
    let memory: Vec<_> = command.fields[4..]
        .iter()
        .map(|field| (field.kind, field.label, field.input))
        .collect();
    assert_eq!(
        memory,
        [
            (FieldKind::Uint64, Label::Optional, Input::Flag),
            (FieldKind::Uint32, Label::Optional, Input::Flag),
        ]
    );

    let pool = current_pool();
    let record = pool
        .get_message_by_name("hostkeeper.operator.v1.InventoryRecord")
        .expect("the record");
    let numbers: Vec<(String, u32)> = ["installed_memory_bytes", "memory_modules"]
        .iter()
        .map(|name| {
            let field = record.get_field_by_name(name).expect("the field");
            (field.name().to_owned(), field.number())
        })
        .collect();
    assert_eq!(
        numbers,
        [
            ("installed_memory_bytes".to_owned(), 18),
            ("memory_modules".to_owned(), 19)
        ]
    );
}
