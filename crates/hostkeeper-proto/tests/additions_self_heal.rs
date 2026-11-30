//! What the self-healing of a service adds to the wire (`docs/design/host-updates.md`, section
//! 3.9): `Manifest.readiness` (10) with the new message `Readiness`,
//! `RolloutPolicy.self_heal_paused` (12), and the `restart` case (12) of `Order`'s `verb` with its
//! message `Restart` in the new file `hostkeeper/agent/v1/restart.proto`.
//!
//! The committed baseline (`proto/compat/baseline.binpb`) predates `release.proto` and
//! `hostgroups.proto`, so the release before's reader of those two is this build's descriptor set
//! with the new field (and the message `Readiness`) taken out. The order is judged against the
//! baseline itself. Rule B8 in both directions: that reader keeps what it does not know and writes
//! it back byte for byte, and this build reads what that release wrote with the new data absent.

use prost::Message as _;
use prost_reflect::{DescriptorPool, DynamicMessage, MessageDescriptor, Value};
use prost_types::FileDescriptorSet;

use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_proto::hostkeeper::operator::v1 as op;
use hostkeeper_proto::hostkeeper::release::v1 as release;

/// The descriptor set the last release committed: what a reader of that release knows.
fn baseline_pool() -> DescriptorPool {
    let bytes = include_bytes!("../proto/compat/baseline.binpb");
    DescriptorPool::decode(&bytes[..]).expect("the baseline decodes")
}

/// The descriptor set of this build.
fn current_pool() -> DescriptorPool {
    DescriptorPool::decode(hostkeeper_proto::FILE_DESCRIPTOR_SET).expect("decodes")
}

/// This build's set with field `number` of the message `message` of `package` taken out, and
/// the message `drop_message` of `package` too when given: the reader of the release before.
fn before_pool(
    package: &str,
    message: &str,
    number: i32,
    drop_message: Option<&str>,
) -> DescriptorPool {
    let mut set =
        FileDescriptorSet::decode(hostkeeper_proto::FILE_DESCRIPTOR_SET).expect("decodes");
    let (mut fields, mut messages) = (0, 0);
    for file in &mut set.file {
        if file.package() != package {
            continue;
        }
        for m in &mut file.message_type {
            if m.name() == message {
                let before = m.field.len();
                m.field.retain(|f| f.number() != number);
                fields += before - m.field.len();
            }
        }
        if let Some(gone) = drop_message {
            let before = file.message_type.len();
            file.message_type.retain(|m| m.name() != gone);
            messages += before - file.message_type.len();
        }
    }
    assert_eq!(
        (fields, messages),
        (1, usize::from(drop_message.is_some())),
        "this build has exactly this field (and message) past the release before"
    );
    DescriptorPool::from_file_descriptor_set(set).expect("the release before's set builds")
}

fn message(pool: &DescriptorPool, name: &str) -> MessageDescriptor {
    pool.get_message_by_name(name)
        .unwrap_or_else(|| panic!("{name}"))
}

/// The numbers of the fields `read` kept as fields it does not know.
fn unknown(read: &DynamicMessage) -> Vec<u32> {
    let mut kept: Vec<u32> = read.unknown_fields().map(|f| f.number()).collect();
    kept.dedup();
    kept
}

/// Proves: `Manifest.readiness` is field 10 and `Readiness` a message of two fields, both new
/// against the release before; a manifest with a readiness, with and without the optional
/// `max_restarts_per_hour`, decodes to what was written.
/// Catches: a field renumbered, retyped or made required, and a readiness that loses the
/// difference between an absent maximum and 0.
#[test]
fn readiness_is_new_and_round_trips() {
    let now = current_pool();
    let field = message(&now, "hostkeeper.release.v1.Manifest")
        .get_field_by_name("readiness")
        .expect("readiness");
    assert_eq!(field.number(), 10);
    let readiness = message(&now, "hostkeeper.release.v1.Readiness");
    let fields: Vec<(String, u32, bool)> = readiness
        .fields()
        .map(|f| (f.name().to_owned(), f.number(), f.supports_presence()))
        .collect();
    assert_eq!(
        fields,
        [
            ("restart_after_secs".to_owned(), 1, false),
            ("max_restarts_per_hour".to_owned(), 2, true)
        ]
    );
    let older = before_pool("hostkeeper.release.v1", "Manifest", 10, Some("Readiness"));
    assert!(
        older
            .get_message_by_name("hostkeeper.release.v1.Readiness")
            .is_none()
    );
    assert!(
        message(&older, "hostkeeper.release.v1.Manifest")
            .get_field(10)
            .is_none()
    );

    for max in [Some(5), Some(0), None] {
        let manifest = release::Manifest {
            min_hostkeeper: "0.4.0".to_owned(),
            readiness: Some(release::Readiness {
                restart_after_secs: 300,
                max_restarts_per_hour: max,
            }),
            ..release::Manifest::default()
        };
        let read = release::Manifest::decode(manifest.encode_to_vec().as_slice()).expect("decodes");
        assert_eq!(read, manifest);
    }
}

