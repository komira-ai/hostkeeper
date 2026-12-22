# Holds, marks and force

What an operator can do to stop or steer a rollout, and how the coordinator acts on it. The
stages of a rollout, and `Rollouts.Advance`, `Pause` and `Resume`, are in
[rollout-plans.md](rollout-plans.md). Every call below takes the operator token only: a CI token is refused with `forbidden`, no token with
`unauthorized`, and a refused call changes nothing. Every change is an entry of the audit log,
under the name of the token that made it; `Audit.List` reads the log back.

A service is rolled out once for each host group that lists it ([hostgroups.md](hostgroups.md)),
and the calls below act on a group or on each group that lists the service.

## Holds

`Services.Hold` holds a service on one host, on every host of a role, or on the whole fleet,
with a reason; `Services.Unhold` releases it. A hold freezes the service where it is:

- The coordinator orders a held pair (a host and a service) nothing: no update, no install, no
  rollback, and no force unless the force sets `include_held`. The rollout status shows the
  pair as `held`.
- A hold carries no version. The host keeps running what it runs, and never learns of the hold.
- A role hold is matched against the host's role each time the coordinator decides, so a host
  that joins the role later is held, and one that leaves it is released. A host's role is the
  name of its group: a hold of the role `web` holds the hosts of the group `web` (and of no other
  group), and a role that names no group is refused `unknown_host_group`. A hold of a host, or of
  the whole fleet, holds those hosts.
- A held pair takes no update slot, is in no stage of the service's update plan (it takes no
  place in a stage and does not count towards one being done), never holds back a bake, and is
  left out of the convergence and of the hosts an automatic rollback is counted against, so it
  never blocks the others. An update the host was already running, or had been ordered, when the
  hold was set finishes, and holds the slot until it ends (`Hosts.Abort` stops it). An order the
  host had not yet reported when the hold was set no longer holds the other services' rollouts
  (`rollout_elsewhere`): holding a stuck host frees them, while the host itself still takes no
  other update until the order ends.
- Automatic rollback and a version marked bad do not reach a held pair. A held host that runs a
  version marked bad is an alert: `Alerts.List` lists it, an error-level log line with
  `alert=held_on_bad_version` is logged once when it appears, and the status flags the host.
- Holds are kept in the ops file (on the database store, the table `holds`) and survive a restart.
  `Services.List` shows them. On the database store a hold is a row changed under the rollout
  gate, so it reaches every coordinator on the database: each reads it before it next decides.
- Holding the same service in the same scope again replaces the reason. `Unhold` releases the
  pairs to the desired version at their next heartbeat, and they become eligible for the
  plan's stages again.

