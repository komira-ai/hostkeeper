# =============================================================================
# host_show.mojo -- the heartbeat a `Hosts.List` and `Hosts.Get` answer carries, made when the host's own is not shown yet.
# =============================================================================
#
# The Rust's `host.heartbeat.get_or_insert_default()`, which `show_serial_console_report` and `show` of the Remote Login probe
# call before they fill in one field of the heartbeat the operator sees: a heartbeat of nothing (every field at its default).
# =============================================================================

from hostkeeper_proto.agent import FullDiskAccess, HeartbeatRequest, Platform, ServiceBeat as ProtoServiceBeat, TrustedRootReason
from hostkeeper_proto.operator import Host as ProtoHost


def empty_heartbeat() -> HeartbeatRequest:
    """A heartbeat of nothing: every field at its default (the Rust's `HeartbeatRequest::default()`)."""
    return HeartbeatRequest(
        Platform(0),
        None,  # agent
        List[String](),  # features
        List[ProtoServiceBeat](),  # services
        None,  # sent_unix
        None,  # cert_not_after_unix
        None,  # last_renew_error
        None,  # trusted_root_age_secs
        TrustedRootReason(0),
        List[String](),  # installers
        None,  # repositories
        None,  # facts_generation
        None,  # remote_login_probe
        None,  # operator_keys
        None,  # prerequisites
        None,  # ssh
        None,  # bmc
        None,  # maintenance
        FullDiskAccess(0),
        None,  # serial_console
        None,  # health
    )


def ensure_heartbeat(mut host: ProtoHost):
    """Gives `host` a heartbeat of nothing when it shows none (the Rust's `get_or_insert_default`)."""
    if not host.heartbeat:
        host.heartbeat = Optional[HeartbeatRequest](empty_heartbeat())
