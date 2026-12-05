//! The judge of a host's capacity and boot ([`super::judge`]), over its rules one by one: the
//! memory comparisons and their boundaries, the debounce, the baselines that are not judged, the
//! SMBIOS slots, CPUs, disks and interfaces, the assertions and their ends, and the boot's
//! `unexpected_reboot`. The judge reads no clock: each test names the time it judges at.

use super::*;
use crate::log_records::digest_id;

/// The time of the first report of the boots of these tests, and of the judging unless a test says.
const NOW: u64 = 1_800_000_000;

/// One GiB, in KiB.
const GIB: u64 = 1_048_576;

/// A host of 256 GiB of memory: the incident host's installed memory in KiB, rounded to a power
/// of two so that its 1% is not a round number.
const HOST_KIB: u64 = 268_435_456;

/// The incident's `MemTotal` before and after the fault, KiB.
const BEFORE: u64 = 268_320_876;
const AFTER: u64 = 251_543_660;

/// The installed memory of the incident host: 16 modules of 16 GiB.
const INSTALLED: u64 = 256 << 30;

/// A populated slot of `gib` GiB.
fn slot(locator: &str, gib: u64) -> Slot {
    Slot {
        locator: locator.to_owned(),
        size_bytes: gib << 30,
    }
}

/// A capacity of `mem_kib` of memory and 64 CPUs, nothing else.
fn capacity(mem_kib: u64) -> Capacity {
    Capacity {
        mem_total_kib: mem_kib,
        cpus_present: 64,
        ..Capacity::default()
    }
}

/// A disk.
fn disk(name: &str, size_bytes: u64, serial_digest: u64) -> Disk {
    Disk {
        name: name.to_owned(),
        size_bytes,
        serial_digest,
    }
}

/// An interface with a carrier at `speed_mbps`.
fn nic(name: &str, speed_mbps: u32) -> Nic {
    Nic {
        name: name.to_owned(),
        speed_mbps,
    }
}

/// A confirmed host whose high-water marks and last report are `high`, in the boot `b1` whose first
/// report was a thousand seconds before [`NOW`].
fn confirmed(high: Capacity) -> HostBaseline {
    HostBaseline {
        confirmed: true,
        last: high.clone(),
        high,
        boot_id: "b1".to_owned(),
        boot_first_unix: NOW - 1_000,
        ..HostBaseline::default()
    }
}

/// A report of `report` in the boot `b1`, after a clean shutdown, no SMBIOS read.
fn report(report: Capacity) -> Judged {
    Judged {
        boot_id: "b1".to_owned(),
        boot_unix: NOW - 1_000,
        clean_previous_shutdown: true,
        capacity: Some(report),
        ..Judged::default()
    }
}

/// The records `input` owes a host held as `prev`, at [`NOW`].
fn records(prev: &HostBaseline, input: &Judged) -> Vec<Record> {
    judge(prev, input, NOW).1
}

/// The `capacity_short` assertion the judge writes in the boot `b1` for `subject` of `component`.
fn asserted(component: &str, subject: &str, message: &str, raw: &str) -> Record {
    Record {
        event_id: digest_id("baseline", &["b1", subject]),
        time_unix: NOW,
        boot_id: "b1".to_owned(),
        component: component.to_owned(),
        subject: subject.to_owned(),
        severity: "warning".to_owned(),
        state: "asserted".to_owned(),
        source: "baseline".to_owned(),
        code: "capacity_short".to_owned(),
        message: message.to_owned(),
        raw: raw.to_owned(),
        ..Record::default()
    }
}

/// The messages of `records`.
fn messages(records: &[Record]) -> Vec<&str> {
    records.iter().map(|r| r.message.as_str()).collect()
}

