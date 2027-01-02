# =============================================================================
# test_start.mojo -- the start of `serve`: what it refuses before it opens the database, and a coordinator started over a real PostgreSQL.
# =============================================================================
#
# Ports of the start tests of crates/hostkeeper-coordinator (config_tests.rs `build_on` refusals, the start line of config_bound.rs, the stop of config_stop_tests.rs, the
# server certificate names of enrollment/setup_tests.rs). The refusals are read with no database and no file (their paths do not exist: the checks come first, as in the Rust).
# The started coordinator binds loopback port 0, serves over a PostgreSQL of hostkeeper_testdb, writes its start line to a buffer, and stops when the test requests it; its
# drain delay is counted on a manual clock the test advances, so no assertion reads time. A wait is a bounded count of looks, each a short sleep.
#
# Differences from the Rust, stated:
#   * The Rust tests give `start_on` a fake network; these bind real loopback sockets, as the program does.
#   * The started coordinator is asked `GET /healthz` and `GET /readyz` on its health listener over plain HTTP, the only listener that needs no certificate.
# =============================================================================

from std.memory import ArcPointer
from std.os.path import exists
from std.testing import assert_equal, assert_false, assert_true
from std.time import sleep

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.reactor import BACKEND_EPOLL, Reactor
from async_rt.runtime.named_thread import NamedThread, ThreadBody
from async_rt.runtime.runtime import PerCoreAsyncRuntime
from clock import now_unix_ms
from crypto.cert import x509_parse_certificate, x509_subject_alt_names
from encoding import pem_decode
from host_probe.service_workers import service_worker_count
from http_client.client import HttpClient, build_get_request
from http_client.header_map import HeaderMap
from http_client.url import Url
from http_core.transport.kernel_tcp import KernelTcpConnector
from sync import SpinMutex

from hostkeeper_coordinator_fleet.clock import Time
from hostkeeper_coordinator_groups.testing_ci import allow_list_text
from hostkeeper_coordinator_ssh.ssh_testing import scratch, write_file
from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.migrate import apply, checked, shipped
from hostkeeper_coordinator_store.session import Dial, MigrateSession, StatementCount
from hostkeeper_testdb import PASSWORD, TestServer, USER
from hostkeeper_testkit.tls_pki import TestPki

from hostkeeper_coordinator.flags import ServeFlags, serve_flags
from hostkeeper_coordinator.start import StartIo, build, run as serve_run
from hostkeeper_coordinator.start_error import StartError
from hostkeeper_coordinator.ticks import Stop

comptime _LOOKS = 12000
"""The most looks a wait makes, each after a sleep of `_LOOK_SECS`."""
comptime _LOOK_SECS = 0.01
comptime _Runtime = PerCoreAsyncRuntime[NoopSink]


# ---- the refusals that need no database --------------------------------------------------------------------------------------------------


def _args(extra: List[String], private: String = "127.0.0.1:0") -> List[String]:
    """The flags of `serve` that parse with paths that do not exist, then `extra`: nothing is read before the refusals under test."""
    var args = List[String]()
    args.append("--heartbeat-listen")
    args.append("127.0.0.1:0")
    args.append("--private-listen")
    args.append(private)
    args.append("--tls-cert")
    args.append("/absent/cert.pem")
    args.append("--tls-key")
    args.append("/absent/key.pem")
    args.append("--client-ca")
    args.append("/absent/ca.pem")
    args.append("--oidc-config")
    args.append("/absent/oidc.toml")
    args.append("--database-dsn-file")
    args.append("/absent/dsn")
    args.append("--halt-marker-file")
    args.append("/absent/halt")
    for i in range(len(extra)):
        args.append(extra[i])
    return args^


