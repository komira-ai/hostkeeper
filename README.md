# hostkeeper

hostkeeper is the generic host lifecycle system: it installs, updates, rolls back,
health-observes and retires the services that run on a host. It knows no service by name. Each
service tells it what to do through a hook that ships in the service's own package.

It is made of two programs:

- **one daemon per host**, `hostkeeper daemon`, a single root process. Its config,
  `/etc/hostkeeper/hostkeeper.toml`, is the only trust root of the host: the coordinator, the
  release channel, the signers it trusts and its bounds ([an example](docs/examples/hostkeeper.toml)). A service ships as a native package, a `.deb` or a `.pkg`,
  whose hook is the command its manifest names ([packages-native](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/packages-native.md)).
  The daemon places each version read-only under `/var/lib/hostkeeper/packages`, keeps `current`
  and `previous`, and links the units and files itself ([tree digest and seal](docs/tree-digest.md)).
  It runs the hook (`prepare`, `cutover`,
  `verify`, `cleanup`, `rollback`) as root, each step in a transient systemd unit bounded by
  `RuntimeMaxSec` only. That is safe because the hook came byte for byte from the package that a
  trusted signer attested when it was published. The conformance suite runs in the service's own CI
  ([docs/conformance.md](docs/conformance.md)); nothing confines a hook at runtime;
- **one coordinator**, `hostkeeper-coordinator serve`, which places hosts in host groups (each
  group lists the packages its hosts run) and holds the desired version of each package per group, and moves hosts to it stage by stage, each service by its update
  plan. It keeps its state in one Postgres database, the desired versions, every operator change,
  the enrollment store and an append-only audit log, and takes the database's lock so that a second
  coordinator refuses to start; the plain files it kept before stay selectable as the way back
  until they are removed ([docs/operations/coordinator-state.md](docs/operations/coordinator-state.md),
  [design](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/coordinator-storage.md)). Operators use it through the operator API,
  `hk`, the generated command line ([docs/operator-cli.md](docs/operator-cli.md)), and the web UI (`ui/`). A new
  host asks the coordinator to enroll it, and an operator approves the request. Macs enroll through
  the same approval, after a small bootstrap package that Apple Business device management installs
  puts the daemon and its config on them ([macOS](docs/macos.md)); the coordinator no longer runs an
  MDM of its own ([coordinator-mdm.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/coordinator-mdm.md), superseded). The operator
  API serves a `Maintenance` service whose runs the coordinator stores: `Maintenance.Schedule`,
  `Maintenance.List`, `Maintenance.Get` and `Maintenance.Cancel`; `Maintenance.RetryHost` and
  `Maintenance.PutBack` queue an operator's act for the daemon of a host whose turn halted.

Every API is a protobuf service, and the command line is generated from those definitions.

