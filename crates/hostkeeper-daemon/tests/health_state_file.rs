//! The health state file (`hostkeeper_daemon::health_state`, `health-state.json`) held to the shared
//! fixture `tests/fixtures/shared/health-state.json`, which the Mojo port
//! (`src/hostkeeper_daemon_health`, `test_health_state.mojo`) is held to as well: both builds write
//! and read the same bytes (docs/design/mojo-hostkeeper.md, section 5.1).

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use hostkeeper_daemon::health_state::{
    self, HEALTH_FILE, HealthFile, Held, Marker, Queue, Read, SourceMark,
};
use hostkeeper_daemon::mac_runs::{RunSample, RunsRing};
use hostkeeper_testkit::Scratch;

fn shared() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/shared/health-state.json")
}

#[expect(
    clippy::too_many_arguments,
    reason = "one argument per field of a held record, in its declared order"
)]
fn held(
    event_id: &str,
    time_unix: u64,
    of_previous_boot: bool,
    component: i32,
    subject: &str,
    severity: i32,
    state: i32,
    source: &str,
    code: &str,
    message: &str,
    raw: &str,
    about: &str,
    count: u64,
    seq: u64,
) -> Held {
    Held {
        event_id: event_id.to_owned(),
        time_unix,
        of_previous_boot,
        component,
        subject: subject.to_owned(),
        severity,
        state,
        source: source.to_owned(),
        code: code.to_owned(),
        message: message.to_owned(),
        raw: raw.to_owned(),
        about: about.to_owned(),
        count,
        seq,
    }
}

fn samples(of: &[(u64, u32)]) -> Vec<RunSample> {
    of.iter()
        .map(|&(at, count)| RunSample { at, count })
        .collect()
}

/// The state the shared fixture holds: every field set, three held records of each severity (one
/// a fold, texts that need escaping), two source marks and a Mac's `runs` ring.
fn sample() -> HealthFile {
    HealthFile {
        machine_id: "m-1".to_owned(),
        boot_id: "boot-2".to_owned(),
        boot_unix: 1_795_000_000,
        marker: Marker::Clean,
        previous_clean: true,
        previous_boot_id: "boot-1".to_owned(),
        previous_boot_unix: 1_794_000_000,
        held: Queue {
            records: vec![
                held(
                    "sel:7",
                    1_794_999_000,
                    true,
                    1,
                    "DIMM A1",
                    3,
                    1,
                    "sel",
                    "memory_uncorrectable",
                    "Uncorrectable ECC at \"DIMM A1\" é",
                    "0700\n\t\u{1}",
                    "",
                    1,
                    0,
                ),
                held(
                    "rasdaemon:12",
                    1_795_000_100,
                    false,
                    2,
                    "cpu 3",
                    2,
                    2,
                    "rasdaemon",
                    "cpu_corrected",
                    "corrected",
                    "",
                    "sel:7",
                    1,
                    1,
                ),
                held(
                    "fold:smart:1795000200:5",
                    1_795_000_200,
                    false,
                    4,
                    "sda",
                    1,
                    1,
                    "smart",
                    "folded",
                    "4 info records of smart folded into one while held",
                    "temp 41",
                    "",
                    4,
                    2,
                ),
            ],
            next_seq: 6,
        },
        sources: BTreeMap::from([
            (
                "rasdaemon".to_owned(),
                SourceMark {
                    first_read_unix: 1_794_000_500,
                    mark: "12".to_owned(),
                },
            ),
            (
                "sel".to_owned(),
                SourceMark {
                    first_read_unix: 1_794_000_000,
                    mark: "7@1794999000".to_owned(),
                },
            ),
        ]),
        runs: RunsRing {
            services: BTreeMap::from([
                (
                    "db".to_owned(),
                    BTreeMap::from([("com.example.db".to_owned(), samples(&[(1_795_000_100, 1)]))]),
                ),
                (
                    "web".to_owned(),
                    BTreeMap::from([
                        (
                            "com.example.web".to_owned(),
                            samples(&[(1_795_000_000, 3), (1_795_000_300, 4)]),
                        ),
                        (
                            "com.example.web-helper".to_owned(),
                            samples(&[(1_795_000_050, 0)]),
                        ),
                    ]),
                ),
            ]),
        },
    }
}

/// Proves the state file this daemon writes for the sample state is the shared fixture byte for
/// byte (compact JSON in the fields' declared order, serde_json's escapes, no line end), and that
/// the fixture reads back to the same state.
///
/// Catches: a writer whose bytes drift from the file the Mojo build is held to, or a field the
/// reader of either build takes under another name.
#[test]
fn the_shared_health_state_file_is_what_this_writer_renders() {
    let dir = Scratch::under(
        Path::new(env!("CARGO_TARGET_TMPDIR")),
        "health-state-shared",
    )
    .expect("a scratch directory");
    let expected = fs::read(shared()).expect("the shared fixture");
    health_state::write(dir.path(), &sample(), &|_| false).expect("the state file is written");
    assert_eq!(
        fs::read(dir.path().join(HEALTH_FILE)).expect("the written file"),
        expected
    );

    fs::write(dir.path().join(HEALTH_FILE), &expected).expect("the fixture in place");
    assert_eq!(health_state::read(dir.path(), "m-1"), Read::Read(sample()));
}
