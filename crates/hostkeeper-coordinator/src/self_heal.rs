//! What pauses the coordinator's self-healing (`docs/design/host-updates.md`, section 3.9).
//!
//! Every rule of the section (the readiness restart, the repair update of a halted host, the halt
//! that clears itself when its host serves the desired version) acts for a host and a service
//! under the same two pauses, and reads them here, once:
//!
//! - the host group's policy key `self_heal_paused` ([`crate::host_groups::Policy`], the
//!   `RolloutPolicy` field of the same name), true for every host of the group and every one of
//!   its packages;
//! - an operator's hold of the service on the host (`Gate::Held`, [`Fleet::is_held`]): a hold of
//!   the host, of its role (in group mode the group's name) or of the whole fleet.
//!
//! The rules' own exceptions (a halt an operator raised, the service `hostkeeper`, a host that
//! is updating the service) are each rule's.

use hostkeeper_wire::HostId;

use crate::fleet::Fleet;
use crate::services::ServiceDef;

/// Whether self-healing is paused for the host `id` and the service `def` is the definition of
/// as the host's heartbeat is decided over it: its group's policy says so (`def` is made for the
/// group: [`crate::group_scope::GroupScope`]; a definition of no group, a coordinator without
/// groups, is never paused by a policy), or an operator holds the service on the host.
#[must_use]
pub(crate) fn paused(def: &ServiceDef, fleet: &Fleet, id: &HostId) -> bool {
    def.scope
        .as_ref()
        .is_some_and(|scope| scope.self_heal_paused)
        || fleet.is_held(&def.name, id)
}
