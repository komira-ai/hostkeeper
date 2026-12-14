// Hardware: the Host page's Hardware tab (docs/design/host-health-alerts.md section 7). It shows
// whether the host's daemon reports its hardware (it announces `host-health-v1`), the repair cordon
// (the host's repair run, the step of its turn and, once the turn is halted, Put back), the host's
// open hardware alerts (`HARDWARE_KINDS` of `health.js`, from the Alerts.List the page read) each
// with the records of its log it is derived from and Acknowledge, Re-baseline, and the host's
// hardware event log, newest first, filtered by component and severity, each record with its
// normalized message and, unfolded, the line its source printed.
//
// Acknowledge, Re-baseline and Put back each have a notes box and send nothing while it is empty:
// the notes say what was done, and the coordinator keeps them in the host's log and its audit.
// Notes are trimmed, have no control character, and are at most 120 bytes (256 for Put back,
// whose reason the log keeps cut to 120). Re-baseline and Put back ask first; each refreshes the
// page once sent.
//
// The page gives the calls (`calls`: `log`, `runs` and `run` read Hardware.Log, Maintenance.List and
// Maintenance.Get; `acknowledge`, `rebaseline` and `putBack` are Alerts.Acknowledge,
// Alerts.Rebaseline and Maintenance.PutBack); the tab reads only when it is opened (`loadHardware`):
// the first page of the log, and, for a host cordoned for repair, the open runs and its repair run.
// A read that fails is said in place, and the rest is still shown.

import { h, action, describeError, enumLabel, field, fmtUnix, list, pill, select, table, trimmed } from "./view.js";
import { utf8 } from "./bytes.js";
import { HARDWARE_KINDS, isCordoned } from "./health.js";

// The feature a daemon announces when it reports its hardware.
export const HOST_HEALTH_V1 = "host-health-v1";

// The most records one read of the log asks for.
export const LOG_PAGE = 50;

// The most bytes of the notes of Acknowledge and Re-baseline, and of Put back's reason.
export const NOTES_BYTES = 120;
export const PUT_BACK_BYTES = 256;

// The kind of a repair run, and the states of a run that has not ended.
const REPAIR = "MAINTENANCE_KIND_REPAIR";
const OPEN_RUNS = ["MAINTENANCE_STATE_SCHEDULED", "MAINTENANCE_STATE_RUNNING", "MAINTENANCE_STATE_HALTED"];
const HALTED = "MAINTENANCE_HOST_STEP_HALTED";
// The steps of a repair turn that has not drained: Put back ends it at once.
const NOT_DRAINED = ["MAINTENANCE_HOST_STEP_WAITING", "MAINTENANCE_HOST_STEP_STAGING", "MAINTENANCE_HOST_STEP_REFUSED"];

// The filters of the log: every value of each, as Hardware.Log names it, with its words; "" lists
// every record.
const COMPONENTS = ["memory", "cpu", "pcie", "disk", "thermal", "power", "board", "host"];
const SEVERITIES = [["info", "info and worse"], ["warning", "warning and worse"], ["critical", "critical"]];

// Why typed notes cannot be sent, or null when they can: empty once trimmed, a control character,
// or more than `most` bytes.
export function notesProblem(text, most) {
  const typed = trimmed(text);
  if (typed === "") {
    return "Write notes first: what was done.";
  }
  if (/[\u0000-\u001f\u007f]/.test(typed)) {
    return "Notes have no control character (a tab or a line break, for example).";
  }
  const bytes = utf8(typed).length;
  return bytes > most ? `Notes are at most ${most} bytes; these are ${bytes}.` : null;
}

// The tab's state for `host` (of Hosts.Get) given the alerts of Alerts.List (`unread` when it
// failed) and the page's `calls`: its open hardware alerts, the log's filters and what was read of
// it, the repair run, and what is typed in each notes box. Nothing is read until `loadHardware`.
export function newHardware(nodeId, host, alerts, calls, unread) {
  return {
    nodeId, server: host, calls, unread: unread === true,
    alerts: alerts.filter((alert) => alert.hostId === nodeId && HARDWARE_KINDS.includes(alert.kind)),
    filter: { component: "", severity: "" },
    loaded: false, records: [], nextToken: "", logFailure: null,
    cordon: null, repairFailure: null,
    notes: { ack: [], rebaseline: "", putBack: "" },
  };
}

