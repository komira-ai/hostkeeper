#![cfg(target_os = "linux")]
//! The parts of the network-install rig (`tests/netinstall/`) that need no root, in the
//! pull-request set: the router's DHCP the end-to-end tests fake ([`netinstall::router::Router`]),
//! a pure function of a packet and the leases given, the reading of a serial console into
//! lines ([`netinstall::events::Lines`]), and the bound of every wait of the rig
//! ([`netinstall::events::Bus`]). The end-to-end tests themselves run as root in
//! net-install.yml only. The rig drives Linux's network namespaces, so this file is Linux's only.

mod e2e;
mod netinstall;
mod support;

use std::collections::BTreeMap;
use std::net::Ipv4Addr;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::time::Duration;

use netinstall::events::{Bus, Event, Lines, Source, clean};
use netinstall::router::{Boot, Router, Segment};

const MAC_A: [u8; 6] = [0x52, 0x54, 0x00, 0x4e, 0x10, 0x01];
const MAC_B: [u8; 6] = [0x52, 0x54, 0x00, 0x4e, 0x10, 0x02];
const ROUTER: Ipv4Addr = Ipv4Addr::new(192, 0, 2, 2);
const PXE: Ipv4Addr = Ipv4Addr::new(192, 0, 2, 3);

fn segment(size: u8) -> Segment {
    Segment {
        router: ROUTER,
        prefix: 24,
        first: Ipv4Addr::new(192, 0, 2, 100),
        size,
    }
}

fn router_mode() -> Option<Boot> {
    Some(Boot {
        server: PXE,
        file: "hostkeeper/boot.efi".to_owned(),
    })
}

/// A client's BOOTREQUEST of message type `kind` from `mac`, its `ciaddr` and its options
/// (code and value) after option 53, as a PXE firmware sends it.
fn request(kind: u8, mac: [u8; 6], ciaddr: Ipv4Addr, options: &[(u8, &[u8])]) -> Vec<u8> {
    let mut out = vec![0u8; 236];
    out[0] = 1;
    out[1] = 1;
    out[2] = 6;
    out[4..8].copy_from_slice(&[0xde, 0xad, 0xbe, 0xef]);
    out[10] = 0x80;
    out[12..16].copy_from_slice(&ciaddr.octets());
    out[28..34].copy_from_slice(&mac);
    out.extend_from_slice(&[99, 130, 83, 99, 53, 1, kind]);
    out.extend_from_slice(&[60, 32]);
    out.extend_from_slice(b"PXEClient:Arch:00007:UNDI:003016");
    out.extend_from_slice(&[93, 2, 0, 7]);
    for (code, value) in options {
        out.push(*code);
        out.push(u8::try_from(value.len()).expect("short"));
        out.extend_from_slice(value);
    }
    out.push(255);
    out
}

fn discover(mac: [u8; 6]) -> Vec<u8> {
    request(1, mac, Ipv4Addr::UNSPECIFIED, &[])
}

/// What a reply says: its fields and its options.
#[derive(Debug, PartialEq, Eq)]
struct Reply {
    op: u8,
    xid: [u8; 4],
    flags: [u8; 2],
    yiaddr: Ipv4Addr,
    siaddr: Ipv4Addr,
    chaddr: [u8; 6],
    file: String,
    options: BTreeMap<u8, Vec<u8>>,
}

fn read(reply: &[u8]) -> Reply {
    let addr = |at: usize| Ipv4Addr::new(reply[at], reply[at + 1], reply[at + 2], reply[at + 3]);
    assert_eq!(reply[236..240], [99, 130, 83, 99], "the magic cookie");
    let mut options = BTreeMap::new();
    let mut at = 240;
    while reply[at] != 255 {
        let len = usize::from(reply[at + 1]);
        options.insert(reply[at], reply[at + 2..at + 2 + len].to_vec());
        at += 2 + len;
    }
    assert_eq!(at, reply.len() - 1, "the end option is last");
    let file = &reply[108..236];
    let end = file.iter().position(|b| *b == 0).unwrap_or(file.len());
    Reply {
        op: reply[0],
        xid: reply[4..8].try_into().expect("four bytes"),
        flags: reply[10..12].try_into().expect("two bytes"),
        yiaddr: addr(16),
        siaddr: addr(20),
        chaddr: reply[28..34].try_into().expect("six bytes"),
        file: String::from_utf8(file[..end].to_vec()).expect("a name"),
        options,
    }
}

