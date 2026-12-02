#![cfg(feature = "privileged")]
//! The networkd drop-in the deb and the rpm ship for a farm node's LAN interface
//! (`packaging/linux/network/10-netplan-eno1.network.d/hostkeeper-keep-dhcp.conf`,
//! `docs/operations/host-network.md`), as root against the runner's own systemd-networkd
//! (systemd 255 on `ubuntu-24.04`, the release the farm's nodes run).
//!
//! Each test makes a LAN of its own: a veth pair with one end in the host's network namespace,
//! which networkd configures from a network file the test writes in `/run/systemd/network` for
//! that link alone, and the other end in a namespace of the test, where a DHCP server of the test
//! (a thread of it, with a socket made in that namespace) gives the link one address, a lease of
//! [`LEASE_SECS`] and a router. The network file also holds a static route of host scope through
//! the router, with `GatewayOnLink=no` (without it networkd 255 sets the route on-link, as the
//! file has no static address, and sends it before the link has an address). networkd holds the
//! route until a route of the link covers the router, which is the DHCP address's prefix route,
//! then sends it, after the DHCP default route; the kernel refuses every route of host scope that
//! has a gateway (`EINVAL`, "Route with host scope can not have a gateway"), whatever its tables
//! hold, and networkd logs `Could not set route`, puts the link in the failed state and stops its
//! DHCP client: the path a route that timed out in a host-wide memory stall took on a farm node.
//! The DHCP routes go to a routing table of the test's own, so the runner's routes are not
//! touched.
//!
//! - With the shipped drop-in placed where the packages install theirs (in
//!   `/usr/lib/systemd/network`, in the drop-in directory named for the test's network file), the
//!   failed link keeps its DHCP address with an infinite lifetime, and its default route: the
//!   kernel never removes an address whose lifetime is infinite, so the host stays reachable at
//!   it.
//! - Without it, the address keeps the lease's lifetime, and once the lease runs out the kernel
//!   removes it, with nothing left to renew it: the outage the drop-in is for, reproduced on the
//!   networkd the farm runs. (On a farm node the default route, in the main table, goes with the
//!   address; the kernel flushes a dead address's routes from the main table only, so the test's
//!   own table keeps a route that no address serves, and the test does not look at it then.)
//!
//! Each wait polls the state networkd and the kernel reach, a bounded number of looks; nothing
//! asserts how long a wait took. Dropping a LAN stops its server, deletes its namespace (and with
//! it the veth pair, its addresses and its routes) and its network files, and has networkd read
//! its configuration again.

mod support;

use std::fs;
use std::net::{Ipv4Addr, SocketAddrV4, UdpSocket};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread::JoinHandle;
use std::time::Duration;

use hostkeeper_privileged::{SYSTEMD_RUNTIME_DIR, check_host};
use hostkeeper_pxe_packets::dhcp::{MessageType, Packet};
use hostkeeper_steps::systemd::SYSTEMCTL;
use socket2::{Domain, Protocol, Socket, Type};

use support::{JOURNALCTL, run, run_ok};

/// `networkctl`, of systemd.
const NETWORKCTL: &str = "/usr/bin/networkctl";
/// `ip`, of iproute2, found on the `PATH` (`/usr/bin` or `/usr/sbin`, by distribution).
const IP: &str = "ip";
/// Where networkd reads network files made at run time; the test's go here, for links of the
/// test's own names, and match no link of the host.
const RUNTIME_NETWORK: &str = "/run/systemd/network";
/// Where the packages install networkd drop-ins; the test's goes in the drop-in directory named for
/// its own network file, which no network file of the host has.
const VENDOR_NETWORK: &str = "/usr/lib/systemd/network";
/// Where networkd writes the state of each link, by its index (`ADMIN_STATE=` among it).
const LINK_STATES: &str = "/run/systemd/netif/links";
/// The shipped drop-in, from `packaging/linux`, and the name it is placed under.
const SHIPPED: &str = "network/10-netplan-eno1.network.d/hostkeeper-keep-dhcp.conf";
const DROP_IN: &str = "hostkeeper-keep-dhcp.conf";

