//! The Host page's Hardware tab (`ui/hardware.js`, docs/design/host-health-alerts.md section 7):
//! whether the daemon reports its hardware, the repair cordon and Put back, the open hardware
//! alerts with their records and Acknowledge, Re-baseline, and the hardware event log with its
//! filters and raw lines; every action with a notes box it will not send empty.

mod support;

use serde_json::{Value, json};
use support::Ui;
use support::pages::{bodies, m, page_driver};

/// A live host that heartbeated, whose daemon announces `features`, with `services`.
fn host(node: &str, features: &[&str], services: Value) -> Value {
    json!({"nodeId": node, "live": true, "lastHeartbeatUnix": "1800000000",
           "heartbeat": {"features": features}, "services": services})
}

/// node-1 as the incident left it: its daemon reports its hardware, and it is not cordoned.
fn reporting() -> Value {
    host(
        "node-1",
        &["host-health-v1"],
        json!([{"service": "js-agent", "health": "HEALTH_HEALTHY"}]),
    )
}

/// node-1 cordoned for repair: every package of it is gated so.
fn cordoned() -> Value {
    host(
        "node-1",
        &["host-health-v1"],
        json!([{"service": "js-agent", "gateReason": "GATE_REASON_CORDONED_FOR_REPAIR"}]),
    )
}

const SEL_ID: &str = "sel:01a4@1790000000";
const SHORT_ID: &str = "baseline:node-1:b7c1:memory";
const ECC: &str = "Uncorrectable ECC error on DIMM D1";
/// What follows each alert that has a finding: its notes box and its button.
const ACK: &str = " Notes for Acknowledge: what was done Acknowledge";
const SEL_RAW: &str =
    "01a4 | 11/26/2026 | 03:00:12 | Memory #0x53 DIMM_D1 | Uncorrectable ECC | Asserted";

/// A record of node-1's log, of its event id, time, component, subject, severity, state, source
/// and message.
fn record(fields: [&str; 8]) -> Value {
    let [
        id,
        time,
        component,
        subject,
        severity,
        state,
        source,
        message,
    ] = fields;
    json!({"hostId": "node-1", "machineSerial": "SN-0001", "observedUnix": time,
           "event": {"eventId": id, "timeUnix": time, "component": format!("HARDWARE_COMPONENT_{component}"),
                     "subject": subject, "severity": format!("HARDWARE_SEVERITY_{severity}"),
                     "state": format!("HARDWARE_EVENT_STATE_{state}"), "source": source, "code": "x",
                     "message": message}})
}

/// node-1's log, newest first: an operator's note, the capacity record that began, the SEL's
/// uncorrectable error of the boot before (with its raw line), and the end of a sensor's condition.
fn log() -> Value {
    let mut note = record([
        "note:1",
        "1795670000",
        "HOST",
        "",
        "INFO",
        "EVENT",
        "operator",
        "replaced DIMM D1; memtest clean",
    ]);
    note["by"] = json!("alice");
    let short = record([
        SHORT_ID,
        "1795663000",
        "MEMORY",
        "DIMM D1",
        "WARNING",
        "ASSERTED",
        "baseline",
        "Memory 16 GiB short: MemTotal 251543660 kB, was 268320876 kB",
    ]);
    let mut sel = record([
        SEL_ID,
        "1795662012",
        "MEMORY",
        "DIMM D1",
        "CRITICAL",
        "EVENT",
        "sel",
        ECC,
    ]);
    sel["event"]["raw"] = json!(SEL_RAW);
    sel["event"]["ofPreviousBoot"] = json!(true);
    let ended = record([
        "sel:01a5@1790000000",
        "1795662240",
        "THERMAL",
        "CPU 1 Temp",
        "INFO",
        "DEASSERTED",
        "sel",
        "CPU 1 temperature back under its threshold",
    ]);
    json!({"records": [note, short, sel, ended]})
}

