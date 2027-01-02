# hostkeeper_console

The coordinator's console in Mojo, as a library: the port of the whole Rust crate `hostkeeper-console` (step H13 of
[the design page](../../docs/design/mojo-hostkeeper.md)). The Rust crate stays the one a release ships; this package is built
and tested beside it. The package has no socket, thread or process: the tool that runs `ipmitool` and the WebSocket are the
coordinator's console package's, which reads the tool and the bridge through the ports and the queues below. Each name is
imported from the module that defines it (`from hostkeeper_console.operators import Operators`).

- The three files the console reads: `operators` (`Operators`: who may open a console and who may change power),
  `targets` (`Targets`: the address of each host's BMC by MAC), `credential` (`BmcCredential`: the BMC's user and password, which
  prints as redacted), each refusing a file with the error text of the Rust crate, which names its flag and never its path; and
  `read_error` (`ReadError`, `read_text`: how a file is read, at most a number of bytes, as text), `toml_shape` (the shape checks
  of those files' TOML: serde's texts for an unknown, missing or mistyped key) and `address` (`Address`: an IP or a DNS name).
- Audit: `reason` (`audit_reason`: the reason of an audit line, cut at 256 bytes on a character boundary).
- The tool's port: `ipmi` (`Tool`, `Shell` and `Activation`, the traits the coordinator's process runner implements; `Invocation`,
  which holds the arguments of a run and the password for the environment only; `Settings`, `ToolText`, `ShellError`).
- The BMC: `bmc_types` (`PowerAction`, `BootDevice`, `BmcError` and the rest), `bmc_parse` (the readers of the tool's text),
  `bmc` (`Bmc`: power, boot device and the address check, over a `Tool`) and `sol` (`activate_sol`, `deactivate_sol`: Serial over
  LAN).
- Sessions: `session` (`Sessions`: the table of open consoles, the limits of a host and of the fleet, the attach and expiry
  rules), `close` (`Close`: the close codes of a console's WebSocket), `bridge` (`Bridge`: a console's bytes between a browser
  and a device, stepped by the caller) and `channel` (the bounded queues the bridge moves bytes between).
- Tests: `scripted` (`Scripted`: a double of the tool that answers what a test scripts and records what it was asked; the
  coordinator's tests import it), `rig` (a BMC at a fixed address over it) and `testing_files` (a scratch directory that
  removes itself).

There is no runtime: a bridge is a value the caller steps, and a queue that is full or empty answers at once. The bridge takes a
message from a side only when the other side has room for it, which holds the one-message back-pressure of the Rust channels.

An operator is named in the operators file; asking whether one may make a call answers why not, or nothing:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_console.operators import Denied, Need, Operators

var operators = Operators.parse('[[operator]]\nname = "alice"\n\n[[operator]]\nname = "bob"\npower = false\n')
assert_false(Bool(operators.check("alice", Need.POWER)))
assert_false(Bool(operators.check("bob", Need.CONSOLE)))
var denied = operators.check("bob", Need.POWER)
assert_true(Bool(denied) and denied.value() == Denied.POWER_NOT_PERMITTED)
var stranger = operators.check("carol", Need.CONSOLE)
assert_true(Bool(stranger) and stranger.value() == Denied.NO_CONSOLE_ACCESS)
```

A device's address is an IP address, written canonically, or a DNS name, lowered; `Address.parse` says which, or nothing for a
text that is neither:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_console.address import Address

var ip = Address.parse("127.0.0.1")
assert_true(Bool(ip) and ip.value().is_ip())
var name = Address.parse("BMC-01")
assert_true(Bool(name) and not name.value().is_ip())
assert_equal(name.value().name(), "bmc-01")
assert_false(Bool(Address.parse("not a name")))
```

A BMC call opens one session of the tool, reads the BMC's MAC to check it is the record's host, and sends the command. A test
scripts the tool's answers on `Scripted` and reads what was asked:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_console.bmc_types import PowerAction, PowerAnswer, PowerState
from hostkeeper_console.rig import Fixture, MAC_ANSWER
from hostkeeper_console.scripted import three

var fixture = Fixture()
fixture.tool.session(three(MAC_ANSWER, "Chassis Power is on\n", "Chassis Power Control: Cycle\n"))
var answer = fixture.bmc().power(PowerAction.CYCLE)
assert_true(answer == PowerAnswer(PowerState.ON, PowerAction.CYCLE))
assert_equal(fixture.tool.unused(), 0)
```
