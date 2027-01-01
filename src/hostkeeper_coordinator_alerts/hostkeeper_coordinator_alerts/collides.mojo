# =============================================================================
# collides.mojo -- the enrolled host a duplicate claim collides with.
# =============================================================================
#
# Ports `collides_with` of crates/hostkeeper-coordinator/src/alerts.rs: for a duplicate claim, the host it renews, else the host of a
# recorded approval that has its machine id or one of its universally administered MACs. An approval of the request itself, an empty
# machine id and a locally administered MAC match nothing. The facts the alert reads (`Waiting.other_host`) are built from this by the
# reading of the enrollment store (observe.mojo).
# =============================================================================

from hostkeeper_enrollment.names import MacAddress
from hostkeeper_enrollment.rows import RecordedApproval, RequestView, all_macs


def collides_with(view: RequestView, approvals: List[RecordedApproval]) -> Optional[String]:
    """The enrolled host the duplicate claim `view` collides with: the host it renews, else the host of the first of `approvals`
    (of another request) that has its machine id or one of its universally administered MACs; none when no host does."""
    if view.renewal_of:
        return Optional[String](view.renewal_of.value().as_str())
    var macs = List[MacAddress]()
    var claimed = all_macs(view.claims)
    for i in range(len(claimed)):
        if claimed[i].is_universal_unicast():
            macs.append(claimed[i].copy())
    for i in range(len(approvals)):
        ref approval = approvals[i]
        if approval.request_id == view.request_id:
            continue
        if view.claims.machine_id != "" and approval.claims.machine_id == view.claims.machine_id:
            return Optional[String](approval.host_id.copy())
        var theirs = all_macs(approval.claims)
        for j in range(len(theirs)):
            for k in range(len(macs)):
                if theirs[j] == macs[k]:
                    return Optional[String](approval.host_id.copy())
    return Optional[String]()
