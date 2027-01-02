# hostkeeper in Mojo: the package map, the threads, the build and the switch

Status: **steps H0 and H5 of section 6.2 are in this repository (`src/hostkeeper_wire` and `examples/hello/mojo`,
section 4), step H2's port of the rest of `crates/hostkeeper-wire` into `src/hostkeeper_wire` (section 4, "What step
H2 settled"), step H1's package (`src/hostkeeper_proto`, section 4, "What step H1 settled") and step H3's packages
(`src/hostkeeper_config`, `src/hostkeeper_release` and the test-only `src/hostkeeper_testkit`, section 4, "What step
H3 settled"), step H7's packages (`src/hostkeeper_enrollment`, the CA part, and `src/hostkeeper_oidc`, section 4,
"What step H7 settled"), step H26's package and program (`src/hostkeeper_coordinator_update`, section 4, "What step H26
settled"), step H16's package (`src/hostkeeper_steps`, section 4, "What step H16
settled"), step H17's packages (`src/hostkeeper_placed`, `src/hostkeeper_package` and `src/hostkeeper_install`,
section 4, "What step H17 settled"), step H18's packages (`src/hostkeeper_link` and `src/hostkeeper_enroll`, with
their stand-in coordinator in the test-only `src/hostkeeper_testkit`, section 4, "What step H18 settled"), step H19's packages (`src/hostkeeper_observe` and `src/hostkeeper_openrc`, section
4, "What step H19 settled"), step H28's package and program (`src/hostkeeper_hk` and the test-only
`src/hostkeeper_hk_e2e`, section 4, "What step H28 settled"), step H6's package (`src/hostkeeper_decide`, section 4,
"What step H6 settled"), step H8's packages (`src/hostkeeper_coordinator_store` and the test-only
`src/hostkeeper_testdb`, section 4, "What step H8 settled"), step H9's packages
(`src/hostkeeper_coordinator_fleet` and `src/hostkeeper_coordinator_groups`, section 4, "What step H9 settled"), step H10's (`src/hostkeeper_coordinator_enrollment`,
the enrollment store in `src/hostkeeper_enrollment` with its generated records `src/hostkeeper_enrollment_store`, and
`PgRecords` in `src/hostkeeper_coordinator_store`, section 4, "What step H10 settled"), step H11's package (`src/hostkeeper_coordinator_api`,
section 4, "What step H11 settled"), step H12's packages (`src/hostkeeper_coordinator_xcode`,
`src/hostkeeper_coordinator_maintenance` and `src/hostkeeper_coordinator_alerts`, section 4, "What step H12 settled"), step H13's
packages (`src/hostkeeper_coordinator_ssh`, `src/hostkeeper_coordinator_console` and `src/hostkeeper_console`, section 4, "What step
H13 settled"), step H20's package
(`src/hostkeeper_daemon`, section 4, "What step H20 settled"), step H21's package (`src/hostkeeper_daemon_health`,
section 4, "What step H21 settled"), step H22's (`src/hostkeeper_daemon_maintenance` and the maintenance turn in
`src/hostkeeper_steps`, section 4, "What step H22 settled") and step H27's packages and program (`src/hostkeeper_pxe`,
`src/hostkeeper_pxe_packets` and `src/hostkeeper_pxe_seed`, section 4, "What step H27 settled"),
step H29's packages and programs (`src/hostkeeper_launchd`, `src/hostkeeper_daemon_mac` and `src/hostkeeper_bootstrap`,
the `macos-pkg` installer in `src/hostkeeper_install` and the Mac's code in the daemon's packages, section 4, "What step
H29 settled"), and step H33's binary directory of runnable directories (in the Rust daemon and in
`src/hostkeeper_steps` and `src/hostkeeper_daemon`, section 5.1 and "What step H33 settled"); nothing else on this
page is built.** The owner approved
this page (komira-ai/hostkeeper#665); the port goes one step per pull request. The Rust
daemon keeps running every host, and the Rust coordinator keeps serving, until each host and each coordinator deployment
switches. Until then the Rust tree gets its normal work, and the Mojo port follows
main (Decision D10).

This page says where every part of hostkeeper goes when hostkeeper is written in Mojo on top of komira. It uses the rule of
the two pages before it, tierstore's (komira-ai/tierstore, `docs/design/mojo-tierstore.md`) and jobscheduler's
(komira-ai/jobscheduler, `docs/design/mojo-jobscheduler.md`): a part that another komira module would plausibly use goes
to komira; a part that only hostkeeper needs stays in this repository. It keeps **one komira package list and one
numbering of komira steps with both pages**, so komira builds each common package once.

Section 1 is the end state. Section 2 is the package map: the komira packages hostkeeper uses, then every crate and every
major module of this workspace, then hostkeeper's own Mojo packages. Sections 3 to 5 say how it works: threads and I/O,
the build, and the formats and the switch (how a host's daemon and the coordinator go to Mojo and back, and the
update-hook contract). Section 6 is the order of work, one pull request per step, with the tests that fail first.
Section 7 lists the decisions. Section 8 lists the open questions, each with a recommended answer.

How the facts were found. **Measured:** every line count on this page, with the command of the appendix (production
lines, the same rule as both sibling pages), at the commit this page was written on; the module rows of each crate add up
to that crate's count. **Read:** each row names the file or the search it rests on. komira was read at its main branch on
the day this page was written: the `README.md` of the packages under `src/`, the code of the packages this page names,
and `docs/design/work_stealing_runtime.md` and `docs/design/native_packaging.md`. Where this page says komira does not
have a thing, the search is named. **Inferred:** thread totals, lane sizes and anything marked "inferred"; none of it was
measured on a running host.

## 1. The end state

- Seven shipped programs, written in Mojo and built in this repository against komira packages: `hostkeeper` (the
  daemon, Linux and macOS), `hostkeeper-coordinator` (with its container image), `hostkeeper-coordinator-update` (the
  coordinator's updater, today a binary of `crates/xtask`), `hk` (the operator's command line, Linux and macOS), `pxe`
  (the network-install service), `hostkeeper-bootstrap` (the Mac's first install) and the example service `hello`.
  These are the programs `.github/workflows/artifacts.yml` builds today (the `cargo build` lines of its build job).
- Each program does what the Rust program does on main at the time of its step, no more. It reads the same flags and
  configuration files. It writes the same files on disk. It speaks the same wires. Section 5.1 lists them.
- The daemon and the coordinator run on komira's work-stealing runtime (tierstore's step K24), with every thread in a
  lane of fixed size, set at start (section 3). No pool grows.
- The reusable parts are komira packages. hostkeeper uses 44 komira packages: 21 as they are, 14 extended and 9 new,
  of which 5 are new to the combined list (section 2.1 counts them).
- hostkeeper keeps only hostkeeper logic, in 40 Mojo library packages and 7 programs under `src/` and `examples/` (section 2.3).
- The operator web app (`ui/`) stays what it is: static HTML, CSS and JavaScript with no build step, served by the Mojo
  coordinator (Decision D11). It runs in a browser, so it is not shipped program code in the sense of this page.
- The gates stay Rust and judge both builds from outside until the last switch: the black-box contract suites, the
  privileged tests, the UI tests and the hook conformance harness (Decision D7).
- The Rust workspace is deleted after the last host and the last coordinator deployment have run the Mojo programs for
  a set time (step H32).

### 1.1 What does not change

- The paths: `/etc/hostkeeper/hostkeeper.toml`, the state directory and its binary directory, the packages directory,
  `facts.json`, `placed.json`, the host's enrollment store, the units, the plists, the OpenRC script and the packages
  (`packaging/`).
- The wires: `hostkeeper.agent.v1`, `hostkeeper.operator.v1` and `hostkeeper.release.v1`
  (`crates/hostkeeper-proto/proto`), the JSON heartbeat route and the frozen JSON routes, the HTTP/JSON gateway, the
  WebSocket routes of the console and the terminal, and the capability words of both sides.
- The store: the Postgres schema `hostkeeper` and its 35 migration files, byte for byte, with the row protocols of the
  multi-instance design ([coordinator-multi-instance.md](coordinator-multi-instance.md)).
- The update-hook contract that the daemon runs for every service: the steps, the exit codes 0, 1, 75 and 76, the JSON
  last line, the params file, the bounds ([host-updates.md](host-updates.md) section 3.2).
- The configuration: every key of `hostkeeper.toml` and every flag of each program. No new key and no new flag comes
  with the port (Decision D9): `hostkeeper.toml`'s loader refuses an unknown key, so a Rust daemon after a switch back
  must read the same file.
- A host keeps its enrolled key and certificate across the switch, so no host enrolls again.

### 1.2 What is not ported

- **Tools that are not shipped:** `xtask` (except the updater and `db-backup`, which are shipped code: section 2.2),
  `coverage-gate`, `hostkeeper-measure`. They stay Rust while the Rust tree exists.
- **The gates:** `hostkeeper-contract`, `hostkeeper-privileged`, `hostkeeper-ui-tests` and the conformance harness's
  Rust form stay Rust until the last switch. Step H4 makes each one take the program under test by path, so they judge
  a Mojo program as well (Decision D7).
- **The coordinator's file store,** with `backup`, `restore` and `export`: the Mojo coordinator serves Postgres only
  (Decision D5). The last Rust release keeps the file store until item C9 of
  [coordinator-storage.md](coordinator-storage.md) retires it.
- **Generators of checked-in code:** the `hk` command table and the UI's client are generated from the protobuf
  descriptors by Rust code today (`crates/hostkeeper-hk`, `crates/hostkeeper-ui-tests`), and the additive check of the
  protos compares descriptor sets (`crates/hostkeeper-proto/src/compat.rs`). They stay Rust tools that write checked-in
  Mojo and JavaScript, with a freshness test (Decision D12), as jobscheduler's page does for `js-job-surface`.

## 2. The package map

Each row has one of five letters, as on the sibling pages:

- **(a)** an existing komira package, used as it is;
- **(b)** an existing komira package, extended (the row says what is added);
- **(c)** a new komira package (the row names it and says who else can use it);
- **(d)** hostkeeper-only Mojo code, in this repository;
- **(e)** dropped: not written in Mojo.

### 2.1 The komira packages: one list with tierstore's and jobscheduler's

The column **ts** is tierstore's letter, **js** is jobscheduler's (section 2.1 of each page), **hk** is hostkeeper's. A dash
means that repository does not use the package. **Steps** names the komira steps of the combined numbering (section 6.1)
that hostkeeper needs for the package.

**Used as they are (a): 21 packages.**

| Package | ts | js | hk | What hostkeeper uses it for | Evidence |
|---|---|---|---|---|---|
| `json` | a | a | a | the heartbeat JSON, the state files, the hook's last line, `target.json`; a number keeps its source text | komira `json/README.md`; serde is in 22 manifests (`grep -l serde crates/*/Cargo.toml`) |
| `log` | a | a | a | replaces `tracing` (the coordinator's 121 files that use it change line by line) | `grep -rln 'tracing::' crates/hostkeeper-coordinator/src` |
| `connect` | a | a | a | the coordinator's gRPC server and the gateway's routing: `POST /<package>.<Service>/<Method>` is Connect's unary JSON path; hostkeeper keeps its own refusal shape, bearer and cookie admission | komira `connect/README.md`; `crates/hostkeeper-coordinator/src/grpc/gateway.rs` |
| `grpc` | a | a | a | the daemon's and `hk`'s gRPC client, unary and the bidirectional stream of `Ssh/Tunnel` | komira `grpc/README.md`; `crates/hostkeeper-link/src/grpc.rs`, `crates/hostkeeper-hk/src/ssh/` |
| `protobuf`, `proto_codec` | a | a | a | messages generated from the same `.proto` files, binary and proto3 canonical JSON; replaces prost and prost-reflect | komira `proto_codec/README.md`; no runtime descriptor pool in komira (`grep -rliE 'DescriptorPool\|DynamicMessage' src`: none) |
| `jose`, `jwks`, `http_auth` | – | – | a | RS256 verification of CI's OIDC tokens with the RFC 8725 gate; the issuer's key set fetched and cached | komira `jose/README.md`, `jwks/README.md`, `http_auth/jwks_fetch.mojo`; `crates/hostkeeper-oidc/src/lib.rs` |
| `encoding` | a | a | a | hex, base64, PEM armor | komira `encoding/src/encoding/pem.mojo` |
| `datetime` | a | a | a | certificate validity, RFC 3339 times | `crates/hostkeeper-enrollment` (`time`) |
| `komira_error`, `awslc` | a | a | a | the error type; aws-lc under `crypto` (replaces ring) | komira `awslc/README.md` |
| `fs` | a | a | a | `write_file_atomic` for the state files of both programs | komira `fs/README.md` |
| `runtime_paths` | a | a | a | scratch folders in tests | komira `runtime_paths/README.md` |
| `host_probe` | a | a | a | the CPUs and memory the process may use: the worker count, the daemon's capacity report | komira `host_probe/README.md`; `crates/hostkeeper-daemon/src/capacity.rs` |
| `supervisor` | b | b | a | every child the daemon and the coordinator start: hook steps through `systemd-run --wait`, `apt-get`, `launchctl`, `ipmitool`, `smartctl`, `sshd -t`, `gh`, with a deadline and an output cap (`run_with_timeout`, tierstore's K23, on main), a stdin pipe and its own process group | komira `supervisor/README.md`; six hand-written reader-and-watchdog loops today (`crates/hostkeeper-observe/src/command.rs:83`, `crates/hostkeeper-launchd/src/launchctl.rs:138`, `crates/hostkeeper-daemon/src/line_process.rs:67`, and others) |
| `db` | – | a | a | the pool under `db_postgres`; hostkeeper keeps its own migration runner (one transaction per file, the `older-releases` header, the additive lint), which komira's `MigrationRunner` does not have | komira `db/migration.mojo:1-40`; `crates/hostkeeper-coordinator/src/store/postgres/migrate.rs:1-30` |
| `compression`, `zlib` | – | a | a | gzip, zstd and xz payloads of a `.deb` in `pxe` (one-shot decode) | `crates/hostkeeper-pxe/src/deb.rs:105-131`; komira `compression/README.md` |
| `db_sqlite` | – | a | a | tests only: making rasdaemon-shaped database files; the daemon itself keeps its lock-free reader (section 2.4) | `rusqlite` is a dev-dependency of `crates/hostkeeper-daemon` only |

`rate_limit` is on the sibling pages' lists and not on this one: the coordinator's login limiter counts consecutive failures, a
success clears the count and a lockout is read without spending a failure, which a fixed window does not do, so step H11 ports the
limiter by hand in `hostkeeper_coordinator_api` (`crates/hostkeeper-coordinator/src/session.rs`, `LoginLimiter`).

**Extended (b): 14 packages.**

| Package | ts | js | hk | What hostkeeper adds, beyond the sibling pages | Steps | Evidence |
|---|---|---|---|---|---|---|
| `async_rt` | b | b | b | IPv6 listen addresses; UDP sockets bound to an interface with broadcast (DHCP and TFTP); a Unix datagram send (`sd_notify`). The rest is K6, K24 and K29. | K6, K24, K29, K55, K56 | komira `async_rt/README.md` (IPv4 TCP only); `crates/hostkeeper-pxe/src/serve.rs`; `crates/hostkeeper-daemon/src/notify.rs` |
| `clock` | b | b | b | nothing beyond K3: the `Clock` trait with a manual clock replaces the `UnixClock` and `Sleeper` ports of each crate | K3 | `crates/hostkeeper-link/src/lib.rs`, `crates/hostkeeper-enrollment/src/lib.rs` |
| `libc` | b | b | b | the trusted open (a regular file, no link, no FIFO wait, owner and mode checked on the descriptor), repeated today in many crates (`grep -rl O_NOFOLLOW crates/*/src`); `getxattr` (the Mac's quarantine check); `ioctl` for `/dev/ipmi0` | K4, K30, K57 | `crates/hostkeeper-config/src/trust.rs`, `crates/hostkeeper-wire/src/secret.rs`, `crates/hostkeeper-install/src/macos_pkg/signers.rs`; `crates/hostkeeper-daemon/src/ipmi.rs` |
| `sync` | a | b | b | nothing beyond K28 (a timed wait) | K28 | `crates/hostkeeper-openrc`, `crates/hostkeeper-steps/src/deadman.rs` |
| `containers` | b | b | b | nothing beyond K27: `SortedMap` and `SortedSet`; `BTreeMap` is used in almost every crate | K27 | `grep -rl BTreeMap crates/*/src` |
| `http_server` | b | b | b | an upgrade hook that hands the connection to a handler after `101` (the WebSocket routes); a ranged answer from a file (the Xcode store) | K19, K33, K51 | komira `http_server/README.md` (`grep -in upgrade`: none when this page was written; K51 is `http_server/upgrade.mojo`, over plain TCP); `crates/hostkeeper-coordinator/src/console/route.rs`, `xcode_get.rs` |
| `http_core` | a | b | b | nothing beyond K32: client authentication, the peer chain, a certificate swap for new handshakes (replaces `crates/hostkeeper-tls`) | K32 | `crates/hostkeeper-tls/src/source.rs`; komira `http_core/tls/s2n_shim.mojo` |
| `http_client` | a | b | b | nothing beyond K31 and tierstore's streaming transport K13 (downloads of whole packages to a file, `hk xcode add`'s resumed upload) | K13, K31 | `crates/hostkeeper-package/src/net.rs`; `crates/hostkeeper-hk/src/xcode_push/` |
| `crypto` | b | b | b | certificate issuing over aws-lc's own X.509 code: PKCS#10 parse and build, an X.509 certificate builder and signer, P-256 keys in SEC1 and PKCS#8 PEM, the check that a key matches a certificate; Argon2id over libsodium (section 2.5) | K32, K47, K48 | komira `crypto/src/crypto/cert/` (parse and verify only; `grep -rli 'csr\|pkcs10' src/crypto`: none); komira `third_party/aws-lc/files.bzl` (builds aws-lc's `crypto/x509/`, `crypto/pem/` and `crypto/pkcs8/`); `crates/hostkeeper-enrollment/src/ca/`, `crates/hostkeeper-enroll/src/key.rs` |
| `password` | – | – | b | the Argon2id PHC form (`$argon2id$v=19$m=..,t=..,p=..$salt$hash`) beside today's PBKDF2 form, computed by `crypto`'s Argon2id (section 2.5); hashes the Rust coordinator stored must verify | K48 | komira `password/README.md` (PBKDF2 only); `crates/hostkeeper-coordinator/src/password.rs:1-12` |
| `toml` | c | a | b | a writer: `hostkeeper-bootstrap` writes `hostkeeper.toml` and a signers file (the reader landed as K9) | K59 | komira `toml/README.md` ("It does not write TOML"); `crates/hostkeeper-bootstrap/src/settings.rs:443-466` |
| `db_postgres` | – | b | b | sessions without TLS: the DSN file allows `sslmode` `disable` and `prefer` only (`dsn.rs`), and komira's client always starts TLS | K35, K58 | komira `db_postgres/README.md`; `crates/hostkeeper-coordinator/src/store/postgres/dsn.rs:1-30` |
| `net` | – | a | b | IPv6 addresses (listen addresses, PROXY protocol sources, URL literals) | K55 | komira `net/README.md` ("It resolves IPv4 only"); `crates/hostkeeper-coordinator/src/config_listen.rs`, `crates/hostkeeper-config/src/url.rs` |
| `xml` | – | b | b | nothing beyond K45 (a plist's `DOCTYPE`); the plist reader and writer are the new `plist` below | K45 | `crates/hostkeeper-daemon/src/mac_config.rs` |

**New (c): 9 packages.** Each name was checked against the names under komira's `src/` (`ls src`).

| Package | ts | js | hk | What it holds | Who else uses it | Steps |
|---|---|---|---|---|---|---|
| `cli_flags` | – | c | c | jobscheduler's flag parser. hostkeeper needs repeatable and conflicting flags, subcommands (`ssh-ca init`, `maintenance-hook <step>`) and a flags file read as flags (the coordinator's `serve.toml`). It replaces `clap` in every shipped program. | jobscheduler, tierstore | K25 |
| `tar` | – | c | c | jobscheduler's tar package: `pxe` reads the `data.tar` of each `.deb`; the updater and the tests read release tarballs | jobscheduler | K36 |
| `hostkeeper_hook` | – | c | c | the whole update-hook contract, from this repository's `crates/hostkeeper-hook` (section 2.4): the service side of K26, and the updater side (the `next` table: what the updater runs after each outcome), the readers of `systemctl show` and `launchctl print`, and the conformance harness as a module | tierstore, jobscheduler, and every service a host runs | K26, K46 |
| `macos_sys` | – | c | c | jobscheduler's Darwin package: `proc_pidinfo`, `sysctlbyname` (`kern.bootsessionuuid`, the Mac's capacity) | jobscheduler | K44 |
| `websocket` | – | – | c | RFC 6455, server side: the handshake and accept key, masked frames with a size limit, ping, pong, close, UTF-8 text. Lifted from komira's `relay` (`ws_frame.mojo`, `ws_handshake.mojo`), which then depends on it. | `relay` | K50 |
| `ssh_keys` | – | – | c | OpenSSH key and certificate bytes: `ssh-ed25519` keys, OpenSSH user and host certificates of that key type, signed with Ed25519, `SHA256:` fingerprints. It encodes bytes only; the signature and the hash are `crypto`'s (section 2.5) | any komira service that hands out SSH access | K52 |
| `ssh_client` | – | – | c | a minimal SSH client transport: one key exchange (`curve25519-sha256`), one cipher (AES-256-GCM), Ed25519 only (`ssh-ed25519` host keys checked against a pin before any credential, user authentication by an Ed25519 certificate), one session channel with a pty and a shell. Every primitive is `crypto`'s (section 2.5) | any komira tool that opens a shell on a host; komira has no SSH code (`grep -rli ssh src --include=*.mojo`: comments only) | K53 |
| `plist` | – | – | c | Apple property lists: the XML and the binary (`bplist00`) reader, the XML writer | jobscheduler (`version.plist`, `diskutil -plist`, the `.mobileconfig`), which its page reads over `xml` | K54 |
| `unicode_norm` | – | – | c | NFKC normalisation, exact for the Unicode version of the Rust crate, applied to a password before it is hashed | any komira login that stores passwords | K49 |

**Counts.** A row that names several packages counts each one. hostkeeper uses 44 komira packages: 21 as they are, 14
extended and 9 new. Of the 9 new ones, 4 are already on jobscheduler's list (`cli_flags`, `tar`, `hostkeeper_hook`,
`macos_sys`) and 5 are new to the combined list (`websocket`, `ssh_keys`, `ssh_client`, `plist`, `unicode_norm`).

