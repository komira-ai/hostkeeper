//! The tests of `keep_dhcp`: the real keeper on a scratch root (no real `/etc`, `/run` or
//! `/usr/lib`), its route looked up by a fake that answers what a test sets or by the real
//! [`IpRoute`] over a recording process port, looked at on a clock a test sets.

use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::SystemTime;

use hostkeeper_link::testing::RecordingLog;
use hostkeeper_observe::{CommandOutput, RunError};
use hostkeeper_testkit::Scratch;

use super::*;

/// The coordinator's address the heartbeats reached (a documentation address).
const ADDR: IpAddr = IpAddr::V4(std::net::Ipv4Addr::new(192, 0, 2, 10));

/// Another address of the coordinator.
const OTHER_ADDR: IpAddr = IpAddr::V4(std::net::Ipv4Addr::new(192, 0, 2, 20));

/// The packaged copy, as the deb installs it: a comment and the one setting.
const SHIPPED: &str =
    "# Installed by hostkeeper's deb and rpm.\n[Network]\nKeepConfiguration=dhcp\n";

/// A route lookup that answers what a test sets, and records what it was asked.
struct FakeRoute {
    answer: Mutex<Result<String, RouteError>>,
    asked: Mutex<Vec<IpAddr>>,
}

impl FakeRoute {
    fn answering(interface: &str) -> FakeRoute {
        FakeRoute {
            answer: Mutex::new(Ok(interface.to_owned())),
            asked: Mutex::new(Vec::new()),
        }
    }

    fn set(&self, answer: Result<String, RouteError>) {
        *self.answer.lock().expect("the answer") = answer;
    }

    fn asked(&self) -> Vec<IpAddr> {
        self.asked.lock().expect("the asked").clone()
    }
}

impl RouteLookup for FakeRoute {
    fn interface(&self, addr: IpAddr) -> Result<String, RouteError> {
        self.asked.lock().expect("the asked").push(addr);
        self.answer.lock().expect("the answer").clone()
    }
}

/// A unix clock a test sets.
#[derive(Default)]
struct Clock(AtomicU64);

impl Clock {
    fn advance(&self, secs: u64) {
        self.0.fetch_add(secs, Ordering::SeqCst);
    }
}

impl UnixClock for Clock {
    fn unix_secs(&self) -> u64 {
        self.0.load(Ordering::SeqCst)
    }
}

fn scratch(name: &str) -> Scratch {
    let exe = std::env::current_exe().expect("the test binary");
    let target = exe.ancestors().nth(3).expect("the target directory");
    Scratch::under(&target.join("tmp"), name).expect("a scratch directory")
}

/// A host in scratch whose route to the coordinator leaves by `interface`: netplan's network
/// file of that interface, the packaged `eno1` copy, and no drop-in of the daemon's.
struct Host {
    _scratch: Scratch,
    paths: KeepDhcpPaths,
    route: Arc<FakeRoute>,
    clock: Arc<Clock>,
    log: Arc<RecordingLog>,
    keeper: KeepDhcp,
}

impl Host {
    fn new(name: &str, interface: &str) -> Host {
        let scratch = scratch(name);
        let paths = KeepDhcpPaths::under(scratch.path());
        let route = Arc::new(FakeRoute::answering(interface));
        let clock = Arc::new(Clock(AtomicU64::new(1_000_000)));
        let log = Arc::new(RecordingLog::default());
        let keeper = KeepDhcp::new(
            paths.clone(),
            route.clone(),
            rustix::process::geteuid().as_raw(),
            clock.clone(),
            log.clone(),
        );
        let host = Host {
            _scratch: scratch,
            paths,
            route,
            clock,
            log,
            keeper,
        };
        host.netplan(interface);
        write(&host.paths.shipped, SHIPPED);
        host
    }

    /// netplan's network file of `interface`.
    fn netplan(&self, interface: &str) {
        write(
            &self.network(interface),
            &format!("[Match]\nName={interface}\n\n[Network]\nDHCP=ipv4\n"),
        );
    }

