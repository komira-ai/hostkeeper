# hostkeeper_coordinator_console

The coordinator's console in Mojo (step H13 of [the design page](../../docs/design/mojo-hostkeeper.md)): the port of the module
`console` of the coordinator crate.

The dial of a Mac's Screen Sharing connects to an IPv4 or an IPv6 address, or to a name (its IPv4 answer). It is bounded by its
connect timeout on the caller's lane (the lanes are step H14's): the connect is polled until it is made, refused or the timeout passes.
The resolution of a name is the system's and has no bound of its own, where the Rust's timeout covers both.

An operator opens a session of a host's console with a reason; the call audits it, answers the kind of console, the window to attach
in and the address the targets file gives, and reaches no device (`testing` holds the fixture the package's tests share: the
coordinator over a fake store on the manual clock, the operators and targets files in a scratch directory, and the scripted tool):

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_proto.console import ConsoleKind, ListConsoleSessionsRequest, OpenConsoleRequest

from hostkeeper_coordinator_console.sessions import console_list, console_open
from hostkeeper_coordinator_console.testing import Fixture, NODE, caller

var f = Fixture("readme-console-open")
f.rig.at(2010)
var opened = console_open(f.console, f.rig.c, f.enrolled, f.random, caller("bob"), OpenConsoleRequest(String(NODE), "boot order"))
assert_equal(opened.kind.value, ConsoleKind.CONSOLE_KIND_SERIAL)
assert_equal(Int(opened.expires_in_secs), 30)
var listed = console_list(f.console, f.rig.c, caller("bob"), ListConsoleSessionsRequest())
assert_equal(len(listed.sessions), 1)
assert_equal(listed.sessions[0].opened_by, "bob")
assert_equal(len(f.tool.seen()), 0)
```