// The dot of the Hardware tab: `bad` for a critical hardware alert, `warn` for a warning or a
// repair cordon, "" for none.
export function hardwareTone(state) {
  if (state.alerts.some((alert) => alert.severity === "ALERT_SEVERITY_CRITICAL")) {
    return "bad";
  }
  return state.alerts.length > 0 || isCordoned(state.server) ? "warn" : "";
}

// Reads a page of the log with the filters chosen: the first (`token` "") in place of what was
// read, or the next after it.
async function readLog(state, token) {
  const request = { hostId: state.nodeId, limit: LOG_PAGE };
  if (state.filter.component !== "") {
    request.component = `HARDWARE_COMPONENT_${state.filter.component.toUpperCase()}`;
  }
  if (state.filter.severity !== "") {
    request.severity = `HARDWARE_SEVERITY_${state.filter.severity.toUpperCase()}`;
  }
  if (token !== "") {
    request.pageToken = token;
  }
  try {
    const reply = await state.calls.log(request);
    state.records = (token === "" ? [] : state.records).concat(list(reply, "records"));
    state.nextToken = reply && typeof reply.nextPageToken === "string" ? reply.nextPageToken : "";
    state.logFailure = null;
  } catch (error) {
    state.logFailure = error;
    if (token === "") {
      state.records = [];
      state.nextToken = "";
    }
  }
}

// The host's repair run and its turn of it, `{run, turn}`, or null when no open run repairs it
// (`turn` null when the run does not list the host).
async function repairOf(state) {
  const runs = list(await state.calls.runs({ states: OPEN_RUNS }), "runs");
  const run = runs.find((one) => list(one, "kinds").includes(REPAIR) && list(one, "hostIds").includes(state.nodeId));
  if (run === undefined) {
    return null;
  }
  const turn = list(await state.calls.run({ runId: run["id"] }), "hosts").find((one) => one.hostId === state.nodeId);
  return { run, turn: turn === undefined ? null : turn };
}

// What the tab reads when it is opened: the first page of the log and, for a host cordoned for
// repair, its repair run.
export async function loadHardware(state) {
  await readLog(state, "");
  if (isCordoned(state.server)) {
    try {
      state.cordon = await repairOf(state);
      state.repairFailure = null;
    } catch (error) {
      state.repairFailure = error;
    }
  }
  state.loaded = true;
}

// Whether the host's daemon reports its hardware, in words.
function reportWords(host) {
  if (host.lastHeartbeatUnix === undefined || Number(host.lastHeartbeatUnix) === 0) {
    return "not heard from since the coordinator started";
  }
  const features = host.heartbeat ? list(host.heartbeat, "features") : [];
  return features.includes(HOST_HEALTH_V1) ? "reported by its daemon" : "not reported by this daemon's release";
}

// The words of an enum value without its underscores.
function words(value, prefix) {
  return enumLabel(value, prefix).replaceAll("_", " ");
}

// One record of the log as a table row: when its source says it happened, how bad, what part, what
// it says (a condition that began or ended says so, a note names its operator) with its raw line
// unfolded below, and its source.
function recordRow(record) {
  const event = record.event || {};
  const state = { HARDWARE_EVENT_STATE_ASSERTED: "began", HARDWARE_EVENT_STATE_DEASSERTED: "ended" }[event.state];
  const operator = record["by"];
  const by = typeof operator === "string" && operator !== "" ? `note by ${operator}` : null;
  const raw = typeof event.raw === "string" && event.raw !== "" ? event.raw : null;
  const what = [event.message || event.code || "-", state === undefined ? null : `(${state})`, by === null ? null : `(${by})`]
    .filter((part) => part !== null).join(" ");
  return h("tr", { name: "record" },
    h("td", {}, fmtUnix(event.timeUnix), event.ofPreviousBoot === true ? h("small", {}, " previous boot") : null),
    h("td", {}, enumLabel(event.severity, "HARDWARE_SEVERITY_")),
    h("td", {}, [enumLabel(event.component, "HARDWARE_COMPONENT_"), event.subject || ""].join(" ").trim()),
    h("td", {}, what, raw === null ? null : h("details", { name: "raw" }, h("summary", {}, "raw line"), h("pre", { class: "log" }, raw))),
    h("td", {}, event.source || "-"));
}