/// Proves: the incident is judged: a confirmed host whose inventory names 16 modules of 16 GiB,
/// that held 268320876 kB and now reads 251543660 kB, is owed one `capacity_short` assertion for
/// memory whose message names the 16 GiB that are gone, both values and the inventory, and the
/// assertion is kept open.
///
/// Catches: the incident's lost DIMM passing as a healthy report.
#[test]
fn the_incident_is_one_capacity_short_record_naming_16_gib() {
    let prev = HostBaseline {
        installed_memory_bytes: INSTALLED,
        memory_modules: 16,
        ..confirmed(capacity(BEFORE))
    };
    let (next, written) = judge(&prev, &report(capacity(AFTER)), NOW);
    assert_eq!(
        written,
        [asserted(
            "memory",
            "memory",
            "Memory 16 GiB short: MemTotal 251543660 kB, was 268320876 kB (inventory: 16 x 16 GiB)",
            "MemTotal: 251543660 kB",
        )]
    );
    assert_eq!(
        next.open,
        [Open {
            finding: "memory".to_owned(),
            component: "memory".to_owned(),
            event_id: written[0].event_id.clone(),
        }]
    );
    assert_eq!(next.high, capacity(BEFORE));
    assert_eq!(next.last, capacity(AFTER));
}

/// Proves: against the high-water mark the tolerance is 1% or 1 GiB, whichever is larger, and a
/// loss of exactly the tolerance is no shortage: 2684354 kB on a 256 GiB host (its 1%), and 1 GiB on
/// a host of 50 GiB, whose 1% is under it.
///
/// Catches: a comparison that is at or below where it is below, and a tolerance of 1% on a small
/// host.
#[test]
fn the_tolerance_is_one_percent_or_one_gib_and_exactly_it_is_no_shortage() {
    let big = confirmed(capacity(HOST_KIB));
    assert_eq!(HOST_KIB / 100, 2_684_354);
    assert_eq!(records(&big, &report(capacity(HOST_KIB - 2_684_354))), []);
    assert_eq!(
        records(&big, &report(capacity(HOST_KIB - 2_684_355))).len(),
        1
    );

    let small_kib = 50 * GIB;
    let small = confirmed(capacity(small_kib));
    assert_eq!(records(&small, &report(capacity(small_kib - GIB))), []);
    assert_eq!(
        records(&small, &report(capacity(small_kib - GIB - 1))).len(),
        1
    );
}

/// Proves: on a 256 GiB host (268435456 kB) a loss of 2.5 GiB raises nothing and a loss of 2.6 GiB
/// is a record that says 2.6 GiB.
///
/// Catches: a tolerance in absolute KiB that is not the larger of 1% and 1 GiB.
#[test]
fn a_loss_of_2_5_gib_on_a_256_gib_host_is_none_and_2_6_gib_is_a_record() {
    let prev = confirmed(capacity(HOST_KIB));
    assert_eq!(records(&prev, &report(capacity(HOST_KIB - 2_621_440))), []);
    let written = records(&prev, &report(capacity(HOST_KIB - 2_726_298)));
    assert_eq!(
        messages(&written),
        ["Memory 2.6 GiB short: MemTotal 265709158 kB, was 268435456 kB"]
    );
}

/// Proves: a capacity is judged only when a report is at least 120 seconds after the first report
/// of its boot: 119 seconds after is not judged, 120 is.
///
/// Catches: a shortage raised on the early-boot values of the boot's first report.
#[test]
fn a_report_is_judged_from_120_seconds_after_the_first_of_its_boot() {
    let prev = confirmed(capacity(BEFORE));
    let short = report(capacity(AFTER));
    assert_eq!(DEBOUNCE_SECS, 120);
    assert_eq!(judge(&prev, &short, prev.boot_first_unix + 119).1, []);
    assert_eq!(judge(&prev, &short, prev.boot_first_unix + 120).1.len(), 1);
}

/// Proves: a host never judged keeps the first report of a boot: the first report of a new boot id
/// sets the boot and the time of its first report and moves the marks, writes nothing, and the
/// report two minutes after it is judged.
///
/// Catches: a new boot judged on its first report, and a first report that does not set the
/// boot's clock.
#[test]
fn the_first_report_of_a_boot_starts_the_debounce() {
    let prev = HostBaseline {
        installed_memory_bytes: INSTALLED,
        memory_modules: 16,
        ..HostBaseline::default()
    };
    let (first, written) = judge(&prev, &report(capacity(AFTER)), NOW);
    assert_eq!(written, []);
    assert_eq!((first.boot_id.as_str(), first.boot_first_unix), ("b1", NOW));
    assert_eq!(first.high, capacity(AFTER));
    let (_, later) = judge(&first, &report(capacity(AFTER)), NOW + 120);
    assert_eq!(later.len(), 1);
}

