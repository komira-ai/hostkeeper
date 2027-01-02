# Native packages only: hostkeeper's own package format retired, hostkeeper included

> **Update 2026-11-14.** The `mdm` package (A20, the MDM host's service) and its release assets are withdrawn. The MDM was removed from the coordinator and the repository (`docs/design/coordinator-mdm.md`, superseded); Macs enroll through the bootstrap package (`docs/design/mac-bootstrap.md`). Where this document describes the MDM, its kit, its policy gate or the `mdm` package, it describes what was removed; the rest stands.

Status: the retirement of the format is ruled; the design below is for the maintainers' ruling. Nothing here is built. This is section 10 of
[packages-repositories.md](packages-repositories.md), kept in a file of its own so that one stays under 1000 lines
(rule R12). A bare "section 4.7" is that file's; "10.4" is this file's; packages.md's sections are named with it.

## 10. The end state: no package format of hostkeeper's own

As ruled: hostkeeper's own package format ends. Every service hostkeeper deploys, and hostkeeper itself, is installed
from the platform's native package: a `.deb` from an apt repository on Linux, a signed `.pkg` on macOS. This section is
that revision. Where it disagrees with sections 0 to 9 of packages-repositories.md, with [packages.md](packages.md), with
[packages-lifecycle.md](packages-lifecycle.md), with [packages-tests.md](packages-tests.md) or with
[two-programs.md](two-programs.md) sections 4.1 and 4.4, this section wins once the items of 10.8 that it names are
built. Its tests are packages-tests.md's items A18 to A28.

### 10.1 What we run, and the end state

Today hostkeeper deploys only `hostkeeper-archive` packages, each listed in a release index, served by the release
channel and attested:

- `hostkeeper` itself, on every host of the farm;
- `hello`, the demo service, on every host of the farm;
- `mdm`, the MDM host's service, is built as one (docs/operations/mdm-package.md), whether or not the MDM host runs
  it under hostkeeper yet;
- `pxe`, the boot server of network install, ships as its own `.deb` for `linux-x86_64` and `linux-arm64`
  (two-programs.md section 6.1, N1, **Built**): hostkeeper's `.deb` and `.rpm` no longer carry `hostkeeper-pxe`, and a
  boot host gets `pxe` when the operator assigns the service there (docs/operations/network-install.md).

tierstore is next. It runs on the lab's hosts outside hostkeeper today. No host of the farm is a Mac (none is enrolled,
hostkeeper-mdm.md section 2), and none runs Alpine or an RPM-family distribution. The daemon itself is shipped for
Alpine under OpenRC (two-programs.md section 4.6), with its own `.apk` and the required `openrc-device` check. That
OpenRC support stays, as built, but no `apk` backend is planned: no host we run is Alpine.

**The end state.** Two installers, each the format's own tool run by the daemon as root:

| Host | Installer | Entry |
|---|---|---|
| Debian, Ubuntu and their derivatives | `apt` (A7) | A repository entry: `repository`, `package_version`, the required `digest` pin, the manifest (section 2) |
| macOS | `macos-pkg` (A9) | The named-version form of section 4.7 of packages-repositories.md: `repository` (the channel, as the apt entry's), `package_version`, `digest`, `bytes`, the manifest; no location, no attestation (10.3) |
| An RPM-family host | `dnf` (A8, later, section 6) | As `apt` |
| Any other host, Alpine included | None | |

`dnf` waits for the first RPM-family host, since no daemon of ours ships for one. `apk` (and `pacman`) is not a
backend: the backends are `apt` and `macos-pkg`, with `dnf` later (A26 and A27 withdrawn, 10.8). A later design may
add an `apk` backend, as a repository installer shaped like section 4's `apt`, if a host we run is Alpine.

Withdrawn: `hostkeeper-archive` (deleted by A25, after the move of 10.6), `tarball` (never built; taken out of A6) and
`oci-image` (A10 withdrawn: nothing we run ships a container image to a host; the coordinator ships as an image, but it
is not a service hostkeeper deploys, 10.4). A25 takes the three names out of `hostkeeper-release`'s installer set; a
set that names one is then accepted as any unknown installer is, and no host is ever picked for it (packages.md
section 3.4).

**What a release's targets name.** One entry per platform, for every service, `hostkeeper` included:

```text
"targets": {
  "linux-x86_64": { "entries": [
    { "installer": "apt", "repository": "komira-stable", "package_version": "1.6.0-1", "digest": "<64 hex>",
      "manifest": { "package": "tierstore", "run": ["tierstore.service"], "hook": { "timeout_secs": {...} },
                    "installer_bounds": {...}, "min_hostkeeper": "0.1.200" } } ] },
  "linux-arm64":  { "entries": [ { "installer": "apt", ... } ] },
  "macos-arm64":  { "entries": [
    { "installer": "macos-pkg", "repository": "komira-stable", "package_version": "1.6.0",
      "digest": "<64 hex>", "bytes": "...", "manifest": { "package": "dev.tierstore.server", "run": ["tierstore"], ... } } ] }
}
```

During the move (10.6) a list also holds one `hostkeeper-archive` entry after the native one. A host of a platform or
distribution with no entry it can install shows `no_build_for_host`, as today; none of the farm's does.

### 10.2 Where each piece of today's archive goes

| Today's archive | In a `.deb` | In a `.pkg` | Who acts on it |
|---|---|---|---|
| `bin/<program>` | Wherever the package puts it, usually `/usr/bin/<program>`, or `/usr/lib/<package>/` for a program no one types | Wherever the package puts it, usually under `/Library/Application Support/<service>/bin/` | The format's tool installs it; the service runs from where it is installed (sections 4.7, 5) |
| `units/` | The package's unit files, wherever it puts them, usually `/usr/lib/systemd/system/<unit>`; the package may enable them | The package's plists, usually `/Library/LaunchDaemons/<label>.plist` | hostkeeper starts, stops and observes the `run` units, and starts a `run` unit that nothing enables (section 5) |
| `files/` and `[[files]]` | The package's own files, wherever it puts them: `/etc/<service>/…` as conffiles, `/usr/share/<package>/…` | The package's own files, usually under `/Library/Application Support/<service>/` | The format's tool; removed by the purge or the receipt |
| `[hook] command` | The entry's `hook.command`: the absolute path of a program the package installs, and leading arguments | The same | hostkeeper runs the program's sealed copy in the version's `tree/` (below) |
| `manifest.toml`'s name, version, platform | Control fields `Package`, `Version`, `Architecture` | `PackageInfo`'s `identifier` and `version` | Checked against the order at `stage` (sections 4.3, 4.7) |
| `manifest.toml`'s `min_hostkeeper`, `[units] run`, `[health] url`, `[hook]` bounds and `boot`, `[params]` | The entry's manifest in the call (packages.md section 4.2), as for every entry since A1 | The same | Checked by the coordinator and the daemon (packages.md section 4.4) |
| The archive's Sigstore bundle | The repository's signature and the pin (section 3.3) | The package's signature and the pin (section 4.7) | 10.3 |
| Per-host settings | Not in any package: host setup's, as `hostkeeper.toml` is; the host's own values (its id, its host group, its platform, its labels) are in the facts file the daemon writes from what the coordinator sends (`--facts-file`, by default `/var/lib/hostkeeper/facts.json`, [hostgroups.md](hostgroups.md) section 6.4) | The same | The operator; the coordinator for the facts file, which a service reads |

**The hook is the manifest's command.** The entry's `hook.command` names the hook. Its first element is the absolute
path (the grammar of `hostkeeper_config::names::check_path`) of a file the package installs; the elements after it are
leading arguments. A tierstore entry with `["/usr/bin/tierstore", "update-hook"]` runs `/usr/bin/tierstore update-hook <step> [<version dir>] --params <file>`, in a transient unit under the step's bound: the contract of
`crates/hostkeeper-hook` is unchanged (the steps `prepare`, `cutover`, `verify`, `rollback`, `cleanup`, `uninstall`,
`boot`, `drain` and `resume`, the exit codes, the last line, the params file). A service ships no wrapper for it. An empty `command` gets the
built-in steps (packages-lifecycle.md section 6.3), and `hook.boot`, `hook.drain` and `hook.resume` need a command, for every installer. The hook's
bounds, `timeout_secs`, `verify_deadline_secs`, `boot`, `promotion_ceiling_secs`, `cleanup_retries` and `rollback_defer_secs`, stay in the
manifest's `Hook`.

The daemon runs the sealed copy of that file in the version's extracted tree, `<version dir>/tree/<path>`, following
links inside the tree as if it were the root of the host (a link to `/usr/lib/tierstore/tierstore` is read from the
tree, never from the host). So `prepare` runs before `activate`, from the version being installed, as it always did; and
`rollback` runs the previous version's program from its kept tree, which works also after a first install's package was
purged. The seal's digest covers the program. `stage` refuses (`Failed`, `release`, `manifest_invalid`, the text naming
the command and why) only a command whose program is not an executable regular file of the extracted package, or whose
first element is not an absolute path (the coordinator refuses the latter earlier).