// The repair cordon: not cordoned, or the run that cordons the host, its reason and the step of the
// host's turn; once the turn is halted (drained and held), or while it has not drained (staging or
// refused by its daemon: the coordinator then ends the turn at once), Put back with its notes.
function cordonSection(ctx, state) {
  const { nodeId } = state;
  if (!isCordoned(state.server)) {
    return h("p", { name: "cordon" }, "Not cordoned for repair.");
  }
  if (state.repairFailure !== null) {
    return h("p", { class: "warning", role: "alert", name: "cordon" },
      `Cordoned for repair. Its repair run could not be read: ${describeError(state.repairFailure)}`);
  }
  if (state.cordon === null || state.cordon.turn === null) {
    return h("p", { class: "warning", name: "cordon" },
      "Cordoned for repair, and no open repair run lists the host: the Maintenance page shows its runs.");
  }
  const { run, turn } = state.cordon;
  const undrained = NOT_DRAINED.includes(turn.step);
  const puttable = turn.step === HALTED || undrained;
  return h("div", { name: "cordon" },
    h("p", { class: "notice" }, `Cordoned for repair by run ${run["id"]}: ${run.reason || "no reason given"}.`),
    h("p", {}, `Its turn is ${words(turn.step, "MAINTENANCE_HOST_STEP_")} since ${fmtUnix(turn.sinceUnix)}`
      + `${typeof turn.reason === "string" && turn.reason !== "" ? ` (${turn.reason})` : ""}.`),
    puttable
      ? [field("Notes for Put back: what was repaired", "put-back-notes", state.notes, "putBack", { maxlength: PUT_BACK_BYTES }),
        action(ctx, "Put back", "put-back", async () => {
          const problem = notesProblem(state.notes.putBack, PUT_BACK_BYTES);
          if (problem !== null) {
            return problem;
          }
          const still = state.alerts.length === 0 ? ""
            : " A hardware alert of it still stands: say in the notes why it goes back.";
          const ask = undrained
            ? `Put ${nodeId} back into service? Its repair turn never drained: the turn ends now, and it is ordered packages again.${still}`
            : `Put ${nodeId} back into service? Its drained services resume, and it is ordered packages again.${still}`;
          if (!ctx.confirm(ask)) {
            return "Not put back.";
          }
          await state.calls.putBack({ runId: run["id"], hostId: nodeId, reason: trimmed(state.notes.putBack) });
          ctx.refresh();
          return undrained
            ? `Put ${nodeId} back: its repair turn ended before it drained, and the notes are in its hardware log.`
            : `Put ${nodeId} back: its daemon resumes its drained services at its next heartbeat, and the notes are in its hardware log.`;
        }, { class: "primary" })]
      : h("p", { class: "note" }, "Put back is offered before the turn drains, and once it is halted: drained, and held for repair."));
}

// The records of the log an alert is derived from, among those read, and how many of them are not.
function alertRecords(state, alert) {
  const ids = list(alert, "events");
  const found = ids.map((id) => state.records.find((record) => (record.event || {}).eventId === id))
    .filter((record) => record !== undefined);
  const missing = ids.length - found.length;
  return [
    found.length === 0 ? null : h("ul", { class: "records" }, found.map((record) => h("li", { name: "alert-record" },
      `${fmtUnix(record.event.timeUnix)}: ${record.event.message || record.event.code || "-"}`))),
    missing === 0 ? null : h("p", { class: "note" },
      `${missing} ${missing === 1 ? "record" : "records"} of it not among the log's records shown.`),
  ];
}

