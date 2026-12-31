//! The set, confirm, wait and outputs steps of the real `set-desired.yml`, run for real after a
//! set that got no answer: each test reads the committed job, chooses the steps to run by their
//! committed `if:` (evaluated by [`super::expr`]), runs each one's `run:` with `bash -eo
//! pipefail` under its `env`, and reads the job's outputs the way the runner does. Nothing is
//! substituted in a command.
//!
//! `hk` is the test program `tests/bin/hk_fixture.rs`, put where the steps run it: its set has
//! no answer, as hk's when the coordinator is replaced while the call is held, and its read of the
//! desired version answers the version of a scratch file, or none. `jq` is the runner's own.

use std::collections::BTreeMap;
use std::path::Path;
use std::process::Command;

use super::expr::{Context, holds};
use super::lint::{entries, entry};
use super::set_desired_tests::real;
use super::testdir::TestDir;
use super::yaml::{self, Node, Value};

const HK: &str = env!("CARGO_BIN_EXE_xtask-hk-fixture");

/// The coordinator's private listener, as the caller gives it.
const URL: &str = "https://coordinator.example.com:8444";

/// What hk says on stderr of a call the coordinator did not answer.
const NO_ANSWER: &str =
    "hk: no answer from https://coordinator.example.com:8444 (timeout: global)\n";

/// What the coordinator holds when the job runs, and whether it answers the read.
#[derive(Clone, Copy)]
enum Holds {
    Nothing,
    Version(&'static str),
    NoAnswer,
}

/// What the job left: the ids of the steps that ran, in order, each with its outcome; the outputs
/// the last step wrote; its exit code and stderr; and the command line of each call hk was
/// started with, in order.
#[derive(Debug, PartialEq, Eq)]
struct Ran {
    steps: Vec<(String, String)>,
    outputs: BTreeMap<String, String>,
    exit: Option<i32>,
    error: String,
    calls: Vec<String>,
}

/// The steps of the one job of `doc`.
fn steps(doc: &Node) -> &[Node] {
    let steps = entry(doc, "jobs")
        .and_then(|jobs| entry(jobs, "set-desired"))
        .and_then(|job| entry(job, "steps"));
    match steps.map(|s| &s.value) {
        Some(Value::Seq(steps)) => steps,
        _ => panic!("the job set-desired has no steps"),
    }
}

/// The text of `key` of `step`.
fn text_of<'a>(step: &'a Node, key: &str) -> Option<&'a str> {
    entry(step, key).and_then(Node::as_str)
}

/// The value of an `env:` value: a name of `names`, or a file of the job's temporary directory
/// the call left (`<condition> && format('{0}/<file>', runner.temp) || '/dev/null'`, the
/// condition evaluated as the runner does), or the text itself.
fn evaluate(value: &str, context: &Context, temp: &Path) -> String {
    let Some(inner) = value
        .trim()
        .strip_prefix("${{")
        .and_then(|v| v.strip_suffix("}}"))
        .map(str::trim)
    else {
        return value.to_owned();
    };
    if let Some((condition, rest)) = inner.split_once(" && format('{0}/") {
        let (file, _) = rest.split_once('\'').expect("the file's name");
        let left = holds(&format!("${{{{ {condition} }}}}"), context).expect("the condition");
        return if left {
            format!("{}/{file}", temp.display())
        } else {
            "/dev/null".to_owned()
        };
    }
    context
        .names
        .get(inner)
        .cloned()
        .unwrap_or_else(|| panic!("the test does not know the value `{value}`"))
}

/// Runs `script` with bash in `root`, with `env` and the job's output file: its exit code and
/// stderr. It returns when every process that holds the pipes is done, which includes the
/// `tee` of a step's diagnostics, so the file it writes is complete.
fn bash(root: &Path, script: &str, env: &[(String, String)]) -> (Option<i32>, String) {
    let mut command = Command::new("bash");
    command
        .args(["--noprofile", "--norc", "-eo", "pipefail", "-c", script])
        .current_dir(root)
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("GITHUB_OUTPUT", root.join("temp/github-output"))
        .env("RUNNER_TEMP", root.join("temp"));
    for (key, value) in env {
        command.env(key, value);
    }
    let out = command.output().expect("run bash");
    (
        out.status.code(),
        String::from_utf8_lossy(&out.stderr).into_owned(),
    )
}

