# The coordinator's web UI: a new frame, and Home as the lab

> **Update 2026-11-14.** The MDM tab of Settings is gone. The MDM was removed from the coordinator and the repository (`docs/design/coordinator-mdm.md`, superseded); Macs enroll through the bootstrap package (`docs/design/mac-bootstrap.md`). Where this document describes the MDM, its kit, its policy gate or the `mdm` package, it describes what was removed; the rest stands.

Status: built on `ui-shell-lab-home` (komira-ai/hostkeeper). Owner direction of 2026-11-13: "this whole ui needs to look better ... a side
menu is more modern ... use our komira colour palette"; the Fleet, Release, Rollout and Holds entries leave the menu; the
"hostkeeper" wordmark goes Home; Home is an overhead view of the lab with rows, a click on a row shows its racks, a click on a host
opens the host page; and "when enrolling a host, that is where we enter row and rack position and U position".

Release, rollout and holds move into the package detail page, which another change builds (`packages-page`, `package-detail`). This
change keeps their routes open and takes them out of the menu; that change turns them into redirects to the package.

## 1. What the operator sees

Before: a top bar of twelve buttons (Fleet, Host, Rollout, Host groups, Release, Holds, Enrollment, Inventory, Audit, Users, API tokens,
MDM setup), Fleet a table of hosts. After: a side menu, and Home a picture of the lab.

```text
+-----------+-------------------------------------------------------------+
| hostkeeper|  Lab / Row 2                         user  Theme  Sign out  |   top bar (breadcrumb of the page)
| MANAGE    +-------------------------------------------------------------+
|  Host gr. |  Lab 1                                       [Edit layout]  |
|  Inventory|  healthy 12  updating 1  failed 0  offline 0  pending 2      |
|  Enrollm. |  +-- floor plan ---------------------------------------+    |
| ADMIN     |  | ROW 1  [1 12/42U] [2 30/42U] [3 0/42U]   42 servers |    |   a click opens the row
|  Users    |  | ROW 2  [1 40/42U] [2 18/42U]             19 servers |    |
|  Tokens   |  +-----------------------------------------------------+    |
|  MDM      |  Unplaced (2)  [new-1 pending] [web-9 healthy]              |
|  Audit    |  Alerts: one compact strip above the floor plan              |
+-----------+-------------------------------------------------------------+
```

- Menu (wide, 232 px; collapsed to 56 px icons by a button; a drawer under 640 px): Host groups, Inventory, Enrollment, then, at the bottom, Settings
  (tabs: Users, API tokens, MDM, Audit), the theme toggle, Sign out and Collapse. MDM is a setting, not a page of the daily work. The Packages entry arrives with the Packages page (a line of `GROUPS` in `ui/app.js`).
  No Fleet, Release, Rollout or Holds entry. The wordmark at the top goes Home. The top bar shows where the operator is, the user,
  the theme toggle (browser, light, dark; in memory only) and Sign out.
- Home, three levels of one page. **Floor plan**: a band for each row of the cluster, each rack a footprint (number, U in use as a
  fill, one counter per state), hover glows, a click opens the row. **Row**: the row's racks as front elevations side by side in a
  horizontally scrolling strip (wheel, drag, arrow keys; scroll-snap per rack; the rack number above each, a button to open that
  rack alone): a dark cabinet with U numbers on the rail, each server a faceplate over its U with bezel detail, a light (green
  healthy, amber updating with a slow pulse, solid red failed, a hollow red ring offline, grey pending), its name and its state in words, a blank panel over every free
  run of U; hover says name, group, version, state; a click opens the host page. **Rack**: one rack larger, and a table of its
  servers. Breadcrumbs `Lab > Row > Rack > Host` (none on the floor plan itself). Above the floor plan: the alerts as one compact strip
  (toned by the worst alert; "No alerts" when there are none). Below it: the servers not placed, a quiet line of outlined chips. A
  Floor / List switch (`list` in the page's params) shows every server in one compact list (server, state, why, where, group, version) in
  place of the floor plan; the Fleet page's table of hosts is gone from Home. A rack footprint is a small elevation (a block per
  server in the colour of its state); the strip of racks shows "Rack n of m" for the rack at its left edge, two arrow buttons, fades
  at an end with more beyond, snaps to a rack, and fits a rack's height to the viewport; a phone shows one rack at a time.