/// Proves: a reader of the release before reads a manifest with a readiness, alone and inside a
/// target, keeps field 10 as an unknown field, reads `min_hostkeeper` as written and writes back
/// the bytes it read; this build reads a manifest that release wrote with `readiness` absent.
/// Catches: a manifest with a readiness that an older daemon or coordinator refuses or rewrites
/// without it, and an absent readiness read as present.
#[test]
fn a_reader_of_the_release_before_keeps_a_readiness_and_this_build_reads_its_absence() {
    let older = before_pool("hostkeeper.release.v1", "Manifest", 10, Some("Readiness"));
    let manifest = release::Manifest {
        min_hostkeeper: "0.4.0".to_owned(),
        health_url: Some("http://127.0.0.1:8080/healthz".to_owned()),
        readiness: Some(release::Readiness {
            restart_after_secs: 300,
            max_restarts_per_hour: Some(2),
        }),
        ..release::Manifest::default()
    };
    let bytes = manifest.encode_to_vec();
    let read = DynamicMessage::decode(
        message(&older, "hostkeeper.release.v1.Manifest"),
        bytes.as_slice(),
    )
    .expect("decodes");
    assert_eq!(unknown(&read), [10]);
    assert_eq!(
        read.get_field_by_name("min_hostkeeper").as_deref(),
        Some(&Value::String("0.4.0".to_owned()))
    );
    assert_eq!(read.encode_to_vec(), bytes);

    let target = release::Target {
        installer: "deb".to_owned(),
        manifest: Some(manifest.clone()),
        ..release::Target::default()
    };
    let bytes = target.encode_to_vec();
    let read = DynamicMessage::decode(
        message(&older, "hostkeeper.release.v1.Target"),
        bytes.as_slice(),
    )
    .expect("decodes");
    assert_eq!(
        read.encode_to_vec(),
        bytes,
        "a target is written back whole"
    );

    let written = DynamicMessage::new(message(&older, "hostkeeper.release.v1.Manifest"));
    let mut written = written;
    written.set_field_by_name("min_hostkeeper", Value::String("0.4.0".to_owned()));
    let read = release::Manifest::decode(written.encode_to_vec().as_slice()).expect("decodes");
    assert_eq!(read.readiness, None);
}

/// Proves: `RolloutPolicy.self_heal_paused` is field 12, a plain bool named `selfHealPaused` in
/// JSON, new against the release before, whose reader keeps it as an unknown field and writes
/// the policy back byte for byte; this build reads a policy that release wrote as not paused.
/// Catches: a pause an older coordinator drops (so a group put to pause self-healing would
/// heal), a field of another number or type, and a policy of the release before read as paused.
#[test]
fn self_heal_paused_is_new_and_an_older_reader_keeps_it() {
    let now = current_pool();
    let field = message(&now, "hostkeeper.operator.v1.RolloutPolicy")
        .get_field_by_name("self_heal_paused")
        .expect("self_heal_paused");
    assert_eq!(
        (
            field.number(),
            field.json_name(),
            field.is_list(),
            field.supports_presence()
        ),
        (12, "selfHealPaused", false, false)
    );
    assert!(matches!(field.kind(), prost_reflect::Kind::Bool));

    let older = before_pool("hostkeeper.operator.v1", "RolloutPolicy", 12, None);
    let policy = op::RolloutPolicy {
        bake_beats: 3,
        min_up: 2,
        self_heal_paused: true,
        ..op::RolloutPolicy::default()
    };
    let bytes = policy.encode_to_vec();
    let read = DynamicMessage::decode(
        message(&older, "hostkeeper.operator.v1.RolloutPolicy"),
        bytes.as_slice(),
    )
    .expect("decodes");
    assert_eq!(unknown(&read), [12]);
    assert_eq!(
        read.get_field_by_name("bake_beats").as_deref(),
        Some(&Value::U32(3))
    );
    assert_eq!(read.encode_to_vec(), bytes);
    assert_eq!(
        op::RolloutPolicy::decode(read.encode_to_vec().as_slice()).expect("decodes"),
        policy
    );

    let mut written = DynamicMessage::new(message(&older, "hostkeeper.operator.v1.RolloutPolicy"));
    written.set_field_by_name("min_up", Value::U32(2));
    let read = op::RolloutPolicy::decode(written.encode_to_vec().as_slice()).expect("decodes");
    assert!(!read.self_heal_paused);
}