/// node-1's open alerts and two that are not its hardware alerts: a critical hardware fault with
/// its finding and records (one of them not in the log's first page), an acknowledged capacity
/// warning, a halt of node-1 and another host's hardware fault.
fn alerts() -> Value {
    json!({"alerts": [
        {"kind": "ALERT_KIND_HALT", "severity": "ALERT_SEVERITY_CRITICAL", "hostId": "node-1", "service": "js-agent",
         "message": "js-agent is halted", "firstObservedUnix": "1799990000"},
        {"kind": "ALERT_KIND_HARDWARE_FAULT", "severity": "ALERT_SEVERITY_CRITICAL", "hostId": "node-1",
         "message": "node-1: uncorrectable ECC error on DIMM D1; cordoned for repair", "firstObservedUnix": "1799990000",
         "events": [SEL_ID, "alert:raised:1"], "finding": "memory_uncorrectable/DIMM D1",
         "likelyCause": "js-agent unhealthy on node-1"},
        {"kind": "ALERT_KIND_CAPACITY_REGRESSED", "severity": "ALERT_SEVERITY_WARNING", "hostId": "node-1",
         "message": "node-1: memory 16 GiB short", "firstObservedUnix": "1799995000", "acknowledged": true,
         "events": [SHORT_ID], "finding": "capacity_short/DIMM D1"},
        {"kind": "ALERT_KIND_HARDWARE_FAULT", "severity": "ALERT_SEVERITY_CRITICAL", "hostId": "node-2",
         "message": "node-2: fault", "firstObservedUnix": "1799990000", "finding": "cpu_machine_check/CPU 1"},
    ]})
}

/// A gateway that answers the Host page's reads of `host` and Alerts.List with `alerts`.
fn host_ui(host: &Value, alerts: &Value) -> Ui {
    let ui = Ui::start();
    ui.reply(&m("Hosts/Get"), json!({ "host": host }));
    ui.reply(&m("Services/List"), json!({}));
    ui.reply(&m("Layout/Get"), json!({}));
    ui.reply(&m("Alerts/List"), alerts.clone());
    ui
}

/// The driver's helpers: `view(t)` is the Hardware tab of the tree `t` as the tests read it, and
/// `last()` the tree the page drew last.
const VIEW: &str = r#"
const last = () => (seen.shown.length === 0 ? tree : seen.shown[seen.shown.length - 1]);
const words = (n) => text(n).replace(/\s+/g, " ").trim();
const by = (t, name) => nodes(t).filter((n) => n.attrs["name"] === name);
const view = (t) => {
  const panel = by(t, "hardware")[0];
  const log = by(t, "hardware-log")[0];
  const cordon = by(t, "cordon")[0];
  return {
    reports: words(by(panel, "reports")[0]),
    cordon: cordon === undefined ? null : words(cordon),
    alerts: by(panel, "hardware-alert").map(words),
    rebaseline: by(t, "rebaseline-form").length,
    log: log === undefined ? null : rows(log),
    raw: log === undefined ? [] : by(log, "raw").map(words),
    buttons: nodes(t).filter((n) => n.tag === "button" && ["acknowledge", "rebaseline", "put-back", "log-show", "log-more"]
      .includes(n.attrs["name"])).map((n) => n.attrs["name"]),
  };
};
"#;

/// Renders node-1's page, then runs `then` with the helpers of [`VIEW`].
fn drive(ui: &mut Ui, answers: &str, then: &str) -> Value {
    ui.run(&page_driver(
        "host",
        r#"{ nodeId: "node-1" }"#,
        answers,
        &format!("{VIEW}{then}"),
    ))
}

