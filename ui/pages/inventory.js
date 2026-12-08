// Inventory: the servers the operator built, one table of five fields each: Server name, BMC MAC,
// Data MAC, Notes and Memory (the memory installed and how many modules hold it, which the host's
// hardware is judged against: docs/design/host-health-alerts.md section 4.3). Nothing else of a
// record is shown or sent (its role, host group, serial, platform, window and the rest stay as the
// coordinator keeps them). The table has a row per record, with Edit and Remove, and a last row to
// add a server, whose memory is set with Edit. Calls: Enrollment.ListRecords and Hosts.List; on
// Add, Enrollment.AddRecord; on Save, Enrollment.UpdateRecord, which changes the record's MACs and
// notes, and its installed memory when the two memory fields changed (both or neither; both empty
// clears it), and nothing else of it; on Remove, Enrollment.RemoveRecord, after a
// confirm. The page's `edit` parameter names the record whose row is open for editing,
// `pageToken` the page, and `record` (the Host page's link) marks that record's row. Beside a
// row's name: `enrolled` when its server has an enrolled host (from ListRecords); `recorded at
// enrollment` when the coordinator wrote the record from the host's claims (added by
// `coordinator`); `no data MAC` when the record holds none (a Mac's record from its claims holds
// only its serial). Every enrolled host no record matches (Hosts.List: enrolled, no
// `inventoryRecordId`) has a row of its own on the first page, `enrolled, no record`, with no
// buttons: the page never leaves an enrolled host out. When the hosts cannot be listed the page
// says so.

import {
  h, action, allPages, area, describeError, errorView, field, reasonProblem, select, table, trimmed,
} from "../view.js";
import {
  CONSOLE_DEVICES, NETWORK_ROLES, consoleWords, gearOf, layoutOf, layoutProblem, rackName,
  roleWords, slotOf, slotOptions, subjectOf,
} from "../lab.js";

const PAGE_SIZE = 50;
// A server name is a host id of operator.proto: 1 to 63 of `[a-z0-9-]`, not starting or ending with `-`.
const SERVER_NAME = /^(?=.{1,63}$)[a-z0-9]([a-z0-9-]*[a-z0-9])?$/;
const MAX_DATA_MACS = 16;
const MAC_PROBLEM = "is not a MAC: twelve hex digits, with or without : - . between them.";
export const NOTES_PROBLEM = "Notes are at most 256 bytes, with no control character but the line break.";
// What an empty field of a row shows, by its key: an example of what goes there.
const PLACEHOLDERS = {
  server: "Server name", bmcMac: "aa:bb:cc:dd:ee:ff", dataMac: "aa:bb:cc:dd:ee:01", notes: "Notes", memory: "256 GiB",
  modules: "16",
};
// The units of a size of memory, largest first, as powers of two.
const UNITS = [["TiB", 40n], ["GiB", 30n], ["MiB", 20n]];
// The largest uint64, the most bytes a record holds; and the largest uint32, the most modules.
const MAX_BYTES = (1n << 64n) - 1n;
const MAX_MODULES = 4294967295;
export const MEMORY_PROBLEM = "Installed memory is a size such as 256 GiB, 1536 MiB or 1 TiB (a number alone is GiB), in whole bytes.";
export const MODULES_PROBLEM = "Modules is how many memory modules are installed: a whole number, 1 or more.";
export const MEMORY_BOTH = "Give the installed memory and its modules both, or neither.";

// A uint64 or uint32 field of a record (canonical JSON writes a uint64 as a string), as a BigInt;
// 0 when absent or not digits.
function count(value) {
  return /^\d+$/.test(String(value)) ? BigInt(value) : 0n;
}

// Bytes in the largest unit that divides them (`256 GiB`, `1536 MiB`), else `<n> bytes`.
export function sizeWords(bytes) {
  const unit = UNITS.find(([, shift]) => bytes % (1n << shift) === 0n);
  return unit === undefined ? `${bytes} bytes` : `${bytes >> unit[1]} ${unit[0]}`;
}