What the caller of `SetDesired` decides is therefore wider than before (packages.md section 8.2): the program among the
files of the package, and its leading arguments, besides the params, the bounds, the `run` units and the health URL.
That is acceptable because the manifest is checked by the coordinator and by the daemon and every set is audited, and
because the program is still a file of the signed, pinned bytes: the caller cannot name a program the package does not
contain.

**What replaces `manifest.toml`: nothing hostkeeper-specific in the package at all.** The package's identity is
in its own control fields. What hostkeeper needs to run the service, the hook included, is the entry's manifest, the
message A1 built, which the coordinator and the daemon check and every set audits. A small hostkeeper file inside the
package was weighed: it would be signed with the package, but it would be a second place for what the manifest says, a
hostkeeper format again, and one more file every service's packaging writes.

**Maintainer scripts run.** A `.deb` may have `preinst`, `postinst`, `prerm`, `postrm`, `config` and `triggers`, and a
`.pkg` may have `Scripts` in its component and `preinstall` and `postinstall` (`PackageInfo`'s pre and post scripts too).
The `package_scripts` reason is no longer produced; its token stays in the enums so that a report from an older daemon
still parses. What a script must not do is start a unit before the hand-over, and that is held on the two formats
differently:

- **On `apt`**, the installer writes `/usr/sbin/policy-rc.d` (mode 0755, `exit 101`) around the `apt-get install` of
  `activate` (install, upgrade, downgrade and rollback) and around each `dpkg --purge` try of `remove`. `invoke-rc.d`
  and `deb-systemd-invoke` (what debhelper's generated scripts call) honour it, so through them no script of the
  package, nor of a dependency apt installs in the same run, starts, stops or restarts a service; a script that calls
  `systemctl` itself is not held back. Both runs also carry `NEEDRESTART_SUSPEND=1` and `NEEDRESTART_MODE=l`, so
  needrestart's apt hook restarts nothing either. The file is removed afterwards, on success and on failure, and a stale one (a
  killed run) is removed at daemon start before any package-manager call. A `policy-rc.d` that is not hostkeeper's own
  text, an operator's, is left untouched and not replaced, and then rules. A `postinst` may enable the package's units,
  and they stay enabled; hostkeeper starts them at `cutover`.
- **On a Mac**, the `.pkg`'s scripts run when `installer` runs them, during `activate`, before `cutover`, and nothing
  holds back a job they load. A service whose `.pkg` scripts bootstrap its job starts it before `cutover`, so such a
  service needs the built-in steps or a hook that tolerates it. Booting out and bootstrapping the `run` labels at
  `cutover` stays hostkeeper's.

**What hostkeeper does not decide about a package's files.** There is no path rule, unit-name rule, or rule about
links, drop-ins, cron files or `sudoers.d` files: the package installs what it installs, and dpkg's own refusal of a
file another package owns stays dpkg's. What stays is integrity, not shape: the order's SHA-256 pin, apt's signature
check (the `.pkg` signer check on a Mac), `apt-mark hold` once installed, and `package_not_ours` for a package of the
same name installed by hand. The `run` units are not checked against the package either: hostkeeper never refuses one.
It writes the `[Install]` links (`WantedBy=`, `RequiredBy=`) of a `run` unit whose file is in the tree, as before, and
leaves any link already there. At `cutover` and at every daemon start it starts each `run` unit that has no such link
(no `[Install]` targets, or no unit file in the package), so a unit that nothing enables still runs. At a daemon start
it starts none of a service whose hook names a `boot` step: that step, run right after, decides which units run (an
instance of a template pair, such as tierstore's `tierstore@a` and `tierstore@b`, of which only one serves).

**What the daemon checks before it runs anything**, in order, each before the next reads a byte:

1. **The order**: the entry's shape and kind, the installer listed, `min_hostkeeper`, the manifest's checks
   (packages.md section 4.4), `hook.command`'s first element absolute and `hook.boot`, `hook.drain` and `hook.resume` only with a command.
2. **The bytes**: for `apt`, the suite's signature by the host's keyring, the stanza's `SHA256` equal to the pin and
   its `Size` within bounds, the simulation, the downloaded file hashed equal to the pin (section 4.3); for
   `macos-pkg`, the size and digest equal to the pin, then the signature's leaf among the host's signers (section 4.7).
3. **The identity**: the control fields or `PackageInfo` equal to `package`, the version and the architecture.
4. **The tree**, extracted with no script run: the core's bounded walk (and `MacVerify` on a Mac). The copy's modes
   are then normalized: setuid, setgid and group or other write bits are stripped and a foreign owner is changed to the
   tree directory's owner, since dpkg installs from the kept `.deb`, not from this copy. The manifest's hook program,
   when it names one, is an executable regular file of the tree (links followed inside the tree).
5. **The seal**. Only then the hook's `prepare`, from the tree, and `activate`, the format's tool under its bound.

### 10.3 Trust: the key, the signature and the pin; the attestation leaves the host

The repository's key and the pin (`apt`, section 3.3), and the package's signature and the pin (`macos-pkg`, section
4.7), replace the bundle check of archives. **The attestation check goes from the host, and is made once, where
packages are published.**

- Both formats already carry a signature that the format's own tool checks against a key host setup placed, and the
  pin names the bytes CI asked for. The attestation would be a third check on a Mac only, since `apt` has none (section
  3.3): the two platforms would trust differently for no gain.
- The attestation says this organisation's CI built the bytes. That is checked once, before any host can see them:
  the shared release machinery's publish job, the only holder of the repository's signing key and of the `.pkg`
  signing identity, runs on `main` in a protected environment and verifies the attestation of the bytes it is given
  before it signs them (for a `.pkg`, the attestation of the unsigned build; the signed file is attested again before
  its pin is taken, section 4.7) and publishes them to testing. Its negative case, a build with no attestation refused,
  is that machinery's test, in its own repository (rule T15); A23's workflow lint holds hostkeeper's release to calling
  it. A host then trusts the signature that publishing made.
- What a host gives up. Today an attacker must get bytes built on `main` by the trusted workflow, and also set the
  release. After, an attacker who holds the signing key and can set the release (CI's OIDC identity for the service,
  an operator token, or the coordinator) installs bytes `main` never built. With the key alone they cannot choose
  which bytes a host installs (the pin), and with the deploy path alone they cannot get bytes signed. Keeping the key
  in the one publish job, behind the attestation check, is what keeps the two apart.
- What leaves the daemon (A25): `prove.rs`, its `gh attestation verify` call and the trusted root's report
  (`crates/hostkeeper-daemon/src/trusted_root.rs`; `trusted_root_age_secs` and `trusted_root_reason` stay in the
  proto, unsent). The daemon stops reading `release_channel` and `[trusted_signers]`; the loader keeps accepting both (`release_channel` may also be absent, since PP5),
  since an older binary requires them after a fallback, `pxe` reads `[trusted_signers]` from the same file,
  and the file is never rewritten. Host setup keeps writing both while a release that requires them may run.
- What stays elsewhere: `pxe` (`pxe update-hook prepare`) checks the attestation of `netboot.json` and of the `.deb` it seeds
  (network-install.md), on the hop before any key is on the new host, against `[trusted_signers]`. So the pinned `gh`,
  `packaging/sigstore/trusted_root.json` and its daily check against the live root, `trusted-root.yml`, stay, for it (hostkeeper's `.deb` keeps carrying them; `pxe` uses them from `/usr/lib/hostkeeper/`).
- A `macos-pkg` entry carries no attestation, and A18 makes the coordinator refuse one, as it refuses one on a
  repository entry (section 2.2): an attestation nobody checks must not look checked. No daemon listed `macos-pkg`
  when A18 shipped, so nothing that shipped changed; a Mac's daemon lists it from the release that runs its steps
  (`crates/hostkeeper-daemon/src/macos_pkg.rs`), with the signers file loaded and `installer` and `pkgutil` present.

### 10.4 hostkeeper's own update

**The release.** The service `hostkeeper` is set like every service: per platform one native entry, `apt` on Linux
and `macos-pkg` on macOS, and during the move one `hostkeeper-archive` entry after it (10.6). Its package is the
`.deb` and the `.pkg` that bootstrap a host today, published by the shared release machinery to the repository's
testing suite and the testing store, and promoted to stable, as every service's is. A18 changes `hostkeeper-release`'s
rule for the service from "one `hostkeeper-archive` entry" to "one native entry, and at most one `hostkeeper-archive`
entry after it"; A25 drops the archive half.

**The self-update through it** (A19). The hand-over of two-programs.md section 4.3 is unchanged:

1. `stage` the version as any `apt` or `macos-pkg` version (10.2). The new binary is `tree/usr/bin/hostkeeper` of a
   `.deb`, `tree/usr/local/bin/hostkeeper` of a `.pkg`: the path the daemon's `RELEASE_BINARY` names instead of
   today's `bin/hostkeeper`.
2. Judge it by its floor: the entry's `min_hostkeeper`, which the release builder takes from `OLDEST_READER`, and the
   backward rule, as today (two-programs.md section 4.2).
3. No hook: hostkeeper's package has none, and its steps are the built-in ones it runs today (section 4.4 there).
4. `follow_on` copies the binary to `bin/versions/<N>` (with the `lib/` beside it in the tree, as a runnable directory
   `bin/versions/<N>/{hostkeeper,lib/}`: step H33 of [mojo-hostkeeper.md](mojo-hostkeeper.md)), links `next`, writes the wait and exits 0; the restart and the
   hand-over's three steps follow.
5. `N`, once it has confirmed itself, runs `activate` of its own version: `apt-get install hostkeeper=<V>` and the
   hold, or `installer -pkg`, and records it. Only now do the package database and `/usr/bin/hostkeeper` change. The
   record keeps the `activate` pending until it is done, so a crash between the confirm and the end of `activate` is
   resumed by `N`'s next start. The verdict `Succeeded` is reported after `activate`. A deferred `activate`
   (`package_manager_busy`, section 4.5) stays pending and is tried again on the deferral's schedule, as any deferred
   step is. A failed one is `Failed` with section 4.5's class and reason (`dpkg_error`, `installer_error`); `N` keeps
   running, since it has proved it starts, and is not rolled back, and it reports hostkeeper's drift (the package
   database still at the old version). The rollout gate stops on it, and a `ForceRollback` hands back to the old
   version, whose package is still the installed one. The record gains one optional field, the pending `activate`,
   which an older reader reads as absent, as `next` and `starts` were (two-programs.md section 4.3); no older binary
   ever meets it, since only `N` writes it, after its confirm.

**Why `activate` comes after the confirm.** The unit starts `/usr/bin/hostkeeper` (below). If dpkg replaced it before
`N` proved it starts, an `N` that crashes before its hand-over code would be started for ever, with nothing left to
fall back to. After the confirm, the binary the package installs is one that has started on this host. This keeps the
invariant of two-programs.md section 4.1, that the unit starts a binary that ran, while the package database names the
version that runs.

**One unit.** The `.deb`'s `/usr/lib/systemd/system/hostkeeper.service` (`ExecStart=/usr/bin/hostkeeper daemon`,
which seeds and execs `current`, two-programs.md section 2.1) is the only unit. The archive's package unit
(`units/hostkeeper.service`, linked into `/etc/systemd/system/`) is taken away by the move (10.6) and deleted with the
archive. two-programs.md section 10 had the package unit start `current` for good because `/usr/bin/hostkeeper` was as
old as the host's last `.deb`; from A19 it is the last version that confirmed. On a Mac the plist already starts
`/usr/local/bin/hostkeeper` (two-programs.md section 4.1).

**hostkeeper's own package has scripts**, like any package (10.2). It is also the bootstrap package,
installed by dpkg or by MDM before any daemon runs, so it makes its directories and enables its own unit or job. Its
scripts are the texts the packaging tests hold today, with one change: the `.pkg`'s postinstall enables and bootstraps the
job only when launchd does not have it loaded, so an `installer` the daemon itself runs never boots the daemon out
in the middle of its update. That change lands in A19 itself, so that `rollback_below_installer`'s row for A19 also
keeps a Mac from installing an older `.pkg` whose postinstall boots the job out. The plist's text then takes effect
at the next boot; the packaging tests hold it unchanged, and a release that changes it says so in its notes. The
`.deb`'s postinst already enables the unit only on a first install and never starts or restarts it, and its prerm
acts only on `remove`; every shipped `.deb` has those texts (A19's device test upgrades from the `.deb` of the release
X1 pins). The repository's signature, or the package's, is their trust, as for every byte. Its file list is
packaging/linux/nfpm.yaml and docs/macos.md, held by its packaging tests; the daemon applies no rule of its own to it.

**The bootstrap install is adopted.** A host set up from the `.deb` or the `.pkg` holds `hostkeeper` in its package
database with no record. A daemon with a native installer that finds, at its start, its own package at the version
`current` runs, and no `hostkeeper-archive` version of `hostkeeper` on the host, records it as installed by that
installer, and sets the hold (`apt-mark hold`), so nothing but hostkeeper replaces `/usr/bin/hostkeeper` from then
on; that is not drift. Its next update is an `update` through the installer. A host that runs `hostkeeper` from
archives is moved instead (10.6).

**The coordinator** is not a service hostkeeper deploys. It ships as its container image and its packages, published
by the shared release machinery as tierstore's are, and its deployment updates it. Nothing of it changes here but
`--release-channel`, which its deployment stops passing at 10.5 and A25 deletes.
Its deployment updates it from every published release by itself: the coordinator's machine runs
`hostkeeper-coordinator-update` (a release asset) from a timer, and a release waits until the coordinator runs it
before it sets the hosts ([coordinator-update.md](../deploy/coordinator-update.md), which weighs
this against making the coordinator a hostkeeper service).

### 10.5 The release channel's end

The coordinator's package proxy, designed to replace the channel on the lab LAN, was removed with the coordinator's MDM before it was deployed (docs/design/package-proxy.md, superseded): hosts and Macs read the public repository, and the steps below end the channel.

The channel and its sync are interim, as ruled. The channel serves archives and nothing else, and it is needed until
the last archive is ordered: a daemon before `target-v1` fetches through nothing else, and a `target-v1` daemon with no
`stores.toml` defines only the `channel` store. So, exactly:

1. Until A24, the channel is filled by `channel-sync` and `release.yml` waits for it (its `channel` job), as today.
2. A24 is the first release of every service set with native entries alone, with no archive entry and no index. It
   takes from `release.yml`'s `channel` job the wait for the channel, the comparison of its index and the index
   outputs, and keeps the job's `targets` and `newest` steps, renamed `targets`, which `set-desired` needs. It is set
   only when stage 9's condition holds (10.6).
3. Once A24's release has converged on every host, the operator stops the sync's timer (or its compose sidecar),
   removes `--release-channel` from the coordinator's deployment, and deletes the channel's tree. From then nothing
   reads it: no order names an archive, a rollback takes the host's sealed copy and fetches nothing, and a `Force` to a
   version no longer on a host stages it from the repository or the store.
4. A25 and A28 delete the code, the docs and the workflow steps (10.7). Two other readers move first: X1's rig
   (`self_update_across_releases`) runs the pinned previous release against a loopback channel, and its pin moves to
   a release from A19 on with A24, so it installs native entries; and the MDM gate's pkg allowlist (hostkeeper-mdm.md
   section 7.1) names a `.pkg` from A19's release on, so a Mac enrolled after stage 9 gets a daemon that can update.

