//! How Home tells a person of a host's hardware (docs/design/host-health-alerts.md section 7): the
//! banner of the hosts that need attention (`attentionOf` of `ui/health.js`, drawn by
//! `ui/pages/home.js`) and a server's badges (`badgesOf`, drawn in the list, the rack's table and on
//! a server's faceplate or box by `ui/lab.js` and `ui/sleds.js`).

mod support;

use serde_json::{Value, json};
use support::Ui;
use support::pages::{m, page_driver};

/// An alert of Alerts.List that names `host`.
fn alert(kind: &str, severity: &str, host: &str, message: &str, since: &str) -> Value {
    json!({"kind": format!("ALERT_KIND_{kind}"), "severity": format!("ALERT_SEVERITY_{severity}"),
           "hostId": host, "message": message, "firstObservedUnix": since})
}

/// `alert`, acknowledged by an operator.
fn acknowledged(kind: &str, severity: &str, host: &str, message: &str, since: &str) -> Value {
    let mut one = alert(kind, severity, host, message, since);
    one["acknowledged"] = json!(true);
    one
}

/// A live host that heartbeated, with `services`.
fn live(node: &str, services: Value) -> Value {
    json!({"nodeId": node, "live": true, "lastHeartbeatUnix": "1800000000", "services": services})
}

/// A service gated as on a host cordoned for repair.
fn cordoned() -> Value {
    json!([{"service": "hostkeeper", "gateReason": "GATE_REASON_CORDONED_FOR_REPAIR", "health": "HEALTH_HEALTHY"}])
}

/// Runs `body` (JavaScript with `health`, the module, in scope) and returns what it returns.
fn pure(body: &str) -> Value {
    let mut ui = Ui::start();
    ui.run(&format!(
        r#"
import * as health from "./health.js";
export async function main() {{
  {body}
}}"#
    ))
}

const ECC: &str = "node-1: uncorrectable ECC error on DIMM D1; cordoned for repair";
const SHORT: &str = "node-2: memory 16 GiB short of its baseline";

#[test]
fn a_badge_says_the_worst_host_health_alert_a_source_not_monitored_and_the_repair_cordon() {
    // Asserts: a critical host health alert gives `critical` (an acknowledged one too: it is still
    // open) over a warning of the same host; a warning alone gives `warning`, a host the job server
    // refuses every job included; a source not monitored
    // is its own grey badge and no warning; a host cordoned for repair says so in blue, after its
    // severity; alerts of other kinds (a halt, a failed prerequisite), of another host or of the
    // fleet give no badge, and neither does a healthy host.
    // Catches: every alert of a host drawn as a hardware badge, an acknowledged fault that loses its
    // badge, a cordon not shown, a badge on the wrong host.
    let alerts = json!([
        acknowledged("HARDWARE_FAULT", "CRITICAL", "node-1", ECC, "1799990000"),
        alert(
            "CAPACITY_REGRESSED",
            "WARNING",
            "node-1",
            "short",
            "1799995000"
        ),
        alert(
            "CAPACITY_REGRESSED",
            "WARNING",
            "node-2",
            SHORT,
            "1799995000"
        ),
        alert(
            "HOST_NOT_MONITORED",
            "WARNING",
            "node-3",
            "rasdaemon unreadable",
            "1799995000"
        ),
        alert(
            "STORAGE_FAILING",
            "CRITICAL",
            "node-4",
            "nvme1n1 failing",
            "1799995000"
        ),
        alert(
            "HOST_NOT_MONITORED",
            "WARNING",
            "node-4",
            "smart unsupported",
            "1799995000"
        ),
        alert(
            "HALT",
            "CRITICAL",
            "node-5",
            "js-agent is halted",
            "1799995000"
        ),
        alert(
            "PREREQUISITE_FAILED",
            "WARNING",
            "node-5",
            "xcode failed",
            "1799995000"
        ),
        alert(
            "CERT_NEAR_EXPIRY",
            "CRITICAL",
            "",
            "the certificate expires",
            "1799995000"
        ),
        alert(
            "HOST_REFUSES_JOBS",
            "WARNING",
            "node-8",
            "node-8 has taken no job",
            "1799995000"
        ),
    ]);
    let hosts = json!([
        live("node-1", json!([])),
        live("node-2", json!([])),
        live("node-3", json!([])),
        live("node-4", cordoned()),
        live("node-5", json!([])),
        live("node-6", cordoned()),
        live("node-7", json!([])),
        live("node-8", json!([])),
    ]);
    let out = pure(&format!(
        "return {hosts}.map((host) => health.badgesOf(host, {alerts}));"
    ));
    assert_eq!(
        out,
        json!([
            [["critical", "bad"]],
            [["warning", "warn"]],
            [["not monitored", "muted"]],
            [
                ["critical", "bad"],
                ["not monitored", "muted"],
                ["cordoned for repair", "info"]
            ],
            [],
            [["cordoned for repair", "info"]],
            [],
            [["warning", "warn"]],
        ])
    );
}

