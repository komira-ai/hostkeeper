//! The cases: each starts a server of its own as the example does (`hk-mcp serve --call hk`, and
//! the flags a case adds), talks MCP to it over its stdio, and checks the replies, what the
//! stand-in gateway was asked, and what the server printed.

use serde_json::{Value, json};

use crate::gateway::{CONVERGE, CONVERGE_ANSWER, SET_DESIRED, SET_DESIRED_ANSWER, Seen};
use crate::server::Server;
use crate::setup::{Setup, TOKEN};

/// A case: `Ok` when it passed, else why it failed.
pub type Case = fn(&Setup) -> Result<(), String>;

/// The cases, in the order `check` runs them.
pub const CASES: &[(&str, Case)] = &[
    (
        "catalog_instructions_are_the_page",
        catalog_instructions_are_the_page,
    ),
    (
        "converge_tool_returns_structured_content",
        converge_tool_returns_structured_content,
    ),
    ("write_tool_hidden_by_default", write_tool_hidden_by_default),
    ("write_tool_with_allow_writes", write_tool_with_allow_writes),
    (
        "no_credential_in_child_environment",
        no_credential_in_child_environment,
    ),
    (
        "token_stdin_refused_with_request",
        token_stdin_refused_with_request,
    ),
    ("no_mdm_tool", no_mdm_tool),
    ("secret_method_has_no_tool", secret_method_has_no_tool),
];

/// The methods whose request or answer holds a secret's value (the fields `SECRET_FIELDS` of
/// `crates/hostkeeper-proto/tests/mcp_access.rs` names), each `ACCESS_HIDDEN`.
const SECRET_METHODS: &[&str] = &[
    "hostkeeper.operator.v1.ApiTokens/Create",
    "hostkeeper.operator.v1.Mdm/PutAbmToken",
    "hostkeeper.operator.v1.Mdm/PutPushCertificate",
    "hostkeeper.operator.v1.Mdm/PutSecret",
    "hostkeeper.operator.v1.Users/Create",
    "hostkeeper.operator.v1.Users/ResetPassword",
];

/// The tool names those methods would have, by the catalog's rule (`<service>_<method>` in snake
/// case): a tool of any of them is refused by name too, not only by method.
const SECRET_TOOL_NAMES: &[&str] = &[
    "api_tokens_create",
    "mdm_put_abm_token",
    "mdm_put_push_certificate",
    "mdm_put_secret",
    "users_create",
    "users_reset_password",
];

/// Credentials put into the server's own environment by `no_credential_in_child_environment`,
/// which no command it runs may be given and no output may hold.
const DECOYS: &[(&str, &str)] = &[
    (
        "AWS_SECRET_ACCESS_KEY",
        "decoy-aws-secret-in-the-environment-of-hk-mcp",
    ),
    (
        "HOSTKEEPER_TOKEN",
        "decoy-operator-token-in-the-environment-of-hk-mcp",
    ),
];

/// The text of a call `hk` exits 2 on (a usage error), as protomcp words it.
const REFUSED_2: &str = "protomcp: the request was refused (exit status 2): the command or the \
                         server found the request wrong; check the arguments against the tool's \
                         input schema";

/// `hk`'s refusal of `--token-stdin` with `--request -`, before the service, on stderr.
const BOTH_READ_STDIN: &str =
    "hk: --token-stdin and --request both read stdin; at most one input may\n";

/// Catches a catalog whose instructions are not the docs' instructions page: the catalog beside
/// the server holds the page whole, at most 4096 bytes, and `initialize` hands it to the client.
fn catalog_instructions_are_the_page(setup: &Setup) -> Result<(), String> {
    let instructions = setup.catalog["instructions"]
        .as_str()
        .ok_or("the catalog has no instructions")?;
    expect_eq(
        "the catalog's instructions",
        instructions,
        setup.instructions.as_str(),
    )?;
    if instructions.len() > 4096 {
        return Err(format!("the instructions are {} bytes", instructions.len()));
    }
    let mut server = Server::start(setup, &[], &[])?;
    let reply = server.initialize()?;
    expect_eq(
        "initialize's instructions",
        &reply["result"]["instructions"],
        &Value::String(setup.instructions.clone()),
    )?;
    expect_eq(
        "initialize's server name",
        &reply["result"]["serverInfo"]["name"],
        &json!("hostkeeper"),
    )?;
    ended_cleanly(server)?;
    expect_seen(setup, &[])
}

