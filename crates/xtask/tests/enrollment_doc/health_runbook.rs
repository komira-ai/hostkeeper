//! `docs/operations/host-health.md`, the operations page of host health, against the command table
//! `hk` is generated from, the protos' descriptors, the shared list of the sources a host is
//! expected to have, and the template of a group's config package
//! (`packaging/config-template/hostkeeper-config.nfpm.yaml`).
//!
//! - Every command line parses, and the page calls each method of the table's `alerts` service,
//!   `hk hardware log` and `hk maintenance put-back`: a renamed or added verb of `Alerts` fails
//!   here.
//! - The first column of its alerts table (`## Alerts`) is exactly the kinds of host health
//!   ([`HEALTH_KINDS`]), in that order, each a value of `AlertKind`; its expected sources
//!   (`### Expected sources`) exactly `EXPECTED_LINUX_SOURCES` then `EXPECTED_MAC_SOURCES` of
//!   `hostkeeper_proto::health`, in their order (the coordinator's `host_not_monitored` reads
//!   that list, and a test of the daemon holds it to the names its sources report); its refusals
//!   (`## Refusals`) exactly the values of `AlertsRefusal`. A token written after "refused" is a
//!   refusal of `Alerts` or of `Maintenance`, and one written after "alert" a value of
//!   `AlertKind`.
//! - The template adds exactly the two tools to `depends` and the journal's directory with
//!   systemd's owner, group and mode, and the page shows the template's lines (all but its
//!   comments) whole in a `yaml` block, so the two cannot drift apart.
//!
//! The checks are pure functions of the text, tested on edits of the real files.

use std::collections::BTreeSet;

use hostkeeper_proto::ctl::COMMANDS;
use hostkeeper_proto::health::{EXPECTED_LINUX_SOURCES, EXPECTED_MAC_SOURCES};

use super::maintenance_runbook::{alert_mention_problems, listed_problems, names_problems};
use super::{command_problems_for, mention_problems, repo_root, tokens_of};

/// The page, from the repository root.
const PAGE: &str = "docs/operations/host-health.md";

/// The template, from the repository root.
const TEMPLATE: &str = "packaging/config-template/hostkeeper-config.nfpm.yaml";

/// The table of the alerts.
const ALERTS: &str = "## Alerts";

/// The table of the expected sources.
const SOURCES: &str = "### Expected sources";

/// The table of the refusals of `Alerts`.
const REFUSALS: &str = "## Refusals";

/// The kinds of host health the alerts table lists, in the order `Alerts.List` answers them: the
/// kinds the coordinator derives from a host's hardware event log and last health and from what its
/// heartbeats say of its services, then `silent_host`, which host health made critical.
const HEALTH_KINDS: &[&str] = &[
    "hardware_fault",
    "capacity_regressed",
    "storage_failing",
    "unexpected_reboot",
    "service_unhealthy",
    "service_crash_loop",
    "host_not_monitored",
    "bmc_missing",
    "silent_host",
];

/// The calls the page must make that are not of `alerts`.
const OTHER_CALLS: [&str; 2] = ["hardware log", "maintenance put-back"];

/// The packages the template's `depends` holds, in order.
const TOOLS: [&str; 2] = ["smartmontools", "rasdaemon"];

/// The journal's directory as the template's `contents` holds it.
const JOURNAL_DIR: &str = "  - dst: /var/log/journal
    type: dir
    file_info:
      mode: 02755
      owner: root
      group: systemd-journal";

/// The methods of the command table's `alerts` service, as `alerts <method>`.
fn alerts_methods() -> Vec<String> {
    COMMANDS
        .iter()
        .filter(|c| c.service_command == "alerts")
        .map(|c| format!("alerts {}", c.method_command))
        .collect()
}

/// The lines of the template that are not comments, joined: what a package's nfpm.yaml adds.
fn template_lines(template: &str) -> String {
    template
        .lines()
        .filter(|line| !line.starts_with('#'))
        .collect::<Vec<_>>()
        .join("\n")
        .trim()
        .to_owned()
}

/// The text of each ```` ```yaml ```` block of `doc`.
fn yaml_blocks(doc: &str) -> Vec<String> {
    let mut blocks = Vec::new();
    let mut open: Option<Vec<&str>> = None;
    for line in doc.lines() {
        let fence = line.trim_end();
        match open.take() {
            Some(lines) if fence == "```" => blocks.push(lines.join("\n")),
            Some(mut lines) => {
                lines.push(line);
                open = Some(lines);
            }
            None if fence == "```yaml" => open = Some(Vec::new()),
            None => {}
        }
    }
    blocks
}

/// The entries of the template's `depends`, in order.
fn depends(template: &str) -> Vec<String> {
    template
        .lines()
        .skip_while(|line| *line != "depends:")
        .skip(1)
        .map_while(|line| line.strip_prefix("  - "))
        .map(str::to_owned)
        .collect()
}

