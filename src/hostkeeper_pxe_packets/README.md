# hostkeeper_pxe_packets

The packets of network install, in Mojo: the port of `crates/hostkeeper-pxe-packets`, in the order of the steps of
[the design page](../../docs/design/mojo-hostkeeper.md) (section 6.2, step H27). It is a pure package: it reads no clock,
opens no socket and reads no file. The caller (`hostkeeper_pxe`, which serves these packets) passes in what it read and sends
what comes out.

- DHCP: a packet read off UDP 67 or 4011. In proxy mode it gets a proxy offer or ACK (no address, the echoed vendor class,
  option 43 and the boot file of its architecture), or nothing and the reason. In router mode nothing is ever sent: a
  DISCOVER's architecture is kept for its MAC, and a REQUEST teaches the address its client takes (`Lease`).
- TFTP: a read request resolved to a file of the served set, a generated name, or the shim that `hostkeeper/boot.efi`
  stands for; every other request refused with a TFTP error. A `Transfer` numbers the blocks and ends with the short block
  of RFC 1350, after the option negotiation of RFC 2347 (`blksize`, `tsize`).
- `Mac`, `ClientArch` and `BootSets`: a client's hardware address, the architecture it states in DHCP option 93 and the
  platform that takes, and the platforms that have a boot set, with the TFTP names of their boot loaders.

The modules, each naming its Rust file in its header (the Rust crate's modules `dhcp` and `tftp` are several files here, since
Mojo has no cyclic imports and no module path to tell their names apart):

- `_fmt.mojo`, `ipv4.mojo`, `mac.mojo`, `mac_map.mojo`: the small text helpers (Rust's `{:?}` of a string, two hex digits,
  the ASCII case); the IPv4 address (`std::net::Ipv4Addr`); `Mac` (`mac.rs`); the maps by MAC the caller passes in
  (`AnswerSet`, `RecordPlatforms`: the two `BTreeMap`s).
- `arch.mojo`: `ClientArch`, `LoaderNames`, `BootSetsError`, `BootSets` (`arch.rs`). `Platform` is `hostkeeper_wire`'s.
- `dhcp_packet.mojo`, `dhcp_learn.mojo`, `dhcp.mojo`: `DhcpError`, `MessageType`, `BootClass`, `Packet`, the proxy offer
  (`dhcp/packet.rs`); `Lease` and the bounded learning of router mode (`dhcp/learn.rs`); `Mode`, `Port`, `Server`, `Reply`,
  `Outcome`, `Ignored` and `DhcpService` (`dhcp/mod.rs`).
- `tftp_packet.mojo`, `tftp_refused.mojo`, `tftp_transfer.mojo`, `tftp.mojo`: the packets and the request reader
  (`tftp/packet.rs`); `Refused` and `BOOT_EFI`, with `MAX_BLOCKS` (`tftp/mod.rs`, `tftp/transfer.rs`, apart because both
  `tftp.mojo` and `tftp_transfer.mojo` name them); the transfer (`tftp/transfer.rs`); `FileSet`, `Target` and `on_request`
  (`tftp/mod.rs`).
- `testkit.mojo`: the packets of the tests, built byte by byte (`tests/packets/build.rs`), shipped in the library for the
  tests of `hostkeeper_pxe`.