#[test]
fn the_hardware_tab_reads_its_log_only_when_opened_and_shows_it_newest_first_with_raw_lines() {
    // Asserts: drawing the page reads no log and no run (Alerts.List stays its last read), and the
    // tab already says the daemon reports its hardware and lists node-1's two hardware alerts (not
    // its halt, not node-2's fault); opening the tab reads the log of node-1 once, 50 records at
    // most, and shows each record in the coordinator's order with its time (and "previous boot"),
    // severity, part, message (a condition begun or ended, a note's operator) and source, the SEL
    // line unfolded under its record; a record of the log an alert names shows under it, and the
    // record not among those read is counted.
    // Catches: a log read on every page view, a log of another host, a record without its raw line,
    // an alert listed without its records, a halt shown as a hardware alert.
    let mut ui = host_ui(&reporting(), &alerts());
    ui.reply(&m("Hardware/Log"), log());
    let out = drive(
        &mut ui,
        "[]",
        r#"
const before = view(tree);
await click(tree, "tab-hardware");
return { before, after: view(last()) };"#,
    );
    let fault = "hardware fault: memory_uncorrectable/DIMM D1 critical node-1: uncorrectable ECC error on DIMM D1; cordoned for repair Since 2027-01-15 05:13:20 UTC (first seen by the coordinator). Likely the cause of: js-agent unhealthy on node-1";
    let short = "capacity regressed: capacity_short/DIMM D1 warning acknowledged node-1: memory 16 GiB short Since 2027-01-15 06:36:40 UTC (first seen by the coordinator).";
    assert_eq!(
        out["out"]["before"],
        json!({"reports": "Hardware: reported by its daemon.", "cordon": null,
               "alerts": [
                   format!("{fault} 2 records of it not among the log's records shown.{ACK}"),
                   format!("{short} 1 record of it not among the log's records shown.{ACK}"),
               ],
               "rebaseline": 1, "log": null, "raw": [], "buttons": ["acknowledge", "acknowledge", "rebaseline"]})
    );
    assert_eq!(
        out["out"]["after"],
        json!({"reports": "Hardware: reported by its daemon.", "cordon": "Not cordoned for repair.",
               "alerts": [
                   format!("{fault} 2026-11-26 03:00:12 UTC: {ECC} 1 record of it not among the log's records shown.{ACK}"),
                   format!("{short} 2026-11-26 03:16:40 UTC: Memory 16 GiB short: MemTotal 251543660 kB, was 268320876 kB{ACK}"),
               ],
               "rebaseline": 1,
               "log": [
                   ["When", "Severity", "Part", "What", "Source"],
                   ["2026-11-26 05:13:20 UTC", "info", "host", "replaced DIMM D1; memtest clean (note by alice)", "operator"],
                   ["2026-11-26 03:16:40 UTC", "warning", "memory DIMM D1",
                    "Memory 16 GiB short: MemTotal 251543660 kB, was 268320876 kB (began)", "baseline"],
                   ["2026-11-26 03:00:12 UTC previous boot", "critical", "memory DIMM D1",
                    format!("{ECC} raw line {SEL_RAW}"), "sel"],
                   ["2026-11-26 03:04:00 UTC", "info", "thermal CPU 1 Temp",
                    "CPU 1 temperature back under its threshold (ended)", "sel"],
               ],
               "raw": [format!("raw line {SEL_RAW}")],
               "buttons": ["acknowledge", "acknowledge", "rebaseline", "log-show"]})
    );
    let reads: Vec<_> = bodies(&ui)
        .into_iter()
        .filter(|(method, _)| method.contains("Hardware/") || method.contains("Maintenance/"))
        .collect();
    assert_eq!(
        reads,
        [(m("Hardware/Log"), json!({"hostId": "node-1", "limit": 50}))]
    );
}

#[test]
fn drawing_the_host_page_leaves_alerts_list_its_last_read_and_the_tab_dot_says_how_bad() {
    // Asserts: with the Hardware tab not open, the page's reads end with Alerts.List; the tab's dot
    // is red for a critical hardware alert, amber for a warning alone or a repair cordon alone, and
    // absent for neither.
    // Catches: a hardware read added to every view of a host, a dot that hides a critical fault.
    let dot = r#"return nodes(named(tree, "tab-hardware")[0]).filter((n) => n.tag === "span").map((n) => n.attrs["class"]);"#;
    let mut ui = host_ui(&reporting(), &alerts());
    let out = drive(&mut ui, "[]", dot);
    assert_eq!(out["out"], json!(["dot bad"]));
    assert_eq!(ui.methods().last(), Some(&m("Alerts/List")));

    let warning = json!({"alerts": [{"kind": "ALERT_KIND_BMC_MISSING", "severity": "ALERT_SEVERITY_WARNING",
                                     "hostId": "node-1", "message": "no BMC answers", "firstObservedUnix": "1799990000"}]});
    for (host, alerts, tone) in [
        (reporting(), warning, json!(["dot warn"])),
        (cordoned(), json!({}), json!(["dot warn"])),
        (reporting(), json!({}), json!([])),
    ] {
        let mut ui = host_ui(&host, &alerts);
        let out = drive(&mut ui, "[]", dot);
        assert_eq!(out["out"], tone, "{alerts}");
    }
}