### 10.6 The move of the farm

The stages replace packages.md section 9.2's stages 5 and 6 (A11 and A12). A stage starts when the previous one holds
on every host. A service moves only once its own release lists a native entry: that entry is added to `hello`'s
release at stage 7 and to `mdm`'s and `hostkeeper`'s at stage 8, each by its own pull request, so neither host setup
nor an automatic release moves a service before its stage.

| Stage | What | Starts when | Still answered | Back out |
|---|---|---|---|---|
| 5 | Daemons with the native installers (A6, A7; A9 on a Mac), the move and the read of stage 9 (A18, A19); the native packages built (A20) | A4's release runs on every host | Every release lists archive entries alone, ordered as today; a daemon before `target-v1` fetches through the channel | Set the previous release; nothing has moved |
| 6 | Host setup places the repository entries and the key on each host (A17's runbook, A22) and restarts its daemon, which then announces `apt` | Stage 5 on every host | A host not yet set up keeps its archives | Remove the entries and restart: the host stops announcing `apt` |
| 7 | `hello`'s release lists its native entry before its archive one (A21), and `hello` moves through its rollout plan, the canary of the move | Stage 6 on at least one host | A host not yet set up is picked the archive entry | Set `hello`'s release without the native entry; the move's rollback (below) |
| 8 | `mdm`'s release (A21) and then `hostkeeper`'s (A23) list their native entry before the archive one, and they move the same way | `hello` moved on every host | The same | The same |
| 9 | Archives stop (A24): every release set with native entries alone; the channel ends (10.5) | Both of stage 9's counts are zero (below) | Nothing of the archive | Set a release with archive entries again: the code is still there |
| 10 | Deletion (A25, A28) | Stage 9's release converged on every host | Nothing | A rollback of `hostkeeper` below A25 is allowed: A19 to A24 read native versions |

**Stage 9's condition** is two counts over every host the registry holds, whether or not it heartbeats: hosts that
run any service from `hostkeeper-archive`, and hosts whose daemon is older than A19's release (a daemon before
`target-v1` among them). `Converge` cannot give them: it counts one service's version, and a host picked nothing does
not hold its convergence. A18 adds the read: each host's services with their installer, an additive field of `Host` in
`Hosts.List` beside the daemon's version it shows today. The runbook (A22,
[docs/operations/move-to-native.md](../operations/move-to-native.md)) gives the two `hk` queries, and A24's pull
request shows both at zero. A host that keeps either count above zero is named by them; the operator brings it
up, or removes it from the fleet and installs it afresh (network-install.md). So no host is left on a daemon that
nothing can update.

