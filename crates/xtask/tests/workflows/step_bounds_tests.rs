//! The rule of [`super::step_bounds`]: in the workflows that reach the build farm, every job has
//! a `timeout-minutes` of its own and every step one under the job's. Each defect is shown
//! refused on a small workflow read by the rule itself, and through the whole lint on the
//! committed farm.yml and mac-farm.yml with the defect put in; and so is each defect of the one
//! step sized from its uncached run ([`UNCACHED`]).

use super::lint::{entries, entry, lint};
use super::step_bounds::{FILES, UNCACHED, Uncached, problems, problems_with};
use super::yaml::{self, Node, Value};
use super::{with_in, workflows};

/// The problems of the rule for the workflow `text`, read as a file no exception names.
fn bounds(text: &str) -> Vec<String> {
    problems("test.yml", &yaml::load(text).expect("the workflow parses"))
}

/// The problems of the rule for the workflow `text` read as `file`, with the exceptions
/// `uncached`.
fn bounds_with(file: &str, text: &str, uncached: &[Uncached]) -> Vec<String> {
    problems_with(
        file,
        &yaml::load(text).expect("the workflow parses"),
        uncached,
    )
}

/// The step of farm.yml sized from its uncached run.
const CLI_STEP: &str = "Build the buildrules command line on the farm, local 0";

/// `text` with the `timeout-minutes:` of its step named `name` (the line after the name) set
/// to `minutes`.
fn with_bound(text: &str, name: &str, minutes: &str) -> String {
    let head = format!("      - name: {name}\n        timeout-minutes: ");
    let at = text
        .find(&head)
        .expect("the step, its bound on the line after its name")
        + head.len();
    let end = at + text[at..].find('\n').expect("the bound's line ends");
    format!("{}{minutes}{}", &text[..at], &text[end..])
}

/// A job of one buck2-farm step that builds the pinned buildrules cell alone, bound at 60 minutes.
const PINNED: &str = "\
jobs:
  build:
    runs-on: ubuntu-24.04
    timeout-minutes: 180
    steps:
      - name: Build the tool
        timeout-minutes: 60
        uses: komira-ai/komira/.github/actions/buck2-farm@901015765e514feea45246b4c955a917180eff59
        with:
          args: build buildrules//cli:buildrules --out out
";

/// The exception for [`PINNED`]'s step, read as `x.yml`, at a floor of 53 minutes.
const PINNED_EXCEPTION: [Uncached; 1] = [Uncached {
    file: "x.yml",
    job: "build",
    step: "Build the tool",
    floor: 53,
}];

/// A job of three steps (named, a `run:` of two lines, and a `uses:`), bound at 30 minutes, its
/// steps at 10, 20 and 29.
const BOUND: &str = "\
jobs:
  build:
    runs-on: ubuntu-24.04
    timeout-minutes: 30
    steps:
      - name: Check out
        uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        timeout-minutes: 10
      - run: |
          first line
          second line
        timeout-minutes: 20
      - uses: example/action@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa # v1.0.0
        timeout-minutes: 29
";

/// The committed text of the workflow `file`.
fn committed(file: &str) -> String {
    workflows()
        .into_iter()
        .find(|(name, _)| name == file)
        .expect("the workflow is in the repository")
        .1
}

/// The number (from 1) of the step named `name` of the job `job` of the workflow `text`.
fn step_number(text: &str, job: &str, name: &str) -> usize {
    let doc = yaml::load(text).expect("the workflow parses");
    let job: &Node = entry(&doc, "jobs")
        .and_then(|jobs| entry(jobs, job))
        .expect("the job");
    let Some(Value::Seq(steps)) = entry(job, "steps").map(|s| &s.value) else {
        panic!("the job has steps");
    };
    steps
        .iter()
        .position(|s| entry(s, "name").and_then(Node::as_str) == Some(name))
        .expect("the step")
        + 1
}

