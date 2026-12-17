// Health: why a host is not healthy, in plain words. Each reason is one condition the coordinator
// holds of the host, with the time it began when one is known and the one action that fixes it:
// `clear-halt` (Releases.ClearHalt of the service), `retry` (Hosts.Retry of the host and the
// service), or none. The Host page shows each reason with its button, a server's row on Home its
// reasons in short, and Home's fleet view the degraded hosts with their reasons grouped.
//
// A reason is `{kind, key, group, title, said, since, sinceIs, tone, service, fix, taint}`: `kind`
// one of `halt`, `failed`, `unhealthy`, `prerequisite` and `alert`; `group` its short words, which a
// row shows and the fleet view groups by; `title` its sentence; `said` what the coordinator or the
// host said of it (null for nothing); `since` unix seconds (absent or 0 for not known) and
// `sinceIs` whose clock that is; `tone` `bad` or `warn`; `service` the service it concerns, or null;
// `fix` the action; `taint` null, or `{said, log}` for a taint.
//
// The reasons come from two places, so that what one says is never lost to the other:
// - every alert of Alerts.List of a kind that says the host is not healthy (a halt, a duplicate
//   identity, a failed canary, a silent host, a trusted root, a failed prerequisite, a hardware
//   fault, a capacity regressed, a failing storage, an unexpected reboot, a source not monitored, a
//   missing BMC) that names the host (`hostId`), and
// - the host's own services as Hosts.Get or Hosts.List answers them: a halt the host holds or
//   reported, a failed last update, a service that reports itself unhealthy.
// An alert that is acknowledged is still derived, so it stays a reason; two findings of one kind
// (two DIMMs, two disks) are two reasons, told apart by the alert's `finding`.
// A halt alert and the failed halt report of the same host and service are one reason. A failed
// update whose reason is `tainted` (the halt a js-agent's update hook reports for a tainted agent)
// carries the taint's facts as hostkeeper holds them: what the agent said and its log lines.
// Besides the reasons: a host's badges (`badgesOf`: critical, warning, not monitored, cordoned for
// repair), which Home's views draw beside its name, and the hosts Home's banner names
// (`attentionOf`: a critical alert, or a warning of a host health kind, not acknowledged).
// Everything here is a pure function of the replies it is given; no call is made here.

import { enumLabel, list } from "./view.js";

// The halt reason a js-agent's update hook reports when the agent is tainted.
export const TAINTED = "tainted";

// The gate reasons of a host that holds a halt of the service of its own.
const HALTED_HERE = ["GATE_REASON_HALTED_HERE", "GATE_REASON_STALE_HALT_HERE"];

// A text the API answered, or null when it is absent or empty.
function given(text) {
  return typeof text === "string" && text !== "" ? text : null;
}

// The words of an alert's kind, as a reason's title and group name it (`ALERT_KIND_SILENT_HOST`
// reads `silent host`).
function kindWords(kind) {
  return enumLabel(kind, "ALERT_KIND_").replaceAll("_", " ");
}

// The taint facts of a failed update whose reason is `tainted`, or null for any other. The hook
// reports the taint in its detail and log lines; hostkeeper is told no check and no run id.
function taintOf(last) {
  if (!last || last.reason !== TAINTED) {
    return null;
  }
  return { said: given(last.detail), log: list(last, "logTail") };
}

// Whether `last` is a failed update.
function failed(last) {
  return Boolean(last) && last.outcome === "OUTCOME_FAILED";
}

// The halt report of a service's view: its last update when that failed in the halt phase, else
// null. Only this report says the halt's check, detail, start and taint; another failed update
// says nothing of the halt.
function haltReport(view) {
  return view !== undefined && failed(view.lastUpdate) && view.lastUpdate.phase === "FAILURE_PHASE_HALT"
    ? view.lastUpdate : null;
}