/// The LAN, a documentation prefix: the server's (and the router's, the static route's gateway)
/// address, the one address it gives, and the prefix length.
const ROUTER: Ipv4Addr = Ipv4Addr::new(198, 51, 100, 1);
const CLIENT: Ipv4Addr = Ipv4Addr::new(198, 51, 100, 50);
const PREFIX: u8 = 24;
/// The static route's destination, a documentation prefix.
const UNREACHABLE: &str = "203.0.113.0/24";
/// How long a lease the server gives lasts, in seconds: long enough for networkd to configure
/// the link and fail it, short enough that the test without the drop-in sees the lease run out.
const LEASE_SECS: u32 = 30;
/// An address lifetime the kernel never ends (`ip` prints it as `forever`).
const FOREVER: u64 = 0xffff_ffff;
/// The server's end of the veth pair, in the server's namespace.
const LAN_LINK: &str = "lan0";

/// DHCP's ports.
const SERVER_PORT: u16 = 67;
const CLIENT_PORT: u16 = 68;
/// The fixed part of a BOOTP packet, the header up to and with `file`, and the least size of a
/// whole one (RFC 951).
const HEADER: usize = 236;
const BOOTP_SIZE: usize = 300;
/// The magic cookie of RFC 2131, after the header.
const COOKIE: [u8; 4] = [99, 130, 83, 99];
/// DHCP's message types the server sends.
const OFFER: u8 = 2;
const ACK: u8 = 5;
/// How often the server's thread looks at its stop flag while no packet comes.
const STOP_LOOK: Duration = Duration::from_millis(200);

/// How many looks a wait makes before it fails the test, [`POLL`] apart: five minutes, many
/// times what networkd and a lease of [`LEASE_SECS`] take.
const LOOKS: u32 = 3000;
const POLL: Duration = Duration::from_millis(100);

/// The text of the shipped drop-in.
fn shipped() -> String {
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../packaging/linux")
        .join(SHIPPED);
    fs::read_to_string(&path).unwrap_or_else(|e| panic!("read {}: {e}", path.display()))
}

/// Runs `ip` with `args` and fails the test unless it exits 0.
fn ip(args: &[&str]) -> String {
    run_ok(IP, args)
}

/// What `ip -j` printed for `args`, read as JSON: an empty list when it printed nothing, as it
/// does for a routing table that holds no route.
fn ip_json(args: &[&str]) -> Vec<serde_json::Value> {
    let printed = ip(args);
    if printed.trim().is_empty() {
        return Vec::new();
    }
    serde_json::from_str(&printed)
        .unwrap_or_else(|e| panic!("ip {args:?} printed {printed:?}: {e}"))
}

/// The server's answer to the datagram `bytes`: an offer to a discover, an ack to a request for
/// this server (or one that names none), each of [`CLIENT`]; nothing to anything else.
fn answer(bytes: &[u8]) -> Option<Vec<u8>> {
    let packet = Packet::parse(bytes).ok().filter(Packet::is_request)?;
    let kind = match packet.message_type() {
        MessageType::Discover => OFFER,
        MessageType::Request if packet.server_id().is_none_or(|s| s == ROUTER) => ACK,
        _ => return None,
    };
    let mut out = vec![0u8; HEADER];
    out[0] = 2;
    out[1] = 1;
    out[2] = 6;
    // xid and flags as the client sent them, the address given, and chaddr.
    out[4..8].copy_from_slice(&bytes[4..8]);
    out[10..12].copy_from_slice(&bytes[10..12]);
    out[16..20].copy_from_slice(&CLIENT.octets());
    out[28..44].copy_from_slice(&bytes[28..44]);
    out.extend_from_slice(&COOKIE);
    let mask = Ipv4Addr::from(u32::MAX << (32 - u32::from(PREFIX)));
    let options: [(u8, &[u8]); 5] = [
        (53, &[kind]),
        (54, &ROUTER.octets()),
        (51, &LEASE_SECS.to_be_bytes()),
        (1, &mask.octets()),
        (3, &ROUTER.octets()),
    ];
    for (code, value) in options {
        out.push(code);
        out.push(u8::try_from(value.len()).expect("a short option"));
        out.extend_from_slice(value);
    }
    out.push(255);
    out.resize(out.len().max(BOOTP_SIZE), 0);
    Some(out)
}

