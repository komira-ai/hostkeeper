//! The rules of the confirm step of `set-desired.yml`, the one call that reads, after a set that
//! failed, the desired version the coordinator holds (`releases converge`): its one command, its
//! flags and redirect, its `if:`, its place between the set and the wait, the wait's `if:` that
//! lets a confirmed set be waited on, and what the outputs step is given of it. Each case adds
//! one defect to [`CLIENT`] and reads the exact problems the lint reports; the real file keeps
//! every rule. [`CLIENT`]'s confirm step is its step 13, the wait its 14.

use super::set_desired::{CONFIRM_IF, WAIT_IF};
use super::set_desired_calls::{CALLS, OUTPUTS_ENV, method_flags};
use super::set_desired_tests::{CLIENT, assert_client, moved, real};
use super::with_in;

/// The confirm step in the lint's problems.
const WHO: &str = "step 13 (`confirm`)";
/// The confirm step's response flag, its host group word and its redirect.
const RESPONSE: &str = "            --response-file \"$RUNNER_TEMP/hk-confirm.json\" \\\n";
const HOST_GROUP_WORD: &str = "            ${HOST_GROUP:+\"--host-group=$HOST_GROUP\"} \\\n";
const REDIRECT: &str = "2> >(tee \"$RUNNER_TEMP/hk-confirm.err\" >&2)";

/// The confirm step of [`CLIENT`], whole.
fn confirm_block() -> &'static str {
    let start = CLIENT
        .find("      - id: confirm\n")
        .expect("the confirm step");
    let end = start
        + CLIENT[start..]
            .find("      - id: wait\n")
            .expect("the wait step");
    &CLIENT[start..end]
}

/// [`CLIENT`] with `from` replaced by `to` in its confirm step only.
fn confirm_with(from: &str, to: &str) -> String {
    let block = confirm_block();
    assert_eq!(block.matches(from).count(), 1, "{from:?}");
    with_in(CLIENT, block, &block.replacen(from, to, 1))
}

#[test]
fn the_real_file_confirms_between_the_set_and_the_wait_with_a_method_of_hk() {
    // Catches: the confirm step dropped from the real workflow, moved out of its place, or
    // calling a method hk does not have; the three calls in the order they run.
    assert_client(&real(), &[]);
    assert_client(CLIENT, &[]);
    let methods: Vec<&str> = CALLS.iter().map(|c| c.method).collect();
    assert_eq!(methods, ["set-desired", "converge", "wait"]);
    let flags = method_flags("converge").expect("hk has `releases converge`");
    for flag in ["--service", "--host-group"] {
        assert!(flags.iter().any(|f| f == flag), "{flag} in {flags:?}");
    }
}