    fn network(&self, interface: &str) -> PathBuf {
        self.paths
            .generated
            .join(format!("10-netplan-{interface}.network"))
    }

    /// Where the daemon writes the drop-in of `interface`.
    fn drop_in(&self, interface: &str) -> PathBuf {
        self.paths
            .admin
            .join(format!("10-netplan-{interface}.network.d"))
            .join(DROP_IN_NAME)
    }

    fn lines(&self) -> Vec<String> {
        self.log.lines()
    }
}

/// Writes `text` to `path`, making its directories, mode 0644.
fn write(path: &Path, text: &str) {
    fs::create_dir_all(path.parent().expect("a parent")).expect("the directories");
    fs::write(path, text).expect("the file");
    fs::set_permissions(path, fs::Permissions::from_mode(0o644)).expect("the mode");
}

fn modified(path: &Path) -> SystemTime {
    fs::metadata(path)
        .and_then(|meta| meta.modified())
        .expect("the modification time")
}

fn read(path: &Path) -> String {
    fs::read_to_string(path).expect("the file")
}

/// The line a look that left `path` in force for `interface` logs.
fn in_place(interface: &str, path: &Path) -> String {
    format!(
        "keep_dhcp {interface}: the coordinator is reached by {interface}; its keep-DHCP drop-in \
         is {}",
        path.display()
    )
}

/// The drop-in the daemon writes is the packaged copy's setting and nothing else: once its
/// comment lines are left out, `[Network]` and `KeepConfiguration=dhcp`.
#[test]
fn the_drop_in_sets_keep_configuration_dhcp_and_nothing_else() {
    let settings: Vec<&str> = DROP_IN
        .lines()
        .filter(|line| !line.starts_with('#') && !line.trim().is_empty())
        .collect();
    assert_eq!(settings, ["[Network]", "KeepConfiguration=dhcp"]);
    assert!(DROP_IN.ends_with('\n'));
}

/// Catches a drop-in that stays tied to the name `eno1`: a host whose route to the coordinator
/// leaves by `ens3f0np0` gets the drop-in under that interface's netplan file, mode 0644, and the
/// packaged `eno1` copy, which applies to no port of it (netplan has no file for `eno1`), is
/// removed.
#[test]
fn a_port_of_another_name_gets_the_drop_in_and_the_eno1_copy_is_removed() {
    let host = Host::new("keep-dhcp-other-name", "ens3f0np0");
    host.keeper.after_heartbeat(Some(ADDR));

    let drop_in = host.drop_in("ens3f0np0");
    assert_eq!(read(&drop_in), DROP_IN);
    let meta = fs::metadata(&drop_in).expect("the drop-in");
    assert_eq!(meta.mode() & 0o7777, 0o644);
    assert_eq!(meta.uid(), rustix::process::geteuid().as_raw());
    assert!(!host.paths.shipped.exists());
    assert_eq!(host.route.asked(), [ADDR]);
    assert_eq!(
        host.lines(),
        [
            format!("keep_dhcp ens3f0np0: wrote {}", drop_in.display()),
            format!(
                "keep_dhcp ens3f0np0: removed {}",
                host.paths.shipped.display()
            ),
            in_place("ens3f0np0", &drop_in),
        ]
    );
}

/// Catches a daemon that rewrites or duplicates the packaged copy on the port it is for: a host
/// whose route leaves by `eno1` keeps the packaged file, same bytes and same modification time,
/// and gets no file in `/etc/systemd/network`.
#[test]
fn a_host_on_eno1_keeps_the_packaged_copy_unchanged() {
    let host = Host::new("keep-dhcp-eno1", "eno1");
    let before = modified(&host.paths.shipped);
    host.keeper.after_heartbeat(Some(ADDR));

    assert_eq!(read(&host.paths.shipped), SHIPPED);
    assert_eq!(modified(&host.paths.shipped), before);
    assert!(!host.paths.admin.exists());
    assert_eq!(host.lines(), [in_place("eno1", &host.paths.shipped)]);
}