/// The test's DHCP server: a thread with a socket made in the LAN's namespace on UDP 67, which
/// broadcasts each answer to UDP 68 on [`LAN_LINK`]. Dropping it stops the thread.
struct Server {
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

impl Server {
    fn start(ns: &str) -> Server {
        let path = format!("/run/netns/{ns}");
        // A socket made in a thread that moved into the namespace stays of that namespace in
        // any thread.
        let socket = std::thread::spawn(move || {
            let file = fs::File::open(&path).unwrap_or_else(|e| panic!("open {path}: {e}"));
            rustix::thread::move_into_link_name_space(
                std::os::fd::AsFd::as_fd(&file),
                Some(rustix::thread::LinkNameSpaceType::Network),
            )
            .unwrap_or_else(|e| panic!("enter the namespace {path}: {e}"));
            let socket = Socket::new(Domain::IPV4, Type::DGRAM, Some(Protocol::UDP))?;
            socket.set_reuse_address(true)?;
            socket.bind_device(Some(LAN_LINK.as_bytes()))?;
            socket.set_broadcast(true)?;
            socket.bind(&SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, SERVER_PORT).into())?;
            std::io::Result::<UdpSocket>::Ok(socket.into())
        })
        .join()
        .unwrap_or_else(|_| panic!("the thread in {ns} failed"))
        .expect("the DHCP server's socket");
        socket
            .set_read_timeout(Some(STOP_LOOK))
            .expect("a read timeout");
        let stop = Arc::new(AtomicBool::new(false));
        let stopped = Arc::clone(&stop);
        let to = SocketAddrV4::new(Ipv4Addr::BROADCAST, CLIENT_PORT);
        let thread = std::thread::spawn(move || {
            let mut buffer = [0u8; 1500];
            while !stopped.load(Ordering::SeqCst) {
                // A timeout is the look at the stop flag; any other error ends nothing either.
                let Ok((read, _)) = socket.recv_from(&mut buffer) else {
                    continue;
                };
                if let Some(reply) = answer(&buffer[..read]) {
                    let _ = socket.send_to(&reply, to);
                }
            }
        });
        Server {
            stop,
            thread: Some(thread),
        }
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

/// One test's LAN: its namespace, the host's end of the veth pair, the network file networkd
/// configures that end from, the routing table of its DHCP routes, and its server.
struct Lan {
    ns: String,
    link: String,
    network: PathBuf,
    table: String,
    server: Option<Server>,
}

impl Lan {
    /// Makes the LAN of the test `tag` (one lowercase letter) with `drop_in`, if given, placed as
    /// [`DROP_IN`] in the drop-in directory of its network file, and starts its server.
    ///
    /// # Panics
    /// The test does not run as root under systemd, or a step of the LAN fails.
    fn new(tag: &str, drop_in: Option<&str>) -> Lan {
        let root = rustix::process::geteuid().is_root();
        if let Err(e) = check_host(root, Path::new(SYSTEMD_RUNTIME_DIR)) {
            panic!("{e}");
        }
        let active = run(
            SYSTEMCTL,
            &["is-active", "--quiet", "systemd-networkd.service"],
        );
        assert!(
            active.status.success(),
            "systemd-networkd is not running on this host: the test drives it and has nothing to \
             drive"
        );
        let pid = std::process::id();
        // A table of each test's own: the tests of one run share the pid.
        let table = 100_000 + pid % 100_000 * 26 + u32::from(tag.as_bytes()[0] - b'a');
        // Into the drop guard first, so that a step that fails below still undoes those before it.
        let mut lan = Lan {
            ns: format!("hk-nf{tag}-{pid}"),
            link: format!("hk{pid}{tag}"),
            network: Path::new(RUNTIME_NETWORK).join(format!("10-hkci-{tag}-{pid}.network")),
            table: table.to_string(),
            server: None,
        };
        let network = format!(
            "[Match]\nName={link}\n\n\
             [Network]\nDHCP=ipv4\nLinkLocalAddressing=no\nIPv6AcceptRA=no\n\n\
             [DHCPv4]\nRouteTable={table}\n\n\
             [Route]\nDestination={UNREACHABLE}\nGateway={ROUTER}\nGatewayOnLink=no\nScope=host\n",
            link = lan.link,
            table = lan.table,
        );
        fs::write(&lan.network, network).expect("write the network file");
        if let Some(text) = drop_in {
            let dir = lan.drop_in_dir();
            fs::create_dir_all(&dir).expect("make the drop-in directory");
            fs::write(dir.join(DROP_IN), text).expect("write the drop-in");
        }
        run_ok(NETWORKCTL, &["reload"]);
        ip(&["netns", "add", &lan.ns]);
        ip(&["-n", &lan.ns, "link", "set", "lo", "up"]);
        ip(&[
            "link", "add", &lan.link, "type", "veth", "peer", "name", LAN_LINK, "netns", &lan.ns,
        ]);
        let router = format!("{ROUTER}/{PREFIX}");
        ip(&["-n", &lan.ns, "address", "add", &router, "dev", LAN_LINK]);
        lan.server = Some(Server::start(&lan.ns));
        // The host's end has a carrier, and networkd starts its DHCP client, once this end is up.
        ip(&["-n", &lan.ns, "link", "set", LAN_LINK, "up"]);
        lan
    }