#[test]
fn the_confirm_is_one_hk_command_that_reads_the_service_into_its_own_files() {
    // Catches: a confirm that runs more than hk, another method, another answer file, a flag
    // the method does not take, a service that is not the caller's, a token that is not the
    // job's own, and diagnostics sent anywhere but its file and its log.
    assert_client(
        &confirm_with(
            "          \"$RUNNER_TEMP/hk-release/hk\" \\\n            --endpoint",
            "          echo reading\n          \"$RUNNER_TEMP/hk-release/hk\" \\\n            --endpoint",
        ),
        &["step 13 (`confirm`) does not run `$RUNNER_TEMP/hk-release/hk` as its one command"],
    );
    assert_client(
        &confirm_with("releases converge \\", "releases wait-converged \\"),
        &["step 13 (`confirm`) does not call `releases converge`"],
    );
    let no_response = "step 13 (`confirm`) does not pass `--response-file \"$RUNNER_TEMP/hk-confirm.json\"` before the method exactly once";
    assert_client(&confirm_with(RESPONSE, ""), &[no_response]);
    assert_client(
        &confirm_with(
            RESPONSE,
            "            --response-file \"$RUNNER_TEMP/hk-set.json\" \\\n",
        ),
        &[no_response],
    );
    assert_client(
        &confirm_with("            --github-oidc-audience \"$AUDIENCE\" \\\n", ""),
        &[
            "step 13 (`confirm`) does not pass `--github-oidc-audience \"$AUDIENCE\"` before the method exactly once",
        ],
    );
    assert_client(
        &confirm_with(
            "            --github-oidc-audience \"$AUDIENCE\" \\\n",
            "            --token-file \"$RUNNER_TEMP/token\" \\\n",
        ),
        &[
            "step 13 (`confirm`) does not pass `--github-oidc-audience \"$AUDIENCE\"` before the method exactly once",
            "step 13 (`confirm`) passes `--token-file`: a call takes the job's own OIDC token, by `--github-oidc-audience`",
        ],
    );
    assert_client(
        &confirm_with(
            "            --service \"$SERVICE\" \\\n",
            "            --service \"$SERVICE\" \\\n            --version \"$VERSION\" \\\n",
        ),
        &[
            "step 13 (`confirm`) passes `--version`, which is not a flag of `releases converge`",
            "step 13 (`confirm`)'s `VERSION` is not `${{ inputs.version }}`",
        ],
    );
    let no_service = "step 13 (`confirm`) does not pass `--service \"$SERVICE\"` exactly once";
    assert_client(
        &confirm_with("            --service \"$SERVICE\" \\\n", ""),
        &[no_service],
    );
    assert_client(
        &confirm_with(
            "            --service \"$SERVICE\" \\\n",
            "            --service hello \\\n",
        ),
        &[no_service],
    );
    assert_client(
        &confirm_with(
            "          SERVICE: ${{ inputs.service }}\n",
            "          SERVICE: ${{ inputs.version }}\n",
        ),
        &["step 13 (`confirm`)'s `SERVICE` is not `${{ inputs.service }}`"],
    );
    let no_err = "step 13 (`confirm`) does not end with `2> >(tee \"$RUNNER_TEMP/hk-confirm.err\" >&2)`, which sends its diagnostics to `$RUNNER_TEMP/hk-confirm.err`, the file the outputs step reads";
    for to in [
        "2> >(tee \"$RUNNER_TEMP/hk-set.err\" >&2)",
        "2> \"$RUNNER_TEMP/hk-confirm.err\"",
        "2>&1 | tee \"$RUNNER_TEMP/hk-confirm.err\"",
        "2> >(tee -a \"$RUNNER_TEMP/hk-confirm.err\" >&2)",
    ] {
        assert_client(&confirm_with(REDIRECT, to), &[no_err]);
    }
}

#[test]
fn the_confirm_passes_the_host_group_only_as_the_one_conditional_word() {
    // Catches: a confirm that asks for the group whatever the input says (an empty group would
    // send a field a coordinator older than its client refuses), or never asks for it (it would
    // read the desired version of another group than the set's).
    let word = "${HOST_GROUP:+\"--host-group=$HOST_GROUP\"}";
    let once = format!("{WHO} does not pass `{word}` exactly once after its fields");
    let unconditional = format!(
        "{WHO} passes `--host-group` unconditionally: an empty `HOST_GROUP` must send no field, so pass it only as the one word `{word}`"
    );
    assert_client(&confirm_with(HOST_GROUP_WORD, ""), &[&once]);
    assert_client(
        &confirm_with(
            HOST_GROUP_WORD,
            "            --host-group \"$HOST_GROUP\" \\\n",
        ),
        &[&unconditional, &once],
    );
    assert_client(
        &confirm_with(
            "          HOST_GROUP: ${{ inputs.host_group }}\n",
            "          HOST_GROUP: web\n",
        ),
        &["step 13 (`confirm`)'s `HOST_GROUP` is not `${{ inputs.host_group }}`"],
    );
}

#[test]
fn the_confirm_runs_only_after_a_set_that_failed_and_goes_on_past_its_own_failure() {
    // Catches: a confirm that runs whatever the set did (a read, with a token, for every
    // release), or never after a failed set, and one whose own failure stops the job before
    // the outputs step reads how it ended.
    let no_if = format!("{WHO} does not have `if: {CONFIRM_IF}`");
    let line = format!("        if: {CONFIRM_IF}\n");
    for to in [
        String::new(),
        "        if: ${{ always() }}\n".to_owned(),
        "        if: ${{ steps.set-desired.outcome != 'success' }}\n".to_owned(),
        "        if: ${{ steps.set-desired.outcome == 'success' }}\n".to_owned(),
    ] {
        assert_client(&confirm_with(&line, &to), &[&no_if]);
    }
    for to in ["", "        continue-on-error: false\n"] {
        assert_client(
            &confirm_with("        continue-on-error: true\n", to),
            &[
                "step 13 (`confirm`) does not have `continue-on-error: true`: the outputs step reads how it ended",
            ],
        );
    }
}

