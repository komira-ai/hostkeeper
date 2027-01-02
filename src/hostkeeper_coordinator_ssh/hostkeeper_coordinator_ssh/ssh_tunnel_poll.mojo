# =============================================================================
# ssh_tunnel_poll.mojo -- the poll that closes the tunnels that must not go on, and the drain at stop.
# =============================================================================
#
# The port of `Tunnels::poll_once`, `poll_loop`, `drain`, `stop_all`, `credential_holds` and `permitted` of
# crates/hostkeeper-coordinator/src/ssh_tunnel.rs, as ticks the caller drives on its clock (design decision 1).
#
# `poll_once` stops a tunnel with `token_revoked` when its credential is gone (the port `CredentialCheck` says so: its operator has no
# token any more, neither in the tokens file nor among the API tokens, or, for the tunnel of a UI terminal, the session it runs under no
# longer lives); with `not_permitted` when the operators file no longer lists and permits the operator the host, or the host is no longer
# enrolled; with `revoked` when the book says its certificate was revoked; and with `instance_lost` when the book no longer holds it
# (another instance's reaper closed it). An operators file that cannot be read stops none for `not_permitted`. The poll passes the
# book the ids of the tunnels held and of those being opened (recorded, not registered), so the book refreshes them and reaps every
# other row that went stale, this instance's own included.
#
# `poll_tick` is the loop of the Rust: the first tick is at once, and a tick that is late delays the next (tokio's `Delay`), so the poll
# runs `poll` seconds after the last one ran. `drain_begin` and `drain_step` are the drain: no tunnel is opened any more; the tunnels
# held end on their own until `drain` seconds passed, then the rest are stopped with `coordinator_stopping`, and the drain is over when
# the registry is empty, or `CLOSE_GRACE` seconds after it stopped them.
# =============================================================================

from log import ArgStr, ArgU64, Field, error, info, warn

from hostkeeper_coordinator_enrollment.random import RandomSource
from hostkeeper_coordinator_fleet.credential import CredentialCheck
from hostkeeper_coordinator_groups.seams import EnrolledHost, EnrolledHosts

from hostkeeper_coordinator_ssh.ssh_book import Book, Cause
from hostkeeper_coordinator_ssh.ssh_ledger import Ledger
from hostkeeper_coordinator_ssh.ssh_operators import Operators, Target
from hostkeeper_coordinator_ssh.ssh_sign import Signing
from hostkeeper_coordinator_ssh.ssh_tunnel import CLOSE_GRACE, Tunnels

comptime DRAIN_IDLE: Int = 0
"""The drain has not begun."""
comptime DRAIN_WAITING: Int = 1
"""No tunnel is opened; the tunnels held end on their own."""
comptime DRAIN_STOPPING: Int = 2
"""The rest were stopped; the drain waits for them to close in the book."""
comptime DRAIN_DONE: Int = 3


def _permitted[
    L: Ledger, R: RandomSource, E: EnrolledHosts
](ssh: Signing[L, R], hosts: E, operators: Operators, operator: String, host_id: String) -> Bool:
    """Whether the operators file as read lists `operator` and permits it the host `host_id`, which must still be enrolled. A host that
    cannot be read keeps the tunnel: the next poll reads it again."""
    var found: Optional[EnrolledHost]
    try:
        found = hosts.enrolled_host(host_id)
    except why:
        warn["a host could not be read: its tunnels are kept", "hostkeeper_coordinator_ssh"](
            Field("why", ArgStr(String(why)))
        )
        return True
    if not found:
        return False
    var host = found.take()
    return operators.lists(operator) and operators.permits(
        operator, Target(host_id.copy(), host.host_group.copy(), ssh.class_of(host_id))
    )