/// Proves: a host no operator confirmed and whose inventory names no installed memory is not
/// judged: its report only moves its marks and its last report, however short, and the same
/// report is judged once the inventory names the installed memory or an operator confirms it.
///
/// Catches: a host first seen already short baselined at its short value and then judged against
/// it, and an unconfirmed host that raises alerts.
#[test]
fn an_unconfirmed_host_is_shown_and_not_judged() {
    let prev = HostBaseline {
        high: capacity(BEFORE),
        last: capacity(BEFORE),
        boot_id: "b1".to_owned(),
        boot_first_unix: NOW - 1_000,
        ..HostBaseline::default()
    };
    let (next, written) = judge(&prev, &report(capacity(AFTER)), NOW);
    assert_eq!(written, []);
    assert_eq!(next.high, capacity(BEFORE));
    assert_eq!(next.last, capacity(AFTER));
    assert_eq!(next.open, []);

    let seeded = HostBaseline {
        installed_memory_bytes: INSTALLED,
        memory_modules: 16,
        ..prev.clone()
    };
    assert_eq!(records(&seeded, &report(capacity(AFTER))).len(), 1);
    let confirmed = HostBaseline {
        confirmed: true,
        ..prev
    };
    assert_eq!(records(&confirmed, &report(capacity(AFTER))).len(), 1);
}

/// Proves: a host whose inventory names its installed memory is judged by it from its first
/// report that is past the debounce, with no rebaseline: a `MemTotal` under 95% of the installed
/// memory is short whatever the marks hold, 95% exactly is not.
///
/// Catches: the inventory's installed memory ignored for a host no operator confirmed, and the
/// 95% bound taken from the marks.
#[test]
fn the_installed_memory_judges_a_host_nobody_confirmed_at_95_percent() {
    let installed = 20_u64 << 30;
    let prev = HostBaseline {
        installed_memory_bytes: installed,
        memory_modules: 2,
        boot_id: "b1".to_owned(),
        boot_first_unix: NOW - 1_000,
        ..HostBaseline::default()
    };
    // 95% of 20 GiB, in KiB.
    let floor = installed * 95 / 100 / 1024;
    assert_eq!(floor, 19_922_944);
    assert_eq!(records(&prev, &report(capacity(floor))), []);
    let written = records(&prev, &report(capacity(floor - 1)));
    assert_eq!(
        messages(&written),
        ["Memory 1 GiB short: MemTotal 19922943 kB (inventory: 2 x 10 GiB)"]
    );
}

/// Proves: a `MemTotal` of 0, which the daemon gives for a file it could not read, is judged by
/// neither the marks nor the installed memory.
///
/// Catches: a host whose `/proc/meminfo` could not be read raised as having lost all its memory.
#[test]
fn a_mem_total_that_was_not_read_is_not_a_shortage() {
    let prev = HostBaseline {
        installed_memory_bytes: INSTALLED,
        memory_modules: 16,
        ..confirmed(capacity(BEFORE))
    };
    assert_eq!(records(&prev, &report(capacity(0))), []);
}

/// A host of two 16 GiB modules whose high-water mark holds both, confirmed.
fn two_modules() -> HostBaseline {
    let both = Capacity {
        memory_devices: vec![slot("DIMM D1", 16), slot("DIMM D2", 16)],
        ..capacity(HOST_KIB)
    };
    HostBaseline {
        installed_memory_bytes: 32 << 30,
        memory_modules: 2,
        ..confirmed(both)
    }
}