#[test]
fn the_confirm_comes_after_the_set_and_before_the_wait() {
    // Catches: a confirm that is missing, that reads before the set is made, or that comes after
    // the wait it lets run.
    let block = confirm_block();
    assert_client(&with_in(CLIENT, block, ""), &["no step has `id: confirm`"]);
    let before_set = moved(
        CLIENT,
        "      - id: confirm\n",
        "      - id: wait\n",
        "      - id: set-desired\n",
    );
    assert_client(
        &before_set,
        &["the confirm step `confirm` (step 12) comes before the set step `set-desired` (step 13)"],
    );
    let after_wait = moved(
        CLIENT,
        "      - id: wait\n",
        "      - id: outputs\n",
        "      - id: confirm\n",
    );
    assert_client(
        &after_wait,
        &["the wait step `wait` (step 13) comes before the confirm step `confirm` (step 14)"],
    );
}

#[test]
fn the_wait_runs_after_a_set_that_succeeded_or_a_confirm_that_answered() {
    // Catches: a wait that does not run for a confirmed set (the version is set, and no wait
    // ends the job), one that runs when the caller does not wait, and one that runs after a
    // failed confirm.
    let line = format!("        if: {WAIT_IF}\n");
    let no_if = format!("step 14 (`wait`) does not have `if: {WAIT_IF}`");
    for to in [
        "        if: ${{ inputs.wait && steps.set-desired.outcome == 'success' }}\n",
        "        if: ${{ steps.set-desired.outcome == 'success' || steps.confirm.outcome == 'success' }}\n",
        "        if: ${{ inputs.wait && (steps.set-desired.outcome == 'success' || steps.confirm.outcome != 'skipped') }}\n",
        "        if: ${{ inputs.wait && steps.confirm.outcome == 'success' }}\n",
    ] {
        assert_client(&with_in(CLIENT, &line, to), &[&no_if]);
    }
}

#[test]
fn the_outputs_step_is_given_the_confirm_outcome_and_its_answer_only_when_it_answered() {
    // Catches: an outputs step that reads no confirm (a confirmed set stays red), one that reads
    // the file of a confirm that did not answer, and a variable of the program not bound.
    let (_, body) = OUTPUTS_ENV
        .iter()
        .find(|(key, _)| *key == "CONFIRM_BODY")
        .expect("the outputs step is given CONFIRM_BODY");
    assert_eq!(
        *body,
        "${{ steps.confirm.outcome == 'success' && format('{0}/hk-confirm.json', runner.temp) || '/dev/null' }}"
    );
    let env = format!("          CONFIRM_BODY: {body}\n");
    assert_client(
        &with_in(
            CLIENT,
            &env,
            "          CONFIRM_BODY: ${{ format('{0}/hk-confirm.json', runner.temp) }}\n",
        ),
        &[&format!(
            "the outputs step's `CONFIRM_BODY` is not `{body}`"
        )],
    );
    assert_client(
        &with_in(
            CLIENT,
            "          CONFIRM_OUTCOME: ${{ steps.confirm.outcome }}\n",
            "          CONFIRM_OUTCOME: ${{ steps.set-desired.outcome }}\n",
        ),
        &["the outputs step's `CONFIRM_OUTCOME` is not `${{ steps.confirm.outcome }}`"],
    );
    assert_client(
        &with_in(
            CLIENT,
            "            --arg confirm_outcome \"$CONFIRM_OUTCOME\" \\\n",
            "",
        ),
        &["the outputs step does not pass `--arg confirm_outcome \"$CONFIRM_OUTCOME\"`"],
    );
    assert_client(
        &with_in(
            CLIENT,
            "            --rawfile confirm_body \"$CONFIRM_BODY\" \\\n",
            "            --arg confirm_body \"$CONFIRM_BODY\" \\\n",
        ),
        &["the outputs step does not pass `--rawfile confirm_body \"$CONFIRM_BODY\"`"],
    );
}
