# =============================================================================
# heartbeater_features.mojo -- the features a heartbeat announces.
# =============================================================================
#
# The port of crates/hostkeeper-link/src/heartbeater_features.rs, with the cuts
# of step H18: the first Mojo daemon announces the words of the ports it
# has, and has no sink for operator keys, ssh, prerequisites, maintenance or
# host health, so `private-repository-v1`, `operator-keys-v1`, `ssh-v1`,
# `prerequisites-v1`, `maintenance-v1` and `host-health-v1` are never announced
# and the reports and answers behind them do not exist. What is left:
# `ANNOUNCED`, `repositories-v1` when the host has a repository configuration to
# manage, `facts-v1` when it has a facts file, and `force-rollback-v1` when the
# last reply advertised it.
# =============================================================================

from hostkeeper_link.port_traits import LoopPorts
from hostkeeper_link.words import ANNOUNCED, Feature, Features


def announced[P: LoopPorts](ports: P, advertised: Features) -> List[Feature]:
    """The features every heartbeat announces: `ANNOUNCED`, `repositories-v1` when the host has a repository configuration to
    manage, `facts-v1` when it has a facts file, and `force-rollback-v1` when the last reply advertised it (it is announced, like
    `maintenance-v1` in Rust, only once the coordinator advertised it, so that the names sent to an old coordinator stay within
    the 16 it reads)."""
    var features = ANNOUNCED()
    if ports.repositories_present():
        features.append(Feature.REPOSITORIES_V1)
    if ports.facts_present():
        features.append(Feature.FACTS_V1)
    if advertised.has(Feature.FORCE_ROLLBACK_V1):
        features.append(Feature.FORCE_ROLLBACK_V1)
    return features^