// The kinds of alert that say a host is not healthy. The others that name a host are an
// operator's state or wait for an operator (a hold on a bad version, an exclusion with abandon, an
// enrollment or a renewal waiting for approval): the alerts strip shows them, and they are no
// reason here. A kind this page does not know is no reason either. The kinds the coordinator
// derives from a host's hardware event log, capacity reports and source states (a hardware fault,
// a capacity regressed, a failing storage, an unexpected reboot, a source of hardware events not
// monitored, a missing BMC) are reasons, and so is a host the job server refuses every job that
// waits for it; the kinds of a service that is unhealthy are not yet.
const HEALTH_ALERTS = [
  "ALERT_KIND_HALT", "ALERT_KIND_DUPLICATE", "ALERT_KIND_FAILED_CANARY", "ALERT_KIND_SILENT_HOST",
  "ALERT_KIND_HOST_REFUSES_JOBS",
  "ALERT_KIND_TRUSTED_ROOT", "ALERT_KIND_PREREQUISITE_FAILED", "ALERT_KIND_HARDWARE_FAULT",
  "ALERT_KIND_CAPACITY_REGRESSED", "ALERT_KIND_STORAGE_FAILING", "ALERT_KIND_UNEXPECTED_REBOOT",
  "ALERT_KIND_HOST_NOT_MONITORED",
  "ALERT_KIND_BMC_MISSING",
];

// A halt of `service` that stands for the host. `alert` is the halt alert that names the host, or
// null when none does (the host holds the halt of its own, or the halt it reported is the
// service's while the alert names another host); `view` the host's view of the service, if any.
function haltReason(service, view, alert) {
  const last = haltReport(view);
  const check = last === null ? null : given(last.reason);
  const here = view !== undefined && HALTED_HERE.includes(view.gateReason);
  return {
    kind: "halt",
    key: `halt:${service}`,
    group: check === null ? `${service} halted` : `${service} halted: ${check}`,
    title: here && alert === null
      ? `${service} is halted on this host: the host holds a halt of its own`
      : `${service} is halted${check === null ? "" : ` by the check ${check}`}`,
    said: alert === null ? (last === null ? null : given(last.detail)) : given(alert.message),
    since: alert === null ? (last === null ? null : last.startedUnix) : alert.firstObservedUnix,
    sinceIs: alert === null ? "started on the host" : "first seen by the coordinator",
    tone: "bad",
    service,
    fix: "clear-halt",
    taint: taintOf(last),
  };
}

// A failed update of the service `view` names that no halt stands for: Retry orders it again.
function failedReason(view) {
  const last = view.lastUpdate;
  const reason = given(last.reason);
  const target = given(last["target"]);
  return {
    kind: "failed",
    key: `failed:${view.service}`,
    group: `${view.service} update failed: ${reason || "no reason given"}`,
    title: `The update of ${view.service}${target === null ? "" : ` to ${target}`} failed`
      + (reason === null ? "" : `: ${reason}`),
    said: given(last.detail),
    since: last.startedUnix,
    sinceIs: "started on the host",
    tone: "bad",
    service: view.service,
    fix: "retry",
    taint: taintOf(last),
  };
}

// A service the host reports unhealthy. Its last heartbeat says so; it says no time.
function unhealthyReason(view) {
  return {
    kind: "unhealthy",
    key: `unhealthy:${view.service}`,
    group: `${view.service} unhealthy`,
    title: `${view.service} reports itself unhealthy`,
    said: null,
    since: null,
    sinceIs: null,
    tone: "bad",
    service: view.service,
    fix: null,
    taint: null,
  };
}

// An alert that names the host and is no halt: its words are the coordinator's. Its key holds the
// alert's finding when it has one, so two findings of one kind are two reasons.
function alertReason(alert) {
  const service = given(alert.service);
  const finding = given(alert.finding);
  const kind = kindWords(alert.kind);
  const prerequisite = alert.kind === "ALERT_KIND_PREREQUISITE_FAILED";
  return {
    kind: prerequisite ? "prerequisite" : "alert",
    key: `alert:${kind}:${service || ""}${finding === null ? "" : `:${finding}`}`,
    group: prerequisite ? "host prerequisite failed" : (service === null ? kind : `${kind}: ${service}`),
    title: prerequisite ? "A host prerequisite failed" : (service === null ? kind : `${kind} (${service})`),
    said: given(alert.message),
    since: alert.firstObservedUnix,
    sinceIs: "first seen by the coordinator",
    tone: alert.severity === "ALERT_SEVERITY_CRITICAL" ? "bad" : "warn",
    service,
    fix: null,
    taint: null,
  };
}

