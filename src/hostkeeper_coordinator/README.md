# hostkeeper_coordinator

The coordinator's program in Mojo, step H14 of [the design page](../../docs/design/mojo-hostkeeper.md): the port of the
Rust `hostkeeper-coordinator`'s start (`config.rs` and its `config_*.rs` flag groups, the flags file of `config_file.rs`,
the stop of `config_stop.rs`), its periodic jobs (`jobs.rs`, `store/postgres/periodic.rs`) and its verbs `ssh-ca` and
`check-ca`, over the packages of steps H8 to H13. The Rust program stays the one a release ships; this package and its
program `//src/hostkeeper_coordinator:hostkeeper-coordinator` are built and tested beside it.

- `cli`, `flags`, `flags_serve`, `flags_groups`, `flags_file`, `secs`, `version`: the command line over komira's
  `cli_flags`, with the Rust names, defaults and refusals, and `serve --config <file>`.
- `start`, `start_build`, `start_enroll`, `start_run`, `start_error`, `listen_check`, `store_open`,
  `program_enrolling`: from the flags to serving, in the Rust order, with the Rust refusals word for word.
- `lanes`, `shared_api`, `conn_lane`, `stream_lane`, `ticks`, `jobs`, `enrollment_ops`: the threads, all made at the
  start and sized by the flags.
- `drain`: the stop: `/readyz` answers `draining`, then after `--drain-delay-secs` the listeners stop taking
  connections, the console and the SSH tunnels drain, and the program ends once the last connection closes.
- `verbs`: `ssh-ca init|sign` and `check-ca enrollment|ssh`.

## What this build serves, and what it refuses

The Mojo coordinator keeps its state in PostgreSQL only (design D5): `--database-dsn-file` and `--halt-marker-file` are
required, and a flag of the file store (`--state-file`, `--ops-file`, `--enrollment-dir`, `--audit-max-bytes`,
`--audit-retained-segments`) is refused by name with exit 2, as are the verbs `backup`, `restore` and `export`, the
Xcode store's flags, the alert thresholds, and the jobs `alerts` and `xcode-feed`, which this build does not run. It
answers HTTP/1.1 only: komira has no HTTP/2 server, so gRPC is not served on a socket (the gateway's JSON routes are).

## The lanes

Every thread is made at the start and none is added later. The start line names each lane's size after the Rust line:

```
hostkeeper-coordinator 0.1.0 heartbeat=<addr> control=<addr>[ lan=<addr>][ health=<addr>] workers=<w> accept=<a> streams=<s> store=<n> instance=1 jobs=1 file=1
```

| lane | size | what runs on it |
|------|------|-----------------|
| `workers` (`hk-conn`) | the CPUs the process may use | a connection's TLS handshake and its requests; a full queue leaves the connection in the kernel's backlog |
| `accept` | one per listener | accepting connections and handing them to `workers` |
| `streams` (`hk-stream`) | `--console-max-sessions`, plus `--ssh-max-tunnels` with `--ssh-ca-secret-file` | the upgraded console streams and terminals |
| `store` | `--database-pool` | the database sessions: a call takes one, and waits when all are taken |
| `instance` | 1 | the instance's beat, every `--instance-beat-secs` |
| `jobs` | 1 | the periodic jobs `request-expiry` and `prune`, claimed every `--job-tick-secs` |
| `file` | 1 | the reload of the TLS files, tokens, keys and console files, every `--tls-reload-secs` |

The Api is one value shared by the threads and called one at a time: each call takes its lock for that call alone.

## Examples

The start line of a coordinator with a health listener:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_coordinator.lanes import Bound, Lanes, start_line

var lanes = Lanes.of_sizes(4, 8, 16, False, False, True, 2)
var bound = Bound("127.0.0.1:8443", "127.0.0.1:9443", Optional[String](), Optional[String]("127.0.0.1:9090"))
assert_equal(
    start_line("0.1.0", bound, lanes),
    "hostkeeper-coordinator 0.1.0 heartbeat=127.0.0.1:8443 control=127.0.0.1:9443 health=127.0.0.1:9090"
    + " workers=2 accept=3 streams=8 store=4 instance=1 jobs=1 file=1",
)
```

The server certificate names `--server-name`, then each `--lan-name` not among them, and the one address of
`--lan-address` (else `--lan-listen`'s):

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_coordinator.listen_check import server_dns_names, server_ips

var servers: List[String] = ["coordinator.example", "lan.example"]
var lan: List[String] = ["lan.example", "farm.example"]
var names = server_dns_names(servers, lan)
assert_equal(len(names), 3)
assert_equal(names[2], "farm.example")
var ips = server_ips(Optional[String]("::ffff:192.0.2.7"), Optional[String]("0.0.0.0:7443"))
assert_equal(String(ips[0]), "192.0.2.7")
```

The program's command line through `run_with`, with a serve of the caller's (`ServeRun`) and the two streams captured: a verb of the file store is
refused by name with exit 2 (`file_store_verb`), and a `serve` whose flags parse is handed to the serve, whose status is the program's:

```mojo module
from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_coordinator.cli import EXIT_USAGE, ServeRun, file_store_verb, run_with
from hostkeeper_coordinator.flags_serve import ServeFlags
from hostkeeper_coordinator.start_error import StartError


struct Stopped(Movable, ServeRun):
    """A serve that stops at once, as a coordinator that was asked to stop does."""

    var listen: String

    def __init__(out self):
        self.listen = String()

    def serve(mut self, flags: ServeFlags) raises StartError -> Int:
        self.listen = flags.heartbeat_listen.copy()
        return 0


def main() raises:
    assert_true(file_store_verb("backup"))
    assert_false(file_store_verb("serve"))

    var serve = Stopped()
    var out = String()
    var err = String()
    var backup: List[String] = ["backup"]
    assert_equal(run_with(backup, serve, out, err), EXIT_USAGE)
    assert_equal(out, "")
    assert_equal(
        err,
        "hostkeeper-coordinator: backup is not served by this build: the file store and its verbs stay with the Rust release\n",
    )

    var served = String()
    var quiet = String()
    var args: List[String] = [
        "serve",
        "--heartbeat-listen",
        "192.0.2.10:8443",
        "--private-listen",
        "127.0.0.1:8444",
        "--tls-cert",
        "/c",
        "--tls-key",
        "/k",
        "--client-ca",
        "/ca",
        "--oidc-config",
        "/o",
        "--database-dsn-file",
        "/dsn",
        "--halt-marker-file",
        "/halt",
    ]
    assert_equal(run_with(args, serve, served, quiet), 0)
    assert_equal(serve.listen, "192.0.2.10:8443")
    assert_equal(quiet, "")
```