/// Runs the committed job's calling steps for `version` of `hello` against a coordinator that
/// holds `holds`, in `host_group` (empty for none): the set, then each step whose committed `if:`
/// holds.
fn job(name: &str, wait: bool, host_group: &str, holds_now: Holds) -> Ran {
    let base = Path::new(env!("CARGO_TARGET_TMPDIR")).join("set-desired-confirm-run");
    let root = TestDir::under(&base, name);
    let temp = root.join("temp");
    let release = temp.join("hk-release");
    std::fs::create_dir_all(release.join("answers")).expect("make a scratch directory");
    std::fs::hard_link(HK, release.join("hk")).expect("install the fake hk");
    std::fs::write(temp.join("hk-coordinator-ca.pem"), "the CA").expect("the CA");
    std::fs::write(temp.join("hk-request.json"), "{}").expect("the request");
    match holds_now {
        Holds::Nothing => {}
        Holds::Version(version) => {
            std::fs::write(release.join("answers/desired"), format!("{version}\n"))
                .expect("the version the coordinator holds");
        }
        Holds::NoAnswer => {
            std::fs::write(release.join("answers/converge-silent"), "").expect("a silent read");
        }
    }

    let doc = yaml::load(&real()).expect("set-desired.yml parses");
    let mut context = Context {
        names: BTreeMap::from([
            ("inputs.service".to_owned(), "hello".to_owned()),
            ("inputs.version".to_owned(), "1.2.3".to_owned()),
            ("inputs.wait".to_owned(), wait.to_string()),
            ("inputs.coordinator_url".to_owned(), URL.to_owned()),
            ("inputs.audience".to_owned(), "hostkeeper".to_owned()),
            ("inputs.host_group".to_owned(), host_group.to_owned()),
            ("inputs.max_polls".to_owned(), "180".to_owned()),
        ]),
        cancelled: false,
        failed: false,
    };
    let mut done = Vec::new();
    let mut exit = None;
    let mut error = String::new();
    for id in ["set-desired", "confirm", "wait", "outputs"] {
        let step = steps(&doc)
            .iter()
            .find(|s| text_of(s, "id") == Some(id))
            .expect(id);
        if let Some(condition) = text_of(step, "if")
            && !holds(condition, &context).expect("the condition evaluates")
        {
            context
                .names
                .insert(format!("steps.{id}.outcome"), "skipped".to_owned());
            continue;
        }
        let env: Vec<(String, String)> = entries_of_env(step)
            .into_iter()
            .map(|(key, value)| (key, evaluate(&value, &context, &temp)))
            .collect();
        let script = text_of(step, "run").expect("the step runs a script");
        let (code, stderr) = bash(&root, script, &env);
        let outcome = if code == Some(0) {
            "success"
        } else {
            "failure"
        };
        context
            .names
            .insert(format!("steps.{id}.outcome"), outcome.to_owned());
        done.push((id.to_owned(), outcome.to_owned()));
        if id == "outputs" {
            exit = code;
            error = stderr;
        }
    }
    let outputs = std::fs::read_to_string(temp.join("github-output"))
        .unwrap_or_default()
        .lines()
        .filter_map(|line| line.split_once('='))
        .map(|(key, value)| (key.to_owned(), value.to_owned()))
        .collect();
    let calls = std::fs::read_to_string(release.join("answers/calls"))
        .unwrap_or_default()
        .lines()
        .map(|line| line.replace(&temp.display().to_string(), "$TEMP"))
        .collect();
    Ran {
        steps: done,
        outputs,
        exit,
        error,
        calls,
    }
}

/// The `(key, value)` pairs of the step's `env`.
fn entries_of_env(step: &Node) -> Vec<(String, String)> {
    entry(step, "env")
        .map_or(&[][..], entries)
        .iter()
        .map(|(k, v)| {
            (
                k.as_str().expect("a key").to_owned(),
                v.as_str().expect("a text").to_owned(),
            )
        })
        .collect()
}

/// The command line of a call of the committed steps, with the job's temporary directory as
/// `$TEMP`: the global flags, then `releases <method> --service hello` and `rest`.
fn call(response: &str, method: &str, rest: &str) -> String {
    format!(
        "--endpoint {URL} --ca-file $TEMP/hk-coordinator-ca.pem --github-oidc-audience hostkeeper --response-file $TEMP/{response} releases {method} --service hello{rest}"
    )
}

/// The outputs of a job that ended `reason` with `desired` and `converged`.
fn outputs(desired: &str, converged: bool, reason: &str) -> BTreeMap<String, String> {
    BTreeMap::from([
        ("desired_version".to_owned(), desired.to_owned()),
        ("converged".to_owned(), converged.to_string()),
        ("reason".to_owned(), reason.to_owned()),
    ])
}

