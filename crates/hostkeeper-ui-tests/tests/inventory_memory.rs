//! The Inventory page's memory fields (docs/design/host-health-alerts.md section 4.3): the memory
//! installed in a server and how many modules hold it, shown in the Memory column, typed in an
//! edited row as a size and a count, and sent with Enrollment.UpdateRecord only when they change,
//! both or neither.

mod support;

use serde_json::{Value, json};
use support::Ui;
use support::pages::{bodies, m, page_driver};

/// 256 GiB, in bytes.
const GIB_256: &str = "274877906944";

/// Three records: db-1 with 256 GiB in 16 modules, web-1 with none, mac-1 with 1536 MiB in one.
fn records() -> Value {
    json!({"records": [
        {"hostId": "db-1", "dataMacs": ["0c:c4:7a:00:00:02"], "installedMemoryBytes": GIB_256, "memoryModules": 16},
        {"hostId": "mac-1", "serial": "C02X1", "installedMemoryBytes": "1610612736", "memoryModules": 1},
        {"hostId": "web-1", "dataMacs": ["0c:c4:7a:00:00:31"]},
    ]})
}

/// A gateway with the records, no enrolled host and `updates` answers to UpdateRecord.
fn inventory_ui(updates: usize) -> Ui {
    let ui = Ui::start();
    ui.reply(&m("Enrollment/ListRecords"), records());
    ui.reply(&m("Hosts/List"), json!({}));
    for _ in 0..updates {
        ui.reply(&m("Enrollment/UpdateRecord"), json!({}));
    }
    ui
}

/// The bodies of UpdateRecord the page sent.
fn updates(ui: &Ui) -> Vec<Value> {
    bodies(ui)
        .into_iter()
        .filter(|(method, _)| *method == m("Enrollment/UpdateRecord"))
        .map(|(_, body)| body)
        .collect()
}

#[test]
fn sizes_of_memory_are_read_in_binary_units_and_whole_bytes() {
    // Asserts: a number alone is GiB; GiB, MiB, TiB and their one-letter forms in any case are
    // powers of two; a count of bytes is taken as such; a fraction is taken when it gives whole
    // bytes; 0, a negative, a fraction of a byte, a decimal unit (GB), a word and more than
    // 2^64 - 1 bytes are refused (null). A size is shown in the largest unit that divides it, else
    // in bytes, and every size shown reads back as the same bytes.
    // Catches: 256 GiB sent as 256 * 10^9, a fraction rounded silently, a size past uint64 sent,
    // an edit of a record of an odd size that cannot be saved as it was.
    let mut ui = Ui::start();
    let out = ui.run(
        r#"
import { memoryBytes, sizeWords } from "./pages/inventory.js";
export async function main() {
  const read = ["256", "256 GiB", "256g", "1.5 TiB", "1536 MiB", "0.5", "512m", "16777215 TiB",
    "1000 bytes", "1000B", "0", "-1", "0.1", "16 GB", "lots", "", "16777216 TiB"].map((text) => {
    const bytes = memoryBytes(text);
    return bytes === null ? null : bytes.toString();
  });
  const sizes = [274877906944n, 1649267441664n, 1610612736n, 1099511627776n, 1000n];
  const shown = sizes.map(sizeWords);
  const back = shown.map((words, i) => memoryBytes(words) === sizes[i]);
  return { read, shown, back };
}"#,
    );
    assert_eq!(
        out["read"],
        json!([
            GIB_256,
            GIB_256,
            GIB_256,
            "1649267441664",
            "1610612736",
            "536870912",
            "536870912",
            "18446742974197923840",
            "1000",
            "1000",
            null,
            null,
            null,
            null,
            null,
            null,
            null
        ])
    );
    assert_eq!(
        out["shown"],
        json!(["256 GiB", "1536 GiB", "1536 MiB", "1 TiB", "1000 bytes"])
    );
    assert_eq!(out["back"], json!([true, true, true, true, true]));
}