/// Catches a drop-in written again at every look: a second look, due ten minutes later, looks
/// the route up again and changes nothing (the file's modification time and inode stay) and
/// logs nothing.
#[test]
fn a_second_look_changes_nothing() {
    let host = Host::new("keep-dhcp-second", "ens3f0np0");
    host.keeper.after_heartbeat(Some(ADDR));
    let drop_in = host.drop_in("ens3f0np0");
    let (before, inode) = (
        modified(&drop_in),
        fs::metadata(&drop_in).expect("it").ino(),
    );
    let said = host.lines();

    host.clock.advance(RECHECK_SECS);
    host.keeper.after_heartbeat(Some(ADDR));
    assert_eq!(host.route.asked(), [ADDR, ADDR]);
    assert_eq!(modified(&drop_in), before);
    assert_eq!(fs::metadata(&drop_in).expect("it").ino(), inode);
    assert_eq!(host.lines(), said);
}

/// Catches a look at every heartbeat, or one that never comes back: a heartbeat within ten
/// minutes of the last look at the same address looks nothing up; one ten minutes after it, one
/// at another address, and one after the clock went back each look again.
#[test]
fn a_look_is_due_after_ten_minutes_at_another_address_and_after_the_clock_went_back() {
    let host = Host::new("keep-dhcp-due", "ens3f0np0");
    host.keeper.after_heartbeat(Some(ADDR));
    host.clock.advance(RECHECK_SECS - 1);
    host.keeper.after_heartbeat(Some(ADDR));
    assert_eq!(host.route.asked(), [ADDR]);

    host.clock.advance(1);
    host.keeper.after_heartbeat(Some(ADDR));
    assert_eq!(host.route.asked(), [ADDR, ADDR]);

    host.keeper.after_heartbeat(Some(OTHER_ADDR));
    assert_eq!(host.route.asked(), [ADDR, ADDR, OTHER_ADDR]);

    host.clock.0.store(5, Ordering::SeqCst);
    host.keeper.after_heartbeat(Some(OTHER_ADDR));
    assert_eq!(host.route.asked(), [ADDR, ADDR, OTHER_ADDR, OTHER_ADDR]);
}

/// Catches a drop-in written for a guessed port: a route lookup that fails writes nothing,
/// leaves the packaged copy, and says why in the log, with the lookup's own words; it is said
/// once, and the next look that succeeds says where the drop-in is.
#[test]
fn a_route_lookup_that_fails_writes_nothing_and_says_why() {
    let host = Host::new("keep-dhcp-no-route", "ens3f0np0");
    host.route.set(Err(RouteError {
        command: "/usr/sbin/ip route get 192.0.2.10".to_owned(),
        why: "exited 2".to_owned(),
    }));
    host.keeper.after_heartbeat(Some(ADDR));
    host.clock.advance(RECHECK_SECS);
    host.keeper.after_heartbeat(Some(ADDR));

    assert!(!host.paths.admin.exists());
    assert_eq!(read(&host.paths.shipped), SHIPPED);
    let failed = "error: keep_dhcp: nothing written: the route to the coordinator at 192.0.2.10 \
                  was not looked up: /usr/sbin/ip route get 192.0.2.10: exited 2";
    assert_eq!(host.lines(), [failed]);

    host.route.set(Ok("ens3f0np0".to_owned()));
    host.clock.advance(RECHECK_SECS);
    host.keeper.after_heartbeat(Some(ADDR));
    assert_eq!(
        host.lines().last(),
        Some(&in_place("ens3f0np0", &host.drop_in("ens3f0np0")))
    );
}