/// Catches a read tool whose call does not reach the gateway through `hk`, or whose answer is not
/// handed back whole: `releases_converge` with `{"service":"web"}` makes one POST of that body to
/// `Releases.Converge` with the token of the settings file, and the reply's `structuredContent`
/// is the gateway's answer, which is also its one text item.
fn converge_tool_returns_structured_content(setup: &Setup) -> Result<(), String> {
    let tool = setup.tool_of("hostkeeper.operator.v1.Releases/Converge")?;
    expect_eq(
        "the tool of Releases.Converge",
        tool.as_str(),
        "releases_converge",
    )?;
    let mut server = Server::start(setup, &[], &[])?;
    server.initialize()?;
    let reply = server.call(1, &tool, json!({"service": "web"}))?;
    expect_success(&reply, CONVERGE_ANSWER)?;
    ended_cleanly(server)?;
    expect_seen(setup, &[(CONVERGE, json!({"service": "web"}))])
}

/// Catches a server that lists or calls a write tool when it was not started with
/// `--allow-writes`: it says so as it starts, lists exactly the catalog's read tools, and a call
/// of `releases_set_desired` is the protocol error -32602 naming the flag, with nothing sent.
fn write_tool_hidden_by_default(setup: &Setup) -> Result<(), String> {
    let reads = setup.names_of("read");
    if reads.is_empty() || setup.names_of("write").is_empty() {
        return Err("the catalog does not have both read and write tools".to_owned());
    }
    let set_desired = setup.tool_of("hostkeeper.operator.v1.Releases/SetDesired")?;
    let mut server = Server::start(setup, &[], &[])?;
    server.initialize()?;
    expect_eq("the tools listed", &server.list(1)?, &reads)?;
    let reply = server.call(2, &set_desired, set_desired_arguments())?;
    expect_eq(
        "the reply to a write tool",
        &reply,
        &json!({
            "jsonrpc": "2.0",
            "id": 2,
            "error": {
                "code": -32602,
                "message": format!(
                    "Tool {set_desired} changes state, and this server was started without --allow-writes"
                )
            }
        }),
    )?;
    let stderr = ended_cleanly(server)?;
    expect_start_line(
        &stderr,
        &format!(
            "protomcp: serving hostkeeper: {} of {} tools listed, write tools left out (no --allow-writes)",
            reads.len(),
            setup.tools().len()
        ),
    )?;
    expect_seen(setup, &[])
}

/// Catches `--allow-writes` not serving the catalog's write tools, or a write call not reaching
/// the gateway as it was given: it says it serves them as it starts, every tool of the catalog is
/// listed, and `releases_set_desired` makes one POST of its arguments to `Releases.SetDesired`
/// and hands back the answer.
fn write_tool_with_allow_writes(setup: &Setup) -> Result<(), String> {
    let set_desired = setup.tool_of("hostkeeper.operator.v1.Releases/SetDesired")?;
    let all: Vec<String> = setup
        .tools()
        .into_iter()
        .filter_map(|tool| tool["name"].as_str().map(str::to_owned))
        .collect();
    let mut server = Server::start(setup, &["--allow-writes"], &[])?;
    server.initialize()?;
    expect_eq("the tools listed", &server.list(1)?, &all)?;
    let reply = server.call(2, &set_desired, set_desired_arguments())?;
    expect_success(&reply, SET_DESIRED_ANSWER)?;
    let stderr = ended_cleanly(server)?;
    expect_start_line(
        &stderr,
        &format!(
            "protomcp: serving hostkeeper: {0} of {0} tools listed, write tools served (--allow-writes)",
            all.len()
        ),
    )?;
    expect_seen(setup, &[(SET_DESIRED, set_desired_arguments())])
}

