//! The keep-DHCP drop-in of a Linux host under systemd, written by the daemon for the port its
//! heartbeats reach the coordinator by, whatever that port's name (docs/operations/host-network.md).
//!
//! The packages ship one drop-in, `hostkeeper-keep-dhcp.conf` (`[Network]`
//! `KeepConfiguration=dhcp`), for the network file netplan generates for the interface `eno1`
//! alone: `/usr/lib/systemd/network/10-netplan-eno1.network.d/` ([`SHIPPED_INTERFACE`]). A host
//! whose cabled port has another name reads nothing of it. So, after a heartbeat, the daemon's
//! [`KeepDhcp`] looks, in this order:
//!
//! 1. The address the heartbeat link last reached the coordinator at (the one it keeps in the state
//!    directory, `crate::coordinator_address`); before the first, nothing is looked up or written.
//! 2. The interface the host's route to that address leaves by, through a [`RouteLookup`]
//!    ([`IpRoute`]: `ip route get <address>`, the kernel's own choice, policy routing included). A
//!    lookup that fails, or names no interface, writes nothing and removes nothing.
//! 3. netplan's network file of that interface, `/run/systemd/network/10-netplan-<interface>.network`.
//!    netplan names the file after its id, which the installer sets to the interface's name; a
//!    port with no such file (a host without netplan, under NetworkManager, or whose netplan id is
//!    not the interface's name) gets nothing written and nothing removed.
//! 4. The drop-in, [`DROP_IN`], in the administrator's directory of networkd:
//!    `/etc/systemd/network/10-netplan-<interface>.network.d/hostkeeper-keep-dhcp.conf`, written
//!    only when the file does not hold those bytes already (through a temporary file and a rename,
//!    mode 0644). On a port named `eno1` whose packaged copy is there, the packaged copy is the
//!    drop-in, and nothing is written.
//! 5. The daemon's drop-ins of other ports, in `/etc/systemd/network/10-netplan-*.network.d/`, are
//!    removed (a host whose route moved to another port), and so is the packaged `eno1` copy when
//!    the port is not `eno1`. An upgrade of the package brings that copy back, and the next look
//!    removes it again.
//!
//! The daemon never restarts or reloads networkd and never runs netplan: networkd reads the drop-in
//! at its next start or `networkctl reload` (host-network.md). The only program a look runs is the
//! route lookup's.
//!
//! A look runs at the first heartbeat (the link is made then), at the first heartbeat at least
//! [`RECHECK_SECS`] after the last look (or after the host's clock went back), and at a heartbeat
//! whose reached address is not the last look's. It is reported in the daemon's log, and in no
//! heartbeat: each file written or removed, and what the look came to when that changes (the port
//! and its drop-in, or why nothing is written; a failure as an error).

#![allow(
    dead_code,
    unused_imports,
    reason = "the tests come first: this stub writes nothing, and the next commit builds the module"
)]

use std::fs;
use std::io;
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use hostkeeper_launchd::PlatformKind;
use hostkeeper_link::{Log, UnixClock};
use hostkeeper_observe::command::MAX_STDOUT;
use hostkeeper_observe::{CommandRunner, ProcessRunner};

use crate::mac_files::{Rendered, Replace, replace};

/// The drop-in's file name, the packaged copy's.
pub const DROP_IN_NAME: &str = "hostkeeper-keep-dhcp.conf";

/// The interface the packages' copy of the drop-in is for.
pub const SHIPPED_INTERFACE: &str = "eno1";

/// The drop-in the daemon writes: the packaged copy's one setting, and nothing else.
pub const DROP_IN: &str = "\
# Written by hostkeeper for the port it reaches its coordinator by: networkd keeps the port's DHCP
# address and routes when it fails the link (docs/operations/host-network.md).
[Network]
KeepConfiguration=dhcp
";

/// The least time between two looks at one address, in seconds: ten minutes, as the serial
/// console baseline's, so a drop-in removed by hand is back within ten minutes and a heartbeat.
pub const RECHECK_SECS: u64 = 600;

/// The longest `ip route get` is given; it runs on the heartbeat loop.
pub const IP_DEADLINE: Duration = Duration::from_secs(5);

/// The name the temporary file of a written drop-in starts with.
const TEMPORARY: &str = "hostkeeper-keep-dhcp";

/// The longest name the kernel gives an interface (`IFNAMSIZ` less its terminating zero).
const MAX_INTERFACE_NAME: usize = 15;

/// Why the route to an address was not looked up.
#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
#[error("{command}: {why}")]
pub struct RouteError {
    /// The lookup, as run.
    pub command: String,
    /// What went wrong.
    pub why: String,
}

/// How the host's route to an address is looked up.
pub trait RouteLookup: Send + Sync {
    /// The name of the interface the host's route to `addr` leaves by.
    ///
    /// # Errors
    /// [`RouteError`]: the route was not looked up, or names no interface.
    fn interface(&self, addr: IpAddr) -> Result<String, RouteError>;
}

/// The route lookup of a Linux host: `ip route get <address>`, whose answer names the interface
/// after `dev`.
pub struct IpRoute {
    ip: PathBuf,
    runner: Arc<dyn CommandRunner>,
}

impl IpRoute {
    /// The lookup by the program `ip`, run through `runner`.
    #[must_use]
    pub fn new(ip: PathBuf, runner: Arc<dyn CommandRunner>) -> IpRoute {
        IpRoute { ip, runner }
    }

    /// The lookup of the host: iproute2's `/usr/sbin/ip`.
    #[must_use]
    pub fn host() -> IpRoute {
        IpRoute::new(
            PathBuf::from("/usr/sbin/ip"),
            Arc::new(ProcessRunner::new(MAX_STDOUT)),
        )
    }
}

