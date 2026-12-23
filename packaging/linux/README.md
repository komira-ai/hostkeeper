# Linux packaging

What a Linux host needs before hostkeeper can deliver anything to it: the daemon, its unit
and its config (`docs/design/hostkeeper-design.md`, sections 4.1 and 4.6). The files here are
the sources of a deb, an rpm and a boot-image overlay. The boot server of network
install is not in them: it is the separate `pxe` package (`docs/design/network-install.md`). Building the binaries, building a boot image, signing and
publishing the packages are not here.

| file | what |
|---|---|
| `hostkeeper.service` | the bootstrap unit, the one the deb, the rpm and a boot image install at `/usr/lib/systemd/system/hostkeeper.service`: the daemon as root, `Type=notify`, started as `/usr/bin/hostkeeper daemon` with its paths as flags and no `ExecStartPre=`, with `Restart=always` and no start limit of its own, and restarted by a 60-second watchdog its heartbeat loop feeds (`WatchdogSec=`, four heartbeat periods), with its memory protected (`MemoryMin=640M`, `OOMScoreAdjust=-900`, [below](#memory-protection)); it conflicts with kbf's update agent and its root half and is ordered after them, so a handoff stops one before it starts the other |
| `units/hostkeeper.service` | the package unit, the one hostkeeper's own package carries as `units/hostkeeper.service` and its install links in `/etc/systemd/system/`: the same keys, but it starts `current` of the binary directory of its own update |
| `hostkeeper.tmpfiles.conf` | the daemon's directories and their modes, as `/usr/lib/tmpfiles.d/hostkeeper.conf` |
| `drop-ins/<unit>.d/hostkeeper-memory.conf` | the drop-ins that protect the memory of `systemd-networkd.service`, the ssh server (`ssh.service`, `sshd.service`) and `system.slice`, installed as `/usr/lib/systemd/system/<unit>.d/hostkeeper-memory.conf` ([below](#memory-protection)) |
| `network/10-netplan-eno1.network.d/hostkeeper-keep-dhcp.conf` | the networkd drop-in that keeps the DHCP address and routes of a farm node's LAN interface when networkd fails the link (`KeepConfiguration=dhcp`), installed as `/usr/lib/systemd/network/10-netplan-eno1.network.d/hostkeeper-keep-dhcp.conf` ([below](#a-link-networkd-failed)) |
| `hostkeeper.toml.template` | the daemon config with a `@@NAME@@` placeholder in each value that belongs to a site |
| `os-updates/99hostkeeper-maintenance`, `os-updates/hostkeeper-maintenance.conf` | the apt and needrestart settings that leave the updates of the host's packages, and the restarts they need, to hostkeeper's maintenance, installed as `/etc/apt/apt.conf.d/99hostkeeper-maintenance` and `/etc/needrestart/conf.d/hostkeeper-maintenance.conf` ([below](#os-updates-hostkeepers-maintenance-alone)) |
| `nfpm.yaml` | the deb and the rpm, for nfpm |
| `scripts/postinstall.sh`, `scripts/preremove.sh` | the packages' scripts: make the directories, enable the unit on a first install, disable it on removal |
| `overlay/` | the same files laid out as an image root, for a boot-image build to copy |

`cargo test -p xtask --test packaging` reads every file here and checks it: the keys and
command lines of each of the two units; that the bootstrap unit starts the installed binary,
`/usr/bin/hostkeeper`, one of the paths the daemon seeds and execs from;
that the package unit starts `current` of the daemon's binary directory;
that neither has an `ExecStartPre=`, passes a flag the binary's parser refuses (`--admin-socket`
among them) or sets `RuntimeDirectory=`; that each restarts the
daemon's exit after its own update and sets no start limit; that the
package unit is the file hostkeeper's package is built with; that the directories are the
design's with the design's modes, that the template is refused until each placeholder is filled
and loads once they are, that each unit and drop-in protects the memory [below](#memory-protection) says and
`system.slice` at least the sum of its protected children, that the networkd drop-in sets
`KeepConfiguration=dhcp` and nothing else and is installed where networkd reads it for netplan's
`eno1`, that the apt setting turns off
unattended upgrades alone, from a part apt reads after the distribution's, and the needrestart
setting sets the list mode alone, from a part needrestart reads, that the packages carry exactly
their files and the console's issue link and no key, certificate, token or config, that the daemon, `gh` and the trusted root are installed at their paths from
where `cargo xtask release nfpm-stage` writes them, that the scripts never start the unit, and
that the overlay equals these sources.

## The binary the units start

There are two unit files, and they differ in the program they start.

The bootstrap unit (`hostkeeper.service`) starts `/usr/bin/hostkeeper daemon`, the binary the
deb or the rpm installed, with the daemon's paths as flags. That binary, started from a packaged
path (`hostkeeper_daemon::packaged`), gives the binary directory
of hostkeeper's own update (design section 6.6) its first binary when `current` starts nothing
(under the state directory's lock), and then execs `current` with its own arguments, keeping its process id. In the binary directory each
version is one executable in `versions/<version>`, and `current` and `previous` are links to
them. So the first start of a host runs the binary the package installed, and every later start
runs the binary the last update chose. A binary started from `versions/` never seeds or execs.

The package unit (`units/hostkeeper.service`) is the one hostkeeper's own package carries. A
self-update links it in `/etc/systemd/system/`, where it takes the place of the bootstrap unit.
It starts `/var/lib/updater/state/hostkeeper/bin/current` itself, never `/usr/bin/hostkeeper`,
which only a deb or rpm upgrade replaces and so is, on most hosts, older than `current`. It has
no `ExecStartPre=`: `current` exists before the unit is linked, because the bootstrap unit's
start gave the binary directory its first binary. A host that loses `current` (the link or the
file it names) has a unit that starts nothing; the repair is in
[docs/operations/self-update-after-bootstrap.md](../../docs/operations/self-update-after-bootstrap.md),
"A current that starts nothing".

Neither unit sets `RuntimeDirectory=`: the daemon binds no socket and makes `/run/hostkeeper`
mode 0700 itself; `hostkeeper.tmpfiles.conf` makes it at boot.

- A self-update stages the new binary in `versions/`, points the link `next` at it and exits 0
  (the hand-over, design section 4.3); `current` is not moved. `Restart=always` starts the binary
  `current` names, the old one, which execs `next` while its start count lasts, raising the count
  at each exec. The new binary's start finishes the switch (`previous` to the old binary,
  `current` to itself) and confirms the update. A new binary that does not start, or exits before
  it confirms, leaves the count raised; at the third such start the old binary settles the update
  failed, marks the version bad and runs as the daemon, with `current` where it was. There is no
  fallback unit and no start limit: the unit retries a daemon that cannot start every second
  (`RestartSec=1`), however many times.
- Once `current` exists, upgrading the deb or the rpm replaces `/usr/bin/hostkeeper` and does not
  change the binary the daemon runs: hostkeeper's own update does that. A self-update also links
  the unit its package carries in `/etc/systemd/system/`, which then takes the place of the one
  the package installed; the two differ in the program they start (above).
- The binary directory is under `/var/lib`, so the unit executes a file there: a host whose
  `/var/lib` is mounted `noexec`, or whose SELinux policy does not let systemd execute files of
  that directory, cannot start the daemon this way.
- A host whose unit predates these (`ExecStart=/usr/bin/hostkeeper`, `Restart=on-failure`)
  gets one from the deb, the rpm or a boot image built from these files, not from a self-update:
  under that unit the daemon's exit after a self-update is final.

## The packages

`nfpm.yaml` says how to build them: one deb and one rpm for each Linux platform
of hostkeeper's packages, `linux-x86_64` (`amd64` for the deb, `x86_64` for the rpm) and `linux-arm64` (`arm64`, `aarch64`). The daemon in them, `hostkeeper`, is the static (musl) build, so a package runs on every release of its family
and needs no library of the host. `hostkeeper_<version>_<arch>.deb` and
`hostkeeper-<version>-1.<arch>.rpm` install:

| path | mode |
|---|---|
| `/usr/bin/hostkeeper` | 0755 |
| `/usr/lib/systemd/system/hostkeeper.service` (the bootstrap unit) | 0644 |
| `/usr/lib/tmpfiles.d/hostkeeper.conf` | 0644 |
| `/usr/share/hostkeeper/hostkeeper.toml.template` | 0644 |
| `/usr/lib/hostkeeper/gh` | 0755 |
| `/usr/lib/hostkeeper/trusted_root.json` | 0644 |
| `/usr/lib/systemd/system/ssh.service.d/hostkeeper-memory.conf` | 0644 |
| `/usr/lib/systemd/system/sshd.service.d/hostkeeper-memory.conf` | 0644 |
| `/usr/lib/systemd/system/system.slice.d/hostkeeper-memory.conf` | 0644 |
| `/usr/lib/systemd/system/systemd-networkd.service.d/hostkeeper-memory.conf` | 0644 |
| `/etc/apt/apt.conf.d/99hostkeeper-maintenance` | 0644 |
| `/etc/needrestart/conf.d/hostkeeper-maintenance.conf` | 0644 |
| `/usr/lib/systemd/network/10-netplan-eno1.network.d/hostkeeper-keep-dhcp.conf` | 0644 |

all owned by root. `gh` and the trusted root are what the daemon checks every package's attestation with: a
pinned `gh` (the distribution's own may have no `gh attestation`) and the Sigstore trusted root
captured when the package was built. Before nfpm runs, `cargo xtask release nfpm-stage` checks
that each program of `--binaries` is a static ELF of the architecture, checks the `gh` archive
against its pin, and writes the daemon, `gh` and the trusted root into `target/nfpm/`;
`cargo xtask release check-linux-pkg <package> --staged target/nfpm` then reads each built
package back and refuses a program that has an interpreter or a NEEDED entry (a dynamic
program) and any declared dependency, besides the files and the link below. Where they come from, how
the pin is bumped and what a stale trusted root does are in
`docs/deploy/verify-a-release.md`, "What the Linux packages check packages with".

The packages also install one link, `/etc/issue.d/hostkeeper.issue`, to
`/run/hostkeeper/enrollment.issue`: the console's issue file, which the daemon writes after each
step of its enrollment (the request's state, the coordinator and the key hash), so the login
prompt of the machine's console shows the key hash to check before approving
([docs/operations/enrollment.md](../../docs/operations/enrollment.md#check-the-key-hash)). The
link points at nothing until the daemon first writes the file.

On a first install of the deb or the rpm the post-install script makes the directories of
`hostkeeper.conf` and enables the unit. It does not start it: the daemon first runs at the next
boot, or when the operator runs `systemctl start hostkeeper.service`, from the copy of
`/usr/bin/hostkeeper` its seed puts in the binary directory (above). The package unit
(`units/hostkeeper.service`) is not installed by either package; hostkeeper's own package
brings it. An upgrade leaves the unit
enabled or disabled as it was. Removing the package disables the unit; it does not stop a
running daemon, and it removes none of the daemon's directories.

The packages do not place `/etc/hostkeeper/hostkeeper.toml`, so an upgrade never replaces a
host's config. Whoever installs the package places it:

1. Copy `/usr/share/hostkeeper/hostkeeper.toml.template` to `/etc/hostkeeper/hostkeeper.toml`.
2. Replace each quoted value holding an `@@NAME@@` placeholder, quotes included, with the
   value its comment describes. `hosted_runner` takes `true` or `false` without quotes, and
   `refs` one or more quoted globs.
3. Make it root's, mode 0600: `chown root:root` and `chmod 0600`.

The file holds no secret. The config loader (`crates/hostkeeper-config`) refuses it while a
placeholder is left, while it is owned by another account or writable by the group or others,
or when it holds a key it does not know, and a daemon whose config does not load does not start
(design section 4.1); systemd starts it again for good (see above), so it starts once the
config is fixed, with nothing to reset. What the daemon does on a host that
has a config but no certificate yet, its enrollment, is design section 5.7. The whole procedure
for one node, from its inventory record through installing, filling the config and starting the
unit by hand to its approval and first heartbeat, is
[docs/operations/enrollment.md](../../docs/operations/enrollment.md#bootstrap-a-linux-node).

## Memory protection

In a host-wide memory stall (a global OOM, the kernel reclaiming and thrashing for minutes
before its OOM killer acts) every process waits on reclaim, the daemon and the network daemon
among them. A daemon that cannot run cannot send `WATCHDOG=1`, and systemd's stop of it waits on
the same stall: one such stall held a daemon in `stop-watchdog` for 26 minutes before its
`SIGKILL`. The same stall timed out a route networkd was setting, networkd put the link in the
failed state and stopped its DHCP client, and when the lease ran out the kernel removed the
address and the default route: the host went silent until a person came. So the packages
protect, with systemd's own settings and nothing in the daemon, the memory of the units that
decide whether a host stays managed and reachable:

| unit | where | `MemoryMin=` | `OOMScoreAdjust=` |
|---|---|---|---|
| `hostkeeper.service` | both units | `640M` | `-900` |
| `systemd-networkd.service` | drop-in | `64M` | `-900` |
| `ssh.service`, `sshd.service` | drop-ins | `32M` each | none |
| `system.slice` | drop-in | `768M` | (a slice has none) |

- `MemoryMin=` (systemd.resource-control(5)) is the cgroup's `memory.min`, a hard protection:
  the kernel does not reclaim the unit's memory within it, and runs the OOM killer rather than
  reclaim it when nothing else is left. It protects what the unit uses
  up to the value and reserves nothing: an idle unit's unused protection is free for others.
  The daemon's value is its measured memory, 0.48 GB (`MemoryCurrent=` of `hostkeeper.service`
  on a build-farm node), and a third more; the packaging test refuses a value under the
  measurement. networkd's resident memory is a few megabytes, ssh's server's less.
- `OOMScoreAdjust=-900` (systemd.exec(5)) makes the kernel's OOM killer choose nearly any other
  process first, without making the daemon or networkd unkillable (-1000 would). A process
  inherits the score of the process that starts it. A step's hook runs as a transient unit of
  its own (`systemd-run`), at systemd's default score and outside the daemon's cgroup; the
  programs the daemon starts itself inherit -900. The ssh drop-ins set no score because every
  login would inherit it, shielding an operator's shell. With `pam_systemd` in sshd's PAM stack
  (the default of Debian, Ubuntu and Fedora) a login's processes run under `user.slice`, not in
  the server's unit, so its `MemoryMin=` covers the server and each connection's monitor.
- `system.slice` is the parent of all three. A cgroup's `memory.min` holds only up to what its
  parent's holds (the kernel's cgroup-v2 documentation, "Effective min boundary is limited by
  memory.min values of all ancestor cgroups"), so the slice protects at least the sum of the
  children above: 640M + 64M + 32M + 32M = 768M, both ssh units counted though a host runs one.
  The packaging test holds it to that sum, computed from the files.
- systemd 247 and later, on a kernel of 5.7 or later, mount cgroup2 with
  `memory_recursiveprot`, which shares the part of a slice's protection its children do not
  claim themselves among them in proportion to their unprotected usage. A large
  service in `system.slice` would take most of that share, so the slice's value alone would not
  keep networkd's or ssh's few megabytes: the per-unit values are what protect the small daemons.
- Each drop-in is named `hostkeeper-memory.conf`, so another package's drop-in for the same
  unit is a second file rather than a conflict over one path. systemd reads both and, for a
  setting both make, the one that sorts last wins: a `system.slice` drop-in of another package
  that sorts after this one replaces 768M rather than adding to it, and must then hold the sum
  of every protected child, its own and these.
- No unit sets `MemoryMax=` or `MemoryHigh=`: the daemon has no memory limit and no restart of
  its own on memory; it is protected, not bounded.
- A drop-in for a unit the host does not have (`sshd.service` on Debian or Ubuntu,
  `ssh.service` on Fedora or RHEL, `systemd-networkd.service` on a host that runs
  NetworkManager) changes nothing. The Alpine package (OpenRC) carries none of this.

The post-install script's `systemctl daemon-reload` loads the new settings; the scripts restart
nothing. `MemoryMin=` is an attribute of the unit's cgroup, which systemd writes for a running
unit too. `OOMScoreAdjust=` is set on a process when it starts, so a running daemon gets its
score at its next start (its own self-update restarts it) and networkd at its next restart or
the next boot.

### A link networkd failed

The memory settings make the stall less likely to fail a link; they do not bring back one that
failed. In systemd 255 (Ubuntu 24.04), a request networkd gives up on (a route that timed out in
the stall) puts the link in the failed state and stops its DHCP client, and networkd never takes
the link out of that state by itself. Without more, the address keeps the lifetime of its lease,
and when the lease runs out the kernel removes it and the default route with it.

So the packages also install a networkd drop-in,
`/usr/lib/systemd/network/10-netplan-eno1.network.d/hostkeeper-keep-dhcp.conf`, for the network
file netplan generates for the interface `eno1`, the farm LAN of a node installed from the
network:

```ini
[Network]
KeepConfiguration=dhcp
```

networkd then installs the DHCP address with an infinite lifetime and keeps it, and its routes,
when a lease expires, so a failed link keeps the host reachable at its address; the link's DHCP
client stays stopped until networkd configures the link again (its next start, or
`networkctl reload`). It holds the address against the DHCP specification, so each farm node's
address is reserved for it in the router. A host with no `/run/systemd/network/10-netplan-eno1.network` (another
interface name, NetworkManager, no netplan) reads nothing of it; the Alpine package carries none.
On a host whose port to the coordinator has another name, the daemon writes the same setting in
`/etc/systemd/network/10-netplan-<port>.network.d/hostkeeper-keep-dhcp.conf`, and removes this
copy when netplan has no file for `eno1`; it never reloads networkd (`crates/hostkeeper-daemon/src/keep_dhcp.rs`).
hostkeeper adds no supervisor around networkd. What the setting does in each networkd version,
what it leaves to an operator and the checks are in
[docs/operations/host-network.md](../../docs/operations/host-network.md). The coordinator's
`silent_host` alert, a critical one, still marks a host that goes silent (after
`--alert-silent-host-secs`, 300 seconds by default).

## OS updates: hostkeeper's maintenance alone

On a host with these packages, the updates of the operating system's packages come only from
hostkeeper's maintenance ([docs/operations/maintenance.md](../../docs/operations/maintenance.md)):
it installs them in its own windows, one batch of the host group at a time, after draining each
host and within the group's `minServing`, and restarts the host when they need it. Two programs
of Debian and Ubuntu would otherwise update packages and restart services on their own, on every
host at about the same time, with no drain and no `minServing`:

- **unattended-upgrades.** `apt-daily-upgrade.timer` starts `apt-daily-upgrade.service` at 06:00
  (and up to an hour later) every day, which runs `unattended-upgrade` while
  `APT::Periodic::Unattended-Upgrade` is not `"0"`; Ubuntu's `20auto-upgrades` sets it to `"1"`.
  The packages install `/etc/apt/apt.conf.d/99hostkeeper-maintenance`, which sets it to `"0"`.
  apt reads the parts of `/etc/apt/apt.conf.d` in the order of their names and a later value
  replaces an earlier one, so the file sorts after the distribution's parts. The timer still
  runs and installs nothing. The daily refresh of the package lists (`apt-daily.timer`,
  `Update-Package-Lists`) is left as the host has it: it installs nothing, and the maintenance
  look and install refresh the lists themselves.
- **needrestart.** Its apt hook (`/etc/apt/apt.conf.d/99needrestart`, a `DPkg::Post-Invoke`)
  runs after every apt run, an unattended upgrade's, an operator's or a service install of
  hostkeeper's, and in Ubuntu's default mode under apt restarts each service that still runs a
  library the run replaced. The packages install
  `/etc/needrestart/conf.d/hostkeeper-maintenance.conf`, which sets the restart mode to list
  (`$nrconf{restart} = 'l'`): needrestart names those services and restarts none.
  hostkeeper's maintenance install already suspends the hook for its own run
  (`NEEDRESTART_SUSPEND=1`), and its reboot check reads `needrestart -b`, which restarts nothing
  in any mode. That check reboots the host, after its drain, for a kernel only
  (`NEEDRESTART-KSTA`, `/run/reboot-required`, a newer kernel installed): a service that still
  runs a replaced library (`NEEDRESTART-SVC`) is not a reason to reboot
  (`crates/hostkeeper-daemon/src/maintenance_reboot.rs`). Such a service keeps the old library
  until its next restart: the reboot of a later kernel update, or its own update.

This is what took a build-farm node out of service: unattended-upgrades upgraded `jq` and
`libjq1` at the daily timer's time, needrestart's hook then restarted the job agent's unit (which
ran a library of the upgrade), and the agent's stop drained the node for as long as its longest
job, with no rule across nodes, since the same timer fires on each.

Both files are in `/etc` because apt and needrestart read their parts from there alone. Neither
is a configuration file of the package (nfpm's `type: config`): an upgrade replaces each and
removing the package removes each, so a host without hostkeeper's package goes back to the
distribution's own updates. A part that sorts after either and sets the same key again replaces
its value. The packages' scripts do nothing for them: apt and needrestart read their
configuration at each run. Not covered: dnf-automatic on an rpm host (its timer is off unless an
operator turns it on), snaps' own refreshes, and the Alpine package (OpenRC hosts have no
unattended upgrades).

## The boot-image overlay

`overlay/` is the root of an image, holding only what a boot image adds for hostkeeper:

| path | what |
|---|---|
| `usr/lib/systemd/system/hostkeeper.service` | the bootstrap unit |
| `etc/systemd/system/multi-user.target.wants/hostkeeper.service` | a link to the bootstrap unit (relative, so it resolves in this tree too), which enables it |
| `usr/lib/tmpfiles.d/hostkeeper.conf` | the directories |
| `etc/hostkeeper/hostkeeper.toml.template` | the config template |
| `etc/issue.d/hostkeeper.issue` | a link to `/run/hostkeeper/enrollment.issue`, the console's issue file, as the packages install it |
| `usr/lib/systemd/system/<unit>.d/hostkeeper-memory.conf` | the memory drop-ins of `drop-ins/`, for `ssh.service`, `sshd.service`, `system.slice` and `systemd-networkd.service` |
| `etc/apt/apt.conf.d/99hostkeeper-maintenance`, `etc/needrestart/conf.d/hostkeeper-maintenance.conf` | the apt and needrestart settings of `os-updates/` |
| `usr/lib/systemd/network/10-netplan-eno1.network.d/hostkeeper-keep-dhcp.conf` | the networkd drop-in of `network/` |

The image build copies the tree onto the image root (`cp -a overlay/. <image root>/`, keeping
the link), installs the daemon as `/usr/bin/hostkeeper` and `gh` and the trusted root under
`/usr/lib/hostkeeper/` (the deb or the rpm does that too; the daemon, started from there, copies itself into
the binary directory at the first start), and
fills `etc/hostkeeper/hostkeeper.toml.template` into `etc/hostkeeper/hostkeeper.toml` in the
image, root's, mode 0600, as above. Nothing else. The overlay files are the files of this
directory, byte for byte; the test above fails when they differ.

## Debugging a wedged node

The daemon binds no admin socket and `hostkeeper admin` is gone. The status of a host is
`hk hosts get --node-id <id>`: whether the host is live, its last heartbeat, and each
service's lifecycle, health and step records (a pending request's `key_sha256`, to check
against the host, is in `hk enrollment list`). `hk hosts abort` stops a hung step and
`hk hosts clear-record` clears a step record that cannot be read. With the coordinator
unreachable, root stops the daemon and reads `journalctl -u hostkeeper.service`; `docs/admin.md`
is the runbook, including the by-hand rename of a record.
