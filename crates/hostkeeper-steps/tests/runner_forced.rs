//! A record a `force` flagged `forced` (design section 5.6, steps 4 to 6; section 8.7): the
//! runner reads the flag before it launches any step and after every step returns, closes the
//! update `Failed`, `forced_over`, and launches nothing more.
//!
//! And `updater.after_force`: a hookless force stops whatever update the hook's own record holds,
//! and no step of that update runs again, so the hook's record can keep an update that is over.
//! The next update tells the hook, by that key in its params file on every step, until the hook
//! has run one of its steps to an exit; an update with no force before it carries no key.

mod support;

use std::fs;
use std::sync::Arc;
use std::sync::atomic::Ordering;

use hostkeeper_hook::{AFTER_FORCE_KEY, Class, Params, Phase, Step, Verdict};
use hostkeeper_steps::record::{
    Loaded, PARAMS_FILE, REASON_FORCED_OVER, RECORD_FILE, Record, State,
};
use hostkeeper_steps::runner::CheckFault;
use hostkeeper_steps::{
    CrashPoint, Finished, ForceFailure, ForcePhase, ForceRecord, ForceVerdict, RecordStore,
    UpdateOrder,
};
use support::{Event, FAIL, IRREVERSIBLE_OK, OK, Reply, Rig, io_err};

fn forced_over(phase: Phase) -> Finished {
    Finished {
        verdict: Verdict::Failed {
            phase,
            class: Class::Environment,
        },
        reason: Some(REASON_FORCED_OVER.to_owned()),
    }
}

fn record(rig: &Rig) -> Record {
    match rig.store().load().expect("the record") {
        Loaded::Current(rec) => *rec,
        other => panic!("no record: {other:?}"),
    }
}

/// Flags the record of `rig` when `step` starts, as a force does while the step runs.
fn flag_during(rig: &Rig, step: Step) {
    let state = rig.state.clone();
    rig.fake.on_run(move |call| {
        if call.invocation.step == step {
            let flagged = RecordStore::new(&state)
                .mark_forced()
                .expect("flag the record");
            assert!(flagged.is_some(), "an unfinished update is flagged");
        }
    });
}

/// Where the flag is set, how the rig is scripted for it, and the steps launched.
struct Row {
    name: &'static str,
    arm: fn(&Rig) -> bool,
    steps: &'static [Step],
    phase: Phase,
}

/// Catches a runner that reads the flag only after a step returns, or launches `rollback` for a
/// closed update: with the flag set before any step, after `prepare`, after `cutover`, after a
/// failed `cutover` that would run `rollback`, after a committed `cutover`, and on a resume of a
/// step left running, the update ends `Failed`, `forced_over` (after the commit once a step
/// committed), its record final and flagged, its params file gone, and no step launched after
/// the flag; the same order again is answered from the record.
#[test]
fn the_runner_checks_the_forced_flag_before_launching_a_step() {
    let rows = [
        Row {
            name: "before any step",
            arm: |rig| {
                let gate = Arc::new(|point: CrashPoint| point == CrashPoint::AfterWrite(1));
                assert!(rig.runner_gated(gate).run(&rig.order()).is_err());
                true
            },
            steps: &[],
            phase: Phase::BeforeCommit,
        },
        Row {
            name: "after prepare",
            arm: |rig| {
                flag_during(rig, Step::Prepare);
                false
            },
            steps: &[Step::Prepare],
            phase: Phase::BeforeCommit,
        },
        Row {
            name: "after cutover",
            arm: |rig| {
                flag_during(rig, Step::Cutover);
                false
            },
            steps: &[Step::Prepare, Step::Cutover],
            phase: Phase::BeforeCommit,
        },
        Row {
            name: "after a failed cutover",
            arm: |rig| {
                rig.fake.say(Step::Cutover, &[FAIL]);
                flag_during(rig, Step::Cutover);
                false
            },
            steps: &[Step::Prepare, Step::Cutover],
            phase: Phase::BeforeCommit,
        },
        Row {
            name: "after a committed cutover",
            arm: |rig| {
                rig.fake.say(Step::Cutover, &[IRREVERSIBLE_OK]);
                flag_during(rig, Step::Verify);
                false
            },
            steps: &[Step::Prepare, Step::Cutover, Step::Verify],
            phase: Phase::AfterCommit,
        },
        Row {
            name: "on resume",
            arm: |rig| {
                rig.fake.lose_run.store(2, Ordering::SeqCst);
                assert!(rig.runner().run(&rig.order()).is_err());
                true
            },
            steps: &[Step::Prepare, Step::Cutover],
            phase: Phase::BeforeCommit,
        },
    ];
    for row in rows {
        let rig = Rig::new("forced");
        let flag_first = (row.arm)(&rig);
        if flag_first {
            let flagged = rig.store().mark_forced().expect("flag the record");
            assert!(flagged.is_some(), "{}", row.name);
        }
        let events = rig.fake.events();
        let ended = rig.runner().run(&rig.order()).expect(row.name);
        assert_eq!(ended, forced_over(row.phase), "{}", row.name);
        assert_eq!(rig.fake.steps(), row.steps, "{}", row.name);
        if flag_first {
            assert_eq!(
                rig.fake.events(),
                events,
                "{}: nothing after the flag",
                row.name
            );
        }
        let rec = record(&rig);
        assert!(rec.forced, "{}", row.name);
        assert_eq!(
            rec.state,
            State::Finished {
                verdict: forced_over(row.phase).verdict,
                reason: Some(REASON_FORCED_OVER.to_owned()),
            },
            "{}",
            row.name
        );
        assert!(!rig.state.join(PARAMS_FILE).exists(), "{}", row.name);
        let again = rig.runner().run(&rig.order()).expect(row.name);
        assert_eq!(again, forced_over(row.phase), "{}", row.name);
        assert_eq!(rig.fake.steps(), row.steps, "{}", row.name);
        assert!(
            !rig.fake.events().iter().any(|event| matches!(
                event,
                Event::Run {
                    step: Step::Rollback | Step::Cleanup,
                    ..
                }
            )),
            "{}",
            row.name
        );
    }
}