/// Proves: `Restart` and its file `restart.proto` are new against the release before,
/// `Order.restart` is field 12 of the `verb` oneof, and an order of the new case round trips.
/// Catches: the verb or its message missing, renumbered, or already present in the release before.
#[test]
fn restart_is_a_new_message_and_a_new_verb() {
    let older = baseline_pool();
    let now = current_pool();
    assert!(
        older
            .get_file_by_name("hostkeeper/agent/v1/restart.proto")
            .is_none()
    );
    assert!(
        now.get_file_by_name("hostkeeper/agent/v1/restart.proto")
            .is_some()
    );
    assert!(
        older
            .get_message_by_name("hostkeeper.agent.v1.Restart")
            .is_none()
    );
    let restart = message(&now, "hostkeeper.agent.v1.Restart");
    let fields: Vec<(String, u32)> = restart
        .fields()
        .map(|f| (f.name().to_owned(), f.number()))
        .collect();
    assert_eq!(fields, [("service".to_owned(), 1)]);

    let order = message(&now, "hostkeeper.agent.v1.Order");
    let verb = order.get_field(12).expect("field 12");
    assert_eq!(verb.name(), "restart");
    assert_eq!(verb.containing_oneof().expect("a oneof").name(), "verb");
    assert!(
        message(&older, "hostkeeper.agent.v1.Order")
            .get_field(12)
            .is_none()
    );

    let order = agent::Order {
        order_id: "restart-3".to_owned(),
        r#try: 1,
        verb: Some(agent::order::Verb::Restart(agent::Restart {
            service: "tierstore".to_owned(),
        })),
    };
    assert_eq!(
        agent::Order::decode(order.encode_to_vec().as_slice()).expect("decodes"),
        order
    );
}

/// Proves: a reader of the release before reads a restart order as one with no verb it knows,
/// keeps its id and try, and writes it back unchanged.
/// Catches: a restart order that an older daemon reads as another verb or drops the id of, which
/// it would then answer under no order.
#[test]
fn an_older_reader_reads_a_restart_order_as_no_verb_and_keeps_it() {
    let order = agent::Order {
        order_id: "restart-3".to_owned(),
        r#try: 2,
        verb: Some(agent::order::Verb::Restart(agent::Restart {
            service: "tierstore".to_owned(),
        })),
    };
    let bytes = order.encode_to_vec();
    let older = baseline_pool();
    let message = message(&older, "hostkeeper.agent.v1.Order");
    let read = DynamicMessage::decode(message.clone(), bytes.as_slice()).expect("decodes");
    let verb = message.oneofs().find(|o| o.name() == "verb").expect("verb");
    assert!(
        verb.fields().all(|field| !read.has_field(&field)),
        "no verb the release before knows"
    );
    assert_eq!(unknown(&read), [12]);
    assert_eq!(
        read.get_field_by_name("order_id").as_deref(),
        Some(&Value::String("restart-3".to_owned()))
    );
    assert_eq!(
        read.get_field_by_name("try").as_deref(),
        Some(&Value::U64(2))
    );
    assert_eq!(read.encode_to_vec(), bytes);
    let back = agent::Order::decode(read.encode_to_vec().as_slice()).expect("decodes");
    assert_eq!(back, order);
}
