//! The contract every store of the hosts' capacity baselines keeps ([`conformance`]), run against
//! the memory store here, the file store in `baseline_files_tests.rs` and the table in
//! `store/postgres/tests/baseline_rows.rs`. No clock is read.

use std::collections::BTreeMap;
use std::sync::Arc;

use crate::baseline::{
    BaselineStore, Capacity, Disk, HostBaseline, MemoryBaselines, Nic, Open, Slot,
};

/// A store of the baselines under [`conformance`]: the one live, and one started again on what
/// the live one made durable.
pub(crate) trait Subject {
    /// The store that writes.
    fn live(&self) -> Arc<dyn BaselineStore>;
    /// A store started again on what the live one holds.
    fn restarted(&self) -> Arc<dyn BaselineStore>;
}

/// A baseline with every field set, `n` telling one host's from another's.
pub(crate) fn baseline(n: u64) -> HostBaseline {
    let high = Capacity {
        mem_total_kib: 268_320_876 + n,
        memory_devices: vec![
            Slot {
                locator: "DIMM D1".to_owned(),
                size_bytes: 16 << 30,
            },
            Slot {
                locator: "DIMM D2".to_owned(),
                size_bytes: 16 << 30,
            },
        ],
        cpus_present: 2,
        disks: vec![Disk {
            name: "nvme0n1".to_owned(),
            size_bytes: 1_000_204_886_016,
            serial_digest: 0xabcd + n,
        }],
        nics: vec![Nic {
            name: "eno1".to_owned(),
            speed_mbps: 10_000,
        }],
    };
    HostBaseline {
        installed_memory_bytes: 256 << 30,
        memory_modules: 16,
        confirmed: n.is_multiple_of(2),
        last: Capacity {
            mem_total_kib: 251_543_660,
            ..high.clone()
        },
        high,
        boot_id: format!("boot-{n}"),
        boot_first_unix: 1_800_000_000 + n,
        open: vec![Open {
            finding: "memory".to_owned(),
            component: "memory".to_owned(),
            event_id: format!("baseline:{n}"),
        }],
    }
}

/// The contract: no baseline is held at first; a baseline put is the one got, every field of it,
/// a host's key compared byte by byte (`host-a` and `host-A` are two hosts), and one with every
/// field at its default is held as that; a put on a host replaces its baseline whole and leaves
/// the others; `all` answers every host; and a store started again holds the same, and takes a
/// put the next one sees.
pub(crate) fn conformance(subject: &dyn Subject) {
    let store = subject.live();
    assert_eq!(store.get("host-a"), Ok(None));
    assert_eq!(store.all(), Ok(BTreeMap::new()));

    let (a, upper, empty) = (baseline(1), baseline(2), HostBaseline::default());
    store.put("host-a", &a).expect("written");
    store.put("host-A", &upper).expect("written");
    store.put("host-empty", &empty).expect("written");
    assert_eq!(store.get("host-a"), Ok(Some(a.clone())));
    assert_eq!(store.get("host-A"), Ok(Some(upper.clone())));
    assert_eq!(store.get("host-empty"), Ok(Some(empty.clone())));
    assert_eq!(store.get("host-b"), Ok(None));
    let mut held: BTreeMap<String, HostBaseline> = [
        ("host-A", upper),
        ("host-a", a.clone()),
        ("host-empty", empty),
    ]
    .into_iter()
    .map(|(host, baseline)| (host.to_owned(), baseline))
    .collect();
    assert_eq!(store.all(), Ok(held.clone()));

    let changed = HostBaseline {
        confirmed: !a.confirmed,
        boot_id: "boot-new".to_owned(),
        open: Vec::new(),
        ..a
    };
    store.put("host-a", &changed).expect("replaced");
    assert_eq!(store.get("host-a"), Ok(Some(changed.clone())));
    held.insert("host-a".to_owned(), changed);
    assert_eq!(store.all(), Ok(held.clone()));

    assert_eq!(subject.restarted().all(), Ok(held.clone()));
    let third = baseline(3);
    subject
        .restarted()
        .put("host-c", &third)
        .expect("written by the store started again");
    held.insert("host-c".to_owned(), third);
    assert_eq!(subject.restarted().all(), Ok(held));
}

/// The memory store: it has no restart, so the store started again is the live one.
struct OnMemory(Arc<MemoryBaselines>);

impl Subject for OnMemory {
    fn live(&self) -> Arc<dyn BaselineStore> {
        self.0.clone()
    }

    fn restarted(&self) -> Arc<dyn BaselineStore> {
        self.0.clone()
    }
}

/// Proves: the memory store keeps the contract every store of the baselines keeps.
///
/// Catches: a default store that replaces a baseline in part, mixes two hosts' keys, or answers
/// a host it holds none of.
#[test]
fn the_memory_store_keeps_the_contract() {
    conformance(&OnMemory(Arc::new(MemoryBaselines::default())));
}