/// The options of an offer or an ack of the router: its type, its identifier, the lease, the
/// mask and the router, and in router mode the boot server and file.
fn given(kind: u8, boot: bool) -> BTreeMap<u8, Vec<u8>> {
    let mut options = BTreeMap::from([
        (53, vec![kind]),
        (54, ROUTER.octets().to_vec()),
        (51, 86_400u32.to_be_bytes().to_vec()),
        (1, vec![255, 255, 255, 0]),
        (3, ROUTER.octets().to_vec()),
    ]);
    if boot {
        options.insert(66, b"192.0.2.3".to_vec());
        options.insert(67, b"hostkeeper/boot.efi".to_vec());
    }
    options
}

/// Catches a fake router whose offer names a boot file in proxy mode (the firmware might prefer
/// it to the proxy offer), one that names none or another server in router mode, an offer that
/// does not echo the client's transaction, flags and hardware address, and a pool that gives a
/// client a new address at each DISCOVER.
#[test]
fn the_router_offers_the_pool_in_order_and_names_the_boot_file_only_in_router_mode() {
    let mut proxy = Router::new(segment(50), None);
    let answer = proxy.answer(&discover(MAC_A));
    assert_eq!(
        answer.line,
        "DHCPDISCOVER from 52:54:00:4e:10:01: offer 192.0.2.100, no boot file"
    );
    assert_eq!(
        read(&answer.reply.expect("an offer")),
        Reply {
            op: 2,
            xid: [0xde, 0xad, 0xbe, 0xef],
            flags: [0x80, 0],
            yiaddr: Ipv4Addr::new(192, 0, 2, 100),
            siaddr: Ipv4Addr::UNSPECIFIED,
            chaddr: MAC_A,
            file: String::new(),
            options: given(2, false),
        }
    );
    let second = proxy.answer(&discover(MAC_B));
    assert_eq!(
        second.line,
        "DHCPDISCOVER from 52:54:00:4e:10:02: offer 192.0.2.101, no boot file"
    );
    let again = proxy.answer(&discover(MAC_A));
    assert_eq!(
        again.line, "DHCPDISCOVER from 52:54:00:4e:10:01: offer 192.0.2.100, no boot file",
        "the same MAC keeps its address"
    );

    let mut router = Router::new(segment(50), router_mode());
    let answer = router.answer(&discover(MAC_A));
    assert_eq!(
        answer.line,
        "DHCPDISCOVER from 52:54:00:4e:10:01: offer 192.0.2.100, boot file hostkeeper/boot.efi on \
         192.0.2.3"
    );
    let reply = read(&answer.reply.expect("an offer"));
    assert_eq!(
        (reply.siaddr, reply.file.as_str(), reply.options),
        (PXE, "hostkeeper/boot.efi", given(2, true))
    );
}