**Stage 9 shipped early.** A24 and A25 landed while both counts were above zero: every host of the farm still ran
`hostkeeper` from `hostkeeper-archive` on a daemon of A19 to A24 (it announces `apt` on Linux), and A25 had taken the
move's pick out of the coordinator, so every such host was picked nothing (`installer_dropped`) and none could move.
The coordinator keeps the move's pick (below) until both counts are zero; the two queries of the runbook
([docs/operations/move-to-native.md](../operations/move-to-native.md), stage 9) are the exit condition for deleting it,
in a pull request of its own. Only the pick is kept: no release lists an archive entry again, and the move's rollback
is not ordered (below).

After stage 9 a host set up from a `.deb` or `.pkg` older than A19's release has a daemon that can install
nothing a release lists: it shows `no_build_for_host` for `hostkeeper`, and is set up again from the current package.
The runbooks (enrollment, network install, the MDM kit) install the newest release's.

**tierstore never ships as an archive.** Its first deploy under hostkeeper is its `apt` entry, on hosts that announce
`apt` (from stage 6), and its release lists `apt` alone. A host not yet set up shows `no_build_for_host` for it and
keeps running tierstore as it does today, outside hostkeeper. So tierstore's move waits for A7 and A17, not for stage 9.
Its hand-over (host-updates.md section 4.1) starts the new version in its other slot from the new files while the old
process runs on from its own, so it needs no old file at its path and fits `apt` (section 5); a service whose hand-over
does is not one we run.