A hold is the coordinator's. A host whose coordinator cannot be reached has its own: root's pin,
which `hostkeeper pin` or `hostkeeper activate --pin` writes on the host
([admin.md](../admin.md#roll-a-service-back-on-the-host)). While a service is pinned, its daemon
defers every order of the coordinator that would change it with the reason `pinned` (or
`pin_unreadable` when the pin cannot be read), which the status shows as for any deferral; a
force to the version the host is pinned at removes the pin and runs.

The ops file gains a `holds` key once a hold is set. A coordinator of an earlier release refuses
to start on such a file rather than ignore the holds; a file that never held one keeps the shape
earlier releases read.

A host is also told, as the status shows it, `install_order` (a package listed
before this one is not installed on the host yet; one the host runs counts as installed, even
where the host is excluded from it), `uninstall_order` (a package whose uninstall
goes first is still on the host) or `moving` (the host was moved into its group and its plans have
not admitted it, or its uninstalls are not done); none of them is a failure, and
[hostgroups.md](hostgroups.md) says when each applies.

## A platform the release has no package for

A version set with a release index is ordered to each host as the package its platform has in the
index. A host whose platform the index does not list is ordered nothing for that version (no
update, no install, no automatic rollback, and no force: a force lists it as skipped with the
reason `no_package_for_platform`). The rollout status shows the host's hold as
`no_package_for_platform`, and the typed gate reason is `GATE_REASON_NO_PACKAGE_FOR_PLATFORM`.
This is not a failed update: the host is never counted as failed, and it never halts the service
or triggers an automatic rollback. It keeps what it runs, and is ordered again when a version
whose index lists its platform is set. A version set with one package digest is ordered to every
host, as before.

## A release with targets: the entry each host is picked

A version set with targets (`SetDesired` with `targets`, [packages.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/packages.md)
section 3) is ordered to each host as one entry of its platform's list: the entry of the
installer the host runs the service with, wherever it stands in the list, else the first entry
whose installer the host's daemon lists. The daemon lists its installers in its heartbeats over
gRPC (`Hosts.Get` shows them as `installers`, and each service's in its heartbeat); a daemon that
does not announce `target-v1` is ordered nothing (`no_build_for_host`): no pick returns a
`hostkeeper-archive` entry. A host the release picks nothing for is ordered nothing for that
version, keeps what it runs, and is never counted as failed or missing:

- `no_target` (`GATE_REASON_NO_TARGET`): the release has no list for the host's platform;
- `no_build_for_host` (`GATE_REASON_NO_BUILD_FOR_HOST`): the host does not run the service and no
  entry is of an installer its daemon lists;
- `installer_dropped` (`GATE_REASON_INSTALLER_DROPPED`): the host runs the service with an
  installer the list has no entry of, or that its daemon no longer lists. A host changes a
  service's installer only by an uninstall and an install, or by the move to native packages
  (docs/design/packages-native.md section 10.6): a host running it from `hostkeeper-archive`,
  whose daemon still lists `hostkeeper-archive`, is picked the first native entry of the list its
  daemon lists. No pick returns a `hostkeeper-archive` entry: a host running it natively, going
  back to a version whose list has no native entry it lists, is `installer_dropped`.

None of them holds the convergence, but `Converge` counts the hosts picked an entry and those
picked none by why (`HostCounts.picked`, `no_target`, `no_build_for_host`,
`installer_dropped`), names the `installer_dropped` hosts (`Convergence.installer_dropped`), and
is not converged while no host was picked an entry (a misspelt installer, say). A host that does
not report the service shows its `no_target` or `no_build_for_host` in `Hosts.Get`. A daemon
announcing `target-v1` whose installers the coordinator has not read yet (its first heartbeat
after its start, or any after the coordinator's start, comes over JSON) is ordered nothing until
its next heartbeat over gRPC, and is held `not_a_member` meanwhile. Only an archive entry goes on
the JSON heartbeat route; any other waits for the next heartbeat over gRPC.

## Marks

- `Releases.MarkBad` marks a version of a service bad, any version the service's version scheme
  reads. No host is ordered it again, and CI cannot set it, until `UnmarkBad` or a force lifts
  the mark. A version marked bad halts the plan (every host is told `bad`). A second mark of the same version is refused with `already_bad`.
  The mark is the package's: a version marked bad is bad in every group, so a
  build that fails in one group is not rolled on to the next.
- `Releases.Halt` halts a service by hand: no host of it is ordered, whatever version is
  desired, until `ClearHalt` (or a force). It is an alert (`Alerts.List`, and an `alert=halt`
  line logged once when it appears). A service with
  no desired version has nothing to halt and is refused with `invalid_request`; a service that
  is halted already, with `already_halted`. A halt is a group's: the call names no
  group, and halts the service in every group that lists it and has a desired version of it, each
  at its own desired version, with one `halt` entry for each group that names it. A group that is
  halted already is left as it is, and `already_halted` is the answer only when every group was.
  `Releases.ClearHalt` clears the halt of every group that has one, one `clear_halt` entry each.
  A halt clears itself, with no operator call, when the host that raised it reports the service absent
  (nothing installed: a first install whose rollback purged the package, or a package removed by
  hand): one `clear_halt` entry by `coordinator` names the host and the reason, and the host is
  ordered the install again, once: a halt of a later try (the install ordered again halted too) stays. A halt whose host still has the service installed, an operator's `Releases.Halt`,
  and a halt another host also reported stay until `ClearHalt`.
  The alert's message names the group; groups whose halt has the same service, host and version are
  one alert that names them all.
- A host's halt report (its hook exited 76, or its rollback failed) halts the service in the
  host's group, as `Releases.Halt` does, while the desired version is the version the halt was
  reported at: no host is ordered. Setting another desired version does not clear it, but narrows
  it: the hosts that reported it stay held (`halted`, told nothing of the service), and every other
  host is ordered the new version. A host that halts at the new version too holds every host again,
  as does setting the halted version once more. The halt, its `halt` alert and the convergence's
  `halted` stand until `ClearHalt`, so the service does not converge while a host is held by it.
  The update plan goes on with the other hosts; it does not finish while a held host is one of
  its hosts, and once only held hosts are left it takes no place of `--live-rollouts`
  (`nothing_to_order`).
  A halt a hook raised (for example one whose reason is `tainted`) is not lifted by putting the
  cause right on the host. The host keeps its own hold and refuses every order of the service
  (`halted`) until it is told a greater halt generation, so it reports no update that would clear
  the halt by itself, and its report of the hook's halt (phase `halt`) keeps it at `failed_here`
  after the halt is cleared. Once the cause is fixed on the host, run
  `hk releases clear-halt --service S --reason R`, which lifts the group's halt and the host's own
  hold, then `hk hosts retry --node-id N --service S` for the host that failed, which sets that
  report aside so the host is ordered the desired version again, its hook included. A halt after
  the host's switch is a failure of the version it runs, which `Hosts.Retry` refuses
  (`nothing_to_retry`); a force repairs it. A halt at a version older than the one desired is
  retried once by the coordinator itself
  ([Force, retry or clear a halt](#force-retry-or-clear-a-halt-which-one), step 2).
- A host can hold a halt of a service of its own: its step record of the service ended in a halt,
  and it refuses every order of the service (`halted`) until it is told a halt generation above the
  one in its `held-halt` file. Its heartbeat reports that halt (`ServiceBeat.local_halt`: the
  reason, the generation it holds and how long ago that generation was written), and `Hosts.Get`
  and `Releases.Status` show it in the host's beat. It is an alert while the host reports it
  (`host_halt`, critical: `Alerts.List` gives its reason and, in `since_unix`, when the host
  wrote it, by the age it reports, and an error line with `alert=host_halt` is logged once when
  it appears), so a halt a host keeps after its cause is gone is seen, with its age; the message
  says when the generation the host holds is above any this coordinator issued (a halt of an
  earlier coordinator). The host takes no place in its plan's count of hosts to order: a plan
  whose every host left to order holds such a halt holds no other service
  ([rollout-plans.md](rollout-plans.md#across-services---live-rollouts)). With no halt of the
  coordinator standing, the host's gate reason is `halted_here`, or `stale_halt_here` when the
  generation it holds is above any this coordinator has issued (a generation of the coordinator it
  heard before, which no generation this one counts up to will reach); never `failed_here`.
  `Releases.ClearHalt` of the service lifts it: it is accepted while any host reports such a halt,
  even with no halt standing (the `clear_halt` entry then names no host), and the generation it
  issues is one past both the service's last one and the highest a host reports holding, so every
  such host lifts its halt at its next heartbeat. The clear also sets aside each such host's
  `halted` refusal, as `Hosts.Retry` does, so the host is ordered the desired version once it
  reports the halt lifted; a report of the hook's own halt (phase `halt`) is not set aside and
  stands until `Hosts.Retry`. What is set aside is kept in memory only: after a coordinator restart,
  `Hosts.Retry` does it.
- A host keeps a `held-halt` file of a service (`<state-dir>/<service>/held-halt`) only while it
  holds a halt of that service. Every heartbeat reply names the generation of each service that
  has one, to every host, after a clear of any host's halt; a host that holds no halt of the
  service writes nothing. The first reply after a host's halt writes the generation it names, and
  the halt is held under that one; the reply that names a greater one lifts it, and the file is
  removed with it. A file a host is left with for a service that holds no halt (from a lift that
  did not finish, or from a daemon before this rule, which wrote every generation it was told) is
  removed by the next reply that names the service. Moving a `held-halt` file aside by hand is
  not needed for a host that holds no halt.
- `Hosts.Abort` queues an `abort` of a service for the host's next heartbeat. It takes no slot,
  is sent once, and only to a daemon that announced the `abort-v1` feature; an abort asked
  again while one is queued queues nothing more.
- `Hosts.ClearRecord` orders a host to set aside its step record of a service when that record
  does not read (`clear_record`), at the host's next heartbeat. It takes no slot and is sent once.
  It is accepted only for a host whose daemon announced the `clear-record-v1` feature in its last
  heartbeat; any other is refused `daemon_too_old` and nothing is ordered. It answers the order's
  id, `clear-record-<n>`, where `n` is the number of its `record_cleared` audit entry; asked again
  while the order waits, it answers the same id and audits nothing. A call whose audit line
  cannot be written is refused `store_failed` or `audit_unavailable`, and nothing is ordered.
  The order is kept in memory only: a restart of the coordinator before the host's next heartbeat
  forgets it, and the operator asks again. The host renames the record to
  `step-record.json.corrupt` only when it does not read, and reports the order's verdict as the
  service's last update, at the version the service runs: `succeeded` with the reason
  `record_cleared`, or failed with `record_reads` (the record reads, is absent, or is of a newer
  hostkeeper), `busy` (another order of the service holds it) or `store_failed`. The
  coordinator acknowledges that verdict and `Hosts.Get` shows it as the service's last update
  until the host reports a verdict of another order, but it is no word on a release: it never
  replaces the host's standing verdict, so a failure the host fell back from still keeps that
  version from being ordered to it, and a failed clear holds no update slot.
- `Hosts.Retry` (`hk hosts retry --node-id N --service S`) lets a host be ordered again a
  version it failed. A host whose last report of a service is a failure of the desired version is
  not ordered that version again (gate reason `failed_here`), and neither clearing the halt the
  failure raised nor excluding and including the host changes that: the report stands until the
  host reports another. One exception: in a host group, a failure whose reason the host can clear
  by itself (`busy`, `verify_unavailable`, `fetch_failed`, `package_manager_busy`, `no_space`, with
  no phase or before the commit) is set aside by the coordinator itself once the group's
  `defer_backoff` has passed since it was reported, longer after each failure in a row, and the
  host is ordered again ([rollout-plans.md](rollout-plans.md#a-failed-host)); `Hosts.Retry` does
  the same at once. Each such host is an alert (`failed_update`, critical: `Alerts.List`
  gives the version, the report's `reason` and `detail` and its try in `tries`, and an error line
  with `alert=failed_update` is logged once when it appears), until the host reports another
  outcome, another version is set, or the host is excluded or leaves its group (a failure the
  coordinator retries by itself stays listed through its tries); a `halted`
  refusal is the host's own halt (`host_halt`) and no failed update. The call sets the report
  aside, so the host is ordered the desired version at its next heartbeat, as the plan and the
  other rules let it, at the try after the failed one; the report's try still counts, so the daemon
  never sees the failed try again. A halt the failure raised is not lifted by it: clear the halt
  first (`Releases.ClearHalt`). Until the host answers, `Releases.Status` and `Hosts.Get` show the
  new order as the host's `order` (its id, try and version) and no last update; the report set aside
  is shown by no call but the answer. It is set aside until the host reports another, or the same
  one again after it was seen updating, so a failure of the new try is read, raises a halt and holds
  the host back as any failure does. It answers the report, with the `retry` audit entry; asked
  again while the report is set aside, it answers the report and audits nothing. It is refused
  `nothing_to_retry` when the host's last report of the service is not a failure, when it has none,
  and when it failed the version it runs (a halt after its switch, which a force repairs), and
  `store_failed` or `audit_unavailable`, with nothing set aside, when its audit line cannot be
  written. What is set aside is kept in memory only: after a restart of the coordinator, the
  operator asks again. So is the count of the failures the coordinator retries by itself: after a
  restart the first report heard starts it again.
- `Hosts.Exclude` takes a host out of a service. Its update slot stays held while the host runs
  an update (it reports one `updating` or its promotion pending) or has an order outstanding,
  until the host's own heartbeats or its order's age free it (the age only while the host still
  heartbeats: a silent host keeps it until `--abandon`, or an hour of silence, `SILENT_UPDATE_AFTER`); an excluded host whose last update
  failed and that is not healthy holds none, since nothing of an update runs there and the
  service no longer orders it. With `abandon`, for a host that is gone mid-update,
  the slot is freed at once; the audit entry is `exclude_abandon` with `possibly_mid_update` in
  its reason. It is an alert while the host stays excluded (`Alerts.List`, and an
  `alert=exclude_abandon` line logged once when it appears).

## Force

`Releases.Force` is the fleet-wide fix: one call orders a `force` (no step of an update; only the target's boot step) of a service to a
version at every targeted host's next heartbeat, past the update plan (its stages, the group's
limits, a pause and the other services' rollouts), the canary, the bake, a deferral, a bad mark,
a halt and a host's failure of the version. The units stop
without a drain, so a force may cut running work.

The targets are the whole fleet (the call names the service a second time, `confirm_service`),
a role (the name of a group), or a list of hosts. The coordinator refuses, changing nothing:

| Refusal | When |
|---|---|
| `self_service` | the service is `hostkeeper`, which updates itself by its own path |
| `below_min_version` | the version is below the group's minimum version for the service, as `Services.SetMinVersion` set it (the floor itself is accepted) |
| `no_digest` | CI never registered a package digest or a release index for the version |
| `confirm_mismatch` | a fleet-wide force whose `confirm_service` is not the service |
| `unknown_target` | a role that is not the group's, or a host the coordinator has not heard from |
| `not_in_host_group` | `host_group` names a group that does not list the service or that no group has the name of, or no group lists the service |

A force is a deployment to a group: it sets the group's desired version and the
force stands in that group's marks. The call names the group in `host_group`, which must list the
service (`not_in_host_group`), or names none:

- the whole fleet is the whole group, or each group that lists the service when none is named;
- a role names a group, and one that differs from `host_group` is `unknown_target`;
- hosts must each be in the group, else `unknown_target`; with no group named, the call is one
  force for each distinct group of the hosts, and a host the coordinator has not heard from, or in
  no group, refuses the whole call.

A force that reaches several groups is one change, with one `force` entry for each group (naming
it) and the `unmark_bad`, `mark_bad` and `clear_halt` entries of its group after it. A refusal for
any group (a version below the `min_version` of one, for example) changes nothing for any. The
force of a group ends when another version is set in that group, or another force replaces it;
the force of another group is not touched. The reply lists the hosts and entries of every group.

Otherwise it sets the desired version to the target, records the force, lifts the bad mark of
the target, marks bad each version a targeted host leaves on a downgrade (from the versions the
hosts last reported), clears a standing halt, and raises the service's halt generation so that
a host holding a halt of the service lifts it. Both are the group's: a force aimed at one host
clears the group's one standing halt whichever host raised it, with every report kept with it
(one `clear_halt` entry, when a halt stands), and the generation it raises lifts the halt every
host of the group holds of the service under a lower generation, targeted or not. The generation
is one past the group's last one, not past the highest a host holds, so a host that holds a halt
of an earlier coordinator (`stale_halt_here`) keeps it until `Releases.ClearHalt`; a targeted
host is forced all the same. The audit entries are written in that order, in
one write; the `force` entry names the token, the targets and the hosts holding an update slot
that the force passed.

The reply lists the hosts ordered (`targeted`), the held pairs it skipped (`held`), and the
other hosts it does not order with a reason: `daemon_too_old` for a daemon that did not
announce the `forced-v1` feature, `already_runs_version` for a host that runs the version
already, with its service not absent and no failed update to it, `unknown_target` for a listed host that does not run the
service, `no_package_for_platform` for a host whose platform the version's release index lists
no package for, and, for a version set with targets, `no_target`, `no_build_for_host` or
`installer_dropped` for a host the release picks no entry for (each host forced is ordered the
entry the rollout gate would pick it). A held pair is ordered only when the call sets `include_held`, for that call only, and
no hold is removed.

A host that reports the force failed is not ordered again; a second force orders it again, to
another version or to the same one: a host a force left on its version with the service absent
or the failure as its last update is ordered the new force until it reports that force's
verdict. A host whose service root pinned on the host defers a force to any other version
(`pinned`); an operator's force to the pinned version removes the pin, while the coordinator's own forces (`readiness-restart-<n>`, `repair-<n>`) to it run and leave it. A force whose targets are all held or too old orders no host and still makes
every change above. The force stands until CI or an operator sets another version or another force replaces it.
While it stands, the automatic rollback of the service is suspended, and the hosts it orders
take no update slot and no place in a stage. The new desired version the force sets starts the
service's update plan over for the hosts it does not order.

On the host a force runs no step of an update. Once `current` names the target, and before the
target's units start, it runs the target's own boot step (`[hook] boot`), the step the daemon
runs at each of its starts, with `updater.after_force = true` in its params: the hook puts right
what the service needs of it and lets go of what an update the force stopped held (its record, a
hold, a drain). The force fails `boot_step_failed` when that step does not exit 0, and starts no
unit. A package that runs no unit and makes its whole effect in its hook (a configuration
package) must declare a boot step: a force of one that has none fails `hook_not_run`, since it
applied nothing, and the host is not counted converged. Both failures leave the host on the
target, as `start_failed` does; the repair is the fix in the hook and another force or update.

The hook's own record may still hold the update a force stopped when its boot step does not
read the key, or it has none. The next update the host runs tells the hook so, with
`updater.after_force` in its params file (`crates/hostkeeper-hook/README.md`, "After a force"):
a hook that reads the key sets its record at rest and takes that update. A hook that does not
read the key refuses the update as before (`bad_params`), and the host halts the service; the
repair there is a second force.

The `force`, `abort` and `clear_record` orders travel only on the typed heartbeat of
`hostkeeper.agent.v1`; the JSON heartbeat route carries none of them. The coordinator's readiness
restart and its repair update of a halted host are forces too, queued by the coordinator itself
under the order ids `readiness-restart-<n>` and `repair-<n>` ([host-updates.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/host-updates.md)
section 3.9); a force the operator makes is `force-<generation>`, and only that one removes a pin
on the host.

See [Force, retry or clear a halt: which one](#force-retry-or-clear-a-halt-which-one) for which
call to make when a host is halted or its service is stuck.

## Force, retry or clear a halt: which one

Three calls and two automatic actions act on a host whose service is halted or stuck. They are
not interchangeable.

| | What it does | What it does not do |
|---|---|---|
| `hk releases force --service S --version V --reason R --request -` (`Releases.Force`) | Orders the targeted hosts, at their next heartbeat, a hookless switch of S to V: the units stop, `current` moves (or stays, when V is what runs), the units start. It stops a hung hooked step and ignores the plan, bad marks and failed-here. In each group it reaches it clears the group's standing halt of S, whichever host raised it, and raises the group's halt generation, so every host of the group that holds a halt of S under a lower generation lifts it at its next heartbeat. Aimed at one host through `hosts` in the request, it orders no other host, but those changes are the group's. | It cuts running work with no drain. It does not run the hook, so what the hook would have done (a data move, a hand-over) is not done. It does not reach a held pair unless `--include-held` is given. It does not touch the halt of a group it does not reach. It does not lift a halt a host holds under a generation above any this coordinator issued (`stale_halt_here`): the force counts on from its own last generation, where `hk releases clear-halt` counts past the highest a host holds. A force to a version other than the pinned one is refused `pinned` on a host whose root pinned the service. |
| `hk hosts retry --node-id N --service S` (`Hosts.Retry`), and the coordinator's own retry of a halt at an older version | Sets aside the host's failed report of S, so the hooked update of the desired version is ordered again at the next try. The coordinator's retry does the same after it clears the halt, and when the host can take a force it orders the force of the desired version instead of the update. | It does not clear a halt and does not stop a hung step. A report of the hook's own halt (phase `halt`) is not set aside by a clear and stands until a retry. |
| `hk releases clear-halt --service S --reason R` (`Releases.ClearHalt`) | Lifts the standing halt of S and the halts hosts hold of it, so the plan orders the hosts again. | It orders nothing by itself and does not repair the host. If the cause stands, the next update halts again. It does not stop a hung step. |
| Readiness restart (automatic) | A service whose units are up and whose health URL gives no 2xx for the release's `restart_after_secs` is sent a force of the version it runs, at most `max_restarts_per_hour` times an hour. | It does not run when the release has no `readiness`, for the service `hostkeeper`, or while the host is updating the service. |
| Halt that clears itself (automatic) | A halt clears when its host reports the desired version running and healthy after an update or force that succeeded at that version. | It does not clear a halt raised at the desired version after its cutover, and never an operator's halt (`Releases.Halt`). |

The status of a halt names the command. `HaltRecord.force_command` of `hk releases status` is the
`hk releases force` command that forces that halt's host to the version desired for its group (or
the service, with no groups). It is a single line that pipes the request naming the host into
`hk`, with no connection flags: add the ones you use for every call. It is empty for a halt that
is already cleared and when no version is desired.

Which one to use:

1. **A service on its desired version that is up but not ready, or a step that hangs.** Wait for
   the readiness restart if the release declares `readiness`; its audit entries are
   `readiness_restart`, `readiness_restart_capped` (the hourly cap was reached) and
   `readiness_restart_failed`. To act at once, or when the release declares none, run the force of
   the version the host runs, for that host alone.
2. **A halt at a version older than the one now desired.** Do nothing: the coordinator retries
   the host once by itself, clearing the halt and ordering a force of the desired version (the
   audit has `clear_halt` by `coordinator`, and `repair_force_failed` when the host did not do
   it). If that failed, the host is then ordered the hooked update; read the reason, fix the
   cause, and use the force command the halt's status names.
3. **A halt at the desired version.** The coordinator does not retry it and does not clear it
   while the host's last update is the failure. Fix the cause on the host first. Then force the
   host to the desired version (the command the status names), which also lifts the halt, or,
   when the host already runs the desired version healthy and only the record is left, run
   `hk releases clear-halt`. To have the hook run again instead, on a host that halted before
   its switch (it still runs an older version), run `hk releases clear-halt` and then
   `hk hosts retry` for that host: the clear alone leaves the host at `failed_here`.
   A force of one host also clears the halt another host of its group raised.
4. **Never clear a halt while the host is still broken.** A clear orders nothing and hides the
   alert; the host halts again at the next update, or sits halted with no one told.
5. **A failed report that only needs another try** (a `failed_here` host whose reason is
   transient) is `hk hosts retry`, not a force.
6. **A pinned service.** A host whose root pinned the service defers any force to another
   version (`pinned`). A force of the pinned version that you make removes the pin; the
   coordinator's automatic forces run and leave it.
7. **To stop the coordinator acting.** Set `self_heal_paused` in the group's policy
   ([hostgroups.md](hostgroups.md)) to pause the readiness restart, the automatic retry and the
   halts that clear themselves for the group, or hold the service on the host
   (`hk services hold`) to pause them there alone. A hold also stops an operator's `Releases.Force`
   from reaching that host unless `--include-held` is given.

## Several coordinators on one database

On the database store ([coordinator-state.md](coordinator-state.md#the-database-store)) more than
one coordinator can answer heartbeats, and every rule above holds across them, because each is a
row and each heartbeat is decided over the rows
([rollout-plans.md](rollout-plans.md#more-than-one-coordinator-on-the-database)):

- A hold, an unhold, a force, a mark, a `Releases.Halt` and a `ClearHalt` are edits of the
  operations or desired state that wait for the rollout gate (`--operator-gate-wait-ms`) and are
  committed with their audit rows. Whichever coordinator took the call, the others read the change
  before they next decide, so a held pair is ordered nothing by any of them.
- A halt, a bad mark or an automatic rollback a heartbeat's decision makes is written in that
  decision's transaction (`store/postgres/decide.rs`), not in memory first. A change an operator
  made memory first (a halt, a pause, an abort) whose commit fails stands in memory of that
  coordinator, is committed again at each heartbeat, and is listed in the file of
  `--halt-marker-file`, which the database store requires, until it lands.
- When the database cannot be reached, no order, halt or rollback is decided: a host is answered
  with no new order, keeps what it runs, and asks again.
- A force's desired version is set under a new `set_seq`, so it takes its place in the queue of
  `--live-rollouts` by when it was set, on every coordinator.
- What `Hosts.Retry` sets aside and the order of `Hosts.ClearRecord` are kept in the memory of the
  coordinator that took the call, as before; the failures retried by themselves, in the memory of
  each coordinator that heard them.

Over the files one process decides over its own memory; none of this applies.

## The audit file

On the database store (`--database-dsn-file`, [coordinator-state.md](coordinator-state.md#the-database-store))
every change of the operations state, the desired state or the verdicts is one row of the table
`audit`, committed in the same transaction as the change itself, so there is no case where such a
change is written and its line is not: `audit_unavailable` is never returned for these calls there
(an enrollment change's row is the coordinator's second transaction, as on the files, and the next
start writes one that did not land: [enrollment-coordinator.md](../enrollment-coordinator.md#state-files)), and a change whose commit fails is refused `store_failed`
and changes nothing. Every row is kept (no rotation; `--audit-max-bytes` and
`--audit-retained-segments` are refused beside the database), and `Audit.List` is one query over
the table with the same filters, paging and `since_seq` cursor. The three calls below that stand
without their line stand on the database store while its session is lost: their change is in
memory, with its row, and both are committed together once the session is back
([coordinator-state.md](coordinator-state.md#the-database-store)). The rest of this section is the
file store.

Every change is one JSON line of the audit file `<ops-file>.audit`, appended and fsynced;
`Audit.List` reads it back. The file is rotated by size:

- When a line would take a file that is not empty past `--audit-max-bytes` (default 16 MiB), the
  file is sealed: renamed to `<ops-file>.audit.<n>`, `n` one past the newest segment's (1 for the
  first), and the line starts a fresh `<ops-file>.audit`. A line is never split across files,
  and a sealed segment is never written again. A line longer than the maximum is written whole,
  alone in its file.
- At each rotation the oldest segments beyond `--audit-retained-segments` (default 8) are
  deleted, so the audit holds at most the active file and that many segments. A segment that
  cannot be deleted is logged as a warning and tried again at the next rotation. Both flags
  refuse 0 at start.
- The entry numbers (`seq`) go on across files: the first line of a fresh file is the last
  number plus one. At start the coordinator reads the last number of the newest file that holds
  a line, so the numbers go on after a restart, also when the active file is empty or missing
  right after a rotation.
- `Audit.List` reads the active file and the segments kept, in number order, with the same
  filters, paging and `since_seq` cursor as over one file. A `since_seq` in a segment already
  deleted answers from the oldest entry kept; nothing in the answer says that older entries
  were deleted (the response has no field for it).
- `hostkeeper-coordinator backup` copies the active file and every segment kept, and `restore`
  writes them back under their numbers ([coordinator-state.md](coordinator-state.md)).

A change is not made without its audit line. When the line cannot be appended (a full disk, a
file that cannot be opened), the call is refused with `audit_unavailable` (gRPC `UNAVAILABLE`)
and changes nothing: `Releases.Force`, `Services.Hold`, `Releases.SetDesired` by an operator
or with targets, and every other call above that changes the ops state. Asking again once the disk has room is
safe. The line is appended before the ops file is written, so an audit line can name a change
whose ops-file write then failed (`store_failed`), or the first lines of a force refused at a
later one, never the other way round; a force, which
writes the desired state first, puts it back. On the JSON routes, whose answers are frozen, the
same refusal is `500 internal`.

Three calls still stand when their line cannot be appended, so that an operator can stop a rollout
on a full disk: `Hosts.Abort`, `Releases.Halt` and `Rollouts.Pause`. Each logs the failed append as an error and
keeps its entry in the ring of the ops file (`Releases.Status` shows the last 64); its line is
not in the audit file. The coordinator's own changes that raise protection (a halt a host
reports, a version marked bad by its failures) stand the same way. Read-only calls, `Audit.List`
included, are not affected.
