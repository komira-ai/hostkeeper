# The operator's command line, `hk`

`hk` is the command line of hostkeeper's coordinator for operators and CI. It is one program,
built from the protobuf services of `hostkeeper-proto`: each command calls one method of the
coordinator's JSON gateway ([gateway.md](gateway.md)), and the SSH tunnel to a host is built in.
This page says how its commands are organised and what they share. The reference of every
command, flag and help text is a build output, never checked in. The docs site's build publishes
it at `/reference/cli/`, made from `hk --help`, and the request and response messages of each
method at `/reference/api/`, made from the operator API's descriptor set; the site's skill for
agents carries the command reference too. The text is always at hand from the program itself, and
the messages in the protos (`crates/hostkeeper-proto/proto`):

- `hk --help`: the rules, the global flags, the exit codes and the services;
- `hk <service> --help`: the methods of one service;
- `hk <service> <method> --help`: the flags of one method.

## The program

`hk` is released as `hk-<version>-<platform>.tar.gz` for `linux-x86_64`, `linux-arm64` and
`macos-arm64`, attested like every other asset of a release
([deploy/verify-a-release.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/deploy/verify-a-release.md)). The archive holds the one file `hk`.
`hk --version` prints `hk <version>+<first 12 hex digits of the commit>`. The program puts `hk:`
before its diagnostics whatever file name it is run as. It needs no bash, no curl and no jq, and
runs no other program for a gateway call.

The host API (`hostkeeper.agent.v<n>`), whose caller is the daemon, has no command: the gateway
never serves it.

## Commands

Every command of a service is one method: `hk <service> <method>`, both in kebab case as the protos
name them, so `Releases.SetDesired` is `hk releases set-desired` and `HostGroups.Put` is
`hk host-groups put`. A method added to an operator service is a command of the next build with no
hand edit: the command table is generated from the descriptors when `hostkeeper-proto` is built,
and `hk` reads it when it is built. A streaming method has no command, except that `Ssh.Tunnel` is
what `hk ssh-proxy` calls.

A request field is a flag named after it (`node_id` is `--node-id`). A message, a oneof, `bytes`
and a map other than `map<string, string>` come only through `--request <file|->`, a JSON object
that the flags add to. A secret field is never a flag: it is read with `--<field>-file <path>` or
`--<field>-stdin` and never printed. `hk --help` gives the rules in full.

The answer, the gateway's JSON, goes to stdout or to `--response-file`; diagnostics go to stderr. A
refusal prints `refused: <reason>`. A call refused `invalid_request` asks the coordinator's version
once more, with no token, and prints `coordinator_older` when the coordinator is older than this
`hk` ([gateway.md](gateway.md#the-coordinators-version)).

Some commands are written by hand rather than generated, and each has its own `--help`:

- `hk ssh`, `hk ssh-proxy`, `hk ssh-revoke` and `hk ssh-status`: the SSH tunnel through the
  coordinator, with one-host certificates (`docs/operations/ssh-ca.md`). `hk ssh-known-host` is run
  by ssh itself, not by hand.
- `hk xcode add` and `hk xcode verify`: written by hand, and listed after the generated methods of
  the service `xcode` by `hk xcode --help`; they bring an Xcode archive into the coordinator's store
  and check one ([operations/xcode-releases.md](operations/xcode-releases.md)). `hk xcode-push` is
  a second name of `hk xcode add` for one release.
- `hk releases wait`: written by hand, and listed after the generated methods of the service
  `releases` by `hk releases --help`; it waits for the fleet to converge on a version in held
  calls of `Releases.WaitConverged`, each with a token of its own.
- `hk settings init`: writes `$HOME/.hostkeeper/hk.toml`, the defaults of `--endpoint`,
  `--ca-file` and `--token-file`.
- `hk tailnet-wait`: run by a CI job right after it joined the tailnet, waits until the
  coordinator answers ([deploy/ci-client.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/deploy/ci-client.md)).

## Global flags

A global flag comes before the service. `--endpoint`, `--ca-file` and `--token-file` may come from
the settings file instead; a flag on the command line wins over the file.

<!-- global-flags -->
| flag | value | default |
|---|---|---|
| `--endpoint` | URL | |
| `--ca-file` | PATH | |
| `--token-file` | PATH | |
| `--token-stdin` | | |
| `--github-oidc-audience` | AUDIENCE | |
| `--response-file` | PATH | |
| `--timeout-secs` | SECONDS | 30 |
| `--help` | | |
| `--version` | | |
<!-- /global-flags -->

## Exit codes

The exit code of a call follows the code of the gateway's answer
([gateway.md](gateway.md#errors)):

<!-- exit-codes -->
| exit code | meaning | gateway codes |
|---|---|---|
| 0 | the call succeeded | |
| 1 | anything else: no answer, an answer that is not the gateway's, or any other code | CANCELLED, UNKNOWN, DEADLINE_EXCEEDED, NOT_FOUND, ALREADY_EXISTS, RESOURCE_EXHAUSTED, ABORTED, OUT_OF_RANGE, UNIMPLEMENTED, INTERNAL, UNAVAILABLE, DATA_LOSS |
| 2 | a usage error, or the coordinator refused the request: INVALID_ARGUMENT or FAILED_PRECONDITION | INVALID_ARGUMENT, FAILED_PRECONDITION |
| 3 | the coordinator refused the caller: UNAUTHENTICATED or PERMISSION_DENIED | PERMISSION_DENIED, UNAUTHENTICATED |
<!-- /exit-codes -->

A test of `hostkeeper-hk` holds the two tables above equal to the code.