// The bytes a typed size of memory says (`256 GiB`, `256G`, `1.5 TiB`, `512 MiB`, `1000 bytes`; a
// number alone is GiB), as a BigInt: whole bytes, at least 1 and at most MAX_BYTES; null for
// anything else. It reads back every size `sizeWords` writes, so an edit that leaves it is no change.
export function memoryBytes(text) {
  const typed = /^(\d+)(?:\.(\d+))?\s*(tib|gib|mib|t|g|m|bytes|byte|b)?$/i.exec(trimmed(text));
  if (typed === null) {
    return null;
  }
  const shift = { t: 40n, g: 30n, m: 20n, b: 0n }[(typed[3] || "g")[0].toLowerCase()];
  const fraction = typed[2] || "";
  const scaled = BigInt(typed[1] + fraction) << shift;
  const scale = 10n ** BigInt(fraction.length);
  const bytes = scaled / scale;
  return scaled % scale === 0n && bytes >= 1n && bytes <= MAX_BYTES ? bytes : null;
}

// What a record holds of its installed memory, in words: `256 GiB in 16 modules`, or "-" for none.
export function memoryWords(record) {
  const bytes = count(record.installedMemoryBytes);
  const modules = Number(count(record.memoryModules));
  return bytes === 0n ? "-" : `${sizeWords(bytes)} in ${modules} ${modules === 1 ? "module" : "modules"}`;
}

// What the two memory fields of an edit (`form.memory`, `form.modules`) hold against what `record`
// keeps: `{ errors, fields }`. `errors` has a sentence for each field that is wrong (keys memory,
// modules); `fields` holds UpdateRecord's two memory fields when they change the record (both
// empty clears a record's memory: 0 and 0), and nothing when they do not, or are wrong.
export function checkMemory(form, record) {
  const text = trimmed(form.memory);
  const typedModules = trimmed(form.modules);
  const keptBytes = count(record.installedMemoryBytes);
  const keptModules = Number(count(record.memoryModules));
  if (text === "" && typedModules === "") {
    return { errors: {}, fields: keptBytes === 0n && keptModules === 0 ? {} : { installedMemoryBytes: "0", memoryModules: 0 } };
  }
  if (text === "" || typedModules === "") {
    return { errors: text === "" ? { memory: MEMORY_BOTH } : { modules: MEMORY_BOTH }, fields: {} };
  }
  const errors = {};
  const bytes = memoryBytes(text);
  if (bytes === null) {
    errors.memory = MEMORY_PROBLEM;
  }
  const modules = /^\d{1,10}$/.test(typedModules) ? Number(typedModules) : 0;
  if (modules < 1 || modules > MAX_MODULES) {
    errors.modules = MODULES_PROBLEM;
  }
  if (Object.keys(errors).length > 0 || (bytes === keptBytes && modules === keptModules)) {
    return { errors, fields: {} };
  }
  return { errors, fields: { installedMemoryBytes: bytes.toString(), memoryModules: modules } };
}

// A MAC in any common spelling (aa:bb:cc:dd:ee:ff, AA-BB-CC-DD-EE-FF, aabb.ccdd.eeff,
// aabbccddeeff, with spaces around) as the one the coordinator keeps: lower case, colon-separated;
// null when it is not twelve hex digits.
export function normalizeMac(text) {
  const digits = trimmed(text).replace(/[:.\-\s]/g, "");
  if (!/^[0-9A-Fa-f]{12}$/.test(digits)) {
    return null;
  }
  return digits.toLowerCase().replace(/(..)(?=.)/g, "$1:");
}

// The data MACs a field holds: MACs separated by commas, semicolons or line breaks, each
// normalised. A list of the normalised MACs, or `{ bad }` for the first entry that is none.
export function dataMacs(text) {
  const macs = [];
  for (const entry of trimmed(text).split(/[,;\n]+/)) {
    if (trimmed(entry) !== "") {
      const mac = normalizeMac(entry);
      if (mac === null) {
        return { bad: trimmed(entry) };
      }
      macs.push(mac);
    }
  }
  return macs;
}

// Notes with their line breaks written as `\n`, trimmed.
export function notesOf(text) {
  return trimmed(String(text || "").replace(/\r\n?/g, "\n"));
}