/// Every problem of the template, and of the page's copy of it.
fn template_problems(doc: &str, template: &str) -> Vec<String> {
    let mut problems = Vec::new();
    let found = depends(template);
    if found != TOOLS {
        problems.push(format!(
            "the template's depends are {found:?}, not {TOOLS:?}"
        ));
    }
    let lines = template_lines(template);
    if !lines.contains(JOURNAL_DIR) {
        problems.push(
            "the template does not own /var/log/journal as root:systemd-journal, mode 02755"
                .to_owned(),
        );
    }
    if !yaml_blocks(doc).iter().any(|block| block.trim() == lines) {
        problems.push(format!("no yaml block of {PAGE} is the template's lines"));
    }
    problems
}

/// Every problem of the page, against the template `template`.
fn problems(doc: &str, template: &str) -> Vec<String> {
    let mut calls = alerts_methods();
    calls.extend(OTHER_CALLS.iter().map(|call| (*call).to_owned()));
    let required: Vec<&str> = calls.iter().map(String::as_str).collect();
    let mut problems = command_problems_for(doc, &required);
    let kinds = tokens_of("hostkeeper.operator.v1.AlertKind", "ALERT_KIND_");
    let health: Vec<&str> = HEALTH_KINDS
        .iter()
        .copied()
        .filter(|kind| kinds.contains(*kind))
        .collect();
    problems.extend(listed_problems(
        doc,
        ALERTS,
        "alert of host health",
        &health,
    ));
    problems.extend(alert_mention_problems(doc, &kinds));
    let sources: Vec<&str> = EXPECTED_LINUX_SOURCES
        .iter()
        .chain(EXPECTED_MAC_SOURCES.iter())
        .copied()
        .collect();
    problems.extend(listed_problems(doc, SOURCES, "expected source", &sources));
    let refusals = tokens_of("hostkeeper.operator.v1.AlertsRefusal", "ALERTS_REFUSAL_");
    problems.extend(names_problems(doc, REFUSALS, "refusal", &refusals));
    let maintenance = tokens_of(
        "hostkeeper.operator.v1.MaintenanceRefusal",
        "MAINTENANCE_REFUSAL_",
    );
    problems.extend(mention_problems(
        doc,
        &refusals
            .union(&maintenance)
            .cloned()
            .collect::<BTreeSet<_>>(),
    ));
    problems.extend(template_problems(doc, template));
    problems
}

/// The file `path` of the repository.
fn read(path: &str) -> String {
    std::fs::read_to_string(repo_root().join(path)).unwrap_or_else(|e| panic!("{path}: {e}"))
}

/// Catches a page that names an `hk` verb the command table lacks or leaves a verb of `alerts`
/// uncalled, an alerts table that drops, adds or reorders a kind of host health, an expected
/// source the coordinator does not expect (or one it expects left out), a refusal `Alerts` does
/// not have, and a template that no longer installs the tools or that the page no longer shows as
/// it is.
#[test]
fn the_host_health_page_matches_the_code_and_the_template() {
    assert_eq!(problems(&read(PAGE), &read(TEMPLATE)), Vec::<String>::new());
    assert_eq!(
        alerts_methods(),
        ["alerts list", "alerts acknowledge", "alerts rebaseline"],
        "the alerts service's methods, each of which the page calls"
    );
    let kinds = tokens_of("hostkeeper.operator.v1.AlertKind", "ALERT_KIND_");
    for kind in HEALTH_KINDS {
        assert!(kinds.contains(*kind), "{kind} is no AlertKind");
    }
}

