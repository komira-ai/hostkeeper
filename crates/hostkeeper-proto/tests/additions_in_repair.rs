//! `Convergence.in_repair` (field 11), added after `installer_dropped`: the node ids of a
//! service's hosts cordoned for repair, which the convergence counts nowhere. A reader of the
//! release before (the baseline, `proto/compat/baseline.binpb`) knows no such field, reads every
//! field it knows from a convergence that carries it, and writes it back unchanged; a convergence
//! the release before wrote reads with no host in repair.

use prost::Message as _;
use prost_reflect::{DescriptorPool, DynamicMessage, Value};

use hostkeeper_proto::hostkeeper::operator::v1 as op;

/// The descriptor set the last release committed: what a reader of that release knows.
fn baseline_pool() -> DescriptorPool {
    let bytes = include_bytes!("../proto/compat/baseline.binpb");
    DescriptorPool::decode(&bytes[..]).expect("the baseline decodes")
}

/// Catches the hosts in repair that a reader of the release before drops or cannot read past, a
/// field number another field of the release before holds, and a convergence of the release
/// before read as naming a host in repair.
#[test]
fn an_older_reader_keeps_the_hosts_in_repair() {
    let older = baseline_pool();
    let message = older
        .get_message_by_name("hostkeeper.operator.v1.Convergence")
        .expect("released");
    assert!(message.get_field_by_name("in_repair").is_none());
    assert!(message.get_field(11).is_none());
    let convergence = op::Convergence {
        desired: Some("2.0".to_owned()),
        state: op::ConvergenceState::Converged.into(),
        installer_dropped: vec!["d1".to_owned()],
        in_repair: vec!["d3".to_owned(), "d4".to_owned()],
        ..op::Convergence::default()
    };
    let bytes = convergence.encode_to_vec();
    assert_eq!(
        op::Convergence::decode(bytes.as_slice()).expect("decodes"),
        convergence
    );
    let read = DynamicMessage::decode(message.clone(), bytes.as_slice()).expect("decodes");
    assert_eq!(
        read.get_field_by_name("desired").as_deref(),
        Some(&Value::String("2.0".to_owned()))
    );
    let back = op::Convergence::decode(read.encode_to_vec().as_slice()).expect("decodes");
    assert_eq!(back, convergence);

    let mut written = DynamicMessage::new(message);
    written.set_field_by_name("desired", Value::String("2.0".to_owned()));
    let read = op::Convergence::decode(written.encode_to_vec().as_slice()).expect("decodes");
    assert!(read.in_repair.is_empty());
    assert_eq!(read.desired.as_deref(), Some("2.0"));
}