// What the inputs of `form` hold, checked each on its own: `{ errors, body }`. `errors` has a
// sentence per field that is wrong (keys server, bmcMac, dataMac, notes); `body` holds the fields
// of the request. A record that keeps a serial (a Mac) may have no data MAC. `named` is false
// when the server name is fixed (an edit).
export function checkForm(form, named, keepsSerial) {
  const errors = {};
  const body = {};
  if (named) {
    const name = trimmed(form.server);
    if (name === "") {
      errors.server = "Name the server.";
    } else if (!SERVER_NAME.test(name)) {
      errors.server = "A server name is 1 to 63 of a-z, 0-9 and -, not starting or ending with -.";
    }
    body.hostId = name;
  }
  const bmc = trimmed(form.bmcMac);
  body.bmcMac = "";
  if (bmc !== "") {
    const mac = normalizeMac(bmc);
    if (mac === null) {
      errors.bmcMac = `${bmc} ${MAC_PROBLEM}`;
    } else {
      body.bmcMac = mac;
    }
  }
  const data = dataMacs(form.dataMac);
  body.dataMacs = [];
  if (!Array.isArray(data)) {
    errors.dataMac = `${data.bad} ${MAC_PROBLEM}`;
  } else if (data.length === 0 && !keepsSerial) {
    errors.dataMac = "Give the data MAC.";
  } else if (data.length > MAX_DATA_MACS) {
    errors.dataMac = `At most ${MAX_DATA_MACS} data MACs.`;
  } else {
    body.dataMacs = Array.from(new Set(data));
  }
  if (errors.bmcMac === undefined && bmc !== "" && body.dataMacs.includes(body.bmcMac)) {
    errors.bmcMac = "The BMC MAC is also a data MAC.";
  }
  const notes = notesOf(form.notes);
  body.notes = notes;
  if (notes !== "" && reasonProblem(notes.replace(/\n/g, " ")) !== null) {
    errors.notes = NOTES_PROBLEM;
  }
  return { errors, body };
}

// The inputs of a row bound to `form`: `cell(key, label, tag)` is a text input (or a text area)
// for `form[key]` with the place for its error under it, and `show(errors)` writes each field's
// sentence there (the page shows it when the status line next changes the view).
function inputs(prefix, form) {
  const marks = {};
  return {
    cell(key, label, tag) {
      const common = { name: `${prefix}-${key}`, "aria-label": label, spellcheck: "false", value: form[key] || "", placeholder: PLACEHOLDERS[key] };
      const input = h(tag, tag === "textarea"
        ? Object.assign({ rows: 2, maxlength: 300 }, common)
        : Object.assign({ type: "text", autocomplete: "off" }, common));
      input.on = {
        input: (e) => {
          form[key] = e.target.value;
          input.attrs.value = form[key];
        },
      };
      marks[key] = h("span", { class: "error", role: "alert", name: `${prefix}-${key}-error` });
      return [input, marks[key]];
    },
    show(errors) {
      for (const [key, mark] of Object.entries(marks)) {
        mark.children = errors[key] === undefined ? [] : [{ text: errors[key] }];
      }
    },
  };
}

// What a row says of the host enrolled against its record, beside the server name: nothing when
// none is, "enrolled" when the host has the server's name (or an older coordinator does not say which
// host), else "enrolled as <host id>".
function enrolledNote(record) {
  if (record.enrolled !== true) {
    return null;
  }
  const host = record.enrolledHostId || "";
  return h("small", { name: "enrolled-note" }, host === "" || host === record.hostId ? " enrolled" : ` enrolled as ${host}`);
}

// The added_by of a record the coordinator wrote from an enrolled host's claims.
const COORDINATOR = "coordinator";

// What a row says of how complete its record is, beside the server name: "recorded at
// enrollment" for one the coordinator wrote, "no data MAC" for one that holds none; null for
// neither.
function recordNote(record) {
  const words = [];
  if (record.addedBy === COORDINATOR) {
    words.push("recorded at enrollment");
  }
  if ((record.dataMacs || []).length === 0) {
    words.push("no data MAC");
  }
  return words.length === 0 ? null : h("small", { name: "record-note" }, ` ${words.join(", ")}`);
}

function recordRow(ctx, record, chosen, address) {
  return h("tr", chosen ? { "aria-current": "true" } : {},
    h("td", {}, record.hostId, enrolledNote(record), recordNote(record)),
    h("td", {}, record.bmcMac || "-"),
    h("td", {}, (record.dataMacs || []).join(", ") || "-"),
    h("td", {}, record.notes ? h("pre", {}, record.notes) : "-"),
    h("td", { name: "memory" }, memoryWords(record)),
    h("td", { class: "mono", name: "address" }, address),
    h("td", { class: "row-actions" },
      action(ctx, "Edit", "edit-record", async () => {
        ctx.navigate("inventory", Object.assign({}, ctx.params, { edit: record.hostId }));
        return undefined;
      }),
      action(ctx, "Remove", "remove-record", async () => {
        if (!ctx.confirm(`Remove ${record.hostId} from the inventory? A host enrolled as it keeps its certificate.`)) {
          return undefined;
        }
        await ctx.api.enrollment.removeRecord({ hostId: record.hostId, reason: "removed on the Inventory page" });
        ctx.refresh();
        return `Removed ${record.hostId}.`;
      }, { class: "danger" })));
}

