# =============================================================================
# upgrades.mojo -- what a route made ready for the connection it is about to upgrade.
# =============================================================================
#
# The Rust route of a WebSocket (crates/hostkeeper-coordinator/src/console/route.rs, ssh_terminal_route.rs) spawns the task that will run the
# stream and answers the `101`; hyper gives the task the connection when the answer is written. Here `route` answers an `ApiResponse`, a
# value with no task behind it, so the route keeps what the stream starts with (a console session attached to a stream, or the start of a
# terminal) in `Upgrades` under a ticket and the `101` carries the ticket (`Upgrade`, types.mojo); after the listener wrote the answer,
# `Handler.upgraded` takes what the ticket names and runs the stream on the connection.
#
# The table is bounded: `MAX_PENDING` upgrades may wait between a route's answer and the listener's hand-over, more than the listeners
# serve at once. A route that finds it full refuses the request `503 unavailable` before anything is attached, so an attach is never left
# without its stream.
# =============================================================================

from hostkeeper_coordinator_console.attach import Attached
from hostkeeper_coordinator_ssh.ssh_terminal import TerminalStart

comptime MAX_PENDING: Int = 16
"""The most upgrades made ready and not yet handed their connection."""


struct Upgrades(Movable):
    """The console attaches and the terminal starts made ready for a connection, by ticket."""

    var next: UInt64
    var console_tickets: List[UInt64]
    var consoles: List[Attached]
    var terminal_tickets: List[UInt64]
    var terminals: List[TerminalStart]

    def __init__(out self):
        self.next = 1
        self.console_tickets = List[UInt64]()
        self.consoles = List[Attached]()
        self.terminal_tickets = List[UInt64]()
        self.terminals = List[TerminalStart]()

    def count(self) -> Int:
        """How many upgrades wait for their connection."""
        return len(self.consoles) + len(self.terminals)

    def has_room(self) -> Bool:
        return self.count() < MAX_PENDING

    def keep_console(mut self, var attached: Attached) -> UInt64:
        """Keeps the attach of a console stream; its ticket."""
        var ticket = self.next
        self.next += 1
        self.console_tickets.append(ticket)
        self.consoles.append(attached^)
        return ticket

    def keep_terminal(mut self, var start: TerminalStart) -> UInt64:
        """Keeps the start of a terminal; its ticket."""
        var ticket = self.next
        self.next += 1
        self.terminal_tickets.append(ticket)
        self.terminals.append(start^)
        return ticket

    def take_console(mut self, ticket: UInt64) -> Optional[Attached]:
        """The attach kept under `ticket`, which is then forgotten."""
        for i in range(len(self.console_tickets)):
            if self.console_tickets[i] == ticket:
                _ = self.console_tickets.pop(i)
                return Optional[Attached](self.consoles.pop(i))
        return Optional[Attached]()

    def take_terminal(mut self, ticket: UInt64) -> Optional[TerminalStart]:
        """The start kept under `ticket`, which is then forgotten."""
        for i in range(len(self.terminal_tickets)):
            if self.terminal_tickets[i] == ticket:
                _ = self.terminal_tickets.pop(i)
                return Optional[TerminalStart](self.terminals.pop(i))
        return Optional[TerminalStart]()
