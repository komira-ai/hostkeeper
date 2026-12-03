//! An order to a stuck host and the other services' rollouts ([`crate::fleet::Fleet::order_is_live`]):
//! an order makes its service's rollout live, and so holds every other service at
//! `rollout_elsewhere`, only while the operator does not hold the service on the host and for
//! less than [`SILENT_UPDATE_AFTER`] after it was given, however the host beats; it still holds
//! the host's slot and keeps the host busy for its other services. Every time is explicit; the
//! asking host beats just before each question, as a live host does.

use std::collections::BTreeMap;
use std::time::Duration;

use hostkeeper_wire::wire::ServiceReply;

use crate::decide::{Decision, Gate, Why as DecideWhy};
use crate::desired::Desired;
use crate::fleet::{Fleet, Marks, QUIET_START};
use crate::group_decision_support::Farm as GroupFarm;
use crate::holds::{HoldMark, HoldScope};
use crate::live::{Why, why_live};
use crate::marks_support::{hold, scope_host, update};
use crate::services::Services;
use crate::silent::SILENT_UPDATE_AFTER;
use crate::testutil::{beat, decide_why, id, role, secs, version};

/// `js-agent` and `hostkeeper` both run on daemons, with the default plan.
const SERVICES: &str = "[[service]]\nname = \"js-agent\"\nroles = [\"daemon\"]\n\
     [[service]]\nname = \"hostkeeper\"\nroles = [\"daemon\"]\n";

/// When `m1`, the stuck host, is ordered `js-agent` 2.0.
const ORDERED: u64 = 100;

/// The bound, in seconds.
const BOUND: u64 = SILENT_UPDATE_AFTER.as_secs();

fn want(target: &str) -> Desired {
    let text = format!(
        r#"{{"version":"{target}","max_updating":{{"daemon":1}},"min_up":{{"storage":0,"frontend":0}}}}"#
    );
    Desired::parse(text.as_bytes()).expect("parsed")
}

struct Farm {
    services: Services,
    all: BTreeMap<String, Desired>,
    fleet: Fleet,
}

impl Farm {
    /// Both services want 2.0; `m1` beat `js-agent` 1.0 and was ordered 2.0 at [`ORDERED`].
    fn ordered() -> Self {
        let mut farm = Self {
            services: Services::parse(SERVICES).expect("services"),
            all: [("js-agent", "2.0"), ("hostkeeper", "2.0")]
                .into_iter()
                .map(|(s, v)| (s.to_owned(), want(v)))
                .collect(),
            fleet: Fleet::new(Duration::ZERO, QUIET_START),
        };
        farm.beat("js-agent", "m1", ORDERED);
        farm.fleet
            .order("js-agent", id("m1"), version("2.0"), secs(ORDERED));
        farm
    }

    /// `host` beats `service` at 1.0, healthy and not updating, at `at`.
    fn beat(&mut self, service: &str, host: &str, at: u64) {
        self.fleet
            .record_in(service, id(host), role("daemon"), beat("1.0"), secs(at));
    }

    /// What `d2`, which beats `hostkeeper` 1.0 just before, is told of it at `at`.
    fn d2(&mut self, at: u64) -> Decision {
        self.beat("hostkeeper", "d2", at);
        decide_why(
            &self.services,
            &self.all,
            "hostkeeper",
            &self.fleet,
            &id("d2"),
            secs(at),
        )
    }

    /// Why `js-agent`'s rollout is live at `at`, if it is.
    fn js_agent_live(&self, at: u64) -> Option<Why> {
        let def = self.services.get("js-agent").expect("defined");
        why_live(def, self.all.get("js-agent"), &self.fleet, secs(at)).map(|live| live.why)
    }

    /// Whether `m1`'s order still holds its slot of `js-agent` and keeps it busy for `hostkeeper`.
    fn m1_still_held(&self, at: u64) -> (bool, bool) {
        (
            self.fleet.is_ordered("js-agent", &id("m1"), secs(at)),
            self.fleet
                .is_busy_besides("hostkeeper", &id("m1"), secs(at)),
        )
    }

    /// The operator holds `service` on `m1`.
    fn hold_m1(&mut self, service: &str) {
        self.fleet.set_marks(Marks {
            holds: vec![HoldMark {
                service: service.to_owned(),
                scope: HoldScope::Host("m1".to_owned()),
                reason: "needs a reboot".to_owned(),
                by: "operator".to_owned(),
                at_unix: 1_800_000_000,
            }],
            ..Marks::default()
        });
    }
}

fn go() -> Decision {
    Decision::Update {
        version: version("2.0"),
    }
}

const ELSEWHERE: Decision = Decision::Gate(Gate::RolloutElsewhere);

/// Behaviour: `m1` is ordered `js-agent` 2.0 and never reports it, beating once a minute (each
/// beat after more than [`crate::fleet::DOWN_AFTER`] of silence, as a daemon stuck on a hung
/// mount does), so its order stays outstanding. `js-agent`'s rollout is live by that order, and
/// `hostkeeper` on `d2` waits `rollout_elsewhere`, until exactly the bound after the order: from
/// then on `js-agent` holds no place and `d2` is ordered `hostkeeper` 2.0. The order still holds
/// `m1`'s slot of `js-agent`, and `m1` stays busy for `hostkeeper`: on `m1` one update at a time.
/// Catches: a host that beats now and then and so never reaches the silent bound holding every
/// other service's rollout for good, a bound off by a second either way, and a fix that frees the
/// stuck host's own slot or lets a second update onto it.
#[test]
fn an_order_a_host_that_beats_now_and_then_never_reports_holds_others_only_until_the_bound() {
    let mut farm = Farm::ordered();
    let edge = ORDERED + BOUND;
    let mut at = ORDERED + 60;
    while at < edge {
        farm.beat("js-agent", "m1", at);
        // Between beats, once the host has been silent past `DOWN_AFTER`, the order holds.
        assert_eq!(
            farm.js_agent_live(at + 50),
            Some(Why::Ordered),
            "{} s after the order",
            at + 50 - ORDERED
        );
        at += 60;
    }
    // `m1` last beat at 3640 s; at the edge it has been silent 60 s.
    assert_eq!(farm.js_agent_live(edge - 1), Some(Why::Ordered));
    assert_eq!(farm.d2(edge - 1), ELSEWHERE, "one second inside the bound");
    assert_eq!(farm.js_agent_live(edge), None);
    assert_eq!(farm.d2(edge), go(), "at the bound");
    assert_eq!(farm.m1_still_held(edge), (true, true));
}

