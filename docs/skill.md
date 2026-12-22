# Operating hostkeeper with hk

`hk` is the operator's command line of a hostkeeper coordinator: every command is one call of the
coordinator's JSON gateway, and its answer is the gateway's JSON on stdout. This skill says how to
form a command, how to read what comes back, and which calls change the fleet.

## Before a call

`hk` needs the coordinator's private listener, the CA its certificate chains to, and an operator
token. `hk settings init` writes them once into `$HOME/.hostkeeper/hk.toml`, and every command then
takes them from there; `--endpoint`, `--ca-file` and `--token-file`, given before the service,
override the file. The token is read from a file only its owner may read, or from stdin with
`--token-stdin`; it is never an argument.

## The shape of a command

`hk <service> <method> [flags]`, both in kebab case as the protos name them: `Releases.Converge` is
`hk releases converge`, `HostGroups.Move` is `hk host-groups move`. Each request field is a flag
named after it (`node_id` is `--node-id`). A message, a oneof, `bytes` or a map that is not
`map<string, string>` comes only through `--request FILE`, a JSON object the flags add to. A secret
field is read with `--<field>-file PATH` or `--<field>-stdin`, never a flag of its own.

`hk --help`, `hk <service> --help` and `hk <service> <method> --help` print the rules, the
methods of a service and the flags of a method; the command reference of this skill is that help,
command by command. Read it before guessing a flag: a flag `hk` does not know is a usage error,
exit 2, and nothing is sent.

## Reading the answer

The answer is the gateway's JSON, proto3's canonical form: field names in lower camel case, a
64-bit integer as a decimal string, an enum as its value's name. The exit code says how the call
ended:

| exit code | meaning |
|---|---|
| 0 | the call succeeded |
| 1 | no answer, an answer that is not the gateway's, or any other refusal |
| 2 | a usage error, or the coordinator refused the request (`INVALID_ARGUMENT`, `FAILED_PRECONDITION`) |
| 3 | the coordinator refused the caller (`UNAUTHENTICATED`, `PERMISSION_DENIED`) |

A refusal whose reason is a word prints `refused: <reason>` on stderr, a word to act on, such as
`not_in_host_group`.

## Reads and writes

A method whose comment says "Changes nothing" only reads: `list`, `get`, `converge` and the like
can be called freely. Every other method changes the fleet, is audited under the token's name and
many take a `--reason`: setting a desired version starts a rollout, a hold or a force acts on hosts.
Ask before running a write that the person did not ask for by name, and never force a host past
its rollout to save time.

## Examples

Each is one command, with what it does in its comments; the docs build runs each against a fake
gateway and holds the request it sends to the one written beside it.

- [How far a service's hosts are from its desired version](examples/releases-converge.hk): a read.
- [Moving a host into another host group](examples/host-groups-move.hk): a write, with its reason.