- **Host page** (`ui/pages/host.js`, `ui/styles/host.css`): a dark status header (name, a light and the state in words, role,
  group, what it runs, the last heartbeat, and a small elevation of the rack the host stands in with its U lit, or "Unplaced"), then
  tabs (Overview, Services, Certificate, Labels, Placement, Host group, Remote SSH; a dot on Services or Certificate when something needs
  attention; the tab chosen is kept across a refresh of the same host), then Retire alone in a red-bordered danger zone at the bottom.
  The state is `degraded`, not `healthy` or `updating`, for a live host with any reason (`ui/health.js`): an alert of
  `Alerts.List` that names it and says it is not healthy (among them the hardware kinds of the host's event log: a hardware fault, a capacity regressed, a failing storage, an unexpected reboot, a missing BMC; each finding is a reason, and an acknowledged alert still is one), or a service of it halted, unhealthy or whose last update failed. Under the header, each reason
  in plain words with the time it began and its one action (Clear halt, Retry update), or why there is none.
- Edit layout (a toggle on Home) shows the controls: rename the cluster, add a row (the next number), add a rack to a row (height
  from a list, 42 U by default), move to another row, remove; a rack's height is set on the rack (a stepper in its head, or a grip on
  its bottom edge to drag; a shrink that would cut a sled is refused, naming it). A sled is what goes in a rack
  (docs/design/rack-sleds.md): each rack has **+ Add sled** (Height 1 to 60 U, Slots 1 to 8, an optional Label and Position, only where
  that height fits) and **+ Add device** (a server or switch on no sled, and a free slot of that rack), each a form titled with what it
  adds and where that keeps its inputs after an add; a sled is resized, moved
  (dragged to a free U of a rack in view, or picked and moved with the arrow keys and Enter, or Move... to any rack) and removed; an
  item is assigned by clicking an empty bay (or dragging an item, or an Unplaced chip, onto it) and unassigned with Unassign. Each
  change is one call (`PutSled`, `RemoveSled`, `Place`, `Unplace`) and the page is read again. A rack that holds sleds, or a sled that
  holds items, is not removed: the page names them. A refusal (`overlap`, `out_of_rack`, ...) is told in words. An empty lab says so
  and offers "Add a row". Rows and racks are labelled from 0 (their number less one) until the layout numbers them so.
- Enrollment: the approval form gets one Sled slot (a dropdown of the free slots by address, e.g. C0-R0-R0-S2-S0, first choice
  "Unplaced", or "Keep its place, <address>" for a matched server that already stands on a sled, whose own slot is not offered again).
  No free text and no height, row, rack or U. Placement is optional; an approval with none lands the host in Unplaced, or leaves a
  matched server where it stands. A duplicate claim that matches one record offers "Replace the existing <host>" by name.
  Approve stores the placement (`placement_sled`, `placement_slot`) in the same step.
  Each pending request is one compact card (`ui/styles/enrollment.css`): the inventory match, one small table of the key facts (a
  renewal or a nonce only when there is one), then one row of controls (Host id, Host group with "No group", Sled slot)
  with Approve and Reject; the explanations are small info marks, a contested or duplicate request a chip and a quiet
  line, and "not recorded" is grey.
- Host: a Placement section says the server's address and where it stands, with the same Sled slot choice (Place or Move) and Unplace.
  The switch page and the Inventory rows show the address too, and Home's list has an Address column and a filter that takes a name or
  an address.
- Not changed: every other page, every existing endpoint, the sign-in. Release, Rollout and Holds open by their route.

Look: the komira palette as CSS tokens (`ui/app.css`: the ink `#0B0B0A`, the accent `#FD4F1D`, a dark slate for the menu and for dark
mode), system fonts, light and dark by `prefers-color-scheme` and the toggle; the lab hardware (`ui/lab.css`) stays graphite in both
themes with thin accent lines and a glow on hover. No image, no web font, no runtime CDN, no build step; the layout is HTML and
CSS grid, a position handed to the stylesheet as a custom property (`--r`, `--s`) set through the element's style object, which the
content security policy allows whatever its `style-src` (a `style` attribute only with `'unsafe-inline'`, which the policy has
for the console's vendored terminal, [console-broker.md](console-broker.md) section 8.2; the app's own sources still
hold none, which the scan of the sources checks). `prefers-reduced-motion` turns the pulse and
the smooth scroll off. A state is never a colour alone: the pill, the plate and the tooltip carry its word.

