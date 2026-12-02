//! What the force command of a halt adds to the operator API: `HaltRecord.force_command` (5), the
//! `hk releases force` command that repairs the halt's host. A reader of the release before,
//! which knows `HaltRecord` fields 1 to 4, keeps field 5 as one it does not know and writes it
//! back byte for byte; this build reads a record that release wrote, with no field 5, as one with
//! an empty command. Those are the tests of rule B8 in both directions.

use prost::Message as _;
use prost_reflect::{DescriptorPool, DynamicMessage, Kind, MessageDescriptor, Value};
use prost_types::FileDescriptorSet;

use hostkeeper_proto::hostkeeper::operator::v1 as op;

const HALT_RECORD: &str = "hostkeeper.operator.v1.HaltRecord";

/// The descriptor set of this build.
fn current_pool() -> DescriptorPool {
    DescriptorPool::decode(hostkeeper_proto::FILE_DESCRIPTOR_SET).expect("decodes")
}

/// What a reader of the release before knows: this build's descriptors less `HaltRecord`
/// field 5.
fn release_before() -> DescriptorPool {
    let mut set =
        FileDescriptorSet::decode(hostkeeper_proto::FILE_DESCRIPTOR_SET).expect("decodes");
    let mut taken = 0;
    for file in &mut set.file {
        if file.package() != "hostkeeper.operator.v1" {
            continue;
        }
        for message in &mut file.message_type {
            if message.name() == "HaltRecord" {
                let before = message.field.len();
                message.field.retain(|field| field.number() != 5);
                taken += before - message.field.len();
            }
        }
    }
    assert_eq!(
        taken, 1,
        "this build has exactly one field past the release before"
    );
    DescriptorPool::from_file_descriptor_set(set).expect("the release before's set builds")
}

/// The message `HaltRecord` of `pool`.
fn halt_record(pool: &DescriptorPool) -> MessageDescriptor {
    pool.get_message_by_name(HALT_RECORD).expect("HaltRecord")
}

/// A standing halt with its force command.
fn record() -> op::HaltRecord {
    op::HaltRecord {
        node_id: "d1".to_owned(),
        check: "disk_full".to_owned(),
        target: "3.0".to_owned(),
        report: None,
        force_command: "printf '%s\\n' '{\"hosts\":{\"nodeIds\":[\"d1\"]}}' | hk releases force \
                        --service web --version 3.1 --reason 'repair: disk_full halt at 3.0' \
                        --request -"
            .to_owned(),
    }
}

/// Proves: a reader of the release before reads a halt record naming `force_command`, keeps it as
/// field 5 it does not know, reads the fields it knows as written, and writes back the bytes it
/// read; the generated type decodes them equal to the original.
/// Catches: a status with the command that a client of the release before refuses, drops, or
/// reads its other fields of differently.
#[test]
fn an_older_reader_keeps_the_force_command_and_writes_it_back() {
    let original = record();
    let bytes = original.encode_to_vec();

    let read = DynamicMessage::decode(halt_record(&release_before()), bytes.as_slice())
        .expect("the release before reads it");

    let kept: Vec<u32> = read.unknown_fields().map(|f| f.number()).collect();
    assert_eq!(kept, [5]);
    assert_eq!(
        read.get_field_by_name("node_id").as_deref(),
        Some(&Value::String("d1".to_owned()))
    );
    assert_eq!(
        read.get_field_by_name("check").as_deref(),
        Some(&Value::String("disk_full".to_owned()))
    );
    assert_eq!(read.encode_to_vec(), bytes, "written back byte for byte");
    assert_eq!(
        op::HaltRecord::decode(read.encode_to_vec().as_slice()).expect("decodes"),
        original
    );
}

/// Proves: this build reads a halt record the release before wrote, with no field 5, as one with
/// an empty command and every field that release wrote as written.
/// Catches: a record of the release before refused, or read as naming a command.
#[test]
fn this_build_reads_a_halt_record_with_no_command_as_empty() {
    let mut written = DynamicMessage::new(halt_record(&release_before()));
    written.set_field_by_name("node_id", Value::String("d1".to_owned()));
    written.set_field_by_name("check", Value::String("disk_full".to_owned()));
    written.set_field_by_name("target", Value::String("3.0".to_owned()));

    let read = op::HaltRecord::decode(written.encode_to_vec().as_slice()).expect("decodes");

    assert_eq!(
        read,
        op::HaltRecord {
            node_id: "d1".to_owned(),
            check: "disk_full".to_owned(),
            target: "3.0".to_owned(),
            report: None,
            force_command: String::new(),
        }
    );
}

/// Proves: `HaltRecord.force_command` is field 5, a plain `string` (not `optional`, not
/// repeated), named `forceCommand` in JSON, and its tag on the wire is `0x2a`.
/// Catches: a field given another number, type or name than the schema says, which a peer built
/// apart would read as something else.
#[test]
fn the_new_field_has_its_number_and_type() {
    let message = halt_record(&current_pool());
    let field = message
        .get_field_by_name("force_command")
        .expect("the field");
    assert_eq!(
        (
            field.number(),
            field.kind(),
            field.json_name(),
            field.is_list(),
            field.supports_presence()
        ),
        (5, Kind::String, "forceCommand", false, false)
    );
    let alone = op::HaltRecord {
        force_command: "x".to_owned(),
        ..op::HaltRecord::default()
    };
    assert_eq!(alone.encode_to_vec(), [0x2a, 1, b'x']);
}