#[test]
fn the_banner_names_each_host_once_by_its_worst_open_alert_newest_first() {
    // Asserts: a host is named for a critical alert of any kind or a warning of a host health kind
    // (a host the job server refuses every job among them), and not for an acknowledged alert, a warning of another kind, or an alert of the fleet; each
    // host once, by its worst alert (a critical one over a newer warning, the newest of its critical
    // ones), its line the first line of that alert's words (the kind's words when it says none);
    // the hosts newest first, a tie by host id.
    // Catches: a host named twice, an acknowledged alert kept on the banner, a warning of a rollout
    // kind on it, a host's newest warning shown in place of its critical fault.
    let alerts = json!([
        alert(
            "CAPACITY_REGRESSED",
            "WARNING",
            "node-1",
            "node-1: memory short",
            "1799999000"
        ),
        alert(
            "HARDWARE_FAULT",
            "CRITICAL",
            "node-1",
            "node-1: older fault",
            "1799990000"
        ),
        alert("HARDWARE_FAULT", "CRITICAL", "node-1", ECC, "1799995000"),
        alert(
            "STORAGE_FAILING",
            "WARNING",
            "node-2",
            "node-2: nvme1n1 media errors\nsecond line",
            "1799996000"
        ),
        alert(
            "PREREQUISITE_FAILED",
            "WARNING",
            "node-3",
            "xcode failed",
            "1800000000"
        ),
        alert(
            "HALT",
            "CRITICAL",
            "node-4",
            "js-agent is halted at 0.1.250 by node-4",
            "1799995000"
        ),
        acknowledged(
            "HARDWARE_FAULT",
            "CRITICAL",
            "node-5",
            "node-5: fault",
            "1800000000"
        ),
        alert(
            "CERT_NEAR_EXPIRY",
            "CRITICAL",
            "",
            "the certificate expires",
            "1800000000"
        ),
        alert("UNEXPECTED_REBOOT", "WARNING", "node-6", "", "1799996000"),
        alert(
            "HOST_REFUSES_JOBS",
            "WARNING",
            "node-7",
            "node-7 has taken no job",
            "1799994000"
        ),
    ]);
    let out = pure(&format!("return health.attentionOf({alerts});"));
    assert_eq!(
        out,
        json!([
            {"hostId": "node-2", "line": "node-2: nvme1n1 media errors", "since": 1799996000.0, "tone": "warn"},
            {"hostId": "node-6", "line": "unexpected reboot", "since": 1799996000.0, "tone": "warn"},
            {"hostId": "node-1", "line": ECC, "since": 1799995000.0, "tone": "bad"},
            {"hostId": "node-4", "line": "js-agent is halted at 0.1.250 by node-4", "since": 1799995000.0, "tone": "bad"},
            {"hostId": "node-7", "line": "node-7 has taken no job", "since": 1799994000.0, "tone": "warn"},
        ])
    );
    let none = pure("return health.attentionOf([]);");
    assert_eq!(none, json!([]));
}

/// A gateway that answers Home's reads with `hosts`, `alerts` (none scripted: Alerts.List fails)
/// and `layout`.
fn home_ui(hosts: &Value, alerts: Option<&Value>, layout: &Value) -> Ui {
    let ui = Ui::start();
    ui.reply(&m("Hosts/List"), json!({ "hosts": hosts }));
    ui.reply(&m("Releases/Status"), json!({}));
    if let Some(alerts) = alerts {
        ui.reply(&m("Alerts/List"), json!({ "alerts": alerts }));
    }
    ui.reply(&m("Layout/Get"), layout.clone());
    ui.reply(&m("Enrollment/ListRecords"), json!({}));
    ui
}

/// The driver's view of the banner: null when there is none, else its class, its heading, each
/// host's line, and where a click on the first host's name goes.
const BANNER: &str = r#"
const banner = nodes(tree).find((n) => n.attrs["name"] === "attention");
if (banner === undefined) {
  return null;
}
const words = (n) => text(n).replace(/\s+/g, " ").trim();
const lines = nodes(banner).filter((n) => n.attrs["name"] === "attention-host").map(words);
await named(banner, "open-attention")[0].on.click();
return { class: banner.attrs["class"], heading: words(banner.children[0]), lines, navigations: seen.navigations };"#;

