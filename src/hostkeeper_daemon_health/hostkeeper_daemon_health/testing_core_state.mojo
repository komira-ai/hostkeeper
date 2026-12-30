# =============================================================================
# testing_core_state.mojo -- the state file every field of which is set, as the shared fixture holds it.
# =============================================================================
#
# `sample_file` builds the `HealthFile` that `crates/hostkeeper-daemon/tests/fixtures/shared/health-state.json` holds, byte for
# byte as the Rust writer writes it (`serde_json::to_vec`): a record of each severity with a text that JSON must escape, two
# source marks, a previous boot and a Mac's `runs` ring with two services. Production modules never import this one.
# =============================================================================

from hostkeeper_daemon_health.health_state import (
    HealthFile,
    Held,
    Marker,
    RunJob,
    RunSample,
    RunService,
    SourceMark,
)

comptime SHARED_STATE = "fixtures/shared/health-state.json"
"""The state file the Rust writer's test holds, staged from the Rust crate."""


def _samples(at: UInt64, count: UInt32) -> List[RunSample]:
    var out = List[RunSample]()
    out.append(RunSample(at, count))
    return out^


def sample_file() -> HealthFile:
    """The state file of the fixture."""
    var file = HealthFile()
    file.machine_id = "m-1"
    file.boot_id = "boot-2"
    file.boot_unix = 1795000000
    file.marker = Marker.CLEAN
    file.previous_clean = True
    file.previous_boot_id = "boot-1"
    file.previous_boot_unix = 1794000000
    file.held.records.append(
        Held(
            "sel:7",
            1794999000,
            True,
            1,
            "DIMM A1",
            3,
            1,
            "sel",
            "memory_uncorrectable",
            'Uncorrectable ECC at "DIMM A1" é',
            "0700\n\t" + chr(1),
            "",
            1,
            0,
        )
    )
    file.held.records.append(
        Held(
            "rasdaemon:12",
            1795000100,
            False,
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
        )
    )
    file.held.records.append(
        Held(
            "fold:smart:1795000200:5",
            1795000200,
            False,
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
        )
    )
    file.held.next_seq = 6
    file.sources.put("sel", SourceMark(1794000000, "7@1794999000"))
    file.sources.put("rasdaemon", SourceMark(1794000500, "12"))
    var db = List[RunJob]()
    db.append(RunJob("com.example.db", _samples(1795000100, 1)))
    var web = List[RunJob]()
    var busy = _samples(1795000000, 3)
    busy.append(RunSample(1795000300, 4))
    web.append(RunJob("com.example.web", busy^))
    web.append(RunJob("com.example.web-helper", _samples(1795000050, 0)))
    file.runs.services.append(RunService("db", db^))
    file.runs.services.append(RunService("web", web^))
    return file^
