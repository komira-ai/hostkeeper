# macOS

What hostkeeper does differently on a Mac (design section 5.9). The update flow is the same as on
Linux: an order, the five steps of the hook, a step record, a verdict. This page says what the
code in this repository does on a Mac today.

## Built

### Package verification

On a Mac, the unpack of a package (`hostkeeper-unpack`, `unpack` with `Platform::MacOs`) adds
two checks to the archive rules, after the archive's SHA-256 is checked and before the manifest
is read or the tree is sealed:

- no entry of the unpacked tree, file or directory, carries a `com.apple.quarantine`
  extended attribute. The archive rules already refuse every extended attribute in the tar
  bytes; this check is on the tree on disk, because macOS can add the attribute when a tool
  writes files, whatever the archive held;
- every Mach-O file of the tree (found by its magic number) has a valid code signature of its
  own bytes, as `codesign --verify --strict` judges it: ad-hoc or any identity. It is not a
  check of a team identity or of notarisation; which signers the daemon trusts is the
  package's attestation (design section 5.5, step 2). Hook scripts and other files that are
  not Mach-O have no signature and are not checked.

The daemon on a Mac gives the unpack its real check (`hostkeeper_daemon::mac::HostMacVerify`):
the attribute is read with `getxattr` on the entry itself, never through a link, and the signature
is judged by `/usr/bin/codesign --verify --strict <path>`, run with that fixed argument list, no
shell, an empty environment, at most 64 KiB of each output stream kept, and killed after 30
seconds. `codesign` exit 0 is a valid signature; exit 1 is `unsigned` when it says the file is
`not signed at all` and `invalid_signature` with its words otherwise; any other end means the check
was not made.

A quarantined entry, an unsigned binary or an invalid signature fails the order: `Failed`, class
`release`, reason `bad_archive`, with the relative path in the detail. A check that cannot be
made (the tool could not run, was killed or did not finish) is `Deferred`, class
`environment`, reason `verify_unavailable`: the package is not judged bad. In every failing
case the staging directory is removed and nothing is sealed or published. On Linux neither check
runs.

### Live leases: `leases_live`

A Mac that holds live leases defers an update rather than cut them. The service's own hook
decides it, in `prepare`, after undoing anything it placed: it exits `75` with the line

```json
{"class":"environment","reason":"leases_live","retry_after_secs":60}
```

The daemon never decides `leases_live` itself. It reads the exit like any other `75` from
`prepare`: no cutover is attempted, the hook's `rollback` runs as after any deferred `prepare`,
and the order ends `Deferred` with the hook's reason and retry time.
The token is `hostkeeper_hook::REASON_LEASES_LIVE`, beside `drain_bound`.

### Self-update hand-over

hostkeeper updates itself by a hand-over (design section 4.3 of
[two programs](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/two-programs.md)): the daemon stages the new binary as `versions/<N>`
(a release whose program is a runnable directory, the program and the `lib/` of libraries it loads from
beside it, as the Mojo programs are, as the directory `versions/<N>/` holding `hostkeeper` and `lib/`:
step H33 of [the Mojo design](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/mojo-hostkeeper.md)), points the link `next` of the binary directory at it, writes the record as waiting for the
restart into `N` with a start count of 0, and exits 0. `current` is not moved. launchd starts the
job's program again (`KeepAlive`), and the binary `current` names, the old one, execs `next`
while the count lasts, raising it at each exec; the new binary's start finishes the switch and
confirms the update. After three starts of the new binary that do not settle the update, the old
binary settles it `Failed` and runs. There is no fallback job on a Mac, and no unit on Linux:
launchd's relaunch pause (10 seconds, below) paces the tries, and the Mac fallback is tested under
the real launchd (`a_next_binary_that_cannot_start_is_fallen_back_from_under_launchd`).

A release before 0.1.194 cannot update to this one (its floor, `OLDEST_READER`), so the daemon
writes, reads and removes no fallback job, and the binary has no `self-update-fallback` verb.