#[test]
fn home_shows_the_banner_for_a_critical_alert_and_for_warnings_of_host_health() {
    // Asserts: one critical hardware alert gives a red banner "1 host needs attention" with the
    // host's line and since when, its name opening its page; warnings of host health kinds alone
    // give an amber banner that counts two hosts; on a row's and a rack's view it is shown too.
    // Catches: a banner that is not shown on Home, that says "1 hosts", that is red for warnings,
    // or whose link opens another host.
    let hosts = json!([
        live("node-1", json!([])),
        live("node-2", json!([])),
        live("node-3", json!([]))
    ]);
    let critical = json!([alert(
        "HARDWARE_FAULT",
        "CRITICAL",
        "node-1",
        ECC,
        "1799990000"
    )]);
    let mut ui = home_ui(&hosts, Some(&critical), &json!({}));
    let out = ui.run(&page_driver("home", "{}", "[]", BANNER));
    assert_eq!(
        out["out"],
        json!({"class": "attention error", "heading": "1 host needs attention",
               "lines": [format!("node-1 : {ECC} since 2027-01-15 05:13:20 UTC")],
               "navigations": [{"name": "host", "params": {"nodeId": "node-1"}}]})
    );

    let warnings = json!([
        alert(
            "CAPACITY_REGRESSED",
            "WARNING",
            "node-2",
            SHORT,
            "1799995000"
        ),
        alert(
            "BMC_MISSING",
            "WARNING",
            "node-3",
            "node-3: no BMC answers",
            "1799999000"
        ),
    ]);
    let layout = json!({"rows": [{"id": "row-1", "number": 0}],
                        "racks": [{"id": "rack-1", "row": "row-1", "number": 0, "heightU": 42}]});
    for params in ["{}", r#"{ row: "row-1" }"#, r#"{ rack: "rack-1" }"#] {
        let mut ui = home_ui(&hosts, Some(&warnings), &layout);
        let out = ui.run(&page_driver("home", params, "[]", BANNER));
        assert_eq!(
            out["out"],
            json!({"class": "attention warning", "heading": "2 hosts need attention",
                   "lines": ["node-3 : node-3: no BMC answers since 2027-01-15 07:43:20 UTC",
                             format!("node-2 : {SHORT} since 2027-01-15 06:36:40 UTC")],
                   "navigations": [{"name": "host", "params": {"nodeId": "node-3"}}]}),
            "{params}"
        );
    }
}

#[test]
fn home_shows_no_banner_when_every_alert_is_acknowledged_or_the_alerts_are_not_read() {
    // Asserts: with only acknowledged alerts, with only warnings of other kinds, and when
    // Alerts.List fails, Home has no banner (the alerts strip still says what it read).
    // Catches: an acknowledged alert that never leaves the banner, a banner made of nothing.
    let hosts = json!([live("node-1", json!([]))]);
    for alerts in [
        Some(json!([acknowledged(
            "HARDWARE_FAULT",
            "CRITICAL",
            "node-1",
            ECC,
            "1799990000"
        )])),
        Some(json!([alert(
            "PREREQUISITE_FAILED",
            "WARNING",
            "node-1",
            "xcode failed",
            "1799990000"
        )])),
        None,
    ] {
        let mut ui = home_ui(&hosts, alerts.as_ref(), &json!({}));
        let out = ui.run(&page_driver("home", "{}", "[]", BANNER));
        assert_eq!(out["out"], Value::Null, "{alerts:?}");
    }
}

/// The incident's alerts of `host-a` as the coordinator's gateway answers Alerts.List: the
/// fixture the incident replay of hostkeeper-daemon (`tests/incident_replay.rs`) compares with
/// the real coordinator's answer once the incident is raised.
const INCIDENT_ALERTS: &str = include_str!("fixtures/incident_alerts.json");

#[test]
fn home_shows_the_incident_as_one_red_line_of_its_hardware_fault() {
    // Asserts: the alerts of the replayed incident (a critical hardware fault, a capacity
    // warning, an unexpected reboot, and js-agent's unhealthy warning and critical crash loop,
    // all of host-a) give a red banner "1 host needs attention" whose one line is host-a's
    // hardware fault, the first of its critical alerts as listed, since when it was first
    // observed, its name opening host-a's page.
    // Catches: a banner that counts a host once per alert, that names the crash loop (an effect)
    // in place of the fault (its likely cause), or that reads the real answer's fields wrong.
    let alerts: Value = serde_json::from_str(INCIDENT_ALERTS).expect("the fixture is JSON");
    let hosts = json!([live("host-a", json!([]))]);
    let mut ui = home_ui(&hosts, Some(&alerts["alerts"]), &json!({}));
    let out = ui.run(&page_driver("home", "{}", "[]", BANNER));
    assert_eq!(
        out["out"],
        json!({"class": "attention error", "heading": "1 host needs attention",
               "lines": ["host-a : host-a: Uncorrectable ECC error on DIMM D1 since 2026-11-26 03:14:00 UTC"],
               "navigations": [{"name": "host", "params": {"nodeId": "host-a"}}]})
    );
}