#[test]
fn the_committed_farm_workflows_give_every_step_a_bound_under_the_jobs() {
    // Catches: a step of blackbox.yml, farm.yml or mac-farm.yml without a bound of its own, or a
    // bound that is not under its job's, so that a step hung on a dead connection to the farm
    // waits until the job's limit; and a rule that holds no file of the repository.
    assert_eq!(FILES, ["blackbox.yml", "farm.yml", "mac-farm.yml"]);
    for file in FILES {
        let text = committed(file);
        let doc = yaml::load(&text).expect("the workflow parses");
        assert_eq!(problems(file, &doc), Vec::<String>::new(), "{file}");
        assert_eq!(lint(file, &text), Vec::<String>::new(), "{file}");
        let jobs = entry(&doc, "jobs").map_or(&[][..], entries);
        assert!(!jobs.is_empty(), "{file}");
    }
}

#[test]
fn a_job_and_steps_with_their_bounds_under_it_pass() {
    // Catches: a rule that refuses what it was written for: a bound one minute under the job's,
    // a step with a `uses:` (whose bound holds the whole action), one with a `run:` of lines.
    assert_eq!(bounds(BOUND), Vec::<String>::new());
}

#[test]
fn a_step_without_a_bound_is_refused_and_named_by_its_name_run_or_uses() {
    // Catches: a step left to the job's limit, and a problem that does not say which step.
    let cases = [
        (
            "        uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1\n        timeout-minutes: 10\n",
            "        uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1\n",
            "job build: step 1 (`Check out`) has no `timeout-minutes`, a whole number of minutes from 1",
        ),
        (
            "        timeout-minutes: 20\n",
            "",
            "job build: step 2 (`first line`) has no `timeout-minutes`, a whole number of minutes from 1",
        ),
        (
            "        timeout-minutes: 29\n",
            "",
            "job build: step 3 (`example/action@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa`) has no `timeout-minutes`, a whole number of minutes from 1",
        ),
    ];
    for (from, to, want) in cases {
        assert_eq!(bounds(&with_in(BOUND, from, to)), [want], "{to:?}");
    }
}

#[test]
fn a_step_bound_that_is_not_under_the_jobs_is_refused() {
    // Catches: a step whose bound equals or passes the job's, which bounds nothing the job does
    // not already bound.
    for minutes in ["30", "31", "600"] {
        assert_eq!(
            bounds(&with_in(
                BOUND,
                "        timeout-minutes: 29\n",
                &format!("        timeout-minutes: {minutes}\n")
            )),
            [format!(
                "job build: step 3 (`example/action@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa`): `timeout-minutes: {minutes}` is not under the job's 30"
            )],
            "{minutes}"
        );
    }
}

#[test]
fn a_bound_that_is_not_a_whole_number_of_minutes_from_1_is_no_bound() {
    // Catches: an expression (whose value the rule cannot know, and which may be the job's), a
    // fraction, 0 (no bound at all to GitHub) or text taken for a bound.
    for value in ["${{ inputs.minutes }}", "1.5", "0", "ten", "-1"] {
        assert_eq!(
            bounds(&with_in(
                BOUND,
                "        timeout-minutes: 20\n",
                &format!("        timeout-minutes: {value}\n")
            )),
            [
                "job build: step 2 (`first line`) has no `timeout-minutes`, a whole number of minutes from 1"
            ],
            "{value}"
        );
    }
}

#[test]
fn a_job_without_a_bound_of_its_own_is_refused() {
    // Catches: a job left to GitHub's default of six hours; its steps' bounds are then compared
    // with nothing, and only a step without one is refused beside it.
    for to in ["", "    timeout-minutes: ${{ inputs.minutes }}\n"] {
        let text = with_in(BOUND, "    timeout-minutes: 30\n", to);
        assert_eq!(
            bounds(&text),
            ["job build: no `timeout-minutes` of its own, a whole number of minutes from 1"],
            "{to:?}"
        );
        assert_eq!(
            bounds(&with_in(&text, "        timeout-minutes: 20\n", "")),
            [
                "job build: no `timeout-minutes` of its own, a whole number of minutes from 1",
                "job build: step 2 (`first line`) has no `timeout-minutes`, a whole number of minutes from 1",
            ],
            "{to:?}"
        );
    }
}