## 2. Data model (the coordinator)

The location of a server is not an inventory field: the inventory keeps its four (name, BMC MAC, data MAC, notes). The lab is a small
model of its own, one lab only:

- the cluster's name (1 to 32 characters of letters, digits, space, `.`, `_`, `-`);
- rows `{id: row-<n>, number}` numbered 0, 1, 2, ... by the coordinator;
- racks `{id: rack-<n>, row, number, height_u}`, numbered within their row, 1 to 60 U high;
- placements `{subject {kind HOST | INVENTORY, id}, rack, u, height_u}`: the subject occupies U `u` to `u + height_u - 1`, U 1 the bottom;
  at most one placement for a subject, none shares a U with another of its rack.

The place belongs to the physical server, so it survives a wipe and a new enrollment: the subject is the inventory entry when one matches
the host, else the host. Limits: 64 rows, 512 racks, 4096 placements. One function judges the whole layout (`Layout::new`), every
change is made on a copy and judged whole, so a rule is stated once. A stored layout that breaks a rule stops the start, naming the file.

Storage, additive (B8): a store part beside the accounts. File store: `<state-file>.layout` (JSON, mode 0600, written whole when a commit
changes it). Postgres: migration `0015_lab_layout.sql` (`may-run`): `lab_cluster`, `lab_rows`, `lab_racks`, `lab_placements`. Backup and
restore carry the file, `export` writes the layout file from the tables, `counts.sql` lists the tables. An older release never reads
them; a coordinator that finds none starts with an empty layout.

Network devices (switches) are part of this model too: `docs/design/network-gear.md`.

## 3. Operator API

New service `Layout` (`layout.proto`), operator token only: `Get`, `PutName`, `AddRow`, `RemoveRow` (`in_use` while it has racks), `PutRack`
(add, resize, move), `RemoveRack` (`in_use` while it holds placements), `Place` (put or move), `Unplace`. Each write takes an optional
reason, is audited first (`layout_name_put`, `layout_row_add`, `layout_row_remove`, `layout_rack_put`, `layout_rack_remove`,
`layout_place`, `layout_unplace`), and is refused whole with nothing changed and no audit line: `overlap`, `out_of_rack`, `unknown_rack`,
`unknown_row`, `unknown_placement`, `in_use`, `capacity`, `invalid_request`, plus the usual `unauthorized`, `forbidden`,
`store_failed`, `audit_unavailable`.

`Enrollment.Approve` gains three optional fields (`rack` 9, `placement_u` 10, `placement_height_u` 11): the placement is made in the same
step as the approval. Both are judged first under the layout's lock, so a placement that cannot be made refuses the approval
(`placement_invalid`, `unknown_rack`, `placement_overlap`, `placement_out_of_rack`; four new values of `EnrollmentRefusal`, 27 to 30) and
nothing changes; the placement is of the inventory entry the approved host id names, else of the host, audited as `layout_place`
with the reason `approval`. A placement the store then cannot write leaves the approval standing, logged: place the host on Home.

Compatibility (B8): only additions: a new file, a new service, three optional fields, four enum values, new tables, a new file beside
the state. Nothing is renumbered or required. The test `crates/hostkeeper-proto/tests/additions_lab_layout.rs` runs the release before on
the new messages (it keeps every byte, and an `ApproveRequest` carrying a placement) and this build on what the release before wrote (an
approval asks for no placement); `hk` gets the verbs from the generated command table and `ui/gen/` from the generator.

## 4. The frame in the code

- `ui/app.js`: `GROUPS` (the menu), `LINKED` (pages with no entry: Home, Host, Console, Package, Switch), `ROUTES` (an old route and the page
  it lands on: `fleet` is `home`; `navigate(old, params)` resolves through it), the frame (side, scrim, top bar, collapse, drawer, theme
  port `prefs.apply`).