#[test]
fn the_log_filters_by_part_and_severity_and_reads_its_next_page() {
    // Asserts: Show reads the log again with the part and the least severity chosen, More reads
    // the page after the token the log gave and adds its records, and the last page offers no More;
    // a filter set back to every part and severity sends neither.
    // Catches: filters chosen and not sent, More that replaces the records or repeats the first
    // page, enum spellings the coordinator refuses.
    let mut ui = host_ui(&reporting(), &json!({}));
    let first = json!({"records": [record(["a", "1795670000", "MEMORY", "DIMM D1", "CRITICAL", "EVENT", "sel", "one"])],
                       "nextPageToken": "t-1"});
    ui.reply(&m("Hardware/Log"), json!({}));
    ui.reply(&m("Hardware/Log"), first);
    ui.reply(&m("Hardware/Log"), json!({"records": [record(["b", "1795663000", "MEMORY", "DIMM D2", "WARNING", "EVENT", "sel", "two"])]}));
    ui.reply(&m("Hardware/Log"), json!({}));
    let out = drive(
        &mut ui,
        "[]",
        r#"
await click(tree, "tab-hardware");
const empty = view(last());
choose(last(), "log-component", "memory");
choose(last(), "log-severity", "warning");
await click(last(), "log-show");
const filtered = view(last());
await click(last(), "log-more");
const more = view(last());
choose(last(), "log-component", "");
choose(last(), "log-severity", "");
await click(last(), "log-show");
return { empty: empty.buttons, filtered: filtered.log, more: more.log, moreButtons: more.buttons };"#,
    );
    assert_eq!(
        out["out"]["empty"],
        json!(["rebaseline", "log-show"]),
        "an empty log offers no More"
    );
    assert_eq!(
        out["out"]["filtered"],
        json!([
            ["When", "Severity", "Part", "What", "Source"],
            [
                "2026-11-26 05:13:20 UTC",
                "critical",
                "memory DIMM D1",
                "one",
                "sel"
            ],
        ])
    );
    assert_eq!(
        out["out"]["more"],
        json!([
            ["When", "Severity", "Part", "What", "Source"],
            [
                "2026-11-26 05:13:20 UTC",
                "critical",
                "memory DIMM D1",
                "one",
                "sel"
            ],
            [
                "2026-11-26 03:16:40 UTC",
                "warning",
                "memory DIMM D2",
                "two",
                "sel"
            ],
        ])
    );
    assert_eq!(out["out"]["moreButtons"], json!(["rebaseline", "log-show"]));
    let sent: Vec<_> = bodies(&ui)
        .into_iter()
        .filter(|(method, _)| *method == m("Hardware/Log"))
        .map(|(_, body)| body)
        .collect();
    let filter = json!({"hostId": "node-1", "limit": 50, "component": "HARDWARE_COMPONENT_MEMORY",
                        "severity": "HARDWARE_SEVERITY_WARNING"});
    let mut next = filter.clone();
    next["pageToken"] = json!("t-1");
    assert_eq!(
        sent,
        [
            json!({"hostId": "node-1", "limit": 50}),
            filter,
            next,
            json!({"hostId": "node-1", "limit": 50})
        ]
    );
}