/// The report of the two-module host that holds `devices` and lists `empty` as slots with no
/// module, its memory unchanged, its SMBIOS read as `smbios_ok`.
fn smbios(devices: Vec<Slot>, empty: &[&str], smbios_ok: bool) -> Judged {
    Judged {
        empty_slots: empty.iter().map(|slot| (*slot).to_owned()).collect(),
        smbios_ok,
        ..report(Capacity {
            memory_devices: devices,
            ..capacity(HOST_KIB)
        })
    }
}

/// Proves: with the SMBIOS read, the populated slots must number the inventory's modules and sum to
/// its installed memory, exactly: both modules is nothing, one module missing is a record naming the
/// slot and its state, `empty` when the report lists it with no module and `missing` when it lists
/// it not at all, and a module smaller is a record that says `smaller`, the sum alone being wrong.
///
/// Catches: a DIMM list compared only by its count, or only by its sum, and a record that does not
/// name the slot.
#[test]
fn the_smbios_slots_must_number_and_sum_to_the_inventory() {
    let prev = two_modules();
    let both = vec![slot("DIMM D1", 16), slot("DIMM D2", 16)];
    assert_eq!(records(&prev, &smbios(both, &[], true)), []);

    let empty = records(
        &prev,
        &smbios(vec![slot("DIMM D1", 16)], &["DIMM D2"], true),
    );
    assert_eq!(
        empty,
        [asserted(
            "memory",
            "DIMM D2",
            "Memory short: MemTotal 268435456 kB; DIMM D2 empty (inventory: 2 x 16 GiB)",
            "MemTotal: 268435456 kB | SMBIOS DIMM D2: no module",
        )]
    );
    let missing = records(&prev, &smbios(vec![slot("DIMM D1", 16)], &[], true));
    assert_eq!(
        messages(&missing),
        ["Memory short: MemTotal 268435456 kB; DIMM D2 missing (inventory: 2 x 16 GiB)"]
    );
    let smaller = records(
        &prev,
        &smbios(vec![slot("DIMM D1", 16), slot("DIMM D2", 8)], &[], true),
    );
    assert_eq!(smaller[0].subject, "DIMM D2");
    assert_eq!(
        smaller[0].raw,
        "MemTotal: 268435456 kB | SMBIOS DIMM D2: smaller module"
    );
    assert!(smaller[0].message.contains("DIMM D2 smaller"));
}

/// Proves: when no slot of the marks is the culprit, the first slot the report lists with no module
/// names the finding, and with none the finding is `memory`: a host that lists a module more than
/// its inventory names, with its slots all as the marks hold them, is short at `memory`.
///
/// Catches: a finding without a name when the marks hold no slots.
#[test]
fn a_finding_with_no_slot_of_the_marks_is_named_by_an_empty_slot_or_by_memory() {
    let no_marks = HostBaseline {
        installed_memory_bytes: 32 << 30,
        memory_modules: 2,
        ..confirmed(capacity(HOST_KIB))
    };
    let named = records(
        &no_marks,
        &smbios(vec![slot("DIMM D1", 16)], &["DIMM D2"], true),
    );
    assert_eq!(named[0].subject, "DIMM D2");
    let unnamed = records(&no_marks, &smbios(vec![slot("DIMM D1", 16)], &[], true));
    assert_eq!(unnamed[0].subject, "memory");
}

/// Proves: the SMBIOS is judged only when its source was read and the report lists a populated
/// slot: with the source unreadable, or with no slot listed (the daemon leaves the list out of a
/// heartbeat that has no room for it), a report that would otherwise not match the inventory
/// raises nothing.
///
/// Catches: a partial or left-out DIMM list raised as lost modules.
#[test]
fn an_unread_smbios_or_an_empty_device_list_is_not_judged() {
    let prev = two_modules();
    let one = vec![slot("DIMM D1", 16)];
    assert_eq!(
        records(&prev, &smbios(one.clone(), &["DIMM D2"], false)),
        []
    );
    assert_eq!(records(&prev, &smbios(Vec::new(), &[], true)), []);
    let no_inventory = confirmed(capacity(HOST_KIB));
    assert_eq!(records(&no_inventory, &smbios(one, &[], true)), []);
}

