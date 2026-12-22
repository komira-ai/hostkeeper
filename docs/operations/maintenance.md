# Maintenance updates: the notice, Update, Schedule, a halted host, the Mac and Xcode

Every Linux host's daemon reports, in its heartbeat, the security and kernel updates its host has
not taken and whether it needs a restart; a Mac's, its macOS updates and Xcodes. The web UI shows that as a notice; one **Update** button,
or a **Schedule** with choices, then takes each host out of service, updates it, restarts it if it
needs to, checks it and puts it back, one batch of each host group at a time. A failure stops the
run in that group and leaves the failed host out of service until an operator acts. On a Linux
host with hostkeeper's deb or rpm, OS updates come only from this maintenance: apt's unattended
upgrades and needrestart's service restarts are off
([why](https://github.com/komira-ai/hostkeeper/blob/main/packaging/linux/README.md#os-updates-hostkeepers-maintenance-alone)). This page is
how to do each of those things, and what to do when one goes wrong. The design is
[maintenance-updates.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/maintenance-updates.md) (sections 3, 4.2 and 5); the group's
settings are also in [hostgroups.md](hostgroups.md#maintenance); `hk` is [operator-cli.md](../operator-cli.md). What
differs on a Mac (a new Xcode pushed from an operator's Mac, the update account, FileVault, what
device management must not set, major upgrades, a Mac that halts) is in
[The Mac: macOS and Xcode](#the-mac-macos-and-xcode).

Every `Maintenance` call takes the operator's credential only (a token of the tokens file, a stored
API token, or a signed-in session in the UI): a CI token is refused with `forbidden`, no token with
`unauthorized`, and a refused call changes nothing and orders no host. A call that changes
something needs a reason (1 to 256 bytes, no control character), is an entry of the audit log under
the name of the caller, with the reason followed by `run <id>`, and answers that entry. The
commands below reach the coordinator's private listener: `https://<private-listener>` is its
address, `<ca.pem>` the CA its certificate chains to, and `<token-file>` a file holding an operator
token. A refusal prints `refused: <token>` on stderr; the tokens are in [Refusals](#refusals). The
gateway serves each call at `POST /hostkeeper.operator.v1.Maintenance/<Method>`
([gateway.md](../gateway.md)).

## What the notice means

**Where it comes from.** The coordinator discovers no update itself. Each host's daemon looks at
its own host after it starts, then every hour, and again as soon as a maintenance turn of it ends,
and sends what it found in each heartbeat (the feature `maintenance-v1`). A look that failed is
tried again sooner: 5 minutes after it ended, then 10, 20 and 40 minutes after each further failure
in a row, then every hour again; a look that succeeds starts that count again. It reads
`/etc/os-release`, `uname -r`, the kernels under `/lib/modules`, and asks the package manager it
finds (`apt-get`, else `dnf`, else `apk`) what it would upgrade. Two kinds can be due on Linux:

- `linux`: a package update. With the daemon's `--maintenance-linux-scope security` (its default),
  only security updates (apt: an origin ending `-security`; dnf: listed by `dnf updateinfo list --security`) and new kernels (apk names no security origin, so there only kernels); with `all`,
  every update. A new kernel package also needs a restart. Under `security`, apt reports only
  packages the host already has: a package the upgrade would install new (a `linux-image-<version>`,
  a library a newer version of another package needs) is not due, because that scope's apply
  installs nothing new by name. It arrives as a dependency of an installed package the apply
  upgrades (a new kernel image with the upgraded kernel meta-package, `linux-image-generic` on
  Ubuntu, `linux-image-<flavour>` on Debian), and with `all` it is due and installed. So a host
  whose upgrade would only bring new packages, such as an older kernel series' image on a host
  booted from a newer one, has nothing due under `security`.
- `reboot`: a restart the host needs and has not had, with nothing to install: a newer kernel
  installed than the one running (`kernel`), `/run/reboot-required` (`reboot-required`),
  `needrestart -b` saying the kernel is stale (`needrestart`), or `needs-restarting -r`
  (`needs-restarting`).

The packages hostkeeper installs itself (`hostkeeper` and every package the daemon placed) are
never reported due, and a run never moves them: apt holds them (`apt-mark hold`), dnf runs with
`--exclude=<name>`, and apk pins each in `/etc/apk/world` at the version installed.

The scope of the notice is the daemon's flag, a host setting. The scope of what a run installs is
the group's `linux_scope` ([The group's settings](#the-groups-settings)), which the coordinator
sends in the order. Keep the two the same: a group set to `LINUX_SCOPE_ALL` whose daemons run with
the default shows only security updates and kernels as due, and a run then installs every update.

**Where it shows.**

- **Home**, above the alerts: a strip headed "Updates due", one line per host group with due hosts,
  in the coordinator's words ("Updates due on 4 hosts of build"), each with an **Update** button,
  one Reason field for the strip, and **Open Maintenance**; the line for the hosts in no host group
  has no button (update those from the Maintenance page). It is the warning alert `updates_due`
  ([Alerts](#alerts)), and it stands while something is due; it is a notice, never a page.
- **Host page**: under its name, "Due" and a short phrase per item: "kernel update, restart needed"
  (a kernel package, or a newer kernel installed and not running), "restart needed" (any other
  restart it needs), "12 security updates", "3 other updates", and "and 4 more" for items the report
  left out (it lists at most 12). Its **Updates** tab shows the operating system, the running and
  the newest installed kernel, when it booted, the last look and how old it is, and a table of the
  due items (Kind, From, To, Restart, Security, Label); below it, **Update** and the **Schedule**
  form for this host.
- **Maintenance** (in the Manage menu): the fleet's count ("Updates due on 7 hosts in 2 groups"),
  the runs, and a card per host group with its hosts, the due ones first, each with what is due and
  its last look.

**When to distrust it.** A look older than two hours, or one more than five minutes ahead of the
coordinator's clock, is stale: the host page says "stale look" with its age, and an empty list then
does not mean nothing is due. A failed look keeps the last good report and names why
(`look_failed` in the report). A look that finds the package manager's lock held (another
`apt-get`, unattended-upgrades, an operator's `dnf`) tries the run again every 2 seconds for the daemon's
`--package-lock-wait-secs` (300 by default; per run, so dnf's two listings may each wait that
long) and fails only when the lock is still held then, with
`look_failed` starting `apt: the package manager's lock was held for 300s of 300s:` and the
package manager's own line, which names the lock and its holder. A host that shows "no report" runs a daemon without
`maintenance-v1`, or has not sent a heartbeat since the coordinator started; it is never ordered.
The same report, read with `hk`:

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    hosts get --node-id build-03
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    alerts list
```

The host's answer holds `maintenance` (the report: `host`, `due`, `dueLeftOut`, `lookedUnix`,
`lookFailed`, `run`), `maintenanceLookAgeSecs` and `maintenanceStale`.

## What one host's turn does

A run takes its hosts one batch of each group at a time ([Who is taken, and when](#who-is-taken-and-when)).
Each host's turn is the same sequence, run by the host's daemon, which keeps where it is in a run
record (`/var/lib/updater/maintenance/maintenance-record.json`) written before and after each
step, so a crash, a reboot or a newer daemon picks it up where it stopped:

| # | Step | What runs | If it fails |
|---|---|---|---|
| 1 | stage | `hostkeeper maintenance-hook prepare`: refreshes the package lists, takes the package manager's own estimate of the download, checks there are at least twice as many bytes free where it downloads, and downloads only (`apt-get --download-only`, `dnf upgrade --downloadonly`, `apk fetch`). Nothing is installed; the host still serves. The kind `reboot` stages nothing (a restart has nothing to download), so a run of `reboot` alone passes this step without running a program. | deferred: nothing was touched |
| 2 | drain | each installed service whose package names `[hook] drain` and `[hook] resume`, in the order of their names: its `drain` takes it out of service and returns when it has no work (js-agent's cordons the host in the lease server and waits for its leases to end) | exit 75, or the run's drain deadline passing: deferred, each drained service resumed. Anything else: halted |
| 3 | apply | `maintenance-hook cutover`: the upgrade of the order's scope (apt `install --only-upgrade` of the installed security packages and kernels, exactly the apt items reported due, a package not yet installed coming in only as a dependency of one of them; or `dist-upgrade` under `all`, new packages included; keeping existing configuration files; dnf `upgrade --security` then the kernel by name, or `upgrade`; apk the kernel alone, or `upgrade`), then, when the host needs a restart (a newer kernel, `/run/reboot-required`, `needrestart`, `needs-restarting`), `systemctl reboot` (OpenRC's `reboot`). After the restart the daemon sees the new boot id and goes on | halted |
| 4 | check | `maintenance-hook verify`: the host booted again if it had to, runs the newest installed kernel and needs no restart, has nothing of the order's scope still due, and every installed service reports itself healthy | halted |
| 5 | put back | each drained service's `resume`, in the reverse order (js-agent's uncordons) | halted |
| 6 | done | the record is closed; the daemon looks again at once, so the notice clears | |

No step runs `rollback`: an OS update cannot be rolled back. A host whose packages name no `drain`
step is not taken out of service at all: it is staged, updated, restarted if needed and checked
while it serves. A package drains when its manifest names both `[hook] drain` and `[hook] resume`.

While a host is in its turn (from the order that starts it until it is done, deferred or put
back), the coordinator gives it no package update (`busy_elsewhere`); it gets them after its turn.
A host with a package update under way is not started. A run does not count against
`--live-rollouts`. A host in its turn cannot be moved to another group (`HostGroups.Move` is
refused `host_in_maintenance`).

## Update: the one button

**Update** is everything due, now, with the group's batch and drain deadline. It is on the
Home strip (for a group), on a host's Updates tab (for that host), and on the Maintenance page (on
each due host's row, and **Update the group** on each group's card but Unassigned's). Type a
reason, press **Update**, and confirm "Update the due hosts of build? It drains, updates, restarts
if needed, puts back." The page answers "Scheduled run run-1796529600-1: 3 hosts waiting", and
names any host it left out, with why.

It is one `Maintenance.Schedule` with no kinds, no window, no batch and no drain deadline. The same
from the command line, for a group and for one host:

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    maintenance schedule --host-group build --confirm true --reason "kernel security update"
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    maintenance schedule --host-ids build-03 --confirm true --reason "kernel security update"
```

The answer is the run (its `id` is the one every later call names) and its hosts, each `waiting` or
`skipped`.

**Update never takes a group's last host.** A run that would take every host of a group (the one
host of a group of one among them) is refused `last_host`. Update the group with every host due is
therefore refused: use **Schedule** with "Take the group's last host" ticked
(`--take-last-host true`), or update the hosts a few at a time. The group's `min_serving` still
holds: with it at 1, a group of three takes one host while two others serve.

## Schedule: now or a window

**Schedule** is the same run with choices, on a host's Updates tab and on each group's card
(**Schedule...**). Its fields:

- **What**: the kinds due among its hosts, all ticked ("Linux updates", "restart"). With every one
  ticked, the run takes whatever is due on each host when it is stored; untick one to leave it out.
- **Where**: this host, every host of the group, or the hosts ticked (at most 32).
- **When**: now, or in a window, a start and an end typed in your own time zone, which the form
  shows in UTC under them. Before the start no host starts; after the end no host starts, and a
  host already in its turn finishes: a window never cuts a drain.
- **Batch**: how many hosts of each group at once (empty: the group's `batch`).
- **Drain deadline, seconds**: empty is the group's `drain_deadline_secs`; 0 is no deadline.
- **Take the group's last host**: needed to take every host of a group.
- **Reason**, then **Check**, which asks the coordinator without storing anything and shows each
  host it would take and each it would leave out and why, and **Schedule**, which stores the run
  after one confirmation.

From the command line, a run without `--confirm true` is the Check: nothing is stored, no host is
ordered, the answer has no run id, and it is refused exactly as the stored run would be. A window
is in Unix seconds:

```sh no_run
date -u -d '2026-12-05 22:00' +%s
date -u -d '2026-12-06 04:00' +%s
```

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    maintenance schedule --host-group build --kinds linux \
    --window-start-unix 1796508000 --window-end-unix 1796529600 \
    --batch 2 --drain-deadline-secs 7200
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    maintenance schedule --host-group build --kinds linux \
    --window-start-unix 1796508000 --window-end-unix 1796529600 \
    --batch 2 --drain-deadline-secs 7200 --confirm true --reason "Saturday night patch window"
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    maintenance schedule --host-group lab --take-last-host true --confirm true \
    --reason "the lab's one host"
```

A window start needs an end, and the end must come after it; an end alone (the start 0, now) is
taken. A window whose end has passed is refused `window_ended`. A host in a turn of another run, or
still waiting or deferred in another run that has not ended, is refused `host_in_maintenance`:
[Cancel](#cancel) that run first, or leave the host out.

### Who is taken, and when

A run holds the hosts named, or every host of the group, that have something due of its kinds.
A host with nothing due is not in it; a run in which no host would wait is refused `nothing_due`.
A host is listed `skipped`, and never ordered, when its daemon does not announce `maintenance-v1`
("older daemon"), a hold stands on it for a package (`Services.Hold`), or it is excluded from a
package (`Hosts.Exclude`). The others wait, and at each of its heartbeats the coordinator starts a
waiting host only when all of these hold:

- the coordinator is past its quiet start (`--quiet-secs`, 30 seconds by default);
- the run's window is open;
- no host of the same group is halted or not back in the run (other groups go on);
- the host is live, is not held or excluded, is still in the group it was taken in, and has no
  package update under way;
- fewer than the batch (the run's, else the group's `batch`) of the group's hosts are in their turn,
  counted over every run; a host whose turn is done keeps its place until it has sent the group's
  `bake_beats` healthy heartbeats in a row;
- it is next: waiting hosts by node id, then deferred ones, the fewest offers first;
- at least `min_serving` + 1 of the group's hosts are serving (live, no service unhealthy, not in a
  turn), counting the host about to start; with `take_last_host`, never more than the hosts of the
  group the coordinator has heard.

Groups go on in parallel: a run over three groups with batch 2 has up to six hosts in their turn.

### Why a host is left out

A host left out is listed `skipped` with its `skippedBecause`, by the Check, the stored run and
`Get`, and is never ordered. A Mac's three reasons leave out its `macos` alone: its other kinds of
the run (an `xcode` install) still go, and it is listed `skipped` only when `macos` was all its turn
held. `no_maintenance_v1`, `held` and `excluded` are read when the run is stored: a host held or
excluded after that waits instead (the list above). The three Mac reasons are read then and again
at the heartbeat that would start the host, so a Mac whose report changed while it waited is left
out then.

| Reason | When |
|---|---|
| `no_maintenance_v1` | its daemon does not announce `maintenance-v1` ("older daemon") |
| `held` | a hold stands on it for a package (`Services.Hold`) |
| `excluded` | it is excluded from a package (`Hosts.Exclude`) |
| `in_package_update` | never stored by this coordinator: a host with a package update under way waits instead (the list above) |
| `group_changed` | never stored by this coordinator: a host moved to another group while it waited waits instead, and is not started |
| `mdm_conflict` | a Mac reports a device-management setting a run must not run under ([What device management must not set](#what-device-management-must-not-set)) |
| `no_update_account` | a Mac's update account is missing, not an administrator or holds no Secure Token, or its report carries no Mac facts ([The update account](#the-update-account)) |
| `filevault_not_ready` | a Mac does not report FileVault off ([FileVault](#filevault)) |

## How a drain waits

A drain has no deadline unless the run or the group sets one: it waits until each service's
`drain` says it has no work, however long that takes, and nothing stops a job to finish an
update. While a host drains, the run shows it "draining since" the time it started.

With a deadline (the Schedule's drain deadline, or the group's `drain_deadline_secs`), a drain that
has not ended when the deadline passes is ended, every service drained so far is resumed, and the
host is back in service with nothing changed: its turn is `deferred`. The run goes on to the next
host, and offers the deferred one again after the group's other hosts, while the window is open,
once the group's `defer_backoff` has passed since it deferred (300 seconds by default, doubling with
each deferral of its turn, at most 3600). A stage that fails defers the same way. A run with no
window end keeps offering a deferred host; Cancel it to stop.

## Probe: drain, read, put back

A **probe** is a run of the kind `probe`: it takes a Mac out of service the way any turn does, runs
a fixed list of read-only programs on it, keeps what they wrote, and puts the Mac back. It installs,
removes and restarts nothing. It is how the steps of [mac-proof.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/operations/mac-proof.md) that need the Mac
out of builds and a launchd job as root are run: one command from the operator's side, and the drain
and the put back are hostkeeper's (js-agent's `drain` cordons the Mac and waits for its jobs, its
`resume` uncordons it), so no one cordons the Mac by hand and no one runs a harness on it.

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    maintenance schedule --kinds probe --host-ids mac-studio-01 --confirm true \
    --reason "Mac proof: launchd probes"
```

For a Mac that is the only host of its group, add `--take-last-host true` (otherwise `last_host`). It
prints the run, one host waiting (the audit entry shortened here):

```text
{"run":{"id":"run-1796000000-1","state":"MAINTENANCE_STATE_RUNNING","kinds":["MAINTENANCE_KIND_PROBE"],"hostIds":["mac-studio-01"],"reason":"Mac proof: launchd probes","byName":"<operator>","scheduledUnix":"1796000000","hostCount":1},"hosts":[{"hostId":"mac-studio-01","hostGroup":"mac-build","step":"MAINTENANCE_HOST_STEP_WAITING","kinds":["MAINTENANCE_KIND_PROBE"]}],"entry":{"action":"maintenance_schedule","reason":"Mac proof: launchd probes run run-1796000000-1",...}}
```

The Mac's turn is the steps of [What one host's turn does](#what-one-hosts-turn-does) with nothing to
stage or check but the probe: stage (nothing), drain (js-agent cordons the Mac and waits for its
jobs, with no deadline unless the run or the group sets one), apply (the probe), check (the probe
was kept), put back (js-agent uncordons it), done. The probe's programs run in the launchd job the
daemon starts for the hook's `cutover`, in the System domain, as root, each by its absolute path
with an empty environment and no standard input, exactly as the Mac's update steps run theirs:

| Step | Program | Shows |
|---|---|---|
| `console` | `/usr/bin/stat -f %Su /dev/console` | who owns the console: `root` with nobody logged in |
| `who` | `/usr/bin/who` | the sessions; empty with nobody logged in |
| `id` | `/usr/bin/id` | who the hook runs as |
| `managername` | `/bin/launchctl managername` | the launchd domain: `System` |
| `env` | `/usr/bin/env` | the environment the hook gives its programs: empty |
| `sw_vers` | `/usr/bin/sw_vers` | the macOS it ran on |
| `fdesetup_status` | `/usr/bin/fdesetup status` | FileVault, as the update path reads it |
| `fdesetup_supportsauthrestart` | `/usr/bin/fdesetup supportsauthrestart` | the authenticated restart, as the update path reads it |

Read the run until the Mac is done, then the probe, which the Mac's next heartbeat carries in its
maintenance report and keeps there until its next probe:

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    maintenance get --run-id run-1796000000-1
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    --response-file probe-host.json hosts get --node-id mac-studio-01
jq '(.host // .).maintenance.probe' probe-host.json
```

```text
{"runId":"run-1796000000-1","probedUnix":"1796000300","steps":[{"name":"console","exitCode":0,"output":"root"},{"name":"who","exitCode":0},{"name":"id","exitCode":0,"output":"uid=0(root) gid=0(wheel) groups=0(wheel),..."},{"name":"managername","exitCode":0,"output":"System"},{"name":"env","exitCode":0},{"name":"sw_vers","exitCode":0,"output":"ProductName:\t\tmacOS; ProductVersion:\t\t27.2.1; BuildVersion:\t\t26B131"},{"name":"fdesetup_status","exitCode":0,"output":"FileVault is Off."},{"name":"fdesetup_supportsauthrestart","exitCode":0,"output":"true"}]}
```

Each step keeps its exit code (absent when the program did not exit by itself: it did not start, or
was killed after 60 seconds), and its output: the non-empty lines of its standard output, then of
its standard error, trimmed and joined by `; `, at most 128 bytes (`cut` is true when it was
longer). An empty output is left out of the JSON. A program that fails is a result, not a failure:
the probe goes on to the next. The turn halts only when the probe could not be kept
(`apply probe: exit 1, probe_unwritten: ...`) or the check does not find it (`check: exit 1, probe_missing: ...`); the Mac then stays cordoned until **Put back**, as any halted host does.

The rules of a probe run:

- `--kinds probe` is given alone and with `--host-ids`; with another kind or with `--host-group`
  it is refused `invalid_request`. The Update button and a run that names no kind never take it.
- A host is in the run only when its daemon lists `probe` in its report's `on_demand`: a Mac whose
  daemon is of a release that has it. Any other host named is not in the run, as a host with
  nothing due is not, and a run that holds none is refused `nothing_due`. A host whose daemon does
  not announce `maintenance-v1` is listed `skipped` (`no_maintenance_v1`).
- Everything else is a run's: `last_host` (`--take-last-host true` for the one Mac of a group),
  `min_serving`, the batch, a window, the drain deadline, Cancel, Retry and Put back, the audit
  entries and the alerts.

## Probe: check an Xcode archive

A probe run can check an archive of the Xcode store on a Mac, in place of its reads: what `hk xcode add` and `hk xcode verify` do from a box that is not a Mac
([Bringing in a new Xcode](#bringing-in-a-new-xcode)). The run names the archive by its SHA-256:

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    maintenance schedule --kinds probe --host-ids mac-studio-01 --xcode-sha256 <sha256> \
    --take-last-host true --confirm true --reason "check Xcode 27.2"
```

- **The rules** are a probe run's, plus these. `--xcode-sha256` is 64 lower-case hex characters and
  names an archive the store holds; with another kind, or naming one it does not hold, the run is
  refused `invalid_request`. A Mac is in the run only when its group keeps Xcode (`xcode_keep` 1
  or more), since only such a Mac may read the store; a run left with none is refused
  `nothing_due`. The run's `xcodeSha256` names the archive.
- **Stage, while the Mac serves**: the Mac fetches the archive from the store into
  `/Applications/.hostkeeper-check` (made again, root's alone, mode 0700) and checks its size and
  SHA-256 against the store's record, and that it is not an Apple Encrypted Archive. The volume
  must have four times the archive's size free: the archive and its expansion. A stage that fails
  defers the turn with its reason (`free_space_short`, `xcode_not_in_store`, `xcode_fetch_failed`,
  `xcode_archive_mismatch`, `xcode_archive_encrypted`, `xcode_staging_failed`), and nothing was
  drained. A run with no window end offers a deferred host again; `hk xcode add` cancels it.
- **Apply, on the drained Mac**: the probe's steps are the checks of the Mac's own Xcode stage, run
  the same way (as root, by absolute path, with only `PATH` in their environment), each kept as a
  step of the probe. They stop at the first that fails, and `verdict` is always last:

| Step | What | Fails |
|---|---|---|
| `sw_vers` | `/usr/bin/sw_vers` | never: recorded |
| `uname` | `/usr/bin/uname -sm` | never: recorded |
| `pkgutil` | `/usr/sbin/pkgutil --check-signature` on the archive; its output is `signed Apple Software, its chain ending at Apple Root CA` when it is Apple's own signature | `xcode_archive_not_apple` |
| `xip` | `/usr/bin/xip --expand` of the archive | `xcode_expand_failed` |
| `app` | the apps the expansion made, by name | `xcode_expand_failed`, unless exactly one |
| `version` | the app's version and build, from its `Contents/version.plist` | `xcode_build_mismatch` when it is missing or not the store's |
| `codesign` | `/usr/bin/codesign --verify --deep --strict` on the app | `xcode_signature_invalid` |
| `verdict` | `pass` (exit code 0); `<reason>: <detail>` (exit code 1) for an archive that fails; `xcode_check_unfinished: ...`, `free_space_short: ...` or `xcode_staging_failed: ...` (no exit code) when a program could not start or was killed at its deadline, the volume lacks room for the expansion, or the check's files could not be read or written | |

  Before `xip` the volume must still have three times the archive's size free; short of it (the
  drain may have filled it), the verdict is `free_space_short: ...` with no exit code, since it is
  the Mac's lack and not the archive's. A `version.plist` that cannot be read is
  `xcode_staging_failed: ...` with no exit code for the same reason. Then the Mac removes
  `/Applications/.hostkeeper-check` and everything in it, and the turn goes on as a probe's:
  check, put back, done. Nothing is installed, moved into `/Applications` or selected. A run that
  ends between the stage and the apply (cancelled, its drain deferred) leaves the archive there
  until the Mac's next probe, which removes it first.
  A daemon of a release before this one makes its reads instead, with no `verdict` step: `hk` says
  the archive was not checked.

## Reading a run

The Maintenance page's **Runs** lists the last ten runs, read again every 10 seconds: each with its
id, state, where, window, batch, reason and who scheduled it, "halted in: build" when a group of it
is halted, and a row per host with its group, step and since when. From the command line:

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    maintenance list --states running --states halted
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    maintenance get --run-id run-1796529600-1
```

`List` answers the newest runs first, without their hosts; `Get` one run with each host's `step`,
`sinceUnix`, the kinds of its turn (`kinds`), the kinds applied so far (`applied`), why it was
skipped (`skippedBecause`) and, for a halted or deferred host, its daemon's `reason`. The
coordinator keeps the newest 256 runs; the audit log keeps every entry (`hk audit list --action maintenance_step` and the run's `maintenance_schedule`, `maintenance_start`, `maintenance_cancel`,
`maintenance_retry_host` and `maintenance_put_back`).

### A run's states

| State | Means |
|---|---|
| `scheduled` | its window has not opened; no host has started |
| `running` | hosts are being taken, a batch of each group at a time |
| `halted` | a host of at least one group (`haltedGroups`) is halted or not back: no further host of that group starts, and the run goes on in its other groups |
| `done` | every host's turn has ended |
| `cancelled` | an operator cancelled it |
| `window_ended` | its window ended with hosts not reached |

### A host's steps

| Step | Means |
|---|---|
| `waiting` | in the run, not started: its batch place, the window or the serving count holds it |
| `staging` | downloading the update while it still serves |
| `refused` | ordered, and its daemon refuses the order: the reason is the daemon's refusal and its words, such as `release_unreadable: hello: the manifest cannot be read: ...`; the order is sent again at each heartbeat, and the turn goes on from the heartbeat whose daemon takes it. It holds its batch place and is ordered no package. A daemon from before this step never reports a refusal, and its turn stays `staging` |
| `draining` | its services' `drain` steps run |
| `applying` | the update is being installed |
| `rebooting` | it is restarting, for a kind that needs it |
| `checking` | the hook's `verify` runs |
| `putting_back` | the drained services' `resume` steps run |
| `done` | back in service, updated, or put back by an operator |
| `deferred` | staging failed or the drain deadline passed; back in service with nothing changed, offered again later |
| `halted` | a step from drain on failed; it stays out of service until an operator acts ([A halted host](#a-halted-host)) |
| `not_back` | it was restarting and stayed silent past the group's `return_secs` |
| `not_reached` | not started before the run was cancelled or its window ended |
| `skipped` | left out of the run, with why; never ordered |

A halted or deferred host's reason is its daemon's: the step, the exit, and the hook's reason when
it gave one, such as `check: exit 1, kernel_not_newest: the host runs kernel 6.8.0-45-generic, and 6.8.0-49-generic is installed` or `stage: exit 75, free_space_short: /var/cache/apt/archives has 41943040 bytes free; the download of 73400320 bytes needs 146800640`. The step is `stage`,
`drain <service>`, `apply <kind>`, `check` or `resume <service>`. The hook's reasons:

- stage (always deferred): `free_space_short`, `package_manager_busy` (the package manager's lock
  was held for 300 seconds), `stage_listing_failed`, `stage_download_failed`, `stage_dir_failed`,
  `no_package_manager`, `own_packages_unreadable`, `linux_scope_invalid`, `unsupported_kind`;
- apply: `install_failed` (names the program, its exit and its first line of error output),
  `reboot_check_failed`, `kernel_unreadable`, `reboot_failed`, `boot_id_unreadable`,
  `run_record_failed`, and the stage's `no_package_manager`, `own_packages_unreadable` and
  `linux_scope_invalid` should the host change between the two;
- check: `kernel_not_newest`, `reboot_needed`, `update_due`, `service_unhealthy`, `not_applied`,
  `not_rebooted`, `facts_unreadable`, `health_unreadable`, `boot_id_unreadable`,
  `run_record_failed`;
- a service's own `drain` or `resume`: its exit code alone.

## A halted host

A step from drain on that fails (other than a drain that defers) halts the host. Nothing after it runs: no `resume` runs, so **every
service drained so far stays out of service**, and nothing is rolled back, so whatever the apply
installed stays installed. That is on purpose: the host failed in the middle of a change, and
putting it back to work is a person's call. js-agent's cordon lasts across the host's restarts and
daemon restarts until its `resume` runs (js-agent keeps it with a file in its own state directory,
komira-ai/jobscheduler). The halted record is not resumed when the daemon restarts either.

The run halts in that group: the host keeps its batch place, no further host of the group starts,
and the critical alert `maintenance_halted` stands ([Alerts](#alerts)). The run goes on in its
other groups.

**Read why.** The run's row says "halted: " and the reason; the alert carries it too. Fix the cause
on the host if it is one you can fix, then choose:

### Retry

Runs the turn again from the step that failed: the same drain, the same apply, the check, or the
same resume, then on to the end. In the UI, type the run's Reason and press **Retry** on the host's
row ("Retry build-03 from the step that failed? It is drained again if needed and the update goes
on.").

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    maintenance retry-host --run-id run-1796529600-1 --host-id build-03 \
    --reason "freed /var, the install can go on"
```

Use it when the cause is gone: a package mirror that was down (`install_failed`), a service that
was still starting when the check ran (`service_unhealthy`: the check reads each service's health
once, right after the restart, so wait until `hk hosts get` shows it healthy), a drain whose
service has been fixed. Retry is refused `run_ended` once the run has ended: put the host back
instead.

### Put back

Runs every drained service's `resume`, in the reverse order, and ends the host's turn as done,
leaving the update as far as it got (the run's `applied` says which kinds were). The run goes on in
the group. In the UI, **Put back** ("Put build-03 back? Its drained services' resume runs, the
update stays as far as it got, and the run goes on."):

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    maintenance put-back --run-id run-1796529600-1 --host-id build-03 \
    --reason "back to work; the kernel update waits for next week"
```

Use it when the host should serve again before the cause is understood, or when a Retry cannot
succeed (a check that fails `update_due` for a package the mirror will not have until later). Put
back is taken in a run that has ended, too, for a host still halted in it. The host's due items
stay due, and a later run updates it.

The reason is required, for every turn: it is the put back's notes, what was done. A Put back with
none, or only blank, is refused `notes_required`. The coordinator also writes it to the host's
hardware event log (`hk hardware log --host-id build-03`) as a `note` record by the operator,
`put_back <run id>`, its message the reason cut to 120 bytes, so the host's history says why it went
back into service. A note the log refuses is logged by the coordinator; the put back stands, and its
audit entry holds the reason.

Neither call reaches the host at once. Each stores the act, and the coordinator sends it at each of
the host's heartbeats until the daemon reports the turn at another step; the answer still shows
the host `halted`, and the alert adds "a retry is sent to its daemon" (or "a put back"). Watch the
run with `hk maintenance get`; the alert clears once the daemon reports the new step. Calling again
while the host is still halted replaces the act. Both are refused `not_halted` for a host that is
not halted (a host not back among them) and `not_in_run` for a host the run does not hold; a
repair turn that never drained is the one exception ([A repair turn that never
drained](#a-repair-turn-that-never-drained)).

### Cancel

Stops the run: no host starts from now on, a host in its turn finishes it, and the hosts that had
not started end as not reached. A halted host stays halted, and out of service, until it is put
back; Cancel does not release it. In the UI, **Cancel** on the run ("Cancel run run-1796529600-1?
No new host starts; a host in its turn finishes.").

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    maintenance cancel --run-id run-1796529600-1 --reason "change freeze until Monday"
```

There is no pause: a pause is a Cancel and, later, a new Schedule. A run that has ended is refused
`run_ended`.

### A host that is not back

A host the coordinator stores `rebooting` and that stays silent for its group's `return_secs` (1200
seconds for a Linux host by default, 3600 for a Mac: [A Mac that halts](#a-mac-that-halts)) is stored `not_back`, and the critical alert
`maintenance_not_back` stands. It is still out of service (no `resume` has run), and no further host
of its group starts. There is no Retry or Put back for it: its turn goes on by itself when its
daemon reports again. Look at the machine: open its Console (Serial over LAN) with the **Console**
button of its server's row in Home's List view, and see whether it is stuck at the firmware, the boot loader or a kernel that
does not boot. Once it reports, the turn goes on (to the check), and a failure there halts it as
above. While a host is stored rebooting or not back, the coordinator raises no `silent_host` for
it.

### A host cordoned for repair

A host with bad hardware is taken out of service by the coordinator itself, with no person in the
loop ([host-health-alerts.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/host-health-alerts.md) section 6). Its alert cordons when it
is a critical `hardware_fault`, a `capacity_regressed` of memory, CPUs or disks, or a critical
`storage_failing` of a disk. The coordinator then stores a run of its own: the one kind `repair` on
the one host, by `coordinator`, its reason `repair: <alert kind> <finding>` (audited
`maintenance_schedule`), with no window, no batch and no drain deadline, and writes a `note` to the
host's hardware log. A second such alert of the host joins the run's reason. From then on the host is
offered no other run's turn, and from the order of its repair turn on it is ordered no package
(`hk hosts get` shows `cordoned_for_repair` for each).

Cooling is judged by temperature, not by fan speed. A CPU's thermal trip (`cpu_thermal_trip`) is
critical and cordons its host. A sensor at its critical temperature (`thermal_critical`) and a fan
past any of its BMC's thresholds, of any level (`fan_threshold`), are warnings: shown on the host's
**Hardware** tab, never a cordon. A board's factory fan limits often sit at the idle speed of its
slower fans, so a fan below them is no sign of a failure, and a fan that has really stopped shows
up as heat. A `fan_failed` record a daemon of an earlier release stored at critical counts as a
warning too.

The turn starts at the host's next heartbeat, whatever its group's batch and `min_serving`, once
the host runs no package update and its daemon lists `repair` among the kinds it runs on demand
(`MaintenanceReport.on_demand`, which every daemon that knows the kind sends). Until then it waits
at `waiting`: a host that is silent, or whose daemon is older than the kind, is not ordered the
repair and is not cordoned, so it still takes the package updates of its group, hostkeeper's own
among them, after which its daemon lists the kind and the turn starts. Its daemon runs each
drained service's `drain`, as in any turn, and then holds the host halted with the reason
`held_for_repair`: nothing is applied and nothing resumes. The alert `maintenance_halted` says the
host is cordoned for repair. A drain that fails or defers halts it too, under its own reason.

Repair the host, then put it back as in [Put back](#put-back), with the repair run's id
(`hk maintenance list` shows it, by `coordinator`) and notes on what was done as the reason, such
as "replaced DIMM D1; memtest clean". Its drained services resume, the turn ends done, and the
host is ordered again. A repair run is neither retried nor cancelled: both are refused
`repair_run`. Putting a host back while its alert still stands is allowed (the alert may be
wrong; say so in the notes): that alert does not cordon it again, and a new fault does.

On the console ([ui-serving.md](../ui-serving.md)): Home's banner names the host while its alert is
critical and not acknowledged, and its server carries the badges `critical` and `cordoned for repair`. Open its page's **Hardware** tab: it shows the repair run, its reason and where the turn
stands, the open hardware alerts with the records of the host's log they come from, and the log
itself (filter it by part and severity; unfold a record for the line its source printed). While the
host is being repaired, **Acknowledge** its alert with notes on what is being done ("DIMM D1 ordered,
host stays cordoned"): it leaves the banner until the host boots again or the alert gets worse. Once
the turn is `halted`, write what was repaired in the Put back notes box and press **Put back**; it asks
first, and says so when a hardware alert still stands. When the host's capacity changed on purpose (a
DIMM taken out for good), **Re-baseline** it, with notes, so the smaller capacity is its baseline. None
of the three sends empty notes, and each note is kept in the host's hardware log.

#### A repair turn that never drained

A repair turn that has not drained (`waiting`, `staging`, or `refused`: its daemon refuses the
order, such as `invalid_order` from a daemon that does not know the kind, or `release_unreadable`
from one that cannot read a package's manifest) ends by a put back too, with notes, the same
command as above:

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    maintenance put-back --run-id run-1796529600-2 --host-id build-03 \
    --reason "the daemon refused the repair; the host was not drained"
```

The coordinator ends the turn at once: `done`, with the reason `put back before it drained`, and
the cordon ends with it (the host is ordered packages again). Nothing is sent to the host, since
it drained nothing; no `resume` runs. The put back is audited and its notes go to the host's
hardware log as for any put back. Should the daemon still take the order it was sent (a refusal
that passed, such as `busy`), the turn goes on from the step it reports, the host is cordoned
again, and the put back is sent once the daemon holds it halted. In the UI the repair run's row
and the host's **Hardware** tab offer **Put back** for such a turn, and ask first. Put back of a
turn of any other run that is not halted is still refused `not_halted`. The alert that cordoned
the host does not cordon it again while it stands; a new fault does.

A daemon that refused every turn `release_unreadable` for a package from before `target.json` (its
version holds a `manifest.toml` and no `target.json`) passes it over once updated, as long as that
manifest names no `drain` and no `resume`; it logs `maintenance: <service> is not drained: ...`
and leaves the package's files as they are. Uninstall such a package to be rid of it.

## The Mac: macOS and Xcode

A Mac takes the same run as a Linux host: the same Update and Schedule, batch, `min_serving`,
window, drain, halt, Retry, Put back and Cancel. What differs is what is due, who authorises the
install, and what an operator does by hand: push each new Xcode from their own Mac, give each Mac
an update account, keep FileVault off, and keep device management away from software updates.
The design is [maintenance-updates.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/maintenance-updates.md), sections 2, 5.5 and 5.8;
the daemon's side is in [macos.md](../macos.md) (Maintenance facts). None of the Mac path has run on
a farm Mac yet: its proof is [mac-proof.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/operations/mac-proof.md), and its results go into the design's
section 10. Read [Not built yet](#not-built-yet) before the first Mac run. The farm Macs' standing
policy, their schedule and their first macOS update through a run are
[maintenance-first-mac-run.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/operations/maintenance-first-mac-run.md).

### What is due on a Mac

A Mac's daemon looks as a Linux host's does (after a start, hourly, and sooner after a failed look)
and reports, besides what is due, the facts a run needs: FileVault's state and whether it can
restart authenticated, the free bytes of the data volume, the Command Line Tools, each Xcode in
`/Applications` (version, build, path, whether `xcode-select` names it), its update account, and
the device-management settings it found. The host's Updates tab shows them ("FileVault", "Restart
without unlock (authrestart)", "Free on the data volume", "Update account", "Device-management
conflicts" and the Xcode table); `hk hosts get` holds them under `maintenance.mac`
(`filevault`, `authrestartSupported`, `dataFreeBytes`, `commandLineTools`, `updateAccount`,
`mdmConflicts`) and the Xcodes in `maintenance.xcodes`.

- `macos`: an update `softwareupdate --list` offers whose title starts `macOS` and whose major
  version is the one running ("macOS 26.1 to 26.2, restart"). A newer major is due only under
  [Major macOS upgrades](#major-macos-upgrades-macos_major).
- `xcode`: decided by the coordinator, never by the Mac, from the Mac's group and the store: one of
  the newest `xcode_keep` releases the store holds is not installed as `Xcode-<version>.app` with
  its build, or `xcode-select` does not name the group's default
  ([The private store](#the-private-store-xcode_keep-and-xcode_default)). A newer Xcode becomes
  due only once it is pushed to the store.

### A Mac's turn

The steps of [What one host's turn does](#what-one-hosts-turn-does), for `macos`:

| # | Step | What runs on the Mac | If it fails |
|---|---|---|---|
| 1 | stage | `softwareupdate --list`, at least twice the download's bytes free on `/System/Volumes/Data`, then `softwareupdate --download <label>` (a major upgrade: `softwareupdate --fetch-full-installer --full-installer-version <version>`) | deferred |
| 2 | drain | as on Linux: js-agent cordons the Mac and waits for its leases to end | as on Linux |
| 3 | apply | `cutover` reads the update account's file and FileVault's state, picks the newest update of the running major (or the installer of a major upgrade), and writes that choice to `macos-install.json` beside the run record (`/var/lib/updater/maintenance/`); the daemon records the restart under way, then runs `softwareupdate --install <label> --agree-to-license --restart --user <account> --stdinpass` (a major upgrade: the installer's `startosinstall --agreetolicense --nointeraction --user <account> --stdinpass`), the password on the program's standard input alone. The Mac restarts itself | halted |
| 4 | check | `verify`: `sw_vers` reports the build chosen, and, for a major upgrade, the installer app is removed | halted |
| 5 | put back | as on Linux | halted |

A run with both `macos` and `xcode` installs macOS first, restarts, then installs Xcode in the same
turn. Xcode alone needs no restart. A Mac's `return_secs` defaults to 3600 seconds: an install can
take most of an hour after the restart starts.

### Bringing in a new Xcode

The coordinator reads the list of Xcode releases once a day (`--xcode-feed-url`). When the list holds
a release, not a beta and not a release candidate, newer than any its store holds, it raises the
warning alert `xcode_release_waiting`. Its message names the version, the build, the macOS it
requires and the command to run. That is the prompt; nothing downloads Xcode by itself.

An operator brings it in from **their own Mac**, the one signed in to the organisation's Apple
developer account (the shared engineering account; its address is in the private operator runbook,
not here). On that Mac, with `xcodes` installed and the settings file written once
(`hk settings init --endpoint <private-listener> --ca-file <ca.pem> --token-file <token-file>`, an
operator token in a private file):

```sh no_run
hk xcode add 27.2
```

or, with an archive downloaded in a browser from Apple's developer site, `hk xcode add` alone takes
the newest `Xcode_*.xip` in `~/Downloads`, and a path names one:

```sh no_run
hk xcode add ~/Downloads/Xcode_27.2.xip
```

- **The two-factor code goes to a person.** `xcodes` signs in with the session it keeps in that
  Mac's Keychain, and asks for a code at the terminal only when Apple has ended the session. The
  code arrives on the account's trusted device; whoever holds it types it at the prompt. hostkeeper
  never holds the Apple Account, its password or its session, and no farm Mac signs in to Apple:
  everything a farm Mac does with the archive runs as root with no Apple sign-in. This is why
  `hk xcode add` takes `--token-file` only: standard input is the terminal `xcodes` prompts on.
- **What it checks before it uploads**: the archive's kind (an `.xip`), what the store holds (an
  archive it holds already ends the run with exit 0), Apple's own signature on the archive (`pkgutil --check-signature`, status `signed Apple Software`, a chain ending at Apple Root CA), then the
  version and build inside it (for a version given, they must be it) and `codesign` on the expanded
  app. A failed check uploads nothing. The expansion that reads them needs three times the archive's
  size free beside it, and is skipped when a record of an earlier run of the same bytes says what
  they are. The upload shows its progress on stderr.
- **The upload** is the archive unmodified, with the operator token as the bearer and nowhere
  else. The coordinator answers before the body is sent when it would refuse it (`not_listed`: the
  list has no such release; `already_held`; `not_kept`: older than the releases the store keeps, so
it would be removed at once),
  and stores it only when its SHA-256 matches. A second build of a version the store holds is
  answered `xcode_version_taken` and raises the alert of that name; remove the held archive first
  to switch builds. Each code, its status and the exit codes are in
  [xcode-releases.md](xcode-releases.md#adding-a-release-from-your-mac-hk-xcode-add).

**From a box that is not a Mac.** On an operator's Linux box, with an archive downloaded there in
a browser into `~/Downloads`, the same command brings it in. Linux has no `pkgutil`, `xip` or
`codesign`, so the checks run on a farm Mac instead, which `hk` names with `--mac <node-id>`, or
`xcode_mac` in the settings file:

```sh no_run
hk xcode add --mac mac-studio-01
```

- **Before the upload**, `hk` checks what it can on Linux: the archive's kind and what the store
  holds, as on a Mac. It reads the version from the archive's name (`Xcode_<version>.xip`) and
  takes the build the coordinator lists for that release as waiting. A release the coordinator
  does not list as waiting is refused before a byte is sent, since Linux cannot read the build
  from the archive. `hk` downloads nothing on Linux: a version with no archive in `~/Downloads`
  ends saying to download it in a browser.
- **The upload** is the same, with the same resume.
- **Then the checks, on the Mac named**: one probe run that checks the stored archive
  ([Probe: check an Xcode archive](#probe-check-an-xcode-archive)). `hk` schedules it, follows it
  to its end and writes the record of what the Mac found (`~/.hostkeeper/xcode/<sha256>.json`, the
  record of `hk xcode verify`). An archive that fails a check is removed from the store
  (`refused: ...`, exit 1). A check that could not run (the Mac is short of space, its
  hostkeeper is older) leaves the archive stored, unchecked, and says so (exit 1); a run the
  coordinator refuses (the Mac is in another run, `host_in_maintenance`; it cannot check,
  `nothing_due`) leaves it the same way and exits as a refused call does (2).
  `hk xcode verify --mac <node-id> <archive>` checks it again.
- **Nothing installs.** The check fetches the archive into a directory of its own, removes
  everything it made before the Mac is put back, and leaves `/Applications` and the Mac's Xcodes
  as they were. Every Mac still checks the archive in its stage before it installs it (below).

This is how the Mac proof's owner session brings its archive in
([mac-proof-owner-session.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/operations/mac-proof-owner-session.md), step 1).

The alert clears when the store holds the release. Check with:

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> xcode list
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> alerts list
```

`xcode list` names the archives held, newest first, how many releases the store keeps, and the
release still waiting, if any.

**Then install it.** Once the store holds it, `xcode` is due on each Mac of a group whose
`xcode_keep` is at least 1 and that lacks it: the Mac counts toward its group's `updates_due`, and
its host page lists it. **Update** the group, or **Schedule** it in a window with only "Xcode"
ticked (`--kinds xcode`). Update takes every kind due, so a Mac that is also due macOS installs
that first; a run of `--kinds xcode` installs the Xcode alone and leaves macOS as it is. While the
store's directory cannot be read, no Mac is shown due an Xcode and a turn with `xcode` waits.
`hk xcode add` ends with this list for the release it stored, and the `hk maintenance schedule`
line that stores the run for each group no run takes yet ([xcode-releases.md](xcode-releases.md)).
To take the farm Macs one at a time, each in a run of its own that is followed to its end, the
owner runs the held script [held/xcode-install.sh](https://github.com/komira-ai/hostkeeper/blob/main/docs/operations/held/xcode-install.sh) ([held/](https://github.com/komira-ai/hostkeeper/blob/main/docs/operations/held/README.md)).
While builds do not name their Xcode ([Not built yet](#not-built-yet)), a group that keeps Xcode
without moving its builds sets `xcode_default` to a version the store keeps no release of (`0`,
[held/xcode-keep.sh](https://github.com/komira-ai/hostkeeper/blob/main/docs/operations/held/xcode-keep.sh)): each turn then installs `Xcode-<version>.app` and leaves
`xcode-select`, and so the toolchain of every build that names no Xcode, as it is (the first launch
still installs the packages every Xcode shares). Such a group cannot yet remove an
older release: a turn that would is refused in its apply (`xcode_order_invalid`), so the held script
refuses it first.

### The private store, `xcode_keep` and `xcode_default`

The store is the coordinator's `--xcode-dir`: each archive kept exactly as Apple ships it, never
public, read only by a Mac of a group whose `xcode_keep` is at least 1, over its host certificate
([xcode-releases.md](xcode-releases.md)). It keeps as many of the newest releases as the largest
`xcode_keep` of any group (at least one) and removes older ones once a day and after each upload,
each removal audited `xcode_remove`. To remove one by hand (a wrong build, or to switch builds):

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    xcode remove --sha256 <sha256> --reason "switch Xcode 27.2 to the other build"
```

Refused `no_store` without `--xcode-dir`, `unknown_archive` for a SHA-256 it does not hold.

A group's two Xcode keys ([The group's settings](#the-groups-settings)):

- `xcode_keep` (0 to 4): how many of the newest releases each of its Macs keeps side by side, as
  `/Applications/Xcode-<version>.app`. 0, the default, leaves Xcode alone and lets no Mac of the
  group read the store. 2 is the latest and the one before.
- `xcode_default`: the Xcode `xcode-select` points at, `latest` (the default, the newest kept
  release) or a version (`27.1`), which needs an `xcode_keep` of at least 1; a version the store
  keeps no release of leaves `xcode-select` as it is. Builds are not to lean on it: the design has
  each action name its Xcode by build, which js-agent and kbf do not do yet ([Not built
  yet](#not-built-yet)).

The `maintain` order of a Mac's turn with `xcode` carries the kept releases (version, build, size
and SHA-256), the versions to remove (each installed as `Xcode-<version>.app` and older than every
kept release) and the default. The turn stages each release it lacks while the Mac still
serves (fetched from the store, its size and SHA-256 checked, Apple's own signature checked with
`pkgutil --check-signature` as `xcode-push` checks it, expanded with `xip --expand` in
`/Applications/.hostkeeper-staging/`, its build and code signature checked); then, drained, moves
it to `/Applications/Xcode-<version>.app`, accepts the licence, runs the first launch, points
`xcode-select` at the default, and removes the releases older than the group keeps. An Xcode whose
directory is not `Xcode-<version>.app` (one a person or the App Store put there) is never removed.
A stage that fails defers (`xcode_order_invalid`, `xcode_installed_unreadable`,
`free_space_unreadable`, `free_space_short`, `xcode_not_in_store`, `xcode_fetch_failed`,
`xcode_archive_mismatch`, `xcode_archive_encrypted`, `xcode_archive_not_apple`, `xcode_expand_failed`, `xcode_build_mismatch`,
`xcode_signature_invalid`, `xcode_staging_failed`); an apply or a check that fails halts
(`xcode_order_invalid`, `xcode_installed_unreadable`, `xcode_build_mismatch`, `xcode_not_staged`,
`xcode_install_taken`, `xcode_move_failed`, `xcode_license_failed`,
`xcode_first_launch_failed`, `xcode_select_failed`, `xcode_remove_failed`, `xcode_missing`,
`xcode_version_failed`, `xcode_license_not_accepted`, `xcode_default_wrong`).

### The update account

Apple silicon installs a macOS update only with a volume owner's authorisation: an administrator
holding a Secure Token. Root is not one. So each Mac has a dedicated local account, `hkupdate`,
whose name and password the daemon passes to `softwareupdate` or `startosinstall`, the password on
the program's standard input only.

- **Made by the bootstrap and the daemon.** The bootstrap writes the account's name and password to
  `/Library/Application Support/hostkeeper/update-account` (root's, mode 0600; two lines,
  `name=<name>` and `password=<password>`), before hostkeeper is installed. At every start, a Mac's
  daemon reads that file and, only for what is not so already: makes the account an administrator
  (`sysadminctl -addUser <name> -password - -admin`), hides it (`IsHidden 1`), sets its shell to
  `/usr/bin/false`, takes it out of `com.apple.access_ssh`, and gives it a Secure Token
  (`sysadminctl -secureTokenOn`) with the administrator made at Setup Assistant, whose name and
  password it reads from the bootstrap's settings for that call alone and keeps nowhere. Each
  password goes on standard input, never in an argument. A start whose making fails logs one line,
  `update_account: <why>; the start goes on, and the next start tries again`.
- **Hidden, no shell, no SSH**, so it is not the account operator keys go to and nobody logs in
  with it.
- **Root-only file.** The daemon refuses a file that is a link, not root's, or not mode 0600: the
  look then fails naming it (`look_failed`), and a `macos` turn halts `update_account_refused`.
- **The threat model, plainly.** The account is a local administrator: its password is root on that
  Mac for anyone who learns it, and on every Mac if they share it. That is accepted: the password is
  not treated as a secret (no vault, no escrow), and may be the same on every Mac. The file's mode,
  the hidden account and its lack of a shell and of SSH limit who can use it, and nothing more.
  What guards the install is hostkeeper's own authorisation: the daemon runs it only for a
  `maintain` order, which the coordinator sends to an enrolled host over mutual TLS, for a run an
  operator scheduled and the audit log names. Never commit the settings that hold these passwords.
  It is not shown yet what mode macOS gives the managed-preferences file that carries them.

### The update account's keys

The bootstrap's settings carry four keys beside the farm values, all four or none
([mac-bootstrap.md](mac-bootstrap.md)):

| Key | What |
|---|---|
| `update_account_name` | the update account's name, `hkupdate` |
| `update_account_password` | its password: not empty, no line break |
| `admin_name` | the administrator made at Setup Assistant, which holds a Secure Token; not the update account |
| `admin_password` | that administrator's password, used for the Secure Token grant and never written |

A name is ASCII letters, digits, `_`, `.` and `-`, not starting with `-`. A source that holds some
but not all four is refused, naming the first missing, and nothing is installed.

### Setting up the update account on a new Mac

1. Put the four keys in the Blueprint's managed preferences `dev.hostkeeper.config`, beside
   `coordinator` and `ca_sha256` (or, where Apple Business cannot carry them, in
   `/Library/Application Support/hostkeeper/bootstrap.toml` on the Mac, root's, mode 0600, beside
   the farm values).
2. Enroll the Mac as [mac-bootstrap.md](mac-bootstrap.md) says. The bootstrap's last line names
   the file: `installed hostkeeper <version> (..., update-account Made)` (`Kept` when a valid file
   was already there, which it never replaces).
3. After the daemon's first start, read the Mac's report:

   ```text
   hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
       hosts get --node-id mac-03
   ```

   `maintenance.mac.updateAccount` must be `present`, `admin` and `secureToken`, each true; the
   Updates tab says "present, administrator: yes, Secure Token: yes". Until then the Mac is left
   out of `macos` with `no_update_account`. `hidden` (in `hk hosts get` alone) is not a condition
   of a run, but false means the daemon could not hide it: read its log.

**A Mac enrolled before the keys.** The bootstrap does nothing on a Mac it already set up, so the
file is written by hand, as the Mac's administrator with `sudo` (log in with `hk ssh`, or at the
Mac), and the four keys still go in the Mac's settings, for the administrator's part:

```sh no_run
sudo sh -c 'umask 077; stty -echo; printf "password: "; read -r pw; stty echo; echo; printf "name=hkupdate\npassword=%s\n" "$pw" > "/Library/Application Support/hostkeeper/update-account"'
```

The password is typed without echo and goes in no command line or shell history. Restart the daemon
(`sudo launchctl kickstart -k system/dev.hostkeeper.hostkeeper`), and read the report as in step 3.

**A Mac whose account holds no Secure Token** (`secureToken` false): the daemon grants one at each
start once the settings name the administrator, and logs `the update account holds no Secure Token, and the bootstrap's settings name no administrator to give it one` until they do. Add the
keys and restart the daemon. The administrator must itself hold a Secure Token, and the file's
password must be the account's own.

**Changing the password** is not built: the daemon never changes the password of an account that
exists, and the bootstrap never replaces a file that is there. Change the account's password and
the file together, by hand, as root.

### FileVault

**Keep FileVault off on the build Macs.** With it on, every restart stops at the pre-boot login
until a person types a FileVault user's password at the Mac. hostkeeper can avoid that for its own
restarts (an authenticated restart), but not for one it does not make: a power cut or a panic. A build Mac stopped at that screen is out of the fleet until someone
is at the Mac.

What the coordinator does with it: a Mac not reported FileVault off (on, encrypting, decrypting, or
not read) is left out of `macos` with `filevault_not_ready`. Its other kinds still go. To turn
FileVault off, as the Mac's administrator at the Mac or in a shell, `sudo fdesetup disable` (it asks
for a FileVault user's password); the Mac is ordered `macos` again once its report says off, after
decryption ends.

**What an authenticated restart needs**, built in the daemon for when the coordinator orders such a
Mac: `fdesetup supportsauthrestart` says `true` (`authrestartSupported`), the update account is a
FileVault user (named by `fdesetup list`), and its password can go in a property list (UTF-8, no
control character but a tab). The install then runs without `--restart`, and once it ends the
daemon runs `fdesetup authrestart -inputplist` with the account and password on its standard input;
a failure halts `filevault_authrestart_failed`. Any of the three missing halts the apply
`filevault_not_ready` before anything is installed. A major upgrade is never installed on a Mac
with FileVault on (`filevault_not_ready`): that `startosinstall` restarts such a Mac authenticated
is not shown.

### What device management must not set

Apple Business, or any device management, must leave a Mac's software updates to the run: a
setting below forces an install and a restart in the middle of a job, hides updates from
`softwareupdate --list` (the Command Line Tools too), or lets the App Store change an Xcode under a
build. Each is fixed in Apple Business, at its source, not on the Mac. A Mac's daemon reports each
it finds by the name in the first column (`maintenance.mac.mdmConflicts`; the Updates tab's
"Device-management conflicts"), and while one stands the Mac is left out of `macos` with
`mdm_conflict` ("mdm_conflict: a device-management setting hostkeeper must not update under" in the
Schedule form). Its other kinds still go.

| Name | Where the Mac shows it | Set in Apple Business as |
|---|---|---|
| `com.apple.configuration.softwareupdate.enforcement.specific` | a `TargetOSVersion` or `TargetBuildVersion` in the software-update declarations' state | a software-update enforcement: a target version and deadline |
| `Deferrals` | an on key naming a deferral in the declarations' settings | `softwareupdate.settings` deferrals, of any period |
| `AutomaticActions` | `automaticallyInstallOSUpdates` or `automaticallyInstallSystemAndSecurityUpdates` on | `softwareupdate.settings` automatic actions that install |
| `Beta` | an on key naming a beta in the declarations' settings | `softwareupdate.settings` beta enrollment |
| `forceDelayedSoftwareUpdates` | the restrictions, `com.apple.applicationaccess` | a restriction that delays updates |
| `forceDelayedMajorSoftwareUpdates` | the restrictions | a restriction that delays major upgrades |
| `forceDelayedAppSoftwareUpdates` | the restrictions | a restriction that delays app updates |
| `enforcedSoftwareUpdateDelay` | the restrictions | the delay of those restrictions |
| `enforcedSoftwareUpdateMajorOSDeferredInstallDelay` | the restrictions | a deferred install of major upgrades |
| `enforcedSoftwareUpdateMinorOSDeferredInstallDelay` | the restrictions | a deferred install of minor updates |
| `enforcedSoftwareUpdateNonOSDeferredInstallDelay` | the restrictions | a deferred install of other updates |
| `CatalogURL` | `com.apple.SoftwareUpdate` | another software-update catalog |
| `AllowPreReleaseInstallation` | `com.apple.SoftwareUpdate` | pre-release installs |
| `AutomaticallyInstallMacOSUpdates` | `com.apple.SoftwareUpdate` | automatic macOS installs |
| `restrict-software-update-require-admin-to-install` | `com.apple.SoftwareUpdate` | updates that need an administrator to install |
| `xcode-app-store` | an `/Applications/Xcode*.app` holding `Contents/_MASReceipt/receipt` | an App Store assignment of Xcode |

The restrictions and `com.apple.SoftwareUpdate` are read from the device's own files in
`/Library/Managed Preferences`, and the declarations from
`/var/db/softwareupdate/SoftwareUpdateDDMStatePersistence.plist`, a file Apple does not document; a
key counts as on when it is a true boolean, a non-zero number, or any other value. How each setting
shows on a Mac is still to be checked (the proof's MP-M steps). A file there that cannot be read
fails the look (`look_failed` starting `mdm: `), and the Mac keeps its last report: it never reads
as a clean Mac. An `xcode-app-store` Xcode is removed by hand once its assignment is gone; a run
never removes it.

### Major macOS upgrades: `macos_major`

A new major macOS (26 to 27) is not due by default. The group's `macos_major` true makes the
coordinator count one the Mac reports, and its `maintain` order lets the daemon stage and install
it: `softwareupdate --fetch-full-installer` at the stage (twice its size free on the data volume), then
the installer's `startosinstall` at the apply, which restarts the Mac itself, and the installer
removed once the check passes. The Mac's daemon always reports the newest major upgrade it is
offered, and the group's `macos_major` alone decides: while it is false, the coordinator counts
none, `hk hosts get` shows none in `maintenance.due[]` and the alert `updates_due` counts none.

A major upgrade cannot be undone. Turn `macos_major` on in a group of its own first, for one Mac,
and back off once the group is upgraded. It is never installed with FileVault on.

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    host-groups get --host-group mac-canary
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    host-groups put --if-generation 3 --request mac-canary.json \
    --reason "macOS 27 on one Mac first"
```

with `mac-canary.json` the group as `get` answered it and `"macosMajor": true` added to its
`maintenance` table, every other key kept (a `Put` replaces the table whole). Then schedule the Mac's
`macos` alone, with "Take the group's last host" for a group of one:

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    maintenance schedule --host-group mac-canary --kinds macos --take-last-host true \
    --confirm true --reason "macOS 27 on one Mac first"
```

### A Mac that halts

A Mac halts as a Linux host does ([A halted host](#a-halted-host)): it stays drained and cordoned,
`maintenance_halted` stands, the run stops in its group, and Retry or Put back is the operator's.
Its reason names the step and the hook's reason, never a password:

- stage (deferred, not a halt): `stage_listing_failed`, `macos_update_not_listed` (Apple no longer
  offers it), `free_space_unreadable`, `free_space_short`, `stage_download_failed`;
- apply: `update_account_refused` (the file is missing, a link, not root's or not 0600),
  `filevault_not_ready` (as in [FileVault](#filevault)), `macos_look_failed`,
  `macos_update_not_listed`, `macos_target_unknown`, `macos_installer_not_found` (not exactly one
  `Install macOS *.app` in `/Applications`), `macos_plan_failed`, `macos_install_failed` (names the
  program, `softwareupdate --install` or `startosinstall`, and its exit), `macos_path_not_built`,
  `filevault_authrestart_failed`;
- check: `macos_build_not_target` (`sw_vers reports the build <b>, not the target build <t>`),
  `macos_installer_not_removed`, `macos_look_failed`, `macos_plan_failed`.

**Reach the Mac.** A Mac has no serial console. Open a shell with `hk ssh` (its group must be in
the coordinator's operator-keys files, [operator-keys.md](operator-keys.md)):

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    ssh mac-03 --reason "maintenance halted: macos_install_failed"
```

or its screen with the **Desktop** button of its row in Home's List view (the run's row has one
too while the Mac restarts). The daemon's log is in `/var/log/hostkeeper`, and the run record and
`macos-install.json` in `/var/lib/updater/maintenance/`.

**Then choose.**

- **Retry** after an apply that failed while it chose (`update_account_refused`,
  `filevault_not_ready`, `macos_update_not_listed`, `macos_installer_not_found`,
  `macos_plan_failed`): the apply looks and chooses again. Once the choice is in
  `macos-install.json` the restart is recorded under way, and a failure from there
  (`macos_install_failed`, `filevault_authrestart_failed`, or `update_account_refused` when the
  file changed in between) is retried by running the same install again, from that file, without
  choosing again. After a check that failed, only the check runs again: use it when the Mac came
  back on the right build late, or after removing the installer app by hand.
- **Put back** when the Mac should build again first: its drained services resume and the update
  stays as far as it got (an update downloaded or installed and not restarted into stays so). Its
  due items stay due for a later run.

**A Mac that is not back.** A Mac restarting in its turn and silent past its group's `return_secs`
(3600 seconds by default) raises `maintenance_not_back`, as on Linux. Its turn goes on when it
reports; nothing remote can reach a Mac that does not boot to macOS. Look at the Mac: the Desktop
reaches only a running macOS, so a Mac at the FileVault pre-boot login, in recovery, or on a pane
of the installer that waits for a person (to be checked on macOS 26 and later) needs a person at the
Mac. A Mac stopped at the FileVault login needs a FileVault user's password typed there; then turn
FileVault off.

## Alerts

All five are in `Alerts.List` (`hk alerts list`), logged once (`alert=<kind>`) when they first
appear, and clear by themselves when their cause does.

| Alert | Level | Stands while | What to do |
|---|---|---|---|
| `updates_due` | warning | a host of the group (one alert per group, `host_group` set, and one for the hosts in no group) reports something due, stale reports included; a major macOS upgrade only while the group's `macos_major` is true | Update the group or its hosts, or Schedule them in a window; or leave it: it never pages |
| `maintenance_halted` | critical | a host's turn is stored halted (one per host); it names the host, the run, its group and its daemon's reason, and adds that a retry or a put back is sent once one is queued | [A halted host](#a-halted-host): read the reason, then Retry or Put back |
| `maintenance_not_back` | critical | a host stored rebooting stayed silent past its group's `return_secs` (one per host) | [A host that is not back](#a-host-that-is-not-back): look at its console; it goes on when it reports |
| `xcode_release_waiting` | warning | the list of Xcode releases holds a release newer than any the store holds (one alert, the newest; it names the version, the build and the macOS it requires) | [Bringing in a new Xcode](#bringing-in-a-new-xcode): `hk xcode add <version>` from your Mac |
| `xcode_version_taken` | warning | a push of a second build of a version the store holds was refused (one per version; a coordinator restart forgets it) | remove the held archive with `hk xcode remove`, then push the other build |

## The group's settings

A host group's policy holds a `maintenance` table. A key left out takes its default; `Get` and
`List` answer every key, defaults included (`returnSecs` shows 0 for the platform default). The
three Mac keys do nothing on a Linux host; they are in [The private store](#the-private-store-xcode_keep-and-xcode_default)
and [Major macOS upgrades](#major-macos-upgrades-macos_major).

| Key | Default | Range, and what it does |
|---|---|---|
| `xcode_keep` | 0 | 0 to 4: the newest Xcode releases a Mac keeps; Mac only |
| `xcode_default` | `latest` | the Xcode `xcode-select` points at; Mac only |
| `macos_major` | false | whether a new major macOS counts as due; Mac only |
| `linux_scope` | `LINUX_SCOPE_SECURITY` | what a run installs: `LINUX_SCOPE_SECURITY` (security updates and kernels) or `LINUX_SCOPE_ALL` (every update); keep it the same as the daemons' `--maintenance-linux-scope` |
| `batch` | 1 | 1 to 10000: hosts of the group in their turn at once, unless a run names its own |
| `min_serving` | 1 | 0 to 10000: hosts of the group that must stay serving while one is taken; no run overrides it |
| `drain_deadline_secs` | 0 (none) | seconds a drain may wait before the host is put back as it was and deferred, unless a run names its own |
| `return_secs` | 0 (1200 for a Linux host, 3600 for a Mac) | 0, or 60 to 86400: seconds a restarting host may be silent before `maintenance_not_back` |

A run also reads two keys of the group's policy itself: `bake_beats` (a host whose turn is done
holds its batch place until it has sent that many healthy heartbeats in a row; default 0) and
`defer_backoff` (how long a deferred host waits before it is offered again). A host in no group
takes every default.

To change them, read the group, then put it back whole with the new table: a `Put` replaces the
group, its packages and the rest of its policy included, and one that leaves `maintenance` out sets
every key back to its default. A value out of range is refused `invalid_policy`, and the log names
the key.

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    host-groups get --host-group build
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    host-groups put --if-generation 7 --request build.json \
    --reason "two build hosts at a time, at most four hours of drain"
```

with `build.json` the group as `get` answered it, its `maintenance` changed:

```json
{ "hostGroup": { "name": "build",
    "packages": ["hostkeeper", "js-agent"],
    "policy": { "bakeBeats": 2,
                "maintenance": { "linuxScope": "LINUX_SCOPE_SECURITY", "batch": 2,
                                 "minServing": 2, "drainDeadlineSecs": "14400" } } } }
```

## Refusals

| Refusal | When |
|---|---|
| `unauthorized` | no credential, or not an operator's |
| `forbidden` | a CI token |
| `invalid_request` | a field breaks its rule: a host id, a group name, a run id; a reason missing from a call that changes something, over 256 bytes or with a control character; a kind named twice; `probe` with another kind or with `--host-group`; `--xcode-sha256` that is not 64 lower-case hex, with a kind other than `probe` alone, or naming an archive the Xcode store does not hold; both or neither of `--host-ids` and `--host-group`; more than 32 hosts or one twice; a batch of 0 or above 10000; a window start without an end, or an end not after its start |
| `unknown_group` | `Schedule` names a group the coordinator does not hold |
| `unknown_host` | `Schedule` names a host that is not enrolled |
| `unknown_run` | no run has the id |
| `nothing_due` | no host of the `Schedule` has anything due of its kinds that could be ordered (every one with something due was skipped, or none has sent a report since the coordinator started); for `probe`, no host named lists it on demand, and with `--xcode-sha256` none of them is in a group that keeps Xcode |
| `window_ended` | the window's end is at or before the coordinator's clock |
| `last_host` | the run would take every host of a group, without `--take-last-host true` |
| `host_in_maintenance` | a host of the `Schedule` holds a turn of another run that has not ended |
| `run_ended` | `Cancel` or `RetryHost` of a run that is done, cancelled or past its window |
| `not_in_run` | `RetryHost` or `PutBack` of a host the run does not hold |
| `not_halted` | `RetryHost` or `PutBack` of a host whose turn is not halted, but for `PutBack` of a repair turn that never drained |
| `store_failed` | the run could not be read or written, or, with `--xcode-sha256`, the Xcode store could not be read; nothing changed, and asking again is safe |
| `audit_unavailable` | the audit entry could not be written; nothing changed, and asking again is safe |
| `notes_required` | `PutBack` with no reason, or only blank: the reason is the put back's notes |
| `repair_run` | `Cancel` or `RetryHost` of a repair run, the coordinator's cordon of a host for repair: it ends only by a put back |

## Not built yet

- **A new package due under the `security` scope halts the check.** The look reports a package the
  upgrade would newly install (an item with no `from`: a new `linux-image-<version>`, a new
  library) as due. Under `security` the apply installs only packages already installed, so such a
  package arrives only when a meta-package the apply names depends on it. When none does, the check
  finds it still due and the host halts `update_due`; put it back. The Ubuntu 24.04 hosts of
  [maintenance-first-linux-run.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/operations/maintenance-first-linux-run.md) each report two such packages.
- **The Console link of the runs view.** The **Console** button on a rebooting or not-back host's
  row does not open the Console page in this release; open it from the server's row in Home's List
  view.
- **The package manager's lock.** The daemon's `--package-lock-wait-secs` reaches the repository
  installer and the maintenance look; the maintenance hook waits its own default, 300 seconds, for
  a held apt, dnf or apk lock. At the stage a lock still held defers (`package_manager_busy`); at the apply the
  install fails and halts.
- **The group's package order for drains.** Services drain in the order of their names, and resume
  in the reverse.

On a Mac:

- **Builds do not name their Xcode yet.** js-agent and kbf are to place each Mac action by the
  Xcode build it names (design section 6), so that a cached result is never served across Xcodes.
  Until they do, a build that does not set `DEVELOPER_DIR` uses `xcode-select`'s default, which a
  run with `xcode` can move: change a group's `xcode_default`, or install a new `latest`, while
  its builds can be re-run.
- **A Mac with FileVault on is never ordered `macos`.** The report does not yet say whether the
  update account is a FileVault user, so every Mac not reported off is left out
  (`filevault_not_ready`). The authenticated restart is built in the daemon for when it does.
- **The update account's making is not proven on a Mac.** That `sysadminctl` takes both passwords
  on a pipe, and the Secure Token grant, are still to be shown (the proof's MP-A2 to MP-A5). Its
  password is changed by hand only.
- **An encrypted Xcode archive defers** (`xcode_archive_encrypted`), and no simulator platform is
  imported, until the proof shows `archiveutil` and `xcodebuild -importPlatform` on a Mac.
- **Installs by device management.** The coordinator's `--macos-update-via` takes only `daemon`:
  `apple-business` is refused at its start, since Apple Business offers no call that installs an
  update on one Mac.
- **The Maintenance page shows no Xcode store.** The waiting release is the alert, and `hk xcode list`.

## Example: a kernel update on a group of three

`build` holds three Linux build hosts that run js-agent, with every maintenance key at its default
(batch 1, `min_serving` 1, no drain deadline) and `bake_beats` 2.

1. Ubuntu publishes a kernel security update. Within the hour each host's look finds it; the Home
   strip says "Updates due on 3 hosts of build", and each host page says "kernel update, restart
   needed".
2. **Update the group** is refused `last_host` (it would take all three). The operator opens
   **Schedule...** on the group's card, keeps "every host of build" and "now", ticks "Take the
   group's last host", types "kernel security update", presses **Check** (3 hosts would be taken,
   0 skipped), then **Schedule**: run `run-1796529600-1`, three hosts waiting.
3. `build-01` starts: staging, then draining while its last job runs (js-agent has cordoned it), then
   applying, rebooting (its console is on its server's row in Home's List view), checking, putting back, done. The two others
   served throughout: `min_serving` 1 needs two serving hosts, the one being taken counted.
4. `build-01` sends two healthy heartbeats; `build-02` starts.
5. `build-02`'s check fails `service_unhealthy`: js-agent had not finished starting after the
   restart. The run is halted in `build`, `maintenance_halted` stands, and `build-03` waits.
   `build-02` stays cordoned.
6. The operator runs `hk hosts get --node-id build-02` until js-agent reports healthy, then
   **Retry**. The check passes, js-agent's `resume` uncordons it, the alert clears and the run goes
   on with `build-03`.
7. When `build-03` is done the run is `done`, the daemons look again, and the notice clears.