// Every reason `host` (a `Host` of Hosts.Get or Hosts.List) is not healthy, given the alerts of
// Alerts.List (`alerts`, a list; empty when they could not be read): first the alerts of a health
// kind (HEALTH_ALERTS) that name the host, in the coordinator's order, then the reasons of its services, by the host's order of
// them. For each service, at most one of: a halt (a halt alert naming the host, a halt the host
// holds of its own, or a failed report of the halt phase while the service is halted), else a
// failed update unless a failed canary alert names the host and the service; and, apart,
// unhealthy when it says so.
export function reasonsOf(host, alerts) {
  const id = given(host.nodeId);
  const views = new Map(list(host, "services").map((view) => [view.service, view]));
  const out = [];
  const halted = new Set();
  const canaries = new Set();
  for (const alert of id === null ? [] : alerts) {
    if (alert.hostId !== id || !HEALTH_ALERTS.includes(alert.kind)) {
      continue;
    }
    if (alert.kind === "ALERT_KIND_FAILED_CANARY") {
      canaries.add(alert.service);
    }
    if (alert.kind === "ALERT_KIND_HALT" && given(alert.service) !== null) {
      halted.add(alert.service);
      out.push(haltReason(alert.service, views.get(alert.service), alert));
    } else {
      out.push(alertReason(alert));
    }
  }
  for (const view of views.values()) {
    const last = view.lastUpdate;
    const haltStands = HALTED_HERE.includes(view.gateReason)
      || (view.gateReason === "GATE_REASON_HALTED" && haltReport(view) !== null);
    if (halted.has(view.service) || (canaries.has(view.service) && !haltStands)) {
      // The halt alert above is this service's reason, or the failed canary alert is: the
      // version it failed is marked bad, so no Retry orders it again.
    } else if (haltStands) {
      out.push(haltReason(view.service, view, null));
    } else if (failed(last)) {
      out.push(failedReason(view));
    }
    // A host that is not live has `HEALTH_SILENT` in every view, never its last report: its
    // reason is the silent-host alert, not a service it last said was unhealthy.
    if (view.health === "HEALTH_UNHEALTHY") {
      out.push(unhealthyReason(view));
    }
  }
  return out;
}

// Whether a host is degraded: live (heard from, and within the last 45 seconds) and with a reason.
// A host that is not live is `offline` or `pending` whatever its reasons; its page still shows them
// (its alerts, a halt or a failed update; its services say `HEALTH_SILENT`, which is no reason).
export function isDegraded(host, reasons) {
  const heard = host.lastHeartbeatUnix !== undefined && Number(host.lastHeartbeatUnix) !== 0;
  return heard && host.live === true && reasons.length > 0;
}

// The degraded hosts of a fleet (`hosts` of Hosts.List, `alerts` of Alerts.List): `{degraded,
// groups}`, `degraded` the node ids of the live hosts with a reason, by the hosts' order, and
// `groups` their reasons, each `{label, hosts}` with the node ids of the hosts that have it, most
// hosts first, then by label. A host with two reasons is in two groups and counted once.
export function fleetHealth(hosts, alerts) {
  const degraded = [];
  const groups = new Map();
  for (const host of hosts) {
    const reasons = reasonsOf(host, alerts);
    if (!isDegraded(host, reasons)) {
      continue;
    }
    degraded.push(host.nodeId);
    for (const label of new Set(reasons.map(({ group }) => group))) {
      if (!groups.has(label)) {
        groups.set(label, []);
      }
      groups.get(label).push(host.nodeId);
    }
  }
  const sorted = Array.from(groups, ([label, ids]) => ({ label, hosts: ids }))
    .sort((a, b) => b.hosts.length - a.hosts.length || a.label.localeCompare(b.label));
  return { degraded, groups: sorted };
}

// The kinds of alert the coordinator derives from a host's hardware event log and capacity
// reports (docs/design/host-health-alerts.md section 5.1): the Host page's Hardware tab lists them
// with their records and acknowledges them by their finding.
export const HARDWARE_KINDS = [
  "ALERT_KIND_HARDWARE_FAULT", "ALERT_KIND_CAPACITY_REGRESSED", "ALERT_KIND_STORAGE_FAILING",
  "ALERT_KIND_UNEXPECTED_REBOOT", "ALERT_KIND_BMC_MISSING",
];

