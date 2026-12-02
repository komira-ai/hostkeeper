//! `HaltRecord.force_command` of the status (the field 5 of the halt record): the `hk releases
//! force` command that repairs the host of a halt, by full equality, and the request it carries
//! read back as `hk` sends it.

use std::collections::BTreeMap;

use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_proto::hostkeeper::operator::v1::force_request::Targets;
use prost_reflect::{DescriptorPool, DynamicMessage};

use super::{conv, mapped, ops_with, status_of, svc};
use crate::converge::HaltNote;
use crate::desired::{Desired, RoleLimits};
use crate::grpc::report::status as map_status;
use crate::host_groups::{GroupMarks, GroupName};
use crate::ops::{Halt, HaltAck, HaltOrigin, OpsState, ServiceOps};
use crate::status::ServiceStatus;
use crate::testutil::version;

/// The halt record of `node` on `check` for `target`, with `report` and an empty force command: the
/// record of a status that has no desired version of the service.
pub(super) fn record(
    node: &str,
    check: &str,
    target: &str,
    report: Option<hostkeeper_proto::hostkeeper::agent::v1::UpdateResult>,
) -> proto::HaltRecord {
    proto::HaltRecord {
        node_id: node.to_owned(),
        check: check.to_owned(),
        target: target.to_owned(),
        report,
        force_command: String::new(),
    }
}

/// A service status whose desired version is `desired`.
fn desired_at(desired: &str) -> ServiceStatus {
    let mut one = svc(Vec::new());
    one.desired = Some(Desired {
        version: version(desired),
        max_updating: RoleLimits::default(),
        min_up: RoleLimits::default(),
        release_digest: None,
        release_index: None,
    });
    one
}

/// A halt of `node` on `check` while updating to `target`.
fn halt(node: &str, check: &str, target: &str) -> Halt {
    Halt {
        node_id: node.to_owned(),
        check: check.to_owned(),
        target: version(target),
        report: None,
        origin: HaltOrigin::Hook,
    }
}

/// Proves: a halt of a coordinator without host groups names the force command of its service,
/// the desired version, the host and the reason, with no `--host-group`, and the convergence's
/// halt of the same host names the same command.
/// Catches: a command that names a host group the coordinator has none of, or another version.
#[test]
fn a_legacy_halt_names_the_force_to_the_desired_version() {
    let mut one = desired_at("3.1");
    one.convergence = conv(crate::converge::State::Halted);
    one.convergence.halt = Some(HaltNote {
        node_id: "d1".to_owned(),
        check: "disk_full".to_owned(),
        target: version("3.0"),
    });
    let marks = ServiceOps {
        halt: Some(halt("d1", "disk_full", "3.0")),
        ..Default::default()
    };
    let command = "printf '%s\\n' '{\"hosts\":{\"nodeIds\":[\"d1\"]}}' | hk releases force \
                   --service web --version 3.1 --reason 'repair: disk_full halt at 3.0' \
                   --request -";

    let out = mapped(one, ops_with("web", marks));

    assert_eq!(
        out.marks.expect("marks").halt.expect("halt").force_command,
        command
    );
    assert_eq!(
        out.convergence
            .expect("convergence")
            .halt
            .expect("halt")
            .force_command,
        command
    );
}

/// Proves: a halt of a host group names the group's desired version and `--host-group`.
/// Catches: a group's halt repaired with the version of another group or with no group named,
/// which the coordinator refuses for a host of a group.
#[test]
fn a_group_halt_names_the_group_and_its_desired_version() {
    let group: GroupName = "edge".parse().expect("a group name");
    let mut ops = OpsState::default();
    ops.host_groups.0.insert(
        group.clone(),
        BTreeMap::from([(
            "web".to_owned(),
            GroupMarks {
                halt: Some(halt("n-1", "", "3.0")),
                ..Default::default()
            },
        )]),
    );
    let mut status = status_of(Vec::new(), ops);
    status.groups = Some(BTreeMap::from([(
        (group, "web".to_owned()),
        desired_at("3.1"),
    )]));

    let out = map_status(&status, "").services.remove(0);

    assert_eq!(
        out.marks.expect("marks").halt.expect("halt").force_command,
        "printf '%s\\n' '{\"hosts\":{\"nodeIds\":[\"n-1\"]}}' | hk releases force \
         --service web --version 3.1 --host-group edge --reason 'repair: unspecified halt at 3.0' \
         --request -"
    );
}