/// Proves: a shortage names a slot only from a report that lists slots: one that lists only slots
/// with no module names the first slot of the marks it lacks, and one whose SMBIOS lists nothing,
/// or was not read, names none.
///
/// Catches: a slot named for a shortage whose report said nothing of slots.
#[test]
fn a_slot_is_named_only_when_the_report_lists_slots() {
    let prev = two_modules();
    let short = |devices: Vec<Slot>, empty: &[&str], smbios_ok: bool| {
        let mut input = smbios(devices, empty, smbios_ok);
        input.capacity = input.capacity.map(|capacity| Capacity {
            mem_total_kib: HOST_KIB / 2,
            ..capacity
        });
        records(&prev, &input)
    };
    let listed = short(Vec::new(), &["DIMM D2"], true);
    assert_eq!(listed[0].subject, "DIMM D1");
    assert!(
        listed[0].message.contains("DIMM D1 missing"),
        "{}",
        listed[0].message
    );
    for unlisted in [
        short(Vec::new(), &[], true),
        short(Vec::new(), &["DIMM D2"], false),
    ] {
        assert_eq!(unlisted[0].subject, "memory");
        assert!(
            !unlisted[0].message.contains("DIMM"),
            "{}",
            unlisted[0].message
        );
    }
}

/// Proves: the message is told from what is known: a SMBIOS mismatch whose `MemTotal` did not fall
/// says `Memory short`, one whose inventory has no module count says the installed GiB alone, and
/// a host whose `MemTotal` was not read is told its installed memory short; a host with no installed
/// memory has no inventory part.
///
/// Catches: a message that claims a size for a shortage it measured none of, and an inventory part
/// that prints zero.
#[test]
fn the_message_says_only_what_is_known() {
    let no_count = HostBaseline {
        memory_modules: 0,
        ..two_modules()
    };
    let written = records(&no_count, &smbios(vec![slot("DIMM D1", 32)], &[], true));
    assert_eq!(
        messages(&written),
        ["Memory short: MemTotal 268435456 kB; DIMM D2 missing (inventory: 32 GiB)"]
    );

    let unread = Judged {
        capacity: Some(Capacity {
            memory_devices: vec![slot("DIMM D1", 16)],
            ..capacity(0)
        }),
        smbios_ok: true,
        ..report(Capacity::default())
    };
    let told = records(&two_modules(), &unread);
    assert_eq!(told[0].subject, "DIMM D2");
    assert!(
        told[0]
            .message
            .starts_with("Memory 256 GiB short: MemTotal 0 kB, was 268435456 kB; DIMM D2 missing"),
        "{}",
        told[0].message
    );

    let marks_only = confirmed(capacity(BEFORE));
    let written = records(&marks_only, &report(capacity(AFTER)));
    assert_eq!(
        messages(&written),
        ["Memory 16 GiB short: MemTotal 251543660 kB, was 268320876 kB"]
    );
}

/// Proves: fewer CPUs present than the high-water mark is a `cpu` record at `CPUs`, and as many or
/// more is nothing.
///
/// Catches: CPUs compared with the online count, and a host that gains CPUs judged.
#[test]
fn fewer_cpus_than_the_marks_is_a_cpu_record() {
    let prev = confirmed(capacity(HOST_KIB));
    let fewer = Capacity {
        cpus_present: 63,
        ..capacity(HOST_KIB)
    };
    assert_eq!(
        records(&prev, &report(fewer)),
        [asserted(
            "cpu",
            "CPUs",
            "CPUs: 63 present, was 64",
            "cpus_present 63, high 64"
        )]
    );
    let more = Capacity {
        cpus_present: 65,
        ..capacity(HOST_KIB)
    };
    assert_eq!(records(&prev, &report(more)), []);
}

