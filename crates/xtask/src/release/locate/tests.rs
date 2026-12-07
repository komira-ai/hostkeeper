use super::*;
use crate::release::fakes::{FakeHistory, Fakes, nth_commit, scratch};

fn repo() -> Repo {
    "komira-ai/hostkeeper".parse().expect("a repository")
}

/// Fakes with `commit` on main.
fn fakes_on_main(commit: &Commit) -> Fakes {
    let fakes = Fakes::over(FakeHistory::default());
    fakes.runs.on_main.borrow_mut().push(commit.clone());
    fakes
}

fn locate_of(fakes: &Fakes, commit: &Commit, output: Option<&Path>) -> Result<Vec<String>, Error> {
    locate(&fakes.runs, &repo(), commit, output)
}

#[test]
fn a_commit_not_on_main_is_refused_whatever_its_runs_say() {
    // Catches: a release cut from a commit that is not on main because its runs are green.
    let commit = nth_commit(1);
    let fakes = Fakes::over(FakeHistory::default());
    for workflow in REQUIRED_WORKFLOWS {
        fakes.runs.push(workflow, &commit, "success");
    }
    assert_eq!(
        locate_of(&fakes, &commit, None),
        Err(Error::Failed(format!(
            "{commit} is not on main: a release is cut only from a commit on main"
        )))
    );
}

#[test]
fn a_commit_with_its_three_successful_runs_is_located_by_its_artifacts_run() {
    // Catches: the printed run id being that of another workflow than the artifacts run.
    let commit = nth_commit(1);
    let fakes = fakes_on_main(&commit);
    let ci = fakes.runs.push("ci.yml", &commit, "success");
    let artifacts = fakes.runs.push("artifacts.yml", &commit, "success");
    let blackbox = fakes.runs.push("blackbox.yml", &commit, "success");
    assert_eq!(
        locate_of(&fakes, &commit, None),
        Ok(vec![
            format!(
                "{commit} is on main; ci.yml run {ci}, artifacts.yml run {artifacts} and blackbox.yml run {blackbox} succeeded"
            ),
            format!("run-id={artifacts}"),
        ])
    );
}

#[test]
fn a_red_pending_or_missing_privileged_run_does_not_refuse_a_commit() {
    // Catches: the privileged tests holding a release again, whatever state their run is in.
    for privileged in [Some("failure"), None, Some("cancelled")] {
        let commit = nth_commit(1);
        let fakes = fakes_on_main(&commit);
        fakes.runs.push("ci.yml", &commit, "success");
        let artifacts = fakes.runs.push("artifacts.yml", &commit, "success");
        fakes.runs.push("blackbox.yml", &commit, "success");
        match privileged {
            Some(conclusion) => fakes.runs.push("privileged.yml", &commit, conclusion),
            None => fakes
                .runs
                .add("privileged.yml", &commit, "push", "main", None),
        };
        let lines = locate_of(&fakes, &commit, None).expect("located");
        assert_eq!(lines.last(), Some(&format!("run-id={artifacts}")));
    }
}

#[test]
fn the_run_id_is_appended_to_the_output_file() {
    // Catches: the answer not written to the output file, or written over what it holds.
    let commit = nth_commit(1);
    let fakes = fakes_on_main(&commit);
    fakes.runs.push("ci.yml", &commit, "success");
    let artifacts = fakes.runs.push("artifacts.yml", &commit, "success");
    fakes.runs.push("blackbox.yml", &commit, "success");
    let dir = scratch("locate-output");
    let file = dir.join("out");
    std::fs::write(&file, "kept=1\n").expect("write the output");
    locate_of(&fakes, &commit, Some(file.as_path())).expect("located");
    assert_eq!(
        std::fs::read_to_string(&file).expect("read the output"),
        format!("kept=1\nrun-id={artifacts}\n")
    );
}