/// Catches a router that acks a REQUEST for another address or for another server, that cannot
/// ack the INIT-REBOOT or renewing REQUEST of a client it has not seen (a router started again
/// between two steps of a test), or whose NAK gives an address or a boot file.
#[test]
fn the_router_acks_its_own_address_and_naks_or_ignores_any_other() {
    let lease = Ipv4Addr::new(192, 0, 2, 100).octets();
    let other = Ipv4Addr::new(192, 0, 2, 7).octets();
    let ours = ROUTER.octets();
    let theirs = Ipv4Addr::new(192, 0, 2, 9).octets();
    let mut router = Router::new(segment(50), router_mode());

    // Selecting: the server identifier is the router's, the address the one offered.
    router.answer(&discover(MAC_A));
    let selecting = request(
        3,
        MAC_A,
        Ipv4Addr::UNSPECIFIED,
        &[(54, &ours), (50, &lease)],
    );
    let answer = router.answer(&selecting);
    assert_eq!(
        answer.line,
        "DHCPREQUEST from 52:54:00:4e:10:01: ack 192.0.2.100, boot file hostkeeper/boot.efi on \
         192.0.2.3"
    );
    let reply = read(&answer.reply.expect("an ack"));
    assert_eq!(
        (reply.yiaddr, reply.siaddr, reply.options),
        (Ipv4Addr::new(192, 0, 2, 100), PXE, given(5, true))
    );

    // For another server: no answer at all.
    let elsewhere = request(
        3,
        MAC_A,
        Ipv4Addr::UNSPECIFIED,
        &[(54, &theirs), (50, &lease)],
    );
    let answer = router.answer(&elsewhere);
    assert_eq!(
        answer.line,
        "DHCPREQUEST from 52:54:00:4e:10:01: not answered: it is for the server 192.0.2.9"
    );
    assert_eq!(answer.reply, None);

    // Another address: a NAK, which gives nothing.
    let wrong = request(3, MAC_A, Ipv4Addr::UNSPECIFIED, &[(50, &other)]);
    let answer = router.answer(&wrong);
    assert_eq!(
        answer.line,
        "DHCPREQUEST from 52:54:00:4e:10:01: nak: it asks for 192.0.2.7, and its address is \
         192.0.2.100"
    );
    let reply = read(&answer.reply.expect("a nak"));
    assert_eq!(
        (
            reply.yiaddr,
            reply.siaddr,
            reply.file.as_str(),
            reply.options
        ),
        (
            Ipv4Addr::UNSPECIFIED,
            Ipv4Addr::UNSPECIFIED,
            "",
            BTreeMap::from([(53, vec![6]), (54, ours.to_vec())])
        )
    );
    // Neither an address nor a ciaddr: a NAK.
    let nothing = request(3, MAC_A, Ipv4Addr::UNSPECIFIED, &[]);
    assert_eq!(
        router.answer(&nothing).line,
        "DHCPREQUEST from 52:54:00:4e:10:01: nak: it names no address"
    );

    // A router that never saw the client: INIT-REBOOT (option 50, no server identifier) and
    // renewing (ciaddr, neither option) of the address it would give are acked.
    let mut fresh = Router::new(segment(50), None);
    let reboot = request(3, MAC_A, Ipv4Addr::UNSPECIFIED, &[(50, &lease)]);
    assert_eq!(
        fresh.answer(&reboot).line,
        "DHCPREQUEST from 52:54:00:4e:10:01: ack 192.0.2.100, no boot file"
    );
    let mut fresh = Router::new(segment(50), None);
    let renew = request(3, MAC_A, Ipv4Addr::new(192, 0, 2, 100), &[]);
    let answer = fresh.answer(&renew);
    assert_eq!(
        answer.line,
        "DHCPREQUEST from 52:54:00:4e:10:01: ack 192.0.2.100, no boot file"
    );
    assert_eq!(
        read(&answer.reply.expect("an ack")).options,
        given(5, false)
    );
}