**The move of one service on one host** (A18, A19):

- **The pick.** A host that runs the service from `hostkeeper-archive` (its daemon names no installer for it, or names
  `hostkeeper-archive`), and whose daemon lists the installer of a native entry of its platform's list, is picked the
  first such native entry in the list's order. This is the one exception to packages.md section 3.3's first rule ("a
  host takes the entry of the installer it runs"). Since A25 no host is picked an archive entry: a host that lists no
  native installer of the list is picked nothing (`installer_dropped`), and a daemon before `target-v1` is picked
  nothing too (`no_build_for_host`). The pick is made
  only for a daemon that still lists `hostkeeper-archive` (A19 to A24): a daemon from A25 lists no archive installer,
  cannot move a service off archives and would refuse the order (`release_unreadable`), so a service it still runs
  from archives is picked nothing; it is installed afresh. A Mac daemon of v0.1.221 announces `hostkeeper-archive`
  alone, no `macos-pkg`, so such a Mac is not moved by the pick: it is set up again from the current `.pkg`.
- **The daemon.** The one installer change it accepts is from `hostkeeper-archive` to a native installer. Back, or
  between native installers, is `installer_changed`, as today. The move is an update: `stage` the native version, the
  hook's `prepare` from its tree, then `activate`, which first takes away the archive version's placed units and files
  (listed in `placed.json`'s `paths`; a placed unit in `/etc/systemd/system/` would hide the package's unit of the same
  name, and once `current` names the native version its link dangles and systemd finds no unit at all) and reloads
  systemd, then installs the package; then `cutover`, `verify` and `cleanup`. The archive version stays
  on the host as `previous` until the next update's `retire`.
- **What `activate` takes away, and its check.** Each path `paths` lists for the service is looked at without following
  a link. A `unit` path is removed when it holds a regular file or a link, wherever the link points, dangling or not. A
  `wants_link` or `file` path is removed only when it holds a link to the recorded `link_target` or into the packages
  directory; anything else there (the `.deb`'s own `systemctl enable` link, a conffile, an operator's file) is left.
  After the install, each removed or already missing unit the package also installs must be what systemd loads:
  `systemctl show` gives `LoadState=loaded` and a `FragmentPath` in `/usr/lib/systemd/system/` or
  `/lib/systemd/system/`. Otherwise `activate` is `Failed`, class environment, `unit_not_loaded` (packages-repositories.md
  section 4.5), naming what systemd loads instead. Only after the check are the entries dropped from `paths`, so a
  deferred or failed `activate` takes them away and checks again on its next try. The package's `run` units are then
  enabled by the package's own `WantedBy=` links, as for any native install.
- **The repair at the start.** Releases 0.1.242 to 0.1.245 moved hostkeeper without taking its unit link away. At
  every start, after the `activate` of its own package and before the boot pass starts any unit, the daemon removes
  each link directly in the unit directory that points into the package directory of a service `placed.json` records
  with a native installer and whose target is gone, reloads systemd and logs one line naming them. A link that points
  anywhere else, or whose target is there, is left as it is.
- **The daemon's own service is never absent.** A daemon that observes its own service absent (systemd finds no
  unit, as a hidden unit leaves it) while `current` names its installed version reports it unhealthy, detail
  `own_unit_not_loaded`, with its liveness running: it is that process. Read as absent, the coordinator would take
  `hostkeeper` for not installed and order the `install` of the version that runs, which the daemon refuses
  `already_installed`.