#[test]
fn a_log_that_cannot_be_read_says_so_and_the_alerts_and_actions_stay() {
    // Asserts: a refused Hardware.Log says so with the refusal in the log's place and lists no
    // record (and no "No record."), while the alerts and their Acknowledge and
    // Re-baseline stay; when Alerts.List fails the tab says the alerts were not read rather than
    // that none is open; a daemon that does not report its hardware is said so and offered no
    // Re-baseline, and a host never heard since the coordinator started is said so.
    // Catches: a failed read that blanks the tab or hides the actions, Re-baseline offered to a
    // daemon that has nothing to baseline.
    let mut ui = host_ui(&reporting(), &alerts());
    ui.refuse(&m("Hardware/Log"), 500, "INTERNAL", "store_failed");
    let out = drive(
        &mut ui,
        "[]",
        r#"
await click(tree, "tab-hardware");
const log = by(last(), "hardware-log")[0];
return {
  said: nodes(log).filter((n) => ["error", "quiet"].includes(n.attrs["class"])).map(words),
  rows: rows(log).length,
  buttons: view(last()).buttons,
};"#,
    );
    assert_eq!(
        out["out"],
        json!({"said": ["The hardware log could not be read: INTERNAL store_failed"], "rows": 0,
               "buttons": ["acknowledge", "acknowledge", "rebaseline", "log-show"]})
    );

    let old = host("node-1", &["maintenance-v1"], json!([]));
    let mut ui = host_ui(&old, &json!({}));
    let out = drive(&mut ui, "[]", "return view(tree);");
    assert_eq!(
        out["out"]["reports"],
        "Hardware: not reported by this daemon's release."
    );
    assert_eq!(out["out"]["rebaseline"], json!(0));

    let mut ui = Ui::start();
    ui.reply(&m("Hosts/Get"), json!({ "host": reporting() }));
    ui.reply(&m("Services/List"), json!({}));
    ui.reply(&m("Layout/Get"), json!({}));
    let out = drive(
        &mut ui,
        "[]",
        r#"return { alerts: view(tree).alerts, said: by(tree, "hardware-alerts").map(words) };"#,
    );
    assert_eq!(
        out["out"],
        json!({"alerts": [], "said": [
            "The alerts were not read, so the host's open hardware alerts are not shown: the log below still is."
        ]})
    );

    let unheard = json!({"nodeId": "node-1", "lastHeartbeatUnix": "0"});
    let mut ui = host_ui(&unheard, &json!({}));
    let out = drive(&mut ui, "[]", "return view(tree);");
    assert_eq!(
        out["out"]["reports"],
        "Hardware: not heard from since the coordinator started."
    );
}

#[test]
fn acknowledge_sends_the_alerts_finding_with_notes_and_never_empty_notes() {
    // Asserts: Acknowledge with no notes, blank notes, a control character, or 121 bytes (41 euro
    // signs of 3 bytes each) sends nothing and says why; 120 bytes is taken; the notes typed for
    // the second alert go with its finding only, trimmed; the page refreshes and says what it did;
    // a refusal is reported and does not refresh.
    // Catches: an acknowledgement sent with empty notes, notes judged in characters instead of
    // bytes, the notes of one alert sent with another's finding.
    let mut ui = host_ui(&reporting(), &alerts());
    ui.reply(&m("Hardware/Log"), log());
    ui.reply(
        &m("Alerts/Acknowledge"),
        json!({"entry": {"seq": "12", "action": "alert_acknowledge"}}),
    );
    ui.reply(
        &m("Alerts/Acknowledge"),
        json!({"entry": {"seq": "13", "action": "alert_acknowledge"}}),
    );
    ui.refuse(&m("Alerts/Acknowledge"), 404, "NOT_FOUND", "unknown_alert");
    let out = drive(
        &mut ui,
        "[]",
        &format!(
            r#"
await click(tree, "tab-hardware");
const t = last();
await click(t, "acknowledge", 1);
type(t, "ack-notes", "   ", 1);
await click(t, "acknowledge", 1);
type(t, "ack-notes", "swapped\tDIMM", 1);
await click(t, "acknowledge", 1);
type(t, "ack-notes", "{euros41}", 1);
await click(t, "acknowledge", 1);
type(t, "ack-notes", "  known short: DIMM D1 out for repair  ", 1);
await click(t, "acknowledge", 1);
type(t, "ack-notes", "{a120}", 0);
await click(t, "acknowledge", 0);
await click(t, "acknowledge", 0);
return null;"#,
            euros41 = "\u{20ac}".repeat(41),
            a120 = "a".repeat(120)
        ),
    );
    assert_eq!(
        out["seen"]["reports"],
        json!([
            "Write notes first: what was done.",
            "Write notes first: what was done.",
            "Notes have no control character (a tab or a line break, for example).",
            "Notes are at most 120 bytes; these are 123.",
            "Acknowledged capacity_short/DIMM D1 on node-1: it leaves Home's banner until the host boots again or it gets worse, and the notes are in its hardware log.",
            "Acknowledged memory_uncorrectable/DIMM D1 on node-1: it leaves Home's banner until the host boots again or it gets worse, and the notes are in its hardware log.",
            "NOT_FOUND unknown_alert",
        ])
    );
    assert_eq!(out["seen"]["refreshes"], json!(2));
    let sent: Vec<_> = bodies(&ui)
        .into_iter()
        .filter(|(method, _)| *method == m("Alerts/Acknowledge"))
        .map(|(_, body)| body)
        .collect();
    let fault = json!({"hostId": "node-1", "finding": "memory_uncorrectable/DIMM D1", "notes": "a".repeat(120)});
    assert_eq!(
        sent,
        [
            json!({"hostId": "node-1", "finding": "capacity_short/DIMM D1", "notes": "known short: DIMM D1 out for repair"}),
            fault.clone(),
            fault,
        ]
    );
}