/// Catches a drop-in for a network file that is not there (a host without netplan, or whose
/// netplan id is not the interface's name): a port with no netplan file gets nothing written,
/// the packaged copy stays, and the log says why.
#[test]
fn a_port_with_no_netplan_file_writes_nothing_and_says_why() {
    let host = Host::new("keep-dhcp-no-netplan", "ens3f0np0");
    host.route.set(Ok("wlp2s0".to_owned()));
    host.keeper.after_heartbeat(Some(ADDR));

    assert!(!host.paths.admin.exists());
    assert_eq!(read(&host.paths.shipped), SHIPPED);
    assert_eq!(
        host.lines(),
        [format!(
            "keep_dhcp: nothing written: the route to the coordinator at 192.0.2.10 leaves by \
             wlp2s0, which has no netplan network file {}",
            host.network("wlp2s0").display()
        )]
    );
}

/// Catches a route looked up for no address: before the coordinator was reached, nothing is
/// looked up or written, and the log says so; the first heartbeat that reached it looks.
#[test]
fn nothing_is_looked_up_before_the_coordinator_was_reached() {
    let host = Host::new("keep-dhcp-unreached", "ens3f0np0");
    host.keeper.after_heartbeat(None);
    assert_eq!(host.route.asked(), Vec::<IpAddr>::new());
    assert!(!host.paths.admin.exists());
    assert_eq!(
        host.lines(),
        [
            "keep_dhcp: nothing written: the coordinator has not been reached yet, so there is \
             no route to look up"
        ]
    );

    host.keeper.after_heartbeat(Some(ADDR));
    assert_eq!(host.route.asked(), [ADDR]);
    assert_eq!(read(&host.drop_in("ens3f0np0")), DROP_IN);
}

/// Catches a drop-in left on a port the coordinator is no longer reached by: when the route
/// moves to another port, that port's drop-in is written and the old one removed; when it moves
/// to `eno1`, whose packaged copy an upgrade put back, the daemon's copies are all removed.
#[test]
fn the_drop_in_follows_the_port() {
    let host = Host::new("keep-dhcp-follows", "ens3f0np0");
    host.keeper.after_heartbeat(Some(ADDR));
    host.netplan("ens4f1");
    host.route.set(Ok("ens4f1".to_owned()));
    host.keeper.after_heartbeat(Some(OTHER_ADDR));

    assert!(!host.drop_in("ens3f0np0").exists());
    assert_eq!(read(&host.drop_in("ens4f1")), DROP_IN);
    assert_eq!(
        host.lines()[3..],
        [
            format!(
                "keep_dhcp ens4f1: wrote {}",
                host.drop_in("ens4f1").display()
            ),
            format!(
                "keep_dhcp ens4f1: removed {}",
                host.drop_in("ens3f0np0").display()
            ),
            in_place("ens4f1", &host.drop_in("ens4f1")),
        ]
    );

    write(&host.paths.shipped, SHIPPED);
    host.netplan("eno1");
    host.route.set(Ok("eno1".to_owned()));
    host.keeper.after_heartbeat(Some(ADDR));
    assert!(!host.drop_in("ens4f1").exists());
    assert_eq!(read(&host.paths.shipped), SHIPPED);
    assert_eq!(
        host.lines()[6..],
        [
            format!(
                "keep_dhcp eno1: removed {}",
                host.drop_in("ens4f1").display()
            ),
            in_place("eno1", &host.paths.shipped),
        ]
    );
}

/// Catches the packaged copy taken from a port it applies to: a host whose coordinator is reached
/// by `ens3f0np0` and that has a second port named `eno1` in netplan gets the drop-in for
/// `ens3f0np0` and keeps the packaged copy, same bytes, for `eno1`.
#[test]
fn a_second_port_named_eno1_keeps_the_packaged_copy() {
    let host = Host::new("keep-dhcp-second-eno1", "ens3f0np0");
    host.netplan("eno1");
    let before = modified(&host.paths.shipped);
    host.keeper.after_heartbeat(Some(ADDR));
    assert_eq!(read(&host.drop_in("ens3f0np0")), DROP_IN);
    assert_eq!(read(&host.paths.shipped), SHIPPED);
    assert_eq!(modified(&host.paths.shipped), before);
    assert_eq!(
        host.lines(),
        [
            format!(
                "keep_dhcp ens3f0np0: wrote {}",
                host.drop_in("ens3f0np0").display()
            ),
            in_place("ens3f0np0", &host.drop_in("ens3f0np0")),
        ]
    );
}