- **The move's rollback**, automatic or a `ForceRollback`, before or after the move settled: `activate` the archive
  version again. It purges the native package (for a service; for `hostkeeper`, the package stays at the version apt
  installed, since purging it would remove the unit and the binary the host starts), places the archive's paths
  again, and records `hostkeeper-archive`. The daemon takes it from its sealed copy and fetches nothing. Once the
  next update has retired the archive version, the move cannot be undone. A daemon from A25 runs no such rollback:
  it has no archive installer, and the archive's paths its `activate` took away stay away. Since A25 the coordinator
  never orders it:
  no pick returns an archive entry, so a moved host going back to a version whose list has no native entry it lists
  is picked nothing (`installer_dropped`), and one going back to a version with such an entry is ordered that entry,
  which a daemon refuses `rollback_below_installer` below its floor (*A rollback of the daemon below the change*,
  below). The automatic rollback of a daemon's own failed move needs no order: before the confirm the old binary goes
  on from archives.
- **hostkeeper's move** is 10.4's self-update with the move's `activate`. After `N` confirms, it installs its `.deb`
  (an upgrade of the bootstrap package dpkg still lists at the host's first version), having first taken away the
  archive's package unit from `/etc/systemd/system/` and reloaded systemd (the rules above; an `activate` that fails or
  defers puts the links it removed back, so the old binary's unit stays), enables the `.deb`'s
  unit and checks that systemd loads it from the `.deb`; a check that fails ends the update `Failed`,
  `unit_not_loaded`, and the binary keeps running. The running daemon is not
  restarted; its next start runs `/usr/bin/hostkeeper` (`N`), which execs `current` (`N`). A move that fails before
  the confirm is a failed self-update: the old binary goes on from archives, unchanged.
- **A rollback of the daemon below the change** is refused before anything switches: to a release before A7 on a host
  that holds an `apt` version, and to one before A19 on a host where `hostkeeper` itself moved, both
  `rollback_below_installer` (packages.md section 9.1; A19 adds its row to the compiled table). A hand-over that fails
  runs the old binary, which is the one that ran the move, so it reads everything on the host.
- **Old daemons.** A daemon before `target-v1` was ordered the archive entry through the channel until it updated;
  since A25 it is ordered nothing (`no_build_for_host`). Stage 9's second count waits for it.

### 10.7 What is deleted at the end (A25, A28)

- **Crates.** `hostkeeper-unpack` (its `MacVerify` moves to `hostkeeper-install`, for `macos-pkg`'s `stage`).
  `hostkeeper-package` shrinks to what is still used: its `net`, `ports`, `bundle`, `der` and `gh` modules, which
  `pxe` uses to check what it seeds, and its fetch by digest (`stores.rs`, `entry.rs`, `stage.rs`), which
  `macos-pkg` uses, without the proof; `index.rs`, `fetch.rs` and `prove.rs` go, and its `Platform` copy gives way to
  `hostkeeper-config`'s `platform.rs`. Every release index parser goes: `hostkeeper-config`'s `index.rs`,
  `hostkeeper-package`'s and xtask's writer (`release/index.rs`), after their users move (the coordinator's
  `releases.rs`, xtask's `release/targets.rs`). `hostkeeper-config`'s `manifest.rs` (the `manifest.toml` loader) and
  `channel_trust.rs` go; its `daemon.rs` keeps `release_channel` and `[trusted_signers]` (10.3).
  `hostkeeper-placed`'s archive placement (`placer.rs`, `lint.rs`, the relink) goes; its record of enablement links
  and `installed` stays. A25 carries the supersession check of rule B22 for each crate it deletes or shrinks.
- **Daemon and coordinator code.** The `hostkeeper-archive` installer, the channel fetch of `real_packages.rs`, the
  switch and relink of `place.rs`, the attestation proof and the trusted root's report (10.3). At its start a daemon
  from A25 deletes the archive version directory of a service it runs natively (the move's `previous`), and nothing
  else. The coordinator's `channel.rs`, `channel_https.rs`, `release_index.rs`, the `--release-channel` flag, the
  archive rules of `picks.rs` but the move's pick, kept until stage 9's counts are zero (10.6), and the orders by index
  for old daemons; the JSON route stays frozen and carries no order.
  A stored release with archive entries or an index still loads, its archive entries never picked.
  `hostkeeper-release`'s installer set loses `hostkeeper-archive`, `tarball` and `oci-image` (10.1).
- **Proto: nothing removed.** `package_digest`, `release_index`, `release_index_digest`, `index_digest`,
  `GATE_REASON_NO_PACKAGE_FOR_PLATFORM`, `Place` and `Container` stay. A set with `package_digest` or `release_index`
  is still accepted and orders nothing, so the hosts show `no_build_for_host` and `Converge` says not converged: an old
  CI client's call fails loudly in its wait. That, the bootstrap floor and the withdrawn installer names are the
  waivers of rule B8 this ruling makes (10.9).
- **xtask.** The `release package` verb with its archive builders (`package.rs`, `package/hello.rs`,
  `package/mdm.rs`), while `package/linux_check`, `package/nfpm_stage` and `package/elf` stay for `check-linux-pkg` and
  `nfpm-stage`; `release index`, `channel-stage`, `channel-sync` and its ports; the archive entries of `release
  targets`; and the archive and index asset names of the release contract and of `release check`.
- **Docs.** `docs/package-format.md`, `docs/deploy/release-channel.md` and `docs/deploy/channel-sync/`; the archive
  and channel parts of `docs/deploy/ci-client.md`, `service-caller.md`, `github-actions.md` and
  `verify-a-release.md`, `docs/hello.md`, `docs/macos.md`, `docs/operations/mdm-package.md` (its paths under
  `packages/mdm/current/` move to the `.deb`'s, A20) and `docs/operations/self-update-after-bootstrap.md`; the channel
  and attestation statements of network-install.md and hostkeeper-mdm.md; hostkeeper-design.md sections 4.7 and 5.5
  and two-programs.md sections 4.1, 4.4 and 4.6 become pointers to this file.
- **Workflows.** `artifacts.yml`'s `release package` steps (hostkeeper, `hello`, `hello` fail-ready, `mdm`), its
  `release index` step and their bundles; `release.yml`'s channel wait (A24, 10.5); `set-desired.yml`'s
  `package_digest`, `release_index` and `release_index_digest` inputs, in a new revision of the client (a caller pinned
  to an older one keeps them); `hello-desired.yml`'s archive downloads. `trusted-root.yml` stays (10.3).
- **Tests.** Those of the deleted code: `hostkeeper-unpack`'s; `hostkeeper-package`'s fetch, index and fixture tests;
  the daemon's `real_packages.rs`, `index_digest.rs`, `install.rs`, `placed_update.rs`, `trusted_root.rs`,
  `trusted_root_beat.rs` and `support_archive/`; the coordinator's `release_channel.rs` and `channel_set_tests.rs`;
  xtask's `channel_sync.rs`, `package_launch.rs` and the index tests; the layering rows of the deleted crates. The
  device tests that run archives today are not deleted, and keep every case (rule T7): `tierstore_shaped.rs`,
  `hello_rig.rs` and the self-update tests are re-pointed at `.deb` and `.pkg` fixtures by A19 to A21, the rollout
  tests at `hello`'s fail-ready `.deb` (A20). The one exception is `openrc_device.rs`'s two self-update cases: A25
  deletes them, on purpose, together with the archive path they update through, because that path is no longer a
  supported way to update an OpenRC host. No host we run is Alpine and no `apk` backend is planned (the 2026-11-08
  ruling), so an OpenRC host updates hostkeeper by reinstall. The `openrc-device` check stays required for what an
  OpenRC host still does (the daemon's start, stop, restart and status under OpenRC), and A25 does not drop it.

### 10.8 The build items, re-scoped

| # | Item, one pull request | After | In parallel with |
|---|---|---|---|
| A6 | The installer trait, the version directory (`target.json`, `tree/`), the walk, built-in steps, `installed` and its tombstone, `ServiceBeat.installer`, `installer_changed` with the move's exception (10.6). `tarball`, `place`, the gzip and xz decoders and the free layout are taken out | A4 | A18, A20 |
| A7 | The repository installer and `apt` (section 8), plus the manifest's hook program checked at `stage` and the `policy-rc.d` guard around dpkg (10.2) | A6, A16 | A18, A20 |
| A9 | `macos-pkg` (section 4.7) without the attestation check, plus the manifest's hook program checked at `stage` | A6, A7, M11 | A17's Linux half, A18 to A24 on Linux |
| A17 | Host setup places the repository entries and keys, and on a Mac the stores and signers (section 8) | A7, A9 | A19 |
| A18 | Coordinator and `hostkeeper-release`: the move's pick, the rollback across the move, `hostkeeper`'s list rule (10.4), an absolute `hook.command` and `boot` with a command accepted for native entries, no attestation on a `macos-pkg` entry, each host's services and installers in `Hosts.List` | A16 | A6, A7, A20 |
| A19 | Daemon: `hostkeeper`'s self-update through a native installer (10.4), the bootstrap install adopted and held, the move and its rollback (10.6), the `.pkg`'s postinstall that bootstraps only a job not loaded, the `rollback_below_installer` row | A7, A18 (A9 for the Mac half) | A20, A17 |
| A20 | Packaging: `hello` and its fail-ready build as a `.deb` and a `.pkg`, `mdm` as a `.deb` (its paths and units moved, docs/operations/mdm-package.md), each with its hook command naming its program | none | A6 to A19 |
| A21 | `hello`'s (stage 7) and then `mdm`'s (stage 8) release: the packages to the repository's testing suite and the testing store through the shared release machinery; `release targets` lists the native entry before the archive one; `hello-desired.yml` the same | A18 released, A20, the project's repository | A19 |
| A22 | The runbook of the move: per host the repository entries, the restart and the check that `apt` is announced; the stages' conditions and stage 9's two queries | A17, A18 | A19 to A21 |
| A23 | hostkeeper's own release (stage 8): its `.deb` and `.pkg` through the release machinery, the native entry before the archive one | A19 released, A21 | none |
| A24 | Stage 9: every release with native entries alone; `release.yml` without the channel wait and the index (10.5); X1's pin moved to a release from A19 on | Stage 9's counts zero; A9 built, or else `macos-arm64` left out of every list while no Mac is enrolled (its hosts would show `no_target`) | none |
| A25 | Deletion in the daemon, the coordinator and the crates (10.7), with `openrc_device.rs`'s two self-update cases: the archive path they update through is removed as a supported path, an OpenRC host updating by reinstall; the required `openrc-device` check stays | A24 converged | A28 |
| A26 | Withdrawn: the backends are `apt` and `macos-pkg`, with `dnf` later, and no `apk` or `pacman` (the 2026-11-08 ruling). Was: the design of the `apk` backend for Alpine | | |
| A27 | Withdrawn by the same ruling. Was: the `apk` backend, the Alpine package published to an apk repository, and the OpenRC device tests on it | | |
| A28 | Deletion in xtask, the workflows and the docs (10.7) | A24 converged | A25 |

Withdrawn: A10 (`oci-image`), A11 and A12 (replaced by stages 9 and 10), A26 and A27 (`apk`), as A13 and A14 were.
A5 is built; A21 and A23 change what its steps send. A8 (`dnf`) stays later. two-programs.md's S3 is independent of
these items: whichever of S3 and A19 lands second carries the other's change to the self-update code.

### 10.9 Decisions

| Question | Decision | Why |
|---|---|---|
| Installers in the end state | `apt` and `macos-pkg`; `dnf` when an RPM host is run; no `apk` or `pacman` (a later design may add `apk`) | Those are the hosts we run; a backend for a host we do not run is a speculative port (rule B20) |
| `tarball` | Withdrawn, never built | Every host we run has a native installer |
| `oci-image` (A10) | Withdrawn | No service we run ships an image to a host; the coordinator's image is not a hostkeeper service |
| What replaces `manifest.toml` | The package's control fields for its identity, the entry's manifest for the rest; nothing hostkeeper-specific in the package at all | The manifest is built, checked twice and audited; a file in the package would be a second place and a hostkeeper format again |
| The hook | The manifest's `hook.command`: an absolute path of a file the package installs, and leading arguments; run from its sealed copy in the version's tree with today's contract; empty means the built-in steps | One convention for a service to follow, the hook contract; the program is still a file of the signed, pinned bytes, and the manifest is checked twice and audited |
| Maintainer scripts and paths | Allowed, with any paths; on `apt` a `policy-rc.d` that exits 101 is written around every dpkg run that can run a script; `package_scripts` is no longer produced | Hostkeeper installs any package; what it holds is integrity (pin, signature, hold, `package_not_ours`), and the hand-over stays hostkeeper's because no script starts a unit through `invoke-rc.d` or `deb-systemd-invoke` meanwhile |
| Units a service's package installs | Any; hostkeeper never refuses a `run` unit, writes the `[Install]` links of one whose file is in the tree, and starts at `cutover` and at every daemon start each `run` unit with no such link (at a daemon start, only of a service whose hook names no `boot` step) | A unit with no `[Install]` is a valid way to ship a unit hostkeeper alone starts |
| The attestation | Leaves the host; the publish job that alone holds the signing keys checks it before it signs; a `macos-pkg` entry carries none | The key and the pin bind the bytes on every platform; one trust model; the loss is stated in 10.3 |
| `release_channel` and `[trusted_signers]` | Accepted by the loader (`release_channel` also when absent); the daemon stops reading them | An older binary requires them after a fallback, `pxe` reads the signers, and `hostkeeper.toml` is never rewritten |
| `hostkeeper-package` | Shrunk, not deleted: pxe's attestation check and `macos-pkg`'s fetch by digest stay | Both still have users; moving them would only rename them |
| hostkeeper's own release | One native entry per platform, through the same installers | One way to install anything |
| When hostkeeper's package is installed | After the new binary confirms, by that binary; a failure there leaves it running and reports drift | The unit starts `/usr/bin/hostkeeper`; it must always be a binary that started |
| The unit | The `.deb`'s, starting `/usr/bin/hostkeeper` | The packaged binary is now the last confirmed one; one unit instead of two |
| The bootstrap install | Adopted and held at start when no archive version of `hostkeeper` is on the host | It is hostkeeper's own install, not drift, and nothing else may replace it |
| How a host moves | The pick prefers a native entry over the archive one it runs; the daemon accepts that one installer change | No uninstall: `hostkeeper` cannot uninstall itself, and a service keeps running |
| What orders the moves | A service's release gains its native entry at its stage; host setup decides which hosts can move | Neither host setup nor an automatic release moves a service early; `hello` is the canary |
| The move's rollback | To the archive version kept as `previous`, from its sealed copy, until the next update retires it | Rollback below the change works with the channel and the network down |
| Rollback of the daemon below the change | `rollback_below_installer` | The daemon knows what its disk holds |
| Stage 9's condition | Two counts over every registered host, from a new field of `Hosts.List` | `Converge` counts one service and ignores unpicked hosts; a stranded host must be named |
| The channel's end | After A24's release, the first with no archive entry, has converged on every host | It serves archives only; before that, some order may still name one |
| tierstore | Never an archive; its first deploy under hostkeeper is `apt` | An archive would be built only to be deleted, and its hand-over fits `apt` |
| Rule B8 | Three waivers, made by the ruling that ends the format: the bootstrap floor rises to A19's release; a set with `package_digest` or `release_index` orders nothing; `hostkeeper-archive`, `tarball` and `oci-image` leave the installer set. No proto field is removed or renumbered | The format cannot end otherwise. The B8 tests in both directions: X1 runs the previous release on a host holding native versions and the move's records (A19, A24), and a daemon from A25 starts on a host holding an archive `previous` (A25) |
| A host that cannot move | Named by stage 9's counts; brought up, or removed and installed afresh | No host is left on a daemon nothing can update |

### 10.10 hello's failing build in a suite of its own

A24 set every release with native entries alone, and so suspended hello's failing-build proof (docs/hello.md section 4):
the failing build's `.deb` was built (A20) but not published, because the shared repository's suites list `X.Y.Z`
alone. That proof is the farm's live evidence that a failing update halts, rolls back to the previous version, and
holds no other service's rollout. This item publishes the build where a native installer can take it, without letting
it near a release:

- **Version.** The failing build's service version stays `X.Y.Z-fail-ready`: the set names it, the build's `/version`
  answers it and its hook compares the two. Its `.deb`'s Debian version is `X.Y.Z~fail.ready`. A `~` sorts before
  everything, the end of the version included, so dpkg and apt order it below the release `X.Y.Z` it was built from.
  `X.Y.Z-fail-ready` would read as Debian revision `ready` of an upstream `X.Y.Z-fail`, ordered above the release. A
  service version allows no `~`, so the two cannot be taken for each other. The release asset keeps the name
  `hello_X.Y.Z-fail-ready_<arch>.deb`: a release host may rename an asset whose name has a `~`. It is attested like
  every native package. The failing build's `.pkg` is not released, so no Mac is ordered it (a release's macOS list
  is the release's own signed `.pkg`).
- **Suite.** `testing-fail` is a suite of the same repository with the same archive key and the same pool. It lists
  hello's failing build alone, at `X.Y.Z~fail.ready`, under the pool name `hello_X.Y.Z~fail.ready_<arch>.deb` its
  control gives. `testing` and `stable` still list `X.Y.Z` alone, and each suite refuses the other's form. It is never
  promoted. `release.yml` writes it in one attempt of three jobs, `testing-fail-apt-read`, `-index` and `-write`, which
  no promotion waits for: its publish holds no release. Only this product's releases write the suite, so a lost race
  means two runs published at once; the write fails instead of retrying, and the next release publishes again.
- **Entry.** `cargo xtask release targets --service hello --fail-ready`, and nothing without that flag, writes per
  Linux platform one `apt` entry of repository `komira-testing-fail` at package version `X.Y.Z~fail.ready`, pinned by
  that `.deb`'s SHA-256, with the failing build's archive manifest. `hello-desired.yml`'s `variant` input
  (`hello` or `fail-ready`) chooses it. The entry is additive in value only: no field of `Target` is added or changed
  (rule B8).
- **Host.** A host that runs the proof carries the repository entry `komira-testing-fail.sources` (`Suites:
  testing-fail`, the same keyring as `komira-testing`), placed and checked by host setup like the others. The daemon
  reads it at its start. A host without it fails the order at stage with the class `environment` and the reason
  `repository_unknown` (packages-repositories.md section 3.1), which is not the release failure the proof waits for.
- **Rollback.** Unchanged. The host rolls back to the kept previous version from its sealed copy, with no fetch,
  whatever repository entry that version came from.

| Question | Decision | Why |
|---|---|---|
| The failing build's Debian version | `X.Y.Z~fail.ready` | Valid, never ordered above or equal to a release, and unlike any service version |
| Where it is published | A suite of its own, `testing-fail`, hello's failing build alone | `testing` and `stable` keep their one version form; no host takes it without an entry naming the suite |
| Whether its publish gates promotion | No | The failing build is never promoted, and a proof build must not hold a release |
| How it is chosen | Only by `--fail-ready`, from the `fail-ready` variant | A normal set can never name it |