    /// The drop-in directory of the network file, under [`VENDOR_NETWORK`].
    fn drop_in_dir(&self) -> PathBuf {
        let name = self
            .network
            .file_name()
            .expect("the network file has a name");
        let mut dir = name.to_os_string();
        dir.push(".d");
        Path::new(VENDOR_NETWORK).join(dir)
    }

    /// The link's state as networkd keeps it (`ADMIN_STATE=` of its state file), if it has
    /// written one.
    fn admin_state(&self) -> Option<String> {
        let index = fs::read_to_string(format!("/sys/class/net/{}/ifindex", self.link)).ok()?;
        let state = fs::read_to_string(Path::new(LINK_STATES).join(index.trim())).ok()?;
        state
            .lines()
            .find_map(|line| line.strip_prefix("ADMIN_STATE="))
            .map(str::to_owned)
    }

    /// The valid lifetime, in seconds, of the address [`CLIENT`] on the link, if it is there.
    fn client_address(&self) -> Option<u64> {
        let links = ip_json(&["-j", "-4", "address", "show", "dev", &self.link]);
        let client = CLIENT.to_string();
        links
            .iter()
            .filter_map(|link| link["addr_info"].as_array())
            .flatten()
            .find(|a| a["local"] == client.as_str() && a["prefixlen"] == u64::from(PREFIX))
            .map(|a| match &a["valid_life_time"] {
                serde_json::Value::String(s) if s == "forever" => FOREVER,
                other => other.as_u64().expect("a lifetime in seconds"),
            })
    }

    /// Whether the test's table holds the default route through [`ROUTER`] on the link.
    fn has_default_route(&self) -> bool {
        let routes = ip_json(&[
            "-j",
            "-4",
            "route",
            "show",
            "table",
            &self.table,
            "dev",
            &self.link,
        ]);
        let router = ROUTER.to_string();
        routes
            .iter()
            .any(|r| r["dst"] == "default" && r["gateway"] == router.as_str())
    }

    /// What networkd logged about the link, after the journal has stored everything logged so
    /// far.
    fn networkd_log(&self) -> String {
        run_ok(JOURNALCTL, &["--sync"]);
        let interface = format!("INTERFACE={}", self.link);
        run_ok(
            JOURNALCTL,
            &[
                "--no-pager",
                "--output=cat",
                "--unit=systemd-networkd.service",
                interface.as_str(),
            ],
        )
    }