**Landed since the sibling pages were written** (by package name and README on komira main): `toml` (a reader; K9),
`fuse` (the codec; K21a) and `supervisor`'s `run_with_timeout` (K23). Not landed: `cli_flags`, `hostkeeper_hook`,
`tar`, `macos_sys`, the `clock` trait, `SortedMap`, the `libc` calls of K4, K5 and K30, and the work-stealing runtime
(its design, `docs/design/work_stealing_runtime.md`, says "design, not built").

**Not used, and why.** `metrics`: hostkeeper serves no metrics (`grep -rn '/metrics' crates --include=*.rs` finds only
the coordinator's read of the job server's page; `render_metrics` in `crates/hostkeeper-tls` has no caller outside
tests). The coordinator reads four names from that page (`placements.rs:9-16`), with a reader of about one screen that
stays hostkeeper code. `metrics_reader` is a store query seam, not a text reader. `objectstore*`, `aws_*`, `oci`,
`cgroup`, `fuse`, `byte_buffer`: no hostkeeper part stores objects, runs containers or mounts trees. `totp`: the one
hit is a test string (`accounts_tests.rs:331`). `login_tokens`, `auth_store`, `device_login`: their stored forms differ
from the coordinator's tables, which a switch back must still read.

**Candidates that are not komira packages, and why.**

| Need | Answer | Evidence |
|---|---|---|
| Sigstore attestation | Not a package. hostkeeper never verifies a bundle in process: it runs the pinned `gh attestation verify` offline as a child with `--custom-trusted-root`. The Mojo programs run the same child through `supervisor`. | `crates/hostkeeper-package/src/gh.rs:1-40`; `grep -rliE 'sigstore\|dsse\|in_toto' src` in komira: generated clients only |
| OpenPGP | Not a package. hostkeeper reads only the primary-key fingerprints of a keyring (packet headers, SHA-1 or SHA-256 of the key material); apt checks the signatures. The scanner stays in `hostkeeper_release`. | `crates/hostkeeper-release/src/registry.rs:224-267` |
| DHCP and TFTP | Not a package. The codecs are hostkeeper's (`hostkeeper_pxe_packets`); only the UDP sockets go to komira (K56). | `crates/hostkeeper-pxe-packets/src/lib.rs` |
| IPMI | Not a package. The coordinator runs `ipmitool`; the daemon reads `/dev/ipmi0` with one `ioctl` (K57) and its own framing in `hostkeeper_daemon_health`. | `crates/hostkeeper-coordinator/src/console/ipmitool.rs`; `crates/hostkeeper-daemon/src/ipmi.rs` |
| The PROXY protocol | Not a package yet: no second user (`grep -rli 'proxy protocol' src --include=README.md` in komira: none). It stays in `hostkeeper_coordinator_api`. | `crates/hostkeeper-coordinator/src/proxy_protocol.rs:1-8` |
| `ar` (the outer container of a `.deb`) | Not a package: one screen, in `hostkeeper_pxe`. | `crates/hostkeeper-pxe/src/deb.rs` |
| A protobuf descriptor package | Not now: the generators and the additive check stay Rust (section 1.2). | `crates/hostkeeper-proto/src/compat.rs` |

### 2.2 Every Rust crate, and every major module of the coordinator and the daemon

The disposition column gives the main letter. The "goes to" column names the komira packages (from 2.1, with their
letter) and the hostkeeper packages (from 2.3). The workspace has 265,433 production lines in 33 crates under `crates/`,
and `examples/hello` has 1,580 more (measured).

**`crates/hostkeeper-coordinator`: 94,949 lines.** Each row names its modules under `src/` (a module is `<name>.rs`
and the folder `<name>/` where there is one).

| Modules | Lines | Disp. | Goes to | Notes and evidence |
|---|---:|---|---|---|
| Start, flags and config: `main`, `lib`, `config`, `config_bound`, `config_database`, `config_error`, `config_file`, `config_job_server`, `config_listen`, `config_retired`, `config_secs`, `config_state`, `config_stop`, `features`, `stamp`, `identity`, `jobs`, `queue`, `retry`, `defer`, `intents`, `acks`, `log_records`, `lock`, `marks_support`, `testutil`; and `build.rs` (40) | 5,661 | d | `hostkeeper_coordinator`; `cli_flags` (c), `toml` (b), `log`, `async_rt` (b) | `serve`, `backup`, `restore`, `export`, `ssh-ca`, `check-ca` (`config.rs:183-195`). The flags file is flags (`config_file.rs:1-20`). The retired `--mdm-*` flags are still accepted and ignored (`config_retired.rs:1-8`): deployments pass them. `jobs` claims periodic jobs from the database (`jobs.rs:105`). |
| Listeners: `listen`, `graceful`, `health`, `http`, `live`, `status`, `proxy_protocol`, `ui`, `version_route` | 2,774 | b | `http_server` (b), `http_core` (b); the PROXY reader and the UI file server in `hostkeeper_coordinator_api` | hyper and tokio-rustls with a task per connection today (`listen.rs:268`). komira's `http_server` serves no static files (its README), so the UI file server stays here. |
| `websocket` | 313 | c | `websocket` (c) | RFC 6455 server side (`websocket.rs:1-8`). |
| `grpc` (agent service, gateway, operator services) | 4,881 | d | `hostkeeper_coordinator_api`; `connect`, `proto_codec`, `hostkeeper_wire` | The heartbeat has two transports, gRPC and the frozen JSON route, which must decide alike (`grpc/tests/heartbeat.rs:1-5`). The gateway maps refusals to its own closed error set (`docs/gateway.md`). |
| `store` (the Backend trait, the files backend, the fake, Postgres) | 12,612 | d | `hostkeeper_coordinator_store`; `db_postgres` (b), `db` | The Postgres store, its 35 migrations as data files, the shared fence lock and the row protocols. The files backend is not ported (Decision D5); the fake is, for tests. One conformance suite runs over every backend (`store/conformance_tests.rs`). |
| State: `desired`, `desired_edit`, `desired_file`, `desired_groups`, `desired_limits`, `registry`, `trusted_publishers`, `trusted_root`, `jti_file`, `verdicts`, `verdict_file`, `write_record`, `ca_check` | 3,629 | d | `hostkeeper_coordinator_store`; `json`, `crypto` | The `*_file` modules are file-store forms (not ported); the rest are the records over the Backend. |
| Ops and audit: `ops`, `ops_audit_only`, `ops_edit`, `ops_file`, `ops_hooks`, `ops_pending`, `audit_actions`, `audit_file` | 3,448 | d | `hostkeeper_coordinator_store` | The action strings are API (`audit_actions.rs`). `audit_file` and `ops_file` are file-store forms. |
| `backup`, `transfer` | 1,225 | e | — | The file store's verbs and the move between backends (`transfer.rs:1-12`). They stay in the last Rust release (Decision D5). |
| Lab layout: `layout`, `operator_layout` | 2,233 | d | `hostkeeper_coordinator_groups` | |
| Login and accounts: `login`, `login_routes`, `login_support`, `session`, `password`, `accounts`, `operator_accounts`, `initial_admin`, `tokens`, `operator_keys` | 4,969 | b | `crypto` (b), `password` (b: Argon2id), `unicode_norm` (c: NFKC); the limiter and the rest in `hostkeeper_coordinator_api` | Argon2id PHC strings over NFKC (`password.rs:1-12,33,150`). An operator whose stored hash cannot be verified is locked out, so step H11's tests verify hashes the Rust coordinator wrote. |
| Outbound reads: `job_server`, `origin_https`, `placements` | 760 | d | `hostkeeper_coordinator_groups`; `http_client` (b) | The job server's `/metrics` page (four names) and a repository origin over HTTPS, whose credential never reaches a log line (`repository_origin.rs:2-13`). |
| Decision: `decide`, `group_decision_support`, `group_scope`, `install_order`, `orderable` | 1,468 | d | `hostkeeper_decide`; `containers` (b) | Pure. The recorded sequences pin its answers (`tests/fixtures/recorded/sequences/`). |
| Update plans: `stages`, `canary`, `bake`, `plan_memo`, `rollouts`, `rollouts_calls_support`, `group_rollouts` | 2,218 | d | `hostkeeper_decide` | |
| Fleet view and waits: `fleet`, `fleet_autoretry`, `fleet_groups`, `fleet_orders`, `fleet_retry`, `fleet_shared`, `converge`, `group_converge`, `wait`, `silent`, `failed_hosts`, `running` | 3,681 | d | `hostkeeper_coordinator_fleet`; `async_rt` (b), `clock` (b) | `wait` holds a read until convergence (`Releases.WaitConverged`). |
| Halts: `halt`, `halt_heal`, `group_halt`, `reconcile`, `clear_record` | 1,739 | d | `hostkeeper_coordinator_fleet` | |
| Forces: `force`, `force_rollback`, `auto_force`, `group_force`, `readiness_restart`, `self_heal` | 1,606 | d | `hostkeeper_coordinator_fleet` | |
| Assignment: `assign`, `assign_support`, `assignment`, `group_assign`, `group_uninstall`, `holds`, `membership` | 1,934 | d | `hostkeeper_coordinator_fleet` | |
| Orders and picks: `orders`, `order_terms`, `releases`, `picks`, `macos_resolve`, `index_set_support`, `agent_service` | 1,751 | d | `hostkeeper_coordinator_fleet`; `hostkeeper_release` | `releases.rs` reads release targets from JSON through prost-reflect today; in Mojo, generated types (section 2.4). |
| Host groups: `host_groups`, `host_groups_support`, `host_group_proto`, `operator_host_groups`, `host_move`, `moving`, `facts`, `group_reach`, `prerequisites`, `operate`, `operator` | 4,485 | d | `hostkeeper_coordinator_groups`; `toml` | |
| Hosts and inventory: `hosts`, `inventory`, `inventory_enrolled`, `inventory_memory`, `inventory_update`, `inventory_window` | 1,944 | d | `hostkeeper_coordinator_groups` | |
| Enrollment service: `enrollment`, `operator_enrollment` | 3,139 | d | `hostkeeper_coordinator_enrollment`; `hostkeeper_enrollment` | Approval, nonces, renewal, retirement. |
| Services: `service`, `services`, `service_ci`, `service_decide`, `service_enrollment`, `service_errors`, `service_groups`, `service_health`, `service_health_files`, `service_maintain`, `service_orders`, `service_put`, `service_repository`, `service_store` | 4,356 | d | `hostkeeper_coordinator_groups`; `toml` | `service.rs` holds the `Coordinator` every handler takes; it is ported with the fleet and the groups (step H9). |
| Repositories: `repositories`, `repositories_support`, `repository_credential`, `repository_discover`, `repository_origin`, `repository_origin_support`, `repository_push`, `repository_serve`, `operator_repositories` | 2,215 | d | `hostkeeper_coordinator_groups`; `http_client` (b), `http_server` (b) | |
| SSH certificate authority: `ssh_ca`, `ssh_cert`, `ssh_sign`, `ssh_ledger`, `ssh_operators`, `config_ssh` | 1,983 | c | `ssh_keys` (c), `crypto`; the signing rules in `hostkeeper_coordinator_ssh` | `ssh_cert.rs` writes the OpenSSH certificate bytes. The CA key never reaches a log, a message or a file. |
| SSH tunnel: `ssh_access`, `ssh_book`, `ssh_book_memory`, `ssh_heartbeat`, `ssh_tunnel` | 2,241 | d | `hostkeeper_coordinator_ssh`; `grpc` | The tunnel carries bytes; it does not speak SSH. |
| SSH terminal: `ssh_client`, `ssh_terminal`, `ssh_terminal_route` | 985 | c | `ssh_client` (c), `ssh_keys` (c), `websocket` (c) | The UI's terminal: the coordinator opens SSH to a host's `sshd` over the tunnel (`ssh_client.rs:1-30`, `russh` today). |
| `console` (the broker, its routes and the `ipmitool` children) | 4,224 | d | `hostkeeper_coordinator_console`; `hostkeeper_console`, `websocket` (c), `supervisor` | A reader and a writer thread per `ipmitool` child today (`console/ipmitool.rs:141,169`). |
| Alerts: `alerts`, `alerts_book`, `alerts_cause`, `alerts_failures`, `alerts_health`, `alerts_journal`, `alerts_kind`, `alerts_log`, `alerts_maintenance`, `alerts_notes`, `alerts_prerequisites`, `alerts_repair`, `alerts_rows`, `alerts_services`, `alerts_thresholds`, `alerts_updates`, `group_alerts` | 4,042 | d | `hostkeeper_coordinator_alerts` | |
| Hardware log and baselines: `hardware_log`, `hardware_files`, `baseline`, `baseline_files`, `baseline_judge`, `host_health` | 1,723 | d | `hostkeeper_coordinator_alerts` | |
| Kept reports: `bmc_report`, `serial_console_report`, `full_disk_access`, `remote_login_probe` | 346 | d | `hostkeeper_coordinator_alerts` | |
| Maintenance: `maintenance`, `maintenance_effective`, `maintenance_mac`, `maintenance_operator`, `maintenance_policy`, `maintenance_runs`, `maintenance_service`, `maintenance_xcode`, `decide_maintenance`, `config_maintenance` | 3,077 | d | `hostkeeper_coordinator_maintenance` | `decide_maintenance` runs in the same transaction as `decide`. |
| Xcode store and feed: `xcode_store`, `xcode_put`, `xcode_put_range`, `xcode_partial`, `xcode_get`, `xcode_files`, `xcode_feed`, `xcode_service`, `config_xcode` | 3,287 | d | `hostkeeper_coordinator_xcode`; `http_server` (b: ranged answers), `crypto` | |

**`crates/hostkeeper-daemon` and `crates/hostkeeper`: 48,203 lines** (48,164 and 39). `maintenance_hook/` is split
between two rows by its common and Linux kinds and its macOS kinds.