impl RouteLookup for IpRoute {
    fn interface(&self, addr: IpAddr) -> Result<String, RouteError> {
        let _ = (&self.ip, &self.runner);
        Err(RouteError {
            command: addr.to_string(),
            why: "not built yet".to_owned(),
        })
    }
}

/// The directories a look reads and writes.
#[derive(Clone, Debug)]
pub struct KeepDhcpPaths {
    /// Where netplan generates networkd's files: `/run/systemd/network`.
    pub generated: PathBuf,
    /// networkd's administrator directory, where the daemon's drop-ins go: `/etc/systemd/network`.
    pub admin: PathBuf,
    /// The packages' copy of the drop-in, for [`SHIPPED_INTERFACE`].
    pub shipped: PathBuf,
}

impl KeepDhcpPaths {
    /// The places of a host whose root is `root` (`/` on a host).
    #[must_use]
    pub fn under(root: &Path) -> KeepDhcpPaths {
        KeepDhcpPaths {
            generated: root.join("run/systemd/network"),
            admin: root.join("etc/systemd/network"),
            shipped: root
                .join("usr/lib/systemd/network")
                .join(drop_in_dir(SHIPPED_INTERFACE))
                .join(DROP_IN_NAME),
        }
    }
}

/// The drop-in directory of netplan's network file of `interface`.
fn drop_in_dir(interface: &str) -> String {
    format!("10-netplan-{interface}.network.d")
}

/// What a look came to.
#[derive(Clone, Debug, PartialEq, Eq)]
enum Outcome {
    /// The port the coordinator is reached by, and the drop-in networkd reads for it.
    InPlace { interface: String, path: PathBuf },
    /// Nothing was written, for a reason that is no fault.
    Skipped(String),
    /// A step failed.
    Failed(String),
}

/// A look: when, at which address, and what it came to.
struct Look {
    at_unix: u64,
    reached: Option<IpAddr>,
    outcome: Outcome,
}

/// The daemon's keep-DHCP drop-in, for the port its heartbeats reach the coordinator by.
pub struct KeepDhcp {
    paths: KeepDhcpPaths,
    route: Arc<dyn RouteLookup>,
    /// The user the drop-in is written as and must be owned by.
    owner: u32,
    clock: Arc<dyn UnixClock>,
    log: Arc<dyn Log>,
    last: Mutex<Option<Look>>,
}

impl KeepDhcp {
    /// The drop-in at `paths`, for the port `route` says, written as `owner`, looked at on
    /// `clock`, saying what it did in `log`.
    #[must_use]
    pub fn new(
        paths: KeepDhcpPaths,
        route: Arc<dyn RouteLookup>,
        owner: u32,
        clock: Arc<dyn UnixClock>,
        log: Arc<dyn Log>,
    ) -> KeepDhcp {
        KeepDhcp {
            paths,
            route,
            owner,
            clock,
            log,
            last: Mutex::new(None),
        }
    }

    /// After a heartbeat whose link last reached the coordinator at `reached` (none before the
    /// first): a look, when one is due, as the module says.
    pub fn after_heartbeat(&self, reached: Option<IpAddr>) {
        let now = self.clock.unix_secs();
        let mut last = self.last.lock().unwrap_or_else(PoisonError::into_inner);
        let due = last.as_ref().is_none_or(|look| {
            look.reached != reached || now < look.at_unix || now - look.at_unix >= RECHECK_SECS
        });
        if !due {
            return;
        }
        let outcome = self.look(reached);
        if last.as_ref().is_none_or(|look| look.outcome != outcome) {
            self.log.line(&match &outcome {
                Outcome::InPlace { interface, path } => format!(
                    "keep_dhcp {interface}: the coordinator is reached by {interface}; its \
                     keep-DHCP drop-in is {}",
                    path.display()
                ),
                Outcome::Skipped(why) => format!("keep_dhcp: {why}"),
                Outcome::Failed(why) => format!("error: keep_dhcp: {why}"),
            });
        }
        *last = Some(Look {
            at_unix: now,
            reached,
            outcome,
        });
    }

    /// One look: not built yet, it writes nothing.
    fn look(&self, reached: Option<IpAddr>) -> Outcome {
        let _ = (&self.paths, &self.route, self.owner, reached);
        Outcome::Skipped("not built yet".to_owned())
    }
}

/// Whether `name` can be a network interface's name, and so a part of a file name: not empty, no
/// longer than the kernel allows, no `/`, and not `.` or `..`.
fn is_interface_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= MAX_INTERFACE_NAME
        && !name.contains('/')
        && name != "."
        && name != ".."
}

/// The keep-DHCP drop-in of a host of `kind`: on Linux under systemd the host's, written as the
/// daemon's user, looked at on `clock`; none under OpenRC (Alpine ships no netplan) or on a Mac.
#[must_use]
pub fn at_host(
    kind: PlatformKind,
    clock: Arc<dyn UnixClock>,
    log: Arc<dyn Log>,
) -> Option<Arc<KeepDhcp>> {
    match kind {
        PlatformKind::Linux => Some(Arc::new(KeepDhcp::new(
            KeepDhcpPaths::under(Path::new("/")),
            Arc::new(IpRoute::host()),
            rustix::process::geteuid().as_raw(),
            clock,
            log,
        ))),
        PlatformKind::Openrc | PlatformKind::Macos => None,
    }
}

#[cfg(test)]
#[path = "keep_dhcp_tests.rs"]
mod tests;