// The row of an enrolled host no record matches: its name and a note, its address, nothing to edit.
function unrecordedRow(host, address) {
  return h("tr", { name: "unrecorded" },
    h("td", {}, host.nodeId, h("small", { name: "unrecorded-note" }, " enrolled, no record")),
    h("td", {}, "-"),
    h("td", {}, "-"),
    h("td", {}, "-"),
    h("td", {}, "-"),
    h("td", { class: "mono", name: "address" }, address),
    h("td", { class: "row-actions" }));
}

// The enrolled hosts no record matches, by node id, or `{ failed }` when the hosts cannot be listed.
async function unrecordedHosts(ctx) {
  try {
    const hosts = await allPages((token) => ctx.api.hosts.list(token === "" ? {} : { pageToken: token }), "hosts");
    return hosts.filter((host) => Number(host.enrolledUnix || 0) > 0 && !host.inventoryRecordId)
      .sort((a, b) => (a.nodeId < b.nodeId ? -1 : 1));
  } catch (error) {
    return { failed: error };
  }
}

function editRow(ctx, record, address) {
  const form = {
    bmcMac: record.bmcMac || "",
    dataMac: (record.dataMacs || []).join(", "),
    notes: record.notes || "",
    memory: count(record.installedMemoryBytes) === 0n ? "" : sizeWords(count(record.installedMemoryBytes)),
    modules: count(record.memoryModules) === 0n ? "" : String(count(record.memoryModules)),
  };
  const fields = inputs("edit", form);
  const leave = () => {
    const params = Object.assign({}, ctx.params);
    delete params.edit;
    ctx.navigate("inventory", params);
  };
  return h("tr", { "aria-current": "true" },
    h("td", {}, record.hostId),
    h("td", {}, fields.cell("bmcMac", "BMC MAC", "input")),
    h("td", {}, fields.cell("dataMac", "Data MAC", "input")),
    h("td", {}, fields.cell("notes", "Notes", "textarea")),
    h("td", {}, fields.cell("memory", "Installed memory", "input"), fields.cell("modules", "Memory modules", "input")),
    h("td", { class: "mono", name: "address" }, address),
    h("td", { class: "row-actions" },
      action(ctx, "Save", "save-record", async () => {
        const { errors, body } = checkForm(form, false, Boolean(record.serial));
        const memory = checkMemory(form, record);
        Object.assign(errors, memory.errors);
        fields.show(errors);
        if (Object.keys(errors).length > 0) {
          return "Correct the marked fields.";
        }
        await ctx.api.enrollment.updateRecord({
          hostId: record.hostId, dataMacs: body.dataMacs, bmcMac: body.bmcMac, notes: body.notes, ...memory.fields,
        });
        leave();
        return `Saved ${record.hostId}.`;
      }, { class: "primary" }),
      action(ctx, "Cancel", "cancel-edit", async () => {
        leave();
        return undefined;
      })));
}

function addRow(ctx) {
  const form = { server: "", bmcMac: "", dataMac: "", notes: "" };
  const fields = inputs("add", form);
  return h("tr", { class: "add-row" },
    h("td", {}, fields.cell("server", "Server name", "input")),
    h("td", {}, fields.cell("bmcMac", "BMC MAC", "input")),
    h("td", {}, fields.cell("dataMac", "Data MAC", "input")),
    h("td", {}, fields.cell("notes", "Notes", "textarea")),
    h("td", {}, "-"),
    h("td", {}, "-"),
    h("td", { class: "row-actions" }, action(ctx, "Add", "add-record", async () => {
      const { errors, body } = checkForm(form, true, false);
      fields.show(errors);
      if (Object.keys(errors).length > 0) {
        return "Correct the marked fields.";
      }
      await ctx.api.enrollment.addRecord(body);
      ctx.refresh();
      return `Added ${body.hostId}.`;
    }, { class: "primary" })));
}