| Modules | Lines | Disp. | Goes to | Notes and evidence |
|---|---:|---|---|---|
| Start-up: `start`, `boot`, `boot_step`, `notify`, `shutdown_probe`, `terminate`, `watchers`, `run_units`, `unit_links`, `package_dirs`, `layout`, `files`, `stamp`, `unix_clock`, `lib` | 3,136 | d | `hostkeeper_daemon`; `async_rt` (b: `sd_notify` by K56), `libc` (b), `clock` (b) | The daemon reads two variables of the environment, `NOTIFY_SOCKET` and `WATCHDOG_USEC` (`cli.rs:307-314`), set by systemd: the Mojo daemon reads those two and no other (rule S2). |
| Executor: `executor`, `verb`, `verbs`, `checks`, `entry`, `locks`, `halt`, `pin`, `refusal`, `hook_log` | 5,189 | d | `hostkeeper_daemon`; `hostkeeper_hook` (c), `hostkeeper_steps` | One order at a time under the service lock and the step lock. |
| Built-in steps: `builtin`, `place`, `prune`, `uninstall`, `rollback_floor` | 1,397 | d | `hostkeeper_daemon` | |
| Self-update: `selfupdate`, `handover`, `seed`, `packaged`, `own_package`, `own_job` | 1,335 | d | `hostkeeper_daemon`; `libc` (b: `execv` keeping the pid) | The switch of a host (section 5.4) is this row. |
| Links: `links`, `link_adapters`, `coordinator_address`, `facts_file`, `host_identity`, `identity_group`, `node`, `console` | 2,659 | d | `hostkeeper_daemon`; `hostkeeper_link`, `hostkeeper_enroll` | |
| Packages: `packages`, `real_packages`, `installed`, `installers`, `archive_versions`, `coordinator_store`, `macos_pkg` | 1,052 | d | `hostkeeper_daemon`; `hostkeeper_package`, `hostkeeper_install` | |
| Repositories: `repository`, `repositories`, `repository_push`, `mirror`, `target` | 2,419 | d | `hostkeeper_daemon`; `proto_codec` | `target.rs` reads the sealed `target.json` through prost-reflect today; in Mojo, generated types. |
| Linux maintenance look: `maintenance_apt`, `maintenance_dnf`, `maintenance_apk`, `maintenance_host`, `maintenance_reboot`, `maintenance_collect`, `maintenance_collectors`, `maintenance_facts`, `maintenance_own` | 1,903 | d | `hostkeeper_daemon_maintenance`; `supervisor` | |
| Maintenance run and hook: `maintenance_run`, `maintenance_linux`, `maintenance_state`, `maintenance_hook` (common and Linux kinds) | 4,484 | d | `hostkeeper_daemon_maintenance`; `hostkeeper_hook` (c), `toml` | `hostkeeper maintenance-hook <step>`: the OS maintenance hook. |
| macOS maintenance: `maintenance_macos`, `maintenance_mac`, `maintenance_mdm`, `maintenance_softwareupdate`, `maintenance_xcode`, `maintenance_plist`, `maintenance_account`, `maintenance_boot`, `maintenance_hook` (macOS kinds), `update_account`, `update_account_make`, `update_account_make_fake`, `xcode_clt`, `prerequisites` | 7,130 | d | `hostkeeper_daemon_maintenance` (kinds, collectors), `hostkeeper_daemon` (`mac_hook_host`), `hostkeeper_daemon_mac` (`update_account`, `xcode_clt`); `plist` (c), `macos_sys` (c), `supervisor` | Placed so that no package depends on one above it (H29). |
| Health core: `health_state`, `host_health`, `capacity`, `filesystems`, `hardware_sources`, `serial_baseline` | 2,147 | d | `hostkeeper_daemon_health`; `host_probe`, `libc` (b: `statvfs`) | |
| Linux hardware: `kernel_log`, `kernel_files`, `kernel_sources`, `rasdaemon`, `sqlite_read`, `smart`, `hwmon` | 4,299 | d | `hostkeeper_daemon_health`; `supervisor` | `sqlite_read` reads rasdaemon's database without a lock, so rasdaemon's writer is never held back (`sqlite_read.rs:1-22`); it stays hostkeeper code. |
| BMC and IPMI: `ipmi`, `bmc`, `sel`, `sel_source`, `sel_tables`, `sdr` | 1,815 | d | `hostkeeper_daemon_health`; `libc` (b: `ioctl`) | `ipmi-rs` today (`ipmi.rs:8,29`). |
| macOS hardware: `mac_health`, `mac_disk`, `mac_panic`, `mac_thermal`, `mac_capacity`, `mac_runs` | 1,925 | d | `hostkeeper_daemon_health`; `plist` (c), `macos_sys` (c) | Below `hostkeeper_daemon_mac` so the keeper needs no cycle (H29). |
| macOS platform: `adapters`, `mac`, `mac_config`, `mac_files`, `launchd_plist`, `auto_install`, `keep_awake`, `full_disk_access`, `remote_login_probe`, `line_process` | 2,329 | d | `hostkeeper_daemon_mac`; `hostkeeper_launchd`, `plist` (c) | `adapters` and `line_process` serve Linux too; they go to `hostkeeper_daemon` if the split asks. |
| SSH host setup: `ssh_host`, `ssh_host_mac`, `ssh_setup`, `ssh_files`, `ssh_effective`, `authorized_keys`, `operator_keys`, `login_account`, `mac_ssh` | 3,030 | d | `hostkeeper_daemon_ssh`; `libc` (b: the `*at` calls), `supervisor` (`sshd -t`) | The managed block of `authorized_keys` is a stored format (5.1). |
| Command line: `cli`, `local`, and `crates/hostkeeper` | 1,467 | d | `hostkeeper` (the binary), `hostkeeper_daemon`; `cli_flags` (c) | The local verbs `activate`, `pin`, `unpin`, `renew` stay: the break-glass runbook uses them. |
| `observer` | 299 | d | `hostkeeper_daemon`; `hostkeeper_observe` | |
| `testing` | 188 | d | tests of `hostkeeper_daemon` | |

**The other 30 crates, and `examples/hello`.** A crate with clearly separate parts has a row per part.