def _refusal(extra: List[String], private: String = "127.0.0.1:0") raises -> String:
    """What `build` refuses the flags `_args(extra, private)` with; fails when it does not refuse."""
    var flags = serve_flags(_args(extra, private))
    var io = StartIo.test(Time.manual(1_900_000_000), Stop())
    try:
        _ = build(flags, io)
    except e:
        return String(e)
    assert_true(False, "build did not refuse the flags")
    return String()


def test_a_rollout_file_is_refused_with_where_its_work_went() raises:
    """Proves: `--rollout-file` stops the start with the Rust text, before any file is read (the paths of the other flags do not exist)."""
    var said = _refusal(["--rollout-file", "/absent/rollout", "--operator-token-file", "/absent/token"])
    assert_equal(
        said,
        String(
            "--rollout-file is not read by serve: start serve without it and place hosts with the operator API: HostGroups.Put each group,"
            " HostGroups.Move each host, Services.SetRepository and Services.SetMinVersion where needed, Releases.SetDesired per group"
            " (docs/operations/hostgroups.md)"
        ),
    )


def test_a_wildcard_private_listener_is_refused_unless_it_is_allowed() raises:
    """Proves: `--private-listen 0.0.0.0:0` without `--private-listen-wildcard` is refused with the Rust text, before the quiet floor, the tokens or any file."""
    var said = _refusal(["--operator-token-file", "/absent/token"], "0.0.0.0:0")
    assert_equal(
        said,
        String(
            "--private-listen: 0.0.0.0:0 is a wildcard address; the private listener takes CI's calls and the operator's, so name the address of one interface, or give"
            " --private-listen-wildcard in a network namespace whose interfaces are loopback and one private network"
        ),
    )


def test_both_token_flags_are_refused() raises:
    """Proves: `--tokens-file` with `--operator-token-file` is refused with the Rust text, before either file is read."""
    var said = _refusal(["--tokens-file", "/absent/tokens", "--operator-token-file", "/absent/token"])
    assert_equal(
        said, String("--tokens-file and --operator-token-file are both given: name the operator's tokens one way")
    )


def test_no_token_flag_is_refused() raises:
    """Proves: with none of `--tokens-file`, `--operator-token-file` and `--initial-admin-file` the start is refused with the Rust text."""
    var said = _refusal(List[String]())
    assert_equal(said, String("one of --tokens-file, --operator-token-file and --initial-admin-file is required"))


def test_a_quiet_period_under_the_floor_is_refused() raises:
    """Proves: `--quiet-secs 29` is refused with the Rust text naming the floor of 30, before the tokens are looked at."""
    var said = _refusal(["--quiet-secs", "29"])
    assert_equal(
        said,
        String(
            "--quiet-secs: 29 is below 30, two heartbeat intervals: a restarted coordinator would order before it has heard the fleet"
        ),
    )


# ---- a coordinator started over a database -----------------------------------------------------------------------------------------------


def _dsn(server: TestServer, db: String) raises -> Dsn:
    return Dsn.parse(_dsn_text(server, db))


def _dsn_text(server: TestServer, db: String) -> String:
    return String(
        "host=127.0.0.1 port=",
        Int(server.port),
        " user=",
        USER,
        " password=",
        PASSWORD,
        " dbname=",
        db,
        " sslmode=disable application_name=",
        db,
    )


def _template(server: TestServer) raises:
    """The database `tpl` with every migration applied, which each test's database copies."""
    server.create_database("tpl")
    var session = Dial.of(_dsn(server, "tpl"), TIMEOUTS).connect(StatementCount(), False)
    var runner = MigrateSession(session^)
    _ = apply(runner, checked(shipped()))


def _copy(server: TestServer, db: String) raises:
    """A database `db` of its own, a copy of the template, whose search path is the store's schema."""
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')


struct _Result(Movable):
    var mutex: SpinMutex
    var done: Bool
    var code: Int
    var why: String

    def __init__(out self):
        self.mutex = SpinMutex()
        self.done = False
        self.code = -1
        self.why = String()