/// One rack of 42 U: node-1 alone on a 1 U sled at U 1, and node-2 on the first bay of a 1 U tray
/// of two slots at U 2.
fn rack_layout() -> Value {
    json!({
        "rows": [{"id": "row-1", "number": 0}],
        "racks": [{"id": "rack-1", "row": "row-1", "number": 0, "heightU": 42}],
        "sleds": [
            {"id": "sled-1", "rack": "rack-1", "u": 1, "heightU": 1, "slots": 1, "address": "C0-R0-R0-S0"},
            {"id": "sled-2", "rack": "rack-1", "u": 2, "heightU": 1, "slots": 2, "address": "C0-R0-R0-S1"},
        ],
        "placements": [
            {"subject": {"kind": "LAYOUT_SUBJECT_KIND_HOST", "id": "node-1"},
             "rack": "rack-1", "u": 1, "heightU": 1, "sled": "sled-1", "address": "C0-R0-R0-S0-S0"},
            {"subject": {"kind": "LAYOUT_SUBJECT_KIND_HOST", "id": "node-2"},
             "rack": "rack-1", "u": 2, "heightU": 1, "sled": "sled-2", "address": "C0-R0-R0-S1-S0"},
        ],
    })
}

#[test]
fn home_draws_each_servers_badges_in_the_list_the_racks_table_and_the_elevation() {
    // Asserts: node-1 (a critical fault, cordoned for repair) and node-2 (a capacity warning) carry
    // their badges beside their name in the list and in the rack's table, on node-1's faceplate and
    // node-2's box, and in their tooltips; node-3, with only a failed prerequisite, has none.
    // Catches: badges drawn on one view and not another, on the wrong server, or a tooltip that
    // leaves them out.
    let hosts = json!([
        live("node-1", cordoned()),
        live("node-2", json!([])),
        live("node-3", json!([]))
    ]);
    let alerts = json!([
        alert("HARDWARE_FAULT", "CRITICAL", "node-1", ECC, "1799990000"),
        alert(
            "CAPACITY_REGRESSED",
            "WARNING",
            "node-2",
            SHORT,
            "1799995000"
        ),
        alert(
            "PREREQUISITE_FAILED",
            "WARNING",
            "node-3",
            "xcode failed",
            "1799995000"
        ),
    ]);
    let names = r#"
const firsts = (t) => rows(t).map((row) => row[0]);
const badges = (n) => nodes(n).filter((b) => b.attrs["name"] === "badge").map((b) => [text(b), b.attrs["class"]]);
"#;
    let mut ui = home_ui(&hosts, Some(&alerts), &rack_layout());
    let out = ui.run(&page_driver(
        "home",
        "{ list: true }",
        "[]",
        &format!("{names}return firsts(tree);"),
    ));
    assert_eq!(
        out["out"],
        json!([
            "Server",
            "node-1 critical cordoned for repair",
            "node-2 warning",
            "node-3"
        ])
    );

    let mut ui = home_ui(&hosts, Some(&alerts), &rack_layout());
    let out = ui.run(&page_driver(
        "home",
        r#"{ rack: "rack-1" }"#,
        "[]",
        &format!(
            "{names}return {{ table: firsts(tree), servers: named(tree, \"open-server\").map((n) => ({{ title: n.attrs.title, badges: badges(n) }})) }};"
        ),
    ));
    assert_eq!(
        out["out"]["table"],
        json!([
            "Server",
            "node-1 critical cordoned for repair",
            "node-2 warning"
        ])
    );
    let mut servers = out["out"]["servers"]
        .as_array()
        .expect("the servers in the rack")
        .clone();
    servers.sort_by_key(|one| one["title"].as_str().unwrap_or_default().to_owned());
    assert_eq!(
        servers,
        [
            json!({"title": "node-1 | failed | critical | cordoned for repair | C0-R0-R0-S0-S0",
                   "badges": [["critical", "badge bad"], ["cordoned for repair", "badge info"]]}),
            json!({"title": "node-2 | failed | warning | C0-R0-R0-S1-S0",
                   "badges": [["warning", "badge warn"]]}),
        ]
    );
}