async function renderServers(ctx) {
  const param = (name) => (ctx.params && typeof ctx.params[name] === "string" ? ctx.params[name] : "");
  const pageToken = param("pageToken");
  let listed;
  try {
    listed = await ctx.api.enrollment.listRecords({ limit: PAGE_SIZE, pageToken });
  } catch (error) {
    return errorView("Inventory", error);
  }
  const records = listed.records || [];
  const next = typeof listed.nextPageToken === "string" ? listed.nextPageToken : "";
  // Where each server stands: its address. A layout that cannot be read leaves the addresses out.
  let layout = layoutOf({});
  try {
    layout = layoutOf(await ctx.api.layout.get({}));
  } catch {
    layout = layoutOf({});
  }
  const rows = records.map((record) => (record.hostId === param("edit")
    ? editRow(ctx, record, addressWords(layout, `inventory:${record.hostId}`))
    : recordRow(ctx, record, record.hostId === param("record"), addressWords(layout, `inventory:${record.hostId}`))));
  // The enrolled hosts no record matches, once, on the first page.
  const unrecorded = pageToken === "" ? await unrecordedHosts(ctx) : [];
  const hostRows = Array.isArray(unrecorded)
    ? unrecorded.map((host) => unrecordedRow(host, addressWords(layout, `host:${host.nodeId}`)))
    : [];
  return h("section", { class: "page inventory" },
    h("h2", {}, "Inventory"),
    h("p", { class: "note" }, "The servers you built: each with its name, BMC MAC, data MAC, notes and installed memory, and its address once it stands on a sled."),
    Array.isArray(unrecorded) ? null : h("p", { class: "note", role: "alert", name: "hosts-failed" },
      `The enrolled hosts could not be listed, so a host without a record is not shown here: ${describeError(unrecorded.failed)}`),
    table(["Server name", "BMC MAC", "Data MAC", "Notes", "Memory", "Address", ""], rows.concat(hostRows, [addRow(ctx)])),
    h("div", { class: "buttons" },
      pageToken === "" ? null : h("button", {
        type: "button", name: "first-page", on: { click: () => ctx.navigate("inventory", {}) },
      }, "First page"),
      next === "" ? null : h("button", {
        type: "button", name: "next-page",
        on: { click: () => ctx.navigate("inventory", { pageToken: next }) },
      }, "Next page")));
}

// Inventory, kind Switch: the lab's network devices (docs/design/network-gear.md). A switch has a Name, a
// Network (BMC or Data), a Console (the host its cable ends at, picked from the hosts, and the device on
// it, picked from a short list, or none), an optional Management MAC and Notes, and a place like a
// server's (Height, 1U by default, Row, Rack, U; "Unplaced" first). One table of the switches and, under
// it, one form that adds a switch or edits the one the `edit` parameter names. Calls: Layout.Get and
// Hosts.List; Layout.PutDevice, then Layout.Place or Unplace; Layout.RemoveDevice after a confirm.
// A switch's name: 1 to 32 of letters, digits, space, `.`, `_` and `-`, not edged by a space.
const NAME = /^[A-Za-z0-9 ._-]{1,32}$/;

// What the fields of `form` hold, each checked on its own: `{ errors, body }`. `errors` has a
// sentence for each field that is wrong (keys name, role, console, mac, notes); `body` has the
// fields of the request (`name`, `role`, `consoleHost`, `consoleDevice`, `managementMac`, `notes`).
export function checkSwitch(form) {
  const errors = {};
  const name = trimmed(form.name);
  if (name === "") {
    errors.name = "Name the switch.";
  } else if (!NAME.test(name)) {
    errors.name = "A name is 1 to 32 of letters, digits, space, . _ and -.";
  }
  if (!NETWORK_ROLES.some(([value]) => value === form.role)) {
    errors.role = "Choose the network it carries.";
  }
  const host = trimmed(form.consoleHost);
  const device = trimmed(form.consoleDevice);
  const known = (path) => CONSOLE_DEVICES.includes(path) || path === form.keepDevice;
  if (host !== "" && !known(device)) {
    errors.console = "Choose the device the console cable is plugged into.";
  }
  const mac = trimmed(form.mac);
  let managementMac = "";
  if (mac !== "") {
    const normal = normalizeMac(mac);
    if (normal === null) {
      errors.mac = `${mac} ${MAC_PROBLEM}`;
    } else {
      managementMac = normal;
    }
  }
  const notes = notesOf(form.notes);
  if (notes !== "" && reasonProblem(notes.replace(/\n/g, " ")) !== null) {
    errors.notes = NOTES_PROBLEM;
  }
  return {
    errors,
    body: {
      name, role: form.role, consoleHost: host, consoleDevice: host === "" ? "" : device, managementMac, notes,
    },
  };
}