| Crate or part | Lines | Disp. | Goes to | Notes and evidence |
|---|---:|---|---|---|
| `hostkeeper-hook`: the contract (steps, params, exit codes, last line, the `next` table) | 1,053 | c | `hostkeeper_hook` (c) | The contract's own crate, which jobscheduler's agent already uses from git for its harness (section 2.4). |
| `hostkeeper-hook`: the conformance harness (feature `conformance`) | 1,676 | c | `hostkeeper_hook` (c), its module `conformance` | A service's tests import one package. |
| `hostkeeper-steps`: the engine (runner, record, resume, dead-man, force, artifact, seal, capture, launcher port) | 3,991 | d | `hostkeeper_steps`; `hostkeeper_hook` (c), `clock` (b), `sync` (b), `crypto` | |
| `hostkeeper-steps`: self-update, layout, prune, hand-over, bad versions | 1,523 | d | `hostkeeper_steps`; `libc` (b: link swap by `renameat`) | |
| `hostkeeper-steps`: the maintenance turn | 1,076 | d | `hostkeeper_steps` | |
| `hostkeeper-steps`: the systemd launcher | 540 | d | `hostkeeper_steps`; `supervisor` | `systemd-run --wait --collect --pipe` per step. |
| `hostkeeper-install`: core (registry, announce, lock, version directory) | 1,927 | d | `hostkeeper_install`; `libc` (b), `crypto` | |
| `hostkeeper-install`: the repository installer (apt) | 3,758 | d | `hostkeeper_install`; `supervisor` | |
| `hostkeeper-install`: the `macos-pkg` installer | 2,193 | d | `hostkeeper_install`; `plist` (c), `supervisor` | `pkgutil --check-signature` checks the signature. |
| `hostkeeper-package`: pinned fetch and stores | 1,982 | d | `hostkeeper_package`; `http_client` (b), `crypto`, `toml` | |
| `hostkeeper-package`: attestation (bundle, `gh`) | 631 | d | `hostkeeper_package`; `supervisor`, `crypto` | |
| `hostkeeper-placed` | 1,382 | d | `hostkeeper_placed`; `libc` (b), `json`, `hostkeeper_hook` (c: the unit readers) | `placed.json` keeps unknown keys on every write. |
| `hostkeeper-observe` | 2,174 | d | `hostkeeper_observe`; `supervisor`, `crypto`, `hostkeeper_hook` (c) | |
| `hostkeeper-link`: the heartbeat loop, orders, deferral, certificate source | 4,252 | d | `hostkeeper_link`; `clock` (b), `async_rt` (b) | |
| `hostkeeper-link`: transports (JSON and gRPC over mutual TLS, dial, reach) | 1,802 | d | `hostkeeper_link`; `http_client` (b), `grpc`, `net` (b) | The certificate pair is read again at every heartbeat. |
| `hostkeeper-link`: wire mappings | 1,031 | d | `hostkeeper_link`; `proto_codec` | |
| `hostkeeper-enroll`: enrollment and renewal core | 2,240 | d | `hostkeeper_enroll`; `crypto` (b: P-256 PKCS#8, PKCS#10) | |
| `hostkeeper-enroll`: gRPC client and certificate probe | 849 | d | `hostkeeper_enroll`; `grpc`, `http_core` (b) | |
| `hostkeeper-enroll`: host claims, Mac managed preferences | 502 | d | `hostkeeper_enroll`; `plist` (c) | |
| `hostkeeper-launchd`: `launchctl`, service manager, unit control | 1,671 | d | `hostkeeper_launchd`; `supervisor`, `hostkeeper_hook` (c) | |
| `hostkeeper-launchd`: plists, step launcher, process probe, boot id | 1,383 | d | `hostkeeper_launchd`; `plist` (c), `macos_sys` (c) | |
| `hostkeeper-openrc` | 917 | d | `hostkeeper_openrc`; `supervisor`, `sync` (b) | |
| `hostkeeper-wire`: heartbeat JSON, names, version | 2,463 | d | `hostkeeper_wire`; `json`, `containers` (b) | Two version grammars exist today (`hostkeeper-config/src/names.rs:58-65` and `src/version.rs:19` here); both stay, byte for byte. |
| `hostkeeper-wire`: certificate identity, secret files, operator keys, prerequisites | 774 | d | `hostkeeper_wire`; `crypto` (b), `libc` (b: the trusted open) | |
| `hostkeeper-release`: manifest, target, receipt, staged tree, grammars | 1,725 | d | `hostkeeper_release`; `proto_codec` | |
| `hostkeeper-release`: repository registry, keyring fingerprints, descriptor | 1,183 | d | `hostkeeper_release`; `crypto`, `json` | |
| `hostkeeper-config` | 1,623 | d | `hostkeeper_config`; `toml`, `libc` (b) | The strict loader of `hostkeeper.toml`: an unknown key is refused by name. |
| `hostkeeper-tls` | 610 | b | `http_core` (b); the reload glue in `hostkeeper_coordinator_api` | Its reload metrics have no caller outside tests. |
| `hostkeeper-console`: BMC power, boot device, Serial over LAN | 1,153 | d | `hostkeeper_console`; `supervisor` | |
| `hostkeeper-console`: sessions, operators and targets files, credential | 1,275 | d | `hostkeeper_console`; `toml`, `libc` (b) | |
| `hostkeeper-enrollment` | 6,256 | d | `hostkeeper_enrollment`; `crypto` (b: K47), `proto_codec`, `libc` (b) | The CA (ECDSA P-256, 7-day host certificates) and the durable store. |
| `hostkeeper-oidc` | 3,282 | d | `hostkeeper_oidc`; `jose`, `jwks`, `http_auth`, `http_client` | The claim rules for CI tokens and the spent-token store stay here. |
| `hostkeeper-proto` | 1,807 | d | `hostkeeper_proto`, generated by komira's `mojo_proto_library` from the same 25 `.proto` files (9,110 lines); the bounds checks of `maintenance.rs` and `health.rs` | The descriptor-set check and the generators stay Rust (section 1.2). |
| `hostkeeper-hk`: the generated API calls and the CLI core | 4,377 | d | `hostkeeper_hk`; `cli_flags` (c), `http_client` (b), `json` | |
| `hostkeeper-hk`: `ssh`, `ssh-proxy`, `ssh-revoke`, `ssh-status` | 1,522 | d | `hostkeeper_hk`; `grpc`, `supervisor`, `async_rt` (b) | Runs the operator's own `ssh` with the proxy as its stream. |
| `hostkeeper-hk`: `xcode add`, push, verify, farm check | 5,554 | d | `hostkeeper_hk`; `http_client` (b), `supervisor`, `crypto` | macOS only in use. |
| `hostkeeper-bootstrap` | 1,847 | d | `hostkeeper_bootstrap`; `plist` (c), `toml` (b: the writer), `cli_flags` (c) | The Mac's first install. |
| `hostkeeper-pxe` | 7,184 | d | `hostkeeper_pxe`; `async_rt` (b: UDP), `tar` (c), `compression`, `http_server`, `hostkeeper_hook` (c), `hostkeeper_package` | Drops to an unprivileged user after binding (K30's set-id calls). |
| `hostkeeper-pxe-packets` | 1,757 | d | `hostkeeper_pxe_packets` | Pure functions over bytes. |
| `hostkeeper-pxe-seed` | 1,485 | d | `hostkeeper_pxe_seed`; `encoding` | Pure text; goldens under `tests/golden/`. |
| `examples/hello` | 1,580 | d | `hello`; `http_server`, `hostkeeper_hook` (c), `cli_flags` (c) | The first Mojo service with a hook (step H5). |
| `hostkeeper-testkit` | 657 | d | `hostkeeper_testkit` (test package); `runtime_paths` | |
| `hostkeeper-contract` | 122 | e | — | A gate (Decision D7); since step H4 it starts the program under test by path (section 5.3). |
| `hostkeeper-privileged` | 1,340 | e | — | A gate; since step H4 each test takes the coordinator, the daemon and `pxe` by path (section 5.3). |
| `hostkeeper-ui-tests` | 1,698 | e | — | A gate, and the UI client's generator (Decision D12). |
| `hostkeeper-measure` | 3,230 | e | — | An operator's tool for the technical report; not shipped. |
| `coverage-gate` | 1,203 | e | — | The Cargo coverage gate; each Mojo package holds its own floor (rule T3). |
| `xtask`: `coordinator_update` and `src/bin/hostkeeper-coordinator-update.rs` (the shipped updater) | 2,855 | d | `hostkeeper_coordinator_update`; `cli_flags` (c), `http_client` (b), `tar` (c), `crypto`, `supervisor` | A static binary in the release (`artifacts.yml`). It shares `crate::release` with CI tooling today; in Mojo it is its own package, with a copy of the few release-contract names it reads, held to xtask's by one test. |
| `xtask`: `netinstall_report`, `db_backup` | 722 | d | `db-backup` to `hostkeeper_coordinator_update` (a second verb); `netinstall_report` stays Rust | `db-backup` is production code: the coordinator machine's backup unit runs it (`docs/deploy/coordinator/README.md`, "Backups"). |
| `xtask`: `release` | 12,520 | e | — | The release's verbs and checks: build tooling. Stays Rust; its static-link check (`release/package/elf.rs`) is unchanged (section 4). |
| `xtask`: `channels`, `repository` | 8,882 | e | — | Publishing the apt and rpm repositories: build tooling. |
| `xtask`: `mac_farm` | 2,167 | e | — | Cargo on a farm Mac; goes when the Mac programs build through Buck2. |
| `xtask`: `farm`, `install`, `debs`, `netboot_iso`, `mirrored`, `advisories` | 1,727 | e | — | CI helpers. They move to Zig as komira tools, not to Mojo (build tooling is Zig). |
| `xtask`: `main`, `lib`, `stamp`, `testdir`, and `build.rs` (38) | 728 | e | — | |
| `ui/` (not Rust: 18,842 lines of HTML, CSS and JavaScript without `ui/vendor` and the generated `ui/gen`) | — | e | served by `hostkeeper_coordinator_api` | Unchanged (Decision D11). |

**Counts of the rows above (main letter).** 106 rows: 32 for the coordinator, 19 for the daemon, and 55 for the other
crates and their parts (with `examples/hello` and `ui/`).

| Letter | Coordinator | Daemon | Other | All |
|---|---:|---:|---:|---:|
| (a) reused as is | 0 | 0 | 0 | **0** |
| (b) extended | 2 | 0 | 1 | **3** |
| (c) new komira package | 3 | 0 | 2 | **5** |
| (d) hostkeeper-only Mojo | 26 | 19 | 41 | **86** |
| (e) dropped or kept Rust | 1 | 0 | 11 | **12** |

The main letter is the unit's own fate: most (d) rows use komira packages too, and their "goes to" cell names them.

### 2.3 The hostkeeper Mojo packages

The Mojo code of this repository goes under `src/`, one package per layer, as on the sibling pages. Each package has a
README with examples that run as tests, a BUCK file and its own coverage floor. This is a starting list; a step may split
a package. The layering of `crates/xtask/tests/layering` carries over: the pure packages read no clock and open no
socket; `hostkeeper_config` and the hook package depend on no other hostkeeper package, and `hostkeeper_release`, as
the Rust crate does, on `hostkeeper_config` and `hostkeeper_proto` alone.

| Layer | Packages |
|---|---|
| pure | `hostkeeper_proto`, `hostkeeper_wire`, `hostkeeper_release`, `hostkeeper_config`, `hostkeeper_decide`, `hostkeeper_pxe_packets`, `hostkeeper_pxe_seed` |
| host | `hostkeeper_steps`, `hostkeeper_install`, `hostkeeper_package`, `hostkeeper_placed`, `hostkeeper_observe`, `hostkeeper_link`, `hostkeeper_enroll`, `hostkeeper_launchd`, `hostkeeper_openrc` |
| daemon | `hostkeeper_daemon`, `hostkeeper_daemon_health`, `hostkeeper_daemon_maintenance`, `hostkeeper_daemon_ssh`, `hostkeeper_daemon_mac` |
| coordinator | `hostkeeper_enrollment`, `hostkeeper_oidc`, `hostkeeper_console`, `hostkeeper_coordinator_store`, `hostkeeper_coordinator_fleet`, `hostkeeper_coordinator_groups`, `hostkeeper_coordinator_api`, `hostkeeper_coordinator_enrollment`, `hostkeeper_coordinator_ssh`, `hostkeeper_coordinator_console`, `hostkeeper_coordinator_alerts`, `hostkeeper_coordinator_maintenance`, `hostkeeper_coordinator_xcode`, `hostkeeper_coordinator` |
| tools | `hostkeeper_hk`, `hostkeeper_pxe`, `hostkeeper_bootstrap`, `hostkeeper_coordinator_update` |
| app | the binaries `hostkeeper_bin`, `hostkeeper_coordinator_bin`, `hk_bin`, `pxe_bin`, `hostkeeper_bootstrap_bin`, `hostkeeper_coordinator_update_bin`, and `hello` under `examples/`: each `main` forwards to its library (rule T4); the program names do not change |
| test | `hostkeeper_testkit` |

The Mojo rules of komira (M1 to M16) apply to all of this code and to every komira package above:

- no pointer type in a public signature (M1);
- a `# SAFETY:` comment on every `UnsafePointer` (M3), and no wildcard origins outside FFI internals (M4);
- FFI only in the module that owns the resource (M9): files and sockets in `libc` and `async_rt`, Darwin calls in
  `macos_sys`, children in `supervisor`, `/dev/ipmi0` behind `libc`'s `ioctl` wrapper, each behind a safe function with
  an `# FFI-BOUNDARY:` comment;
- `ParallelDispatch` and `fork_join_shared`, never stdlib `parallelize` (M7);
- `.mojoc` packages, with `deps` as the full transitive closure (M11);
- movable-only values in `Slab` or behind `OwnedPointer` (M14);
- files under 1000 lines (M15): the large modules of the store and the executor are split as they are ported.

### 2.4 Choices, and why

- **`hostkeeper_hook` is built from this repository's `crates/hostkeeper-hook`, not from jobscheduler's copy.**
  jobscheduler's page plans the package (K26) from `crates/js-update-hook`, the service side. But the contract's own
  crate is here: `js-update-hook` writes its last line "in the shape the contract's own crate reads" (its `report.rs`),
  and jobscheduler's agent already depends on `hostkeeper-hook` from git for the harness. The harness needs the updater
  side (the `next` table) to drive its cases, so the whole crate moves, and K46 adds the updater side and the harness
  to K26's service side. One byte difference must be settled by a golden in both directions: jobscheduler's writer
  always prints `reversible`, this crate prints it only when it is stated or false (`crates/hostkeeper-hook/src/line.rs`),
  and `next` reads the two differently for a cleanup.
- **The unit readers go to `hostkeeper_hook` too.** `systemctl show` and `launchctl print` are read on both sides today
  (the placer, the observer and the launchd crate here; `SystemUnits` and `LaunchUnits` in jobscheduler's crate). One
  module that reads the union of both property sets is imported by all of them.
- **`plist` is a package.** jobscheduler's page chose about 30 lines over `xml` and no package. hostkeeper reads plists in
  seven crates, binary ones too (managed preferences may be either, `crates/hostkeeper-enroll/src/managed.rs:8`), and
  writes them. Two users with a binary reader make it a package.
- **No runtime protobuf reflection.** The coordinator's `releases.rs` and the daemon's `target.rs` read JSON through
  prost-reflect's dynamic messages today. In Mojo they use the generated types of `hostkeeper.release.v1`. `target.json`
  is sealed as written, so each side only has to read the other's output, not write identical bytes (section 5.1).
- **The SSH client is new code, not a spawned `ssh`.** The coordinator's image is distroless (`packaging/container/Dockerfile`),
  with no `ssh` program, and the terminal must check the host key pin before any credential. The new code is the protocol,
  not cryptography: section 2.5. The tunnel itself carries
  bytes and needs no SSH code; `hk ssh` keeps running the operator's own `ssh`.
- **The rasdaemon reader stays.** komira's `db_sqlite` would take read locks on a database another process writes, which
  holds that writer back; the Rust reader takes none on purpose.
- **The gates stay Rust.** They are the one oracle that both builds face (Decision D7).

### 2.5 Cryptography: wrapped, not written

No cryptographic code is written in Mojo (Decision D15). Every primitive hostkeeper needs is an existing audited C
library, called through FFI only in the module that owns it, komira's `crypto` (rule M9), behind a safe function that
takes and returns values (rule M1), with an `# FFI-BOUNDARY:` comment on each call. komira already works this way: `crypto`
calls aws-lc 1.39.0, which the package `awslc` vendors as one static archive (komira `crypto/mopm.toml`,
`awslc/README.md`, `crypto/src/crypto/internal/asm/`). What the new packages write is encoding and protocol, never a
primitive.

| Primitive | Used by | Library | State in komira |
|---|---|---|---|
| Ed25519 (sign, verify) | `ssh_keys` (K52), `ssh_client` (K53), the coordinator's SSH CA | aws-lc (`ED25519_sign`, `ED25519_verify`) | wrapped in `crypto` today (`internal/asm/ed25519_ffi.mojo`) |
| X25519, for the key exchange `curve25519-sha256` | `ssh_client` (K53) | aws-lc (`X25519`) | wrapped in `crypto` today (`x25519.mojo`) |
| SHA-256, for the exchange hash, the key derivation of RFC 4253 section 7.2 and the `SHA256:` fingerprints | `ssh_client`, `ssh_keys` | aws-lc | wrapped in `crypto` today |
| AES-256-GCM, the SSH cipher (the RFC 5647 construction, as OpenSSH offers it) | `ssh_client` (K53) | aws-lc (`EVP_AEAD`) | wrapped in `crypto` today (`internal/asm/aes_gcm_ffi.mojo`) |
| X.509 and PKCS#10 building, parsing and signing; P-256 keys in SEC1 and PKCS#8 PEM; ECDSA P-256 | `hostkeeper_enrollment`, `hostkeeper_enroll` (K47) | aws-lc (`X509`, `X509_REQ`, `X509_sign`, `X509_REQ_verify`, `EVP_PKEY`, the PEM and PKCS#8 routines; the DER is written by aws-lc's own encoders) | ECDSA P-256 wrapped today; the X.509 and PEM code is compiled into `awslc` already (komira `third_party/aws-lc/files.bzl`), and K47 adds the safe functions in `crypto` |
| Argon2id | `password` (K48), the coordinator's login | libsodium (`crypto_pwhash_argon2id_str_verify`, `crypto_pwhash_str_alg`), which has had an independent public security audit; aws-lc has no Argon2 (`grep -ci argon third_party/aws-lc/files.bzl` in komira: 0) | not in komira: K48 vendors libsodium's `crypto_pwhash` sources into `crypto`'s native build, as `crypto` already builds its own C (pinned by url, sha256 and size, symbols renamed, ISC licence); no new komira package; open question 14 |

**The SSH transport stays minimal.** `ssh_client` speaks one key exchange (`curve25519-sha256`, RFC 8731), one cipher
(AES-256-GCM, whose tag is the MAC, so no separate MAC is negotiated), one host key type and one user key type
(`ssh-ed25519`, the user's key carried in an Ed25519 certificate), and no compression. It offers nothing else and refuses
by name a server that offers none of these. OpenSSH's server offers all of them in its default configuration (the
unsuffixed name `curve25519-sha256` since its release 7.4), and hostkeeper's setup of `sshd` restricts none of them
(`crates/hostkeeper-daemon/src/ssh_setup.rs` sets up trust of the CA only). This is narrower than the Rust client
(`russh`, `crates/hostkeeper-coordinator/src/ssh_client.rs`), which accepts other host key types: the operator pins a
host's Ed25519 key, and a pin of another type is refused by name. Its own code is the packet format, the transport and channel messages and the order of the hash calls of RFC 4253 section
7.2; a second cipher, key exchange or key type is a change to this page first.

## 3. Threads and I/O on komira's runtime

### 3.1 Today

These counts come from `grep -rn 'Builder::new_multi_thread\|Builder::new_current_thread\|thread::spawn\|thread::Builder\|spawn_blocking'`
over the production code of each crate. They are read from the code, not measured on a running host.

- **The daemon** runs one tokio runtime with its defaults (`crates/hostkeeper-daemon/src/cli.rs:405`): as many workers as
  CPUs and a blocking pool that can grow to tokio's cap. Besides it, threads start per event: one per watched run
  (`watchers.rs:92`), a deadline watchdog per child (`line_process.rs:67`), a reader per observed command
  (`hostkeeper-observe/src/command.rs:83`), pipe threads per `launchctl` call (`hostkeeper-launchd/src/launchctl.rs:138`),
  the dead-man (`hostkeeper-steps/src/deadman.rs:192`), and a thread per DNS lookup of the coordinator
  (`hostkeeper-link/src/dial.rs:84`). The link and the enroller each build a small current-thread runtime to block on
  (`hostkeeper-link/src/grpc.rs:131`, `hostkeeper-enroll/src/grpc.rs:133`). Nothing is bounded: the thread count follows
  the services and the children.
- **The coordinator** runs one tokio runtime with its defaults (`crates/hostkeeper-coordinator/src/config.rs:940`). About
  40 `spawn_blocking` sites send store calls, password hashing (`login.rs:195,216`), the periodic jobs (`jobs.rs:105,119`)
  and file reloads (`listen.rs:657-677`) to the blocking pool, which no code bounds (`grep -rn max_blocking_threads crates`:
  none). The Postgres store has its own threads: one per pooled session (`--database-pool`, `store/postgres/pool.rs:1-3`),
  one that opens the store and one that beats the instance row (`store/postgres/mod.rs:423,469`). Each console session
  starts a reader and a writer thread for its `ipmitool` child (`console/ipmitool.rs:141,169`).
- **`pxe`** runs one tokio runtime with its defaults for HTTP, DHCP and TFTP (`crates/hostkeeper-pxe/src/serve.rs:199-204`).

### 3.2 In Mojo: fixed lanes, sized at start

Every thread belongs to one lane. Each lane has a fixed size, set at start, written to the start line, and checked
against `host_probe`. No lane grows. A full queue is back-pressure: the caller waits, or gets the refusal it gets today.
Every program runs on komira's work-stealing runtime (step K24), because each shares its host: the daemon with the
services it runs (and with the jobs, on a build host), the coordinator with its container's neighbours.

No lane size is a new key or a new flag (Decision D9). A size that has a flag today keeps it; every other size is a
constant of the release.

**The daemon.**

| Lane | Size | Runs | Never does |
|---|---|---|---|
| Workers (work-stealing runtime) | 2 | the heartbeat link and its gRPC client, enrollment and renewal, the health-URL probes of the observer, the coordinator's address lookups (on the file lane), the private mirror, timers | a blocking call on a file or a child |
| Executor | 1 | the orders, one at a time under the service lock and the global step lock, as today | wait on the network |
| Children | 4 | every child through `supervisor`, with its deadline and output cap: a hook step's `systemd-run --wait`, `apt-get`, `dpkg`, `launchctl`, `ipmitool`, `smartctl`, `sshd -t`, `gh` | |
| Dead-man | 1 | the deadline of the running step, read from the step record | |
| File | 2 | state writes with `fsync`, the tree digest and the seal, the kernel log, rasdaemon's file, `resolve_host` | wait on the network |
| Maintenance | 1 | the maintenance sequencer | |

A child is waited on through its process descriptor on the reactor, as `supervisor` already does, not by a thread per
child. The daemon then has a fixed set of 11 threads, independent of the number of services and children (inferred
from the table; the unit's `MemoryMin=640M` stays).

**The coordinator.**

| Lane | Size | Runs | Never does |
|---|---|---|---|
| Workers (work-stealing runtime) | the CPUs the process may use, from `host_probe`, as tokio's default today | the three listeners and their connections, the gRPC services, the gateway, the WebSocket streams, the SSH tunnels, the alerts loop, timers | a store call, a hash |
| Store | `--database-pool`, one Postgres session per thread, as today | every store call, in the caller's order; the shared fence lock and the row locks are per session (`store/postgres/writer.rs:43`), so this lane is never a general pool | wait on anything but its database |
| Instance | 1 | the `instances` row's beat | |
| Periodic jobs | 1 | claims and runs the periodic jobs from the database | |
| Password | 2 | Argon2id hashing and verification, behind the login limiter, with a deadline for the caller | |
| Console | 2 per console session, up to the console's session cap | the pipes of each `ipmitool` child | |
| File | 4 | the Xcode store's reads and writes, the UI's files, the reloads of the TLS files, tokens and operator keys | |

**`pxe`.** Since step H27: one listener thread for each socket (DHCP, proxyDHCP, TFTP and HTTP), each waiting on its
socket and the run's stop, and a fixed lane of 16 worker threads made at start (`serve_pool.mojo`): a datagram, a TFTP
transfer or an HTTP connection is one job, and a job that finds no idle worker is dropped, as a full socket queue drops
a datagram. A transfer holds its worker to its end, so the lane is sized for the transfers in flight, not for the CPUs.
The boot sets are read on the job's own worker, from the descriptors checked against their seal at start.

### 3.3 Memory

No program adds a memory limit of its own. The daemon keeps the unit's `MemoryMin=640M`
and `OOMScoreAdjust=-900`. Its buffers are bounded by its lanes: a child's output by `supervisor`'s cap, a download by a
size-limited sink that hashes as it writes. The coordinator holds what its sessions, connections and the Xcode upload in
flight hold, each bounded by a value at start.

## 4. The build

The same answer as tierstore's page, section 4, which its step T0 proved. This page does not design a second one:

1. komira is a git external cell, pinned by commit (`[external_cell_komira] commit_hash`), named `komira`.
2. hostkeeper's Mojo packages load komira's rules (`@komira//tools/build/mojo:defs.bzl`: `mojo_library`, `mojo_binary`,
   `mojo_test`) and name komira packages in `deps`.
3. hostkeeper pins buildrules at a commit whose Mojo and mopm rules are the ones komira builds with (below).
4. `toolchains/BUCK` calls `komira_toolchains()` beside buildrules' `rust_toolchains` (komira's Rust toolchain is
   `:komira_rust`, so `:rust` stays buildrules'); one target platform is also the one execution platform, so the Rust
   and the Mojo targets run on the same workers.
5. Step H0 proves it with one package that depends on `komira//src/json:json`.

**What step H0 settled.** komira was pinned at the commit tierstore pins (step H1 moved it: below), and `toolchains/mojo_pins.bzl` and
`mopm_pins.bzl` are komira's files of `tools/build/cells/toolchains/` at that commit, byte for byte. buildrules stays at
this repository's pin: komira's own `.buckconfig` pins an ancestor of it, only the root's pin is read, and it is the
pin tierstore builds the same komira commit with as far as `rules/mojo`, `rules/mopm` and `rules/platforms.bzl` go
(`git diff` of the two pins over those paths is empty). Every cell is configured for `hostkeeper//platforms:linux_x86_64`,
which carries buildrules' constraints and the prelude's and is the configuration of the one execution platform. The first
package is `src/hostkeeper_wire`, seeded with the port of `crates/hostkeeper-wire/src/names.rs` (the role name's JSON form
is read and written with komira's `json`); step H2 ports the rest of the crate into it. The root `BUCK`'s `//:mojo` lists
every Mojo package, and the farm lane (`farm.yml`) builds it beside `//:ci` on every pull request from a branch of this
repository.

**What step H2 settled.** komira is pinned at a later commit of its main, the first whose `libc` holds the trusted
open (K57); `mojo_pins.bzl` and `mopm_pins.bzl` are unchanged at that commit. `src/hostkeeper_wire` holds every module
of `crates/hostkeeper-wire`, with each Rust test ported. Its JSON is held both ways to one fixture,
`crates/hostkeeper-wire/tests/fixtures/wire_json.txt`: the Rust test `tests/json_fixtures.rs` and the Mojo test
`test_wire_fixtures.mojo` read each heartbeat, answer and reply in it and write the same bytes, refuse the same inputs,
and drop the same facts in `read_heartbeat`. The Mojo test `test_recorded_json.mojo` also reads every heartbeat and
answer of the coordinator's recorded sequences and its two answer goldens. An error the Rust crate words itself has the
same words; where serde makes the error (a wrong JSON type, a missing or unknown field), the Mojo text is serde's words
without its line and column, and the tests compare those by prefix, as the Rust tests do. serde's other spellings are read
as serde reads them: a struct from a JSON array (its fields in their declared order, a missing one its default when it
has one) and a unit variant from `{"variant":null}`. Rust's `BTreeMap`s of an answer and a
heartbeat are sorted lists. The package has its own `{:?}` text for strings and lists, because the Rust crate depends on
no other crate of this repository. A secret file is opened with komira's `open_trusted` and read up to the size the
fstat of its descriptor gives; a read that fails after the open is `uncategorized error`, because Mojo's read gives no
errno. A certificate's IP subjectAltNames are kept as their 4 or 16 bytes, and an error of komira's certificate parser
follows the Rust prefix with komira's own words.

**What step H5 settled.** komira is pinned at a later commit of its main, the first that holds `cli_flags` (K25) and
`hostkeeper_hook` with its conformance harness (K26, K46); its Mojo and mopm pins are the same bytes as at H0's commit.
The Mojo hello is the package `examples/hello/mojo` (`hello_lib`, imported as `hello`) and the program
`//examples/hello/mojo:hello`, beside the Rust hello, which is unchanged: a directory under `examples/` without a
`Cargo.toml` would break the workspace's `examples/*` members. Its tests run komira's conformance harness against the hook
in the test's own process, on fake units and a fake server (`hello/fakes.mojo`). The privileged run's test of hello on
Linux (`crates/hostkeeper-privileged/tests/hello_linux.rs`) installs, updates and rolls back the program its `hello`
role names (H4's programs by path), by default the Rust build: the privileged jobs build with cargo alone and may not
reach the farm (rule B10 of this repository), so the Mojo program takes the role only where `programs.toml` names a
farm-built copy. That run is `//examples/hello/mojo:hello_vm`, part of `//:blackbox`, which a release waits for, where
the farm books VMs (the organisation's variable `FARM_VM_PROPERTIES`; while it is unset, and in blackbox.yml's farm-down
mode for a farm outage, the suite tests the contract suites alone): the same
three scenarios (`tests/linux_hello/`, run by `tests/hello_vm.rs`), as root in a VM of the farm, with the shipped
`hostkeeper`, the Mojo test build `hello_e2e` (`hello/packaged.mojo`: hello serving the version of the file `version`
beside it, as `hello-e2e` does for the Rust build) and a programs file beside the test binary (docs/farm.md). Until K60,
the Mojo program is a dynamic glibc program with its libraries in `lib/` beside it, which the test's `.deb` of hello
installs at `usr/lib/hello/lib/`.

The Cargo workspace and the Mojo packages build side by side until the last Rust crate is deleted. Cargo stays the build of
record for the Rust crates (`docs/farm.md`); the Mojo packages build only through Buck2. A pull request builds and tests on
Linux x86_64 only (rule B9 of this repository); the macOS packages build and test in the release's beta stage, as the
macOS Rust code does today.

**Four differences from tierstore.**

- **Static programs.** The release builds `hostkeeper`, `pxe`, `hk`, the updater and the coordinator's tarball as static
  musl programs, and `cargo xtask release check-linux-pkg` refuses a package that holds a program with a program
  interpreter or a `NEEDED` entry (`crates/xtask/src/release/package/elf.rs`). That is what lets one daemon package run on
  every Linux the farm has, Alpine's musl included (`packaging/alpine/hostkeeper.initd`), and lets the self-update copy
  one file (section 5.4). komira's binaries link dynamically against glibc 2.34 and komira's shared libraries
  (`docs/design/native_packaging.md`, "glibc floor"). So step K60 adds a static link mode to `mojo_binary`, and no
  program that ships static today ships as Mojo before it lands. The rule is not weakened (rule T7). Only the coordinator's
  container image may carry libraries beside its program, because its base is ours (open question 1).
- **The SBOM.** The release publishes a CycloneDX file per program, made by `cargo cyclonedx` today. Step K61 makes one
  from the Buck2 graph of a `mojo_binary`, with the same asset name.
- **Coverage.** `coverage-gate` judges the Rust crates from Cargo's coverage. Each Mojo package keeps its own floor of
  99% lines and 99% branches through komira's coverage rules (rule T3); no shared census is added.
- **Generated code.** komira's `mojo_proto_library` generates `hostkeeper_proto` from `crates/hostkeeper-proto/proto`,
  which stays the one source. The `hk` command table and the UI's client stay generated by the Rust generators, checked
  in, with their freshness tests (Decision D12).

**What step H1 settled.** komira is pinned at a later commit of its main, whose `mojo_proto_library` builds its
plugin with komira's own Rust toolchain, `:komira_rust`, beside buildrules' `:rust`, and takes `.proto` files of
another package, `strip_import_prefix`, `module_names` and `messages_only`; `mojo_pins.bzl` and `mopm_pins.bzl` are
unchanged at that commit, and its buildrules pin is the one above. `src/hostkeeper_proto` is one `mojo_proto_library`
whose `srcs` are labels of `crates/hostkeeper-proto`'s files (`export_file`s named by their paths there), with
`strip_import_prefix = "proto"`, so the `.proto` files stay where the Rust crate compiles them. It generates the files
the Rust crate generates code from (`build.rs`: `FILES` less `FROZEN`), less `hostkeeper/options.proto`, which, like
`buildrules/mcp/options.proto`, declares options only: the plugin refuses a file it would write nothing for, so both are
staged for protoc by a `proto_srcs` in `proto_deps` and not generated. `messages_only = True`: the messages and enums,
without the service clients, so the package needs only `proto_codec`'s closure and stays pure; the services are written
over komira's gRPC runtime in the steps that port them. The two `maintenance.proto` files are the modules
`agent_maintenance` and `operator_maintenance` of the flat package (`module_names`). Nothing generated is committed:
the plugin runs in the build and the package is compiled from its output, as is `src/hostkeeper_enrollment_store`'s
(step H10). The heartbeat and the answer
are held to the bytes prost writes by one fixture, `crates/hostkeeper-proto/tests/fixtures/agent_wire.hex`, read by the
Rust and the Mojo tests.

The pinned komira writes the field `class` (of `UpdateResult` and `ConsoleProbeFinding`), a Mojo keyword, as `class_`,
the spelling it gives the keywords it escapes (`Order.try_`, `Order.abort_`), and its `proto_codec` reads the maps of
strings to `uint64` and `uint32` (`ServiceBeat.step_secs`, `HeartbeatResponse.halt_generations` and three maps of the
operator API) that the generated code calls.

**What step H3 settled.** `src/hostkeeper_config` and `src/hostkeeper_release` port the two crates as they are on main,
module for module, each error a struct with a kind and the Rust crate's text word for word (its `{:?}` written by
`hostkeeper_config.debug_str`, which escapes as Rust does in ASCII and the C1 controls and writes every other character
as itself, where Rust escapes the ones it deems unprintable). Reading `hostkeeper.toml` from disk (`trust.rs`: the owner and mode check, and
`DaemonConfig::load`) is not ported yet: it needs komira's trusted open (K57), and comes with the first step after it;
`DaemonConfig.parse` reads the text, with every refusal of `daemon.rs` but those of reading the file. A text that is not
TOML is refused with komira `toml`'s message after the same prefix and line, and a descriptor that is not JSON with
komira `json`'s. The hashes of the keyring fingerprints and of a repository set's digest are komira `crypto`'s. The
release tests' fixtures (`support.rs`, `real.rs`) are the test-only package `src/hostkeeper_testkit`, which the release
package names in `test_deps`.

**What step H7 settled.** komira is pinned at a later commit of its main, whose `crypto` issues certificates over
aws-lc (K47) and whose `http_client` has its K31 additions; `mojo_pins.bzl` and `mopm_pins.bzl` are unchanged at that
commit. `src/hostkeeper_enrollment` ports the `names`, `validity` and `ca` modules of `crates/hostkeeper-enrollment`.
The durable store (`enroll`, with its `Records` port) moves with step H10, whose tests are its cases (approval, nonces,
renewal); its file records (`FileRecords`, `fs`) are the file store the Mojo coordinator does not serve (Decision D5).
As in H3, nothing reads a file before komira's trusted open (K57): `Ca.load` takes the bytes of the CA's key and
certificate files with their paths, holding them to `Ca::open`'s checks after the read, and `Ca.make` gives the bytes
`Ca::init` writes. One thing of the Rust certificates is not in the Mojo ones, because komira's
`CertificateTemplate` does not write it: the subject and authority key identifiers that rcgen adds (no reader of a
host or server certificate needs them for a chain of one CA). `issue_server` takes the DNS names and the IP addresses
of the server certificate, as the Rust one does (komira's template names IP addresses since komira-ai/komira#2980). The CA fixtures in
`crates/hostkeeper-enrollment/tests/fixtures/ca` were written by the Rust crate, which holds them to what it writes
(`tests/reads.rs`); the Mojo tests load that CA and compare the certificates they issue with the Rust ones field by
field. `src/hostkeeper_oidc` ports `crates/hostkeeper-oidc` with every refusal's name and text; it is synchronous (a
caller that shares one verifier serializes its calls), so the Rust tests of a key fetch running beside a verification
have no counterpart. Its production document getter is komira's `http_client` over TLS (komira's bundled roots for
`Roots.System`, a given PEM file for `Roots.Given`), tested on loopback; a token header or payload with a key written
twice is refused as not JSON (komira's `json` refuses duplicate keys, where serde keeps the last). Its tests' issuer (three RSA keys, their key set and tokens) is a module of the test-only
`hostkeeper_testkit`.

**What step H26 settled.** `src/hostkeeper_coordinator_update` ports the coordinator's updater
(`crates/xtask/src/coordinator_update`, `src/bin/hostkeeper-coordinator-update.rs`) as it is on main, step for step,
with its report lines and error texts word for word. `db-backup` (`crates/xtask/src/db_backup.rs`) is the program's
second verb (open question 11). The program, `:hostkeeper_coordinator_update_bin`, is dynamic: K60's static link refuses
a closure with C libraries, and this one has aws-lc and s2n (komira's `crypto` and `http_core`). A release keeps
shipping the static Rust program and the units keep running it; the switch is a later step. The package keeps its own
copy of the release contract's names, and a test reads them from `crates/xtask/src/release/contract.rs`. rename(2),
chmod(2) and usleep(3) are the package's own external calls in one module, as komira's `log` declares rename(2): no
std or komira function offers them. A child process (`curl`, `gh`, the dump command) runs through komira's
`supervisor`, bounded in time and output where the Rust waits without a bound. The list and downloads from GitHub go
over komira's `http_client`, trusting only `--ca-bundle`, with redirects followed by hand (at most five, https only).
Where only a library's own message differs (an operating-system error, komira `json`'s parse message), the tests pin
the Mojo text.

**What step H28 settled.** komira is pinned at a later commit of its main, the first whose `http_client` takes a trust it
is given (`TlsTrust`, K31); the buildrules pin stays where it was (komira's own is later, at a commit whose engine
tests name a cell that only buildrules' checkout has), and `mojo_pins.bzl` and `mopm_pins.bzl` are unchanged at that
commit.
`src/hostkeeper_hk` ports the gateway calls of `crates/hostkeeper-hk` and `hk settings`: the command line at its three
levels, the global and field flags with every usage error, the request body, the credential (a token file only its
owner may read, stdin, or the GitHub Actions runner's ID token, which the program asks trusting komira's bundled public
roots, as question 12 of section 8 recommends), the POST, a refusal and the probe of an older coordinator, the help,
and the settings file.
The verbs that are not gateway calls are not ported: the ssh commands need komira's gRPC client streams, and the Xcode
verbs, `tailnet-wait` and `releases wait` come after them; each is refused by name, exit 1, and its `--help` prints the
Rust help where that is a text of `help.rs`. The command tables are data that the Rust generator writes (Decision
D12): `crates/hostkeeper-proto/src/ctl_mojo.rs` writes `commands*.mojo` from the real table and
`fixture_commands*.mojo` from the fixture table of the Rust tests, cut into parts under the thousand lines of M15, and
`cargo test -p hostkeeper-hk --test cli mojo_table` holds the committed files to it. The help is held, byte for byte, to
the Rust golden files (`crates/hostkeeper-hk/tests/golden`). The program `hk` (`//src/hostkeeper_hk:hk`) is an ordinary
dynamic program, like the Mojo hello: komira's static programs (K60) refuse a closure with C libraries, and
`http_client` reaches s2n and aws-lc. The test-only package `src/hostkeeper_hk_e2e` runs that program as a child
process: a package of its own, as komira's `komira_sql_shell_e2e` is, because a test of `hostkeeper_hk` that ran a
program built from it would make the library depend on itself.
`http_client` dials TCP within its own fixed bound, so `--timeout-secs` bounds the
TLS handshake (at most a day, the longest budget komira's TLS connector takes) and the whole call, where the Rust `hk`
bounds the TCP connect and the call. `http_client` dials IPv4 alone, so an endpoint that is an IPv6 address, or a name
with no IPv4 address, is accepted as the Rust `hk` accepts it and then not answered; that waits for an IPv6 dial in
komira (K55). An error of a system call is said as Rust says an `io::Error`, `<strerror text> (os error <n>)`.

**What step H6 settled.** `src/hostkeeper_decide` ports the decision (`decide`, `install_order`, `orderable`,
`group_scope`) and the update plans (`stages`, `canary`, `bake`, `plan_memo`, and the parts of `rollouts` and
`group_rollouts` that read where a plan stands) as they are on main, with every rule in the Rust order. It also holds,
as plain data, the model they read: the fleet state with the effects of a heartbeat on the orders, the bakes and the
deferrals (`fleet`, `fleet_orders`, `fleet_groups`, `defer`, `silent`, `failed_hosts`, `live`, `queue`), the services
of the rollout file read with komira's `toml`, the desired state, the picks, the marks and holds, the moves and the halt
scope. The rest of the fleet row (the views, the waits, the retries, autoretry and the shared store), the operator
calls, the proto mapping, the ops store and the readers of files come with steps H8, H9 and H11; so does
`group_decision_support`, which is a test rig. `plan_memo` is ported without its cache: it only saves work. A time is
an `Int` count of seconds, which every `Duration` of this closure is, with the saturating arithmetic of the Rust kept
explicitly. The Rust maps are sorted lists (`SMap`, `SSet`) that iterate in the order a `BTreeMap` does, not
`containers`' `SortedMap`, whose capacity is fixed when it is made. The tests read the expected lines of
`decide_golden_tests.rs` from that file, byte for byte, and replay the recorded sequences through
`read_heartbeat`, `record_in` and `decide_in`. Every heartbeat answer recorded there is `nothing`, because a version
set by the desired-state call keeps no release, so the replay holds only that side; the orders, stages, bakes, canaries
and slots are held by the ported unit tests. A refusal of the rollout file or the desired state has the Rust text
without the frame of line and column that the `toml` crate and serde put around it.

**What step H16 settled.** The komira pin is step H2's: its commit holds everything this step stands on (K3's manual
clock, K28's timed wait, K46's `hostkeeper_hook`, K57's `libc`), and `mojo_pins.bzl` and `mopm_pins.bzl` are unchanged.
`src/hostkeeper_steps` ports `crates/hostkeeper-steps` as it is on main: the runner with its verify and rollback windows,
the step record (its JSON written as serde_json's pretty bytes and read as serde reads it, unknown keys kept by being
ignored), its store with the lock and the durable write, resume, the force journal, the dead-man, the staged tree with
its digest (docs/tree-digest.md) and the seal, the layout of versions with its links, the self-update and its
settlement, the hand-over, the list of bad versions, prune, and the port a step is run through (`StepLauncher`) with
the capture of a hook's output and the ceiling of a `prepare`. The maintenance turn (step H22) and the systemd launcher
(steps H19 and H20) were not ported here, nor their tests; `unit_name` is. The record fixtures of the Rust tests
(`crates/hostkeeper-steps/tests/fixtures`) are read by the Mojo tests and written back byte for byte. Where Rust hands
a closure (the record store's crash and write seams, the runner's switch and built-in steps, the settlement's
`before_confirm`, the owner of a path, prune's `at`), the port takes a trait or a value, and every port is a type
parameter. `Finished` sits in the record's module, and the self-update's error in the layout's, as Mojo has no cyclic
imports. The dead-man has no `spawn`, since komira has no thread handle at this commit: its caller gives it a thread.
`at_start` only decides a hand-over; the daemon makes the `execve`. A directory entry whose name is not UTF-8 is refused
with its directory by komira's `dir_walk`, where Rust's prune skips it; that one Rust case is not ported.

**What step H17 settled.** The komira pin is step H2's, as for step H16. `src/hostkeeper_placed`,
`src/hostkeeper_package` and `src/hostkeeper_install` port `crates/hostkeeper-placed`, `crates/hostkeeper-package` and
`crates/hostkeeper-install` as they are on main, but the macOS installer (`macos_pkg/`) and `mac_verify`, which are
step H29's, with their tests. `placed.json` (schema 1) is read as serde reads it and written as serde_json's pretty
bytes, its unknown keys kept and sorted as the Rust `BTreeMap` sorts them; the fixture
`crates/hostkeeper-placed/tests/fixtures/unknown-keys` is saved back byte for byte by both builds
(`crates/hostkeeper-placed/tests/fixtures.rs` and `test_store_fixtures.mojo`). A record of a wrong shape is refused with
serde's message without its ` at line L column C`, and text that is not JSON with komira's parse message; a number is
written back with the text it was read with (`1.50` stays `1.50`, where serde_json writes `1.5`). The fetch streams the body from komira's `http_client` and refuses
it past the size limit without holding it whole; TLS trusts only the roots it is given; the digests and base64 are
komira's (Decision D15). `http_client` dials TCP within its own fixed bound, so the connect timeout bounds the TLS
handshake, as for `hk` (step H28). The scripted `apt-get` of the Rust tests (`crates/hostkeeper-install/tests/apt`)
is the module `fakes_apt` and its parts. Where Rust hands a closure (the fill of a version tree, the same-check, the
fake network's answers, the wait of a purge or a hold), the port takes a trait or a value, and every port is a type
parameter; Rust's `RepositoryInstaller`, whose methods are spread over several modules, is a data struct with free
functions per module and a thin installer over them, as Mojo has no cyclic imports. `hostkeeper_install` raises step
H16's `IoError`, the error of the ports it shares with `hostkeeper_steps`; `hostkeeper_placed` and
`hostkeeper_package` each own their file layer. The staging names and the package models of the scripted `apt-get`
take a random suffix where Rust counts in a process-wide static, since Mojo has no mutable global. A directory entry
whose name is not UTF-8 is refused by komira's `list_dir`, where Rust lists it; those Rust cases are not ported.

**What step H8 settled.** `src/hostkeeper_coordinator_store` ports the `store` module of `crates/hostkeeper-coordinator` as
it is on main: the Backend, the fake with the store's conformance suite, the Postgres store with its migrations, the row
protocols, the heartbeat's deciding transaction, and the records the store holds. The files backend is not ported (Decision
D5). The migrations are the Rust crate's files embedded byte for byte, and a test reads those files and holds both to
their pinned SHA-256. komira has no long-lived thread with a mailbox, so the store has no thread of its own: a write runs
on its caller's thread under the lease of one of the pool's writing sessions. A heartbeat's open decision is held by the
store, not by a thread, so an edit begun on the store while a decision is open joins it, where the Rust matches the
deciding thread. komira's Postgres client takes one host and no URL, so a `postgres://` connection string is refused and
only the key=value form is read. The connect, TCP and keepalive bounds are read and not applied. The client's errors
carry no table, constraint or `where`, so the texts that the Rust builds from them lack those parts, and the tests pin
the Mojo text. A release is kept as its JSON text and compared by its canonical form and index digest, because there is
no proto3 JSON codec in Mojo. The test-only package `src/hostkeeper_testdb` starts a pinned PostgreSQL build for a test
program. A golden file of rows (`crates/hostkeeper-coordinator/tests/fixtures/postgres_rows/rows.sql`) holds the two
stores to the same rows: each store's tests write it and read it back.

**What step H9 settled.** `src/hostkeeper_coordinator_fleet` and `src/hostkeeper_coordinator_groups` port the coordinator's
module rows of section 2.2 that step H9 names, as they are on main. The two stores of the operations and of the desired
state, with the audit actions, are the store package's (`OpsStore`, `DesiredStore`). The fleet package holds `Core[B]`:
the fleet state over the decision's `Fleet`, the two stores, the waits and the clock, and the heartbeat over a `Seams`
trait whose default does nothing, for the stages later steps own (enrollment, maintenance, health, keys). The groups
package holds `Coordinator[B]`: the `Core` with the layout store and the state only the groups read. Each `impl
Coordinator` block of the Rust is a set of free functions over the parts it touches, including the operator handlers,
which take the generated request and answer the generated response or refusal; their transport is step H11's. A Rust
closure passed to a change is an open change and its landing, and a closure parameter is a trait. There are no threads:
what the Rust does on a timer is a tick the caller drives, and every test runs on the manual clock over the fake store.
The enrolled hosts (step H10) and the outbound reads are seams with fakes. Not ported: the files backend (Decision D5),
the token table, status, the listeners and the streaming origin route (H11), alert text, maintenance and Xcode (H12),
and ssh (H13); each test file names the Rust tests it leaves out and why.

**What step H12 settled.** The komira pin is step H9's: its commit holds K51 (`http_server`'s `FileBody`, the ranged answer of a
file). `src/hostkeeper_coordinator_xcode`, `src/hostkeeper_coordinator_maintenance` and `src/hostkeeper_coordinator_alerts`
port the coordinator's Xcode, maintenance and alerts module rows of section 2.2 as they are on main, over step H9's `Core` and
`Coordinator`; the layering is Xcode below maintenance below alerts, and maintenance reaches the hardware log only through its
`HardwareNotes` trait, which the alerts package implements over the real log. The Xcode store is generic over its file calls
(`StoreFs`; `RealFs` is komira's `libc`, a test's fake injects the failure a real directory cannot make), a partial upload's lock
is refreshed by a write over the start of its file, and the token of an upload comes from komira's `crypto`. The upload and the
download are functions over komira's `http_core` request and `FileBody`, so an upload resumed at a byte offset and a range read
of a stored archive are tested without a listener. This step does not route them: `src/hostkeeper_coordinator_api` (step H11) still
answers the operator methods of these packages from its table of methods not served, and the pull request that routes them shrinks
it. The Postgres rows (`PgReleases`, `PgHardwareLog`, `PgBaselines`, `PgAlerts`) are ported and tested over `src/hostkeeper_testdb`.
What the Rust does on a timer (the Xcode list's read, the store's prune, the lapse of uploads, the observation of the alerts) is a
tick the caller drives, and the reports the maintenance decision reads are kept in `KeptReports`, which the heartbeat's
handler fills. Not ported: the files backend (Decision D5) and the loops, the flags and the start (H14); each test file names the
Rust tests it leaves out and why.

**What step H19 settled.** `src/hostkeeper_observe` and `src/hostkeeper_openrc` port their crates; the deviations
are in each module's header: the observer's ports are type parameters, the runner is komira's `run_with_timeout` (it
kills the process group at the deadline and refuses an emptied environment), the health dial is IPv4 alone until K55,
and the launcher reads both streams in the loop that watches the step. `Captured` and `StepLog` are `hostkeeper_steps`'
module `step_log`.

**What step H10 settled.** `src/hostkeeper_enrollment` gains the `enroll` module of `crates/hostkeeper-enrollment` as it
is on main: the enrollment store over its records (the `Records` port, the in-memory records with injected failures and
interleaved writers, the records' conformance suite, and the store's operations: post, approve, issue, poll, reject,
expire, deny, the MAC nonces and what a host runs). The store's records are the messages of the crate's `store.proto`,
generated into `src/hostkeeper_enrollment_store`. The file records are not ported (Decision D5): the in-memory records
take the failures the Rust tests inject through a file system. `src/hostkeeper_coordinator_store` gains `PgRecords`, the
records on the coordinator's Postgres tables, with the same locks, re-reads and race answer as the Rust. The new package
`src/hostkeeper_coordinator_enrollment` ports the `enrollment` module of `crates/hostkeeper-coordinator`: the agent's
`Enroll`, `Poll` and `Renew` (a call takes the message bytes and the peer's certificate, if any), the operator's approve,
approve by inventory record, pending list, reject and expiry, the nonces and the server certificate's renewal decision
(bytes in, bytes out). The ops store and the host groups come with later steps, so the package takes the ops it needs
through a port with an in-memory implementation, and an approval takes the held groups as an argument. The operator
service that wires enrollment into the coordinator (`operator_enrollment.rs`) is not ported: it needs the coordinator.
The server certificate file is kept only while its certificate names exactly the DNS names and the IP addresses it is asked
for, compared as sets, as the Rust `ServerFile` keeps it; step H14 gives it the Rust coordinator's names: the DNS names of
`--server-name` and then each `--lan-name` not among them, and the one address of `--lan-address`, or else of `--lan-listen`,
an IPv4 address written as IPv6 given as the IPv4 one. komira's binary
protobuf encoder writes a field at its default where prost leaves it out; the two read each other's bytes, and the tests
compare records without those fields. A golden file of rows
(`crates/hostkeeper-coordinator/tests/fixtures/enrollment_rows/rows.sql`), written by the Rust coordinator for a host it
enrolled, approved and certified, is loaded into a test database, and the host renews against the Mojo coordinator; the Rust test holds the same rows and renews
against the Rust one.

**What step H20 settled.** `src/hostkeeper_daemon` ports `crates/hostkeeper-daemon` without the Links row (H18),
maintenance (H22), health (H21) and the Mac (H29); the deviations are in each module's header. The ports are one trait
with associated types (`DaemonPorts`), every port and the daemon are handles over an `ArcPointer` and a `SpinMutex`,
and every wait polls (no condition variable, no async runtime), with no thread body holding a `Daemon`. Guards are
ended by hand where Mojo would end them early, and the state lock writes a fixed-width pid the Rust reader accepts.
The directory exchange is three renames (no `renameat2`), so the live path is briefly absent. `renew` answers
`not_implemented`; `maintain` did too until step H22 (below), and the link seams (`NoFetch`, `NoLoops`) keep H18's
signatures. `facts.json`, pins, the held halt and step records are byte for byte the Rust's, held by shared fixtures
and a hand-over from a Rust-written record. The test harness stays in the package as `testing_*`.

**What step H22 settled.** `src/hostkeeper_steps` gains the maintenance turn (record, store, machine, step), its record
read and written byte for byte as the Rust's (fixtures `crates/hostkeeper-steps/tests/fixtures/maintenance-record`).
The new package `src/hostkeeper_daemon_maintenance` ports the Linux look, the maintenance hook with its Linux kinds and
the run sequencer; the macOS kinds and collectors were left to step H29 (see "What step H29 settled"), and the heartbeat's use of the look and the run
report is step H18's. It sits below `src/hostkeeper_daemon`, which answers `maintain` through it (the sequencer is
generic over a four-method port that the daemon implements over its `Ctx`), resumes a turn at start and runs
`hostkeeper maintenance-hook`; the tool runner and `LinuxScope` moved down into it. Every program the package runs gets
the daemon's environment with `LC_ALL=C`, where the Rust gives an empty one. The run's parameters are read through
komira's lenient proto3 JSON decoder, and a fixture the Rust writes
(`crates/hostkeeper-daemon/tests/fixtures/maintenance/hook/maintain_params.json`) is read by both. The conformance
harness runs update hooks (five steps, TOML parameters, a lock on the record directory, a deferral carrying
`retry_after_secs`); the maintenance hook has three steps, JSON parameters and no such deferral, so its checks 1 to 3
(well-formed ends, each step run twice, nothing changed outside the record) run over `prepare`, `cutover` and `verify`
through the harness's own `exec_at` and `twice`; checks 4 to 9 concern the update steps it does not have.

**What step H21 settled.** `src/hostkeeper_daemon_health` ports the rows "Health core", "Linux hardware" and "BMC and
IPMI" of section 2.2 for Linux; the Mac's sources and its boot time were left to step H29 (see "What step H29 settled"). It sits below `hostkeeper_daemon`, which
takes `PlatformKind`, the link's `Log` trait, the shutdown probe and the tests' `Scratch` from it, so that step H18 can start
the keeper and its sources from the daemon without a cycle. The link's types the keeper and the sources speak
(`HostHealthSource`, `Sleeper`, `UnixClock`, the BMC and serial console reports) and enrollment's `Ipmi` with `bmc_lan` are
stand-ins with the Rust signatures until H18 brings their packages; the bounds of `HostHealth` are constants of this package,
because `hostkeeper_proto` is generated. `health-state.json` is byte for byte the Rust's, a Mac's `runs` ring kept unchanged,
held both ways by the shared fixture `crates/hostkeeper-daemon/tests/fixtures/shared/health-state.json`. rasdaemon's database
is read by the package's own lock-free reader, as in Rust; komira's `libc` has no positioned read, so it reads the file whole
(at most 256 MiB) and judges the read by the hot journal and the change counter, and its tests write the databases with komira's
`db_sqlite` (a test dependency), one of them while a write is open. `/dev/ipmi0` is asked with komira's `ioctl` and the
package's own framing; with no `poll` in komira, the answer is taken by retrying the receive under a one-second deadline. A
source is one of a closed set of concrete types, each on a detached `NamedThread`; the tests run a worker in place. The
module header of each module lists the rest.

**What step H29 settled.** The Mac's code sits where the dependencies allow, not in `hostkeeper_daemon_mac` alone: the Mac
maintenance kinds and collectors are in `hostkeeper_daemon_maintenance`, the Mac hardware sources and boot time in
`hostkeeper_daemon_health`, `mac_hook_host` in `hostkeeper_daemon`, and `update_account.run` and `xcode_clt` in
`hostkeeper_daemon_mac`; `hostkeeper_daemon_mac` depends on the other packages, so a module there could not be used by them
without a cycle. Not ported: `update_account_make` (and its fake), the Xcode store client, `ssh_host_mac`, `mac_ssh` and the
heartbeat's use of the Mac probe. The Mac maintenance behaviour is tested in the tests of those packages
(`hostkeeper_daemon_maintenance/tests/test_collectors.mojo`, `test_collect_xcode_apps.mojo`, `test_dscl_text.mojo`,
`hostkeeper_daemon/tests/test_maintenance_hook_host.mojo`) over fakes; the macOS `HostTools` is in
`hostkeeper_install/host_tools.mojo`. A darwin build of a Mac program runs, on a farm Mac, the gated tests of every package
it reaches, so those tests hold on a Mac: they take the Mac's own error numbers, paths and tools with the same assertions;
the OpenRC launcher tests, which the Rust holds to Linux (`#![cfg(target_os = "linux")]`), are in `test_srcs` under a
`select` on `prelude//os/constraints:linux`; a test the Rust ignores on a Mac, or one that needs what a farm Mac's sandbox
refuses (a bind of a Unix socket, as komira's own `test_unix_datagram` meets), prints why it does not run there.
`hostkeeper_enrollment_store` has a test so that komira's `mojo_proto_library` takes its generated form, which a darwin
build configures; without one it is a rule that resolves no execution platform for darwin (a fix for komira's
`tools/build/mojo/proto.bzl`). komira is pinned past komira-ai/komira#3033, whose `http_server` tests otherwise hang on a
Mac. `hostkeeper-bootstrap` has no `--version`, as the Rust one has none, so the release's runs of it pass `--help`.

**What step H33 settled.** A version of hostkeeper's binary directory may be a runnable directory: a Mojo Mac program
is its file and the `lib/` beside it that its one run path `@loader_path/lib` names (open question 6), so one file per
version cannot run it. The format is additive (rule B8): `versions/<N>` is either an executable file, as every release
wrote it, or a directory holding exactly the program `hostkeeper` (mode 0755) and `lib/` (mode 0755, regular files of
mode 0755), and the links `current`, `previous` and `next` name `versions/<N>` for either. What runs of a version is its
program by its real path, `versions/<N>` or `versions/<N>/hostkeeper`, never a path through a link: the hand-over execs
`next`'s program so (`Layout::program_path`, and `handover.mojo`), the packaged start execs `current`'s program so
(`hostkeeper_daemon::packaged::exec_path`, and `packaged.mojo`), and the observer takes that file's digest as the
version's executable. A release is staged as a runnable directory when its tree has `lib/` beside its binary
(`Staged::check_libs`, which the follow-on runs before it stages anything and which refuses a `lib/` that is not a
directory of regular files as `ArtifactError::NotLibraries`, so the update is refused as `package_failed` with nothing
staged and no link moved), and as a file otherwise; nothing in this is Mac-only, and a Linux release of one file stays one
file. Each path that reads the directory takes both kinds: the stage (a leftover `.<N>.stage` of either kind is
removed, and a version not in place is replaced whatever its kind), the check (`Layout::check_binary` refuses a
directory version that is not a runnable directory, a link in it included, as a version that does not start, so the
hand-over falls back from it), the return to a version in place (its shape and the bytes of its program and of every
library must equal the verified release's, or nothing is handed over), the seed (the packaged start seeds a runnable
directory when the installed binary has `lib/` beside it, and takes a `current` whose version is a runnable directory
as one that starts), the rollback (a switch back to a file version, or on to a directory one, is the same hand-over)
and the break-glass re-pointing of `current`
([docs/operations/self-update-after-bootstrap.md](../operations/self-update-after-bootstrap.md), "Pointing `current`
by hand"). There is no prune of the binary directory to change: the Rust daemon removes no version but a leftover of a
staging. A release before this step takes a directory version for one that starts nothing; it never stages one, and the
Mojo pkg's `min_hostkeeper` (step H30) is a release of this step, so no daemon that cannot read a directory version is
handed one; a directory version an older daemon finds (a rollback to it) is left as it is, which
`the_released_binary_started_beside_a_runnable_directory_version_runs_on_and_updates` runs against the pinned previous
release. Whether the loader resolves `@loader_path` through the links is measured by
`src/hostkeeper_steps/tests/test_runnable_versions.mojo`, which a darwin build of `hostkeeper_steps` runs on a farm Mac
and the Linux build runs for `$ORIGIN`. Measured on a farm Mac (macOS 27.2) and on Linux x86_64 by that test's runs in the darwin and the Linux farm builds of
`//src/hostkeeper_steps:hostkeeper_steps`, with a probe program of komira's `mojo_binary` staged by `Layout.stage_runnable` and run with a closed environment: it runs by its program path, and it runs through `current` and `next` too, since the loader takes `@loader_path` and `$ORIGIN` from the path the kernel resolved, the real version directory; staged as one file (`Layout.stage`) it does not start (dyld: "Library not loaded: @rpath/libKGENCompilerRTShared.dylib"; Linux: exit 127). The exec by the real path is kept all the same, so that no start depends on that. hello's `.pkg` takes `--libs` as hostkeeper's does, laying them
at `/Library/Application Support/hello/bin/lib/`, so the Mojo hello can be packaged for a Mac.

**What step H23 settled.** `src/hostkeeper_daemon_ssh` ports the SSH host setup row whole, the Mac's modules included,
since they run over the tool runner (`hostkeeper_daemon_maintenance.tool_runner` since step H22) and need no
`hostkeeper_launchd`. It builds on `hostkeeper_daemon` (`alerts.Log`, `file_replace`) and the tool runner, so the
sinks are wired into the heartbeat by whatever holds both, once H18 lands; until then the link's types are stand-ins
in its `link_seam`. The managed block of `authorized_keys` is byte for byte the Rust's, held by the shared fixtures
`crates/hostkeeper-daemon/tests/fixtures/shared/authorized_keys`. The sinks take `mut self` (no lock), the ports are
type parameters, files are synced with `fdatasync`, and the banner check runs over komira's non-blocking sockets.

**What step H18 settled.** The step leaves the komira pin as it found it.
`src/hostkeeper_link` ports `crates/hostkeeper-link` as it is on main: the loop with its orders, acknowledgements,
halts and the deferral file, the heartbeat and its bound, the JSON route over mutual TLS (the request bytes written by
the package over komira's TLS stream, so they are the Rust bytes), the gRPC route over komira's `grpc` client, the choice
between them (section 5.4, item 6), the addresses tried in turn, and the certificate source over the pki directory, read
again at every heartbeat. It does not port `fetch.rs` (it comes with its callers, the daemon's mirror and store), nor the
ports, reports and sinks of the words the first Mojo daemon does not announce (open question 7: the private repository,
the operator keys, SSH, the prerequisites, maintenance and the host's health) and of the BMC, the serial console, the
Remote Login probe and Full Disk Access, whose sources are later steps; nor the executor's thread (`Dispatch` is a
trait, step H20 wires it). `src/hostkeeper_enroll` ports `crates/hostkeeper-enroll`: the store, the key and its
request, the signed poll, renewal, the checks of an issued certificate, the host's claims and the Mac's managed
preferences, and the gRPC client. The probe is the Rust probe, over komira's `UnverifiedChainProbe` and
`server_cert_chain` (komira-ai/komira#3021, which the pin reached after this step): a TLS handshake that checks nothing
and sends no application data reads the chain the coordinator presents, and its last certificate is the CA. A CA whose
SHA-256 is not the pin is returned for the enroller to refuse, and nothing is sent; one whose SHA-256 is the pin is
taken once a second handshake, which trusts it alone and checks the coordinator's certificate for its name, completed,
and is then the only root of every call. It dials the one IPv4 address komira's resolver gives for the coordinator's
name, as the calls do, where the Rust probe went on past an address whose chain it refused to the next one of the
coordinator's reach. Every host, one that has a store and one that never enrolled, is probed so; the tests'
`FakeProbe` is the only other probe. komira's TLS client does not check a
server certificate's extended key usage, so a coordinator certificate made for client authentication alone is not
refused as rustls refuses it; the coordinator's name, its chain to the pinned CA and the client certificate are checked
as in Rust. The coordinator's name is looked up by komira's `net` in the caller's thread, IPv4 only (K55). The store's
format is held both ways by `crates/hostkeeper-enroll/tests/fixtures/store`: the Rust test of `tests/enroll/store.rs`
opens it with the Rust store, and the Mojo test `test_store_interop.mojo` reads it and writes a store with the same
names, modes and bytes. The stand-in coordinator of the tests (the JSON route with mutual TLS, a gRPC server answering
the heartbeat, enrollment and renewal, with a CA of `src/hostkeeper_enrollment`) is in the test-only
`src/hostkeeper_testkit`; komira's gRPC server checks no client certificate, so the gRPC stand-in checks the messages
and the JSON one the certificates.

**What step H27 settled.** The komira pin stays where step H20 put it: that commit's `libc` and `async_rt` hold UDP
sockets with broadcast and a bound interface (K56), and K36's `tar` and K60's static programs, so this step does not move
it. `src/hostkeeper_pxe_packets`, `src/hostkeeper_pxe_seed` and
`src/hostkeeper_pxe` port `crates/hostkeeper-pxe-packets`, `crates/hostkeeper-pxe-seed` and `crates/hostkeeper-pxe`
as they are on main, every Rust test under its own name (`ttyS1` is spelled `tty_s1`). The packets are pure functions over bytes with an `Ipv4` of
their own. The seeds are compared with `crates/hostkeeper-pxe-seed/tests/golden/` byte for byte, by both builds; the
Mojo tests read the YAML and the GRUB menus they check with small readers of the subsets the seeds write, in place of
`saphyr-parser` and the Rust test's GRUB reader. A boot set is served only from the descriptors whose bytes matched its
seal at start (`serve_sealed.mojo`), and a set whose seal does not match refuses the start, so nothing is served. `serve`
has no async runtime: its threads are section 3.2's. Its HTTP server is written by hand over the sockets, because
komira's `http_server` writes header names in lower case and GRUB's HTTP client reads `Content-Length` only in title
case (the Rust comment in `serve/http.rs`); it answers `GET` and `HEAD` only. komira's gRPC handlers see no request
headers, so the fake coordinator counts calls and the bearer is checked on the client's side. The command line is
komira's `cli_flags`: its usage line reads `Usage: pxe [OPTIONS] <COMMAND>`, `update-hook` is read by hand before the
parse because `cli_flags` keeps no raw trailing arguments, and a repeated flag is refused, as clap does. `seed-image`
makes `--output` with `O_EXCL` and renames its staging file over it, since komira's `libc` has no
`renameat2(RENAME_NOREPLACE)`. The tests of `tests/binary.rs` call `main_with`, the function the program's `main`
forwards to, not a child process. `pxe` is a dynamic `mojo_binary`: K60 refuses a static program whose closure holds C
libraries (aws-lc, s2n, zstd, liblzma), so the release keeps shipping the static Rust `pxe`. The update hook's cleanup
does not handle a directory entry whose name is not UTF-8.

**What step H11 settled.** `src/hostkeeper_coordinator_api` ports `grpc::route` of `crates/hostkeeper-coordinator` and what it reaches, over
the coordinator of step H9 and the enrollment of step H10. The package's centre is a pure routed entry point, `route`, over an `ApiRequest`
(a request read whole, the listener it came in on, the peer's certificate and address), so every route is tested without a socket. The
listener (`listen`) reads HTTP/1.1 over TLS on komira's `ServerTls` and `PROXY` reader and feeds it, tested on loopback with counts and the
manual clock, never time. **gRPC over HTTP/2 with the caller's certificate is not served on a socket by this step.** komira's `HttpServer`
takes no client-certificate option (G1), hands a gRPC method no peer (G2), has no HTTP dispatch over TLS beside gRPC (G3), no TLS upgrade (G4),
no accept hook for `PROXY` (G5), no certificate swap while serving (G6) and no age bound or held-call exemption for an h2 connection (G7);
none of K19, K24, K32, K33, K48, K49 and K55 is that support. The gRPC methods of the agent and the operator services exist as functions that
take the peer and are tested by calling them, the gateway (JSON over POST, by the table of `docs/gateway.md`) is served through `route`, and
the h2 serve is a later komira step and H14's. The login limiter is ported by hand (`rate_limit` does not fit, section 2.1). The sessions and
the failed logins are held in memory: a restart signs every operator out, where the Rust keeps them in Postgres (`PgLoginRows`, not ported).
A password is hashed by komira's `password` (Argon2id) over `unicode_norm`'s NFKC; settings above komira's caps (262144 KiB, 16 passes, 16
lanes) are refused when the coordinator is made, where the Rust takes any `u32`; the Argon2i, Argon2d and `v=16` hashes the Rust also reads
are not read, and no release of the Rust coordinator wrote one (`password.rs` has hashed with `Algorithm::Argon2id, Version::V0x13` since its
first version). The hashes run behind a bounded `HashSlots`; the lane they run on is H14's. The methods of the operator services of steps H12
(alerts, maintenance, Xcode, hardware log) and H13 (SSH, console) answer `UNIMPLEMENTED` (gRPC) and `501` (gateway) from one table those
steps shrink (step H13's methods have since left it). `render_metrics`, the h2 age rule and `settle_maintenance` are not ported. The tests the step is held to include the 30
recorded sequences replayed through `route` byte for byte (`crates/hostkeeper-coordinator/tests/frozen_routes.rs`), the gateway vectors, a
password hash the Rust coordinator verifies (`crates/hostkeeper-coordinator/tests/fixtures/passwords/phc.tsv`, whose rows a Rust test
recomputes with the `argon2` crate and verifies with `Passwords`, and the Mojo test reads) and a session cookie without its CSRF header
refused.

**What step H13 settled.** `src/hostkeeper_console` ports `crates/hostkeeper-console` whole, its scripted `ipmitool` (`scripted.mojo`)
an ordinary module the coordinator's tests import. `src/hostkeeper_coordinator_ssh` ports the SSH certificate authority, the tunnel and
the UI's terminal (`ssh_*`, `config_ssh`, and the SQL of `store/postgres/ssh.rs` and `ssh_book.rs`), and
`src/hostkeeper_coordinator_console` ports `console/`; `src/hostkeeper_coordinator_api` wires them in, and the Ssh and Console methods leave
the table of step H11's `UNIMPLEMENTED` answers. There are no threads: the tunnel's relay, the terminal, the console's stream and its probe
are values the caller steps on the coordinator's clock, over a non-blocking byte stream (`PollStream` in `src/hostkeeper_coordinator_fleet`,
the api's TLS connection after a `101`); the lanes that step them are H14's. **`Ssh/Tunnel` is not served on a socket**, for the reason of
step H11 (komira's gRPC server has no bidirectional stream): it is a function fed the client's frames. The api listener hands an upgraded
connection over itself, with the bytes it read past the request, because komira's upgrade (K51) takes a plain TCP stream, not the TLS one;
the table of upgraded connections waiting for their stream is bounded, and a full table answers `503`. The CA signs every operator key
type the Rust signs (Ed25519, ECDSA P-256, RSA of 3072 bits or more): komira's `ssh_keys` writes Ed25519 certificates only, so the
certificate bytes and the CA key file are hostkeeper's own encoding, the signature komira `crypto`'s Ed25519 (section 2.5); a certificate
equals the Rust one for the same inputs, held by a shared fixture (`crates/hostkeeper-coordinator/tests/fixtures/ssh_cert`) that a Rust
test and a Mojo test both assert. The terminal's SSH is komira's `ssh_client` over the tunnel. The console's child is `ipmitool` through
komira's `supervisor` with a stdin pipe, its own process group and a closed environment holding only `IPMI_PASSWORD`; the session cases run
on the scripted tool, the child on a `/bin/sh` stand-in. Stored state is one concrete type per port (a ledger and a book of memory or
Postgres, a tool of script or process), so `Api` takes no new type parameter. Not ported: the `ssh-ca` program and the flag parser (H14's;
the verbs and the flags' values, defaults and ranges are library functions), the tests that run a real `sshd` (`ssh_offer.rs`), and the
warning of a dial that times out (it needs a wait on the clock).

## 5. The formats and the switch

### 5.1 What the two builds share

Both builds read and write these formats. Each format has fixture files, and each build's tests read the same fixtures
(rule B8). The test that runs the previous release on new data and the reverse is named in the "Fixtures" column, or
added by the step that ports the format.

| Format | Defined in | Fixtures |
|---|---|---|
| `hostkeeper.toml`: the keys, and the refusal of an unknown key | `crates/hostkeeper-config/src/daemon.rs` | `crates/hostkeeper-config/tests/daemon.rs`; `packaging/linux/hostkeeper.toml.template`; the seeds' goldens `crates/hostkeeper-pxe-seed/tests/golden/` |
| The step record (`step-record.json`, schema 1) and `params.toml` | `crates/hostkeeper-steps/src/record.rs` | `crates/hostkeeper-steps/tests/fixtures/` (seven records, each with a README) |
| The binary directory (`versions/<N>`, a file or, since step H33, a runnable directory `versions/<N>/{hostkeeper,lib/}`; `current`, `previous`, `next`) and `bad-versions` | `crates/hostkeeper-steps/src/selfupdate.rs`, `runnable.rs`, `handover.rs`, `bad.rs` | `crates/hostkeeper-steps/tests/{selfupdate,handover,package_layout}.rs` and `tests/selfupdate/runnable.rs`; `crates/hostkeeper-privileged/tests/self_update_across_releases.rs` (the previous release on a directory version) |
| Version directories, the seal and the tree digest | `crates/hostkeeper-steps/src/seal.rs`, `artifact.rs`; [tree-digest.md](../tree-digest.md) | the test that holds a literal digest of a fixed tree, run in both languages |
| `target.json` in each version (proto3 canonical JSON of the release entry) | `crates/hostkeeper-daemon/src/target.rs` | each side reads the other's output (section 2.4) |
| `placed.json` (schema 1, unknown keys kept) | `crates/hostkeeper-placed/src/store.rs` | `crates/hostkeeper-placed/tests/{store,installed,tombstone,save_rules}.rs` |
| `facts.json`, pins, `coordinator-address.json`, `health-state.json`, the held halt | `crates/hostkeeper-daemon/src/{facts_file,pin,coordinator_address,health_state,halt}.rs` | `crates/hostkeeper-daemon/tests/facts_file.rs` and the module tests; step H20 adds shared fixture files |
| The host's enrollment store (`gen-<n>/`, `current`) and the identity copy | `crates/hostkeeper-enroll/src/store.rs`; `crates/hostkeeper-daemon/src/host_identity.rs` | step H18 adds a store written by the Rust enroller and read by the Mojo one, and the reverse |
| The managed block of `authorized_keys` | `crates/hostkeeper-daemon/src/authorized_keys.rs` | the module's tests; `crates/hostkeeper-daemon/tests/fixtures/shared/authorized_keys/` (step H23), held to the Rust writer by `tests/authorized_keys_shared.rs` and read by `src/hostkeeper_daemon_ssh/tests/test_authorized_keys_shared.mojo` |
| The update-hook contract (section 5.6) | `crates/hostkeeper-hook` | `crates/hostkeeper-hook/tests/` and the conformance harness |
| `hostkeeper.agent.v1`, `.operator.v1`, `.release.v1` (additive only) | `crates/hostkeeper-proto/proto`; `crates/hostkeeper-proto/src/compat.rs` | `crates/hostkeeper-proto/proto/compat/baseline.binpb`; `crates/hostkeeper-coordinator/tests/move_v0_1_221.rs` (a daemon of an old release against the new coordinator) |
| The JSON heartbeat route, the frozen JSON routes, the answers' gated fields | `crates/hostkeeper-wire/src/wire.rs`; `crates/hostkeeper-coordinator/src/http.rs`, `features.rs` | `crates/hostkeeper-coordinator/tests/fixtures/api/`, `fixtures/recorded/sequences/` (replayed by `tests/frozen_routes.rs` and `tests/replay.rs`) |
| The gateway and the login routes | `docs/gateway.md`; `crates/hostkeeper-coordinator/src/grpc/gateway.rs`, `login_routes.rs` | `grpc/tests/gateway.rs`; `crates/hostkeeper-ui-tests` |
| The Postgres schema: 35 migrations, `schema_version`, the lock keys, the row protocols | `crates/hostkeeper-coordinator/src/store/postgres/`; [coordinator-multi-instance.md](coordinator-multi-instance.md) | `migrate_tests.rs` pins the SHA-256 of every migration file, so the Mojo build embeds the same bytes; `store/conformance_tests.rs` |
| Stored credentials: Argon2id PHC strings, API tokens as SHA-256, the CA key (PKCS#8, P-256) | `crates/hostkeeper-coordinator/src/password.rs`, `accounts.rs`; `crates/hostkeeper-enrollment/src/ca/` | step H11 verifies hashes the Rust coordinator wrote |
| The audit table and its action strings | `crates/hostkeeper-coordinator/src/audit_actions.rs`; migrations | `audit_list_tests.rs` |
| The repository descriptor (`hostkeeper-repository.json`, version 1) | `crates/hostkeeper-release/src/descriptor.rs` | `crates/xtask/src/channels/apt/index/golden` |
| The capability words of both sides | `crates/hostkeeper-link/src/beat.rs` (`ANNOUNCED`); `crates/hostkeeper-coordinator/src/features.rs` (`FEATURES`) | `crates/hostkeeper-proto/tests/features.rs`; `crates/hostkeeper-wire/src/wire_features_tests.rs` |
| The command lines, exit codes and `--version` text of every program | `crates/hostkeeper-daemon/src/cli.rs`, `local.rs`; `crates/hostkeeper-coordinator/src/config.rs` | `crates/hostkeeper-daemon/tests/cli_removed_verbs.rs`; `cargo xtask release check-binary` |
| The units, the plists, the OpenRC script, the container image's rules | `packaging/`; `crates/hostkeeper-launchd/src/` | `crates/xtask/tests/packaging/`; `crates/hostkeeper-launchd/tests/golden/` |

Not shared: the coordinator's file-store files (desired-state JSON, the ops file, its halts and audit files, the
verdicts, the enrollment directory's records), which the Mojo coordinator does not serve (Decision D5).

### 5.2 Refusals, not silence

The Mojo programs know every flag and every key of the Rust release. Both loaders of `hostkeeper.toml` refuse an unknown
key by name, as the Rust one does today. A Mojo program refuses by name a flag of a part it does not serve yet, with the
exit code of a bad flag. A Mojo daemon announces only the capability words it serves (section 5.4), so the coordinator
sends it nothing else; that needs no coordinator change, because every order and every report is already gated on the
announce.

### 5.3 The gate

A host or a coordinator deployment switches to a Mojo release only when that release passes, on the release commit and
never on a pull request (rule B9): on Linux in `blackbox.yml` and the privileged runs, on a Mac in the beta stage
(`macos-test`, `macos-device`).

1. **The black-box contract suites** (`crates/hostkeeper-contract`): the coordinator's wire against stand-in hosts and an
   operator; the daemon's heartbeat against a stand-in coordinator. Since step H4 they start the program under test by
   path over loopback, so they judge the Rust and the Mojo build alike: the path of each role is the crate's test build,
   unless its `programs.toml` names another build's, and a path with no program there is refused by name
   (`hostkeeper_testkit::programs`). What a suite drives from outside is a test build of the program: the coordinator's
   binary with `--clock-file`, the file of the seconds its clock reads, which the suite sets
   (`hostkeeper_contract::coordinator_build`); and the daemon's heartbeat loop and link over fakes of the host, beating
   when the suite says so, its lookup of the coordinator's name the suite's (the lines of
   `hostkeeper_contract::daemon_build`). The shipped programs take neither (Decision D9); a Mojo build is judged by these
   suites when its test builds take the same flag and speak the same lines. `hostkeeper-privileged` and the macOS
   device tests take the coordinator, the daemon and `pxe` by path the same way.
2. **The recorded sequences and the frozen routes** (`tests/fixtures/recorded/sequences/`, `fixtures/api/`), replayed
   over the wire against the Mojo coordinator; `move_v0_1_221.rs` against it.
3. **The store's conformance suite** on a test database, with rows written by the Rust store read back by the Mojo one,
   and the reverse.
4. **The privileged tests** (`crates/hostkeeper-privileged`) against the Mojo daemon: the update of a tierstore-shaped
   package through the real coordinator and daemon, on systemd and on OpenRC.
5. **A two-binary switch case**: a host goes from the Rust daemon to the Mojo daemon by its self-update and back by
   `force_rollback`, with a service installed and running (section 5.4); on a Mac in `macos-device`.
6. **The hook conformance harness** against `hello` in Mojo, and the Mojo daemon running the Rust `hello`'s hook.
7. **The shared fixtures** of 5.1, read and written by the Mojo tests.

### 5.4 How a host's daemon switches, and how it switches back

The daemon is a package that updates itself, with built-in steps and no hook (`crates/hostkeeper-daemon/src/builtin.rs`;
[packages-native.md](packages-native.md) section 10.4; [two-programs.md](two-programs.md) section 4.3). Nothing in that
path knows the language of a binary: it execs a file by path. So:

1. **The Mojo release is the next release of the same package `hostkeeper`,** with the same units, paths and package
   names. Its `bin/hostkeeper` is the Mojo program (Decision D3).
2. **Rust to Mojo is an ordinary `update hostkeeper <V>`.** The Rust daemon checks the order, stages the package, copies
   `tree/usr/bin/hostkeeper` to `versions/<N>` of its binary directory (with the `lib/` beside it, when the release has
   one, as the runnable directory `versions/<N>/{hostkeeper,lib/}` of step H33), points `next` at it, writes the step record as
   awaiting restart and exits. The unit starts it again; the binary named by `current` reads the record before anything
   else and execs `next`, keeping the process id, so `Type=notify` and the watchdog carry over
   (`crates/hostkeeper-steps/src/handover.rs`). The Mojo binary finds that it is `N`, takes the state lock, makes itself
   `current` and the Rust binary `previous`, confirms, and runs `activate` of its own package.
3. **A Mojo binary that dies before it settles** is retried three times by the Rust one (`HAND_OVER_TRIES`), then the
   Rust daemon marks the version bad and the coordinator stops ordering it. This is today's safety net, unchanged.
4. **Mojo to Rust is `force_rollback hostkeeper <older>`,** which the coordinator sends only to a daemon that announced
   `force-rollback-v1`. The Mojo daemon runs the same hand-over in the other direction. So the Mojo daemon implements the
   hand-over both as the old binary and as the new one, and stages a Rust package as any other.
5. **The floors, both ways** ([two-programs.md](two-programs.md) section 4.2). The Mojo package declares `min_hostkeeper`
   as the oldest release that reads every file it writes; an older daemon defers it as `daemon_too_old`. The Mojo
   program compiles in `OLDEST_READER` as the last Rust release, so a switch back to it is allowed. The first Mojo
   release therefore writes no format the last Rust release cannot read (rule B8), and the switch case of 5.3 proves it.
6. **The capability words.** The first Mojo daemon announces what it serves, and at least what a working host needs:
   `heartbeat-v2`, `order-v1`, `grpc-v1`, `target-v1`, `install-v1`, `abort-v1`, `forced-v1`, `clear-record-v1`,
   `halt-v1`, `deferred-v1`, `verdict-acks-v1`, `repositories-v1`, `facts-v1` and `force-rollback-v1`
   (`crates/hostkeeper-link/src/beat.rs:154,168-190`). The others (`private-repository-v1`, `operator-keys-v1`, `ssh-v1`, `prerequisites-v1`,
   `maintenance-v1`, `host-health-v1`) come with the steps that serve them (open question 7). The Mojo daemon chooses
   the route as the Rust one does (`crates/hostkeeper-link/src/negotiated.rs`): its first heartbeat goes by the JSON
   route, a heartbeat goes by gRPC once a reply advertised `grpc-v1`, and a gRPC heartbeat that fails in transport is
   sent again by the JSON route at once.
7. **The order:** the first Mojo release merges with the automatic desired version off for it (`RELEASE_SETS_DESIRED`
   in `release.yml`), so a merge to main does not move the fleet; one canary host group is set by hand
   (`Releases.SetDesired` with the group), then group by group by each group's plan; Linux first, the Mac last; Alpine
   hosts only once the static program of K60 runs there. The last Rust release stays in the apt suite as the way back.
8. **Break-glass is unchanged:** root stops the daemon, re-points the binary directory's `current` and restarts the unit
   ([docs/operations/self-update-after-bootstrap.md](../operations/self-update-after-bootstrap.md)); a runnable
   directory version is pointed at as a file version is, `versions/<N>`, and run by its program's own path. The Mojo program
   keeps the local verbs `activate`, `pin`, `unpin` and `renew`.

### 5.5 How the coordinator switches, and how it switches back

The coordinator is not a package the daemon installs. It ships as a container image (with a deb, an rpm and a tarball),
and it runs as several instances on one Postgres ([coordinator-multi-instance.md](coordinator-multi-instance.md)): any
instance serves any host and any operator.

1. **A rehearsal first:** the Mojo coordinator runs against a scratch database restored from a dump
   (`docs/deploy/coordinator/README.md`, the restore drill), with the gate of 5.3.
2. **The first switch is stop-first, one instance:** the Rust instances stop, one Mojo instance starts on the same
   database. A mixed overlap of a Rust and a Mojo instance is not allowed at first: the row protocols are proven by the
   Rust model of `crates/hostkeeper-coordinator/tests/multi_instance_model`, which has no Mojo copy (Decision D6). The
   updater (`hostkeeper-coordinator-update`) and the compose shape are already stop-first.
3. **Migrations stay additive** and each says `may-run` unless it truly cannot, so the Rust image still starts on a
   schema that a Mojo release moved.
4. **Switch back** is the Rust image on the same database: the operator sets the older image, or a fix-forward release
   carries the Rust program under a higher version. The updater never downgrades by itself; it restores the old container
   when the new one fails its readiness, and marks the version failed.
5. **After a soak,** start-first overlap of Mojo with Mojo is allowed, as for Rust today.
6. **What the image keeps:** the entry point `/usr/bin/hostkeeper-coordinator` with no default arguments, `serve` first,
   the `--version` text, `GET /v1/version[?at_least=]`, `/healthz` and `/readyz`, the graceful stop, user 65532, the UI at
   `/usr/share/hostkeeper-coordinator/ui`, and two builds that are byte equal before release.
7. **The order between the two programs** does not matter: the wire is additive, and the gate runs each Mojo program
   against the other side's Rust program (an old daemon against the new coordinator is `move_v0_1_221.rs`; a Mojo daemon
   against the Rust coordinator is the black-box suite).

### 5.6 The update-hook contract

The daemon is the contract's **runner**: for every service it runs `<command> <hook_args> <step> [--params <file>]` as a
transient unit, reads the exit code (0, 1, 75 deferred, 76 halt; anything else, a timeout or a signal is a failure) and
the JSON last line, and decides the next step by the `next` table. The steps are `prepare`, `cutover`, `verify`,
`rollback`, `cleanup`, and `uninstall`, `drain`, `resume`, and a manifest's `boot` step. The authoritative text is
[host-updates.md](host-updates.md) section 3.2 (the step table, the exit codes, the last line and its defaults, the
re-checks), with the bounds of the manifest's `[hook]` (`crates/hostkeeper-config/src/manifest.rs:160-193`). The code is
`crates/hostkeeper-hook/src/{step,exit,line,params,next}.rs` and `crates/hostkeeper-steps/src/runner.rs`.

A service is the contract's **server**: tierstore and jobscheduler implement the steps in their own binaries. On
tierstore's page, step **T18** ("`update-hook` and `config-hook` in Mojo") ports tierstore's side; on jobscheduler's page,
step K26 builds the shared package `hostkeeper_hook`, and J22 and J32 use it. This page adds K46, so that one komira
package holds the whole contract, both sides and the harness, built from this repository's crate (section 2.4).

Nothing in the contract depends on the hook's language: the command is any executable. So a Mojo daemon runs a Rust hook
and a Rust daemon runs a Mojo hook, and the gate of 5.3 (item 6) runs both. The contract does not change with the port;
a change to it is additive and goes through [host-updates.md](host-updates.md) first.

## 6. The order of work

One step is one pull request, except the switch steps, which are operator steps. Each step writes its Mojo unit tests
first; they fail before the code exists, and the pull request check runs them. Steps K are in komira-ai/komira. Steps H
are in this repository. A step names the steps it needs. Steps without a dependency can run at the same time.

The smallest piece that ships alone is the coordinator in its container image: the image's base is ours, so it may carry
the libraries a Mojo program needs, and the coordinator switches by an image on one database. The daemon, `pxe`, `hk` and
the updater ship static today, so they wait for K60. The Mac comes last, as on the sibling pages.

### 6.1 komira, bottom up: one numbering with tierstore's and jobscheduler's

Steps K1 to K24 are tierstore's and K25 to K45 are jobscheduler's (section 6.1 of each page; the highest K step on both
pages is K45, by `grep -oE 'K[0-9]+' docs/design/mojo-*.md` in each repository; jobscheduler's `docs/design/risks-f.md`
numbers its risks K19 to K48, which are risk ids, not steps). hostkeeper needs these of them: K3 (`clock`), K4 and K30
(`libc`), K6, K24 and K29 (`async_rt`), K13 (the streaming transport), K19 and K33 (`http_server`), K25 (`cli_flags`),
K26 (`hostkeeper_hook`), K27 (`SortedMap`), K28 (`sync`), K31 (`http_client`), K32 (`http_core` and `crypto`), K35
(`db_postgres`), K36 (`tar`), K44 (`macos_sys`) and K45 (`xml`). K9 and K23 have landed. The steps below continue the
numbering, so the three lists are one.

| Step | Change | Needs | Tests written first |
|---|---|---|---|
| K46 | `hostkeeper_hook`: the updater side (the `next` table, `Context`, `Phase`, `Verdict`, the lenient report reader, the params writer), the `systemctl` and `launchctl` readers, and the conformance harness as a module, from `crates/hostkeeper-hook` | K26 | the `next` table's cases of `crates/hostkeeper-hook/tests/contract.rs`, ported; a report line written by jobscheduler's writer and one written by this crate's each read back the same `reversible`; the harness fails a hook copy with one deliberate defect per contract rule |
| K47 | `crypto`: safe functions over aws-lc's X.509 code (section 2.5): PKCS#10 parse with its self-signature check, and build; an X.509 certificate builder and signer (validity, URI and DNS SANs, basic constraints, key usage, extended key usage); P-256 keys in SEC1 and PKCS#8 PEM; the check that a key matches a certificate | K32 | a CSR made by the Rust enroller parses and its signature checks; a certificate issued from it verifies under the CA and carries the expected SAN and EKU; a key that does not match is refused |
| K48 | `crypto`: Argon2id over vendored libsodium (section 2.5); `password`: the PHC form beside the PBKDF2 form | — | the RFC 9106 vectors; a PHC string written by the Rust coordinator verifies; a changed salt fails; the cost is read from each string |
| K49 | `unicode_norm`: new package, NFKC | — | the Unicode normalisation test file of the version the Rust crate uses, checked in; composed and decomposed forms of one password normalise to the same bytes |
| K50 | `websocket`: new package, lifted from `relay` | — | `relay`'s frame tests, moved; an unmasked client frame and a set RSV bit are refused; a text frame that is not UTF-8 is refused; a frame past the size limit is refused by name |
| K51 | `http_server`: a connection upgrade handed to the handler after `101`; a ranged answer from a file | K19 | on loopback: after the upgrade the handler reads the client's first frame; a `Range` request gets `206` with the asked bytes; a range past the end gets `416` |
| K52 | `ssh_keys`: new package; no cryptographic code of its own (section 2.5) | — | an Ed25519 certificate signed by the package equals the bytes `ssh-keygen -s` writes for the same key, serial, principals and validity (a checked-in fixture); the `SHA256:` fingerprint of a fixture key; a truncated certificate is refused |
| K53 | `ssh_client`: new package, the minimal transport of section 2.5 | K50, K52 | key exchange and cipher vectors from captured sessions; a server that offers no `curve25519-sha256`, no AES-256-GCM or no `ssh-ed25519` host key is refused by name; a host key that does not match the pin is refused before any credential is sent; against an OpenSSH server in a named integration target on the farm: a pty and a shell answer |
| K54 | `plist`: new package | K45 | the XML and binary forms of one fixture read to the same values; the writer's output equals a launchd plist golden of this repository, copied in; a binary list with a bad offset table is refused |
| K55 | `net` and `async_rt`: IPv6 addresses, listeners and dials | K6 | `[::1]:0` binds and accepts on loopback; an IPv6 literal in a URL parses; a malformed literal is refused |
| K56 | `async_rt` and `libc`: UDP sockets with broadcast and a bound interface; a Unix datagram send | K6, K30 | on loopback: a datagram round trip; a send to a missing socket path answers its errno; the interface binding case runs on the farm in a named integration target |
| K57 | `libc`: the trusted open (regular file, no link, no FIFO wait, owner and mode on the descriptor), `getxattr`, an `ioctl` wrapper | K30 | on scratch files: a link, a FIFO and a file of the wrong mode are each refused by name; a file of the right owner and mode opens |
| K58 | `db_postgres`: sessions without TLS (`sslmode` `disable` and `prefer`) | K35 | against a test database without TLS, a session opens under `disable`; `prefer` falls back to plain only when the server refuses TLS |
| K59 | `toml`: a writer for strings, booleans, integers, string arrays and nested tables | K9 | the written text of a fixture table equals the golden of `hostkeeper-bootstrap`; what is written reads back equal |
| K60 | `tools/build`: a static link mode for `mojo_binary` on `linux-x86_64` and `linux-arm64` (no program interpreter, no `NEEDED` entry), per a komira design | — | a fixture program built with it has no `PT_INTERP` and no `DT_NEEDED` (read by komira's own ELF check); it runs in a musl-only container on the farm in a named integration target |
| K61 | `tools/build`: a CycloneDX SBOM of a `mojo_binary` from its build graph | — | the SBOM of a fixture program names every package of its `deps` closure and nothing else; a missing package fails the check |

### 6.2 hostkeeper

| Step | Change | Needs | Tests written first |
|---|---|---|---|
| H0 | The komira cell; one package that depends on `komira//src/json:json` | — | that package's test, built in CI on Linux x86_64 |
| H1 | `hostkeeper_proto`, generated from `crates/hostkeeper-proto/proto` | H0 | a heartbeat and an answer encode to the bytes of the Rust fixtures (`crates/hostkeeper-proto/tests/fixtures`); an unknown field is skipped |
| H2 | `hostkeeper_wire` | K27, K57, H1 | the heartbeat JSON fixtures, both ways; the gated fields are left out for a daemon that did not announce them; both version grammars refuse what Rust refuses |
| H3 | `hostkeeper_config` and `hostkeeper_release` | K9, H1 | each refusal of `crates/hostkeeper-config/tests/daemon.rs`, word for word; the manifest rules of `hostkeeper-release`; the keyring fingerprints of fixture keyrings |
| H4 | The gates take the program under test by path (Rust): `hostkeeper-contract` over loopback, `hostkeeper-privileged` and the macOS beta tests | — | each suite passes against the Rust programs given by path; a missing path is refused by name |
| H5 | `hello` in Mojo, with its hook on `hostkeeper_hook` | K25, K26, K46, H0 | the conformance harness passes against it; the Rust daemon installs, updates and rolls it back in the privileged run |
| H6 | `hostkeeper_decide`: the decision and the update plans | K27, H2, H3 | the recorded sequences and `decide_golden_tests.rs`, as data, byte for byte |
| H7 | `hostkeeper_enrollment` and `hostkeeper_oidc` | K47, K31, H1 | a CA key and certificate written by Rust load; an issued host certificate has the Rust profile; the claim refusals of `hostkeeper-oidc`, word for word |
| H8 | `hostkeeper_coordinator_store`: the Backend, the fake, the Postgres store, the migrations and the row protocols | K29, K35, K58, H2 | the store's conformance suite on the fake and a test database; the migration files' pinned hashes; rows the Rust store wrote read back, and the reverse |
| H9 | `hostkeeper_coordinator_fleet` and `hostkeeper_coordinator_groups` | K3, H6, H8 | the ported tests of each module row, on the manual clock |
| H10 | `hostkeeper_coordinator_enrollment` | H7, H8 | approval, nonce and renewal cases; a host enrolled by the Rust coordinator renews against the Mojo one |
| H11 | `hostkeeper_coordinator_api`: the listeners, the agent service, the JSON heartbeat route, the gateway, the operator services, login and accounts, the TLS reload | K19, K24, K32, K33, K48, K49, K55, H9, H10 | the frozen routes and the gateway vectors; a password hash written by Rust verifies; a session cookie without its CSRF header is refused |
| H12 | `hostkeeper_coordinator_alerts`, `_maintenance`, `_xcode` | K51, H9 | the ported tests; an Xcode upload resumed at a byte offset completes; a range read of a stored archive |
| H13 | `hostkeeper_coordinator_ssh` and `hostkeeper_coordinator_console`, with `hostkeeper_console` | K50, K51, K52, K53, H11 | a certificate equals the Rust one for the same inputs; the tunnel carries bytes both ways; the console's session cases on a scripted `ipmitool` |
| H14 | `hostkeeper_coordinator` and its program: start, the lanes, drain, the image | K24, H11, H12, H13 | the lane sizes on the start line; a store call waits for a session and the lane does not grow; the image's rules of `crates/xtask/tests/packaging/container.rs` |
| H15 | The first Mojo coordinator: the rehearsal on a restored database, then a stop-first switch of one deployment (an operator step) | H4, H14, open question 4 | the gate of 5.3, items 1 to 3 |
| H16 | `hostkeeper_steps`: the engine, the record, the seal, the layout, the self-update and the hand-over | K3, K28, K29, K46, K57, H3 | the step-record fixtures; the literal tree digest; the hand-over cases of `handover.rs`, with a Rust-written record |
| H17 | `hostkeeper_install`, `hostkeeper_package`, `hostkeeper_placed` | K13, K31, K57, H16 | a `placed.json` written by Rust is rewritten with its unknown keys kept; a fetch past its size limit is refused; the apt installer's cases on a scripted `apt-get` |
| H18 | `hostkeeper_link` and `hostkeeper_enroll` | K31, K32, K47, K55, H2, H7 | a stand-in coordinator on loopback: enroll, heartbeat, renew; a certificate pair replaced on disk is used at the next heartbeat; the first beat falls back to JSON on a transport failure |
| H19 | `hostkeeper_observe`, `hostkeeper_openrc` | K28, H16 | the observer's cases on a scripted `systemctl`; the OpenRC launcher kills its group at the deadline |
| H20 | `hostkeeper_daemon`: start, the executor, the verbs, the self-update both ways, the local verbs, facts, repositories | K25, K56, H17, H18, H19 | the step and order cases of `crates/hostkeeper-daemon/tests`; a hand-over from a Rust-written record; `facts.json` written only when its bytes change |
| H21 | `hostkeeper_daemon_health`: health, Linux hardware, IPMI | K57, H20 | the kernel log and rasdaemon fixtures; a database being written is read without a lock |
| H22 | `hostkeeper_daemon_maintenance` and `hostkeeper maintenance-hook` | H20 | the maintenance cases on scripted package tools; the hook passes checks 1 to 3 of the conformance harness over `prepare`, `cutover` and `verify` |
| H23 | `hostkeeper_daemon_ssh` | H20 | an `authorized_keys` written by Rust keeps every line outside the managed block |
| H24 | The Linux daemon's packages (static program, SBOM) and its gate | K60, K61, H20 to H23 | the packages' file lists equal the Rust ones'; release: the gate of 5.3, items 1, 4, 5 and 7 |
| H25 | The first switch of one canary host group: an operator step | H24 | the gate of 5.3 on that release |
| H26 | `hostkeeper_coordinator_update` (with `db-backup`) | K25, K31, K36, K60, K61, H3 | the updater's cases of `crates/xtask/src/coordinator_update` on a stand-in registry; it never downgrades; a failed start restores the old container |
| H27 | `hostkeeper_pxe`, `_packets`, `_seed` | K36, K56, K60, H17 | the packet goldens; the seeds' goldens; a boot set whose seal does not match is not served |
| H28 | `hostkeeper_hk` and the `hk` program | K25, K31, K60, H1 | the command table and help equal the Rust golden; `hk` against a stand-in coordinator; a missing token file is refused by name |
| H29 | The Mac: `hostkeeper_launchd`, the `macos-pkg` installer, `hostkeeper_daemon_mac`, `hostkeeper_bootstrap`, the Mac's enroll claims | K44, K54, K59, H20 | the plist goldens; release: `macos-test` and `macos-device` against the Mojo programs |
| H30 | The macOS package and the first switch of one Mac: an operator step | H29, H33, open question 6 | the gate of 5.3 on that release |
| H31 | All hosts and all coordinator deployments on Mojo: operator steps, one group at a time | H15, H25, H30 | the gate of 5.3 on each release |
| H32 | Delete the Rust crates, after every host and deployment has run Mojo for a set time | H31 | a deletion with no test of its own: the gate of 5.3 passes with no Rust crate left but the gates, the generators and `xtask`, and the supersession check (rule B22) |
| H33 | The binary directory holds a runnable directory per version (the program and its `lib/`), in the Rust daemon and in the Mojo port; hello's `.pkg` takes `--libs` | H16, H20, H29 | a runnable directory staged, checked, handed over to, returned to, rolled back from and seeded, each refusal by name; the previous release started beside a directory version; the loader runs a staged runnable directory through `current` and `next` on a farm Mac and on Linux |

## 7. Decisions this page makes

- **D1.** The Mojo programs do what the Rust ones do on main at the time of each step, no more.
- **D2.** One komira package list and one K numbering with tierstore's and jobscheduler's pages; this page's steps are
  K46 to K61.
- **D3.** The Mojo daemon is the next release of the same package `hostkeeper`, not a new package or channel; a host
  switches by its own self-update and back by `force_rollback`.
- **D4.** `hostkeeper_hook` holds the whole contract, both sides and the harness, built from `crates/hostkeeper-hook`
  (K26 and K46).
- **D5.** The Mojo coordinator serves Postgres only. The file store, `backup`, `restore`, `export` and `transfer` stay in
  the last Rust release until item C9 of [coordinator-storage.md](coordinator-storage.md).
- **D6.** The first coordinator switch is stop-first, with no overlap of a Rust and a Mojo instance; overlap of Mojo with
  Mojo comes after a soak.
- **D7.** The gates (`hostkeeper-contract`, `hostkeeper-privileged`, `hostkeeper-ui-tests`, the Rust form of the harness)
  stay Rust until the last switch, each taking the program under test by path.
- **D8.** Threads come in fixed lanes on the work-stealing runtime, with today's sizes where today has a size (section 3).
  There is no growing pool and no thread per event.
- **D9.** No new configuration key and no new flag comes with the port: the Rust loaders refuse what they do not know,
  and a switch back must read the same files.
- **D10.** The Rust tree keeps its normal work during the port. A step ports main as it is when the step starts.
- **D11.** The operator web app stays static HTML, CSS and JavaScript, served by the Mojo coordinator.
- **D12.** The generators of checked-in code (the `hk` command table, the UI's client) and the additive check of the
  protos stay Rust tools, with freshness tests.
- **D13.** No program that ships static today ships as Mojo before komira links Mojo programs statically (K60); the
  release's static-link check is not weakened.
- **D14.** The coordinator in its container image is the first shipped Mojo program; then the Linux daemon; then the
  updater, `pxe` and `hk`; then the Mac.
- **D15.** No cryptographic code is written in Mojo. Every primitive is an existing audited C library (aws-lc, and
  libsodium for Argon2id), wrapped through FFI in `crypto` behind a safe API; the SSH transport stays minimal: one key
  exchange, one cipher, Ed25519 only (section 2.5).

## 8. Open questions

Each question has the recommended answer.

1. Can komira link a Mojo program statically (K60), for glibc and for Alpine's musl? **Ask komira's owners for a design
   first.** If it cannot, ship only the coordinator's image as Mojo (it carries its libraries; the distroless base becomes
   one with the Mojo runtime libraries, checked by the image's tests), and keep the daemon, `pxe`, `hk` and the updater
   Rust: the daemon runs on every Linux the farm has and updates itself by copying one file.
2. Does jobscheduler's page take this page's source for `hostkeeper_hook` (D4)? **Yes**: the contract's own crate is here,
   jobscheduler's agent already depends on it for the harness, and the harness needs the updater side. jobscheduler's K26
   keeps its number and its tests; K46 adds the rest.
3. Does tierstore's page move its hook's shared part to `hostkeeper_hook`? **Yes**, as jobscheduler's open question 1
   recommends; tierstore keeps its steps and its record (its step T18).
4. Which coordinator deployment is live, the container service or the compose file with the updater? This repository
   documents both (`release.yml`, `docs/deploy/coordinator/README.md`). **Assume a service with start-first updates**, and
   make the first Mojo deployment stop-first by hand (D6).
5. Are the frozen JSON routes other than `POST /v1/heartbeat` still called? **Port them** until a count of calls, read
   from the edge, shows none for a set time; every Rust daemon's first heartbeat needs the heartbeat route, so that one
   stays while any Rust daemon exists.
6. Does komira build, sign and package a Mojo executable for macOS arm64? **Answered: komira builds it; this repository
   signs and packages it.** komira's darwin-arm64 `mojo_binary` makes a runnable directory (the program names its
   runtime libraries `@rpath/...`, its one run path is `@loader_path/lib`, and `lib/` beside it holds them), so a Mojo
   program runs on a Mac with no Mojo installed. Signing and the `.pkg` stay in this repository's release, as for the Rust
   programs: `sign-code` signs every Mach-O of a runnable directory, `lib/` included, with the Developer ID Application
   identity and the hardened runtime, and runs each signed program (`--version`, `--help` for hostkeeper-bootstrap, which has no `--version`; empty environment) before anything is
   packaged; the `.pkg` lays the program and its `lib/` out together. No entitlement: library validation under the
   hardened runtime loads only libraries of the program's own Team ID, which one Developer ID gives every file. Measured
   on a farm Mac (macOS 27.2) with a Mojo program: (A) as linked, ad hoc, it runs; (B) signed ad hoc without the runtime,
   it runs; (C) signed ad hoc with the runtime, dyld refuses `lib/libKGENCompilerRTShared.dylib` ("mapping process and
   mapped file (non-platform) have different Team IDs": an ad-hoc signature has no Team ID); (D) C with
   `com.apple.security.cs.disable-library-validation` runs, an entitlement refused here because it lets any library load
   into a daemon that runs as root. So the macOS runner checks B, and the signing run checks the hardened runtime.
   A runnable directory cannot be one file of the binary directory, so step H33, which step H30 needs, makes each
   version of it a file or a runnable directory ("What step H33 settled").
7. Which capability words does the first Mojo daemon serve? **The fourteen of 5.4 item 6, on Linux with apt only.** The
   rest come with steps H21 to H23 and H29, each announced only when served; the canary group of H25 is one whose hosts
   need no maintenance turn, SSH setup or hardware reports.
8. Does the first Mojo coordinator need the SSH terminal (K53), the largest new komira package? **Yes**: it is an
   operator's feature today, and a switch must not take one away. If K53 is late, the switch waits; the tunnel and the
   certificates do not depend on it.
9. Where do the UI's JavaScript tests run once no Rust coordinator is left? **Keep the Rust harness as a gate** (D7)
   while the Rust tree exists; its real-router test takes the coordinator by path (H4). Moving the page tests to komira's
   pinned Node is a later change with its own pull request.
10. Is the coordinator IPv6-capable in Mojo from the first release? **Yes** (K55): its configuration accepts IPv6 listen
    addresses and URL literals today (`config_listen.rs`, `crates/hostkeeper-config/src/url.rs`).
11. Where does `db-backup` live? **A second verb of the Mojo `hostkeeper-coordinator-update`**: both run on the coordinator
    machine beside the container runtime, and both are shipped code that `xtask` holds today.
12. Which roots does `hk` trust for its two calls outside the coordinator (the CI runner's token request, Apple's published
    root)? **komira's bundled roots**; the calls to the coordinator keep trusting only the CA file given.
13. Does the store lane move to `db_postgres`'s reactor-driven queries later? **No, not in the port**: the store's session
    locks are per session; revisit after the switch with a measurement, as jobscheduler's page answers its question 5.
14. Does any deployment set `--password-parallelism` above 1? libsodium computes Argon2id with one lane only, so it
    cannot verify a stored hash with `p` above 1. **Read the flag of each deployment before K48.** If none sets it, vendor
    libsodium; if one does, vendor the Argon2 reference implementation that libsodium's code comes from (the Password
    Hashing Competition's `argon2`, CC0 or Apache-2.0), under the same safe function in `crypto`.

## Appendix: how the numbers were measured

Production lines, from the root of this repository, with the rule of both sibling pages:

```text
prod() { find "$@" -name '*.rs' ! -name '*_tests.rs' ! -name 'tests.rs' ! -name 'testing*.rs' \
  ! -path '*/tests/*' ! -path '*_tests/*' ! -path '*/benches/*' ! -path '*/examples/*' | xargs cat | wc -l; }
prod crates/<crate>                                        # one crate
cd crates/hostkeeper-coordinator/src && prod decide.rs decide group_decision_support.rs ...   # one row
```

A row's count is `prod` over the `<name>.rs` file and the `<name>/` folder of each module it names (a name with no folder
or no file is skipped). `examples/hello` is measured with the same `find` without the `*/examples/*` exclusion. The `ui/`
count is `wc -l` of its `.js`, `.css` and `.html` files outside `ui/vendor` and `ui/gen`.

The total is 265,433 lines for the 33 crates under `crates/` (measured): 94,949 for the coordinator, 48,164 for the
daemon, 29,601 for `xtask`, and 92,719 for the other 30. `examples/hello` is 1,580. The komira facts are from
`src/<package>/README.md`, the files named in each row and the searches named on this page.
