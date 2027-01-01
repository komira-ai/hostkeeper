# =============================================================================
# derivations.mojo -- the small derivations of the alerts that read the fleet, the ops state and the enrollment store's facts directly:
# `halt`, `waiting_for_operator`, `duplicate`, `duplicate_claim_pending`, `failed_canary`, `held_on_bad_version`,
# `abandoned_while_updating`, `store_unreachable`, `trusted_root` and `cert_near_expiry`.
# =============================================================================
#
# Ports the private derivations of crates/hostkeeper-coordinator/src/alerts.rs: `managed`, `halts`, `waiting_for_operator`, `duplicates`,
# `duplicate_claims`, `failed_canaries`, `held_on_bad_versions`, `abandoned`, `store_unreachable`, `trusted_roots` and
# `cert_near_expiry`, each a pure function of what it is given, with the words of the Rust byte for byte. `derive.mojo` runs them, and
# the derivations of the other kinds, in the Rust's order.
#
# Differences from the Rust:
# - the fleet is the coordinator's `FleetState`: the canaries that failed a release and the certificate and trusted root each host
#   said are the state's (`failed_canaries`, `certs`), the rest is its pure `Fleet`;
# - `store_unreachable` and `cert_near_expiry` answer a list (empty for none) where the Rust answers an `Option` or a list.
#
# Not here: the derivations of the other modules (maintenance_alerts, failures, log_alerts, service_alerts, updates, xcode_alerts,
# fleet_alerts, prerequisite_alerts, group_alerts) and `collides_with` (collides.mojo).
# =============================================================================

from hostkeeper_decide.ordered import SMap, SSet, pair_first, pair_key, pair_second
from hostkeeper_decide.services import Services

from hostkeeper_coordinator_fleet.bridge import bad_version
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.ops_state import OpsState

from hostkeeper_coordinator_alerts.alerts import Alert, Said, Subject, halt_holds, halted_by
from hostkeeper_coordinator_alerts.enrollment_facts import EnrollmentFacts
from hostkeeper_coordinator_alerts.kind import Kind


def managed(services: Services, groups: HostGroups) -> SSet:
    """The services the alerts read the marks and hosts of: those the rollout file defines and those a host group lists."""
    var out = SSet()
    var names = services.names()
    for i in range(len(names)):
        _ = out.add(names[i])
    for i in range(len(groups.groups)):
        var packages = groups.groups.value_at(i).packages.copy()
        for j in range(len(packages)):
            _ = out.add(packages[j])
    return out^


def halts(ops: OpsState, services: Services) -> List[Alert]:
    """`halt`: each service the rollout file defines whose halt stands."""
    var out = List[Alert]()
    var names = services.names()
    for i in range(len(names)):
        var marks = ops.services.get(names[i])
        if not marks or not marks.value().halt:
            continue
        var halt = marks.value().halt.value().copy()
        out.append(
            Alert(
                Subject.of(Kind.HALT, service=names[i], host=halt.node_id, version=halt.target.as_str()),
                names[i] + " is halted at " + halt.target.as_str() + " by " + halted_by(halt) + ": " + halt_holds(halt, ""),
                Said(),
            )
        )
    return out^


def waiting_for_operator(enrollment: EnrollmentFacts) -> List[Alert]:
    """`waiting_for_operator`: each pending request that is no duplicate claim."""
    var out = List[Alert]()
    for i in range(len(enrollment.waiting)):
        ref request = enrollment.waiting[i]
        if request.duplicate_claim:
            continue
        var what = String("a host's enrollment")
        var renews = String()
        if request.renewal_of:
            renews = request.renewal_of.value().copy()
            what = "the renewal of " + renews
        out.append(
            Alert(
                Subject.of(Kind.WAITING_FOR_OPERATOR, host=renews, request=request.request_id),
                "request "
                + request.request_id
                + " ("
                + what
                + ", received at unix "
                + String(request.posted_unix)
                + ") waits for an operator's approval",
                Said(),
            )
        )
    return out^


def duplicates(enrollment: EnrollmentFacts) -> List[Alert]:
    """`duplicate`: each host the enrollment store marks duplicate."""
    var out = List[Alert]()
    for i in range(len(enrollment.duplicates)):
        var host = enrollment.duplicates.key_at(i)
        out.append(
            Alert(
                Subject.of(Kind.DUPLICATE, host=host),
                "two live daemons report the identity of "
                + host
                + " (a cloned disk): it is ordered nothing until a new key replaces it",
                Said(),
            )
        )
    return out^


def duplicate_claims(enrollment: EnrollmentFacts) -> List[Alert]:
    """`duplicate_claim_pending`: each pending request that is a duplicate claim."""
    var out = List[Alert]()
    for i in range(len(enrollment.waiting)):
        ref request = enrollment.waiting[i]
        if not request.duplicate_claim:
            continue
        var whose = String("another host or request")
        var other = String()
        if request.other_host:
            other = request.other_host.value().copy()
            whose = other.copy()
        var renews = String()
        if request.renewal_of:
            renews = request.renewal_of.value().copy()
        out.append(
            Alert(
                Subject.of(Kind.DUPLICATE_CLAIM_PENDING, host=renews, request=request.request_id, other_host=other),
                "request " + request.request_id + " claims an identity " + whose + " has: approve it only with replace, or leave it",
                Said(),
            )
        )
    return out^