The plist is the daemon's own `LaunchDaemons` plist, the one
`hostkeeper_launchd::plist::daemon_plist` renders (see
[One daemon, run by launchd](#one-daemon-run-by-launchd)). Its program is the installed binary,
`/usr/local/bin/hostkeeper` (`hostkeeper_launchd::plist::INSTALLED_BINARY`), run as `daemon`.
Started from that path, the daemon seeds the binary directory of hostkeeper's own update when
`current` starts nothing and execs `current`
(`/var/lib/updater/state/hostkeeper/bin/current`, the path `hostkeeper_daemon::selfupdate::binary_dir`
derives from the daemon's state directory), the link a self-update switches to the new binary,
with its own arguments (`hostkeeper_daemon::packaged`), at each start; so launchd's job runs the
binary the last update chose. `KeepAlive` is plain `true`, the counterpart of the unit's
`Restart=always`, because the daemon exits cleanly after switching to a new binary and must be
started again, from what `current` names then. When that version is a runnable directory, the start
execs its program by its own path, `versions/<version>/hostkeeper`, not through `current`, so the
loader finds `lib/` beside the file it maps (`hostkeeper_daemon::packaged::exec_path`); the seed stages
the installed binary as one when `/usr/local/bin/lib` is beside it. It sets no `ThrottleInterval`: launchd waits its
default 10 seconds between two starts.

launchd has no counterpart of the Linux package unit's `ExecStartPre=`, and needs none: the job's
program is the installed binary, which seeds the binary directory at each start. A `current` that
later starts nothing (removed by hand, or a link to a version that is gone) is seeded again by the
next start, since the installed binary, not `current`, is what launchd runs.

### Enrollment claims

A Mac's enrollment request claims its serial number (`IOPlatformSerialNumber`) and its platform
UUID (`IOPlatformUUID`), in the `mac_serial` and `platform_uuid` fields of the claims; the Linux
claims (machine id, DMI serial and product uuid, network addresses) are left empty.
`hostkeeper_enroll::MacClaims` reads them from the output of
`ioreg -rd1 -c IOPlatformExpertDevice` through a port, and `parse_ioreg` parses it. Unlike a
Linux claim, which is absent when it cannot be read, a missing or malformed Mac value is an error
that stops enrollment before any request is posted. No placeholder is ever sent.

### launchd adapters, behind ports

The crate [`hostkeeper-launchd`](https://github.com/komira-ai/hostkeeper/tree/main/crates/hostkeeper-launchd) holds the launchd side of the
ports the daemon already has: labels, the plists of the daemon, of a step job and of a service package's job, the
`launchctl` port and its reader of `launchctl print`, the observer's service manager and
process probe, the unit control of the linking side, and the step launcher. It is tested against
fakes on Linux, and on a Mac in the device run below.

The daemon picks its adapters by the platform it was built for
(`hostkeeper_daemon::adapters::Adapters::for_platform`): on a Mac the step launcher, the
observer's service manager and process probe, and the unit control over `launchctl` and
`/Library/LaunchDaemons`, the package check above, and the Mac claims; on Linux the systemd
step launcher, observer and unit control (`systemctl`), and no package check. Each set names the
unit the daemon runs as, which the observer watches as the service `hostkeeper`: on a Mac the
daemon's job `dev.hostkeeper.hostkeeper`, since the macOS package of hostkeeper names no unit
(docs/service-observation.md, "The daemon's own service"). For the same reason an `activate` of
that package disables no job (a job is disabled only when the previous version's `run` named it and its plist is gone)
and enables the daemon's job itself, so a self-update leaves the job loadable after a reboot; the daemon also checks at each start and heartbeat that its job is not marked disabled
and enables it again when it is ("The daemon keeps its own job enabled"). The daemon binds no socket; the platform's run directory (`/var/run` on a Mac) holds the `updater` directory of the registration-socket cleanup.

#### One daemon, run by launchd

On macOS the daemon is one launchd daemon run as root, the same `hostkeeper daemon` as on Linux.
Its label is `<REVERSE_DNS_PREFIX>.hostkeeper`, with `REVERSE_DNS_PREFIX` = `dev.hostkeeper`. The
maintainers must confirm the prefix before any Mac enrolls, since a label is the identity of a job.

| what | where |
|---|---|
| config | `/etc/hostkeeper/hostkeeper.toml` |
| stores config | `/etc/hostkeeper/stores.toml`, optional; without it the one store is `release_channel` (docs/design/packages.md section 7). On a managed Mac the daemon's start writes it from the managed preferences of `dev.hostkeeper.stores` when that domain is there, replacing a file that differs |
| macos-pkg signers | `/etc/hostkeeper/macos-pkg.toml`, optional, read at the start of a Mac only; on a managed Mac the daemon's start writes it from the managed preferences of `dev.hostkeeper.macos-pkg` when that domain is there, replacing a file that differs; a file that is not sound (a link, not root's, writable by others, not TOML of the signers) stops the start with the config exit status |
| state directory, packages directory | as on Linux (`/var/lib/updater/state`, `/var/lib/hostkeeper/packages`); both exist on macOS |
| facts file | as on Linux, `/var/lib/hostkeeper/facts.json` (`--facts-file`; the plist passes no flag, so the default holds), mode 0644; its `platform` is `darwin-arm64`, the name the daemon's heartbeat gives |
| run directory | `/var/run` (macOS has a read-only root and no `/run`); the daemon binds no socket there |
| units linked from a package | `/Library/LaunchDaemons/<label>.plist`, a link to `<packages>/<service>/current/units/<label>.plist` |
| the daemon's plist program | `/usr/local/bin/hostkeeper daemon`, which seeds the binary directory when `current` starts nothing and execs `/var/lib/updater/state/hostkeeper/bin/current` |
| the `hostkeeper` of the command line | `/usr/local/bin/hostkeeper` |
| the daemon's logs | `/var/log/hostkeeper/daemon.out.log` and `daemon.err.log` |

The daemon's plist runs `hostkeeper daemon` at load and keeps it alive. It names no user, no
sandbox profile and no environment.

#### The daemon keeps its own job enabled

launchd keeps an override database for the system domain, and a job marked disabled there is not
loaded at boot: a Mac whose daemon's job is marked disabled comes back from a reboot with no
daemon, and nothing on the host says why. The mark is not in the job's plist and a restart does not
clear it. An installer, an operator's `launchctl disable` or an earlier release's self-update can
leave it.

The Mac's daemon (`hostkeeper_daemon::own_job`) therefore checks its own job,
`dev.hostkeeper.hostkeeper`, once at its start and after every heartbeat:

1. It runs `launchctl print-disabled system` and reads the line of its label
   (`"dev.hostkeeper.hostkeeper" => disabled`, or `=> true` before macOS 13;
   `hostkeeper_launchd::launchctl::parse_disabled`). A label the output does not list, one it
   lists as enabled, and a line that is not of that shape count as not disabled, and nothing else
   is run.
2. A job marked disabled gets `launchctl enable system/dev.hostkeeper.hostkeeper`, and the daemon
   writes one line to `daemon.err.log`:
   `hostkeeper daemon: level=error alert=own_job_disabled the launchd job ... was marked disabled, so it would not have started after a reboot; it was enabled again`.
   The job stays enabled, so the line is written once per mark and the next check says nothing. An
   `enable` that fails writes the same alert with the failure (`... is marked disabled, ... and it could not be enabled: <why>`), and the next check tries again.
3. A `print-disabled` that fails (it did not start, did not end within its deadline, exited
   non-zero, or wrote text that is not UTF-8) writes
   `level=error alert=own_job_check ...` with the failure, at every check that fails.

A check never stops the daemon or its heartbeat: the heartbeat and the watchdog notice are sent
first, each `launchctl` command has its own deadline (5 seconds), and every failure is a line and
a return. The alerts are lines of the daemon's log, as every alert the daemon raises
(`own_package`, `start_incomplete`, ...): the coordinator is not told and shows no alert row for
them, so a fleet watches `alert=own_job_disabled` in `daemon.err.log`. Linux (systemd and OpenRC)
has no such check and runs no `launchctl`.

#### The daemon's logs

launchd appends the daemon's standard output to `/var/log/hostkeeper/daemon.out.log` and its
standard error to `/var/log/hostkeeper/daemon.err.log`, the `StandardOutPath` and
`StandardErrorPath` of its plist. launchd does not make the directory of those files, so the pkg
installs `/var/log/hostkeeper` (root and wheel, 0755), empty.

The pkg also installs `/etc/newsyslog.d/hostkeeper.conf` (root and wheel, 0644), which macOS's
`newsyslog` reads. It has one entry for each of the two files, taken from the same paths the plist
names:

| field | value | meaning |
|---|---|---|
| owner, mode | `root:wheel`, `640` | the new empty file and the archives are readable by root and wheel only |
| count | `5` | five archives are kept (`.0` to `.4`); the oldest is deleted |
| size | `10240` | a file is rotated when it reaches 10 MiB |
| when | `*` | never rotated by time |
| flags | `NJ` | no process is signalled; the archives are bzip2-compressed (`.bz2`) |

Each file therefore takes at most about 10 MiB, plus five compressed archives of up to 10 MiB of
text each. No process is signalled because the daemon has no pid file and does not open the files
itself: launchd opens them when it starts the daemon. Until the daemon next starts (a self-update
restarts it, as does a reboot), it keeps writing to the file it was started with. After a rotation
that file has been renamed and compressed, so the output the daemon writes between the rotation
and its next start is not kept. The daemon writes only its errors and alerts there, so a file
seldom reaches the size.

#### A hook step is one launchd job

`hostkeeper_launchd::LaunchdLauncher` is the step launcher of a Mac: it implements the step
runner's `StepLauncher`, the trait `SystemdLauncher` implements on Linux, under the same
contract. Each step runs as one transient launchd job in the system domain, as root, with the
label `<prefix>.hostkeeper.step.<service>.<step>.<generation>`, read from the step's unit name
`updater-<service>-<step>-<generation>`. The job is there for the kill of the step's process
group and the capture of its output only: its plist has no sandbox profile, no `UserName` and no
`KeepAlive`, and it has no rights, because a hook runs as root from a verified release (design
5.3 and 5.9). A step that is tried again keeps its label, so a resumed run finds and stops the
same job.

One run of a step:

1. the call is checked as on Linux: the executable and the params file are absolute paths, and
   the executable is an executable file (a missing one is a hook that did not start);
2. a job of the same label still loaded from an earlier run is booted out;
3. `/var/run/hostkeeper/steps/<label>/` gets the job's plist, `<label>.plist`, and two empty
   files, `stdout` and `stderr`, which the plist names as the job's output (launchd appends to
   them, so nothing of an earlier run is read as this one's);
4. `launchctl bootstrap system <plist>` loads the job, and `RunAtLoad` starts it;
5. `launchctl print system/<label>` is read every 500 ms until the job has ended (no process,
   and a last exit code or a terminating signal) or is no longer loaded;
6. the last 1 MiB of each output file is kept, as on Linux, and the last line of the kept
   standard output is the step's report; the job is booted out (unloaded) and its directory
   removed.

A step that is not one of the five of an update (the hook's `uninstall`, a `[hook] boot` step, and the `drain` and `resume` steps a maintenance run will run)
runs the same way, as one job: `<hook> <hook args> <step> --params <file>`, bounded by the bound
it is given: a number of seconds, or no bound (a `drain` whose run names no deadline), and then
the job is never booted out for its time. The unit of a `[hook] boot` step is
`updater-<service>-boot-<generation>`, whatever the step's name, and its label
`<prefix>.hostkeeper.step.<service>.boot.<generation>`.

Hostkeeper's own update asks nothing of the new binary: a release is judged by its floor alone
(the README's self-update section).

| how the job ended | the step's exit |
|---|---|
| `last exit code = N`, no terminating signal | code `N` |
| a terminating signal | no code: a failed step |
| still running at the step's bound | booted out by the launcher, no code: a failed step |
| no longer loaded (stopped) | no code: a failed step |

launchd has no counterpart of `RuntimeMaxSec=`, so the launcher enforces the bound itself: a
step bounded at `n` seconds that is still running at the first read at or after `n` seconds is
booted out. A `prepare` declared with `prepare = 0` runs under the updater's ceiling of 3600 s
and is booted out there like any bounded step; a run with no bound at all (a maintenance `drain`
with no deadline) is never booted out, and nothing but the hook's own end ends it. Because the bound is the launcher's, a bounded
job outlives a daemon that dies while it runs; the daemon, back, finds the step `running` in its
record and stops its job by name before it runs the step again.

Stopping a step is `launchctl bootout system/<label>`, which waits for the job to end: launchd
sends `SIGTERM`, then `SIGKILL` to the job's process group after its exit timeout (launchd's
default; the plist sets none). A label that is not loaded is stopped already, so a second stop,
or a stop of a step that has ended, is not an error.

A step file that cannot be read keeps nothing of that stream (the report is then `{}`, and the
exit code decides). A failure of `launchctl` (a load that fails, a read that fails, a boot-out
at the bound that fails) is a failure of the launcher, not of the step: the launcher boots the
job out once more and removes its directory, and the runner leaves the step `running` and stops
with the error (resume stops the job by name if it is still there).

The equivalence tests (`crates/hostkeeper-launchd/tests/equivalence.rs`) run the same scenarios
against both launchers through the trait: a bounded step that overruns is stopped at its bound
and failed, an unbounded one is not, a double stop is `Ok`, and the capture keeps the tail. The
real `launchctl` run is not part of the pull-request check (no Mac runs there): the host's
launcher, `LaunchdLauncher::system`, is compiled on macOS only.

#### Service state

The state of a service is read from `launchctl print system/<label>`:

| launchd | state |
|---|---|
| running | active |
| spawn scheduled | activating |
| xpcproxy (launchd's spawn helper runs, before the job's program does) | activating |
| waiting or not running, last exit 0 or none | inactive |
| waiting or not running, non-zero last exit or a terminating signal | failed |
| the label is not loaded | not found |

A `launchctl` that fails, times out, or prints text the reader does not understand is unobserved:
the observer reports an error and never a state. The output of `launchctl print` is not a stable
interface; the reader is written against hand-made samples and is to be checked against output
captured on a device.

#### Process identity

The process behind a unit is identified by its pid and start time, and the file it runs is found
with `proc_pidpath`. A path names a file, and a new file can be renamed over that path while the
process runs, so the probe also reads the device and inode of the executable the process has
mapped (`proc_pidinfo` with `PROC_PIDREGIONPATHINFO`: the lowest region backed by a regular file,
the main executable's text, read from the mapped vnode and not from a path). The path's device and
inode must be the image's, and the same again on the file opened to hash it;
otherwise the round is `unobserved` (`proc_error`), never a version confirmed from the new file.

What the device run found on macOS 15 (arm64):

| case | `proc_pidpath` | the image's (device, inode) | the probe |
|---|---|---|---|
| file unchanged | the path it was started from | the file's | its digest |
| a new file renamed over the path | the same path, still | the old file's, not the path's | refused: the path is not the file the process runs |
| file unlinked | fails (`ENOENT`) | the old file's, still | refused (no path) |
| started through a symlink | the link's target | the target's | its digest |
| a path longer than `PROC_PIDPATHINFO_MAXSIZE` | cannot be made: macOS refuses a path over 1024 bytes (`ENAMETOOLONG`), so no process runs from one | | |
| run by another user | not started on the runner: the scratch directory is not open to `nobody` | | |

So `proc_pidpath` alone is not enough: after a rename over the path it still names the path, whose file is then another. With the image's device and inode it is: a replaced or unlinked file is refused, and never read as the new version.

#### The sealed executable

The digest of the running executable is compared with that of the executable sealed with the
recorded version, as on Linux. On a Mac the first `[units] run` entry is a launchd label, and the
sealed executable is the one its `units/<label>.plist` starts: the string of the plist's `Program`
key when it has one (launchd starts that file then), else the first string of its `ProgramArguments`
array, read with XML comments skipped and character references decoded
(`hostkeeper_placed::lint::plist_program`, the parser the placed-unit lint reads plists with). The
path rules are those of a systemd unit's `ExecStart=`: the path must go through
`<packages>/<service>/current/`, as the host spells the packages directory, and the rest of it be
plain names with no `..` component (an empty or `.` component inside the path is dropped, as a path
reads it); the file hashed is the one at the same place under the version's own directory. A program
anywhere else, a `Program` key not followed by a string, a plist with neither key, or a file that
cannot be read gives no digest, and the recorded version is then reported unconfirmed
(`version_unconfirmed`), never confirmed from another file.

#### Units in a package

A package's `units/` may hold `<label>.plist` files. A label is the service name or starts with
`<service>.`. The manifest's `[units] run` then names labels instead of systemd unit names.
The plists of a service package are rendered by `hostkeeper_launchd::service_plist`: the program and
its arguments, `RunAtLoad` false, and a `KeepAlive` that holds the job alive only while a given path
exists, so a slot without its marker file never starts.

The daemon places them as it places systemd units (design section 4.7, "Placed paths"): each
`units/<label>.plist` is linked at `/Library/LaunchDaemons/<label>.plist`, pointing at
`<packages>/<service>/current/units/<label>.plist`, and recorded in `placed.json`. A plist's label
must be the service's name or start with `<service>.`. A `run` label gets no `WantedBy=` link and
needs no `[Install]` section: launchd loads every plist of its directory at boot, so the placed
link is what enables the job. At each switch of an update (before `cutover`, and back before
`rollback`) and after a removal, the unit control (`hostkeeper_launchd::LaunchdUnitControl`) acts on
the links that are new, re-pointed (`current` moved, so the link resolves to another file) or gone
since its last reload: a job whose link is new or re-pointed is booted out if launchd holds it and
bootstrapped from its link, and a job whose link is gone is booted out. Loading a job does not
start it (the plist's `RunAtLoad` and `KeepAlive` decide that), so the hook finds both slots
loaded and starts the one it wants with `launchctl kickstart`. A job is stopped by its label: an
uninstall boots out each `run` label, then removes every placed link.

A stop of the unit control (`stop_unit`, and the boot-out of a reload) returns only once launchd
no longer holds the job. `launchctl bootout` can exit 0 while launchd still drains the job: it has
sent `SIGTERM` and removes the job only when its cleanup runs, which a device showed 60 seconds
later. A start in that time (a force's start of the new version, a built-in step's restart) finds
the job still loaded, so it bootstraps nothing, and launchd then removes the job, leaving the
service down. So after a bootout the unit control prints the job (`launchctl print system/<label>`) right away and then every second until it is not loaded, for at most
`--launchd-unload-secs` seconds (default 300); a job still loaded then fails the stop with an
error naming the bootout of its label and its last printed state. The stop never kickstarts or
kills the job itself. The start that follows finds the job not loaded and bootstraps it from its
plist.

### The Mac never sleeps

A build Mac that goes to sleep stops heartbeating (the coordinator logs that the host has not
heartbeated, about every 16 minutes of DarkWake maintenance wakes). At each start the daemon
(`crates/hostkeeper-daemon/src/keep_awake.rs`) reads `pmset -g custom` and makes what differs by one
`pmset -a` command: `sleep`, `disksleep`, `standby`, `autopoweroff` and `powernap` are 0,
`autorestart` is 1 (start again after a power loss) and `womp` is 1 (wake for network access).
`displaysleep` is left as it is, and a key the Mac does not list is not set. Each change is logged
once (`keep_awake: pmset sleep was 1, set to 0`); a Mac that is set already gets no command. The
daemon runs as root, which is all `pmset` needs (no Full Disk Access). `keep_awake = false` in the
daemon config (a boolean, default `true`, so no per-host config) turns it off. The settings are
made at each start of the daemon, not watched in between; the heartbeat does not report them.
A configuration profile is the other way to hold power settings on a managed Mac; the daemon is
what ships, so a Mac needs nothing but hostkeeper.

### macOS installs no update by itself

macOS keeps its own setting for installing macOS updates by itself, `AutomaticallyInstallMacOSUpdates`
in `/Library/Preferences/com.apple.SoftwareUpdate.plist` (System Settings, "Install macOS updates"),
and sets it to 1 by default. On, macOS installs an update and restarts the Mac with no drain, in the
middle of a build; a Mac's macOS updates are a maintenance run's alone
([design/maintenance-updates.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/maintenance-updates.md) 5.8). So at each start the daemon
(`crates/hostkeeper-daemon/src/auto_install.rs`), right after it keeps the Mac awake, reads the key
with `defaults read` and, unless it reads `0`, sets it off with
`defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticallyInstallMacOSUpdates -bool false`.
The change is logged once (`auto_install: AutomaticallyInstallMacOSUpdates was 1, set to 0`, or
`was unset`); a Mac that has it off already gets no write; a `defaults` that fails is logged as an
error and the start goes on. There is no setting to keep it on: no Mac hostkeeper updates should
install macOS by itself. The other keys of that file (automatic download, checks, security
responses) are left as they are. Device management's own key of that name is a conflict the daemon
reports instead ([Maintenance facts](#maintenance-facts)). The file is readable by every user, so
`defaults read /Library/Preferences/com.apple.SoftwareUpdate AutomaticallyInstallMacOSUpdates` in
the administrator's `hk ssh` session, with no `sudo`, shows the key as the daemon left it.

### Full Disk Access

Full Disk Access is a privacy grant that an administrator gives the daemon with a configuration
profile (docs/operations/mac-full-disk-access.md). The daemon
(`crates/hostkeeper-daemon/src/full_disk_access.rs`) tells whether the grant is in force, and the
coordinator shows it; nothing decides on it yet, and the daemon does not read the profile store,
which is itself guarded.

What is checked: the daemon lists one directory only the grant allows,
`/Library/Application Support/com.apple.TCC`. It opens the directory and reads one entry; it opens
no file inside it, so the privacy database is never read. The listing is behind a port, so the
logic is tested on Linux against fakes and scratch directories.

The states, as the daemon reports them in `HeartbeatRequest.full_disk_access`:

| State | When |
|---|---|
| `GRANTED` | the directory could be listed |
| `NOT_GRANTED` | the system refused the listing for want of permission (`EPERM` or `EACCES`) |
| `UNDETERMINED` | the listing failed in any other way; the error is logged |
| `NOT_APPLICABLE` | the host is not a Mac (a Linux daemon runs no check) |
| `UNSPECIFIED` | not reported: a daemon that predates the field, or a heartbeat by the JSON route, which carries none |

When: once at the start of the daemon, and again when a heartbeat reads the state and the last
check is 60 seconds old or more (`RECHECK_SECS`, on the daemon's unix clock), so a profile
installed or removed shows at the first heartbeat 60 seconds or more after the last check, with no restart. The daemon logs one line at the
start (`full disk access: granted`) and one line whenever the state changes
(`full disk access: not_granted -> granted`); a check that finds the same state logs nothing.

Where it shows: the coordinator keeps the last state of each host in memory (a restart forgets it
until the host's next heartbeat; a number it does not know reads as `UNSPECIFIED`), and
`hk hosts get --node-id <host>` answers it as `host.fullDiskAccess` (`hosts list` too). A host
reporting `NOT_GRANTED` or `UNDETERMINED` is shown as that. The Host page's Overview has a
"Full Disk Access" row for a Mac (`granted`, `not granted`, `not determined`, or `not reported`
for a Mac whose last heartbeat the coordinator holds but which carries no state), and a warning line naming the profile's document while the
grant is not granted; a host that is not a Mac, or whose heartbeat the coordinator does not hold (since its start), shows no row.

### Hardware health

The Mac's daemon reads its hardware sources into the host's hardware event log
(docs/design/host-health-alerts.md section 3.2): each is a hardware source of
`crates/hostkeeper-daemon/src/mac_health.rs`, read on a worker of its own as a Linux host's are
(`hardware_sources.rs`), so a slow program holds no heartbeat. It only
reads: it removes no report and runs each program with a fixed argument list.

- **Kernel panic reports.** The `.panic` files of `/Library/Logs/DiagnosticReports`, and its
  `.ips` files whose header says `bug_type` 210 (any other `.ips` is an app's crash or a hang);
  regular files of the directory itself only, so `Retired/` is not read, the newest 512 of them.
  Each is read once, to at
  most 256 KiB, and is one record by its `incident_id` (`panic:<incident id>`), so the `.panic` and
  `.ips` reports of one panic are one record (`crates/hostkeeper-daemon/src/mac_panic.rs`). A report
  in the old text form, or with no usable id, is known by its file's name. An SError or an AMCC
  (memory controller) fault is `panic_hardware`, critical; a watchdog (the SoC's, or a userspace
  one naming the process), a kernel extension that is not Apple's and anything else are
  `panic_software`, warnings. Read at the start, 2 minutes later, then every 5 minutes; on the
  first read on a host, reports older than 7 days are `info` history.
- **An unexpected restart.** In a boot whose boot before ended with no clean-shutdown marker, one
  `host` warning, `unexpected_reboot`, merged with that boot's panic report when there is one;
  judged 2 minutes after the daemon's start, once a boot, a restart of the daemon included. The marker is advisory on a Mac: launchd's SIGTERM at a shutdown and at
  a `bootout` look alike.
- **Capacity.** `sysctl -n hw.memsize hw.physicalcpu hw.logicalcpu` and
  `system_profiler -json SPHardwareDataType SPNVMeDataType`, at the start, 2 minutes later, then daily: the
  memory, the CPUs and each internal disk (BSD name, size, a digest of its serial;
  `crates/hostkeeper-daemon/src/mac_capacity.rs`). A Mac lists no memory modules, and its memory
  errors are not monitored (Apple silicon has no error counters to read).
- **The internal disk's SMART verdict.** `diskutil info -plist disk0` every 15 minutes
  (`crates/hostkeeper-daemon/src/mac_disk.rs`): `SMARTStatus` `Failing` is one critical
  `disk_failing` record, asserted once however long it stays; `Verified` after it ends it with a
  critical deassertion. `Not Supported` is the source `unsupported`; any other word, or output
  that is not a property list with a `SMARTStatus`, is `unreadable` with its reason.
- **Thermal pressure.** `pmset -g therm` every minute (`crates/hostkeeper-daemon/src/mac_thermal.rs`):
  a thermal or performance warning level above 0, or a CPU speed or scheduler limit under 100,
  means macOS limits the Mac for heat, and only then `powermetrics --samplers thermal -n 1` is run,
  at most once in 5 minutes, for the pressure level. Five samples in a row at `heavy` or worse
  assert one `thermal_pressure` record, a warning, or critical when one of them was `trapping` or
  `sleeping`; a `trapping` sample while a warning is open escalates it with a critical assertion;
  10 minutes of `nominal` samples end it.

Each source's state is sent with the records (`panic`, `system_profiler`, `diskutil`, `thermal`:
read, unsupported, or unreadable with its reason), so a source that could not be read never looks
like one that found nothing.

**Restarts of the Mac's services.** launchd keeps no restart counter, so the daemon reads each run
job's `runs` from `launchctl print` (the times launchd spawned it since it was loaded, less the
first) and keeps the counts at which it changed in its health state file, the `runs` ring
(`crates/hostkeeper-daemon/src/mac_runs.rs`). Each heartbeat's `restarts` of a service is made
from it as on Linux (docs/service-observation.md): its count, the restarts of the last 10 minutes,
and the last result (`signal`, `success` or `exit-code`) with the exit code. Because the ring is in
the file, a restart of the daemon keeps it, so the daemon's own job in a crash loop is counted. A
`bootout` and `bootstrap` of a job (a changed plist loaded again) start its count at 0, which is
not counted; a `kickstart` is counted as a restart.

### The Remote Login probe

Whether the daemon needs Full Disk Access to turn on Remote Login (sshd) is not stated by Apple
(docs/design/ssh-through-coordinator.md, section 3). The daemon answered it itself, on the three
build Macs on 0.1.337: `systemsetup -setremotelogin on` is refused without Full Disk Access, and
`launchctl enable` and `bootstrap` of sshd's job turn Remote Login on without it, so the SSH design
uses `launchctl` and the daemon needs no Full Disk Access for Remote Login and no Developer ID
Application signature for it (the design's section 3 has the table of results). The daemon now
checks whether it holds the grant for other operations ([Full Disk Access](#full-disk-access)).

At each start of a Mac's daemon, a thread of its own (`crates/hostkeeper-daemon/src/remote_login_probe.rs`) runs,
as the daemon (root under launchd, with whatever privacy grants the daemon has), these steps in
order and keeps the exit code, standard output and standard error of each, or why it could not be
done:

| step | what it runs or reads |
|---|---|
| `remote_login_get_before` | `systemsetup -getremotelogin` |
| `sshd_print_before` | `launchctl print system/com.openssh.sshd` |
| `ssh_banner_before` | a connect to `127.0.0.1:22`, and the banner sshd writes |
| `remote_login_set_on` | `systemsetup -setremotelogin on` |
| `remote_login_get_after_set` | `systemsetup -getremotelogin` |
| `sshd_enable` | `launchctl enable system/com.openssh.sshd` |
| `sshd_bootstrap` | `launchctl bootstrap system /System/Library/LaunchDaemons/ssh.plist` |
| `sshd_print_after` | `launchctl print system/com.openssh.sshd` |
| `remote_login_get_after` | `systemsetup -getremotelogin` |
| `ssh_banner_after` | the connect and banner again |
| `sshd_config_include` | the `Include` lines of `/etc/ssh/sshd_config` |
| `access_ssh_group` | `dscl . -read /Groups/com.apple.access_ssh` |
| `tcc_db_open` | whether `/Library/Application Support/com.apple.TCC/TCC.db` opens for reading |
| `tcc_full_disk_access` | `sqlite3 -readonly` on it: the rows of `kTCCServiceSystemPolicyAllFiles` |
| `codesign_running` | `codesign -dvv` of the running binary (ad hoc or a Team ID) |
| `codesign_installed_requirement` | `codesign -dr -` of `/usr/local/bin/hostkeeper` |
| `power_custom` | `pmset -g custom` |
| `power_settings` | `pmset -g` |
| `power_assertions` | `pmset -g assertions` |
| `power_log_sleep_wake` | the newest `Sleep` and `Wake` lines of `pmset -g log` that start or end a system sleep, with their cause, read line by line as it is written; a sleeping Mac's maintenance wakes (`DarkWake`, `Wake Requests` and a sleep due to `'Maintenance Sleep'`) are left out |
| `keep_awake_log` | the newest `keep_awake:` lines of `/var/log/hostkeeper/daemon.err.log`, what the daemon's power settings said at its starts |

`remote_login_set_on`, `sshd_enable` and `sshd_bootstrap` may turn Remote Login on, and nothing
turns it off again; the steps before them show whether it was on already. A command's output is
cut to its first 1024 bytes and the two log steps keep their newest lines, to 3072 and 1024 bytes
(`truncated` says so); when the whole probe is still over 10 KiB as JSON, the power log, then the
assertions, the `keep_awake` lines, the two `launchctl print` and `codesign -dvv` are cut further,
in that order. Every gRPC heartbeat after the probe is done carries it
(`HeartbeatRequest.remote_login_probe`); it is the first fact a heartbeat drops when it would not
fit 16 KiB. The coordinator keeps the last one in memory and shows it in the host's heartbeat:
`hk hosts get --node-id <host>` answers it as `host.heartbeat.remoteLoginProbe`. Nothing decides
on it; a restart of the daemon (an update included) runs it again.

### Operator SSH keys and Remote Login

A Mac's daemon announces `operator-keys-v1` like every other host's
([design/operator-keys.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/operator-keys.md)). When the coordinator sends the keys of the
Mac's host group, the daemon (`crates/hostkeeper-daemon/src/operator_keys.rs`) finds the one local
administrator account with `dscl` (uid 501 or more, a member of `admin`, not hidden), writes the
keys into the managed block of that account's `~/.ssh/authorized_keys` (mode 0600, owned by the
account), and, when the set is not empty, makes sure the account can log in: Remote Login by
`launchctl enable` and `bootstrap` of `system/com.openssh.sshd` when `launchctl print` does not find
it loaded (never `systemsetup`, which needs Full Disk Access, and never a step that turns it off),
then `dseditgroup -o edit -a <account> -t user com.apple.access_ssh` when that group exists and the
account is not in it. A Mac with no administrator account, or with several, is refused and left as
it is; the report in the heartbeat says so. Nothing here needs Full Disk Access, a privacy profile
or a password, whether or not the Mac holds the grant ([Full Disk Access](#full-disk-access)).

### Command Line Tools

A Mac's daemon announces `prerequisites-v1` like every other host's
([design/host-prerequisites.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/host-prerequisites.md)). When the coordinator sends a set
that lists `xcode-command-line-tools`, the daemon (`crates/hostkeeper-daemon/src/xcode_clt.rs`)
looks with `pkgutil --pkg-info=com.apple.pkg.CLTools_Executables` and `xcode-select -p` (and, with
no receipt, counts the tools present when their compiler is on disk, or when the selected
developer directory is an Xcode whose licence is accepted and whose first launch ran), and, when
it finds none, makes the marker file
`/tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress`, takes the highest version
`softwareupdate --list` names and installs it with `softwareupdate --install`, then removes the
marker. It runs as root under launchd, so no password, account name or sudoers rule is needed on
the Mac. It looks again every hour and after every start, installs the tools again when they are
gone, and never removes them. A failed try is repeated after 30 minutes, then after twice as long
each time, at most 24 hours, and the coordinator raises `prerequisite_failed` meanwhile. A
listing that exits non-zero or offers no tools says in the reason the macOS version and build, the first line of
each of `softwareupdate`'s streams and the labels it listed that hold `Command Line Tools`. The
report is `host.heartbeat.prerequisites` in `hk hosts get`
([operations/host-prerequisites.md](operations/host-prerequisites.md)).

### Maintenance facts

A Mac's daemon looks at its Mac for maintenance after every start and every hour (sooner after a
look that failed: 5 minutes after it, doubled for each further failure in a row, at most the
hour), on a worker that
never holds up a heartbeat, and reports what it found to a coordinator that advertises
`maintenance-v1` ([design/maintenance-updates.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/maintenance-updates.md) sections 1 and
4.1), as a Linux host does. Six collectors read it, in this order, each program as root with an
empty environment, no standard input, a deadline and capped output:

- `macos` (`crates/hostkeeper-daemon/src/maintenance_macos.rs`): `macOS`, its version and build
  from `sw_vers`, the hardware serial from `ioreg`, and the macOS updates `softwareupdate --list`
  names. The listing is read by one parser, `parse_softwareupdate_list`
  (`maintenance_softwareupdate.rs`), pinned by fixtures; a line it does not know is counted in the
  report's `unparsed_lines`. A macOS update of the running major version is due, with a reboot when
  it says `Action: restart`. `softwareupdate --list-full-installers` is listed too, and the newest
  major upgrade of either listing is in the report's `due`, whatever the group allows: no flag of
  the daemon decides it, the group's `macos_major` does, at the coordinator (below).
- `boot` (`maintenance_boot.rs`): the boot id, `kern.bootsessionuuid` as the step record reads it
  (`hostkeeper_launchd::SysctlBootId`, below), and the boot time, the `sec` of
  `sysctl -n kern.boottime`, so that a restart shows in the report as a new `boot_id` and
  `boot_unix`. Neither fails the look: a boot id that cannot be read leaves `boot_id` empty, and a
  `sysctl` that does not run, exits non-zero, does not end by its deadline (30 seconds) or prints
  another shape leaves `boot_unix` 0.
- `mac` (`maintenance_mac.rs`): FileVault's state (`fdesetup status`) and whether it can restart
  authenticated (`fdesetup supportsauthrestart`), the free bytes of `/System/Volumes/Data`
  (`statvfs`), and the Command Line Tools: their receipt and its version (`pkgutil --pkg-info`) and
  whether their compiler is on disk.
- `xcode` (`maintenance_xcode.rs`): each `/Applications/Xcode*.app`, its version and build from
  `Contents/version.plist`, whether `xcode-select -p` names it, and `foreign` when its directory
  is not `Xcode-<version>.app`. The daemon reports no Xcode due; the coordinator decides.
- `update-account` (`maintenance_account.rs`): the update account's name from its root-only file,
  then whether it exists, is hidden and is an administrator (`dscl`) and holds a Secure Token
  (`sysadminctl -secureTokenStatus`). Its password is never kept, passed or reported.
- `mdm` (`maintenance_mdm.rs`): the device-management settings of the design's section 5.8 found
  in `/Library/Managed Preferences`, in the software-update declarations the Mac holds, and an
  Xcode the App Store installed, each by name in `mdm_conflicts`.

Nothing is installed or downloaded. A program that does not run, exits non-zero or does not end by
its deadline (15 minutes for `softwareupdate`), or a property list that cannot be read, fails the look
(but `boot`'s, above): the report keeps what the last look
that succeeded found and names the collector and the step in `look_failed`.

The coordinator orders a Mac a `macos` update only while its last report allows it
(`crates/hostkeeper-coordinator/src/maintenance_mac.rs`), read when `Maintenance.Schedule` takes the
Mac in a run and again at the heartbeat that would start its turn. The first that applies is the
reason, shown as the host's `skipped_because` by `Schedule` and `Get`:

| Reason | When |
|---|---|
| `mdm_conflict` | `mdm_conflicts` names anything |
| `no_update_account` | the update account is absent, not an administrator or without a Secure Token, or the report carries no Mac facts |
| `filevault_not_ready` | FileVault is not reported off: the report does not yet say whether the update account is a FileVault user, so a Mac with FileVault on is not ordered `macos` even when it can restart authenticated |

Only `macos` is left out: the Mac's other kinds of the same run, an `xcode` install, still go, and
the Mac is shown `skipped` only when `macos` was all its turn held. A major upgrade the Mac reports
counts as due (`Schedule`, `updates_due`, `Host.maintenance.due`) only when its group's `macos_major`
is true, and the `maintain` order carries it, so the daemon stages a major only for such a group.

### The Xcode install

A run's `xcode` kind (`crates/hostkeeper-daemon/src/maintenance_hook/xcode/`, design
[maintenance-updates.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/maintenance-updates.md) sections 2.4 and 5.6) stages each Xcode of
the order in `/Applications/.hostkeeper-staging/` while the Mac serves, and, on the drained Mac,
moves each staged one to `/Applications/Xcode-<version>.app` beside the others, runs its own
`xcodebuild -license accept` and then `xcodebuild -runFirstLaunch`, points `xcode-select -s` at the
order's default, and only then removes each `Xcode-<version>.app` the order names to remove that is
older than every Xcode it keeps. An Xcode whose directory is not `Xcode-<version>.app` of its own
version is never removed (the look reports it `foreign`), and an installed Xcode whose `xcodebuild`
or any directory down to it is not root's alone is refused, never run. The check before the Mac is put back
fails unless each Xcode of the order is at its path with its build, its `xcodebuild -version` runs
and names that build, its licence is accepted (`xcodebuild -license check`) and `xcode-select -p`
names the default. Xcode needs no reboot. Simulator platforms are not imported yet.

### The update account

At every start, once its config is loaded, a Mac's daemon makes the update account of its
root-only update-account file (`/Library/Application Support/hostkeeper/update-account`, written by
the bootstrap) when it is missing, and leaves it a hidden administrator holding a Secure Token
(`crates/hostkeeper-daemon/src/update_account_make.rs`, design
[maintenance-updates.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/maintenance-updates.md) section 5.5). A Mac without the file runs
nothing. Each step looks first and changes only what is not so:

1. `dscl` reads the account's user record; when it is not there, `sysadminctl -addUser <name> -password - -admin` makes it, the account's password on its standard input, and the record must
   then be there.
2. Before anything else, the account is hidden (`dscl . -create` of `IsHidden 1`), so it is never
   the login account that takes the operator keys, and its login shell is set to `/usr/bin/false`.
3. When `com.apple.access_ssh` exists and holds the account, `dseditgroup -o edit -d` takes it out.
4. When `sysadminctl -secureTokenStatus` says DISABLED, the administrator made at Setup Assistant
   gives it a token: its name and password are read then from the bootstrap's settings (the managed
   preferences of `dev.hostkeeper.config`, else `bootstrap.toml`, under the bootstrap's trust rule)
   and `sysadminctl -secureTokenOn <name> -password - -adminUser <admin> -adminPassword -` runs, the
   account's password then the administrator's on its standard input. The status must then say
   ENABLED. An answer that says neither makes no call.

The passwords go to `sysadminctl`'s standard input alone, a pipe, with an empty environment; none
is in an argument, a log line or an error, and the administrator's password is dropped once its
call returns. Each change is written to the daemon's standard error as it is made; a step that fails
is written once, naming the step and the exit code, and the start goes on: the next start tries
again. Whether `sysadminctl` reads `-` from a pipe is for the Mac proof to show
([operations/mac-proof.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/operations/mac-proof.md) MP-A2 and MP-A3).

### Release and installer pkg

Every release ships macos-arm64 beside the two Linux platforms: the binary tarball
`hostkeeper-<v>-macos-arm64.tar.gz` with its SBOM, and the installer pkg
`hostkeeper-<v>-macos-arm64.pkg`. It also ships hello's `.pkg`, `hello-<v>-macos-arm64.pkg`, for
the example service of `examples/hello`: `hello` is signed like the other programs
([The programs' signature](#the-programs-signature)), and the plists of its two slots are
rendered by `hostkeeper_launchd::service_plist`. The artifacts workflow builds them on a
GitHub-hosted Apple silicon runner, on each push to `main` and by hand, never on a pull request.
The four Mach-O programs (`hostkeeper`, `hk`, `hello` and `hostkeeper-bootstrap`) are compiled by
`compile-macos` (or, where the build farm is configured, on a farm Mac by `compile-macos-farm`:
[design/mac-farm.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/mac-farm.md)) and, on a push to `main` or in a signing run
([The signing run](#the-signing-run)), signed by `sign-code` before `build-macos` packages them;
any other run by hand packages the linker's ad hoc signatures.

The release also ships the bootstrap pkg, `hostkeeper-bootstrap-<v>-macos-arm64.pkg`, which Apple
Business installs on a new Mac: the program `hostkeeper-bootstrap` at
`/usr/local/lib/hostkeeper-bootstrap/`, its launchd plist and a postinstall that loads the job. It
fetches hostkeeper's own pkg, checks it against its Team ID and installs it, and the daemon then
enrolls; on a Mac that already has hostkeeper it installs nothing and only enables and loads the
daemon's job when launchd does not have it loaded ([design/mac-bootstrap.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/mac-bootstrap.md),
[operations/mac-bootstrap.md](operations/mac-bootstrap.md)). It is built, signed and checked in the
same jobs as the other pkgs.

The pkg is the first install of a Mac. It installs exactly five files and one empty directory,
and the directories that hold them (each 0755, as macOS has them already; `/usr/local/lib` and
`/usr/local/lib/hostkeeper` are made so when they are not there), all owned by root and wheel:

- `/usr/local/bin/hostkeeper`, mode 0755, the released binary;
- `/Library/LaunchDaemons/dev.hostkeeper.hostkeeper.plist`, mode 0644, the daemon's job as
  `hostkeeper_launchd::daemon_plist` writes it for `DaemonJob::standard` (label
  `dev.hostkeeper.hostkeeper`, running `/usr/local/bin/hostkeeper daemon`);
- `/var/log/hostkeeper`, mode 0755, the empty directory of the daemon's logs;
- `/etc/newsyslog.d/hostkeeper.conf`, mode 0644, the rotation of those logs
  ([The daemon's logs](#the-daemons-logs));
- `/usr/local/lib/hostkeeper/gh`, mode 0755, the pinned darwin-arm64 `gh` that checks each
  package's attestation;
- `/usr/local/lib/hostkeeper/trusted_root.json`, mode 0644, the Sigstore trusted root that `gh`
  checks it against: the committed `packaging/sigstore/trusted_root.json` of the release's commit,
  the same bytes every Linux package of the release carries.

`/etc` and `/var` are links into `/private` on macOS, so the payload holds the log directory and
the newsyslog file under `private/` (`/private/var/log/hostkeeper`, `/private/etc/newsyslog.d/hostkeeper.conf`): a
directory named `var` or `etc` in the payload would stand in place of the link.

`gh` and the trusted root are under `/usr/local` because `/usr` is read-only on a Mac; a Linux
host keeps them under `/usr/lib/hostkeeper`. The workflow that builds the pkg pins `gh`: it
downloads `gh` and checks the download against the version and SHA-256 in the workflow, the same
way it pins its other tools. The trusted root is the committed file, so a rotation of a Sigstore or
GitHub key never stops the build of the pkg; `trusted-root.yml` opens an issue when the live root
moves, and a pull request refreshes the committed one ([Refreshing the trusted
root](https://github.com/komira-ai/hostkeeper/blob/main/docs/deploy/verify-a-release.md#refreshing-the-trusted-root)). Nothing is downloaded at install.

The daemon on a Mac reads the CA bundle its package fetch trusts from `/etc/ssl/cert.pem`, the
system roots macOS keeps there, which the pkg does not install. (A Linux host reads
`/etc/ssl/certs/ca-certificates.crt`, or `/etc/pki/tls/certs/ca-bundle.crt` when only that one
exists.)

The file `hostkeeper-<v>-macos-arm64.pkg` is a distribution pkg: `productbuild` wraps the component
pkg that `pkgbuild` makes from the payload and the script, and the wrapper holds the one
component and nothing else (no installer script, no installation check, no volume check). The
installer runs the component's one script, a `postinstall` of three command lines, as root once the
files are in place. The bootstrap's status is the script's own, which fails the install when the
job is not loaded and cannot be:

```sh no_run
#!/bin/sh
# The hostkeeper pkg's postinstall: load the daemon's launchd job when launchd does
# not have it loaded, and leave it alone when it does. An installer the daemon
# itself runs (its self-update) must not boot the running daemon out, so the job is
# never booted out here; its new plist takes effect at the next boot. A first
# install, or a host where the job is not loaded, gets it enabled (a job marked
# disabled is not loaded by bootstrap) and then loaded.
'/bin/launchctl' print 'system/dev.hostkeeper.hostkeeper' >/dev/null 2>&1 && exit 0
'/bin/launchctl' enable 'system/dev.hostkeeper.hostkeeper'
exec '/bin/launchctl' bootstrap system '/Library/LaunchDaemons/dev.hostkeeper.hostkeeper.plist'
```

`launchctl print` exits 0 when launchd has the job loaded and non-zero (113) when it does not; its
output is discarded. A loaded job is left alone: the script exits 0 and never runs
`launchctl bootout`, because an `installer -pkg` that the daemon itself runs (its self-update
through the `macos-pkg` installer) must not boot the running daemon out in the middle of its
update. The plist's new text then takes effect at the next boot. When the job is not loaded (a
first install, or a host that booted it out) the script runs `launchctl enable` of the job and
then `launchctl bootstrap`, which loads it, and `RunAtLoad` starts it. The `enable` is there
because launchd keeps a mark for a job that is disabled in its override database, and
`launchctl bootstrap` fails for a job that carries it; `enable` clears the mark and changes
nothing for a job that has none. Its status is not the script's. The script runs the bootstrap
with `exec`, so its status is the install's.

The script no longer seeds the binary directory or writes the config; the daemon's start does
both, each time it starts.

1. The seed (`hostkeeper_daemon::seed`, run by `hostkeeper_daemon::packaged` when the running
   binary is `/usr/local/bin/hostkeeper`): when `current` of the binary directory starts nothing,
   it stages the installed binary as its version (`versions/<version>`) and points `current` at
   it; when `current` starts a binary, as after a self-update, it changes nothing, so installing
   the pkg again never puts an older binary back over an update. A seed that cannot do its work
   ends the start with its message in `daemon.err.log`: the binary or the directory cannot be
   read or written, or a daemon holds the state directory's lock while `current` starts nothing.
   Then the start execs `current` with its own arguments.
2. The daemon's start writes the daemon config (`hostkeeper_daemon::mac_config::at_start`), on
   its `--config`, before it reads it, from the managed preferences file of the host
   (`HostFiles::managed_config`, which `HostFiles::for_platform` sets on a Mac and not on Linux). A config that is there
   as a regular file is kept: nothing is written and the managed file is not read. Anything else
   at the config path, a link or a directory, is left as it is and refused
   (`<path> is there but is not a regular file; it is not replaced`), since the daemon
   reads its config only from a regular file and not through a link. Otherwise it reads the managed preferences file, which the
   configuration the device management installs for the domain `dev.hostkeeper.config` makes (the bootstrap
   path, `docs/design/mac-bootstrap.md` section 4). It accepts that file only when root
   owns it, no one else can write it and it is a regular file (checked on the open file, so a link
   is refused). The file is a property list, binary or XML, whose top level is a dictionary. The
   start renders it as TOML and has the daemon's config loader judge that text, so a missing key,
   an unknown key or a bad value is refused with the loader's reason, as in a hand-written file.
   A date, a data value or a uid, and an integer that does not fit 64 bits, has no form in the
   config and is refused naming its key. The config is then written atomically (a temporary file in
   the config's directory, synced, hard-linked to the config path, which fails when a config
   appeared meanwhile; that one is judged as above), as root's file of mode 0600, and its directory is made
   with mode 0755 when it is missing. The file starts with a comment that names the managed
   preferences domain `dev.hostkeeper.config`. With neither a managed file nor a config, it
   fails with a message that names both paths.
   Right after the config, the start renders two more domains to their files
   (`hostkeeper_daemon::mac_files`), each judged alone. The managed preferences of
   `dev.hostkeeper.stores` (`HostFiles::managed_stores`, `/Library/Managed Preferences/dev.hostkeeper.stores.plist`)
   become `/etc/hostkeeper/stores.toml`, and those of `dev.hostkeeper.macos-pkg`
   (`HostFiles::managed_macos_pkg`) become `/etc/hostkeeper/macos-pkg.toml`. A domain that is not
   there changes nothing: the operator's file stays and none is made. A domain that is there is
   read and rendered as above, judged by the file's own loader (the stores loader, which also
   reads their credential files, or the signers loader) before anything is written, and refused
   when the file would be larger than that loader reads; the file starts with a comment naming the
   domain. Unlike the config, the managed preferences are these files' source: a file that holds
   exactly the rendered text, root's with mode 0644, is left alone, and any other is replaced (a new file in the same directory, mode 0644, synced and renamed over it), so a
   rotation the device management pushes takes effect at the next start. A link or a directory at the file's
   path is refused and left. Any refusal stops the start with exit status 3, naming the managed
   file and the reason.

A config that cannot be made at a start (no managed file, a link at the config path, a managed
file the loader refuses) stops the start with exit status 3, the message in
`/var/log/hostkeeper/daemon.err.log`, and launchd starts the job again, which stops again. So a
pkg installed on a Mac with neither a config nor the managed preferences installs, loads its job,
and the daemon refuses each start, naming the missing file in `daemon.err.log`; the install does
not fail. The device management installs the managed preferences before the pkg, so this is a hand install
done out of order.

The manual path, for a Mac without device management: place `/etc/hostkeeper/hostkeeper.toml` first, then
install the pkg. The daemon's start keeps that file, and the postinstall loads the job.

`cargo xtask release macos-pkg` builds the component with `pkgbuild` from the binary, `gh` and the
trusted root (`--binary`, `--gh`, `--trusted-root`), then runs `productbuild --package` over it
with the pkg identifier and the version and no signature; only the product goes to `--out`, and
the digest line is its digest. The binary in it is the one given as `--binary`: on a push to
`main` or in a signing run the one `sign-code` signed ([The programs' signature](#the-programs-signature)), otherwise
the linker's ad-hoc signature, which the package verification above accepts.
`cargo xtask release check-macos-pkg` reads back the product
archive that `pkgutil --expand` expanded, layer by layer.

- The outer layer holds exactly the file `Distribution` and the directory `hostkeeper.pkg`, no
  link in place of either, and no other entry. `Distribution` must have the root element
  `installer-gui-script`; every `pkg-ref` with an `id` has the identifier `dev.hostkeeper.hostkeeper`
  and none lacks one; exactly one `pkg-ref` names the file `#hostkeeper.pkg` and carries the
  release version; a `product` element has the identifier and the version; the `onConclusion`
  attribute of that reference, when present, is `none`; and it holds no `script`,
  `installation-check` or `volume-check` element.
- The component directory `hostkeeper.pkg` is read as the whole pkg was before the wrapper: the
  files `Bom`, `PackageInfo` and `Payload`, and the directory `Scripts` that `pkgutil` expands the
  pkg's scripts into, against the same three files. It refuses a missing part and any other file,
  mode, owner or bytes, any script but that `postinstall` (a regular file of mode 0755) with exactly
  the bytes above, a plist whose program is not `/usr/local/bin/hostkeeper` or whose output
  paths are not the daemon's two log files, and a newsyslog file whose entries name other paths
  than those two.

Since no pull request runs the macOS build, the unit tests of the check read fixtures, not what
`pkgbuild`, `productbuild` and `pkgutil` really make. A pull request that changes `crates/xtask/src/release/macos_pkg*`,
`crates/hostkeeper-launchd/` or `.github/workflows/artifacts.yml` therefore links, before it
merges, a green run of the artifacts workflow started by hand on its branch (`gh workflow run artifacts.yml --ref <branch>`), which builds, expands and checks the pkg on the macOS runner and
signs and publishes nothing. A pull request that changes the signing (the jobs `sign-code`,
`sign-pkg` or `check-pkg`, the signature checks of `build-macos`, or
`crates/xtask/src/release/code_signature*`, `pkg_signature*` or `mac_programs*`) links a green
signing run on its branch instead ([The signing run](#the-signing-run)), which does all of that
and signs and checks too.

hostkeeper's own package has no unit on a Mac: the manifest's launchd labels are the service name
or the service name, `.` and more, and the daemon's label is not, so the daemon's job is the
pkg's plist.

### The installer's signature

The released pkg is signed with the Developer ID Installer identity
`Developer ID Installer: Komira AI, Inc. (U7RTX4XD3X)`, because a pkg that device management installs
must be signed. hello's `.pkg`
(`hello-<version>-macos-arm64.pkg`) is signed the same way, in the same jobs, because a host's
`macos-pkg` installer stages only a signed pkg, and so is the bootstrap pkg
(`hostkeeper-bootstrap-<version>-macos-arm64.pkg`); each step below is done for all three. It is not notarized: nothing Apple
states asks a pkg that device management installs for notarization, and the release adds it
only if a Mac refuses the signed pkg without it. The signing is in `.github/workflows/artifacts.yml`,
on a push to `main` and in a signing run ([The signing run](#the-signing-run)), in three jobs:

1. `build-macos` builds the unsigned pkgs into `pkg/` from the programs `sign-code` signed
   ([The programs' signature](#the-programs-signature)) and checks them (above); they are never
   release files, only the artifact `pkg-unsigned-macos-arm64`.
2. `sign-pkg`, in the environment `pkg-signing`, runs no repository code (no checkout, no cargo),
   so no build script or dependency runs where the key is. It decodes the PKCS#12 of the secret
   `MACOS_INSTALLER_P12` (the identity's key and certificate and Apple's Developer ID G2
   intermediate) into a file of the job, imports it into a new keychain in `$RUNNER_TEMP` (never
   the login keychain) whose key only `productsign` may use, makes that keychain the user's only
   one, and runs `productsign --sign <identity> --keychain <it> --timestamp`; the trusted
   timestamp keeps the signature valid after the certificate expires. Then, whether the signing
   worked or not, it deletes the keychain and the PKCS#12 file.
3. `check-pkg`, with no secret, runs `cargo xtask release check-pkg-signature <pkg> --identity <identity>`, which refuses the pkg unless `pkgutil --check-signature` exits 0 and prints a
   trusted status, a trusted timestamp and the chain of exactly the identity, `Developer ID
   Certification Authority` and `Apple Root CA`, naming every difference; it then expands the
   signed and the unsigned pkg and refuses any file that differs, so the signing changed nothing
   `check-macos-pkg` checked, and expands each signed pkg with its payload (`pkgutil
   --expand-full`) to run `release check-code-signature` on the program inside it. Only then is each signed pkg the release file
   `hostkeeper-<version>-macos-arm64.pkg`, `hostkeeper-bootstrap-<version>-macos-arm64.pkg` or
   `hello-<version>-macos-arm64.pkg`: `SHA256SUMS`,
   the attestation and the release are of its bytes.

A run by hand that is not a signing run signs nothing: it builds and checks the unsigned pkgs and
makes the sums without them.
The workflow lint (`crates/xtask/tests/workflows/pkg_signing.rs`) holds these jobs to their
steps: the signing job's exact steps, with the cleanup under `always()` after the signing; the
secrets named in that job alone; the checks of both pkgs before the one upload of them; and
`sums` after it.

On a Mac, `pkgutil --check-signature hostkeeper-<version>-macos-arm64.pkg` (or
`hello-<version>-macos-arm64.pkg`) shows the signature.
The digest of the release's pkg is the line of `SHA256SUMS`, the signed file's.

### The programs' signature

Each Mach-O program the release ships for macOS is signed with the Developer ID Application
identity `Developer ID Application: Komira AI, Inc. (U7RTX4XD3X)` (the Team ID is
`U7RTX4XD3X`, the installer's), under a stable identifier, with the hardened runtime and a trusted
timestamp. The identifiers are in one table, `crates/xtask/src/release/mac_programs.rs`:

| Program | Identifier |
| --- | --- |
| `hostkeeper` | `dev.hostkeeper.hostkeeper` |
| `hk` | `dev.hostkeeper.hk` |
| `hello` | `dev.hostkeeper.hello` |
| `hostkeeper-bootstrap` | `dev.hostkeeper.bootstrap` |

The `gh` the installer pkg also carries is not in the table: it is GitHub's program, shipped with
GitHub's own signature, byte for byte as its pinned SHA-256 says.

The designated requirement of such a signature names the identifier and the team and no hash of
the program, so it is the same for every release; the privacy profile that grants hostkeeper Full
Disk Access ([operations/mac-full-disk-access.md](operations/mac-full-disk-access.md)) names the
program by it. For `hostkeeper` it is, as `codesign --display --requirements - <program>` prints
it after `designated => `:

```text
identifier "dev.hostkeeper.hostkeeper" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and certificate leaf[subject.OU] = U7RTX4XD3X
```

The `hostkeeper` binary embeds `crates/hostkeeper/macos/Info.plist` on macOS (its build script
passes `-sectcreate __TEXT __info_plist` to the linker), so the program has the bundle identifier
`dev.hostkeeper.hostkeeper`, equal to its signing identifier; the privacy profile grants by bundle
identifier. A unit test of xtask holds the plist's identifier to the table's.

The signing is in `.github/workflows/artifacts.yml`, on a push to `main` and in a signing run
([The signing run](#the-signing-run)), in three jobs before the pkgs are built:

1. `compile-macos`, with no secret, compiles the four programs (`cargo build --locked --release`,
   with the release's version and commit) and uploads them as the artifact
   `macho-unsigned-macos-arm64`. Where the build farm is configured (the organisation's variable
   `FARM_ADDRESS` is set), `compile-macos-farm` compiles them on a farm Mac instead, through
   `mac-farm.yml`, and uploads the same artifact; exactly one of the two runs (while the repository variable
   `RELEASE_FARM_DOWN` is `true`, a farm outage's switch, `compile-macos` runs alone)
   ([design/mac-farm.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/mac-farm.md)).
   The same `mac-farm.yml` has a second job, `mojo`, that builds the Mojo programs
   (docs/design/mojo-hostkeeper.md) for `//platforms:darwin_arm64` on a farm Mac: the runnable
   directory of each of `hostkeeper`, `hk`, `hello`, `hostkeeper-bootstrap` and of the device
   test's `launchd_device` (the program and its `lib/` of runtime dylibs, ad hoc signed by the
   linker) in the artifact `mojo-unsigned-macos-arm64`. It runs only where the farm is configured, and its
   farm-connect passes the Mac worker set, the host identities and the Unix-socket properties
   (`FARM_DARWIN_ARM64_PROPERTIES`, `FARM_DARWIN_MACOS_HOSTS`, `FARM_MACOS_LOOPBACK_PROPERTIES`).
2. `sign-code`, in the environment `pkg-signing`, runs no repository code (no checkout, no cargo),
   so no build script or dependency runs where the key is. A secret that is not set stops it by
   its name (the organisation secrets `MACOS_APPLICATION_P12`, the PKCS#12 of the identity's key
   and certificate, and `MACOS_APPLICATION_P12_PASSWORD`; see
   [operations/mac-full-disk-access.md](operations/mac-full-disk-access.md)). It imports the
   identity into a keychain of the job (`code-signing.keychain-db` in `$RUNNER_TEMP`, never the
   login keychain), adds Apple's Developer ID intermediate (G2), downloaded from Apple and held to
   its pinned SHA-256 (a hosted runner may hold that intermediate already, outside the job's
   keychain, and `security import` then answers `The specified item already exists in the
   keychain.`: that answer exactly passes, any other failure stops the job with what `security`
   said), stops (at the step named for it) unless `security find-identity -v -p codesigning`
   lists the identity as a valid code-signing identity of the job's keychain (its chain builds to
   Apple's root, wherever the intermediate is), stops by name when the identity expires within 30 days (it is valid until
   2027-12-21), then runs `codesign --force --sign <identity> --keychain <it> --identifier <identifier> --options runtime --timestamp` on a copy of each program, deletes the keychain and
   the PKCS#12 file whether the signing worked or not, and uploads the copies as
   `macho-signed-macos-arm64`. Where the farm built the Mojo programs, it also signs each of their runnable
   directories in place with the same identity: every file of `lib/` first, under an identifier of its own file name,
   then the program under its identifier from the table, all with the hardened runtime and a timestamp (under the
   hardened runtime a program loads only libraries of its own team), and uploads them as `mojo-signed-macos-arm64`;
   `launchd_device` is no released program and is not signed. No entitlement is added: every Mach-O of a
   program carries the one Team ID, so library validation passes. Before anything is uploaded or packaged,
   each signed program runs `--version` (`--help` for hostkeeper-bootstrap, which has no `--version`) under an empty environment (`env -i`) on the runner, so a refusal of the
   dynamic loader fails the release. Where the farm built none, a step says so.
3. `build-macos` downloads the unsigned programs, then (on a push to `main` or in a signing run)
   the signed ones over them, and sets their modes (an artifact does not keep them); the tarballs
   and the pkgs are made from them. Then it prints what `codesign --display --verbose=2` and
   `codesign --display --requirements -` show of the packaged `hostkeeper`, for the record (the
   real output the check's unit tests are held to), and runs `cargo xtask release
   check-code-signature` on `hostkeeper` and `hk` as unpacked from their tarballs; `check-pkg`
   does so on the program at its payload path in each signed pkg.
   The pkgs still hold the Rust programs: the Mojo programs' runnable directories are laid out
   (`--libs`, the program and its `lib/` beside it) by the pkg builders when step H30 of
   docs/design/mojo-hostkeeper.md switches the pkgs, and no workflow passes `--libs` yet.

`cargo xtask release check-code-signature <binary> --program <name>` (`name` is a binary name of
the table; any other is refused before a tool runs) refuses a program, naming every problem with
one line prefixed by the binary's path, unless:

- `codesign --verify --strict --verbose=2` exits 0;
- `codesign --display --verbose=2` shows `Identifier=` the program's identifier,
  `TeamIdentifier=U7RTX4XD3X`, the `Authority=` chain exactly the identity, `Developer ID
  Certification Authority` and `Apple Root CA`, a `Timestamp=` line (a trusted timestamp) and
  the `runtime` flag in the `CodeDirectory` flags (`flags=0x10000(runtime)`); so an ad hoc
  signature, another identifier, another team, no hardened runtime and no timestamp each fail by
  name;
- `codesign --display --requirements -` has the line `designated => <the requirement above>`
  exactly, so a requirement that pins a `cdhash` fails.

The workflow lint (`crates/xtask/tests/workflows/code_signing.rs`) holds the three jobs: the
compile job's needs, runner and upload, the signing job's exact steps (each program signed under
its identifier with `--options runtime --timestamp`, each secret checked by name, the cleanup under
`always()`), the secrets named in the signing jobs alone, and `build-macos`'s needs, condition and
downloads. A unit test of xtask reads the workflow and holds each identifier of the table to the
signing step of its program.

### The signing run

A run of the artifacts workflow started by hand with the input `sign` signs and checks exactly as
a push to `main` does, so a change to the signing is proved on its branch before it merges:

```text
gh workflow run artifacts.yml --ref <branch> -f sign=true
```

It runs `sign-code`, `sign-pkg`, `check-pkg` and the signature checks of `build-macos` with the
same steps, secrets and environment as a push to `main`. It attests nothing (`attest` and
`verify` run on a push to `main` alone) and releases nothing (`release.yml` plans only the
completion of a push run on `main`): its signed files stay artifacts of the run. A signing run on a
tag, or in a fork's copy of the workflow, stops at its first step (the job `version`'s refusal,
named for why it stops), instead of going green unsigned; a run by hand without the input signs nothing, as
before. The workflow lint (`crates/xtask/tests/workflows/signing_run.rs`) holds the one boolean
input, its default `false`, the refusal as the first step of `version`, the condition of every job
and step that signs or checks the signature, and that nothing else of the file reads the input.

Who can start one: whoever can push a branch of this repository, who can already start a run by
hand of any workflow file of that branch, which may name the same environment and secrets. The
input gives them no reach they do not have; what it adds is that the run that proves the signing
is the one the lint holds to the release's steps.

The programs are not notarized: no notarization step is in the release. A Mac does not assess with
Gatekeeper a daemon that an installer installs when the file has no quarantine attribute, which a
pkg's payload does not get from the installer; that is an expectation, not a measurement
([operations/mac-full-disk-access.md](operations/mac-full-disk-access.md) lists the measurement
that settles it).

### Remote Login for ssh through the coordinator

A Mac's daemon announces `ssh-v1` and takes up the coordinator's SSH access with the same
`SshSetup` flow as a Linux host (docs/design/ssh-through-coordinator.md, section 3): the same
three files (`/etc/ssh/sshd_config.d/10-hostkeeper.conf`, and `user_ca.pub` and
`principals.<login user>` in `/etc/ssh/hostkeeper`) and the same rules. What a Mac does differently
is `ssh_host_mac::MacHost`. Before any file is written, in this order:

1. `/etc/ssh/sshd_config` has an `Include` of `/etc/ssh/sshd_config.d/*` before any `Match` line,
   checked at each apply. The daemon never edits the file, which Apple owns; without it the state
   is `no_include` and the Mac stays untrusted.
2. The login user: the one the coordinator names (`--ssh-login-user-macos`, which must be an
   account; `hk ssh` to a Mac needs it, as the coordinator signs for a Mac only when it names one),
   else the single local administrator (user id of 501 or more, member of `admin`, not
   hidden, the rule of the operator keys); with none or more than one, or a named user that does
   not exist, the state is `no_login_user`. A name that is not a plain account name (letters,
   digits, `.`, `_`, `-`) is `config_invalid`, since it becomes the name of a file.
3. When the group `com.apple.access_ssh` exists, the login user is in it, or the group nests
   `admin` and the login user is an administrator; otherwise the state is
   `blocked_by_access_group`. The daemon never edits a group: add the account to the group by
   hand (or by device management) and the next record is taken up.
4. `password_auth = off` is `unsupported`: a Mac has no shadow file to prove that no account is
   left without another way in.

Remote Login is then ensured, by `launchctl` and not by `systemsetup`, which needs Full Disk
Access: `launchctl print system/com.openssh.sshd`, and only when the job is not loaded, `enable`
and `bootstrap` of `/System/Library/LaunchDaemons/ssh.plist` and `print` again. When that fails
the state is `reload_failed` with `remote_login` as the detail, and no file is written. It runs at
each apply, and so when the daemon starts and takes up the coordinator's record again: a Mac that
lost Remote Login gets it back, with no file rewritten when the files are already as asked. launchd
starts sshd per connection, so there is no reload: sshd reads the files at each start, and the
check is `sshd -t` and the banner.

A revert (`enabled = false`) removes the files and leaves Remote Login on, since turning it off
could cut a login that came by `authorized_keys`; the daemon never runs `launchctl disable` or
`bootout`. The test `device_mac` of `hostkeeper-privileged` (the `macos-device` job of
`release.yml`) applies a CA through this flow on the Mac, logs in over ssh with a certificate
for the administrator account, and reverts.

### Boot id

The daemon's clock reads the boot id through a port, `hostkeeper_steps::BootIdSource`. On a Mac
it is `hostkeeper_launchd::SysctlBootId`: the `kern.bootsessionuuid` sysctl, a UUID the kernel
makes at each boot, accepted only as a UUID (`hostkeeper_launchd::parse_boot_session_uuid`), so a
boot id is never empty. One that cannot be read or parsed is an error, read as "the host may have
rebooted", never as the same boot: a stamp of an unknown boot measures no elapsed time (the step
runner begins such a window again once, when it first meets it, then counts it on its own
process's monotonic clock); the start pass reads the step records as after a boot, alerts
`journal_unavailable`, writes no `.boot-id` and runs no hook. A stamp of an unknown boot is stored with an empty `boot_id`, the value
older releases wrote on a Mac, so the on-disk format is unchanged.

### The device run

The job `macos-device` of `.github/workflows/release.yml` runs on a GitHub-hosted arm64 macOS
runner (`macos-15`) as root, in the beta stage of the release pipeline: for the newest release of a
run, after its build and before the Mac's installer is promoted to stable, beside the job
`macos-test`, which runs the tests of the Mac's crates on the same runner (CONTRIBUTING.md says
which). No pull request runs a macOS job, and a failure of either job holds back the macOS
installer's promotion alone.
Both also take the Mojo programs the farm built for the Mac (the artifact `mojo-unsigned-macos-arm64`
of the commit's artifacts run, which the Linux job `mojo-macos` of the same workflow brings to them,
since a Mac job holds no token): `macos-test`, for each of `hostkeeper`, `hk`, `hello` and `hostkeeper-bootstrap`,
runs three one-line steps on its runnable directory (they call no `cargo xtask` verb, because the xtask of
that job is the one of the release's own commit, which may be as old as the floor): `codesign --force --sign -`
on every dylib of its `lib/` and on the program, which is ad hoc, with no hardened runtime and no entitlement;
`codesign --verify --strict` on the same files; and `env -i <dir>/<name> --version`, which must exit 0, so that a
refusal of the dynamic loader fails the job. The release's own signing run (`sign-code` in `artifacts.yml`) proves
the Developer ID signature with the hardened runtime in the same way. `macos-device` runs the `launchd_device`
program as root, which bootstraps a step job through the real `launchctl`, boots it out, probes its
own process and reads the boot id, and exits 0 only when each held. Where the farm built none (a
farm outage, a fork), each job says so in its log and skips those steps.
Its tests (`crates/hostkeeper-privileged/tests/device_mac.rs`, `device_mac_e2e.rs`,
`device_mac_selfupdate.rs` and `self_update_across_releases.rs`) are not
counted by the coverage gate; what they drive is measured against fakes on Linux. They:

- start the daemon as a launchd job of the system domain, with a config and directories of their
  own, read the Mac's boot id in the `.boot-id` its start
  pass wrote;
- run the fixture hook in mode `sleep` as a step job through `LaunchdLauncher` with a bound of 5
  seconds: the job is booted out at the bound, the step has no exit code (a failed step), and
  launchd no longer holds the job;
- read a running job, an ended job and an unknown label through the observer's service manager:
  active, inactive, not found;
- read the boot id from `kern.bootsessionuuid` twice: a UUID, the same on both reads;
- check the process identity against real processes and print what `proc_pidpath` and the image
  lookup give when the file is unchanged, renamed over, unlinked, started through a link, at a
  path longer than `PROC_PIDPATHINFO_MAXSIZE`, and run by another user;
- check the package check's verdicts on real files: an ad-hoc signed copy of `/usr/bin/true` is
  valid, one without its signature is unsigned, one with a changed byte is invalid, and a file
  given `com.apple.quarantine` with `xattr -w` is quarantined;
- update hello's macOS package end to end (`device_mac_e2e.rs`): the real coordinator, in the
  test's process, orders each version, and the daemon, a launchd job, fetches it from a release
  channel the test serves on loopback, checks its attestation with the pinned `gh` against a test
  trust root, unpacks it with the checks above, links its plists and runs hello's hook in step
  jobs. The package is the released one with the test's paths and port, and with a `bin/hello`
  that answers `/version` with the version it was installed as. The test asserts from
  `/Library/LaunchDaemons`, the package directory, `launchctl print` of the slots' jobs, the
  daemon's `Status` and the coordinator:
  - install `1.0.0`: both plists are links into `current` and resolve to `1.0.0`'s, launchd holds
    both jobs loaded from them, `hello.a` serves `1.0.0`, and `Status` reports hello live and
    healthy with the running executable confirmed as `1.0.0`'s;
  - update to `1.1.0`: `current` is `1.1.0`, both jobs were booted out and bootstrapped again from
    `1.1.0`'s plists and run its program, `hello.b` serves it, and `Status` confirms it;
  - update to `1.2.0`, whose server answers `/readyz` with 503: the update fails in
    `gate_release`, reason `not_ready`, `current` is `1.1.0` again, both jobs are loaded from
    `1.1.0`'s plists and none from `1.2.0`'s, `hello.b` serves `1.1.0`, and the coordinator marks
    `1.2.0` bad;
  - uninstall: both plists are gone, launchd holds neither job, and hello's package directory and
    its paths in `placed.json` are gone.
- update hostkeeper itself under launchd (`device_mac_selfupdate.rs`, the Mac twin of the Linux
  `self_update.rs`): the daemon, a launchd job of the daemon's own plist from `current` of its
  binary directory, is ordered to the next version with releases the test seals in its package
  store and a coordinator of files the test writes:
  - an installed daemon ordered the update: it links `next` at the new binary and exits, launchd
    starts the job's program, the old binary execs the new one, which finishes the switch
    (`current` the new version, `previous` the old one), settles the update `Succeeded` and
    reports it;
  - a daemon the pkg installed (no package of hostkeeper) ordered the install of the next
    release: the same, and the package is installed at the new version;
  - a daemon the pkg installed ordered the install of the version it runs: `Succeeded` at once,
    with the same process;
  - a next binary that cannot start: the old binary execs it three times, then settles the update
    `Failed` (`self_update_fallback`), lists the version bad and runs, with `current` never
    moved;
  - the real coordinator in the test's process, answering each heartbeat the daemon wrote (its
    rollout asks two healthy heartbeats of a host at its version), orders the update: the daemon
    restarts into the next version, the new binary reports the update's `Succeeded` under the
    coordinator's order id and its own job running, healthy and at the new version, and the
    coordinator reads the host baked and hostkeeper converged;
  - each of these tests that finds the package installed also reads launchd's override database:
    the package ships the plist of the test's job in `/Library/LaunchDaemons` and names no `run`
    (as hostkeeper's own package ships the daemon's plist), and after each install and update,
    the update over the kept first version included, `launchctl print-disabled system` does not
    list the job disabled and `launchctl print system/<label>` finds it loaded, and lists the
    daemon's own job, `dev.hostkeeper.hostkeeper`, enabled (the daemon's `activate` of its own
    package enables it). A reboot cannot be done on the runner; the proof with one on a farm
    Mac is section 6a of [operations/mac-proof.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/operations/mac-proof.md).
- install and update a package of hostkeeper's own shape with the `macos-pkg` installer's real
  tools (`install_macos_pkg.rs`, `install_macos_pkg/own_shape.rs`): a package whose payload ships
  a job's plist and whose manifest names no `run` is installed, updated twice over the kept
  previous version and rolled back twice, and after each step the job (of a label of the test's
  own) is not disabled and is loaded; a job an earlier release left disabled stays so across the
  `activate` until `MacosPkg::enable` makes it enabled; and a job the kept version's `run` named
  and the new one's does not is disabled.
- update hostkeeper itself from the published release `previous-release.toml` pins to this build
  (`self_update_across_releases.rs`, the cross-release rig, which runs on Linux too; CONTRIBUTING.md
  says how the pin moves): the released daemon is the job `dev.hostkeeper.hostkeeper` of the
  daemon's own plist in `/Library/LaunchDaemons`, ordered by the real coordinator with packages
  from the loopback release channel. The pin is release 0.1.194, which hands over: it updates to
  this build by the hand-over, and this build settles the update `Succeeded`; a version of this
  build that cannot start is fallen back from by the released binary's hand-over (three tries,
  then `Failed`, `self_update_fallback`), with no fallback job armed or removed; and this build
  updates to itself under a newer version name by the hand-over.