/// Catches a credential of the server's own environment reaching the command a call runs: with
/// tokens in the server's environment, the command protomcp runs is given `HOME` alone, the
/// tool's words and `--request -`, and the arguments on its stdin; and `hk`, run the same way,
/// calls with the token of its settings file's token file, never one of the environment.
fn no_credential_in_child_environment(setup: &Setup) -> Result<(), String> {
    // The example's arguments with this program as `--call`, and `environment` its first word.
    let this = setup.this.display().to_string();
    let mut args = setup.args.clone();
    let at = args
        .iter()
        .position(|word| word == "--call")
        .ok_or("the example has no --call")?;
    args[at + 1] = this;
    let mut server = Server::start_with(setup, &args, &["--call-arg", "environment"], DECOYS)?;
    server.initialize()?;
    let reply = server.call(1, "releases_converge", json!({"service": "web"}))?;
    expect_eq("isError", &reply["result"]["isError"], &json!(false))?;
    expect_eq(
        "what the command was given",
        &reply["result"]["structuredContent"],
        &json!({
            "argv": ["environment", "releases", "converge", "--request", "-"],
            "environment": {"HOME": setup.home.display().to_string()},
            "request": {"service": "web"}
        }),
    )?;
    ended_cleanly(server)?;
    expect_seen(setup, &[])?;

    let mut server = Server::start(setup, &[], DECOYS)?;
    server.initialize()?;
    let reply = server.call(1, "releases_converge", json!({"service": "web"}))?;
    expect_success(&reply, CONVERGE_ANSWER)?;
    ended_cleanly(server)?;
    expect_seen(setup, &[(CONVERGE, json!({"service": "web"}))])
}

/// Catches a token read from the stdin protomcp writes the request to: a server started with
/// `--call-arg --token-stdin` runs `hk --token-stdin releases converge --request -`, which `hk`
/// refuses (exit 2, naming both flags) before any call, so the reply is protomcp's text for exit
/// 2 with no `structuredContent`, and the gateway is asked nothing.
fn token_stdin_refused_with_request(setup: &Setup) -> Result<(), String> {
    let mut server = Server::start(setup, &["--call-arg", "--token-stdin"], &[])?;
    server.initialize()?;
    let reply = server.call(1, "releases_converge", json!({"service": "web"}))?;
    expect_eq(
        "the reply",
        &reply,
        &json!({
            "jsonrpc": "2.0",
            "id": 1,
            "result": {"content": [{"type": "text", "text": REFUSED_2}], "isError": true}
        }),
    )?;
    let ended = ended_cleanly(server)?;
    if !ended.contains(BOTH_READ_STDIN) {
        return Err(format!("hk's refusal is not on stderr: {ended}"));
    }
    expect_seen(setup, &[])
}

/// The method names of the Mdm service, and the names its tools would have (`mdm_<method>`).
const MDM_METHOD_PREFIX: &str = "hostkeeper.operator.v1.Mdm/";
const MDM_TOOL_PREFIX: &str = "mdm_";

/// Catches a tool of the Mdm service, which no longer serves: the coordinator's MDM was removed,
/// every Mdm call is answered `UNIMPLEMENTED`, so a tool of it could only fail, and docs.toml's
/// `[api.excluded]` names each of its methods. The catalog has no tool of an Mdm method and none
/// named `mdm_*`, and a server with `--allow-writes` lists none.
fn no_mdm_tool(setup: &Setup) -> Result<(), String> {
    for tool in setup.tools() {
        let method = tool["method"].as_str().unwrap_or_default();
        let name = tool["name"].as_str().unwrap_or_default();
        if method.starts_with(MDM_METHOD_PREFIX) || name.starts_with(MDM_TOOL_PREFIX) {
            return Err(format!("the catalog has the tool {name} of {method}"));
        }
    }
    let mut server = Server::start(setup, &["--allow-writes"], &[])?;
    server.initialize()?;
    let listed = server.list(1)?;
    if let Some(name) = listed.iter().find(|name| name.starts_with(MDM_TOOL_PREFIX)) {
        return Err(format!("{name} is listed"));
    }
    ended_cleanly(server)?;
    expect_seen(setup, &[])
}