/// Proves: a disk of the marks that the report lacks or holds smaller is a `disk` record naming
/// the disk, matched by the digest of its serial when it has one (a disk that moved to another name
/// is still there) and by its name when it has none.
///
/// Catches: a renamed disk raised as gone, a disk with no serial that is never matched, and a
/// smaller disk passing.
#[test]
fn a_disk_gone_or_smaller_is_a_disk_record_matched_by_serial_digest_else_name() {
    let marks = Capacity {
        disks: vec![disk("nvme0n1", 1_000, 7), disk("sda", 2_000, 0)],
        ..capacity(HOST_KIB)
    };
    let prev = confirmed(marks);
    let healthy = Capacity {
        disks: vec![disk("nvme3n1", 1_000, 7), disk("sda", 2_000, 0)],
        ..capacity(HOST_KIB)
    };
    assert_eq!(records(&prev, &report(healthy)), []);

    let lost = Capacity {
        disks: vec![disk("nvme3n1", 1_000, 9), disk("sdb", 2_000, 0)],
        ..capacity(HOST_KIB)
    };
    let written = records(&prev, &report(lost));
    assert_eq!(
        written,
        [
            asserted(
                "disk",
                "nvme0n1",
                "Disk nvme0n1 missing, was 1000 bytes",
                "Disk nvme0n1 missing, was 1000 bytes"
            ),
            asserted(
                "disk",
                "sda",
                "Disk sda missing, was 2000 bytes",
                "Disk sda missing, was 2000 bytes"
            ),
        ]
    );

    let smaller = Capacity {
        disks: vec![disk("nvme0n1", 900, 7), disk("sda", 2_000, 0)],
        ..capacity(HOST_KIB)
    };
    let written = records(&prev, &report(smaller));
    assert_eq!(
        messages(&written),
        ["Disk nvme0n1 smaller: 900 bytes, was 1000 bytes"]
    );
}

/// Proves: an interface of the marks (it had a carrier) that the report lacks, or holds with no
/// carrier, is a `pcie` record naming it, and one that still has a carrier, at any speed, is not.
///
/// Catches: an interface that lost its link passing, and a slower link raised.
#[test]
fn a_nic_that_lost_its_carrier_is_a_pcie_record() {
    let marks = Capacity {
        nics: vec![nic("eno1", 10_000)],
        ..capacity(HOST_KIB)
    };
    let prev = confirmed(marks);
    let with = |nics: Vec<Nic>| {
        report(Capacity {
            nics,
            ..capacity(HOST_KIB)
        })
    };
    assert_eq!(records(&prev, &with(vec![nic("eno1", 10_000)])), []);
    assert_eq!(records(&prev, &with(vec![nic("eno1", 1_000)])), []);
    let want = asserted(
        "pcie",
        "eno1",
        "NIC eno1 lost its link, was 10000 Mb/s",
        "nic eno1: no carrier, was 10000 Mb/s",
    );
    assert_eq!(
        records(&prev, &with(Vec::new())),
        std::slice::from_ref(&want)
    );
    assert_eq!(records(&prev, &with(vec![nic("eno1", 0)])), [want]);
}

/// A host short of memory in the boot `b1`, with the assertion open.
fn short_and_open() -> (HostBaseline, Record) {
    let prev = confirmed(capacity(BEFORE));
    let (next, written) = judge(&prev, &report(capacity(AFTER)), NOW);
    (next, written[0].clone())
}

/// Proves: a shortage that is still short writes no second assertion while the first is open, in
/// the same boot or in a new boot whose memory is still short against the high-water mark, which a
/// short boot does not lower.
///
/// Catches: an assertion written at every heartbeat, and a second short boot taken as the new
/// normal.
#[test]
fn an_open_assertion_is_not_asserted_again_and_a_short_boot_does_not_lower_the_marks() {
    let (open, first) = short_and_open();
    assert_eq!(open.open.len(), 1);
    assert_eq!(records(&open, &report(capacity(AFTER))), []);

    let rebooted = Judged {
        boot_id: "b2".to_owned(),
        ..report(capacity(AFTER))
    };
    let (next, written) = judge(&open, &rebooted, NOW + 600);
    assert_eq!(written, []);
    assert_eq!(next.boot_id, "b2");
    let (later, written) = judge(&next, &rebooted, NOW + 720);
    assert_eq!(written, []);
    assert_eq!(later.high, capacity(BEFORE));
    assert_eq!(later.open[0].event_id, first.event_id);
}