def poll_once[
    L: Ledger, R: RandomSource, C: CredentialCheck, E: EnrolledHosts
](mut tunnels: Tunnels, ssh: Signing[L, R], credentials: C, hosts: E):
    """One turn of the poll: stops the tunnels that must not go on, and writes the book's view of this instance (its last-seen time, the
    reaping of lost instances)."""
    var readable = True
    var operators = Operators()
    try:
        operators = ssh.read_operators()
    except why:
        readable = False
        warn["the operators file could not be read: its tunnels are kept", "hostkeeper_coordinator_ssh"](
            Field("why", ArgStr(String(why)))
        )
    var ids = List[UInt64]()
    var stops = List[UInt64]()
    var causes = List[Cause]()
    for i in range(len(tunnels.list)):
        ref tunnel = tunnels.list[i]
        if not tunnel.live:
            continue
        ids.append(tunnel.id)
        if not credentials.credential_holds(tunnel.operator, tunnel.credential):
            stops.append(tunnel.id)
            causes.append(Cause.TOKEN_REVOKED)
        elif readable and not _permitted(ssh, hosts, operators, tunnel.operator, tunnel.host_id):
            stops.append(tunnel.id)
            causes.append(Cause.NOT_PERMITTED)
    for i in range(len(stops)):
        tunnels.stop(stops[i], causes[i])
    # The tunnels held and those being opened: the book refreshes both and reaps the rest.
    for i in range(len(tunnels.recorded)):
        ids.append(tunnels.recorded[i])
    var stale = UInt64.max
    if tunnels.limits.poll_secs <= UInt64.max // 3:
        stale = tunnels.limits.poll_secs * 3
    try:
        var polled = tunnels.book.poll(tunnels.instance, ids, stale)
        if polled.reaped > 0:
            info["closed the tunnels of instances that were lost", "hostkeeper_coordinator_ssh"](
                Field("reaped", ArgU64(polled.reaped))
            )
        for i in range(len(polled.revoked)):
            tunnels.stop(polled.revoked[i], Cause.REVOKED)
        for i in range(len(polled.gone)):
            tunnels.stop(polled.gone[i], Cause.INSTANCE_LOST)
    except why:
        warn["the book of the tunnels was not polled", "hostkeeper_coordinator_ssh"](Field("why", ArgStr(String(why))))


def poll_tick[
    L: Ledger, R: RandomSource, C: CredentialCheck, E: EnrolledHosts
](mut tunnels: Tunnels, ssh: Signing[L, R], credentials: C, hosts: E, now: UInt64) -> Bool:
    """Polls when the poll is due at `now` (the first tick is due at once; the next, `poll` seconds after this one ran); whether it did."""
    if now < tunnels.next_poll:
        return False
    tunnels.next_poll = now + tunnels.limits.poll_secs
    poll_once(tunnels, ssh, credentials, hosts)
    return True


def stop_all(mut tunnels: Tunnels):
    """The drain gave up waiting: stops every tunnel held, and every one that registers from now on, with `coordinator_stopping`."""
    tunnels.stopping = True
    for i in range(len(tunnels.list)):
        if tunnels.list[i].live and not tunnels.list[i].stop:
            tunnels.list[i].stop = Optional[Cause](Cause.COORDINATOR_STOPPING)


def drain_begin(mut tunnels: Tunnels, now: UInt64):
    """Stops taking tunnels; the tunnels held have `drain` seconds from `now` to end on their own."""
    tunnels.draining = True
    tunnels.drain_deadline = now + tunnels.limits.drain_secs
    tunnels.drain_phase = DRAIN_WAITING


def drain_step(mut tunnels: Tunnels, now: UInt64) -> Bool:
    """One look of the drain at `now`: whether it is over. It is over when the registry holds no tunnel and no place, or when the
    tunnels it stopped did not close in the book within `CLOSE_GRACE`; it stops the rest once `drain` seconds passed."""
    if tunnels.drain_phase == DRAIN_IDLE:
        return False
    if tunnels.drain_phase == DRAIN_DONE:
        return True
    if tunnels.idle():
        tunnels.drain_phase = DRAIN_DONE
        return True
    if tunnels.drain_phase == DRAIN_WAITING and now >= tunnels.drain_deadline:
        stop_all(tunnels)
        tunnels.drain_phase = DRAIN_STOPPING
        tunnels.grace_deadline = now + CLOSE_GRACE
        return False
    if tunnels.drain_phase == DRAIN_STOPPING and now >= tunnels.grace_deadline:
        error[
            "the tunnels did not close in the book in time: the stop goes on and the rows are left to another instance's poll",
            "hostkeeper_coordinator_ssh",
        ]()
        tunnels.drain_phase = DRAIN_DONE
        return True
    return False