/// Catches a method that reaches a secret becoming a tool: the catalog has no tool of any such
/// method and none of their names, a server with `--allow-writes` lists none, and a call of each
/// name is the protocol error -32602 `Unknown tool`.
fn secret_method_has_no_tool(setup: &Setup) -> Result<(), String> {
    for tool in setup.tools() {
        let method = tool["method"].as_str().unwrap_or_default();
        let name = tool["name"].as_str().unwrap_or_default();
        if SECRET_METHODS.contains(&method) || SECRET_TOOL_NAMES.contains(&name) {
            return Err(format!("the catalog has the tool {name} of {method}"));
        }
    }
    let mut server = Server::start(setup, &["--allow-writes"], &[])?;
    server.initialize()?;
    let listed = server.list(1)?;
    if let Some(name) = listed
        .iter()
        .find(|name| SECRET_TOOL_NAMES.contains(&name.as_str()))
    {
        return Err(format!("{name} is listed"));
    }
    for (id, name) in (2_i64..).zip(SECRET_TOOL_NAMES) {
        let reply = server.call(id, name, json!({}))?;
        expect_eq(
            &format!("the reply to {name}"),
            &reply,
            &json!({
                "jsonrpc": "2.0",
                "id": id,
                "error": {"code": -32602, "message": format!("Unknown tool: {name}")}
            }),
        )?;
    }
    ended_cleanly(server)?;
    expect_seen(setup, &[])
}

/// Catches a token or a credential printed: no line any server wrote, on stdout or stderr, in
/// every case and session before this, and no byte of the catalog, holds the operator token or a
/// credential of the server's environment. Run last, by `check`.
pub fn no_secret_in_any_output(setup: &Setup) -> Result<(), String> {
    let printed = setup.printed.borrow();
    if printed.is_empty() {
        return Err("no server printed anything".to_owned());
    }
    // Each secret by a name for it, so that a failure does not print the secret again.
    let secrets = std::iter::once(("the operator token", TOKEN)).chain(DECOYS.iter().copied());
    for (name, secret) in secrets {
        if printed.iter().any(|text| text.contains(secret)) {
            return Err(format!("a server printed {name}"));
        }
        if setup.catalog_text.contains(secret) {
            return Err(format!("the catalog holds {name}"));
        }
    }
    Ok(())
}

/// The arguments of the write call: the version `web` is to run.
fn set_desired_arguments() -> Value {
    json!({"service": "web", "desired": {"version": "1.2.3"}})
}

/// A successful call's reply: one text item, `answer` itself, and `answer` parsed as
/// `structuredContent`, with `isError` false.
fn expect_success(reply: &Value, answer: &str) -> Result<(), String> {
    let parsed: Value = serde_json::from_str(answer).map_err(|e| format!("{answer}: {e}"))?;
    expect_eq(
        "the result",
        &reply["result"],
        &json!({
            "content": [{"type": "text", "text": answer}],
            "structuredContent": parsed,
            "isError": false
        }),
    )
}

/// The first line the server wrote to stderr, the one it starts with, is `want`.
fn expect_start_line(stderr: &str, want: &str) -> Result<(), String> {
    expect_eq(
        "the line the server started with",
        &stderr.lines().next(),
        &Some(want),
    )
}

/// The server ended with status 0 once its stdin was closed, having printed nothing but its
/// replies; returns its stderr.
pub fn ended_cleanly(server: Server<'_>) -> Result<String, String> {
    let ended = server.finish()?;
    if !ended.status.success() {
        return Err(format!(
            "the server ended with {}: {}",
            ended.status, ended.stderr
        ));
    }
    Ok(ended.stderr)
}

/// The gateway was asked exactly `expected` since the last case: each a path and a body (as JSON),
/// each with the token of the settings file as its bearer token.
pub fn expect_seen(setup: &Setup, expected: &[(&str, Value)]) -> Result<(), String> {
    let seen = setup.gateway.take();
    let got: Vec<(String, Option<String>, Value)> = seen
        .iter()
        .map(|one: &Seen| {
            (
                one.target.clone(),
                one.authorization.clone(),
                serde_json::from_slice(&one.body).unwrap_or(Value::Null),
            )
        })
        .collect();
    let want: Vec<(String, Option<String>, Value)> = expected
        .iter()
        .map(|(target, body)| {
            (
                (*target).to_owned(),
                Some(format!("Bearer {TOKEN}")),
                body.clone(),
            )
        })
        .collect();
    expect_eq("what the gateway was asked", &got, &want)
}

/// `got` is `want`, or an error naming `what` with both.
fn expect_eq<T: PartialEq + std::fmt::Debug + ?Sized>(
    what: &str,
    got: &T,
    want: &T,
) -> Result<(), String> {
    if got == want {
        Ok(())
    } else {
        Err(format!("{what}: got {got:?}, want {want:?}"))
    }
}