// The host's open hardware alerts, each with its words, since when, its likely effects, its
// records and, for one with a finding, Acknowledge with its notes box.
function alertsSection(ctx, state) {
  if (state.unread) {
    return h("p", { class: "warning", name: "hardware-alerts" },
      "The alerts were not read, so the host's open hardware alerts are not shown: the log below still is.");
  }
  if (state.alerts.length === 0) {
    return h("p", { name: "hardware-alerts" }, "No hardware alert is open.");
  }
  return h("ul", { class: "reasons", name: "hardware-alerts" }, state.alerts.map((alert, index) => {
    const finding = typeof alert.finding === "string" ? alert.finding : "";
    const critical = alert.severity === "ALERT_SEVERITY_CRITICAL";
    state.notes.ack[index] = state.notes.ack[index] || "";
    return h("li", { class: `reason ${critical ? "bad" : "warn"}`, name: "hardware-alert" },
      h("strong", {}, `${words(alert.kind, "ALERT_KIND_")}${finding === "" ? "" : `: ${finding}`}`),
      pill(critical ? "critical" : "warning", critical ? "bad" : "warn"),
      alert.acknowledged === true ? pill("acknowledged", "info") : null,
      h("p", { class: "said" }, alert.message || ""),
      h("p", { class: "since" }, `Since ${fmtUnix(alert.firstObservedUnix)} (first seen by the coordinator).`),
      typeof alert.likelyCause === "string" && alert.likelyCause !== ""
        ? h("p", { class: "note" }, `Likely the cause of: ${alert.likelyCause}`) : null,
      alertRecords(state, alert),
      finding === "" ? null : [
        field("Notes for Acknowledge: what was done", "ack-notes", state.notes.ack, index, { maxlength: NOTES_BYTES }),
        action(ctx, "Acknowledge", "acknowledge", async () => {
          const problem = notesProblem(state.notes.ack[index], NOTES_BYTES);
          if (problem !== null) {
            return problem;
          }
          await state.calls.acknowledge({ hostId: state.nodeId, finding, notes: trimmed(state.notes.ack[index]) });
          ctx.refresh();
          return `Acknowledged ${finding} on ${state.nodeId}: it leaves Home's banner until the host boots again or it gets worse, and the notes are in its hardware log.`;
        })]);
  }));
}

// Re-baseline: the host's capacity baseline becomes its last capacity report, with notes.
function rebaselineSection(ctx, state) {
  const { nodeId } = state;
  return h("fieldset", { class: "card", name: "rebaseline-form" },
    h("legend", {}, "Re-baseline"),
    h("p", { class: "note" },
      "Say that the host's capacity is as it should be now: its baseline becomes its last capacity report, and its "
      + "short-capacity records end. For a change made on purpose, or to confirm a first baseline the inventory did not seed."),
    field("Notes for Re-baseline: what was done", "rebaseline-notes", state.notes, "rebaseline", { maxlength: NOTES_BYTES }),
    action(ctx, "Re-baseline", "rebaseline", async () => {
      const problem = notesProblem(state.notes.rebaseline, NOTES_BYTES);
      if (problem !== null) {
        return problem;
      }
      if (!ctx.confirm(`Re-baseline ${nodeId}? Its capacity baseline becomes its last capacity report, and its short-capacity records end.`)) {
        return "Not re-baselined.";
      }
      await state.calls.rebaseline({ hostId: nodeId, notes: trimmed(state.notes.rebaseline) });
      ctx.refresh();
      return `Re-baselined ${nodeId}: the notes are in its hardware log.`;
    }));
}

// The log: its filters, then its records newest first, or why they could not be read, and More
// while there is a next page.
function logSection(ctx, state, repaint) {
  const reread = (token) => async () => {
    await readLog(state, token);
    repaint();
  };
  return h("section", { class: "hardware-log", name: "hardware-log" },
    h("h3", {}, "Hardware event log"),
    h("div", { class: "buttons" },
      select("Part", "log-component", state.filter, "component", [["", "every part"], ...COMPONENTS.map((c) => [c, c])]),
      select("Severity", "log-severity", state.filter, "severity", [["", "every severity"], ...SEVERITIES]),
      action(ctx, "Show", "log-show", reread(""))),
    state.logFailure === null ? null : h("p", { class: "error", role: "alert" },
      `The hardware log could not be read: ${describeError(state.logFailure)}`),
    state.records.length === 0
      ? (state.logFailure === null ? h("p", { class: "quiet" }, "No record.") : null)
      : table(["When", "Severity", "Part", "What", "Source"], state.records.map(recordRow)),
    state.nextToken === "" ? null : action(ctx, "More", "log-more", reread(state.nextToken)));
}

// The tab: what it says before it is read, or every section once it is.
export function hardwarePanel(ctx, state, repaint) {
  const reports = reportWords(state.server);
  return [
    h("section", { class: "hardware card", name: "hardware" },
      h("h3", {}, "Hardware"),
      h("p", { name: "reports" }, `Hardware: ${reports}.`),
      state.loaded ? cordonSection(ctx, state) : null,
      h("h3", { class: "sub" }, "Open hardware alerts"),
      alertsSection(ctx, state)),
    reports === "reported by its daemon" ? rebaselineSection(ctx, state) : null,
    state.loaded ? logSection(ctx, state, repaint) : h("p", { class: "quiet" }, "The hardware log is read when this tab is opened."),
  ];
}
