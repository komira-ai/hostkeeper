//! The order ids of the coordinator's own forces and their queue ([`Queue`]).

use hostkeeper_wire::version::Version;
use hostkeeper_wire::wire::{OrderId, Outcome, UpdateResult};

use super::{Kind, Queue, Queued, is_verdict};
use crate::marks_support::{WEB, native_target};
use crate::orders::Order;
use crate::picks::Ordered;
use crate::registry::{Digest, Package};
use crate::testutil::id;

fn version(text: &str) -> Version {
    Version::parse(text).expect("a version")
}

fn report(order_id: Option<&str>) -> UpdateResult {
    let mut report = UpdateResult::new(version("1.0"), Outcome::Succeeded);
    report.order_id = order_id.and_then(OrderId::parse);
    report
}

fn queued(order_id: &str) -> Queued {
    Queued {
        version: version("2.0"),
        ordered: Ordered {
            package: Package {
                digest: Digest::parse(&"07".repeat(32)).expect("a digest"),
                index_digest: None,
            },
            target: native_target(WEB, 7),
        },
        halt_generation: 4,
        order_id: order_id.to_owned(),
    }
}

/// Proves: only `readiness-restart-` or `repair-` and a number is the order id of a force of the
/// coordinator's own, each told from the other and from every other order, and the ids a kind
/// makes are the ones it is told by.
///
/// Catches: a prefix match that takes the verdict of another order (an operator's `force-3`, an
/// update, a clear-record) for the coordinator's.
#[test]
fn the_order_id_of_an_automatic_force_is_told_from_others() {
    assert_eq!(Kind::of(&Kind::Restart.order_id(42)), Some(Kind::Restart));
    assert_eq!(Kind::of(&Kind::Repair.order_id(7)), Some(Kind::Repair));
    assert_eq!(Kind::Repair.order_id(7), "repair-7");
    assert_eq!(Kind::Restart.order_id(42), "readiness-restart-42");
    for text in [
        "readiness-restart-",
        "readiness-restart-4x",
        "repair-",
        "repair-x",
        "force-4",
        "clear-record-4",
    ] {
        assert!(!is_verdict(&report(Some(text))), "{text}");
    }
    assert!(is_verdict(&report(Some("repair-12"))));
    assert!(!is_verdict(&report(None)));
}

/// Proves: a queued force is taken once, for its host, as the order of its service at the try
/// asked for with the fields it was queued with; one queued again for the same host and service
/// takes the place of the first; dropping a host's forces drops that host's alone.
///
/// Catches: a force sent twice, one sent to another host, or one that keeps a stale generation.
#[test]
fn a_queued_force_is_taken_once_for_its_host() {
    let (host, mut queue) = (id("d1"), Queue::default());
    assert_eq!(queue.take(&host), None);
    queue.push(&host, WEB, queued("repair-1"));
    queue.push(&host, WEB, queued("readiness-restart-2"));
    assert!(queue.is_queued(&host, WEB));
    assert!(!queue.is_queued(&id("d2"), WEB));
    assert_eq!(queue.take(&id("d2")), None);
    let (service, force) = queue.take(&host).expect("queued");
    assert_eq!(service, WEB);
    assert_eq!(
        force.into_order(service, 3),
        Order::Force {
            service: WEB.to_owned(),
            version: version("2.0"),
            digest: Digest::parse(&"07".repeat(32)).expect("a digest"),
            index_digest: None,
            halt_generation: 4,
            order_id: "readiness-restart-2".to_owned(),
            order_try: 3,
            target: Some(native_target(WEB, 7)),
        }
    );
    assert_eq!(queue.take(&host), None);

    queue.push(&host, WEB, queued("repair-5"));
    queue.push(&id("d2"), WEB, queued("repair-6"));
    queue.drop_queued(&host);
    assert!(!queue.is_queued(&host, WEB));
    assert!(queue.is_queued(&id("d2"), WEB));
}
