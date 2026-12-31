//! The tests of `serve`. The answer set and the inventory are tested as pure functions; the run
//! is tested end to end: `serve` started through its own command line, on loopback sockets the
//! kernel gives ports to, reading a fake coordinator over TLS, and spoken to as a machine's
//! firmware, GRUB and installer would, by DHCP, TFTP and HTTP.

pub(crate) mod fake;
pub(crate) mod kit;

mod answers;
mod edges;
mod http;
mod inventory;
mod notify;
mod proxy;
mod reads;
pub(crate) mod repositories;
mod router;
mod sealed;
mod sockets;
mod start;
mod tftp;