#[test]
fn rebaseline_needs_notes_and_asks_first() {
    // Asserts: Re-baseline with empty notes sends nothing; a no to the question sends nothing; a
    // yes sends the host and the trimmed notes, refreshes and says so. The question says the
    // baseline becomes the last report.
    // Catches: a baseline replaced without notes or without asking.
    let mut ui = host_ui(&reporting(), &json!({}));
    ui.reply(&m("Hardware/Log"), json!({}));
    ui.reply(
        &m("Alerts/Rebaseline"),
        json!({"entry": {"seq": "14", "action": "alert_rebaseline"}}),
    );
    let out = drive(
        &mut ui,
        "[false, true]",
        r#"
await click(tree, "tab-hardware");
const t = last();
await click(t, "rebaseline");
type(t, "rebaseline-notes", " DIMM D1 removed for good ");
await click(t, "rebaseline");
await click(t, "rebaseline");
return null;"#,
    );
    let question = "Re-baseline node-1? Its capacity baseline becomes its last capacity report, and its short-capacity records end.";
    assert_eq!(
        out["seen"]["reports"],
        json!([
            "Write notes first: what was done.",
            "Not re-baselined.",
            "Re-baselined node-1: the notes are in its hardware log."
        ])
    );
    assert_eq!(out["seen"]["questions"], json!([question, question]));
    assert_eq!(out["seen"]["refreshes"], json!(1));
    let sent: Vec<_> = bodies(&ui)
        .into_iter()
        .filter(|(method, _)| *method == m("Alerts/Rebaseline"))
        .collect();
    assert_eq!(
        sent,
        [(
            m("Alerts/Rebaseline"),
            json!({"hostId": "node-1", "notes": "DIMM D1 removed for good"})
        )]
    );
}

/// The open runs: a maintenance run of node-1 that is no repair, another host's repair run, and
/// node-1's repair run `run-7`.
fn runs() -> Value {
    json!({"runs": [
        {"id": "run-9", "state": "MAINTENANCE_STATE_RUNNING", "kinds": ["MAINTENANCE_KIND_LINUX"], "hostIds": ["node-1"]},
        {"id": "run-8", "state": "MAINTENANCE_STATE_RUNNING", "kinds": ["MAINTENANCE_KIND_REPAIR"], "hostIds": ["node-2"]},
        {"id": "run-7", "state": "MAINTENANCE_STATE_HALTED", "kinds": ["MAINTENANCE_KIND_REPAIR"], "hostIds": ["node-1"],
         "reason": "repair: hardware_fault memory_uncorrectable/DIMM D1"},
    ]})
}

/// node-1's turn of run-7 at `step`, with `reason`.
fn turn(step: &str, reason: &str) -> Value {
    json!({"run": {"id": "run-7"}, "hosts": [
        {"hostId": "node-1", "step": format!("MAINTENANCE_HOST_STEP_{step}"), "sinceUnix": "1799995000", "reason": reason},
    ]})
}