// The placement state a form starts from: the slot the device stands on when it has one, else "Unplaced" ("").
function placementState(held) {
  return { slot: held === undefined ? "" : `${held.sled}:${held.slot}` };
}

// The address of the item `key`, "-" when it stands on no sled.
export function addressWords(layout, key) {
  const held = layout.placements.find((p) => p.key === key);
  return held === undefined ? "-" : held.address;
}

// Where a device stands, in words.
export function whereWords(layout, held) {
  return held === undefined ? "Unplaced" : `${rackName(layout, held.rack)}, U${held.u}${held.height > 1 ? `-${held.u + held.height - 1}` : ""}`;
}

async function renderSwitches(ctx) {
  const param = (name) => (ctx.params && typeof ctx.params[name] === "string" ? ctx.params[name] : "");
  let layout;
  try {
    layout = layoutOf(await ctx.api.layout.get({}));
  } catch (error) {
    return errorView("Inventory", error);
  }
  let nodes = [];
  let nodesFailure = null;
  try {
    nodes = (await allPages((token) => ctx.api.hosts.list(token === "" ? {} : { pageToken: token }), "hosts"))
      .map((host) => host.nodeId);
  } catch (error) {
    nodesFailure = error;
  }
  const gear = gearOf(layout);
  const editing = gear.find((item) => item.id === param("edit"));
  const device = editing === undefined ? undefined : editing.device;
  const form = device === undefined
    ? { name: "", role: "NETWORK_ROLE_DATA", consoleHost: "", consoleDevice: CONSOLE_DEVICES[0], mac: "", notes: "", keepDevice: "" }
    : {
      name: device.name, role: device.role === "bmc" ? "NETWORK_ROLE_BMC" : "NETWORK_ROLE_DATA",
      consoleHost: device.consoleHost, consoleDevice: device.consoleDevice || CONSOLE_DEVICES[0],
      mac: device.managementMac, notes: device.notes, keepDevice: device.consoleDevice,
    };
  const held = editing === undefined ? undefined : layout.placements.find((p) => p.key === editing.key);
  const where = placementState(held);
  const errorMarks = {};
  // A control with the place for its error under it, which `save` fills.
  const marked = (control, key) => {
    errorMarks[key] = h("span", { class: "error", role: "alert", name: `switch-${key}-error` });
    control.children.push(errorMarks[key]);
    return control;
  };

  const leave = () => {
    const params = Object.assign({}, ctx.params);
    delete params.edit;
    ctx.navigate("inventory", params);
  };

  const slots = slotOptions(layout, editing === undefined ? undefined : editing.key, true);

  const save = async () => {
    const { errors, body } = checkSwitch(form);
    for (const [key, node] of Object.entries(errorMarks)) {
      node.children = errors[key] === undefined ? [] : [{ text: errors[key] }];
    }
    if (Object.keys(errors).length > 0) {
      return "Correct the marked fields.";
    }
    const request = slotOf(where.slot);
    let reply;
    try {
      reply = await ctx.api.layout.putDevice(Object.assign({ id: editing === undefined ? "" : editing.id, reason: "saved on the Inventory page" }, body));
    } catch (error) {
      return layoutProblem(error);
    }
    const id = reply.device.id;
    let said = editing === undefined ? `Added ${body.name}.` : `Saved ${body.name}.`;
    try {
      if (request !== null) {
        await ctx.api.layout.place({ subject: subjectOf({ kind: "inventory", id }), sled: request.sled, slot: request.slot, reason: `placed ${body.name}` });
      } else if (where.slot === "" && held !== undefined) {
        await ctx.api.layout.unplace({ subject: subjectOf({ kind: "inventory", id }), reason: `unplaced ${body.name}` });
      }
    } catch (error) {
      said = `${said} It could not be placed: ${layoutProblem(error)}`;
    }
    if (editing !== undefined) {
      leave();
    } else {
      ctx.refresh();
    }
    return said;
  };

  const consoleHosts = Array.from(new Set(nodes.concat(form.consoleHost === "" ? [] : [form.consoleHost])))
    .map((node) => [node, node]);
  const consoleDevices = Array.from(new Set(CONSOLE_DEVICES.concat(form.keepDevice === "" ? [] : [form.keepDevice])))
    .map((path) => [path, path]);

  const rows = gear.map((item) => {
    const open = ctx.params && item.id === param("edit");
    return h("tr", open ? { "aria-current": "true" } : {},
      h("td", {}, item.name),
      h("td", {}, roleWords(item.device.role)),
      h("td", {}, consoleWords(item.device)),
      h("td", {}, item.device.managementMac || "-"),
      h("td", {}, item.device.notes ? h("pre", {}, item.device.notes) : "-"),
      h("td", { class: "mono", name: "address" }, addressWords(layout, item.key)),
      h("td", {}, whereWords(layout, layout.placements.find((p) => p.key === item.key))),
      h("td", { class: "row-actions" },
        action(ctx, "Open", "open-switch", async () => {
          ctx.navigate("switch", { id: item.id });
          return undefined;
        }),
        action(ctx, "Edit", "edit-switch", async () => {
          ctx.navigate("inventory", Object.assign({}, ctx.params, { kind: "switch", edit: item.id }));
          return undefined;
        }),
        action(ctx, "Remove", "remove-switch", async () => {
          if (!ctx.confirm(`Remove ${item.name} from the inventory? It leaves its rack too.`)) {
            return undefined;
          }
          try {
            await ctx.api.layout.removeDevice({ id: item.id, reason: "removed on the Inventory page" });
          } catch (error) {
            return layoutProblem(error);
          }
          ctx.refresh();
          return `Removed ${item.name}.`;
        }, { class: "danger" })));
  });

  const assemble = () => {
    return h("section", { class: "page inventory switches" },
      h("h2", {}, "Inventory"),
      h("p", { class: "note" }, "The switches in the racks: each with its network, console, management MAC and place."),
      gear.length === 0
        ? h("p", { class: "empty" }, "No switch yet. Add the BMC switch and the data switch below.")
        : table(["Name", "Network", "Console", "Management MAC", "Notes", "Address", "Where", ""], rows),
      h("div", { class: "switch-form" },
        h("h3", {}, device === undefined ? "Add a switch" : `Edit ${device.name}`),
        marked(field("Name", "switch-name", form, "name", { maxlength: 32, placeholder: "bmc-switch" }), "name"),
        marked(select("Network", "switch-role", form, "role", NETWORK_ROLES), "role"),
        select("Console host", "switch-console-host", form, "consoleHost", [["", "none"]].concat(consoleHosts)),
        marked(select("Console device", "switch-console-device", form, "consoleDevice", consoleDevices), "console"),
        marked(field("Management MAC (optional)", "switch-mac", form, "mac", { placeholder: "aa:bb:cc:dd:ee:ff" }), "mac"),
        marked(area("Notes", "switch-notes", form, "notes", { rows: 2, maxlength: 300, placeholder: "Notes" }), "notes"),
        select("Sled slot", "switch-slot", where, "slot", slots),
        slots.length === 1 ? h("p", { class: "note wide" }, "No sled slot is free: add a sled on Home, in Edit layout.") : null,
        nodesFailure === null ? null : h("p", { class: "note wide" }, "The hosts could not be listed, so a console host cannot be chosen now."),
        h("div", { class: "buttons" },
          action(ctx, device === undefined ? "Add" : "Save", "save-switch", save, { class: "primary" }),
          device === undefined ? null : action(ctx, "Cancel", "cancel-switch", async () => {
            leave();
            return undefined;
          }))));
  };
  return assemble();
}

// The page: the choice of kind (Server | Switch, the `kind` parameter; Server when absent) under the
// title, then the page of the kind chosen.
export async function render(ctx) {
  const kind = ctx.params && ctx.params.kind === "switch" ? "switch" : "server";
  const page = kind === "switch" ? await renderSwitches(ctx) : await renderServers(ctx);
  const choose = (name, text, value) => h("button", {
    type: "button", name, class: kind === value ? "seg-on" : "", "aria-pressed": kind === value ? "true" : "false",
    on: { click: () => ctx.navigate("inventory", value === "switch" ? { kind: "switch" } : {}) },
  }, text);
  const control = h("div", { class: "kinds" },
    h("div", { class: "segmented", role: "group", "aria-label": "kind" },
      choose("kind-server", "Server", "server"), choose("kind-switch", "Switch", "switch")));
  if (Array.isArray(page.children)) {
    page.children.splice(1, 0, control);
  }
  return page;
}