struct _Served(ThreadBody):
    """The start on a thread of its own: `build`, then `run`, the outcome left in a cell the test reads."""

    var flags: ServeFlags
    var io: StartIo
    var result: ArcPointer[_Result]

    def __init__(out self, var flags: ServeFlags, var io: StartIo, result: ArcPointer[_Result]):
        self.flags = flags^
        self.io = io^
        self.result = result.copy()

    def run(mut self) raises:
        var code = -1
        var why = String()
        try:
            var parts = build(self.flags, self.io)
            code = serve_run(parts^, self.io)
        except e:
            why = String(e)
        self.result[].mutex.lock()
        self.result[].code = code
        self.result[].why = why^
        self.result[].done = True
        self.result[].mutex.unlock()


struct Started(Movable):
    """A coordinator running on a thread, and what the test reads of it."""

    var io: StartIo
    var time: Time
    var stop: Stop
    var result: ArcPointer[_Result]
    var thread: NamedThread[_Served]

    def __init__(
        out self, var io: StartIo, var time: Time, var stop: Stop, result: ArcPointer[_Result], var thread: NamedThread[_Served]
    ):
        self.io = io^
        self.time = time^
        self.stop = stop^
        self.result = result.copy()
        self.thread = thread^

    def finished(self) -> Bool:
        self.result[].mutex.lock()
        var done = self.result[].done
        self.result[].mutex.unlock()
        return done

    def why(self) -> String:
        self.result[].mutex.lock()
        var why = self.result[].why.copy()
        self.result[].mutex.unlock()
        return why^

    def code(self) -> Int:
        self.result[].mutex.lock()
        var code = self.result[].code
        self.result[].mutex.unlock()
        return code