#[test]
fn every_workflow_without_a_run_is_a_line_of_the_refusal() {
    // Catches: stopping at the first missing workflow, hiding the others.
    let commit = nth_commit(1);
    let fakes = fakes_on_main(&commit);
    let line = |workflow: &str| {
        format!("no successful push run of {workflow} on main for {commit}: there is no such run")
    };
    assert_eq!(
        locate_of(&fakes, &commit, None),
        Err(Error::Refused(vec![
            line("ci.yml"),
            line("artifacts.yml"),
            line("blackbox.yml")
        ]))
    );
}

#[test]
fn a_pending_a_failed_and_a_cancelled_run_are_each_refused_in_words() {
    // Catches: a run that has not succeeded being taken for a success, or its state lost.
    let commit = nth_commit(1);
    let fakes = fakes_on_main(&commit);
    let ci = fakes.runs.add("ci.yml", &commit, "push", "main", None);
    let artifacts = fakes.runs.push("artifacts.yml", &commit, "failure");
    assert_eq!(
        locate_of(&fakes, &commit, None),
        Err(Error::Refused(vec![
            format!(
                "no successful push run of ci.yml on main for {commit}: run {ci} has not completed"
            ),
            format!(
                "no successful push run of artifacts.yml on main for {commit}: run {artifacts} failed"
            ),
            format!(
                "no successful push run of blackbox.yml on main for {commit}: there is no such run"
            ),
        ]))
    );
    let other = nth_commit(2);
    let fakes = fakes_on_main(&other);
    fakes.runs.push("ci.yml", &other, "success");
    let cancelled = fakes.runs.push("artifacts.yml", &other, "cancelled");
    fakes.runs.push("blackbox.yml", &other, "success");
    assert_eq!(
        locate_of(&fakes, &other, None),
        Err(Error::Refused(vec![format!(
            "no successful push run of artifacts.yml on main for {other}: run {cancelled} ended cancelled"
        )]))
    );
}

#[test]
fn a_pull_request_run_does_not_locate_a_commit() {
    // Catches: a green pull-request run standing in for the push run on main.
    let commit = nth_commit(1);
    let fakes = fakes_on_main(&commit);
    fakes.runs.add(
        "ci.yml",
        &commit,
        "pull_request",
        "feature",
        Some("success"),
    );
    fakes.runs.push("artifacts.yml", &commit, "success");
    fakes.runs.push("blackbox.yml", &commit, "success");
    assert_eq!(
        locate_of(&fakes, &commit, None),
        Err(Error::Refused(vec![format!(
            "no successful push run of ci.yml on main for {commit}: there is no such run"
        )]))
    );
}

#[test]
fn a_commit_whose_black_box_suites_did_not_pass_is_refused() {
    // Catches: the verify job of a release going on for a commit whose black-box suites on the
    // farm failed or are still running, because its unit tests and build passed.
    let commit = nth_commit(1);
    for (conclusion, words) in [
        (Some("failure"), "failed"),
        (Some("cancelled"), "ended cancelled"),
        (None, "has not completed"),
    ] {
        let fakes = fakes_on_main(&commit);
        fakes.runs.push("ci.yml", &commit, "success");
        fakes.runs.push("artifacts.yml", &commit, "success");
        let run = match conclusion {
            Some(c) => fakes.runs.push("blackbox.yml", &commit, c),
            None => fakes
                .runs
                .add("blackbox.yml", &commit, "push", "main", None),
        };
        assert_eq!(
            locate_of(&fakes, &commit, None),
            Err(Error::Refused(vec![format!(
                "no successful push run of blackbox.yml on main for {commit}: run {run} {words}"
            )])),
            "{words}"
        );
    }
}

#[test]
fn nothing_is_written_when_a_commit_is_refused() {
    // Catches: the answer file written although the commit is refused.
    let commit = nth_commit(1);
    let fakes = fakes_on_main(&commit);
    fakes.runs.push("ci.yml", &commit, "success");
    let dir = scratch("locate-refused");
    let file = dir.join("out");
    assert!(locate_of(&fakes, &commit, Some(file.as_path())).is_err());
    assert!(!file.exists());
}
