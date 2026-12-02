//! The memory protection of the units that decide whether a host stays up and reachable through a
//! host-wide memory stall: the daemon's own unit (its test is in `unit_file.rs`), the drop-ins
//! the packages install for systemd-networkd and the ssh server, and the drop-in for
//! `system.slice`, their parent, whose protection bounds theirs.

use crate::unit::Unit;
use crate::{DROP_IN_UNITS, Kind, altered, drop_in_source, read, refuses};

/// The daemon's memory, 0.48 GB: what `hostkeeper.service` held (its `MemoryCurrent=`) on a
/// build-farm node running the daemon, read after a host-wide memory stall hung the daemon past
/// its watchdog. The unit's `MemoryMin=` holds at least this much, so the kernel reclaims the
/// rest of the host before the daemon's pages.
pub const DAEMON_MEMORY: u64 = 480_000_000;

/// The units of the host whose drop-in protects their memory, the section of the drop-in, the
/// least `MemoryMin=` it may set, and whether it lowers the unit's `OOMScoreAdjust=`. The ssh
/// drop-ins leave the score alone: a login's processes inherit the score of the server that
/// starts them. `ssh.service` is the server's unit on a deb host, `sshd.service` on an rpm host.
const PROTECTED: [(&str, &str, u64, bool); 3] = [
    ("ssh.service", "Service", 16 << 20, false),
    ("sshd.service", "Service", 16 << 20, false),
    ("systemd-networkd.service", "Service", 64 << 20, true),
];

/// The slice of the host's services, whose drop-in protects at least what its children's do.
const SLICE: &str = "system.slice";

/// A `MemoryMin=` value as systemd.resource-control(5) reads an amount: bytes, or a number with
/// a K, M, G or T suffix in powers of 1024. A percentage or `infinity` is refused: the
/// protection is an amount the packages can add up.
fn memory_bytes(value: &str) -> Result<u64, String> {
    let (digits, shift) = [('K', 10), ('M', 20), ('G', 30), ('T', 40)]
        .iter()
        .find_map(|(suffix, shift)| value.strip_suffix(*suffix).map(|d| (d, *shift)))
        .unwrap_or((value, 0));
    digits
        .parse::<u64>()
        .ok()
        .and_then(|n| n.checked_mul(1 << shift))
        .ok_or_else(|| format!("MemoryMin={value} is not an amount of memory"))
}

/// The `MemoryMin=` of `section`, in bytes, refused under `least`.
fn memory_min(unit: &Unit, section: &str, least: u64) -> Result<u64, String> {
    let value = unit.single(section, "MemoryMin")?;
    let bytes = memory_bytes(value)?;
    if bytes < least {
        return Err(format!(
            "MemoryMin={value} is under the {least} bytes it must protect"
        ));
    }
    Ok(bytes)
}

/// The `OOMScoreAdjust=` of `section`: below 0, so the kernel's OOM killer picks another
/// process first, and no lower than -1000, the least the kernel takes.
fn oom_below_zero(unit: &Unit, section: &str) -> Result<(), String> {
    let value = unit.single(section, "OOMScoreAdjust")?;
    match value.parse::<i32>() {
        Ok(score) if (-1000..0).contains(&score) => Ok(()),
        Ok(_) => Err(format!(
            "OOMScoreAdjust={value} is not below 0 and at least -1000"
        )),
        Err(_) => Err(format!("OOMScoreAdjust={value} is not a whole number")),
    }
}

/// The daemon unit's protection: a `MemoryMin=` of at least [`DAEMON_MEMORY`] and an
/// `OOMScoreAdjust=` below 0. Returns the `MemoryMin=` in bytes.
pub fn check_daemon_memory(text: &str) -> Result<u64, String> {
    let unit = Unit::parse(text)?;
    let bytes = memory_min(&unit, "Service", DAEMON_MEMORY)?;
    oom_below_zero(&unit, "Service")?;
    Ok(bytes)
}

/// The keys a drop-in may set, `keys`, all in `section`: anything else is refused with its line.
fn only_keys(unit: &Unit, section: &str, keys: &[&str]) -> Result<(), String> {
    match unit
        .entries
        .iter()
        .find(|e| e.section != section || !keys.contains(&e.key.as_str()))
    {
        Some(entry) => Err(format!(
            "line {}: [{}] {}= is not a key of this drop-in",
            entry.line, entry.section, entry.key
        )),
        None => Ok(()),
    }
}

/// A drop-in for a unit of the host: only `MemoryMin=`, and `OOMScoreAdjust=` when `adjusts`,
/// in `section`, the `MemoryMin=` at least `least`. Returns the `MemoryMin=` in bytes.
fn check_drop_in(text: &str, section: &str, least: u64, adjusts: bool) -> Result<u64, String> {
    let unit = Unit::parse(text)?;
    let keys: &[&str] = if adjusts {
        &["MemoryMin", "OOMScoreAdjust"]
    } else {
        &["MemoryMin"]
    };
    only_keys(&unit, section, keys)?;
    let bytes = memory_min(&unit, section, least)?;
    if adjusts {
        oom_below_zero(&unit, section)?;
    }
    Ok(bytes)
}