#[test]
fn a_host_held_for_repair_shows_its_run_and_put_back_needs_notes_and_asks_first() {
    // Asserts: opening the tab of a cordoned host reads the open runs, finds its repair run (not
    // its other run, not another host's repair) and reads that run; it says the run, its reason
    // and the halted turn with its reason; Put back with no notes or over 256 bytes sends nothing;
    // the question says a hardware alert still stands; a no sends nothing, a yes sends the run, the
    // host and the trimmed notes, refreshes and says so.
    // Catches: Put back without notes, Put back of the wrong run or host, a cordon whose run is not
    // shown.
    let mut ui = host_ui(&cordoned(), &alerts());
    ui.reply(&m("Hardware/Log"), json!({}));
    ui.reply(&m("Maintenance/List"), runs());
    ui.reply(&m("Maintenance/Get"), turn("HALTED", "held_for_repair"));
    ui.reply(
        &m("Maintenance/PutBack"),
        json!({"entry": {"seq": "15", "action": "maintenance_put_back"}}),
    );
    let out = drive(
        &mut ui,
        "[false, true]",
        &format!(
            r#"
await click(tree, "tab-hardware");
const t = last();
const cordon = view(t).cordon;
await click(t, "put-back");
type(t, "put-back-notes", "{long}");
await click(t, "put-back");
type(t, "put-back-notes", " replaced DIMM D1; memtest clean ");
await click(t, "put-back");
await click(t, "put-back");
return cordon;"#,
            long = "b".repeat(257)
        ),
    );
    assert_eq!(
        out["out"],
        "Cordoned for repair by run run-7: repair: hardware_fault memory_uncorrectable/DIMM D1. Its turn is halted since 2027-01-15 06:36:40 UTC (held_for_repair). Notes for Put back: what was repaired Put back"
    );
    let question = "Put node-1 back into service? Its drained services resume, and it is ordered packages again. A hardware alert of it still stands: say in the notes why it goes back.";
    assert_eq!(
        out["seen"]["reports"],
        json!([
            "Write notes first: what was done.",
            "Notes are at most 256 bytes; these are 257.",
            "Not put back.",
            "Put node-1 back: its daemon resumes its drained services at its next heartbeat, and the notes are in its hardware log.",
        ])
    );
    assert_eq!(out["seen"]["questions"], json!([question, question]));
    assert_eq!(out["seen"]["refreshes"], json!(1));
    let sent: Vec<_> = bodies(&ui)
        .into_iter()
        .filter(|(method, _)| method.contains("Maintenance/"))
        .collect();
    assert_eq!(
        sent,
        [
            (
                m("Maintenance/List"),
                json!({"states": ["MAINTENANCE_STATE_SCHEDULED", "MAINTENANCE_STATE_RUNNING", "MAINTENANCE_STATE_HALTED"]})
            ),
            (m("Maintenance/Get"), json!({"runId": "run-7"})),
            (
                m("Maintenance/PutBack"),
                json!({"runId": "run-7", "hostId": "node-1", "reason": "replaced DIMM D1; memtest clean"})
            ),
        ]
    );
}

#[test]
fn a_repair_turn_its_daemon_refuses_is_put_back_in_its_own_words() {
    // Asserts: a cordoned host whose repair turn its daemon refuses shows the turn refused with the
    // daemon's words and offers Put back; the question says the turn never drained and ends now,
    // and a yes sends the run, the host and the notes and says the turn ended before it drained.
    // Catches: a turn that never drained with no way to end it from the host's page.
    let mut ui = host_ui(&cordoned(), &json!({}));
    ui.reply(&m("Hardware/Log"), json!({}));
    ui.reply(&m("Maintenance/List"), runs());
    ui.reply(
        &m("Maintenance/Get"),
        turn("REFUSED", "release_unreadable: hello"),
    );
    ui.reply(
        &m("Maintenance/PutBack"),
        json!({"entry": {"seq": "16", "action": "maintenance_put_back"}}),
    );
    let out = drive(
        &mut ui,
        "[true]",
        r#"
await click(tree, "tab-hardware");
const t = last();
const cordon = view(t).cordon;
type(t, "put-back-notes", "never drained");
await click(t, "put-back");
return cordon;"#,
    );
    assert_eq!(
        out["out"],
        "Cordoned for repair by run run-7: repair: hardware_fault memory_uncorrectable/DIMM D1. Its turn is refused since 2027-01-15 06:36:40 UTC (release_unreadable: hello). Notes for Put back: what was repaired Put back"
    );
    assert_eq!(
        out["seen"]["questions"],
        json!([
            "Put node-1 back into service? Its repair turn never drained: the turn ends now, and it is ordered packages again."
        ])
    );
    assert_eq!(
        out["seen"]["reports"],
        json!([
            "Put node-1 back: its repair turn ended before it drained, and the notes are in its hardware log."
        ])
    );
    let sent: Vec<_> = bodies(&ui)
        .into_iter()
        .filter(|(method, _)| method.ends_with("Maintenance/PutBack"))
        .collect();
    assert_eq!(
        sent,
        [(
            m("Maintenance/PutBack"),
            json!({"runId": "run-7", "hostId": "node-1", "reason": "never drained"})
        )]
    );
}