/// Proves: an assertion whose finding is not short in a judged report is ended by one `deasserted`
/// record, severity info, about the assertion, and removed from the open ones; a report in
/// a maintenance turn or inside the debounce ends nothing.
///
/// Catches: a restored capacity that leaves its alert up, an end that is not about its
/// assertion, and an assertion ended on a report that is not judged.
#[test]
fn a_restored_capacity_ends_its_assertion_with_a_deassertion_about_it() {
    let (open, first) = short_and_open();
    let restored = report(capacity(BEFORE));
    let (next, written) = judge(&open, &restored, NOW);
    assert_eq!(next.open, []);
    assert_eq!(
        written,
        [Record {
            event_id: digest_id("baseline-end", &[&first.event_id]),
            time_unix: NOW,
            boot_id: "b1".to_owned(),
            component: "memory".to_owned(),
            subject: "memory".to_owned(),
            severity: "info".to_owned(),
            state: "deasserted".to_owned(),
            source: "baseline".to_owned(),
            code: "capacity_short".to_owned(),
            message: "Capacity restored: memory".to_owned(),
            about: first.event_id.clone(),
            ..Record::default()
        }]
    );

    let turn = Judged {
        maintenance: true,
        ..restored.clone()
    };
    assert_eq!(judge(&open, &turn, NOW).1, []);
    assert_eq!(judge(&open, &turn, NOW).0.open, open.open);
    assert_eq!(judge(&open, &restored, open.boot_first_unix + 119).1, []);
}

/// Proves: a host in a turn of a maintenance run is not judged: a short report writes nothing and
/// opens nothing, though it moves the marks.
///
/// Catches: a host that is updating and rebooting raised for the memory it has not yet come back
/// with.
#[test]
fn a_maintenance_turn_defers_the_judging() {
    let prev = confirmed(capacity(BEFORE));
    let turn = Judged {
        maintenance: true,
        ..report(capacity(AFTER))
    };
    let (next, written) = judge(&prev, &turn, NOW);
    assert_eq!(written, []);
    assert_eq!(next.open, []);
    assert_eq!(next.last, capacity(AFTER));
}

/// Proves: the high-water marks hold the most of each part since the last rebaseline: the most
/// memory and CPUs, a slot at its largest size and a new slot added, a disk at its largest and a
/// new one added (by digest, else name), an interface at its fastest with one that has no
/// carrier left out.
///
/// Catches: marks that follow the last report down, and a union that duplicates a part.
#[test]
fn the_marks_hold_the_most_of_each_part() {
    let first = Capacity {
        memory_devices: vec![slot("DIMM D1", 16)],
        disks: vec![disk("nvme0n1", 100, 7), disk("sda", 50, 0)],
        nics: vec![nic("eno1", 1_000)],
        ..capacity(1_000)
    };
    let prev = confirmed(first);
    let second = Capacity {
        mem_total_kib: 900,
        memory_devices: vec![slot("DIMM D1", 8), slot("DIMM D2", 16)],
        cpus_present: 96,
        disks: vec![
            disk("nvme4n1", 200, 7),
            disk("sda", 60, 0),
            disk("sdb", 10, 0),
        ],
        nics: vec![nic("eno1", 10_000), nic("eno2", 0), nic("eno3", 100)],
    };
    let (next, _) = judge(&prev, &report(second), NOW);
    assert_eq!(
        next.high,
        Capacity {
            mem_total_kib: 1_000,
            memory_devices: vec![slot("DIMM D1", 16), slot("DIMM D2", 16)],
            cpus_present: 96,
            disks: vec![
                disk("nvme0n1", 200, 7),
                disk("sda", 60, 0),
                disk("sdb", 10, 0)
            ],
            nics: vec![nic("eno1", 10_000), nic("eno3", 100)],
        }
    );
}