- `ui/lab.js`: the model the views share (layout, servers joined with hosts and inventory entries, states, free U for a sled height,
  free slots, breadcrumbs, the words of a refusal). `ui/pages/home.js`: the three levels and the edit mode; `ui/sleds.js` draws the
  sleds and decides the drops, `ui/sledpanels.js` has the edit panels of a picked sled or item, `ui/rackforms.js` the controls on a rack (+ Add sled,
  + Add device and their forms, which keep their inputs across the page's refreshes; the height stepper and the bottom-edge grip),
  `ui/styles/sleds.css` the trays and boxes and `ui/styles/rackforms.css` the rack controls and forms.
  `ui/pages/enrollment.js`: the placement control only; `ui/pages/host.js` also lays out the Host page above.
- `ui/sshpanel.js` is the Remote SSH tab of the Host page (the pin of the host's SSH host keys and the terminal; section 13 of
  `docs/design/ssh-through-coordinator.md`). The terminal is the UI's own, in three modules: `ui/terminal.js` (the model: UTF-8, a grid of
  cells, the cursor, SGR colours mapped to 16, the scroll region, the alternate screen, the modes the page reads), `ui/terminal_render.js`
  (the model as `pre`, `div` and `span` elements with class names, drawn by `ui/styles/terminal.css`) and `ui/terminal_keys.js` (a key or
  a paste as the bytes a shell reads). The socket is the one thing the page is handed that it cannot make: `ctx.openSocket(path,
  handlers, protocols)` is built in `ui/main.js`, the only file that names a WebSocket, and the scan refuses the word in every other file.
- `ui/view.js`: `redraw(element, tree)` (replaces one live element's children, as the terminal draws its screen), the `paste` event,
  `pill`, the `vars` of an element (custom properties), `aria-*`, `draggable`, `tabindex`, and the events the strip and the
  drag use. `ui/app.css` (tokens, frame, components) and `ui/lab.css` (the lab) are two files so that each stays under 1000 lines.
  `ui/styles/forms.css` holds the page-scoped styles of sign-in, Inventory, Host groups and MDM setup (each rule starts with its page's class).

## 5. Tests

- Coordinator: the layout rules (names, heights, numbering, overlap, boundaries U 1 and the top U, capacity, ordering, file round trip,
  a bad file refused by name, records read as strictly), the store (commit before memory, a failing backend), Fake and Postgres
  conformance, backup and restore, export, the operator calls (each answer and audit entry, every refusal with nothing changed, only the
  operator, a failing store or audit, the gRPC status of each refusal), and the approval with a placement (host, inventory entry, every
  refusal leaves the request pending).
- Wire: `additions_lab_layout.rs` above; the real router test serves each `Layout` call to the operator's token over gRPC and the gateway.
- UI (a JavaScript engine against a fake gateway): the shell (menu, wordmark, collapse, drawer, theme, user and sign-out), old routes
  (`fleet`, and Release, Rollout, Holds still open), the lab at each level (floor plan, row, rack, breadcrumbs, empty, gone, failed
  layout, the strip's keys and drag), the edit mode (each call and body, refusals in words, names, pick, click and drag to place, take
  out), the placement on the approval and on the Host page (choices that fit, calls, refusals), and the mounting of custom properties.
  The Remote SSH tab runs against a fake socket the test drives message by message (no clock): the pin state and the pin, the socket's path
  and first message, binary keys and pastes, the drawn screen, every cause in words, a close with no cause, Close; the terminal model, the
  key encoder and the renderer are tested on byte inputs and exact screens. The Console page
  (`crates/hostkeeper-ui-tests/tests/serial_console_page.rs`) runs against a fake socket and a fake terminal the same way, its quiet
  note against ticks the test runs itself.
- Report: `docs/report/hostkeeper.html` draws the shell (wide and narrow, light and dark), the lab at each level and the edit mode, and the
  placement fields of the approval and the Host page; its test checks each UI string against the page modules.

## 6. Decisions

- Placement attached to the inventory entry, not to the enrollment record, so a wipe keeps the place; a host no entry matches carries its own.
- Layout ids are made by the coordinator and never reused while a higher one stands; names are numbers, so there is no free text to validate.
- The approval's placement is judged before the approval is made and made with it; the one gap (the store failing after both were judged)
  leaves the approval and is logged.
- Drag in the edit mode places by the same call as pick-and-click; the HTML5 drag events need no library.
- Packages is not in the menu until its page lands; Release, Rollout and Holds keep their pages and routes until the package page takes them.
