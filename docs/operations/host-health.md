# Host health: what each alert means, what to do, and the tools a host needs

Each host's daemon reads its host's hardware: on Linux the BMC's event log, rasdaemon's database,
each disk's SMART record, the kernel's log of this boot and of the boot before, the kernel's own
files, the hwmon temperatures and the host's capacity; on a Mac its panic reports, its disk's SMART
verdict, its thermal pressure and its capacity. It sends what it finds in its heartbeats, and the
coordinator keeps one hardware event log per host and derives alerts from it. This page says what
each of those alerts means and what to do about it, how to acknowledge one, rebaseline a host and
put a host back, how to give a host group's Linux hosts the tools the health reads, and what to
check by hand on a host. The design is [host-health-alerts.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/host-health-alerts.md); `hk`
is [operator-cli.md](../operator-cli.md).

An alert is shown on the console's Home page and makes its host degraded, with the alert's message
as the reason. A bad-hardware alert also takes its host out of service, cordoned for repair, until
an operator puts it back (see [Put back](#put-back)); no other alert does. Home's banner names the
hosts that need attention, and each host carries its badges. A host's page has a Hardware tab that
lists its hardware alerts with their records, with Acknowledge, Re-baseline and Put back buttons that
make the same calls as the `hk` lines below ([ui-serving.md](../ui-serving.md)).

The commands below reach the coordinator's private listener: `https://<private-listener>` is its
address, `<ca.pem>` the CA its certificate chains to, and `<token-file>` a file holding an operator
token. Every `Alerts` call takes an operator's credential: a CI token is refused with `forbidden`,
no token with `unauthorized`. A refusal prints `refused: <token>` on stderr; the tokens are in
[Refusals](#refusals).

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    alerts list
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    hardware log --host-id build-03 --severity warning
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    hardware log --host-id build-03 --component memory --since-unix 1796500000
```

`hk alerts list` lists every alert with its kind, severity, host, `finding` (what within its kind
it is about: `memory_uncorrectable/DIMM D1`, `not_monitored/rasdaemon`), the ids of the log
records it comes from, and whether it is acknowledged. `hk hardware log` lists a host's records,
newest first, each with its normalized message and the source's raw line; `--serial <serial>`
follows one machine across host ids.

## Alerts

| Kind | Severity | What it means | What to do |
|---|---|---|---|
| `hardware_fault` | the record's: warning or critical | a fault of the host's memory, CPU, PCIe, thermal, power or board in its log: an event of the last 7 days, or a condition asserted and not yet deasserted; one alert per finding, so two DIMMs are two alerts | read the record's raw line with `hk hardware log`; a critical one (an uncorrectable memory error, a CPU machine check or thermal trip, a failed power supply; never a fan, whose record past any BMC threshold is a warning at most) [cordons the host for repair](#put-back): repair it and put it back; a warning, watching whether it repeats. It ends 7 days after the event, or when the condition is deasserted |
| `capacity_regressed` | warning | the host came up with less memory, fewer CPUs, disks or network interfaces than its baseline: populated DIMM slots that do not match the inventory, `MemTotal` under the highest of the boots before by more than the larger of 1% and 1 GiB, or under 95% of the installed memory | compare `hk hardware log --component memory` with the host's inventory. One of memory, CPUs or disks [cordons the host for repair](#put-back): repair it, or, when the change was meant (a module taken out on purpose), [rebaseline](#rebaseline) it, then put it back. It ends when a report is back at the baseline, or at a rebaseline |
| `storage_failing` | the record's: warning or critical | a disk failing its SMART check, media errors growing, I/O errors, an ext4 error, a filesystem remounted read-only; or a filesystem 90% used (warning) or 97% used (critical), finding `filesystem_full/<mount>` | a disk: replace it (a critical one of a disk [cordons the host for repair](#put-back), and is put back after); a full filesystem: free space on it. It ends when the disk passes again or is gone, the event is 7 days old, or the filesystem is under 90% |
| `unexpected_reboot` | warning | the host started a new boot with no clean shutdown before it, outside a maintenance turn; one alert per boot | read the log of that boot's start (a panic report, a BMC entry, the kernel's lines of the boot before) for its cause. It ends 24 hours after the reboot |
| `service_unhealthy` | warning; critical once unhealthy for 30 minutes | a managed service whose host's heartbeats have said `unhealthy` for the coordinator's `--alert-unhealthy-secs` (default 600) or longer; not while the host is in a maintenance turn or cordoned for repair, nor while the service is updating. When at least 3 hosts, and half or more of a host group's hosts that run the service, would each raise it for one service, it is one alert of the group, which names no host | read the alert's likely cause first: an open hardware alert of the same host and boot it names is the fault to fix. Otherwise look at the service on its host (its unit's status and journal). An alert of a group is a cause they share, such as a service they all depend on being down, not each host. It has no finding, so it is not acknowledged. It ends at the first heartbeat that says the service is anything but unhealthy, or no longer lists it |
| `service_crash_loop` | critical | a managed service whose units restarted more than the coordinator's `--alert-restarts` (default 5) times in the last 10 minutes, as its daemon counts them (`NRestarts` on Linux, the `runs` ring on a Mac); a restart a maintenance turn ordered is not counted | as for `service_unhealthy`: its likely cause first, then the unit's last result and exit status, which the message gives, and its journal. It has no finding, so it is not acknowledged. It ends when the restarts of the last 10 minutes are back at or under the threshold |
| `host_not_monitored` | warning | a source of hardware events the host is expected to have (the table [Expected sources](#expected-sources)) is unsupported or unreadable on it, so its faults are not seen; finding `not_monitored/<source>`, the daemon's reason in its message | on Linux, [add the tools](#adding-the-tools-to-a-groups-linux-hosts) to the group's config package; otherwise follow the reason (a database the daemon cannot read, a program that times out). It ends at the first heartbeat that reports the source read |
| `bmc_missing` | warning | a Linux host whose BMC is absent (no `/dev/ipmi0`) or does not answer twice in a row: the BMC's event log, which outlives a crash, cannot be read. While it stands, the BMC's event log is not also `host_not_monitored` | load the IPMI driver (`ipmi_si`, `ipmi_devintf`) or fix the BMC; every Linux host is expected to have one. It ends at the first read the BMC answers |
| `silent_host` | critical | the host has not heartbeated for the coordinator's `--alert-silent-host-secs`: it is off, cut off, or its daemon is down | reach the host (its console, its BMC); its alerts and records stay, shown as of its last heartbeat. It ends at its next heartbeat |

### Acknowledge

An acknowledgement says an operator has seen an alert and what was done. The alert is still
derived: it stays listed, flagged `acknowledged`, and stays a reason on its host's page. It comes
back unacknowledged when the host starts a new boot or the alert gets worse (a warning that turns
critical). Name the alert by its host and its `finding`, as `hk alerts list` prints it, and write
notes: 1 to 120 bytes, no control character. Any operator may acknowledge; the call is an entry of
the audit log under the caller's name, with the notes as its reason, and a `note` record in the
host's hardware event log.

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    alerts acknowledge --host-id build-03 --finding "memory_uncorrectable/DIMM D1" \
    --notes "DIMM D1 ordered; host stays in service until it arrives"
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    alerts acknowledge --host-id build-03 --finding not_monitored/rasdaemon \
    --notes "config package with the tools is in the group's next deployment"
```

Without notes it is refused `notes_required`; with no current alert of that host and finding,
`unknown_alert`.

### Rebaseline

A rebaseline makes the host's last capacity report its baseline (and confirms a first baseline that
had no installed memory from the inventory to check it against), and ends each `capacity_regressed`
of the host. Use it after a change that was meant, never to silence a host that lost a DIMM.

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    alerts rebaseline --host-id build-03 --notes "two NICs removed for the new rack layout"
```

With no baseline or no capacity report of the host it is refused `unknown_host`. A host whose
inventory record carries its installed memory is judged against it from its first report; one with
none keeps its first report `unconfirmed` until a rebaseline or the inventory fills it.

### Put back

A host whose maintenance turn halted (a drain, an update or a check that failed) stays out of
service, cordoned, until an operator puts it back; see
[maintenance.md](maintenance.md#put-back). Its `--reason`, what was done, is required: it is the
put back's notes, written to the host's hardware log and to the audit entry.

A host with bad hardware is cordoned for repair by the coordinator itself: a critical
`hardware_fault`, a `capacity_regressed` of memory, CPUs or disks, or a critical `storage_failing`
of a disk gives it a repair run of its own, by `coordinator`, which drains it and holds it halted;
the alert `maintenance_halted` says so, and the host is ordered no package. Repair it, then put it
back with the repair run's id (`hk maintenance list` shows it); see
[maintenance.md](maintenance.md#a-host-cordoned-for-repair). A host put back while its alert still
stands is not cordoned again by that alert; say in the reason why it went back.

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    maintenance put-back --run-id run-1796529600-1 --host-id build-03 \
    --reason "DIMM D1 replaced; memory test passed"
```

## Adding the tools to a group's Linux hosts

A Linux host needs three things the health reads, none of which hostkeeper installs or configures:

- **smartmontools** (`smartctl`), which reads each disk's own health record;
- **rasdaemon**, which records the kernel's hardware error events (memory errors by DIMM, CPU
  machine checks, PCIe errors) in a database that outlives a reboot;
- **a persistent journal**: the directory `/var/log/journal`, which makes journald, at its default
  `Storage=auto`, keep the journal on disk, so the kernel's lines of the boot before a crash can be
  read after it.

They are installed through the group's config package of hostkeeper, `hostkeeper-config-<group>`
(the config package that owns `/etc/hostkeeper/`, [hostgroups.md](hostgroups.md)): it depends on the
two tools and owns the directory. The package is the operator's own, built by the operator's CI,
so the tools arrive as every package does, by the group's plan, are canaried with it, and leave
with the group. A group with no such package, or one without these lines, gets none of the tools,
and each of its hosts is `host_not_monitored` for the sources it lacks.

The lines to add to the package's `nfpm.yaml` are the template
[packaging/config-template/hostkeeper-config.nfpm.yaml](https://github.com/komira-ai/hostkeeper/blob/main/packaging/config-template/hostkeeper-config.nfpm.yaml):

```yaml
depends:
  - smartmontools
  - rasdaemon
contents:
  - dst: /var/log/journal
    type: dir
    file_info:
      mode: 02755
      owner: root
      group: systemd-journal
```

A package built without nfpm adds the same: in a Debian `control` file the line
`Depends: smartmontools, rasdaemon` (joined to the package's other dependencies), and in its tree
the directory `/var/log/journal`, owned by `root:systemd-journal`, mode `2755`; in an RPM spec
`Requires: smartmontools rasdaemon` and `%dir %attr(2755,root,systemd-journal) /var/log/journal`.
The owner, group and mode are those systemd's own rule for the directory gives it, so a
distribution whose systemd package also ships the directory shares it without a conflict.

Then, once a host has the new package:

- rasdaemon's service is started by its own package (`systemctl status rasdaemon`); on a
  distribution that does not start it, the config package's hook starts it in its `cutover`.
- The journal is kept on disk from the next boot. To begin at once, run `journalctl --flush` (or
  have the hook's `cutover` run it).
- Within a minute the daemon reads `rasdaemon` and `journal`, and within the hour `smart` (its
  period); each `host_not_monitored` of the host ends at the heartbeat that reports its source
  read.

A Mac needs nothing installed: its sources are part of macOS. An OpenRC host has no systemd
journal, so its `journal` stays unsupported: acknowledge its `not_monitored/journal` with notes
that say so.

### Expected sources

The sources each host is expected to have, as the daemon names them; any of them unsupported or
unreadable is `host_not_monitored`. The daemon reads other sources too (`hwmon`, `sysfs`, `smbios`),
which raise no alert when the host lacks them.

| Source | Platform | What it reads | When it is not monitored |
|---|---|---|---|
| `sel` | Linux | the BMC's event log, through `/dev/ipmi0` | no device, or the BMC does not answer: load the IPMI driver or fix the BMC (and see `bmc_missing`) |
| `rasdaemon` | Linux | rasdaemon's database, `/var/lib/rasdaemon/ras-mc_event.db`, read-only | no database: install rasdaemon (above) and make sure its service runs; unreadable: its reason (a database in WAL mode, malformed) |
| `smart` | Linux | `smartctl --json` of each disk, hourly | `smartctl` is not installed: install smartmontools (above); a disk that reports no SMART (a virtual disk) is unsupported too |
| `journal` | Linux | the kernel's lines of the boot before, from the persistent journal, and of this boot, from `/dev/kmsg` | no `/var/log/journal`: add the directory (above) |
| `panic` | Mac | the panic reports of `/Library/Logs/DiagnosticReports` | the reports cannot be read: its reason |
| `diskutil` | Mac | the internal disk's `SMARTStatus`, every 15 minutes | the disk reports no SMART status, or `diskutil` gives another word |
| `thermal` | Mac | `pmset -g therm`, and `powermetrics` under a thermal limit | `pmset` or `powermetrics` failed: its reason |
| `system_profiler` | Mac | `system_profiler` and `sysctl`: the memory, the processors and each internal disk | `system_profiler` failed or timed out: its reason |

## Check on a host

What the health assumes of a host and cannot see from the coordinator, to check by hand on one host
of each model before relying on its alerts, and again after a firmware or distribution upgrade.
Every command reads; none writes. Never clear the BMC's event log (`ipmitool sel clear`) or delete
its entries: they are the evidence, and the daemon never does either.

### Linux

1. **The BMC answers in-band.** `ls -l /dev/ipmi0` exists, and `ipmitool mc info` and
   `ipmitool sel info` answer. A host with no BMC is a misconfiguration (`bmc_missing`).
2. **The BMC names the DIMM slots.** `ipmitool sdr type Memory` lists the slots by the names the
   board's silkscreen gives (`DIMM_D1`), which become the records' subjects.
3. **APEI and GHES are present**, so firmware-first memory errors reach the kernel:
   `ls /sys/firmware/acpi/tables/` lists `HEST` (and `BERT` for errors of the boot before), and
   `journalctl -k -b | grep -i -e ghes -e apei` shows them enabled.
4. **rasdaemon's tables.** `systemctl status rasdaemon` is active, and
   `sqlite3 -readonly /var/lib/rasdaemon/ras-mc_event.db .tables` lists `mc_event`, `mce_record`,
   `aer_event`, `mf_event` and `disk_errors` (a table the release lacks is passed over).
   `sqlite3 -readonly /var/lib/rasdaemon/ras-mc_event.db 'pragma journal_mode'` answers `delete`:
   a database in WAL mode is `unreadable`.
5. **SMART reads.** `smartctl --json=c --nocheck=standby --info --health --attributes /dev/<disk>`
   answers each physical disk with `smart_status`.
6. **The journal is persistent.** `ls -ld /var/log/journal` is `drwxr-sr-x root systemd-journal`,
   and `journalctl --list-boots` lists the boots before this one.
7. **The memory the kernel sees.** `grep MemTotal /proc/meminfo` is within a few hundred MiB of the
   installed memory of the host's inventory record, and at least 95% of it (the firmware and the
   kernel keep the rest); a host whose inventory carries the installed memory is judged against it
   from its first report.
8. **What SMBIOS shows of the DIMMs.** `dmidecode --type 17` lists each slot with its size; the
   populated slots number the inventory's modules and their sizes sum to its installed memory. After
   a DIMM is disabled by the firmware (or taken out), check what the board reports for its slot: a
   board that still lists a disabled module is caught only by `MemTotal`.
9. **A BERT record after a crash.** After a host's first fatal hardware error, the lines
   `journalctl -k -b -1 | grep -i -e bert -e "hardware error"` show how the firmware reports it.

### Mac

1. **Panic reports are readable.** `ls /Library/Logs/DiagnosticReports` lists the `.panic` and
   `.ips` reports, and the host's `panic` source is not `host_not_monitored`.
2. **Thermal readings.** `pmset -g therm` answers with no warning level on an idle Mac, and
   `sudo powermetrics --samplers thermal -n 1` prints `Current pressure level: Nominal`.
3. **The disk's SMART verdict.** `diskutil info -plist disk0` holds `SMARTStatus` `Verified`.
4. **The capacity.** `system_profiler -json SPHardwareDataType SPNVMeDataType` lists the memory,
   the chip and each internal disk with its size and serial; `sysctl -n hw.memsize` is the memory
   in bytes.
5. **Memory errors are not monitored on Apple silicon**: there is nothing to check.

## Refusals

| Token | When |
|---|---|
| `unauthorized` | no credential |
| `forbidden` | a CI token, or another credential that is not an operator's |
| `store_failed` | the alerts, the baseline or the log could not be read or written; the audit entry, once written, stands, and asking again is safe |
| `notes_required` | no notes, or only white space |
| `invalid_request` | notes over 120 bytes or with a control character, a host id that is no node id, an empty or over long finding |
| `unknown_alert` | the host has no current alert with that finding |
| `unknown_host` | no baseline, or no capacity report, of the host |
| `audit_unavailable` | the audit entry could not be written, so nothing else was |
