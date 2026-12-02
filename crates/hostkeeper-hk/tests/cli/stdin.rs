//! Standard input has one reader: `--token-stdin` and `--request -` together are refused before
//! any call, in every order and spelling, and each alone, or the token from stdin with a request
//! from a file, still makes its call.

use crate::rig::{Opts, Rig, Server, TOKEN, args};

/// `--endpoint` and `--ca-file` of a call on `port`, then `words`: no token file, so the token
/// comes from stdin.
fn without_token_file(rig: &Rig, port: u16, words: &[&str]) -> Vec<String> {
    let mut all = rig.globals(port);
    all.truncate(4);
    all.extend(args(words));
    all
}

/// The only request the server received: its authorization header and its body.
fn only(server: &Server) -> (Option<String>, String) {
    let seen = server.seen();
    assert_eq!(seen.len(), 1, "{seen:#?}");
    (
        seen[0].header("authorization").map(str::to_owned),
        seen[0].text(),
    )
}

/// Catches `--token-stdin` and `--request -` both taken, so that the token is read as the start
/// of the request or the request as the token: with either first, with `--token-stdin` before
/// the service, between the service and the method or among the method's flags, and with
/// `--request -` or `--request=-`, `hk` exits 2 naming both flags, and nothing is sent.
#[test]
fn token_stdin_with_request_dash_refused() {
    let rig = Rig::new("stdin-token-and-request");
    let server = Server::canned(&rig.pki, 200, "{}");
    let token_first = "hk: --token-stdin and --request both read stdin; at most one input may\n";
    let request_first = "hk: --request and --token-stdin both read stdin; at most one input may\n";
    let cases: [(&[&str], &str); 6] = [
        (
            &["--token-stdin", "widgets", "make", "--request", "-"],
            token_first,
        ),
        (
            &["--token-stdin", "widgets", "make", "--request=-"],
            token_first,
        ),
        (
            &["widgets", "--token-stdin", "make", "--request", "-"],
            token_first,
        ),
        (
            &["widgets", "make", "--token-stdin", "--request", "-"],
            token_first,
        ),
        (
            &["widgets", "make", "--request", "-", "--token-stdin"],
            request_first,
        ),
        (
            &["widgets", "make", "--request=-", "--token-stdin"],
            request_first,
        ),
    ];
    let stdin = format!("{TOKEN}\n{{\"name\":\"s\"}}\n");
    for (words, why) in cases {
        let ran = rig.run(
            Opts::fixture().stdin(stdin.as_bytes()),
            &without_token_file(&rig, server.port, words),
        );
        assert_eq!(
            (ran.code, ran.stdout.as_str(), ran.stderr.as_str()),
            (2, "", why),
            "{words:?}"
        );
    }
    assert!(server.seen().is_empty());
}

/// Catches the refusal reaching `--token-stdin` without `--request -`: the token read from
/// stdin is the call's bearer token, and the body is the flags'.
#[test]
fn token_stdin_alone_still_works() {
    let rig = Rig::new("stdin-token-alone");
    let server = Server::canned(&rig.pki, 200, "{}");
    let ran = rig.run(
        Opts::fixture().stdin(format!("{TOKEN}\n").as_bytes()),
        &without_token_file(
            &rig,
            server.port,
            &["--token-stdin", "widgets", "make", "--name", "w"],
        ),
    );
    assert_eq!((ran.code, ran.stderr.as_str()), (0, ""));
    assert_eq!(
        only(&server),
        (
            Some(format!("Bearer {TOKEN}")),
            "{\"name\":\"w\"}".to_owned()
        )
    );
}

/// Catches the refusal reaching `--request -` without `--token-stdin`: the request read from
/// stdin is the body, and the token is the token file's.
#[test]
fn request_dash_alone_still_works() {
    let rig = Rig::new("stdin-request-alone");
    let server = Server::canned(&rig.pki, 200, "{}");
    let mut words = rig.globals(server.port);
    words.extend(args(&["widgets", "make", "--request", "-"]));
    let ran = rig.run(Opts::fixture().stdin(b"{\"name\":\"s\"}\n"), &words);
    assert_eq!((ran.code, ran.stderr.as_str()), (0, ""));
    assert_eq!(
        only(&server),
        (
            Some(format!("Bearer {TOKEN}")),
            "{\"name\":\"s\"}".to_owned()
        )
    );
}

/// Catches the refusal reaching a request read from a file, which does not read stdin: with
/// `--token-stdin`, stdin is the bearer token and the file is the body, in either order.
#[test]
fn request_file_with_token_stdin_works() {
    let rig = Rig::new("stdin-token-request-file");
    let path = rig.put("request.json", b"{\"name\":\"f\"}\n", 0o644);
    let request = path.as_str();
    for words in [
        ["--token-stdin", "widgets", "make", "--request", request],
        ["widgets", "make", "--request", request, "--token-stdin"],
    ] {
        let server = Server::canned(&rig.pki, 200, "{}");
        let ran = rig.run(
            Opts::fixture().stdin(format!("{TOKEN}\n").as_bytes()),
            &without_token_file(&rig, server.port, &words),
        );
        assert_eq!((ran.code, ran.stderr.as_str()), (0, ""), "{words:?}");
        assert_eq!(
            only(&server),
            (
                Some(format!("Bearer {TOKEN}")),
                "{\"name\":\"f\"}".to_owned()
            ),
            "{words:?}"
        );
    }
}