/// The check of [`the_host_health_page_matches_the_code_and_the_template`] refuses each defect,
/// with its reason.
#[test]
fn the_host_health_check_refuses_each_defect() {
    let (doc, template) = (read(PAGE), read(TEMPLATE));
    let edit = |from: &str, to: &str| {
        assert!(doc.contains(from), "{from}");
        problems(&doc.replacen(from, to, 1), &template)
    };
    let edit_template = |from: &str, to: &str| {
        assert!(template.contains(from), "{from}");
        problems(&doc, &template.replacen(from, to, 1))
    };
    // A verb of `alerts` no line calls: the rebaseline's line names a verb hk does not have.
    let found = edit(
        "    alerts rebaseline --host-id",
        "    alerts rebase --host-id",
    );
    assert_eq!(found.len(), 2, "{found:?}");
    assert!(
        found[0]
            .ends_with("the service alerts has no method rebase; 'hk alerts --help' lists them"),
        "{found:?}"
    );
    assert_eq!(found[1], "no command line calls `hk alerts rebaseline`");
    // The put back left uncalled.
    let found = edit(
        "    maintenance put-back --run-id",
        "    maintenance get --run-id",
    );
    assert_eq!(found.len(), 2, "{found:?}");
    assert_eq!(found[1], "no command line calls `hk maintenance put-back`");
    // A kind of host health dropped from the alerts table, and one that is none.
    assert_eq!(
        edit("| `host_not_monitored` | warning |", "| warning |"),
        ["the code's `host_not_monitored` is missing under `## Alerts`"]
    );
    assert_eq!(
        edit("| `bmc_missing` | warning |", "| `bmc_absent` | warning |"),
        [
            "`bmc_absent` under `## Alerts` is no alert of host health of the code",
            "the code's `bmc_missing` is missing under `## Alerts`",
        ]
    );
    // Two kinds out of the order: the first two rows of the alerts table, which stand next to
    // each other on the page whatever kinds are added after them, swapped.
    let rows: Vec<&str> = doc
        .lines()
        .skip_while(|line| *line != ALERTS)
        .skip(1)
        .take_while(|line| !line.starts_with('#'))
        .filter(|line| line.starts_with("| `"))
        .take(2)
        .collect();
    let [first, second] = rows[..] else {
        panic!("the alerts table has two rows: {rows:?}")
    };
    let kind = |row: &str| row.split('`').nth(1).unwrap_or_default().to_owned();
    let (first_kind, second_kind) = (kind(first), kind(second));
    assert_eq!(
        [first_kind.as_str(), second_kind.as_str()],
        HEALTH_KINDS[..2],
        "the table's first two rows are the first two kinds"
    );
    assert_eq!(
        edit(&format!("{first}\n{second}"), &format!("{second}\n{first}")),
        [format!(
            "`{second_kind}` under `## Alerts` stands where the code lists `{first_kind}`: keep the code's order"
        )]
    );
    // An expected source the list does not have, and the one it replaced.
    assert_eq!(
        edit("| `journal` | Linux |", "| `kmsg` | Linux |"),
        [
            "`kmsg` under `### Expected sources` is no expected source of the code",
            "the code's `journal` is missing under `### Expected sources`",
        ]
    );
    // A source the daemon reads and the coordinator does not expect, added.
    assert_eq!(
        edit(
            "| `sel` | Linux |",
            "| `hwmon` | Linux | x | y |\n| `sel` | Linux |"
        ),
        ["`hwmon` under `### Expected sources` is no expected source of the code"]
    );
    // A refusal `Alerts` does not have, a token written as a refusal or an alert that is none.
    assert_eq!(
        edit("| `unknown_alert` |", "| `no_such_alert` |"),
        [
            "`no_such_alert` under `## Refusals` is no refusal of the code",
            "the code's `unknown_alert` is missing under `## Refusals`",
        ]
    );
    assert_eq!(
        edit("refused `notes_required`", "refused `notes_missing`"),
        ["`notes_missing` is written as a refusal and is none"]
    );
    assert_eq!(
        problems(
            &format!("{doc}\nThe alert `disk_broken` is none.\n"),
            &template
        ),
        ["`disk_broken` is written as an alert and is none"]
    );
    // The template without a tool, with one more, and without the journal's directory or its mode.
    let found = edit_template("  - rasdaemon\n", "");
    assert_eq!(
        found,
        [
            "the template's depends are [\"smartmontools\"], not [\"smartmontools\", \"rasdaemon\"]",
            "no yaml block of docs/operations/host-health.md is the template's lines",
        ]
    );
    let found = edit_template("      mode: 02755\n", "      mode: 0755\n");
    assert_eq!(
        found,
        [
            "the template does not own /var/log/journal as root:systemd-journal, mode 02755",
            "no yaml block of docs/operations/host-health.md is the template's lines",
        ]
    );
    // The page's copy drifted from the template, and a comment of the template, which the page
    // need not show.
    assert_eq!(
        edit(
            "  - smartmontools\n  - rasdaemon\ncontents:",
            "  - smartmontools\n  - rasdaemon\n  - ipmitool\ncontents:"
        ),
        ["no yaml block of docs/operations/host-health.md is the template's lines"]
    );
    assert_eq!(
        problems(&doc, &format!("# one more comment\n{template}")),
        Vec::<String>::new()
    );
    // A table whose section is gone.
    assert_eq!(
        edit("### Expected sources\n", "### Sources\n"),
        ["no section `### Expected sources`"]
    );
}

/// The template's `depends` are read up to the first line that is no entry of it, and a template
/// with no `depends` has none.
#[test]
fn the_templates_depends_end_at_the_first_line_that_is_no_entry() {
    assert_eq!(
        depends("name: x\ndepends:\n  - a\n  - b\ncontents:\n  - dst: /c\n"),
        ["a", "b"]
    );
    assert_eq!(depends("name: x\n"), Vec::<String>::new());
    assert_eq!(
        yaml_blocks("```yaml\na: 1\n```\ntext\n```\nb\n```\n```yaml\nc: 2\n"),
        ["a: 1"]
    );
}
