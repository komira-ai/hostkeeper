# =============================================================================
# group_alerts.mojo -- the `halt` alerts once the coordinator holds a host group.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/group_alerts.rs: `halts_in`. A halt stands for a (group, package), so it is read from the
# group's marks (`OpsState.halt_in`) for each package a group lists. Groups whose halt of a package has the same host and version are
# one alert (its subject), which names them all in name order and says who raised the halt of the first of them; the alert of a halt
# that differs in host or version stands apart.
#
# Differences from the Rust: the `BTreeMap` of subjects is a list searched by subject and sorted at the end (`sorted_alerts`).
# =============================================================================

from hostkeeper_coordinator_store.halts import Halt
from hostkeeper_coordinator_store.host_groups import GroupName, HostGroups
from hostkeeper_coordinator_store.ops_state import OpsState

from hostkeeper_coordinator_alerts.alerts import Alert, Said, Subject, halt_holds, halted_by, sorted_alerts
from hostkeeper_coordinator_alerts.kind import Kind


struct _Found(Copyable, Movable):
    """The halt of a subject and the groups it stands in."""

    var subject: Subject
    var halt: Halt
    var groups: List[String]

    def __init__(out self, var subject: Subject, var halt: Halt, var groups: List[String]):
        self.subject = subject^
        self.halt = halt^
        self.groups = groups^


def halts_in(ops: OpsState, groups: HostGroups) -> List[Alert]:
    """The `halt` alerts of the packages `groups` list, in subject order."""
    var found = List[_Found]()
    for i in range(len(groups.groups)):
        var name = groups.groups.key_at(i)
        var group = groups.groups.value_at(i)
        var typed: GroupName
        try:
            typed = GroupName.parse(name)
        except _:
            continue
        for j in range(len(group.packages)):
            var package = group.packages[j].copy()
            var halt = ops.halt_in(Optional[GroupName](typed.copy()), package)
            if not halt:
                continue
            var held = halt.take()
            var subject = Subject.of(Kind.HALT, service=package, host=held.node_id, version=held.target.as_str())
            var place = -1
            for k in range(len(found)):
                if found[k].subject == subject:
                    place = k
                    break
            if place < 0:
                var names = List[String]()
                names.append(name.copy())
                found.append(_Found(subject^, held^, names^))
            else:
                found[place].groups.append(name.copy())
    var alerts = List[Alert]()
    for i in range(len(found)):
        var places = ", ".join(found[i].groups)
        alerts.append(
            Alert(
                found[i].subject.copy(),
                found[i].subject.service
                + " is halted at "
                + found[i].halt.target.as_str()
                + " by "
                + halted_by(found[i].halt)
                + " in host group "
                + places
                + ": "
                + halt_holds(found[i].halt, " there"),
                Said(),
            )
        )
    return sorted_alerts(alerts^)
