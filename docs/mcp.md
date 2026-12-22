# MCP server

`hk-mcp` lets an agent, such as Claude Code, call the coordinator's operator API as MCP tools. It is buildrules' protomcp with a
catalog made from the operator protos, and it runs each call through `hk` on your machine, with your settings file and your token:
the server holds no credential, and every setting it has is a flag.

## What an agent can call

Each method of `hostkeeper.operator.v1` that the protos class as a read or a write is one tool, named `<service>_<method>` in snake
case: `Releases.Converge` is `releases_converge`. An agent calls `releases_converge` with `{"service":"web"}`; in Claude Code the
full name is `mcp__hostkeeper__releases_converge`. A tool's arguments are its method's request as JSON, checked against the
request's JSON Schema before anything runs, and its result is the coordinator's answer.

- A read changes nothing, and is listed by default.
- A write is listed, and may be called, only when the server is started with `--allow-writes`.
- A stream, a call held open (`Releases.WaitConverged`), a method that switches every host at once (`Releases.Force`), and a method
  whose request or answer holds a secret (`ApiTokens.Create`, `Users.ResetPassword`, the MDM secrets) are never tools. The test
  `crates/hostkeeper-proto/tests/mcp_access.rs` holds the class of every method and why.
- The `Mdm` service, which no longer serves (every method answers `UNIMPLEMENTED`), has no tools: docs/docs.toml's `[api.excluded]`
  names each of its methods with that reason.

The server's first line on stderr says how many tools it lists, and whether the writes are among them. Started with no request on
its standard input, it says that line and ends; here is the part of it after the counts, without and with `--allow-writes` (a server
that refuses to start says why on that line instead, and the block prints it whole). Installed, `hk-mcp` reads its catalog from
`hk-mcp.catalog.json` beside it; this block names the catalog the build made with `--catalog`:

```sh
bin=$(command -v hk-mcp)
catalog="${bin%/*}/hk-mcp.catalog.json"
started=$(hk-mcp serve --catalog "$catalog" --call hk < /dev/null 2>&1) || true
echo "${started##*tools listed, }"
started=$(hk-mcp serve --catalog "$catalog" --call hk --allow-writes < /dev/null 2>&1) || true
echo "${started##*tools listed, }"
```

```output
write tools left out (no --allow-writes)
write tools served (--allow-writes)
```

When a session opens, the server hands the agent [a page of instructions](https://github.com/komira-ai/hostkeeper/blob/main/docs/mcp-instructions.md): what the tools are, to start from
a read, and what a failed call means.

## Build it

`hk-mcp` is not in a release: build it from a checkout with Buck2, on the farm as every target of this repository.

```sh no_run
buck2 build //:docs_mcp --show-output
```

The target makes two files side by side: the program, `docs-mcp`, and its catalog, `docs-mcp.catalog.json`. Copy both into a
directory on your PATH as `hk-mcp` and `hk-mcp.catalog.json`. The program reads the catalog named after itself, beside itself, so
the two keep their names and stay together.

## Set it up

`hk-mcp` gives `hk` no endpoint and no token: `hk` reads them from its settings file, `$HOME/.hostkeeper/hk.toml`, as it does in a
terminal. Write the file once, putting for `<private-listener>` the coordinator's private listener, for `<ca.pem>` the absolute
path of its CA certificate and for `<token-file>` the absolute path of the file holding your token ([the operator's command
line](operator-cli.md) says more of each value):

```sh no_run
hk settings init --endpoint "https://<private-listener>" --ca-file "<ca.pem>" --token-file "<token-file>"
```

Then name the server in your project's `.mcp.json`:

```json
{
  "mcpServers": {
    "hostkeeper": {
      "type": "stdio",
      "command": "hk-mcp",
      "args": ["serve", "--call", "hk"]
    }
  }
}
```

or add it with Claude Code's own command:

```sh no_run
claude mcp add hostkeeper -- hk-mcp serve --call hk
```

To let the agent make writes too, add `--allow-writes` to the arguments; each write tool is then listed with MCP's hint that it may
change state.

```json
{
  "mcpServers": {
    "hostkeeper": {
      "type": "stdio",
      "command": "hk-mcp",
      "args": ["serve", "--call", "hk", "--allow-writes"]
    }
  }
}
```

## What a call runs

A call whose arguments fit the input schema runs `hk <service> <method> --request -` (`hk releases converge --request -` for
`releases_converge`), with the arguments on its standard input and an environment of `HOME` alone: no PATH, no token and no other
variable of the server's reaches it. `hk` reads its settings file, makes the call and prints the answer, which the agent gets
whole. A call that fails gets one fixed sentence with `hk`'s exit status, never `hk`'s own output: 1, the coordinator could not be
reached or failed; 2, the request was wrong; 3, the operator may not make the call. `hk-mcp serve` also takes `--timeout-secs`
(with its default), `--max-output-bytes` and `--max-concurrent`; tools/docs/README.md of buildrules says each.

The server speaks MCP over its standard input and output, in the current revision of the protocol (each request names it) and in
the two before it (a session opened by `initialize`).

The docs build tests all of this on every change: `//:mcp_examples` starts the server of [the example file](examples/mcp.json) the
way it names it, over the real `hk`, against a stand-in gateway, and runs the cases and the protocol sessions of
`crates/hostkeeper-contract/tests/bin/mcp.rs`.
