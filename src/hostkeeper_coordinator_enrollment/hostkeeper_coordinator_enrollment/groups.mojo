# =============================================================================
# groups.mojo -- the host group an approval or an inventory record names.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/enrollment/groups.rs (`docs/design/hostgroups.md` section 1.2, and the
# messages of its section 7.2): a request names a group by its `host_group`, or else by its `role`, read as the name of a
# group: the migration names groups after roles, so a client that names a role keeps placing its host. A `role` beside a
# `host_group` must be the same name (`invalid_role`): a request is never placed by one of two names it gives. The name must
# be a group the coordinator holds (`unknown_host_group`); one that breaks the grammar of a group's name names none.
#
# Differences from the Rust: `held_in` (the groups of the desired store, `None` when the coordinator places by role) is not
# ported: the callers take the groups they hold as an `Optional[HostGroups]` (PLAN S5), none for a coordinator that holds
# none.
# =============================================================================

from hostkeeper_coordinator_store.host_groups import GroupName, HostGroups
from hostkeeper_proto.enrollment import EnrollmentRefusal


def group_in(host_group: String, role: String, held: HostGroups) raises EnrollmentRefusal -> Optional[GroupName]:
    """The host group a request names by `host_group`, or else by `role`, checked against `held`, the groups the coordinator
    holds: none when it names neither.

    Raises `invalid_role` (the role breaks the grammar of a name, or is another name than `host_group`) and
    `unknown_host_group` (the name is no group of `held`)."""
    var named: GroupName
    if host_group == "" and role == "":
        return Optional[GroupName]()
    if host_group == "":
        try:
            named = GroupName.parse(role)
        except:
            raise EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_ROLE)
    elif role != "" and role != host_group:
        raise EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_ROLE)
    else:
        try:
            named = GroupName.parse(host_group)
        except:
            raise EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_UNKNOWN_HOST_GROUP)
    if held.groups.contains(named.as_str()):
        return Optional[GroupName](named^)
    raise EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_UNKNOWN_HOST_GROUP)