/// Proves: a halt with no desired version names no command, and a halt that was acknowledged or
/// seen names none either.
/// Catches: a command with an empty version, or one on a halt an operator has cleared.
#[test]
fn no_desired_version_and_cleared_halts_name_no_command() {
    let marks = ServiceOps {
        halt: Some(halt("d1", "disk_full", "3.0")),
        ..Default::default()
    };
    let out = mapped(svc(Vec::new()), ops_with("web", marks))
        .marks
        .expect("marks");
    assert_eq!(out.halt.expect("halt").force_command, "");

    let ack = HaltAck {
        node_id: "d2".to_owned(),
        target: version("3.0"),
        report: None,
    };
    let marks = ServiceOps {
        halt_acked: vec![ack.clone()],
        halt_seen: vec![ack],
        ..Default::default()
    };
    let out = mapped(desired_at("3.1"), ops_with("web", marks))
        .marks
        .expect("marks");
    assert_eq!(out.halt_acked[0].force_command, "");
    assert_eq!(out.halt_seen[0].force_command, "");
}

/// Proves: an operator's halt, which names no host, has no force command though a version is
/// desired, and an empty word is quoted as `''`, a word of its own.
///
/// Catches: a command that forces the host `""`, or an empty word a shell drops.
#[test]
fn an_operators_halt_names_no_command_and_an_empty_word_is_quoted() {
    let mut operator = halt("", "operator", "3.0");
    operator.origin = HaltOrigin::Operator;
    let marks = ServiceOps {
        halt: Some(operator),
        ..Default::default()
    };
    let out = mapped(desired_at("3.1"), ops_with("web", marks))
        .marks
        .expect("marks");
    assert_eq!(out.halt.expect("halt").force_command, "");
    assert_eq!(crate::grpc::report::shell_word(""), "''");
    assert_eq!(crate::grpc::report::shell_word("web"), "web");
}

/// Proves: a check, a node id and a service that need quoting are single-quoted whole, a single
/// quote inside as `'\''`, and the JSON of the request decodes, through the proto descriptors as
/// `hk`'s request file does, to a `ForceRequest` that targets exactly the host.
/// Catches: a command whose quoting a shell would split or expand, or whose request names no
/// host.
#[test]
fn the_command_is_quoted_for_a_shell_and_its_request_decodes_to_the_host() {
    let marks = ServiceOps {
        halt: Some(halt("it's $1", "a b", "3.0")),
        ..Default::default()
    };

    let command = mapped(desired_at("3.1"), ops_with("web", marks))
        .marks
        .expect("marks")
        .halt
        .expect("halt")
        .force_command;

    let json = r#"{"hosts":{"nodeIds":["it's $1"]}}"#;
    assert_eq!(
        command,
        format!(
            "printf '%s\\n' '{}' | hk releases force --service web --version 3.1 \
             --reason 'repair: a b halt at 3.0' --request -",
            json.replace('\'', "'\\''")
        )
    );
    let pool = DescriptorPool::decode(hostkeeper_proto::FILE_DESCRIPTOR_SET).expect("the pool");
    let message = pool
        .get_message_by_name("hostkeeper.operator.v1.ForceRequest")
        .expect("ForceRequest");
    let read = DynamicMessage::deserialize(message, &mut serde_json::Deserializer::from_str(json))
        .expect("the request decodes")
        .transcode_to::<proto::ForceRequest>()
        .expect("a ForceRequest");
    assert_eq!(
        read,
        proto::ForceRequest {
            targets: Some(Targets::Hosts(proto::HostList {
                node_ids: vec!["it's $1".to_owned()],
            })),
            ..Default::default()
        }
    );
}