/// Proves: a report with no capacity moves nothing of the capacity: the marks, the last report and
/// the open assertions are as they were, and the boot is still noted.
///
/// Catches: a heartbeat whose daemon could not read its capacity (a crash kernel's boot) clearing
/// the baseline.
#[test]
fn a_report_with_no_capacity_keeps_the_capacity_as_it_was() {
    let (open, _) = short_and_open();
    let input = Judged {
        boot_id: "b2".to_owned(),
        clean_previous_shutdown: true,
        ..Judged::default()
    };
    let (next, written) = judge(&open, &input, NOW + 5);
    assert_eq!(written, []);
    assert_eq!(
        next,
        HostBaseline {
            boot_id: "b2".to_owned(),
            boot_first_unix: NOW + 5,
            ..open
        }
    );
}

/// The `unexpected_reboot` record of the boot `boot`, which began at `time_unix`.
fn rebooted(boot: &str, time_unix: u64, message: &str) -> Record {
    Record {
        event_id: digest_id("shutdown", &[boot]),
        time_unix,
        boot_id: boot.to_owned(),
        component: "host".to_owned(),
        subject: "host".to_owned(),
        severity: "warning".to_owned(),
        state: "event".to_owned(),
        source: "shutdown".to_owned(),
        code: "unexpected_reboot".to_owned(),
        message: message.to_owned(),
        ..Record::default()
    }
}

/// A report of the boot `boot` that began at `began`, whose shutdown before it was `clean`.
fn boot(boot: &str, began: u64, clean: bool) -> Judged {
    Judged {
        boot_id: boot.to_owned(),
        boot_unix: began,
        clean_previous_shutdown: clean,
        ..Judged::default()
    }
}

/// Proves: a boot after one that did not end with a clean shutdown is one `unexpected_reboot`
/// record of the new boot, at the time the boot began (now when the host gives none), saying the
/// first 8 characters of the boot id; the same boot heard again is no new boot and writes
/// nothing.
///
/// Catches: a reboot written at every heartbeat, a record with the time of the heartbeat, and a
/// boot id that is not cut.
#[test]
fn a_boot_after_no_clean_shutdown_is_one_unexpected_reboot_record() {
    let prev = HostBaseline {
        boot_id: "b1".to_owned(),
        boot_first_unix: NOW - 5_000,
        ..HostBaseline::default()
    };
    let (next, written) = judge(&prev, &boot("b2", NOW - 60, false), NOW);
    assert_eq!(
        written,
        [rebooted(
            "b2",
            NOW - 60,
            "Rebooted with no clean shutdown (boot b2)"
        )]
    );
    assert_eq!((next.boot_id.as_str(), next.boot_first_unix), ("b2", NOW));
    assert_eq!(judge(&next, &boot("b2", NOW - 60, false), NOW + 30).1, []);

    let long = "0123456789abcdef";
    let written = records(&prev, &boot(long, 0, false));
    assert_eq!(
        written,
        [rebooted(
            long,
            NOW,
            "Rebooted with no clean shutdown (boot 01234567)"
        )]
    );
}

/// Proves: no `unexpected_reboot` is written for a clean shutdown, for the first boot the
/// coordinator sees, for a Mac (its daemon writes its own), for a host in a turn of a maintenance
/// run, and a report with no boot id is no boot.
///
/// Catches: each reboot that is not unexpected, or that is written twice, raised.
#[test]
fn no_unexpected_reboot_for_a_clean_shutdown_a_first_boot_a_mac_or_a_maintenance_turn() {
    let prev = HostBaseline {
        boot_id: "b1".to_owned(),
        ..HostBaseline::default()
    };
    assert_eq!(records(&prev, &boot("b2", NOW, true)), []);
    assert_eq!(
        records(&HostBaseline::default(), &boot("b2", NOW, false)),
        []
    );
    let mac = Judged {
        mac: true,
        ..boot("b2", NOW, false)
    };
    assert_eq!(records(&prev, &mac), []);
    let turn = Judged {
        maintenance: true,
        ..boot("b2", NOW, false)
    };
    assert_eq!(records(&prev, &turn), []);
    let (next, written) = judge(&prev, &boot("", NOW, false), NOW);
    assert_eq!((written, next), (Vec::new(), prev));
}