/// Catches a router that answers what is not a client's request, or gives out more addresses
/// than its pool has.
#[test]
fn the_router_answers_nothing_but_a_clients_discover_or_request_within_its_pool() {
    let mut router = Router::new(segment(1), None);
    router.answer(&discover(MAC_A));
    let full = router.answer(&discover(MAC_B));
    assert_eq!(
        (full.line.as_str(), full.reply),
        (
            "DHCPDISCOVER from 52:54:00:4e:10:02: not answered: the pool of 1 addresses is used up",
            None
        )
    );
    let lease = Ipv4Addr::new(192, 0, 2, 101).octets();
    let full = router.answer(&request(3, MAC_B, Ipv4Addr::UNSPECIFIED, &[(50, &lease)]));
    assert_eq!(
        full.line,
        "DHCPREQUEST from 52:54:00:4e:10:02: nak: the pool of 1 addresses is used up"
    );
    let release = router.answer(&request(7, MAC_A, Ipv4Addr::UNSPECIFIED, &[]));
    assert_eq!(
        (release.line.as_str(), release.reply),
        (
            "DHCP message type 7 from 52:54:00:4e:10:01: not answered",
            None
        )
    );
    let mut reply = discover(MAC_A);
    reply[0] = 2;
    let ours = router.answer(&reply);
    assert_eq!(
        (ours.line.as_str(), ours.reply),
        ("not answered: a BOOTREPLY", None)
    );
    let short = router.answer(&[1, 1, 6]);
    assert_eq!(
        (short.line.as_str(), short.reply),
        (
            "not answered: the packet is truncated: 3 bytes, fewer than the 240 of the header \
             and the magic cookie",
            None
        )
    );
}

/// Catches a console reader that keeps a serial line's carriage return or the terminal
/// sequences a getty draws with (so the key hash line never equals its text), that loses a
/// line split across two reads, or that never yields the login prompt, which has no line end.
#[test]
fn a_serial_console_reads_as_clean_lines_and_its_login_prompt_as_one() {
    let mut lines = Lines::default();
    assert_eq!(
        lines.push(b"\x1b[2J\x1b[Hhostkeeper enrollment: pending"),
        Vec::<String>::new()
    );
    assert_eq!(
        lines.push(b" approval\r\n  key sha256:  ab\x1b[0m12\r\n\r\nnet-1 log"),
        vec![
            "hostkeeper enrollment: pending approval".to_owned(),
            "key sha256:  ab12".to_owned(),
            String::new(),
        ]
    );
    assert_eq!(lines.push(b"in: "), vec!["net-1 login:".to_owned()]);
    assert_eq!(
        clean(b"\x1b(B>>Start PXE over IPv4.\x07\r"),
        ">>Start PXE over IPv4."
    );
    assert_eq!(clean(b"\x1b"), "");
}

/// The text a wait panicked with, or `None` when it gave a value.
fn failure<T>(wait: impl FnOnce() -> T) -> Option<String> {
    match catch_unwind(AssertUnwindSafe(wait)) {
        Ok(_) => None,
        Err(panic) => Some(
            panic
                .downcast_ref::<String>()
                .cloned()
                .or_else(|| panic.downcast_ref::<&str>().map(|s| (*s).to_owned()))
                .unwrap_or_default(),
        ),
    }
}

/// A bus whose waits look three times, with no pause between two looks.
fn three_looks() -> Bus {
    Bus::bounded(3, Duration::ZERO)
}

/// Catches a wait on the operator API that asks for ever (the network-install test that waited
/// for a pending request the record had already approved, until the job's bound cancelled it),
/// one that asks a time more or fewer than its bound, and a failure that does not name the step
/// and the last answer.
#[test]
fn an_answer_that_never_comes_fails_its_wait_with_the_last_answer_after_its_looks() {
    let mut bus = three_looks();
    let mut asked = 0;
    let failed = failure(|| {
        bus.until(
            "a pending request matched to the record",
            || -> Result<(), String> {
                asked += 1;
                Err(format!("no request, answer {asked}"))
            },
        )
    });
    assert_eq!(
        failed.as_deref(),
        Some(
            "a pending request matched to the record: not reached in 3 looks; the last answer \
             was: no request, answer 3"
        )
    );
    assert_eq!(asked, 3);
}

/// Catches a bound that spends its last look without asking: an answer that comes on the last
/// look is the wait's value.
#[test]
fn an_answer_on_the_last_look_ends_its_wait() {
    let mut bus = three_looks();
    let mut asked = 0;
    let got = bus.until("the third answer", || {
        asked += 1;
        if asked == 3 {
            Ok(asked)
        } else {
            Err(format!("answer {asked}"))
        }
    });
    assert_eq!(got, 3);
}