/// Catches a flag written where no hooked update runs, written twice, or written over a record
/// that is not the runner's to close: no record, a finished one, a force's journal and one of a
/// newer schema are left as they are; an unfinished update is flagged once, and flagging it again
/// writes nothing.
#[test]
fn only_an_unfinished_hooked_update_is_flagged() {
    let rig = Rig::new("forced-mark");
    let store = rig.store().with_lock(Arc::default());
    assert!(store.mark_forced().expect("no record").is_none());

    rig.fake.lose_run.store(1, Ordering::SeqCst);
    assert!(rig.runner().run(&rig.order()).is_err());
    let flagged = store
        .mark_forced()
        .expect("flag")
        .expect("the update is unfinished");
    assert!(flagged.forced);
    assert!(record(&rig).forced);
    let no_writes =
        RecordStore::new(&rig.state).with_write_fault(Arc::new(|_: u64| Some(io_err())));
    assert!(
        no_writes
            .mark_forced()
            .expect("no write is tried")
            .is_some()
    );

    let path = rig.state.join(RECORD_FILE);
    let mut finished = record(&rig);
    finished.forced = false;
    finished.state = State::Finished {
        verdict: Verdict::Succeeded {
            promotion_pending: false,
        },
        reason: None,
    };
    let mut journal = finished.clone();
    journal.state = State::Pending;
    journal.force = Some(ForceRecord {
        target_version: "2.0.0".to_owned(),
        target_digest: "ab".repeat(32),
        from_version: None,
        phase: ForcePhase::Started,
        order_try: 1,
        halt_generation: 0,
        order_id: None,
        verdict: None,
    });
    for rec in [finished, journal] {
        rig.store().save(&rec).expect("write the record");
        let bytes = fs::read(&path).expect("the record");
        assert!(store.mark_forced().expect("read").is_none(), "{rec:?}");
        assert_eq!(fs::read(&path).expect("the record"), bytes);
    }
    fs::write(&path, r#"{"schema": 2}"#).expect("a newer record");
    assert!(store.mark_forced().expect("read").is_none());
    assert_eq!(
        fs::read_to_string(&path).expect("the record"),
        r#"{"schema": 2}"#
    );
}

/// Catches a runner that checks the flag only at the top of its loop, or that refuses to write a
/// record a step removed: the release check before a step is the last thing before the record
/// is written `running`. A flag set there stops the step from being launched. A record removed
/// there is written again, and the step runs.
#[test]
fn the_write_that_marks_a_step_running_reads_the_flag() {
    let rig = Rig::new("forced-at-launch");
    let state = rig.state.clone();
    let flag: CheckFault = Arc::new(move |step: Step| {
        if step == Step::Cutover {
            let flagged = RecordStore::new(&state)
                .mark_forced()
                .expect("flag the record");
            assert!(flagged.is_some(), "an unfinished update is flagged");
        }
        None
    });
    let runner = rig.runner().with_check_fault(flag);
    let ended = runner.run(&rig.order()).expect("the update ends");
    assert_eq!(ended, forced_over(Phase::BeforeCommit));
    assert_eq!(rig.fake.steps(), [Step::Prepare]);
    assert!(record(&rig).forced);

    let rig = Rig::new("forced-record-gone");
    let path = rig.state.join(RECORD_FILE);
    let remove: CheckFault = Arc::new(move |step: Step| {
        if step == Step::Cutover {
            fs::remove_file(&path).expect("remove the record");
        }
        None
    });
    let runner = rig.runner().with_check_fault(remove);
    let ended = runner.run(&rig.order()).expect("the update ends");
    assert_eq!(
        ended.verdict,
        Verdict::Succeeded {
            promotion_pending: false
        }
    );
    assert!(rig.fake.steps().contains(&Step::Cutover));
}

/// The order of `rig` with the coordinator's try `order_try`: each try is a new update.
fn order(rig: &Rig, order_try: u64) -> UpdateOrder {
    UpdateOrder {
        order_try: Some(order_try),
        ..rig.order()
    }
}

/// Leaves the record of `rig` as the journal of a force that ended with `verdict`, after an update
/// that succeeded, as the daemon's force writes it.
fn forced(rig: &Rig, verdict: ForceVerdict) {
    rig.runner().run(&order(rig, 1)).expect("the update before");
    let mut rec = record(rig);
    rec.order_try = Some(2);
    rec.state = State::Finished {
        verdict: Verdict::Succeeded {
            promotion_pending: false,
        },
        reason: None,
    };
    rec.force = Some(ForceRecord {
        target_version: "2.0.0".to_owned(),
        target_digest: "ab".repeat(32),
        from_version: Some("1.0.0".to_owned()),
        phase: ForcePhase::Verdicted,
        order_try: 2,
        halt_generation: 0,
        order_id: None,
        verdict: Some(verdict),
    });
    rig.store().save(&rec).expect("write the force's record");
    rig.fake.clear();
}

/// The value of `updater.after_force` in the params file of each step run since the fake was
/// last cleared, in order: `None` where the key is absent.
fn told(rig: &Rig) -> Vec<(Step, Option<bool>)> {
    rig.fake
        .runs()
        .into_iter()
        .map(|run| match run {
            Event::Run { step, params, .. } => {
                let parsed = Params::parse(&params).expect("the params file parses");
                (step, parsed.get_bool(AFTER_FORCE_KEY))
            }
            Event::Stop(unit) => panic!("a stop is no run: {unit}"),
        })
        .collect()
}

const STEPS: [Step; 4] = [Step::Prepare, Step::Cutover, Step::Verify, Step::Cleanup];

/// Catches the key left out after a force, written on some steps and not others, written as
/// anything but `true`, or carried past the update whose hook read it: after the journal of a
/// force, whether the force succeeded or failed, every step of the next update reads
/// `"updater.after_force" = true`; its hook ran each step to an exit, so its record no longer
/// owes the key, and the update after it carries none.
#[test]
fn the_update_after_a_force_tells_the_hook_on_every_step() {
    for verdict in [
        ForceVerdict::Succeeded,
        ForceVerdict::Failed {
            reason: ForceFailure::StartFailed,
        },
    ] {
        let rig = Rig::new("after-force-told");
        forced(&rig, verdict);
        rig.runner().run(&order(&rig, 3)).expect("the update");
        assert_eq!(
            told(&rig),
            STEPS.map(|step| (step, Some(true))),
            "{verdict:?}"
        );
        let params = rig.fake.runs().into_iter().find_map(|run| match run {
            Event::Run { params, .. } => Some(params),
            Event::Stop(_) => None,
        });
        assert!(
            params
                .expect("a run")
                .contains("\"updater.after_force\" = true\n"),
            "{verdict:?}"
        );
        assert!(!record(&rig).after_force_untold, "{verdict:?}");

        rig.fake.clear();
        rig.runner().run(&order(&rig, 4)).expect("the update after");
        assert_eq!(told(&rig), STEPS.map(|step| (step, None)), "{verdict:?}");
    }
}

/// Catches a key written with no force before the update: a first update, and one after a hooked
/// update that ended (whichever way), carry no `updater.after_force`.
#[test]
fn an_update_with_no_force_before_it_does_not_tell_the_hook() {
    let rig = Rig::new("after-force-none");
    rig.runner().run(&order(&rig, 1)).expect("the first update");
    assert_eq!(told(&rig), STEPS.map(|step| (step, None)));
    assert!(!record(&rig).after_force_untold);

    rig.fake.clear();
    rig.fake.say(Step::Cutover, &[FAIL]);
    rig.runner().run(&order(&rig, 2)).expect("a failed update");
    rig.fake.clear();
    rig.runner()
        .run(&order(&rig, 3))
        .expect("the update after it");
    assert_eq!(told(&rig), STEPS.map(|step| (step, None)));
}

/// Catches the key dropped by an update whose hook never read it: after a force, an update whose
/// hook path leads out of the release (no step starts) halts, with its record still owing the
/// key; once the halt is cleared, the next update carries it on every step.
#[test]
fn the_key_carries_past_an_update_whose_hook_never_started() {
    let rig = Rig::new("after-force-nostart");
    forced(&rig, ForceVerdict::Succeeded);
    let broken = UpdateOrder {
        hook_binary: "../old/hook".into(),
        ..order(&rig, 3)
    };
    let ended = rig.runner().run(&broken).expect("the update ends");
    assert_eq!(ended.verdict, Verdict::Halt);
    assert!(rig.fake.events().is_empty());
    assert!(record(&rig).after_force_untold);

    assert!(rig.runner().clear_halt().expect("the halt is cleared"));
    assert!(record(&rig).after_force_untold);
    rig.runner().run(&order(&rig, 4)).expect("the next update");
    assert_eq!(told(&rig), STEPS.map(|step| (step, Some(true))));
    assert!(!record(&rig).after_force_untold);
}

/// Catches a step killed at its bound counted as one the hook ran to its exit: after a force, an
/// update whose every step is killed (no exit code) still owes the key, and the next update
/// carries it; a run whose hook exits, whatever the code, pays it.
#[test]
fn a_step_killed_before_its_exit_does_not_pay_the_key() {
    let rig = Rig::new("after-force-killed");
    forced(&rig, ForceVerdict::Succeeded);
    rig.fake.reply_with(|_| Some(Reply::Killed));
    rig.runner().run(&order(&rig, 3)).expect("the update ends");
    assert!(!rig.fake.runs().is_empty());
    assert!(record(&rig).after_force_untold);

    rig.fake
        .reply_with(|step| (step == Step::Prepare).then_some(FAIL));
    if let State::Finished {
        verdict: Verdict::Halt,
        ..
    } = record(&rig).state
    {
        assert!(rig.runner().clear_halt().expect("the halt is cleared"));
    }
    rig.fake.clear();
    rig.runner().run(&order(&rig, 4)).expect("the next update");
    let steps = told(&rig);
    assert_eq!(steps.first(), Some(&(Step::Prepare, Some(true))));
    assert!(steps.iter().all(|(_, key)| *key == Some(true)), "{steps:?}");
    assert!(!record(&rig).after_force_untold);

    rig.fake.reply_with(|_| Some(OK));
    rig.fake.clear();
    rig.runner().run(&order(&rig, 5)).expect("the update after");
    assert_eq!(told(&rig), STEPS.map(|step| (step, None)));
}

/// Catches the field written where it is not set, so that a record of an earlier release would
/// change its bytes, or not read back: a record that owes nothing has no `after_force_untold`
/// key, a record written before the field existed reads as owing nothing, and one that owes the
/// key reads back the same.
#[test]
fn the_record_writes_after_force_untold_only_when_set() {
    let rig = Rig::new("after-force-record");
    rig.runner().run(&order(&rig, 1)).expect("the update");
    let path = rig.state.join(RECORD_FILE);
    let text = fs::read_to_string(&path).expect("the record");
    assert!(!text.contains("after_force_untold"), "{text}");
    assert!(!record(&rig).after_force_untold);

    let mut owing = record(&rig);
    owing.after_force_untold = true;
    rig.store().save(&owing).expect("write the record");
    let text = fs::read_to_string(&path).expect("the record");
    assert!(text.contains("\"after_force_untold\": true"), "{text}");
    assert_eq!(record(&rig), owing);
    assert!(owing.after_force_next());
    owing.after_force_untold = false;
    assert!(!owing.after_force_next());
}