Where the port differs from the Rust crate (each module's header says which of these it holds):

- Error enums and the sum types are each one struct of an `Int` `kind` with the fields of every kind, one static
  constructor per variant, and `write_to` writing the Rust `Display` word for word; the fields a kind does not use hold fixed
  placeholders, so two values compare field by field. `MessageType` is the option 53 byte itself.
- `Send`, `Step`, `Options`, `Request` and `Read` of `tftp` are `TftpSend`, `TransferStep`, `TftpOptions`, `TftpRequest` and
  `TftpRead`; `Transfer::start` is the function `start_transfer`, which gives a `Started` (the Rust pair).
- The `BTreeMap`s are sorted lists found by binary search; the `Bounded` map of router mode finds the entry to drop by a
  walk over at most 4096 insertion numbers where Rust pops the first of a second tree.
- Sizes, offsets and block numbers are `Int`s; a file's size is below 2^63.
- Rust's `{:?}` of a string escapes the Unicode characters that are not printable; `debug_str` escapes the ASCII and C1
  controls only. Every string the TFTP reader quotes is printable ASCII.

Every error writes the Rust text word for word. The public functions take and return owned values only; no raw pointers.

## Examples

A PXE client of architecture 7 that the answer set holds gets the proxy offer of 300 bytes that names the shim of its
platform (the builders are `hostkeeper_pxe_packets.testkit`'s):

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_wire import Platform
from hostkeeper_pxe_packets.dhcp import Mode, Port, ReplyTo
from hostkeeper_pxe_packets.testkit import DhcpClient, answers, both_sets, pxe_class, recorded, reply_of, service

var dhcp = service(Mode.PROXY)
var discover = DhcpClient.discover(recorded(), pxe_class(), 7)
var proxy_offer = reply_of(dhcp.on_packet(Port.DHCP, discover.bytes(), answers(Optional[Platform]()), both_sets()))
assert_equal(proxy_offer.boot_file, "hostkeeper/shimx64.efi")
assert_equal(len(proxy_offer.bytes), 300)
assert_equal(proxy_offer.to, ReplyTo.BROADCAST)
```

A MAC the answer set does not hold gets nothing, and the reason reads as `serve` logs it:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_pxe_packets.dhcp import Mode, Port
from hostkeeper_pxe_packets.mac_map import AnswerSet
from hostkeeper_pxe_packets.testkit import DhcpClient, both_sets, pxe_class, recorded, service

var dhcp = service(Mode.PROXY)
var discover = DhcpClient.discover(recorded(), pxe_class(), 7)
var outcome = dhcp.on_packet(Port.DHCP, discover.bytes(), AnswerSet(), both_sets())
assert_equal(String(outcome.ignored), "0c:c4:7a:1f:ab:02 is not in the answer set")
```

In router mode nothing is sent: a REQUEST that names the address the router offered teaches the address, its MAC and
its architecture, and `lease` gives it back:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_pxe_packets.dhcp import Mode, Port
from hostkeeper_pxe_packets.dhcp import Outcome as Dhcp_Outcome
from hostkeeper_pxe_packets.testkit import DhcpClient, answers, both_sets, bs, offered, recorded, service
from hostkeeper_wire import Platform

var dhcp = service(Mode.ROUTER)
var request = DhcpClient.selecting(recorded()).plus(93, bs(0, 11))
var outcome = dhcp.on_packet(Port.DHCP, request.bytes(), answers(Optional[Platform]()), both_sets())
assert_true(outcome.kind == Dhcp_Outcome.LEASE)
var lease = dhcp.lease(offered()).value().copy()
assert_equal(String(lease.mac), "0c:c4:7a:1f:ab:02")
assert_equal(lease.arch.value().value(), 11)
```

A TFTP read request is resolved against the served set and then sent in blocks: `/grub/grub.cfg` is `grub/grub.cfg`, and a
file of 700 bytes goes in a block of 512 and a short block of 188:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_pxe_packets.dhcp_learn import Lease
from hostkeeper_pxe_packets.mac_map import RecordPlatforms
from hostkeeper_pxe_packets.testkit import both_sets, bs, text
from hostkeeper_pxe_packets.tftp import FileSet, Target, on_request
from hostkeeper_pxe_packets.tftp_transfer import TftpSend, TransferStep, start_transfer

var files = FileSet()
files.add_file("grub/grub.cfg")
var request = bs(0, 1)
request.extend(text("/grub/grub.cfg"))
request.append(0)
request.extend(text("octet"))
request.append(0)
var tftp_read = on_request(request, files, Optional[Lease](), RecordPlatforms(), both_sets())
assert_equal(tftp_read.target, Target.file("grub/grub.cfg"))
var started = start_transfer(tftp_read.options, 700)
assert_equal(started.first, TftpSend.data(1, 0, 512))
assert_equal(started.transfer.on_packet(bs(0, 4, 0, 1)), TransferStep.of_send(TftpSend.data(2, 512, 700)))
assert_equal(started.transfer.on_packet(bs(0, 4, 0, 2)), TransferStep.done())
```

A request that could leave the tree is refused with the TFTP error the client is sent:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_pxe_packets.tftp_refused import Refused

var refused = Refused.unsafe_name("../etc/passwd")
assert_equal(String(refused), 'the name "../etc/passwd" is not a relative path of plain components')
assert_equal(String(refused.code()), "AccessViolation")
assert_equal(len(refused.packet()), 21)
```

## Build files

`BUCK` builds the package with komira's `mojo_library` (komira is the git external cell `komira`, `.buckconfig`).
`buck2 build //src/hostkeeper_pxe_packets:hostkeeper_pxe_packets` runs every test of `tests/` and the examples above, and
makes the package only once they all pass; the farm lane builds it as part of `//:mojo` (`docs/farm.md`). `coverage_held`
holds the package's line coverage at komira's 99%.