    /// The link's state, addresses and routes, and networkd's log of it, for a failure message.
    fn report(&self) -> String {
        let out = |args: &[&str]| {
            let out = run(IP, args);
            String::from_utf8_lossy(&out.stdout).into_owned()
        };
        format!(
            "networkd's state of {link}: {state:?}\naddresses:\n{addresses}routes of table \
             {table}:\n{routes}networkd's log of the link:\n{log}",
            link = self.link,
            state = self.admin_state(),
            addresses = out(&["-4", "address", "show", "dev", &self.link]),
            table = self.table,
            routes = out(&["-4", "route", "show", "table", &self.table]),
            log = self.networkd_log(),
        )
    }

    /// Waits until `done` holds, looking every [`POLL`], at most [`LOOKS`] times.
    ///
    /// # Panics
    /// `done` never held: the message names `what` and holds [`Lan::report`].
    fn wait(&self, what: &str, mut done: impl FnMut(&Lan) -> bool) {
        for _ in 0..LOOKS {
            if done(self) {
                return;
            }
            std::thread::sleep(POLL);
        }
        panic!("{what}: not reached in {LOOKS} looks\n{}", self.report());
    }

    /// Waits until networkd has put the link in the failed state, after it set the DHCP address
    /// and failed the static route, and checks that this is how it failed.
    fn wait_failed(&self) {
        self.wait("networkd failing the link", |lan| {
            lan.admin_state().as_deref() == Some("failed")
        });
        let log = self.networkd_log();
        assert!(
            log.contains("Could not set route"),
            "the link failed otherwise than on the route:\n{}",
            self.report()
        );
    }
}

impl Drop for Lan {
    fn drop(&mut self) {
        drop(self.server.take());
        // The veth pair, its addresses and its routes go with the namespace.
        let _ = run(IP, &["netns", "delete", self.ns.as_str()]);
        let _ = fs::remove_dir_all(self.drop_in_dir());
        let _ = fs::remove_file(&self.network);
        let _ = run(NETWORKCTL, &["reload"]);
    }
}

/// Catches a shipped drop-in that leaves a link networkd failed to lose its DHCP address when
/// the lease runs out: one networkd does not read as a drop-in of a network file (a section or
/// key it does not know, a value networkd 255 does not take, such as `dynamic`), one that keeps
/// the address only when networkd stops (`dhcp-on-stop`), or one that does not keep it at all.
/// With the drop-in, the failed link's address has an infinite lifetime and the default route
/// through the router is in place.
#[test]
fn a_failed_link_keeps_its_dhcp_address_and_default_route_with_the_shipped_drop_in() {
    let lan = Lan::new("k", Some(&shipped()));
    lan.wait_failed();
    assert_eq!(
        lan.client_address(),
        Some(FOREVER),
        "the failed link's DHCP address is not there with an infinite lifetime\n{}",
        lan.report()
    );
    assert!(
        lan.has_default_route(),
        "the failed link has no default route\n{}",
        lan.report()
    );
}

/// The outage the drop-in is for, on the runner's networkd: without it, a link networkd failed
/// keeps its DHCP address only for what is left of the lease, and when the lease runs out the
/// kernel removes the address, and nothing renews the lease.
/// Catches a rig that cannot tell the drop-in's effect from networkd's own behaviour.
#[test]
fn without_the_drop_in_a_failed_link_loses_its_dhcp_address_when_the_lease_runs_out() {
    let lan = Lan::new("n", None);
    lan.wait_failed();
    let lifetime = lan
        .client_address()
        .unwrap_or_else(|| panic!("the failed link has no DHCP address\n{}", lan.report()));
    assert!(
        lifetime <= u64::from(LEASE_SECS),
        "the DHCP address outlives its lease ({lifetime} seconds)\n{}",
        lan.report()
    );
    assert!(
        lan.has_default_route(),
        "the failed link has no default route before the lease ends\n{}",
        lan.report()
    );
    lan.wait(
        "the kernel removing the address at the end of its lease",
        |lan| lan.client_address().is_none(),
    );
}