def _start(var flags: ServeFlags) raises -> Started:
    """Starts `flags` on a thread, on a manual clock and a stop of the test's."""
    var time = Time.manual(UInt64(max(now_unix_ms(), 0)) // 1000)
    var stop = Stop()
    var io = StartIo.test(time.copy(), stop.copy())
    var result = ArcPointer[_Result](_Result())
    var thread = NamedThread[_Served]("test-serve", _Served(flags^, io.copy(), result))
    return Started(io^, time^, stop^, result, thread^)


def _line_of(mut started: Started) raises -> String:
    """The start line, waited for by a bounded count of looks; fails with the start's own refusal when it stopped first."""
    for _ in range(_LOOKS):
        var lines = started.io.lines()
        if len(lines) > 0:
            return lines[0].copy()
        if started.finished():
            assert_true(False, "the start ended before its line: " + started.why())
        sleep(_LOOK_SECS)
    assert_true(False, "no start line")
    return String()


def _value(line: String, key: String) -> String:
    """The value of the word `key=` of the start line."""
    var words = line.split(" ")
    for i in range(len(words)):
        var word = String(words[i])
        if word.startswith(key + "="):
            return String(word[byte=key.byte_length() + 1 :])
    return String()


def _get(port: Int, path: String) raises -> Tuple[Int, String]:
    """`GET path` on 127.0.0.1:port over plain HTTP: the status and the body."""
    var reactor = Reactor[NoopSink](NoopSink(_placeholder=UInt8(0)), BACKEND_EPOLL)
    var client = HttpClient[KernelTcpConnector].with_defaults(KernelTcpConnector.new())
    var req = build_get_request(Url.parse("http://127.0.0.1:" + String(port) + path), HeaderMap())
    var resp = client.send_buffered[_Runtime](req^, reactor)
    var body = String()
    var bytes = resp.body.take_bytes()
    for i in range(len(bytes)):
        body += chr(Int(bytes[i]))
    return (Int(resp.status), body^)


def _port_of(address: String) raises -> Int:
    """The port of `192.0.2.4:5`."""
    var at = address.rfind(":").value()
    return Int(String(address[byte=at + 1 :]))


def _answers(mut started: Started, port: Int, path: String, status: Int, body: String) raises -> Bool:
    """Whether `path` answers `status` and `body` within a bounded count of looks."""
    for _ in range(_LOOKS):
        try:
            var got = _get(port, path)
            if got[0] == status and got[1] == body:
                return True
        except:
            pass
        if started.finished():
            return False
        sleep(_LOOK_SECS)
    return False


struct _Files(Movable):
    var dir: String
    var args: List[String]

    def __init__(out self, var dir: String, var args: List[String]):
        self.dir = dir^
        self.args = args^


def _files(server: TestServer, name: String, drain_delay: String, extra: List[String]) raises -> _Files:
    """The files a start needs, in a scratch directory of its own, and the flags that name them, then `extra`."""
    var dir = scratch(name)
    _copy(server, name)
    var pki = TestPki()
    var identity = pki.server_identity(["localhost"])
    write_file(dir + "/cert.pem", identity.cert_pem, 0o644)
    write_file(dir + "/key.pem", identity.key_pem, 0o600)
    var client_ca = pki.write_ca(dir, "client-ca.pem")
    write_file(dir + "/dsn", _dsn_text(server, name) + "\n", 0o600)
    write_file(dir + "/oidc.toml", allow_list_text(), 0o644)
    write_file(dir + "/token", String("operator-token-0123456789abcdefghijklmnopqrstuvwxyz\n"), 0o600)
    var args = List[String]()
    args.append("--heartbeat-listen")
    args.append("127.0.0.1:0")
    args.append("--private-listen")
    args.append("127.0.0.1:0")
    args.append("--tls-cert")
    args.append(dir + "/cert.pem")
    args.append("--tls-key")
    args.append(dir + "/key.pem")
    args.append("--client-ca")
    args.append(client_ca)
    args.append("--oidc-config")
    args.append(dir + "/oidc.toml")
    args.append("--database-dsn-file")
    args.append(dir + "/dsn")
    args.append("--halt-marker-file")
    args.append(dir + "/halt")
    args.append("--operator-token-file")
    args.append(dir + "/token")
    args.append("--drain-delay-secs")
    args.append(drain_delay)
    args.append("--tls-reload-secs")
    args.append("3600")
    args.append("--instance-beat-secs")
    args.append("3600")
    args.append("--job-tick-secs")
    args.append("3600")
    for i in range(len(extra)):
        args.append(extra[i])
    return _Files(dir^, args^)


def test_a_started_coordinator_prints_its_line_answers_its_probes_and_drains(server: TestServer) raises:
    """Proves: with `--database-pool 3` and a health listener the line is `hostkeeper-coordinator 0.1.0 heartbeat=<a> control=<a> health=<a> workers=<w>
    accept=3 streams=8 store=3 instance=1 jobs=1 file=1` (`<w>` the worker count the process has); `GET /healthz` answers 200 `ok` and `GET /readyz` 200 `ok` once
    it serves; after the stop is requested `/readyz` answers 503 `draining` for the drain delay, and once the manual clock passes `--drain-delay-secs` the start returns 0.
    Catches: a start line that names no health listener or a lane size that is no flag's, a health answer that does not follow the stop, and a drain that ends before its delay."""
    var files = _files(server, "start-line", "5", ["--health-listen", "127.0.0.1:0", "--database-pool", "3"])
    var started = _start(serve_flags(files.args))
    var line = _line_of(started)
    var workers = service_worker_count()
    var heartbeat = _value(line, "heartbeat")
    var control = _value(line, "control")
    var health = _value(line, "health")
    assert_true(heartbeat.startswith("127.0.0.1:"))
    assert_true(control.startswith("127.0.0.1:"))
    assert_true(health.startswith("127.0.0.1:"))
    assert_equal(
        line,
        String(
            "hostkeeper-coordinator 0.1.0 heartbeat=", heartbeat, " control=", control, " health=", health, " workers=", workers,
            " accept=3 streams=8 store=3 instance=1 jobs=1 file=1",
        ),
    )
    var port = _port_of(health)
    assert_true(_answers(started, port, "/healthz", 200, "ok"))
    assert_true(_answers(started, port, "/readyz", 200, "ok"))
    started.stop.request()
    assert_true(_answers(started, port, "/readyz", 503, "draining"))
    assert_false(started.finished())
    started.time.advance_secs(6)
    _ = started.thread.join()
    assert_true(started.finished())
    assert_equal(started.why(), String())
    assert_equal(started.code(), 0)


def _first_certificate_names(path: String) raises -> Tuple[List[String], List[List[UInt8]]]:
    """The DNS names and the IP addresses (their bytes) of the first certificate of the PEM file `path`."""
    var bytes: List[UInt8]
    with open(path, "r") as f:
        bytes = f.read_bytes()
    var der = pem_decode(Span(bytes), "CERTIFICATE")
    var certificate = x509_parse_certificate(Span(der))
    var names = x509_subject_alt_names(certificate)
    var dns = List[String]()
    var ips = List[List[UInt8]]()
    if names:
        for i in range(len(names.value().dns_names)):
            dns.append(names.value().dns_names[i])
        for i in range(len(names.value().ip_addresses)):
            ips.append(names.value().ip_addresses[i].copy())
    return (dns^, ips^)


def test_the_server_certificate_names_the_lan_address_and_the_server_name(server: TestServer) raises:
    """Proves: with `--ca-key-file --ca-init --server-cert-file --server-name localhost --lan-listen 0.0.0.0:0 --lan-listen-wildcard --lan-address 192.0.2.7` the start
    makes the CA (key and certificate files), the server certificate file, whose first certificate names the IP address 192.0.2.7 and the DNS name `localhost`, and the
    file of client CAs beside it; the line names the LAN listener; the stop ends the start with 0.
    Catches: a server certificate that names the wildcard the LAN listener is bound to instead of the address daemons dial, or one that leaves out `--server-name`."""
    var dir = scratch("start-lan")
    var extra = List[String]()
    extra.append("--ca-key-file")
    extra.append(dir + "/ca.key")
    extra.append("--ca-init")
    extra.append("--server-cert-file")
    extra.append(dir + "/server.pem")
    extra.append("--server-name")
    extra.append("localhost")
    extra.append("--lan-listen")
    extra.append("0.0.0.0:0")
    extra.append("--lan-listen-wildcard")
    extra.append("--lan-address")
    extra.append("192.0.2.7")
    var files = _files(server, "start-lan", "0", extra)
    var started = _start(serve_flags(files.args))
    var line = _line_of(started)
    assert_true(_value(line, "lan").startswith("0.0.0.0:"))
    var names = _first_certificate_names(dir + "/server.pem")
    assert_equal(len(names[0]), 1)
    assert_equal(names[0][0], String("localhost"))
    assert_equal(len(names[1]), 1)
    var want = List[UInt8]()
    want.append(192)
    want.append(0)
    want.append(2)
    want.append(7)
    assert_true(names[1][0] == want)
    assert_true(exists(dir + "/ca.key"))
    assert_true(exists(dir + "/ca.key.cert"))
    assert_true(exists(dir + "/server.pem.clients.pem"))
    started.stop.request()
    _ = started.thread.join()
    assert_equal(started.why(), String())
    assert_equal(started.code(), 0)


def main() raises:
    test_a_rollout_file_is_refused_with_where_its_work_went()
    test_a_wildcard_private_listener_is_refused_unless_it_is_allowed()
    test_both_token_flags_are_refused()
    test_no_token_flag_is_refused()
    test_a_quiet_period_under_the_floor_is_refused()
    var server = TestServer.start()
    _template(server)
    test_a_started_coordinator_prints_its_line_answers_its_probes_and_drains(server)
    test_the_server_certificate_names_the_lan_address_and_the_server_name(server)
    server.stop()