#[test]
fn the_lint_holds_the_workflows_that_reach_the_farm_to_the_rule() {
    // Catches: the rule not called for a workflow that reaches the farm, so a bound removed from
    // a farm build, or raised to the job's, passes the lint.
    let blackbox = committed("blackbox.yml");
    let suites = step_number(
        &blackbox,
        "blackbox",
        "buck2 build //:blackbox on the farm, local 0",
    );
    assert_eq!(
        lint(
            "blackbox.yml",
            &with_in(
                &blackbox,
                "        if: ${{ vars.RELEASE_FARM_DOWN != 'true' }}\n        timeout-minutes: 150\n",
                "        if: ${{ vars.RELEASE_FARM_DOWN != 'true' }}\n"
            )
        ),
        [format!(
            "job blackbox: step {suites} (`buck2 build //:blackbox on the farm, local 0`) has no `timeout-minutes`, a whole number of minutes from 1"
        )]
    );
    let farm = committed("farm.yml");
    let build = step_number(
        &farm,
        "build",
        "buck2 build //:ci //:docs //:mojo on the farm, local 0",
    );
    assert_eq!(
        lint(
            "farm.yml",
            &with_in(
                &farm,
                "        timeout-minutes: 150\n",
                "        timeout-minutes: 180\n"
            )
        ),
        [format!(
            "job build: step {build} (`buck2 build //:ci //:docs //:mojo on the farm, local 0`): `timeout-minutes: 180` is not under the job's 180"
        )]
    );
    let mac = committed("mac-farm.yml");
    let compile = step_number(
        &mac,
        "compile",
        "Build hostkeeper, hk, hello and the bootstrap on a farm Mac",
    );
    let found = lint(
        "mac-farm.yml",
        &with_in(&mac, "        timeout-minutes: 50\n", ""),
    );
    assert!(
        found.contains(&format!(
            "job compile: step {compile} (`Build hostkeeper, hk, hello and the bootstrap on a farm Mac`) has no `timeout-minutes`, a whole number of minutes from 1"
        )),
        "{found:?}"
    );
}

#[test]
fn the_one_step_sized_from_its_uncached_run_is_the_build_of_the_buildrules_command_line() {
    // Catches: the exception taken by another step, so that its bound is no longer sized from its
    // longest successful run, or a floor lowered under the measured uncached run (22.75 min) and
    // the queue wait beside it (30 min).
    assert_eq!(
        UNCACHED,
        [Uncached {
            file: "farm.yml",
            job: "build",
            step: CLI_STEP,
            floor: 53,
        }]
    );
}

#[test]
fn the_build_of_the_buildrules_command_line_bound_under_its_uncached_run_is_refused() {
    // Catches: the bound of the build of the buildrules command line set back under its uncached
    // run, so that a bump of buildrules' pin ends at the bound before its tests leave the farm's
    // queue; and a floor that refuses its own value.
    let farm = committed("farm.yml");
    let at = step_number(&farm, "build", CLI_STEP);
    for minutes in ["30", "52"] {
        assert_eq!(
            lint("farm.yml", &with_bound(&farm, CLI_STEP, minutes)),
            [format!(
                "job build: step {at} (`{CLI_STEP}`): `timeout-minutes: {minutes}` is under 53, its uncached run with a full farm's queue (docs/farm.md, \"Time limits\")"
            )],
            "{minutes}"
        );
    }
    for minutes in ["53", "179"] {
        assert_eq!(
            lint("farm.yml", &with_bound(&farm, CLI_STEP, minutes)),
            Vec::<String>::new(),
            "{minutes}"
        );
    }
}