/// Behaviour: `m1` is ordered `js-agent` 2.0 and goes quiet past [`crate::fleet::DOWN_AFTER`],
/// so its order holds and `hostkeeper` on `d2` waits `rollout_elsewhere`; the operator then
/// holds `js-agent` on `m1`, and from that moment `js-agent` is not live and `d2` is ordered,
/// long before the bound. The order still holds `m1`'s slot and keeps `m1` busy for
/// `hostkeeper`. A hold of another service on `m1` (`hostkeeper`) frees nothing.
/// Catches: an operator's hold of a stuck host that leaves the order it was given holding every
/// other service's rollout (the hold the operator has, short of a reboot of the host), and a
/// hold matched against the wrong service.
#[test]
fn a_hold_set_after_the_order_frees_the_other_services_at_once() {
    let mut farm = Farm::ordered();
    let at = ORDERED + 60;
    assert_eq!(farm.js_agent_live(at), Some(Why::Ordered));
    assert_eq!(farm.d2(at), ELSEWHERE, "before any hold");

    farm.hold_m1("hostkeeper");
    assert_eq!(farm.js_agent_live(at), Some(Why::Ordered));
    assert_eq!(farm.d2(at), ELSEWHERE, "a hold of another service on m1");

    farm.hold_m1("js-agent");
    assert_eq!(farm.js_agent_live(at), None);
    assert_eq!(farm.d2(at), go(), "js-agent held on m1");
    assert_eq!(farm.m1_still_held(at), (true, true));
}

/// Behaviour: an order to a host the fleet keeps no word of for the service (told to install a
/// service it does not list) makes its rollout live until the host is held for it, as an order to
/// a host that lists it does.
/// Catches: the hold read only for a host the service has heard, so an install ordered to a
/// stuck host holds every other rollout through the hold.
#[test]
fn a_hold_frees_the_other_services_from_an_install_ordered_to_a_host_unheard_for_it() {
    let mut farm = Farm::ordered();
    farm.fleet
        .order("js-agent", id("m2"), version("2.0"), secs(ORDERED));
    farm.fleet.abandon_in("js-agent", &id("m1"), secs(ORDERED));
    let at = ORDERED + 10;
    assert_eq!(farm.js_agent_live(at), Some(Why::Ordered));
    assert_eq!(farm.d2(at), ELSEWHERE, "before the hold");

    farm.fleet.set_marks(Marks {
        holds: vec![HoldMark {
            service: "js-agent".to_owned(),
            scope: HoldScope::Host("m2".to_owned()),
            reason: "needs a reboot".to_owned(),
            by: "operator".to_owned(),
            at_unix: 1_800_000_000,
        }],
        ..Marks::default()
    });
    assert_eq!(farm.js_agent_live(at), None);
    assert_eq!(farm.d2(at), go(), "js-agent held on m2");
    assert!(farm.fleet.is_ordered("js-agent", &id("m2"), secs(at)));
}

const NOTHING: ServiceReply = ServiceReply::Nothing;

/// Behaviour, through the coordinator with host groups as a farm runs it: `m1` in the group `mac`
/// is ordered `js-agent` 2.0 and goes quiet; `tierstore` in the group `lin`, set after it, waits
/// `rollout_elsewhere` behind that order on `l1`; the operator's hold of `js-agent` on
/// `m1` lets `l1` be ordered `tierstore` 2.0 at its next beat.
/// Catches: the same stuck order holding the whole cluster's one live rollout across groups.
#[test]
fn a_hold_of_a_stuck_host_frees_another_groups_rollout() {
    let farm = GroupFarm::new("stuck-order-held");
    farm.group("mac", &["js-agent"], None);
    farm.group("lin", &["tierstore"], None);
    farm.host("m1", "mac");
    farm.host("l1", "lin");
    assert_eq!(farm.tell("m1", &[("js-agent", "1.0")]), NOTHING);
    assert_eq!(farm.tell("l1", &[("tierstore", "1.0")]), NOTHING);
    farm.world.rig.at(2_005);
    farm.want("mac", "js-agent", "2.0");
    drop(farm.world.coordinator().lock_fleet());
    farm.world.rig.at(2_010);
    farm.want("lin", "tierstore", "2.0");
    drop(farm.world.coordinator().lock_fleet());
    assert_eq!(
        farm.tell("m1", &[("js-agent", "1.0")]),
        update("js-agent", "2.0")
    );

    farm.world.rig.at(2_070);
    assert_eq!(farm.tell("l1", &[("tierstore", "1.0")]), NOTHING);
    assert_eq!(
        farm.why("l1", "tierstore"),
        Some(DecideWhy::Gate(Gate::RolloutElsewhere))
    );

    hold(&farm.world.rig, "js-agent", scope_host("m1")).expect("held");
    assert_eq!(
        farm.tell("l1", &[("tierstore", "1.0")]),
        update("tierstore", "2.0")
    );
}