/// The `MemoryMin=` line of `text`, with its line end, for a case to alter.
fn min_line(text: &str) -> String {
    let line = text
        .lines()
        .find(|line| line.starts_with("MemoryMin="))
        .expect("the file sets MemoryMin=");
    format!("{line}\n")
}

/// Catches a host whose network or ssh server a memory stall can starve: networkd's drop-in
/// missing, without an `OOMScoreAdjust=` below 0, or with a `MemoryMin=` under 64 MiB; an ssh
/// drop-in missing or without a `MemoryMin=`; an ssh drop-in that lowers the server's score,
/// which every login would inherit; and a drop-in that sets anything else, a limit
/// (`MemoryMax=`) among them, or puts its keys outside `[Service]`.
#[test]
fn network_units_are_protected() {
    for (name, section, least, adjusts) in PROTECTED {
        let text = read(&drop_in_source(name));
        let check = |t: &str| check_drop_in(t, section, least, adjusts).map(|_| ());
        assert_eq!(check(&text), Ok(()), "{name}");
        let min = min_line(&text);
        let mut cases = vec![
            (altered(&text, &min, ""), "has no MemoryMin="),
            (
                altered(&text, &min, &format!("MemoryMin={}\n", least - 1)),
                "is under",
            ),
            (
                altered(&text, &min, "MemoryMin=5%\n"),
                "MemoryMin=5% is not an amount",
            ),
            (
                altered(&text, &min, &format!("{min}MemoryMax=1G\n")),
                "[Service] MemoryMax= is not a key of this drop-in",
            ),
            (
                altered(&text, "[Service]", "[Unit]"),
                "[Unit] MemoryMin= is not a key of this drop-in",
            ),
        ];
        if adjusts {
            let oom = "OOMScoreAdjust=-900\n";
            cases.extend([
                (altered(&text, oom, ""), "has no OOMScoreAdjust="),
                (
                    altered(&text, oom, "OOMScoreAdjust=0\n"),
                    "OOMScoreAdjust=0 is not below 0",
                ),
            ]);
        } else {
            cases.push((
                altered(&text, &min, &format!("{min}OOMScoreAdjust=-900\n")),
                "[Service] OOMScoreAdjust= is not a key of this drop-in",
            ));
        }
        refuses(check, &cases);
        // Exactly the least is enough.
        let exact = altered(&text, &min, &format!("MemoryMin={least}\n"));
        assert_eq!(check(&exact), Ok(()), "{name}");
    }
}

/// The `system.slice` drop-in: only `MemoryMin=`, in `[Slice]`, at least `children`.
fn check_slice(text: &str, children: u64) -> Result<(), String> {
    let unit = Unit::parse(text)?;
    only_keys(&unit, "Slice", &["MemoryMin"])?;
    memory_min(&unit, "Slice", children).map(|_| ())
}

/// Catches a `system.slice` whose protection is under the sum of its children's: the daemon's
/// unit (the larger of its two units), networkd's and both ssh servers'. A cgroup's
/// `memory.min` holds only up to what its parent's holds, so a slice under that sum leaves the
/// children short whatever their own values say. Also a slice drop-in that is missing, sets
/// anything else, or puts its key outside `[Slice]`, and a drop-in the packages install that
/// neither this test nor `network_units_are_protected` checks.
#[test]
fn system_slice_protects_at_least_its_childrens_sum() {
    let mut children: u64 = 0;
    for kind in Kind::ALL {
        let daemon = check_daemon_memory(&kind.read()).expect("the daemon unit protects memory");
        children = children.max(daemon);
    }
    for (name, section, least, adjusts) in PROTECTED {
        let text = read(&drop_in_source(name));
        children += check_drop_in(&text, section, least, adjusts).expect(name);
    }
    // Every drop-in the packages install is checked here or in `network_units_are_protected`.
    let mut checked: Vec<&str> = PROTECTED.iter().map(|(name, ..)| *name).collect();
    checked.push(SLICE);
    checked.sort_unstable();
    assert_eq!(checked, DROP_IN_UNITS);
    let text = read(&drop_in_source(SLICE));
    assert_eq!(check_slice(&text, children), Ok(()));
    let min = min_line(&text);
    let cases = [
        (altered(&text, &min, ""), "[Slice] has no MemoryMin="),
        (
            altered(&text, &min, &format!("MemoryMin={}\n", children - 1)),
            "is under",
        ),
        (
            altered(&text, &min, &format!("{min}MemoryMax=8G\n")),
            "[Slice] MemoryMax= is not a key of this drop-in",
        ),
        (
            altered(&text, "[Slice]", "[Service]"),
            "[Service] MemoryMin= is not a key of this drop-in",
        ),
    ];
    refuses(|t: &str| check_slice(t, children), &cases);
    // Exactly the sum is enough.
    let exact = altered(&text, &min, &format!("MemoryMin={children}\n"));
    assert_eq!(check_slice(&exact, children), Ok(()));
}