#[test]
fn put_back_waits_for_a_halted_turn_and_a_cordon_whose_run_cannot_be_found_says_so() {
    // Asserts: a repair turn draining offers no Put back and says when it is offered;
    // a cordoned host whose open runs hold no repair run of it, or whose runs cannot be read, says
    // so and offers no Put back; with no hardware alert open the tab says so; a host that is not
    // cordoned reads no run.
    // Catches: Put back offered while the drain runs (the coordinator refuses not_halted), a
    // cordon shown as nothing when its run cannot be read.
    let cases = [
        (
            Some((runs(), turn("DRAINING", ""))),
            "Cordoned for repair by run run-7: repair: hardware_fault memory_uncorrectable/DIMM D1. Its turn is draining since 2027-01-15 06:36:40 UTC. Put back is offered before the turn drains, and once it is halted: drained, and held for repair.",
        ),
        (
            Some((json!({"runs": [runs()["runs"][0].clone()]}), json!({}))),
            "Cordoned for repair, and no open repair run lists the host: the Maintenance page shows its runs.",
        ),
        (
            None,
            "Cordoned for repair. Its repair run could not be read: UNIMPLEMENTED unimplemented",
        ),
    ];
    for (replies, said) in cases {
        let mut ui = host_ui(&cordoned(), &json!({}));
        ui.reply(&m("Hardware/Log"), json!({}));
        if let Some((list, get)) = replies {
            ui.reply(&m("Maintenance/List"), list);
            ui.reply(&m("Maintenance/Get"), get);
        }
        let out = drive(
            &mut ui,
            "[]",
            r#"
await click(tree, "tab-hardware");
return view(last());"#,
        );
        assert_eq!(out["out"]["cordon"], said);
        assert_eq!(out["out"]["alerts"], json!([]));
        assert!(
            !out["out"]["buttons"]
                .as_array()
                .expect("buttons")
                .contains(&json!("put-back")),
            "{said}"
        );
        assert!(
            super_text(&out).contains("No hardware alert is open."),
            "{}",
            super_text(&out)
        );
    }

    let mut ui = host_ui(&reporting(), &json!({}));
    ui.reply(&m("Hardware/Log"), json!({}));
    let out = drive(
        &mut ui,
        "[]",
        r#"
await click(tree, "tab-hardware");
return view(last()).cordon;"#,
    );
    assert_eq!(out["out"], "Not cordoned for repair.");
    assert!(!ui.methods().iter().any(|one| one.contains("Maintenance/")));
}

/// The page's text as it was first drawn.
fn super_text(out: &Value) -> &str {
    out["text"].as_str().expect("the page's text")
}

#[test]
fn notes_are_judged_trimmed_in_bytes_of_utf8() {
    // Asserts: the notes rule's boundaries: empty and blank refused, 120 bytes taken and 121
    // refused, 60 two-byte letters (120 bytes) taken and 41 three-byte signs (123) refused, a line
    // break or a DEL refused, white space around not counted; and 256 against Put back's bound.
    // Catches: a bound off by one, characters counted instead of bytes, a control character let
    // through.
    let mut ui = Ui::start();
    let out = ui.run(&format!(
        r#"
import {{ notesProblem }} from "./hardware.js";
export async function main() {{
  return [
    notesProblem("", 120), notesProblem("   ", 120),
    notesProblem("{a120}", 120), notesProblem("{a120}a", 120), notesProblem("  {a120}  ", 120),
    notesProblem("{e60}", 120), notesProblem("{euro41}", 120),
    notesProblem("one\ntwo", 120), notesProblem("one\u007ftwo", 120),
    notesProblem("{b256}", 256), notesProblem("{b256}b", 256),
  ];
}}"#,
        a120 = "a".repeat(120),
        e60 = "\u{e9}".repeat(60),
        euro41 = "\u{20ac}".repeat(41),
        b256 = "b".repeat(256)
    ));
    let write = "Write notes first: what was done.";
    let control = "Notes have no control character (a tab or a line break, for example).";
    assert_eq!(
        out,
        json!([
            write,
            write,
            null,
            "Notes are at most 120 bytes; these are 121.",
            null,
            null,
            "Notes are at most 120 bytes; these are 123.",
            control,
            control,
            null,
            "Notes are at most 256 bytes; these are 257.",
        ])
    );
}
