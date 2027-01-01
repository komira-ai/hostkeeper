# =============================================================================
# features.mojo -- the features this coordinator advertises, and which fields of an answer go to which agent.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/features.rs: `FEATURES` (each name is added in the change that implements
# what it names, so a name is never advertised for behaviour that is not there), `OFFERED` (the features advertised in the
# answer to a gRPC heartbeat of every agent that announces features, whether or not it named them), `offered` and the
# fields of an answer gated by a feature (`GATED_FIELDS`, `sends`): an older agent reads the answer strictly and refuses a
# field it does not know, so a field listed there is left out of the answer to an agent that did not announce its
# feature, and to every agent while this coordinator does not advertise it.
#
# Differences from the Rust: the lists are functions that return them (a Mojo module holds no list constant); `sends` takes
# the agreed names as an `Optional[List[String]]`.
# =============================================================================

from hostkeeper_decide.consts import FORCE_ROLLBACK_FEATURE, HEARTBEAT_V2, TARGET_FEATURE
from hostkeeper_wire import ORDER_FEATURE, VERDICT_ACKS_FEATURE

from hostkeeper_coordinator_fleet.consts import (
    DEFERRED_FEATURE,
    FACTS_FEATURE,
    FORCED_FEATURE,
    GRPC_FEATURE,
    HALT_FEATURE,
    HOST_HEALTH_FEATURE,
    MAINTENANCE_FEATURE,
    OPERATOR_KEYS_FEATURE,
    PREREQUISITES_FEATURE,
    REPOSITORIES_FEATURE,
    SSH_FEATURE,
)


def FEATURES() -> List[String]:
    """The features this coordinator advertises to an agent that announces features, in the order it lists them."""
    var names = List[String]()
    names.append(String(DEFERRED_FEATURE))
    names.append(String(HALT_FEATURE))
    names.append(String(HEARTBEAT_V2))
    names.append(String(FORCED_FEATURE))
    names.append(String(FORCE_ROLLBACK_FEATURE))
    names.append(String(ORDER_FEATURE))
    names.append(String(VERDICT_ACKS_FEATURE))
    names.append(String(GRPC_FEATURE))
    names.append(String(TARGET_FEATURE))
    names.append(String(REPOSITORIES_FEATURE))
    names.append(String(FACTS_FEATURE))
    names.append(String(OPERATOR_KEYS_FEATURE))
    names.append(String(SSH_FEATURE))
    names.append(String(PREREQUISITES_FEATURE))
    names.append(String(MAINTENANCE_FEATURE))
    names.append(String(HOST_HEALTH_FEATURE))
    return names^


def OFFERED() -> List[String]:
    """The features of `FEATURES` advertised in the answer to a gRPC heartbeat of every agent that announces features,
    whether or not it named them: `force-rollback-v1`, `maintenance-v1`, `ssh-v1` (only while the coordinator holds an SSH
    user CA, `offered`) and `host-health-v1`."""
    var names = List[String]()
    names.append(String(FORCE_ROLLBACK_FEATURE))
    names.append(String(MAINTENANCE_FEATURE))
    names.append(String(SSH_FEATURE))
    names.append(String(HOST_HEALTH_FEATURE))
    return names^


def offered(name: String, holds_ssh_ca: Bool) -> Bool:
    """Whether a coordinator that holds an SSH user CA exactly when `holds_ssh_ca` offers the feature `name` to an agent
    that announces features without naming it: a name of `OFFERED`, except `ssh-v1` without the CA, since a daemon that
    named it would then be sent no access."""
    var names = OFFERED()
    var listed = False
    for i in range(len(names)):
        if names[i] == name:
            listed = True
    return listed and (holds_ssh_ca or name != String(SSH_FEATURE))


struct GatedField(Copyable, Movable):
    """A field of the answer to a heartbeat that goes only to an agent that announced a feature."""

    var field: String
    var feature: String

    def __init__(out self, field: StaticString, feature: StaticString):
        self.field = String(field)
        self.feature = String(feature)


def GATED_FIELDS() -> List[GatedField]:
    """The fields of the answer to a heartbeat that go only to an agent that announced a feature, each with the feature:
    the one place that says which. A field not listed is sent to every agent."""
    var fields = List[GatedField]()
    fields.append(GatedField("halts", HALT_FEATURE))
    fields.append(GatedField("order_id", ORDER_FEATURE))
    fields.append(GatedField("order_try", ORDER_FEATURE))
    fields.append(GatedField("package_digest", ORDER_FEATURE))
    fields.append(GatedField("acks", VERDICT_ACKS_FEATURE))
    fields.append(GatedField("health_written", HOST_HEALTH_FEATURE))
    return fields^


def sends(field: String, agreed: Optional[List[String]]) -> Bool:
    """Whether the answer field `field` goes to an agent whose announced features this coordinator also advertises are
    `agreed` (none for an agent that announced none): yes for a field `GATED_FIELDS` does not list, and for one it lists
    only when its feature is agreed."""
    var fields = GATED_FIELDS()
    for i in range(len(fields)):
        if fields[i].field != field:
            continue
        if not agreed:
            return False
        var names = agreed.value().copy()
        for j in range(len(names)):
            if names[j] == fields[i].feature:
                return True
        return False
    return True