/// The steps that ran: each id with its outcome.
fn ran(ids: &[(&str, &str)]) -> Vec<(String, String)> {
    ids.iter()
        .map(|(id, outcome)| ((*id).to_owned(), (*outcome).to_owned()))
        .collect()
}

#[test]
fn a_set_with_no_answer_that_the_coordinator_holds_passes_the_job() {
    // The set got no answer; the confirm read the version asked for as the desired one. Catches:
    // a job red on a version that is set (the failure that lost 15 legs of a caller), a confirm
    // that does not run after a failed set or runs another command, and a version not written.
    let left = job("holds", false, "", Holds::Version("1.2.3"));
    assert_eq!(
        left,
        Ran {
            steps: ran(&[
                ("set-desired", "failure"),
                ("confirm", "success"),
                ("outputs", "success"),
            ]),
            outputs: outputs("1.2.3", false, "not_waited"),
            exit: Some(0),
            error: String::new(),
            calls: vec![
                call(
                    "hk-set.json",
                    "set-desired",
                    " --request $TEMP/hk-request.json"
                ),
                call("hk-confirm.json", "converge", ""),
            ],
        }
    );
}

#[test]
fn a_set_with_no_answer_that_the_coordinator_holds_is_waited_on_in_the_host_group() {
    // With `wait` true the confirmed set is waited on, and the job ends with the wait's outcome;
    // the host group reaches the confirm as it reaches the set. Catches: a wait that does not
    // run after a confirmed set, and a confirm that reads another group than the set's.
    let left = job("holds-wait", true, "web", Holds::Version("1.2.3"));
    assert_eq!(
        left,
        Ran {
            steps: ran(&[
                ("set-desired", "failure"),
                ("confirm", "success"),
                ("wait", "success"),
                ("outputs", "success"),
            ]),
            outputs: outputs("1.2.3", true, "converged"),
            exit: Some(0),
            error: String::new(),
            calls: vec![
                call(
                    "hk-set.json",
                    "set-desired",
                    " --request $TEMP/hk-request.json --host-group=web"
                ),
                call("hk-confirm.json", "converge", " --host-group=web"),
                format!(
                    "--endpoint {URL} --ca-file $TEMP/hk-coordinator-ca.pem --github-oidc-audience hostkeeper --response-file $TEMP/hk-wait.json releases wait --service hello --version 1.2.3 --wait-secs 1800 --host-group=web"
                ),
            ],
        }
    );
}

#[test]
fn a_set_with_no_answer_while_the_coordinator_holds_an_older_version_fails_not_stored() {
    // The confirm read an older version: the set was not stored, so the job is red and says
    // which version the coordinator holds. Catches: the older version read as the asked one.
    let left = job("older", false, "", Holds::Version("1.2.2"));
    assert_eq!(
        left,
        Ran {
            steps: ran(&[
                ("set-desired", "failure"),
                ("confirm", "success"),
                ("outputs", "failure"),
            ]),
            outputs: outputs("1.2.2", false, "not_stored"),
            exit: Some(1),
            error: format!(
                "::error::no answer to the set of hello 1.2.3; the coordinator holds the version 1.2.2 of hello, so 1.2.3 is not set\n{NO_ANSWER}"
            ),
            calls: vec![
                call(
                    "hk-set.json",
                    "set-desired",
                    " --request $TEMP/hk-request.json"
                ),
                call("hk-confirm.json", "converge", ""),
            ],
        }
    );
    // The same when the coordinator holds none.
    let none = job("none", false, "", Holds::Nothing);
    assert_eq!(none.outputs, outputs("", false, "not_stored"));
    assert_eq!(
        none.error,
        format!(
            "::error::no answer to the set of hello 1.2.3; the coordinator holds no version of hello, so 1.2.3 is not set\n{NO_ANSWER}"
        )
    );
}

#[test]
fn a_set_and_a_confirm_with_no_answer_fail_no_answer() {
    // Neither call was answered: the job says whether the version is set is not known, and does
    // not wait. Catches: a confirm that got no answer read as holding the version.
    let left = job("silent", true, "", Holds::NoAnswer);
    assert_eq!(
        left.steps,
        ran(&[
            ("set-desired", "failure"),
            ("confirm", "failure"),
            ("outputs", "failure"),
        ])
    );
    assert_eq!(left.outputs, outputs("", false, "no_answer"));
    assert_eq!(left.exit, Some(1));
    assert_eq!(
        left.error,
        format!(
            "::error::no answer to the set of hello 1.2.3; whether it is set is not known: read releases status before you retry\n{NO_ANSWER}"
        )
    );
}
