//! The alerts of a host's hardware event log and capacity reports as reasons a host is not
//! healthy (`ui/health.js`): one reason per finding with the tone of its severity. Shares the
//! fixtures of `host_health.rs`.

use super::{alert, live, pure};
use serde_json::{Value, json};

/// An alert of `kind` and `severity` that names `host` with `finding`, `acknowledged` or not.
fn found(kind: &str, severity: &str, host: &str, finding: &str, acknowledged: bool) -> Value {
    let message = format!("{host}: {finding}");
    let mut out = alert(kind, severity, host, "", &message, "1799990000");
    out["finding"] = json!(finding);
    out["acknowledged"] = json!(acknowledged);
    out
}

#[test]
fn the_hardware_and_capacity_kinds_are_reasons_one_per_finding_with_their_severitys_tone() {
    // Asserts: for a live host, an alert of each of hardware_fault, capacity_regressed,
    // storage_failing, unexpected_reboot, host_not_monitored and bmc_missing is one reason (kind
    // alert, the group of the kind's words, the coordinator's message) with the tone of its
    // severity (critical is bad, warning is warn); two findings of one kind are two reasons with
    // two keys; an acknowledged alert is still a reason; a critical silent_host is a bad one; an
    // alert of another host, and service_unhealthy, give none.
    // Catches: a new kind missing from the health kinds, two DIMMs' faults collapsed into one
    // reason, an acknowledged alert that drops out of the host's reasons, a critical alert shown
    // as a warning.
    const HOST: &str = "node-09";
    let rows = [
        (
            "HARDWARE_FAULT",
            "CRITICAL",
            HOST,
            "memory_uncorrectable/DIMM D1",
            false,
        ),
        (
            "HARDWARE_FAULT",
            "WARNING",
            HOST,
            "memory_uncorrectable/DIMM D2",
            true,
        ),
        (
            "CAPACITY_REGRESSED",
            "WARNING",
            HOST,
            "capacity_short/memory",
            false,
        ),
        (
            "STORAGE_FAILING",
            "CRITICAL",
            HOST,
            "smart_failing/sda",
            false,
        ),
        (
            "UNEXPECTED_REBOOT",
            "WARNING",
            HOST,
            "unexpected_reboot/boot-1",
            false,
        ),
        (
            "HOST_NOT_MONITORED",
            "WARNING",
            HOST,
            "not_monitored/rasdaemon",
            false,
        ),
        ("BMC_MISSING", "WARNING", HOST, "bmc_missing/bmc", false),
        (
            "HARDWARE_FAULT",
            "CRITICAL",
            "node-10",
            "memory_uncorrectable/DIMM D1",
            false,
        ),
        ("SERVICE_UNHEALTHY", "WARNING", HOST, "unhealthy/kbf", false),
    ];
    let mut alerts: Vec<Value> = rows
        .iter()
        .map(|(kind, severity, host, finding, acknowledged)| {
            found(kind, severity, host, finding, *acknowledged)
        })
        .collect();
    alerts.push(alert(
        "SILENT_HOST",
        "CRITICAL",
        HOST,
        "",
        "node-09 has not heartbeated",
        "1",
    ));
    let shape = "({ kind, key, group, said, tone }) => [kind, key, group, said, tone]";
    let out = pure(&format!(
        "return health.reasonsOf({}, {}).map({shape});",
        live(HOST, json!([])),
        Value::Array(alerts)
    ));
    let reason = |kind: &str, finding: &str, group: &str, tone: &str| {
        json!([
            "alert",
            format!("alert:{kind}::{finding}"),
            group,
            format!("{HOST}: {finding}"),
            tone
        ])
    };
    assert_eq!(
        out,
        json!([
            reason(
                "hardware fault",
                "memory_uncorrectable/DIMM D1",
                "hardware fault",
                "bad"
            ),
            reason(
                "hardware fault",
                "memory_uncorrectable/DIMM D2",
                "hardware fault",
                "warn"
            ),
            reason(
                "capacity regressed",
                "capacity_short/memory",
                "capacity regressed",
                "warn"
            ),
            reason(
                "storage failing",
                "smart_failing/sda",
                "storage failing",
                "bad"
            ),
            reason(
                "unexpected reboot",
                "unexpected_reboot/boot-1",
                "unexpected reboot",
                "warn"
            ),
            reason(
                "host not monitored",
                "not_monitored/rasdaemon",
                "host not monitored",
                "warn"
            ),
            reason("bmc missing", "bmc_missing/bmc", "bmc missing", "warn"),
            [
                "alert",
                "alert:silent host:",
                "silent host",
                "node-09 has not heartbeated",
                "bad"
            ],
        ])
    );
}

#[test]
fn a_host_the_job_server_refuses_is_a_warning_reason_of_that_host_alone() {
    // Asserts: for a live host, a host_refuses_jobs alert that names it is one reason (kind alert,
    // the group "host refuses jobs", the coordinator's message whole, tone warn), and the same
    // alert of another host gives it none.
    // Catches: the kind missing from the health kinds, so a host that takes no job looks healthy,
    // and an alert of one host shown as a reason of another.
    let message = "mac-1 has taken no job for 15 minutes while jobs wait that it could run: the job \
                   server refuses it because the mount provider tierstore is down on the host \
                   (provider-down, 840 refusals in that time). It ends at the host's next placement";
    let alerts = json!([
        alert(
            "HOST_REFUSES_JOBS",
            "WARNING",
            "mac-1",
            "",
            message,
            "1799990000"
        ),
        alert(
            "HOST_REFUSES_JOBS",
            "WARNING",
            "mac-2",
            "",
            "mac-2 has taken no job",
            "1"
        ),
    ]);
    let shape = "({ kind, key, group, said, tone }) => [kind, key, group, said, tone]";
    let out = pure(&format!(
        "return health.reasonsOf({}, {alerts}).map({shape});",
        live("mac-1", json!([])),
    ));
    let reason = json!([
        "alert",
        "alert:host refuses jobs:",
        "host refuses jobs",
        message,
        "warn"
    ]);
    assert_eq!(out, json!([reason]));
}