**hostkeeper is pre-release.** There is no release yet. Two programs are built from source: the
one host program, `hostkeeper daemon`, which serves nothing on the host and runs the orders the
coordinator sends in its heartbeat replies (status, abort and clearing a step record go through
`hk`, see [docs/admin.md](docs/admin.md); see
[Running the daemon](#running-the-daemon)), and the
update coordinator, `hostkeeper-coordinator serve`. The parts are being moved here from
[kbf](https://github.com/komira-ai/kbf), where they were developed first
([MIGRATION.md](MIGRATION.md)).

## What is built

| crate | what it holds |
|---|---|
| [`hostkeeper`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper) | the binary: `hostkeeper daemon`; it only forwards to `hostkeeper-daemon` |
| [`hostkeeper-daemon`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-daemon) | the daemon: start-up and its lock, the order executor with its locks and try rules, the held halts, and the enrollment and heartbeat loops (no socket: `hostkeeper admin` and the admin socket are gone) |
| [`hostkeeper-console`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-console) | the console's library (docs/design/console-broker.md, C1 and C2): the console operators file (who may open a console and who may also change power), the targets file (the address of each BMC and Mac by MAC) and the BMC credential (a secret file, printed redacted), the reason of a console audit line, the `ipmitool` port with a scripted double, a Linux server's power and boot-device calls over it (each after a check that the BMC has the host's BMC MAC), and the console sessions |
| [`hostkeeper-config`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-config) | the strict loader of `hostkeeper.toml`, the manifest of an installed version with its refusals, the owner and mode check of a trusted file, and the name and path grammars |
| [`hostkeeper-hook`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-hook) | the contract between the host and a service's update hook, and the conformance harness a service tests its hook with (feature `conformance`) |
| [`hostkeeper-install`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-install) | the installer contract (`stage`, `activate`, `retire`, `remove`), the registry of the installers the daemon is built with (`apt`), which installers a daemon announces from its platform and the host's `os-release`, and the repository installer with its `apt` backend (the host's repository entries under `/etc/hostkeeper/repositories/`, stage, activate, rollback, remove and drift), the sealed version directory published from a staging directory an installer filled, and the `macos-pkg` installer of a signed flat `.pkg` (signers file, signature, shape, stage, activate, remove, drift, receipts and record) over ports for the Mac's tools ([design](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/packages-repositories.md) section 4.7) |
| [`hostkeeper-steps`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-steps) | the step runner: the step record and its resume, the dead-man, the layout of versions with `current` and `previous`, the seal of a version, and the transient systemd unit of one step |
| [`hostkeeper-package`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-package) | fetching an entry's artifact by its pin from the host's stores within bounds, the stores file, and the offline check that a trusted signer attested a release asset |
| [`hostkeeper-placed`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-placed) | linking a package's units and files from `current` into their system paths, with `placed.json` written ahead |
| [`hostkeeper-observe`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-observe) | the service observer: liveness from the service manager, the version confirmed by the running executable, and the health URL |
| [`hostkeeper-link`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-link) | the daemon's heartbeat loop over ports: facts out, orders to the executor, verdicts resent until acknowledged; gRPC over mutual TLS |
| [`hostkeeper-enroll`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-enroll) | how a daemon gets and keeps its host certificate: the P-256 key, the request, the signed poll, and renewal at half life |
| [`hostkeeper-launchd`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-launchd) | the macOS side behind existing ports: launchd labels and plists, the `launchctl` port, service manager, unit control, process probe and the step launcher (`LaunchdLauncher`) ([macOS](docs/macos.md)) |
| [`hostkeeper-openrc`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-openrc) | the OpenRC side of an Alpine host behind existing ports: unit control over `rc-service`, the observer's service manager over `rc-service status` and supervise-daemon's child pid, and the step launcher (`OpenrcLauncher`: each step a child process group of the daemon, bounded and killed by it) ([design](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/two-programs.md) section 4.6) |
| [`hostkeeper-pxe`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-pxe) | the `pxe` program, shipped as the `pxe` `.deb` (`/usr/lib/pxe/pxe` and `pxe.service`, installed by the daemon when the host's group lists it; two-programs.md section 6.1): `pxe update-hook prepare`: the boot sets and debs of a release downloaded into a new directory, `netboot.json` and each deb attested by the daemon config's trusted signer through the daemon's verifier, the ISO and the kernel, initrd, shim and GRUB taken out of it each held to its pin, and a seal over all of it (item N8); `pxe serve`: that directory checked against its seal and served by proxyDHCP or behind the router, TFTP and HTTP, with the menus and seeds, only to the machines the coordinator's inventory may install, after a drop to an unprivileged user ([design](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/network-install.md), item N9); the other hook steps cut over, verify, roll back and clean up the boot sets |
| [`hostkeeper-pxe-packets`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-pxe-packets) | the packets of network install, with no socket and no inventory: proxyDHCP offers and ACKs for architectures 7, 9, 11, 16 and 19, router-mode learning of each client's address and architecture, and TFTP read requests (only served names, `hostkeeper/boot.efi` as the shim of the learned architecture) and transfers ([design](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/network-install.md), item N7) |
| [`hostkeeper-pxe-seed`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-pxe-seed) | what a network-installed machine boots into: the fixed `grub.cfg`, the install or local-disk menu of a MAC, and its autoinstall seed, each a pure function of the inventory record, the daemon config and the flags ([design](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/network-install.md), item N6) |
| [`hostkeeper-wire`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-wire) | what the coordinator and a host exchange: the heartbeat and its reply, versions, host ids, role names and platforms, the certificate identity, the secret-file rule |
| [`hostkeeper-proto`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-proto) | the protobuf services of the coordinator (`hostkeeper.agent.v1`, `hostkeeper.operator.v1`) and the frozen file of the daemon's former admin socket (`hostkeeper.local.v1`, no code generated from it), the messages of a release (`hostkeeper.release.v1`), the command table `hk` and the UI's generated client are made from, and the compatibility test |
| [`hostkeeper-hk`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-hk) | `hk`, the operator's command line, one Rust binary generated at build time from the command table: every method of the operator API (`hk <service> <method>`), the SSH commands through the coordinator (`hk ssh`, `ssh-proxy`, `ssh-revoke`, `ssh-status`: the byte-stream proxy over `Ssh/Tunnel`, the one-host certificate and the pinned host keys), and `hk xcode add`, which uploads an Xcode archive Apple signed from the operator's Mac to the coordinator's store, [docs/operator-cli.md](docs/operator-cli.md) ([design](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/hk.md)) |
| [`hostkeeper-coordinator`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-coordinator) | the update coordinator: the host groups (the packages, rollout policy and hosts of each), the desired version of each package per group, the repository of each package (`Services.SetRepository`), the heartbeat endpoint, the operator endpoint, the convergence of a fleet, and its state in Postgres (the migrations, the advisory lock and `export`) or in the file store kept as the way back |
| [`hostkeeper-enrollment`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-enrollment) | the coordinator's certificate authority (profile, certificates, key file, CA bundle) and its durable enrollment store |
| [`hostkeeper-oidc`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-oidc) | the verifier of OIDC tokens (CI tokens) against an allow-list, with its issuer keys fetched over HTTPS |
| [`hostkeeper-release`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-release) | the pure checks of a release, shared by the coordinator and the daemon: each platform's list of artifacts, one per installer, with digests, sizes, attestation and locations, and each entry's manifest, by the rules every manifest keeps and those of its installer, against the daemon's version and installers and against the staged tree ([design](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/packages.md), item A1); nothing calls it yet |
| [`hostkeeper-tls`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-tls) | TLS server configuration reloaded from certificate files, with its reload metrics |
| [`hostkeeper-contract`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-contract) | the black-box contract tests of the coordinator's wire (its test build, a process taken by path, `serve` on loopback TCP with mTLS, against stand-in hosts and an operator) and of the daemon's heartbeat (its test build, a process taken by path, its real link against a stand-in coordinator), and the end-to-end test of the docs site's MCP server over the real `hk` against a stand-in gateway, run by the docs site's build; not shipped |
| [`hostkeeper-doc-examples`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-doc-examples) | the checker of the documentation's example files ([`docs/examples/`](https://github.com/komira-ai/hostkeeper/tree/main/docs/examples)): each read by the reader of the program that takes it, the daemon config by the daemon's and the coordinator's files by the coordinator's, run by the docs site's build; not shipped |
| [`hostkeeper-ui-tests`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-ui-tests) | the generator of the web app's API client ([`ui/gen/`](https://github.com/komira-ai/hostkeeper/tree/main/ui/gen), from the protos), and the tests of the operator web app in [`ui/`](https://github.com/komira-ai/hostkeeper/tree/main/ui), run in a JavaScript engine against a fake gateway, with each call of [`ui/calls.json`](https://github.com/komira-ai/hostkeeper/blob/main/ui/calls.json) sent to the real coordinator with an operator's token; not shipped |
| [`hostkeeper-measure`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-measure) | the measurements of the [technical report](https://github.com/komira-ai/hostkeeper/blob/main/docs/report/hostkeeper.html): the measurement plans ([`plans/`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-measure/plans)), a runner that carries a plan out against a coordinator with `hk` alone and records each event (with a dry run), and the pure analysis that turns a run's records into a section of the [results page](https://github.com/komira-ai/hostkeeper/blob/main/docs/report/results/README.md) and a result file; an operator's tool, not shipped |
| [`hello`](https://github.com/komira-ai/hostkeeper/tree/main/examples/hello) | the example service: an HTTP server on loopback and its update hook, packaged for each release, which proves an install, an update and a rollback on the farm ([docs/hello.md](docs/hello.md)) |
| `hostkeeper-testkit` | helpers the tests share |
| [`hostkeeper-privileged`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-privileged) | the tests that run as root against a host's real systemd (and, in the job `openrc-device`, OpenRC in an Alpine container), in `privileged.yml` after a merge to main and in `pr-device.yml` on every pull request, with the workload fixture `hostkeeper-fixture-hook` they drive, the end-to-end update of a tierstore-shaped package through the real coordinator and daemon, and network install end to end (in `net-install.yml` only, which no release waits for): a QEMU guest installed by the real `pxe`, enrolled and given a service, reinstalled and retired (x86-64), and booted to its seed fetch (arm64) ([design](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/network-install.md) section 11, item N10); not shipped |
| `coverage-gate`, `xtask` | the 99% coverage gate, and the CI steps and release verbs |

The operator web app (`ui/`) is static files: HTML, one stylesheet and JavaScript modules, with
no framework and no build step. Its pages (Home, which is the lab, Host, Host groups, Inventory, Enrollment, Audit and the others in the side menu) call
the coordinator's HTTP/JSON gateway with the operator's token, each button one method call,
through a client generated from the protos: `ui/gen/client.js`, one function per method of
`hostkeeper.operator.v1` (`api.releases.setDesired(request)`), with its TypeScript declarations
in `ui/gen/client.d.ts` (the client) and one `ui/gen/<namespace>.d.ts` per proto package (the types). All are
checked in, and a test regenerates them and fails on any difference; `ui/calls.json`, the methods the pages call, is derived from the pages the same way. The
coordinator serves it under `/ui/` of its private listener: the coordinator's container image
holds it at `/usr/share/hostkeeper-coordinator/ui`, which the coordinator serves when started
without `--ui-dir`, and `--ui-dir` names another directory
([docs/ui-serving.md](docs/ui-serving.md)).

The design is [docs/design/hostkeeper-design.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/hostkeeper-design.md).
[docs/design/host-updates.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/host-updates.md) remains the long-form reference for
the hook contract and the step record.

How the commands of `hk` are organised, its global flags and its exit codes are in
[docs/operator-cli.md](docs/operator-cli.md). The reference of every command and flag is built
from the protos and never checked in: `hk --help` prints it, at each level, and the docs site's
build publishes it at `/reference/cli/`, with the request and response messages of every operator
method at `/reference/api/`.
`hkctl` and `hkssh` are gone; use `hk`, with the same flags. Its top level, as this commit's `hk`
prints it (the docs site's build runs the block and compares the output with it, byte for byte):

```sh
hk --help
```

```output
hk 0.1.0: call one method of hostkeeper's coordinator through its JSON gateway.

Usage: hk [global flags] <service> <method> [flags]

Every command is one method: `hk <service> <method>`, both in kebab case as the protos name them (`Releases.SetDesired` is `releases set-desired`), called as one POST of JSON to the coordinator's gateway over HTTPS. hk is one program: it needs no bash, no curl and no jq, and runs no other program for a gateway call. It puts `hk:` before its diagnostics, whatever file name it is run as.

A request field is a flag named after it (`node_id` is `--node-id`): a scalar takes one value; a bool takes `true` or `false`, so that an absent flag and `false` differ; an enum takes a value's name without its prefix, in lower case, never `unspecified`; a repeated field repeats its flag; a `map<string, string>` repeats `--<field> key=value`. A flag takes its value as `--flag value` or `--flag=value`; a value that starts with `--` only as `--flag=value`.

A message, a oneof, `bytes` and any other map come only through `--request <file|->`: a JSON object, `-` for stdin, which the flags add to. A field named both by a flag and by the request file is a usage error.

A secret field (`(hostkeeper.secret)`) is never a flag: it is read with `--<field>-file <path>` (one trailing newline dropped) or `--<field>-stdin`, and never printed. At most one input reads stdin. No token or secret is ever written to a file or put in an argument list or in the environment of a program hk runs: it is read into memory and sent in the request.

The answer, the gateway's JSON, goes to stdout or to `--response-file`; diagnostics go to stderr. A refusal prints `refused: <reason>` when its reason is a token of `[a-z0-9_]{1,64}`. A call refused `invalid_request` makes one more call, with no token, to the coordinator's `GET <endpoint>/v1/version?at_least=<this hk's release>`: when that says the coordinator is older (`409`, or `404` from a coordinator before the route), hk says so on stderr, with the coordinator's version when it gave one, and the reason it prints is `coordinator_older`; any other answer, or none, leaves `invalid_request`.

Four commands are not gateway calls: the SSH tunnel is built into hk. `hk ssh <host-id> [--identity FILE] [--reason TEXT] [-- ssh args]` gets a one-host SSH certificate and runs ssh to the host through the coordinator's tunnel (a word after `ssh` that is not a method of the service `ssh` is a host id). `hk ssh-proxy <host-id>` is the byte stream for `ProxyCommand hk --endpoint URL --ca-file PATH --token-file PATH ssh-proxy %h` in `~/.ssh/config`. `hk ssh-revoke --operator NAME | --serial N | --host <host-id>` revokes certificates. `hk ssh-status <host-id>` shows the host keys pinned for a host and the certificate held. They need --endpoint, --ca-file and --token-file, take no other credential, keep the key, the certificates and the pins in `$HOME/.hostkeeper/ssh`, and read the token from its file. `hk ssh-known-host` is run by ssh itself, as the `KnownHostsCommand` of `hk ssh`, and not by hand.

`hk xcode add [--mac NODE-ID] [<version> | <archive.xip>]` is a method of the service `xcode` that is not a gateway call: on macOS, or with `--mac` on a system without macOS's programs, it brings an Xcode release into the coordinator's Xcode store. With no argument it takes the newest `Xcode_<version>.xip` in `$HOME/Downloads` (or the release waiting in the store, downloaded); given a version it takes that release's archive from `$HOME/Downloads` or downloads it with `xcodes download <version>` in the operator's own session (a two-factor prompt is answered at the terminal); given a file, it takes the file. An archive the store holds ends the run with exit 0; Apple's signature must be on it (`pkgutil --check-signature`: exit 0, `signed Apple Software`, a chain ending at Apple Root CA), its version and build are read from the app `xip --expand` makes (or from the record an earlier run kept), and it is uploaded unmodified and streamed with its progress on stderr: `GET <endpoint>/v1/xcode/<sha256>/upload` says how much of it the store holds, and the rest goes in one `PUT <endpoint>/v1/xcode/<sha256>?version=<version>&build=<build>` with a `Content-Range`, so that a broken connection, an `offset_mismatch` or a `partial_locked` is tried again from the offset the store reports (five tries in all, after waits of 2, 4, 8 and 16 seconds), and a run that stops (`the upload stopped at 7.31 of 11.92 GB; run hk xcode add again to continue`, exit 1) is continued by the next run; a coordinator that cannot resume (its query answers 405) gets the whole archive in one request; a step that fails uploads nothing. Off macOS there is no `pkgutil`, `xip` or `codesign` to run, and `--mac NODE-ID` (or `xcode_mac` of the settings file) names a farm Mac that checks the archive in their place, as a maintenance run of the kind `probe` that names the archive in the store (`hk` waits for the Mac's turn, saying each step, and an archive that fails is removed from the store); on macOS `--mac` is a usage error. It needs --endpoint, --ca-file and --token-file (or the settings file), and takes no other credential; `hk xcode add --help` says each step. `hk xcode-push <version> | <archive.xip>` is a second name for it for one release.

`hk xcode verify [--apple-root FILE | --mac NODE-ID] <archive.xip>` is a method of the service `xcode` that is not a gateway call: on macOS it runs every check of the Mac proof's operator steps on an Xcode archive (the programs, the archive's kind, Apple's signature and published root, a damaged copy and a file that is no archive, the table of contents, and the expansion with its version and build), writes the record of what it found to `$HOME/.hostkeeper/xcode/<sha256>.json` and to stdout, and exits 0 when its verdict is pass and 1 otherwise, asking no coordinator. Off macOS, `--mac NODE-ID` (or `xcode_mac` of the settings file) has a farm Mac check an archive the coordinator's store holds, as a maintenance run of the kind `probe`, and the record is of the same kind with the key `farm`; it needs --endpoint, --ca-file and --token-file. `hk xcode verify --help` says each check.

`hk settings init --endpoint URL --ca-file PATH --token-file PATH` writes the settings file `$HOME/.hostkeeper/hk.toml`, which gives `--endpoint`, `--ca-file` and `--token-file` their default for every command that takes them (a call, the ssh commands and `xcode add`; not `tailnet-wait`, which takes no token). A flag on the command line wins over the file; a flag that neither gives is missing, as without a file. The file is a TOML table of the strings `endpoint`, `ca_file` and `token_file`: an address and two paths, never a token; and, only when written by hand (`settings init` does not write it), `xcode_mac`, the node id of the farm Mac that `xcode add` and `xcode verify` check archives on off macOS, which `--mac` overrides and macOS ignores. A key of another name is ignored, with `hk: <path>: unknown key <name> ignored` on stderr. hk refuses a file, or a `$HOME/.hostkeeper`, that is a link, that another user owns or that its group or others may write, naming the path; `--token-stdin` and `--github-oidc-audience` leave the file's token file unused. `hk settings --help` says what init does.

`hk tailnet-wait [--attempts N] [--interval-secs S]` is not a gateway call either: run by a CI job right after it joined the tailnet, it asks the coordinator's `GET <endpoint>/v1/version`, with no token, up to N times (6 by default) with S seconds between two tries (10 by default), until any HTTP answer comes; when none does, it runs `tailscale down`, then `tailscale up`, and asks as many times again. It ends 0 at the first answer, with one line saying which try it was, and 1 when neither round had one, saying how each ended. It needs --endpoint and --ca-file, takes --timeout-secs for each try, and takes no token; `hk tailnet-wait --help` says each step.

Global flags:
  --endpoint URL
      The coordinator's private listener, as https://<host>[:<port>]. Needed for a call, unless the settings file gives it.
  --ca-file PATH
      PEM certificates of the CA the coordinator's certificate must chain to; no other root is trusted for the coordinator. Needed for a call, unless the settings file gives it.
  --token-file PATH
      Read the bearer token (an operator token) from this file, which only its owner may read; one trailing newline is dropped. The token is never an argument, an environment variable or a line of output. The settings file's `token_file` is the default when no other credential is given.
  --token-stdin
      Read the bearer token from stdin instead.
  --github-oidc-audience AUDIENCE
      In a GitHub Actions job with id-token: write: ask the runner for a fresh ID token for this audience and call with it; `::add-mask::<token>` is printed on stdout first.
  --response-file PATH
      Write the answer to this file instead of stdout.
  --timeout-secs SECONDS
      How long to wait to connect, and for the answer, 1 to 999999; a method that holds the call (a `wait_secs` field) adds its hold.
  --help
      Print the help of hk, a service or a method.
  --version
      Print `hk <version>+<commit>`; only before the service, so a method's own `--version` is its field.

Exit codes:
  0  the call succeeded
  1  anything else: no answer, an answer that is not the gateway's, or any other code
  2  a usage error, or the coordinator refused the request: INVALID_ARGUMENT or FAILED_PRECONDITION
  3  the coordinator refused the caller: UNAUTHENTICATED or PERMISSION_DENIED

Services:
  alerts
      The conditions that need a person.
  api-tokens
      The tokens a script calls with. A token made here belongs to a user, its owner, and acts as that user: every check of who may do what (the console's operators file among them) reads the owner's name, and the audit records the owner as `by` and the token as `api_token`. A token cannot sign in. Revoking it, or disabling or deleting its owner, refuses it from the next call; deleting the owner also removes their tokens. A token of the tokens file has no owner and acts as the operator it is named for. Each mutating call is audited under the caller's name, with the token as the entry's subject: `api_token_create` and `api_token_revoke`.
  audit
      The coordinator's audit log.
  console
      A host's console. One session per host: a second `Open` of a host that has one is refused `console_busy`, and `List` names who holds it. Each call that acts is audited under the caller's name with the host as the entry's node: `console_open`, `console_close`, `power_action` and `boot_device_set`; a refusal of an operator named in the console operators file is audited as `console_denied` with its cause.
  enrollment
      The hosts waiting for an operator to approve their enrollment.
  hardware
      The hosts' hardware event logs. Reading writes no audit entry.
  host-groups
      The host groups: what each group's hosts run, and by which rollout policy. A host is in one group or in none; a host in none is ordered no package (it keeps what it runs). Every group lists `hostkeeper`. There is no built-in group: `all` is a name like any other. Each mutating call takes a reason and answers the audit entry it wrote.
  hosts
      The hosts the coordinator has heard from or enrolled, and what an operator decides about them.
  layout
      The lab's layout. Every write is audited under the caller's name: `layout_name_put`, `layout_row_add`, `layout_row_remove`, `layout_rack_put`, `layout_rack_remove`, `layout_place`, `layout_unplace`, `layout_device_put` and `layout_device_remove`. A write takes an optional reason; without one the audit says "layout edit".
  maintenance
      The maintenance runs. Each call that changes something takes a reason and answers the audit entry it wrote, under the caller's name, with the caller's reason followed by `run <id>`: `maintenance_schedule` (with the host group as the entry's `host_group` when the run names one), `maintenance_cancel`, `maintenance_retry_host` and `maintenance_put_back` (each with the host as the entry's `node_id`). `List`, `Get` and a `Schedule` without `confirm` change nothing and write no audit entry.
  mdm
      No longer served: every method answers UNIMPLEMENTED, the coordinator's MDM having been removed (2026-11-14). The devices of the MDM policy gate, as it was.
  releases
      The desired version of each service, how far the hosts are, and the operator's overrides.
  repositories
      The coordinator's registry of package repositories.
  rollouts
      The update plans of the services: an operator moves a plan on, pauses it and resumes it. Each call is an audit entry under the operator token's name.
  services
      The services the coordinator manages, which hosts run them, and the operator's holds.
  ssh
      Access to the hosts' sshd through the coordinator. Each call is audited under the caller's name; `SignUserCert` as `ssh_cert_signed`, `Revoke` as `ssh_revoke`, `PinHostKeys` as `ssh_hostkey_pinned`, and `Tunnel` as `ssh_tunnel_open` and `ssh_tunnel_close`.
  users
      The people who sign in with a name and a password. A user is an operator, as a token is: there are no roles. Each mutating call is audited under the caller's name, with the user it concerned as the entry's subject: `user_create`, `user_disable`, `user_enable`, `user_delete` and `password_reset`.
  xcode
      The Xcode store. `Remove` is audited as `xcode_remove` (as `xcode_partial_remove` for a partial upload) under the caller's name, with the caller's reason, and the version, build and SHA-256 as its subject; `List` changes nothing and writes no audit entry.

Run 'hk <service> --help' for its methods, and 'hk <service> <method> --help' for a method's flags.
```

Enrolling a node, from its inventory record to its first heartbeat, with every refusal on the way,
is [docs/operations/enrollment.md](docs/operations/enrollment.md). Putting the operators' SSH public keys
on every host, Linux and Mac, from one coordinator file is
[docs/operations/operator-keys.md](docs/operations/operator-keys.md). Installing Apple's Command Line Tools on a Mac
from the coordinator, as root, with no command typed on it, is
[docs/operations/host-prerequisites.md](docs/operations/host-prerequisites.md). Installing a new Linux machine
from the farm LAN with `pxe`, and the router and board checks before the first one, is
[docs/operations/network-install.md](docs/operations/network-install.md); its settings files
are parsed with that program's own parser. How a farm node keeps its LAN address when networkd fails the link,
and what an operator does for it, is
[docs/operations/host-network.md](docs/operations/host-network.md). Setting up the console (the network path to the BMCs,
how the coordinator finds each BMC's address, the console files, `ipmitool` beside the coordinator, the BMC and
BIOS settings) and moving an installed server to the serial console baseline is
[docs/operations/console.md](docs/operations/console.md); its file examples are read by the
console's parsers and its hand step is held to the seed's own files and commands. Updating a
Linux host's security packages and kernel through a maintenance run (the notice of what is due, the
one **Update** button, **Schedule**, and a host that halted in its turn) is
[docs/operations/maintenance.md](docs/operations/maintenance.md); its `hk maintenance` verbs and
the names of its tables are held to the command table and the protos. A test (`crates/xtask/tests/enrollment_doc.rs`)
reads every fenced `hk` line of every Markdown file but the design documents as hk reads
it, against its command table and global flags, so a runbook's command cannot name a method, a
flag or a value hk does not take.

## Build order

The items B1 to B28 of section 12.2 of the design, by theme. "Built" means the code is on `main`.

- **Host daemon.** Built: B2 (the config and manifest loaders), B4 (the daemon; its admin
  socket was deleted by K3 of [two-programs](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/two-programs.md)), B8 (the service observer), B9 (the heartbeat loop), B13 (pruning to the kept versions),
  B22 (self-update of hostkeeper), B3 (`SystemdLauncher`, in `hostkeeper-steps`, which the daemon
  runs each hook step through), B20 (the verbs `abort`, `clear_halt` and `clear_record`, see
  [Operator verbs on the host](#operator-verbs-on-the-host)).
- **Packages and placement.** Built: B5 (fetch, verify, unpack, seal), B27 (placed-path
  linking), B28 (hookless force), B23 (the `install` and `uninstall` orders in the daemon, and
  the placement of services by the coordinator, which since HG8 is by host group alone:
  `Services.Assign` and `Services.Unassign` are refused `placed_by_host_group`), and host groups
  (HG1 to HG8 of [hostgroups.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/hostgroups.md), all built: the coordinator holds
  groups, places each host by its group, decides and rolls out by group, moves a host between
  groups, takes a package's repository from `Services.SetRepository`, moves an older fleet to groups
  through the operator API and refuses `serve --rollout-file`; the Rollout
  page of the web UI has a host groups section;
  [docs/operations/hostgroups.md](docs/operations/hostgroups.md) says what the coordinator does
  with groups, and [MIGRATION.md](MIGRATION.md#from-roles-to-host-groups) the move from roles).
- **Coordinator and rollout.** Built: B6 (the coordinator and operator tokens; its rollout file is retired by HG8),
  B7 (holds, halts, abort, exclude, force with targets, set-desired refusals), and the
  coordinator's state in Postgres (items C1 to C6 of
  [coordinator-storage.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/coordinator-storage.md); the lab's coordinator runs on it).
- **Enrollment.** Built: B16 (certificate authority, enrollment and renewal), B17 (approval).
  Planned: B21 (adopting hosts that run kbf's agent).
- **Operator surfaces.** Built: B1 (the protobuf services, every method of which has a handler),
  B10 (the generated command line: `hk`, over the gateway),
  B24 (the CI client), B25 (the UI).
  Designed: operator login with a username, a password and a browser session, and API tokens
  managed in the UI ([operator-login.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/operator-login.md)).
- **Platforms and packaging.** Built: B11 (deb, rpm, unit, boot-image overlay). Partly built:
  B18 (macOS: `hostkeeper-launchd`, the daemon's Mac adapters, package check and claims, and a
  device run of the daemon under launchd after each merge; no update has run through it on a
  device).
- **Release.** Partly built: B14 (the release workflows and the release verbs of `xtask`; no
  release is published). Built: B12 (the privileged workflow with real systemd,
  `privileged.yml`), B15 (the privileged end-to-end proof,
  `crates/hostkeeper-privileged/tests/tierstore_shaped.rs`).
- **Clean-up.** Built: B19 (the wall-clock lint). B26 (the removal of the old per-service crate
  and its vocabulary) is this change.

## Running the daemon

`hostkeeper daemon` is the one root process of a host. It takes its configuration from flags
only, never from the environment:

| flag | default | what it is |
|---|---|---|
| `--config` | `/etc/hostkeeper/hostkeeper.toml` | the daemon config, owned by root and not writable by group or others |
| `--state-dir` | `/var/lib/updater/state` | a directory per service with its step record, params file and held halt generation, and the daemon's lock file `lock`; the directory of the service `hostkeeper` also holds its binaries (`bin/`) and its list of bad versions (`bad-versions`), see [Updating hostkeeper itself](#updating-hostkeeper-itself) |
| `--packages-dir` | `/var/lib/hostkeeper/packages` | a directory per service with its version directories and the links `current` and `previous` |
| `--facts-file` | `/var/lib/hostkeeper/facts.json` | the host's facts file, on Linux and on a Mac: the host id, host group, platform and labels the coordinator sends (`facts-v1`), written whole, mode 0644, only when they change, before the daemon acts on the order of the same answer, for the services that read them; changing a fact restarts nothing (see [docs/design/hostgroups.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/hostgroups.md) section 6.4) |
| `--notify-systemd` | off | once the boot work is over, send `READY=1` to the notify socket systemd sets for a `Type=notify` unit; without that socket the daemon exits 1 |
| `--ready-file <file>` | none | once the boot work is over, write the file with the daemon's pid: the readiness notice the OpenRC init script removes before a start and waits for after; not with `--notify-systemd` |
| `--package-lock-wait-secs` | `300` | seconds a step of the repository installer (`apt`) waits at most for the host's package manager's lock, from 1 to 3600: apt's own wait (`DPkg::Lock::Timeout`) for an install, a try every 2 seconds for `dpkg --purge` and `apt-mark`, whose wait is logged (`alert=lock_wait`) at its start and every 30 seconds (apt's own wait is not); a lock still held then defers the order (`package_manager_busy`), which halts nothing. The same bound is the maintenance look's: each run of `apt-get update`, a dnf listing or `apk update` that finds the lock held is tried again every 2 seconds for at most this long, and a lock still held then fails the look (`look_failed`, naming the lock) |
| `--keep-versions` | `4` | how many versions of each service the host keeps besides `current`, `previous`, the one its pin names and the ones an unfinished update or force still uses, from 0 to 32: the newest, by the time each was staged. The pin is the file `pins/<service>` beside the state directory (`/var/lib/updater/pins/<service>`): one version, with one newline or none, which root writes with `hostkeeper pin`; a pin that cannot be read, holds anything else or is not root's regular file closed to group and others deletes nothing and is the alert `prune_failed`. The prune after a confirmed switch deletes the rest, and nothing while an update of the service is on trial |
| `--launchd-unload-secs` | `300` | on a Mac, seconds a stop of a service's launchd job waits at most, after `launchctl bootout` exits, for launchd to unload the job, from 1 to 3600: the job is printed every second until it is not loaded, so the start that follows (a force, a hook's restart, a reload) bootstraps it again instead of finding it still draining; a job still loaded then fails the stop with its last printed state. A Linux host does not read it |
| `--maintenance-linux-scope` | `security` | which Linux updates the host reports due in its heartbeat (`maintenance-v1`): `security`, security updates and newer kernels; `all`, every update. A package of hostkeeper's own is never reported; the flag applies to a Linux host alone |
| `--heartbeat-secs` | `15` | seconds between two heartbeats, at least 1; the end of a running order is reported within a second, without waiting for the period |
| `--trusted-root-max-age-days` | `90` | days after which the Sigstore trusted root that package attestations are checked against is reported `trusted_root_stale` and stale in every gRPC heartbeat (`hk hosts get`, the `trusted_root` alert), at least 1; a signal only, package checks go on (see [docs/deploy/verify-a-release.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/deploy/verify-a-release.md#the-trusted-root-on-a-host)) |

At start it loads the config first: a config that does not load stops the daemon with an error
naming the key, and nothing on the host changes. It then takes the lock on the state directory
(one daemon per state directory) and does its boot work. It removes the registration socket
kbf's updater served (`updater/register.sock` in the platform's run directory, `/run/updater`
by default), removes what a crashed package fetch or unpack left, finishes or undoes each switch
of `current` a step record says was begun, and relinks the placed paths that differ from `current`.
It then reads every step record against the host's boot id (kept in `.boot-id` in the state
directory), runs each update left unfinished by a crash or a reboot to its verdict, restarts the
post-success watchers, runs each service's `[hook] boot` step from `current`, and only then tells
systemd it is ready. Only then does it start its two loops, the enrollment loop first: the
enrollment loop gets the host's certificate from the coordinator (a P-256 key made on the host,
a request an operator approves, renewal at half life) and keeps it under `/etc/updater/pki`; the
heartbeat loop reads the certificate under that directory's `current` link at every heartbeat,
and while there is none it says once what it waits for and sends nothing. After every step the
enrollment loop also keeps a copy of the current certificate and key at
`/var/lib/hostkeeper/identity/` (`host.crt`, `host.key`) for the services of the host, readable by
the group `hostkeeper-identity`, which the daemon makes when the host has none (see
[docs/design/host-identity.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/host-identity.md) and the "Host identity" section of
[docs/operations/enrollment.md](docs/operations/enrollment.md)). It then runs the
loops, until an update of hostkeeper itself asks it to exit so that its unit starts the
new binary. This build fetches, verifies and unpacks packages, runs each step of a hook in a
transient systemd unit of its own (the hook's standard error goes to the daemon's journal, under
the unit's name), stops, starts and reloads units through `systemctl`, and observes each
service for `Status`. Its launcher also runs the additive steps (`[hook] boot`, `uninstall`), each
in a transient unit of its own (on a Mac each step and additive step is a launchd job, see
[macOS](docs/macos.md)). Once the host is enrolled, its
heartbeats go to the
config's `coordinator` over mutual TLS, pinned to `ca_sha256` (JSON, then gRPC once the coordinator
advertises it), and the coordinator's orders come back in the replies.

| exit status | meaning |
|---|---|
| 0 | the daemon exited for its own update (see [Updating hostkeeper itself](#updating-hostkeeper-itself)) |
| 1 | the daemon could not start or serve for another reason (the state directory) |
| 2 | a usage error: an unknown flag or subcommand |
| 3 | the daemon config did not load |
| 4 | another daemon holds the state directory's lock |

### Checking a repositories directory

The daemon's start loads `/etc/hostkeeper/repositories/` with its strict loader
([packages-repositories.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/packages-repositories.md) section 3.1), and judges a set
the coordinator sends with the same code before it switches to it (section 3.2). A defective
directory stops the start, and the error names the file. Every file must be root's and not writable
by group or others. A directory that is missing or holds no entry is taken: the daemon announces
no repository installer.

### Operator verbs on the host

The daemon has two operator verbs besides the update orders, `abort` and `clear_record`, and they
reach it as orders in a heartbeat reply (`hk hosts abort`, `hk hosts clear-record`); the
daemon serves no socket. With the coordinator unreachable, root stops the daemon and, for a record,
renames it by hand ([docs/admin.md](docs/admin.md)). Neither verb installs, updates or switches a
version, and neither lifts a halt. To switch a version with the coordinator unreachable, root
stops the daemon and runs `hostkeeper activate` on the host, and `hostkeeper pin` and
`hostkeeper unpin` hold and release the coordinator's orders for a service
([docs/admin.md](docs/admin.md#roll-a-service-back-on-the-host)). `hostkeeper renew` asks the
running daemon to renew the host's certificate at its next enrollment step rather than at half its
life, for the same key and with no approval
([docs/operations/enrollment.md](docs/operations/enrollment.md#renew-a-certificate-now)).

- `abort <service>` stops the service's running step and ends its update. The daemon asks the
  update's runner to launch nothing more (no `rollback`, no `cleanup`), stops the unit of the
  step that runs by name, trying three times, and the update ends `Halt` with the reason
  `aborted_by_operator`. A `prepare` declared `prepare = 0` that does not return is also ended
  by the updater's ceiling of 3600 s, as a deferral with the reason `prepare_ceiling` (its
  `rollback` runs, and the coordinator offers the version again later). When every try to stop the unit fails, the update ends `Halt` with the
  reason `unstoppable`, the daemon logs an alert (`alert=unstoppable_unit`) naming the unit, and
  the unit may still be running: stop it by name (`systemctl stop <unit>`). A step the daemon's
  dead-man could not stop at its bound keeps the service locked (the host's status shows the update under
  way with the reason `unstoppable_unit`), and `abort` is what ends it and lets the service go.
  With no step running, `abort` is refused `nothing_running` and changes nothing.
- An aborted update ends in a halt: the service takes no other order until the coordinator lifts
  the halt (an operator's halt clear, which reaches the host as a halt generation greater than
  the one it holds, in a heartbeat reply or a `clear_halt` order). The `abort` order
  takes no farm slot.
- `clear_record <service>` sets aside a step record that does not read (the record problem
  `unreadable` in the host's status), so that orders run for the service again: the file is
  renamed `step-record.json.corrupt` in the service's state directory, for the operator to read,
  and nothing else changes (not the params file, the held halt or the package directory). A
  record that reads, in any state, or that a newer hostkeeper wrote, is refused `record_reads`.
  A unit that the lost record had started is not stopped, since nothing names it any more: find
  it (`systemctl list-units 'updater-<service>-*'`) and stop it by name before the next order.
  The `clear_record` order (`hk hosts clear-record`) runs this verb, for a
  daemon that announces `clear-record-v1`; its verdict, in the next heartbeat, is `succeeded`
  with the reason `record_cleared`, or the refusal's token.

## Force on a host

When a host is halted or its service is stuck, which of `hk releases force`, `hk hosts retry` and
`hk releases clear-halt` to use is in
[docs/operations/holds-and-force.md](docs/operations/holds-and-force.md#force-retry-or-clear-a-halt-which-one);
the coordinator's readiness restart and its repair of a halted host are forces of its own.

A `force` order (design section 5.6) switches one service to a version with no hook, because a
broken hook is often the thing that is broken. It names the service, the version, the package
digest and a halt generation. **A force cuts running work**: a hooked step of the service that is
running is stopped and its units stop without a drain, the one exception to "drains never cut
work". It takes the service's lock only, never the step lock, so it never waits for another
service's step.

Before anything changes the daemon refuses a force of `hostkeeper` itself (`self_service`), an
order whose service, version or digest breaks its grammar (`invalid_order`), and a resend whose
try conflicts with the step record (`try_conflict`, `stale_try`); a resend of a force that
ended is answered from the record. A force is not refused for a running hooked update of its
service (it stops it), for a standing halt (an order whose halt generation is above the held
one lifts the hold), or for a version below the running one: the host keeps no floor of its
own.

| Step | What changes | What a crash there leaves | What resumes |
|---|---|---|---|
| 1. Have the package | the package is fetched, verified, unpacked and sealed if the host does not hold it under a seal of the order's digest | at most a staging directory, removed later | the resend starts again |
| 2. Read the manifest | nothing | nothing | the resend starts again |
| 3. Check the paths against `placed.json` | nothing | nothing | the resend starts again |
| 4. Flag the running hooked step | the step record of the service gets `forced` | a flagged record; its runner, or the force, closes it `forced_over` | the resend flags it again, which writes nothing |
| 5. Stop that step's unit by name | the unit stops (tried twice) | a stopped unit | the resend stops it again |
| 6. Wait for the runner to yield | the record is closed `Failed`, `forced_over`; no `rollback` or `cleanup` runs | the closed record | the resend goes on to step 7 |
| 7. Take the service's lock | nothing on disk | nothing | from step 7 |
| 8. Write the force record | the step record becomes the force's journal, phase `started` | the journal | the start pass, or the resend, runs steps 9 to 16 from the top |
| 9. Stop the units the version left runs | its `run` units, the target's `run` units that are active, and those `placed.json` holds enabled, stop; a manifest of the version left that cannot be read is logged, and the target's active units are stopped alone | stopped units | the same, again from step 9 |
| 10. Unlink what the target does not list | units are stopped, disabled and unlinked, files unlinked, `daemon-reload` | some links gone, `placed.json` saying which | again from step 9; an absent link is no error |
| 11. Switch `current` | `previous` names the version left, `current` the target | either link whole | again from step 9; a switch to the version `current` names changes nothing |
| 12. Link the target | its units, `WantedBy=` links and files are linked, written ahead in `placed.json` | links that `placed.json` lists | again from step 9; a link already right is left |
| 13. `daemon-reload` | the service manager reads the units | a reload owed in `placed.json` | again from step 9 |
| 14. Start the target's `run` units | the units start | started units | again from step 9 |
| 15. Wait until the run set is live, and settled | one unit must be seen active within `force_start_secs`, polled every second; the units seen active are then watched for `force_settle_secs` (15 by default), and one that stops is started once more, failing `start_failed`, naming the unit, if it is not active again | nothing more | again from step 9 |
| 16. Record the verdict | phase `verdicted` with `Succeeded`, or `Failed` with its reason | the verdict | nothing: a resend is answered from it |
| 17. Report | the verdict, with the order's id and try, is what the daemon's status gives the heartbeat until the next order | the verdict | nothing |
| 18. Prune | when `current` moved, the versions the host does not keep are deleted (see below); a failed prune is an alert and leaves the verdict | a version renamed to `.stage-prune-*`, or a seal with no tree, both removed later | nothing; the next confirmed switch prunes again |

The reasons a force reports: before anything changed, `Failed` before the commit with the
reason of what refused it (`digest_mismatch`, `package_not_found`, `no_space`, `package_failed`,
`manifest_mismatch`, `daemon_too_old`, `path_conflict`), or `unstopped` when the running step's
unit could not be stopped; once the host began to change, `Failed` with `link_failed` (steps 9
to 12, before the commit up to the switch and after it from then on), `daemon_reload_failed`
(step 13) or `start_failed` (steps 14 and 15, blamed on the release). After a failure the host
stays where it is: nothing is rolled back and the daemon does not try again. The repair is a
second force, for instance to the version `previous` names, which is on the host and needs no
fetch. With the coordinator out of reach, root runs the same switch on the host itself,
`hostkeeper activate`, to any version the host keeps, and can pin the service there
([docs/admin.md](docs/admin.md#roll-a-service-back-on-the-host)).

## The versions a host keeps

A host keeps, of each service, the version `current` names and the one `previous` names, so a
rollback to `previous` is a local switch with no fetch; the version its pin names
(`/var/lib/updater/pins/<service>`, one version and at most one newline, which root writes with
`hostkeeper pin` or `hostkeeper activate --pin`); and the newest
`--keep-versions` others (4 by default, 0 to 32), newest by the time each was staged. Only a
whole version (its directory and its seal) is kept for being new; anything else is fetched
again. A pin that cannot be read, holds anything but a version, or is not root's regular file
closed to group and others, deletes nothing and is the alert `prune_failed`. After a confirmed switch (an update that ends
`Succeeded`, `promotion_pending` or not, or a force that moved `current`, whatever its verdict)
the daemon deletes every other version directory of the service, with its seal, under the
service's lock and no other. It keeps the target of the switch, and anything a record says is
still in use: the release an unfinished update replaces, the target of a switch under way, and
a version `placed.json` still lists as `pending`. A version staged by an update that did not
switch stays until the next confirmed switch, so a retry needs no fetch. Nothing is pruned
after a failed, deferred, halted or `forced_over` update, at start, to make room, or while the
service's step record holds an update that is not over and not in the post-success watch (a
trial, which may still switch back): the disk need is `--keep-versions` plus two trees per
service, the pinned one, and the one being staged. `--keep-versions 0` keeps `current` and
`previous` alone. When `current` or `previous` is
missing or names no version, nothing is deleted. A version is renamed to `.stage-prune-*`, then
its seal is removed, then the tree, so a crash never leaves a half-deleted version; the next
prune, or the unpack's own clean-up, finishes the job. A removal that fails is an alert and
never changes the verdict; the next confirmed switch tries again.

## Updating hostkeeper itself

hostkeeper updates itself with an `update` of the service named `hostkeeper` (design section
6.6). A `force` of it is refused (`self_service`); a `force_rollback` of it, which the coordinator
sends when the desired version of `hostkeeper` is set below the one a host runs, takes the same
path as an `update`. The update goes through
five states, and the step record of the service `hostkeeper`
(`<state-dir>/hostkeeper/step-record.json`) says which one it is in:

| state | what is true | what the daemon answers to the order |
|---|---|---|
| ordered | the order arrived; nothing is staged | while another service's step record is `pending`, `running`, or between two steps, or cannot be read: `busy`, and nothing is written. Otherwise the daemon waits for the step lock (a running step of another service is never interrupted) and goes on |
| staged | the package's hook steps ran, and the new binary is in `<state-dir>/hostkeeper/bin/versions/<version>` | nothing yet: the old binary never reports the update succeeded |
| awaiting_restart | the link `<state-dir>/hostkeeper/bin/next` names the new binary and the record is `done` at `cleanup` with `awaiting_restart`, `next` and a start count of 0, written after the link; `current` is not moved. The daemon then exits with status 0 and its unit starts `current`, the old binary, which execs `next` (the process id stays) and raises the count at each exec | `Deferred`, reason `awaiting_restart` |
| confirmed | the new binary started, found the record waiting for itself, finished the switch (`previous` the old binary, `current` the new one), rewrote the record `Succeeded` and removed `next`; the `Deferred` records of other services whose reason is `updater_old` or `daemon_too_old` are removed, so their next order runs | `Succeeded`, from the record |
| fell back | the new binary did not start: after three starts of it that did not settle the update, the old binary (nothing was switched, so nothing is switched back) adds the version to the local list of bad versions, rewrites the record `Failed` after the commit, of class release, reason `self_update_fallback`, removes `next` and runs as the daemon. A start of any binary that is not the one the record waits for, with the count spent, `next` missing or not executable, or its exec failed, settles it the same way. | `Failed` (`self_update_fallback`), from the list, for that version and every later order of it |

The local list of bad versions is `<state-dir>/hostkeeper/bad-versions`, a JSON object
`{"schema":1,"versions":["1.5.0"]}`, mode 0600, keeping the last 64 versions. hostkeeper never
removes a version from it; a list that cannot be read refuses every update of hostkeeper
(`bad_versions_unreadable`) until it can. The coordinator stops ordering a version to a host that
reported it failed.

Before anything is staged, the daemon judges the release by its floor alone ([two
programs](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/two-programs.md), section 4.2), and asks nothing of the new binary. A daemon
older than the floor the release's package declares (`min_hostkeeper`) defers it
(`daemon_too_old`), and a daemon refuses a release older than its own oldest reader
(`OLDEST_READER` in `hostkeeper-steps`, 0.1.194, release R2, the floor the release builder
writes) `Failed` before the commit, of class release (`protocol_unsupported`), because that
release could not read the daemon's files; the release that runs is not judged. **For release
authors:** "can fall back from" means the binary that runs reads every file the new one writes. A
release that changes what hostkeeper writes therefore sets `OLDEST_READER` to the release that
first reads it, and the release builder writes that as the floor of hostkeeper's package. A
release without `bin/hostkeeper` is refused `Failed` before the commit, of class release
(`self_binary_missing`). In each case nothing on the host changes. The binary has no verb
`self-update-protocol`: a daemon older than the floor defers the release before it asks anything.

A release whose package declares a floor above 0.1.53 (`LEGACY_FLOOR`,
`crates/hostkeeper-daemon/src/selfupdate.rs`) has its hook steps built into the daemon: each
succeeds at once, no command of the release runs, and the step record is the one a hook whose
steps do nothing would give.

hostkeeper is licensed under [Apache-2.0](https://github.com/komira-ai/hostkeeper/blob/main/LICENSE). How to contribute is in
[CONTRIBUTING.md](https://github.com/komira-ai/hostkeeper/blob/main/CONTRIBUTING.md), and how to report a vulnerability is in
[SECURITY.md](SECURITY.md). The rules every change to this repository is written and reviewed
against are in [AGENTS.md](https://github.com/komira-ai/hostkeeper/blob/main/AGENTS.md).