// The kind of alert that says a source of a host's hardware could not be read.
const NOT_MONITORED = "ALERT_KIND_HOST_NOT_MONITORED";

// The kinds the host health design adds: the hardware kinds, a service unhealthy or crash looping,
// a host not monitored, and a host the job server refuses every job. A warning of one of them is on
// Home's banner, and they give a host its badge.
const HOST_HEALTH_KINDS = [
  ...HARDWARE_KINDS, "ALERT_KIND_SERVICE_UNHEALTHY", "ALERT_KIND_SERVICE_CRASH_LOOP", NOT_MONITORED,
  "ALERT_KIND_HOST_REFUSES_JOBS",
];

const CRITICAL = "ALERT_SEVERITY_CRITICAL";
const WARNING = "ALERT_SEVERITY_WARNING";

// The gate reason of every package of a host cordoned for repair: from the order of its repair
// turn (`staging`, `refused`) until an operator puts it back.
export const CORDONED_FOR_REPAIR = "GATE_REASON_CORDONED_FOR_REPAIR";

// Whether `host` (of Hosts.Get or Hosts.List) is cordoned for repair: a service of it is gated so.
export function isCordoned(host) {
  return list(host, "services").some((view) => view.gateReason === CORDONED_FOR_REPAIR);
}

// The badges of `host`, given the alerts of Alerts.List: each `[word, tone]`, in this order and at
// most one of each: `critical` (`bad`) or else `warning` (`warn`) for the worst alert of a host
// health kind that names it (an acknowledged one too: it is still open), `not monitored` (`muted`)
// for a source that could not be read, and `cordoned for repair` (`info`). None for a healthy host.
export function badgesOf(host, alerts) {
  const id = given(host.nodeId);
  const mine = id === null ? [] : alerts.filter((alert) => alert.hostId === id && HOST_HEALTH_KINDS.includes(alert.kind));
  const judged = mine.filter((alert) => alert.kind !== NOT_MONITORED);
  const out = [];
  if (judged.some((alert) => alert.severity === CRITICAL)) {
    out.push(["critical", "bad"]);
  } else if (judged.some((alert) => alert.severity === WARNING)) {
    out.push(["warning", "warn"]);
  }
  if (mine.some((alert) => alert.kind === NOT_MONITORED)) {
    out.push(["not monitored", "muted"]);
  }
  if (isCordoned(host)) {
    out.push(["cordoned for repair", "info"]);
  }
  return out;
}

// The first line of an alert's words, or its kind's words when it says none.
function firstLine(alert) {
  const said = given(alert.message);
  return said === null ? kindWords(alert.kind) : said.split("\n")[0];
}

// Whether an alert puts its host on Home's banner: it names a host, is not acknowledged, and is
// critical (of any kind) or a warning of a host health kind.
function needsAttention(alert) {
  return given(alert.hostId) !== null && alert.acknowledged !== true
    && (alert.severity === CRITICAL || (alert.severity === WARNING && HOST_HEALTH_KINDS.includes(alert.kind)));
}

// The hosts Home's banner names, from the alerts of Alerts.List: each `{hostId, line, since,
// tone}`, one per host, for its worst alert that needs attention (critical before warning, then
// the newest by when the coordinator first saw it): `line` that alert's first line, `since` when
// it was first seen (unix seconds, 0 for not said) and `tone` `bad` or `warn`. Newest first, then
// by host id.
export function attentionOf(alerts) {
  const worst = new Map();
  const rank = (alert) => [alert.severity === CRITICAL ? 1 : 0, Number(alert.firstObservedUnix || 0)];
  const before = (a, b) => {
    const [x, y] = [rank(a), rank(b)];
    return x[0] !== y[0] ? x[0] > y[0] : x[1] > y[1];
  };
  for (const alert of alerts.filter(needsAttention)) {
    const held = worst.get(alert.hostId);
    if (held === undefined || before(alert, held)) {
      worst.set(alert.hostId, alert);
    }
  }
  return Array.from(worst.values())
    .map((alert) => ({
      hostId: alert.hostId,
      line: firstLine(alert),
      since: Number(alert.firstObservedUnix || 0),
      tone: alert.severity === CRITICAL ? "bad" : "warn",
    }))
    .sort((a, b) => b.since - a.since || a.hostId.localeCompare(b.hostId));
}