/// Catches a host on `eno1` left without the setting when its packaged copy is gone (a package
/// that does not carry it): the daemon writes its own copy for `eno1` in `/etc/systemd/network`.
#[test]
fn a_host_on_eno1_without_the_packaged_copy_gets_the_daemons() {
    let host = Host::new("keep-dhcp-eno1-unpackaged", "eno1");
    fs::remove_file(&host.paths.shipped).expect("the packaged copy");
    host.keeper.after_heartbeat(Some(ADDR));
    assert_eq!(read(&host.drop_in("eno1")), DROP_IN);
    assert_eq!(
        host.lines(),
        [
            format!("keep_dhcp eno1: wrote {}", host.drop_in("eno1").display()),
            in_place("eno1", &host.drop_in("eno1")),
        ]
    );
}

/// Catches a file name made of whatever the lookup answered: an answer that cannot be an
/// interface's name (empty, longer than the kernel allows, with a `/`, `.` or `..`) writes
/// nothing and says why.
#[test]
fn an_answer_that_is_no_interface_name_writes_nothing() {
    for (at, name) in ["", "sixteen-letters0", "../etc", ".", ".."]
        .into_iter()
        .enumerate()
    {
        let host = Host::new(&format!("keep-dhcp-bad-name-{at}"), "ens3f0np0");
        host.route.set(Ok(name.to_owned()));
        host.keeper.after_heartbeat(Some(ADDR));
        assert!(!host.paths.admin.exists(), "{name:?}");
        assert_eq!(read(&host.paths.shipped), SHIPPED, "{name:?}");
        assert_eq!(
            host.lines(),
            [format!(
                "error: keep_dhcp: nothing written: the route to the coordinator at 192.0.2.10 \
                 names {name:?}, which is not an interface name"
            )]
        );
    }
    let host = Host::new("keep-dhcp-longest-name", "fifteen-letters");
    host.keeper.after_heartbeat(Some(ADDR));
    assert_eq!(read(&host.drop_in("fifteen-letters")), DROP_IN);
}

/// Catches a failure to write taken for a drop-in in place, or one that removes the packaged
/// copy anyway: a directory where the drop-in goes is not replaced, and a drop-in directory that
/// cannot be made is said; the packaged copy stays in both.
#[test]
fn a_drop_in_that_cannot_be_written_leaves_the_packaged_copy() {
    let host = Host::new("keep-dhcp-not-a-file", "ens3f0np0");
    let drop_in = host.drop_in("ens3f0np0");
    fs::create_dir_all(&drop_in).expect("a directory where the drop-in goes");
    host.keeper.after_heartbeat(Some(ADDR));
    assert_eq!(read(&host.paths.shipped), SHIPPED);
    assert_eq!(
        host.lines(),
        [format!(
            "error: keep_dhcp: {} is there but is not a regular file; it is not replaced",
            drop_in.display()
        )]
    );

    let host = Host::new("keep-dhcp-unwritable", "ens3f0np0");
    write(&host.paths.admin, "a file where the directory goes\n");
    host.keeper.after_heartbeat(Some(ADDR));
    assert_eq!(read(&host.paths.shipped), SHIPPED);
    let why = fs::read_dir(&host.paths.admin).expect_err("a file is no directory");
    assert_eq!(
        host.lines(),
        [format!(
            "error: keep_dhcp: {} not written: {why}",
            host.drop_in("ens3f0np0").display()
        )]
    );
}