/// Catches a wait whose program ended that waits on until its bound, instead of failing at once
/// with why.
#[test]
fn an_ended_program_fails_a_wait_on_the_api_at_once() {
    let mut bus = three_looks();
    bus.sender()
        .send(Event::Ended(Source::Guest, "the guest ended".to_owned()))
        .expect("the bus receives");
    let mut asked = 0;
    let failed = failure(|| {
        bus.until("the first heartbeat", || -> Result<(), String> {
            asked += 1;
            Err("no heartbeat".to_owned())
        })
    });
    assert_eq!(
        failed.as_deref(),
        Some(
            "the first heartbeat: not reached, because the guest ended; the last answer was: no \
             heartbeat"
        )
    );
    assert_eq!(asked, 1);
}

/// Catches a wait on a line that blocks for ever when no line comes (the network-install test
/// whose guest stalled after its seed's fetch), and a failure that does not show the last
/// lines of the source the wait was on, alone and after the wait's mark.
#[test]
fn a_line_that_never_comes_fails_its_wait_with_the_last_lines_of_its_source() {
    let mut bus = three_looks();
    let sender = bus.sender();
    let line = |source, text: &str| {
        sender
            .send(Event::Line(source, text.to_owned()))
            .expect("the bus receives");
    };
    line(Source::Guest, "before the mark");
    let from = bus.mark();
    line(Source::Guest, "Ubuntu 26.04.1 LTS net-1 ttyS0");
    line(Source::Pxe, "pxe serve: 1 a line of another source");
    for n in 0..25 {
        line(Source::Guest, &format!("line {n}"));
    }
    let failed = failure(|| {
        bus.wait(
            from,
            Source::Guest,
            "the installed system's login prompt",
            |l| l.ends_with("net-1 login:"),
        )
    });
    let last: Vec<String> = (5..25).map(|n| format!("line {n}")).collect();
    assert_eq!(
        failed,
        Some(format!(
            "the installed system's login prompt: not reached in 3 looks; the last lines of the \
             guest's console were: {last:?}"
        ))
    );

    // Fewer lines than the failure shows: all of them, from the mark on.
    let mut bus = three_looks();
    let from = bus.mark();
    bus.sender()
        .send(Event::Line(Source::Guest, "one".to_owned()))
        .expect("the bus receives");
    let failed = failure(|| bus.wait(from, Source::Guest, "two", |l| l == "two"));
    assert_eq!(
        failed.as_deref(),
        Some("two: not reached in 3 looks; the last lines of the guest's console were: [\"one\"]")
    );
}

/// Catches a wait that misses a line that came before it started, or that takes a line of
/// another source or one before its mark.
#[test]
fn a_wait_finds_its_line_of_its_source_after_its_mark() {
    let mut bus = three_looks();
    let sender = bus.sender();
    let send = |source, text: &str| {
        sender
            .send(Event::Line(source, text.to_owned()))
            .expect("the bus receives");
    };
    send(Source::Guest, "net-1 login:");
    let from = bus.mark();
    send(Source::Pxe, "net-1 login:");
    send(Source::Guest, "Ubuntu");
    send(Source::Guest, "net-1 login:");
    let (at, line) = bus.wait(from, Source::Guest, "the login prompt", |l| {
        l.ends_with("login:")
    });
    assert_eq!(line, "net-1 login:");
    assert_eq!(at, bus.mark());
}

/// Catches a wait on a line that waits until its bound when a program it needs has ended.
#[test]
fn an_ended_program_fails_a_wait_on_a_line_at_once() {
    let mut bus = three_looks();
    let from = bus.mark();
    bus.sender()
        .send(Event::Ended(Source::Pxe, "pxe serve ended".to_owned()))
        .expect("the bus receives");
    let failed = failure(|| bus.wait(from, Source::Pxe, "pxe's start", |_| true));
    assert_eq!(
        failed.as_deref(),
        Some("pxe's start: not reached, because pxe serve ended")
    );
}
