# The README's hk block with its flag misspelt

The block of README.md that runs `hk --help`, with `--help` written `--hlep`, and README's output
fence beside it. hk refuses the flag and exits 2, so the docs build of this page fails, as
`readme_help.rs` (crates/hostkeeper-hk/tests) says.

```sh
hk --hlep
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