def failed_canaries(state: FleetState, ops: OpsState, packages: SSet) -> List[Alert]:
    """`failed_canary`: each canary failure the fleet noted whose version is still marked bad."""
    var out = List[Alert]()
    for i in range(len(packages)):
        var name = packages.key_at(i)
        var bad = List[String]()
        var marks = ops.services.get(name)
        if marks:
            for j in range(len(marks.value().bad)):
                bad.append(marks.value().bad[j].as_str())
        var failed = state.failed_canaries(name)
        for j in range(len(failed)):
            var marked = False
            for k in range(len(bad)):
                if bad[k] == failed[j].version:
                    marked = True
            if not marked:
                continue
            out.append(
                Alert(
                    Subject.of(Kind.FAILED_CANARY, service=name, host=failed[j].node_id, version=failed[j].version),
                    failed[j].node_id
                    + ", a canary of "
                    + name
                    + ", failed "
                    + failed[j].version
                    + ": it is marked bad and rolled back",
                    Said(),
                )
            )
    return out^


def held_on_bad_versions(state: FleetState, ops: OpsState, packages: SSet) -> List[Alert]:
    """`held_on_bad_version`: each held host of a service that runs a version of it marked bad."""
    var out = List[Alert]()
    for i in range(len(packages)):
        var name = packages.key_at(i)
        var hosts = state.fleet.hosts_of(name)
        for j in range(len(hosts)):
            var version = bad_version(state.fleet, ops, name, hosts[j].id)
            if not version:
                continue
            var host = hosts[j].id.as_str()
            var at = version.value().as_str()
            out.append(
                Alert(
                    Subject.of(Kind.HELD_ON_BAD_VERSION, service=name, host=host, version=at),
                    "an operator holds "
                    + host
                    + " on "
                    + name
                    + " "
                    + at
                    + ", which is marked bad: it is not ordered off it until the hold is released",
                    Said(),
                )
            )
    return out^


def abandoned(ops: OpsState, packages: SSet) -> List[Alert]:
    """`abandoned_while_updating`: each pair (a service the rollout file defines and a host) whose last exclusion change the ops
    state keeps (`exclude`, `exclude_abandon` or `include`) is an `exclude_abandon`, while the host is still excluded from it."""
    # The last exclusion change of each pair the ring keeps: an abandon that a later include or exclude of the pair followed no
    # longer says why the host is excluded.
    var last = SMap[Int]()
    for i in range(len(ops.audit)):
        ref entry = ops.audit[i]
        if entry.action != "exclude" and entry.action != "exclude_abandon" and entry.action != "include":
            continue
        if not entry.service or not entry.node_id:
            continue
        last.put(pair_key(entry.service.value(), entry.node_id.value()), i)
    var out = List[Alert]()
    for i in range(len(last)):
        ref entry = ops.audit[last.value_at(i)]
        if entry.action != "exclude_abandon":
            continue
        var service = pair_first(last.key_at(i))
        var node = pair_second(last.key_at(i))
        if not packages.contains(service):
            continue
        var excluded = False
        for j in range(len(ops.excluded)):
            if ops.excluded[j].service == service and ops.excluded[j].node_id == node:
                excluded = True
        if not excluded:
            continue
        var why = String("no reason")
        if entry.reason:
            why = entry.reason.value().copy()
        out.append(
            Alert(
                Subject.of(Kind.ABANDONED_WHILE_UPDATING, service=service, host=node),
                "an operator abandoned "
                + node
                + " while it may have been updating "
                + service
                + " ("
                + why
                + "): its update slot was freed, and it stays excluded until included",
                Said(),
            )
        )
    return out^


def store_unreachable(state: FleetState) -> List[Alert]:
    """`store_unreachable`: the store's link to its database, while it is lost."""
    var out = List[Alert]()
    if state.fleet.store_lost:
        out.append(
            Alert(
                Subject.of(Kind.STORE_UNREACHABLE),
                "the session with the database is lost: nothing is ordered, a change that lowers protection is refused, and one that"
                " raises it stands in memory until the session is back",
                Said(),
            )
        )
    return out^


def trusted_roots(state: FleetState) -> List[Alert]:
    """`trusted_root`: each host heard since the start whose last heartbeat said its trusted root needs attention, with the reason
    and the age it said."""
    var out = List[Alert]()
    var nodes = state.fleet.nodes()
    for i in range(len(nodes)):
        var host = nodes[i].id.as_str()
        var said = state.certs.get(host)
        if not said:
            continue
        var reason = said.value().trusted_root.attention()
        if not reason:
            continue
        var age = String("no age")
        if said.value().trusted_root.age_secs:
            age = String(said.value().trusted_root.age_secs.value()) + " s old"
        var then = String("its package checks fail")
        if reason.value() == "stale":
            then = String(
                "its package checks go on, and refuse every package signed after a Sigstore key rotation the root does not hold"
            )
        out.append(
            Alert(
                Subject.of(Kind.TRUSTED_ROOT, host=host),
                host
                + " reports its Sigstore trusted root "
                + reason.value()
                + " ("
                + age
                + "): "
                + then
                + "; update hostkeeper on it, or copy a current root to it",
                Said(),
            )
        )
    return out^


def cert_near_expiry(enrollment: EnrollmentFacts, unix: UInt64, window: UInt64) -> List[Alert]:
    """`cert_near_expiry`: the certificate the coordinator serves its hosts, when it expires before `unix` plus `window` seconds."""
    var out = List[Alert]()
    if not enrollment.server_not_after:
        return out^
    var not_after = enrollment.server_not_after.value()
    var edge = unix + window
    if edge < unix:
        edge = UInt64.MAX
    if not_after >= edge:
        return out^
    var when: String
    if not_after <= unix:
        when = "expired at unix " + String(not_after)
    else:
        when = "expires at unix " + String(not_after) + ", in " + String(not_after - unix) + " s"
    out.append(
        Alert(
            Subject.of(Kind.CERT_NEAR_EXPIRY),
            "the certificate the coordinator serves its hosts " + when + ": its renewal is failing (see the coordinator's log)",
            Said(),
        )
    )
    return out^