/// Catches a removal that fails taken for a drop-in in place: a packaged copy that cannot be
/// removed, a stale drop-in that cannot be removed and a directory of drop-ins that cannot be
/// read are each said as an error.
#[test]
fn a_removal_that_fails_is_said() {
    let host = Host::new("keep-dhcp-shipped-stays", "ens3f0np0");
    fs::remove_file(&host.paths.shipped).expect("the packaged copy");
    fs::create_dir_all(host.paths.shipped.join("inside")).expect("a directory in its place");
    host.keeper.after_heartbeat(Some(ADDR));
    assert_eq!(read(&host.drop_in("ens3f0np0")), DROP_IN);
    let why = fs::remove_file(&host.paths.shipped).expect_err("a directory is no file");
    assert_eq!(
        host.lines()[1..],
        [format!(
            "error: keep_dhcp: {} not removed: {why}",
            host.paths.shipped.display()
        )]
    );

    let host = Host::new("keep-dhcp-stale-stays", "ens3f0np0");
    let stale = host.drop_in("ens4f1");
    fs::create_dir_all(stale.join("inside")).expect("a directory in its place");
    host.keeper.after_heartbeat(Some(ADDR));
    let why = fs::remove_file(&stale).expect_err("a directory is no file");
    assert_eq!(
        host.lines()[1..],
        [format!(
            "error: keep_dhcp: {} not removed: {why}",
            stale.display()
        )]
    );

    let host = Host::new("keep-dhcp-admin-unread", "eno1");
    write(&host.paths.admin, "a file where the directory goes\n");
    host.keeper.after_heartbeat(Some(ADDR));
    let why = fs::read_dir(&host.paths.admin).expect_err("a file is no directory");
    assert_eq!(
        host.lines(),
        [format!(
            "error: keep_dhcp: {} not read: {why}",
            host.paths.admin.display()
        )]
    );
}

/// Catches the sweep removing what is not the daemon's: a drop-in of another name in a netplan
/// drop-in directory, and a file named like the drop-in in a directory that is not a netplan
/// file's, stay.
#[test]
fn the_sweep_removes_only_the_daemons_drop_ins() {
    let host = Host::new("keep-dhcp-sweep", "ens3f0np0");
    let operators = host
        .paths
        .admin
        .join("10-netplan-ens4f1.network.d")
        .join("operator.conf");
    let other = host
        .paths
        .admin
        .join("20-wired.network.d")
        .join(DROP_IN_NAME);
    write(&operators, "[Network]\nKeepConfiguration=dhcp\n");
    write(&other, "[Network]\nKeepConfiguration=dhcp\n");
    host.keeper.after_heartbeat(Some(ADDR));
    assert!(operators.exists());
    assert!(other.exists());
}

/// What the recording process port answers `ip` with.
struct IpRunner {
    answer: Result<CommandOutput, RunError>,
    argvs: Mutex<Vec<Vec<String>>>,
}

impl IpRunner {
    fn answering(code: Option<i32>, stdout: &str) -> IpRunner {
        IpRunner {
            answer: Ok(CommandOutput {
                exit_code: code,
                stdout: stdout.as_bytes().to_vec(),
                truncated: false,
            }),
            argvs: Mutex::new(Vec::new()),
        }
    }

    fn argvs(&self) -> Vec<Vec<String>> {
        self.argvs.lock().expect("the argvs").clone()
    }
}

impl CommandRunner for IpRunner {
    fn run(&self, argv: &[String], deadline: Duration) -> Result<CommandOutput, RunError> {
        assert_eq!(deadline, IP_DEADLINE);
        self.argvs.lock().expect("the argvs").push(argv.to_vec());
        self.answer.clone()
    }
}

fn ip_route(runner: &Arc<IpRunner>) -> IpRoute {
    IpRoute::new(PathBuf::from("/usr/sbin/ip"), runner.clone())
}