#[test]
fn the_exception_applied_to_a_step_that_does_not_build_the_pinned_cell_alone_is_refused() {
    // Catches: the uncached-run exception named for the build of `//:ci //:docs //:mojo`, the
    // table check, the build of `//:blackbox`, a build of the pinned cell beside a target of this
    // repository, a build of no target, or a build not through buck2-farm.
    let farm = committed("farm.yml");
    for step in [
        "buck2 build //:ci //:docs //:mojo on the farm, local 0",
        "The generated build table is fresh",
    ] {
        let at = step_number(&farm, "build", step);
        let other = [Uncached {
            file: "farm.yml",
            job: "build",
            step,
            floor: 1,
        }];
        assert_eq!(
            bounds_with("farm.yml", &farm, &other),
            [format!(
                "job build: step {at} (`{step}`) is sized from its uncached run, but it is not a komira-ai/komira/.github/actions/buck2-farm build of the pinned buildrules// cell alone"
            )],
            "{step}"
        );
    }
    let blackbox = committed("blackbox.yml");
    let suites = "buck2 build //:blackbox on the farm, local 0";
    let at = step_number(&blackbox, "blackbox", suites);
    let other = [Uncached {
        file: "blackbox.yml",
        job: "blackbox",
        step: suites,
        floor: 1,
    }];
    assert_eq!(
        bounds_with("blackbox.yml", &blackbox, &other),
        [format!(
            "job blackbox: step {at} (`{suites}`) is sized from its uncached run, but it is not a komira-ai/komira/.github/actions/buck2-farm build of the pinned buildrules// cell alone"
        )]
    );
    let refused = [
        "job build: step 1 (`Build the tool`) is sized from its uncached run, but it is not a komira-ai/komira/.github/actions/buck2-farm build of the pinned buildrules// cell alone",
    ];
    for (from, to) in [
        (
            "build buildrules//cli:buildrules --out out",
            "build buildrules//cli:buildrules //:ci --out out",
        ),
        ("build buildrules//cli:buildrules --out out", "build"),
        (
            "komira-ai/komira/.github/actions/buck2-farm@",
            "example/buck2-farm@",
        ),
    ] {
        assert_eq!(
            bounds_with("x.yml", &with_in(PINNED, from, to), &PINNED_EXCEPTION),
            refused,
            "{to:?}"
        );
    }
    let no_uses = with_in(
        PINNED,
        "        uses: komira-ai/komira/.github/actions/buck2-farm@901015765e514feea45246b4c955a917180eff59\n",
        "",
    );
    assert_eq!(bounds_with("x.yml", &no_uses, &PINNED_EXCEPTION), refused);
    let no_with = with_in(
        PINNED,
        "        with:\n          args: build buildrules//cli:buildrules --out out\n",
        "",
    );
    assert_eq!(bounds_with("x.yml", &no_with, &PINNED_EXCEPTION), refused);
}

#[test]
fn the_exception_holds_its_floor_and_names_a_step_that_is_there() {
    // Catches: a floor not held (one minute under it passes), held one minute too high (its own
    // value refused), an exception that silently holds nothing once its step, job or steps are
    // renamed or removed, and an exception read against a file it does not name.
    assert_eq!(
        bounds_with("x.yml", PINNED, &PINNED_EXCEPTION),
        Vec::<String>::new()
    );
    assert_eq!(
        bounds_with(
            "x.yml",
            &with_in(PINNED, "timeout-minutes: 60\n", "timeout-minutes: 53\n"),
            &PINNED_EXCEPTION
        ),
        Vec::<String>::new()
    );
    assert_eq!(
        bounds_with(
            "x.yml",
            &with_in(PINNED, "timeout-minutes: 60\n", "timeout-minutes: 52\n"),
            &PINNED_EXCEPTION
        ),
        [
            "job build: step 1 (`Build the tool`): `timeout-minutes: 52` is under 53, its uncached run with a full farm's queue (docs/farm.md, \"Time limits\")"
        ]
    );
    // A bound that is no bound is refused by the rule of every step, and once only.
    assert_eq!(
        bounds_with(
            "x.yml",
            &with_in(PINNED, "        timeout-minutes: 60\n", ""),
            &PINNED_EXCEPTION
        ),
        [
            "job build: step 1 (`Build the tool`) has no `timeout-minutes`, a whole number of minutes from 1"
        ]
    );
    let missing =
        ["job build: no step named `Build the tool`, which is sized from its uncached run"];
    for (from, to) in [
        ("      - name: Build the tool\n", "      - name: Build it\n"),
        ("  build:\n", "  other:\n"),
    ] {
        assert_eq!(
            bounds_with("x.yml", &with_in(PINNED, from, to), &PINNED_EXCEPTION),
            missing,
            "{to:?}"
        );
    }
    assert_eq!(
        bounds_with(
            "x.yml",
            "jobs:\n  build:\n    timeout-minutes: 180\n",
            &PINNED_EXCEPTION
        ),
        missing
    );
    assert_eq!(
        bounds_with("x.yml", "name: x\n", &PINNED_EXCEPTION),
        missing
    );
    assert_eq!(
        bounds_with(
            "y.yml",
            &with_in(PINNED, "timeout-minutes: 60\n", "timeout-minutes: 52\n"),
            &PINNED_EXCEPTION
        ),
        Vec::<String>::new()
    );
}