#[test]
fn the_memory_column_says_the_size_and_the_modules_and_an_edit_starts_from_them() {
    // Asserts: the table has a Memory column after Notes: "256 GiB in 16 modules", "1536 MiB in
    // 1 module", "-" for a record with none and in the add row; an edited row holds two inputs,
    // the size and the modules, filled with what the record keeps.
    // Catches: bytes shown raw, "1 modules", an edit that starts empty and clears the memory.
    let mut ui = inventory_ui(0);
    let out = ui.run(&page_driver(
        "inventory",
        r#"{ edit: "db-1" }"#,
        "[]",
        r#"
const value = (name) => named(tree, name)[0].attrs["value"];
return { rows: rows(tree).map((row) => [row[0], row[4]]), memory: value("edit-memory"), modules: value("edit-modules") };"#,
    ));
    assert_eq!(
        out["out"],
        json!({"rows": [["Server name", "Memory"], ["db-1", ""], ["mac-1 no data MAC", "1536 MiB in 1 module"],
                        ["web-1", "-"], ["", "-"]],
               "memory": "256 GiB", "modules": "16"})
    );
}

/// Opens `host`'s row for editing, types `memory` and `modules`, and presses Save.
fn save(host: &str, memory: &str, modules: &str) -> String {
    page_driver(
        "inventory",
        &format!("{{ edit: \"{host}\" }}"),
        "[]",
        &format!(
            r#"
type(tree, "edit-memory", "{memory}");
type(tree, "edit-modules", "{modules}");
await click(tree, "save-record");
return {{
  errors: [named(tree, "edit-memory-error")[0], named(tree, "edit-modules-error")[0]].map(text),
}};"#
        ),
    )
}

#[test]
fn save_sends_the_memory_only_when_it_changes_and_both_fields_together() {
    // Asserts: a new size and count are sent as bytes (a string, as a uint64 is) and a count, with
    // the MACs and notes; the same size typed another way (256g for 256 GiB) and the same count
    // send no memory field; both fields emptied clear the record's memory (0 and 0); a record with
    // none left empty sends none.
    // Catches: every Save rewriting the memory, a clear that sends nothing, bytes sent as a number.
    let cases = [
        ("db-1", "512 GiB", "16", Some(("549755813888", 16))),
        ("db-1", "256g", "16", None),
        ("db-1", "", "", Some(("0", 0))),
        ("web-1", "", "", None),
        ("web-1", "64", "4", Some(("68719476736", 4))),
    ];
    for (host, memory, modules, expected) in cases {
        let mut ui = inventory_ui(1);
        let out = ui.run(&save(host, memory, modules));
        assert_eq!(
            out["out"]["errors"],
            json!(["", ""]),
            "{host} {memory} {modules}"
        );
        let sent = updates(&ui);
        assert_eq!(sent.len(), 1, "{host} {memory} {modules}");
        let fields = (
            sent[0].get("installedMemoryBytes").cloned(),
            sent[0].get("memoryModules").cloned(),
        );
        let want = expected.map_or((None, None), |(bytes, count)| {
            (Some(json!(bytes)), Some(json!(count)))
        });
        assert_eq!(fields, want, "{host} {memory} {modules}");
    }
}

#[test]
fn a_size_without_its_count_or_a_bad_one_sends_nothing_and_says_which_field() {
    // Asserts: a size with no count, a count with no size, a size that is not one, 0 modules and a
    // count past uint32 each send nothing, mark the field that is wrong and say "Correct the marked
    // fields.".
    // Catches: half of the pair sent (the coordinator refuses it), a module count of 0 sent with a
    // size.
    let both = "Give the installed memory and its modules both, or neither.";
    let size = "Installed memory is a size such as 256 GiB, 1536 MiB or 1 TiB (a number alone is GiB), in whole bytes.";
    let count = "Modules is how many memory modules are installed: a whole number, 1 or more.";
    let cases = [
        ("256 GiB", "", ["", both]),
        ("", "16", [both, ""]),
        ("256 GB", "16", [size, ""]),
        ("256", "0", ["", count]),
        ("256", "4294967296", ["", count]),
        ("0.1", "1.5", [size, count]),
    ];
    for (memory, modules, errors) in cases {
        let mut ui = inventory_ui(1);
        let out = ui.run(&save("web-1", memory, modules));
        assert_eq!(out["out"]["errors"], json!(errors), "{memory} {modules}");
        assert_eq!(
            out["seen"]["reports"],
            json!(["Correct the marked fields."]),
            "{memory} {modules}"
        );
        assert!(updates(&ui).is_empty(), "{memory} {modules}");
    }
}