/// The real lookup reads the interface after `dev` in `ip route get`'s answer, for an IPv4 and
/// an IPv6 address, and runs exactly `ip route get <address>`.
#[test]
fn ip_route_names_the_interface_after_dev() {
    let runner = Arc::new(IpRunner::answering(
        Some(0),
        "192.0.2.10 via 192.0.2.1 dev ens3f0np0 src 192.0.2.5 uid 0 \n    cache \n",
    ));
    assert_eq!(
        ip_route(&runner).interface(ADDR),
        Ok("ens3f0np0".to_owned())
    );
    let v6: IpAddr = "2001:db8::10".parse().expect("an address");
    assert_eq!(ip_route(&runner).interface(v6), Ok("ens3f0np0".to_owned()));
    assert_eq!(
        runner.argvs(),
        [
            ["/usr/sbin/ip", "route", "get", "192.0.2.10"],
            ["/usr/sbin/ip", "route", "get", "2001:db8::10"],
        ]
    );
}

/// Catches an answer read as an interface when it is not one: a lookup that exits non-zero, is
/// ended by a signal, cannot run, or answers with no `dev` (or `dev` last) fails, saying why.
#[test]
fn ip_route_that_names_no_interface_fails_and_says_why() {
    let command = "/usr/sbin/ip route get 192.0.2.10";
    let cases = [
        (IpRunner::answering(Some(2), ""), "exited 2"),
        (IpRunner::answering(None, ""), "was ended by a signal"),
        (
            IpRunner::answering(Some(0), "local 192.0.2.10 table local\n"),
            "its answer names no interface: \"local 192.0.2.10 table local\"",
        ),
        (
            IpRunner::answering(Some(0), "192.0.2.10 dev\n"),
            "its answer names no interface: \"192.0.2.10 dev\"",
        ),
        (
            IpRunner {
                answer: Err(RunError::TimedOut {
                    program: "/usr/sbin/ip".to_owned(),
                }),
                argvs: Mutex::new(Vec::new()),
            },
            "/usr/sbin/ip did not finish within its deadline and was killed",
        ),
    ];
    for (runner, why) in cases {
        let runner = Arc::new(runner);
        assert_eq!(
            ip_route(&runner).interface(ADDR),
            Err(RouteError {
                command: command.to_owned(),
                why: why.to_owned(),
            })
        );
    }
}

/// Catches a daemon that restarts or reloads networkd, or runs netplan, to apply the drop-in: a
/// look that writes the drop-in and removes the packaged copy, over the real lookup, runs one
/// program, `ip route get`, and nothing else.
#[test]
fn a_look_runs_nothing_but_the_route_lookup() {
    let host = Host::new("keep-dhcp-runs", "ens3f0np0");
    let runner = Arc::new(IpRunner::answering(
        Some(0),
        "192.0.2.10 via 192.0.2.1 dev ens3f0np0 src 192.0.2.5 uid 0\n",
    ));
    let keeper = KeepDhcp::new(
        host.paths.clone(),
        Arc::new(ip_route(&runner)),
        rustix::process::geteuid().as_raw(),
        host.clock.clone(),
        host.log.clone(),
    );
    keeper.after_heartbeat(Some(ADDR));
    assert_eq!(read(&host.drop_in("ens3f0np0")), DROP_IN);
    assert!(!host.paths.shipped.exists());
    assert_eq!(
        runner.argvs(),
        [["/usr/sbin/ip", "route", "get", "192.0.2.10"]]
    );
}

/// The host's keeper is a Linux host's under systemd; OpenRC and a Mac have none.
#[test]
fn only_a_linux_host_under_systemd_keeps_the_drop_in() {
    let log: Arc<dyn Log> = Arc::new(RecordingLog::default());
    assert!(at_host(PlatformKind::Linux, log.clone()).is_some());
    assert!(at_host(PlatformKind::Openrc, log.clone()).is_none());
    assert!(at_host(PlatformKind::Macos, log).is_none());
}
