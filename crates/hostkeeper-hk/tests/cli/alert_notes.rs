//! `hk alerts acknowledge` and `hk alerts rebaseline`, and the installed memory of `hk enrollment
//! update-record`, as `hk` sends them: the path each posts to and the body its flags make, with
//! the 64-bit memory size as a string and the module count as a number.

use crate::rig::{Rig, Server, call};

/// The path of `Alerts.Acknowledge`.
const ACKNOWLEDGE: &str = "/hostkeeper.operator.v1.Alerts/Acknowledge";
/// The path of `Alerts.Rebaseline`.
const REBASELINE: &str = "/hostkeeper.operator.v1.Alerts/Rebaseline";
/// The path of `Enrollment.UpdateRecord`.
const UPDATE_RECORD: &str = "/hostkeeper.operator.v1.Enrollment/UpdateRecord";

/// Runs `hk` with `words` against a server that answers 200 with `{}`, and gives what it ended
/// with, the path it posted to and the body it sent; the server saw exactly one request.
fn post(rig: &Rig, words: &[&str]) -> ((u8, String, String), String, String) {
    let server = Server::canned(&rig.pki, 200, "{}");
    let ran = rig.hk(&call(rig, server.port, words));
    let seen = server.seen();
    assert_eq!(seen.len(), 1, "{words:?}: {seen:#?}");
    assert_eq!(seen[0].method, "POST", "{words:?}");
    (
        (ran.code, ran.stdout, ran.stderr),
        seen[0].target.clone(),
        seen[0].text(),
    )
}

/// Proves: `hk alerts acknowledge` posts to `Alerts.Acknowledge` the host id, the finding and the
/// notes under their JSON names, in the order the request declares them, with the quotes of the
/// notes escaped; a flag left out is left out of the body (the coordinator refuses it); each
/// exits 0 with the coordinator's answer on stdout.
///
/// Catches: the command dispatched to another method, a flag that does not reach its field, and a
/// notes text sent unescaped.
#[test]
fn alerts_acknowledge_posts_the_host_the_finding_and_the_notes() {
    let rig = Rig::new("alerts-acknowledge");
    let cases = [
        (
            vec![
                "alerts",
                "acknowledge",
                "--host-id",
                "db-1",
                "--finding",
                "memory_uncorrectable/DIMM D1",
                "--notes",
                "ticket \"HW-12\": DIMM D1 swapped",
            ],
            r#"{"hostId":"db-1","finding":"memory_uncorrectable/DIMM D1","notes":"ticket \"HW-12\": DIMM D1 swapped"}"#,
        ),
        (
            vec!["alerts", "acknowledge", "--host-id", "db-1"],
            r#"{"hostId":"db-1"}"#,
        ),
    ];
    for (words, body) in cases {
        let (ended, target, sent) = post(&rig, &words);
        assert_eq!(ended, (0, "{}\n".to_owned(), String::new()), "{words:?}");
        assert_eq!(target, ACKNOWLEDGE, "{words:?}");
        assert_eq!(sent, body, "{words:?}");
    }
}

/// Proves: `hk alerts rebaseline` posts to `Alerts.Rebaseline` the host id and the notes, and no
/// finding flag exists for it (a `--finding` is a usage error that exits 2 with exactly that message and sends nothing).
///
/// Catches: the command dispatched to `Acknowledge`, and a flag the request does not have taken
/// without complaint.
#[test]
fn alerts_rebaseline_posts_the_host_and_the_notes() {
    let rig = Rig::new("alerts-rebaseline");
    let (ended, target, sent) = post(
        &rig,
        &[
            "alerts",
            "rebaseline",
            "--host-id",
            "db-1",
            "--notes",
            "16 GiB of DIMMs removed on purpose",
        ],
    );
    assert_eq!(ended, (0, "{}\n".to_owned(), String::new()));
    assert_eq!(target, REBASELINE);
    assert_eq!(
        sent,
        r#"{"hostId":"db-1","notes":"16 GiB of DIMMs removed on purpose"}"#
    );

    let server = Server::canned(&rig.pki, 200, "{}");
    let ran = rig.hk(&call(
        &rig,
        server.port,
        &["alerts", "rebaseline", "--finding", "x/y"],
    ));
    assert_eq!(
        (ran.code, ran.stdout.as_str(), ran.stderr.as_str()),
        (2, "", "hk: alerts rebaseline has no flag --finding\n")
    );
    assert!(server.seen().is_empty());
}

/// Proves: `hk enrollment update-record` takes `--installed-memory-bytes` and `--memory-modules`
/// and posts them after the fields it had: the byte count as a 64-bit string, the module count as
/// a number, `0` and `0` as given (they clear the memory), and with neither flag the body has
/// neither key (the memory is left as it is).
///
/// Catches: a memory flag that is not a flag of the command, a byte count written as a number
/// (a 64-bit value a JSON reader rounds), and a flag left out that is sent as zero.
#[test]
fn update_record_posts_the_installed_memory_only_when_given() {
    let rig = Rig::new("update-record-memory");
    let cases = [
        (
            vec![
                "enrollment",
                "update-record",
                "--host-id",
                "db-1",
                "--installed-memory-bytes",
                "274877906944",
                "--memory-modules",
                "16",
            ],
            r#"{"hostId":"db-1","installedMemoryBytes":"274877906944","memoryModules":16}"#,
        ),
        (
            vec![
                "enrollment",
                "update-record",
                "--host-id",
                "db-1",
                "--installed-memory-bytes",
                "0",
                "--memory-modules",
                "0",
            ],
            r#"{"hostId":"db-1","installedMemoryBytes":"0","memoryModules":0}"#,
        ),
        (
            vec!["enrollment", "update-record", "--host-id", "db-1"],
            r#"{"hostId":"db-1"}"#,
        ),
    ];
    for (words, body) in cases {
        let (ended, target, sent) = post(&rig, &words);
        assert_eq!(ended, (0, "{}\n".to_owned(), String::new()), "{words:?}");
        assert_eq!(target, UPDATE_RECORD, "{words:?}");
        assert_eq!(sent, body, "{words:?}");
    }
}
