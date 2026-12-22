# Enrolling a node

How one server becomes a host the coordinator manages: the operator enters its record in the host
inventory, and the node boots, asks for a certificate and is enrolled. Entering the record is the
approval: there is no approve step for a server that matches its record
([The record is the approval](#the-record-is-the-approval)). A request that does not match (the Enrollment page says "Not in inventory."), or
that needs a second look, waits for an operator to [approve](#approve) it by hand; the
coordinator then writes the host's record from what it claimed, unless the records refuse it
([A host approved without a record](#a-host-approved-without-a-record)), and the Inventory page
lists every enrolled host, with its record or without one. The
coordinator's side (its flags, its CA, its state files) is
[enrollment-coordinator.md](../enrollment-coordinator.md); every command, flag and exit code of
`hk` is [operator-cli.md](../operator-cli.md).

`hk` is the operator's command line. It is one program, in the release asset
`hk-<version>-<platform>.tar.gz` (`linux-x86_64`, `linux-arm64` or `macos-arm64`), verified and
unpacked as [verify-a-release.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/deploy/verify-a-release.md) says; it needs nothing else
installed. Only its owner may read its `--token-file` (mode 0600): `hk` refuses a file its
group or others may read.

Every `hk enrollment` call takes the operator token only: a CI token is refused with
`forbidden`, no token with `unauthorized`, and a refused call changes nothing. An approval and
every change to a record is an entry of the audit log, under the name of the token that made it.
The commands below reach the coordinator's private listener (`--private-listen`):
`https://<private-listener>` is its address, `<ca.pem>` the CA its certificate chains to, and
`<token-file>` a file holding an operator token. A refusal prints `refused: <token>` on stderr;
the tokens are in [Refusals of the operator calls](#refusals-of-the-operator-calls).

## Record the server

Before the server first boots, add a record of it: the host id it will have, its host group
([hostgroups.md](hostgroups.md)), the MACs of its data interfaces, the MAC of its BMC, its serial and a note. A record needs at least one
data MAC, or a serial; it holds at most 16 data MACs, and none of them may be the BMC MAC. MACs
are written as six pairs of hex digits separated all by `:` or all by `-`, or as twelve hex
digits, in either case, and are kept as lower-case `aa:bb:cc:dd:ee:ff`.

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    enrollment add-record --host-id web-17 --host-group web \
    --data-macs 00:00:5e:00:53:01 --data-macs 00:00:5e:00:53:02 \
    --bmc-mac 00:00:5e:00:53:a1 --serial SN-0042 --notes "rack 4, unit 17"
```

`--platform linux_x86_64` or `--platform linux_arm64` names the platform the server is installed as
by network boot ([network-install.md](network-install.md)); `pxe` in router mode needs it, and
in proxy mode refuses a record whose platform disagrees with the firmware's architecture. It is
optional and for a Linux server only: `darwin_arm64` is refused `invalid_request`, and a Mac's record
has none. `list-records` shows it; the Inventory page does not (see below).

The answer is the record as kept, with `added_by` (the token's name; `coordinator` for a record
the coordinator wrote for a host approved without one, below). A second record of the same
host id is refused `record_exists`; a record with a MAC or a serial that another record holds is
refused `record_conflict`. To change a record's data MACs, BMC MAC or notes, call `update-record`: it sets
those three and changes nothing else of the record (its host group, serial, platform, window and use stay), checks
them as `add-record` does, and refuses `no_record` for a host id with no record and `record_conflict` for a MAC
another record holds; its audit entry is `record_update`. To change anything else, remove the record and add it again. Notes
are at most 256 bytes and may hold line breaks (no other control character). Removing a record does
not touch a host already enrolled under it: the host keeps its certificate.

A record that names a host group is the approval of the server's enrollment, for a limited time
and once: [The record is the approval](#the-record-is-the-approval) says how, and the host is put
in that group, which decides what it runs. Give the record a host group unless you want to approve
its server by hand. The group must be one the coordinator holds (`unknown_host_group`).
`--role` is read as the group's name when `--host-group` is left out, as older scripts name it; a
`--role` beside `--host-group` must be the same name (`invalid_role`). The record keeps the
group's name as its `role` too, and `list-records` shows it as both `role` and `hostGroup`.

A coordinator that holds no host group yet refuses every `--host-group`
(`unknown_host_group`), and a host it enrolls is unassigned and is ordered nothing: put a group first (`hk host-groups put`,
[hostgroups.md](hostgroups.md)), or move a fleet placed by roles to groups through the operator
API ([hostgroups.md](hostgroups.md#moving-a-fleet-from-roles-to-host-groups)); `add-record` and
`approve` name the group of each record and approval.

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    enrollment list-records --limit 50
```

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    enrollment remove-record --host-id web-17 --reason "wrong BMC MAC"
```

`list-records` lists the records by host id, at most 256 a page; when `next_page_token` is set,
pass it as `--page-token` for the next page. Each record says `enrolled: true` when a host is
enrolled against it (the claims of the request the host's key was approved from match this record
and no other, and the host is not denied); `--enrolled true` lists only those records, and
`--enrolled false` only the others, which is the list of servers still to come online. Each
record also says `enrolledHostId`, the host id of the host enrolled against it (the first by host id if several
match; empty when none is; the Inventory page shows it beside the server's name), and `hostHeld`: what the enrollment store holds for the record's host id, read from
the store, so the same after a coordinator restart and whether or not the host has sent a
heartbeat: `HOST_HELD_NONE` (no host by that id), `HOST_HELD_APPROVED` (approved and not denied),
`HOST_HELD_DENIED` (retired with `hosts retire`, an update still in flight) or
`HOST_HELD_RETIRED` (retired, final). A coordinator without enrollment answers
`HOST_HELD_UNSPECIFIED`. `pxe` offers a network install only for a record whose
`hostHeld` is `HOST_HELD_NONE` ([network install](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/network-install.md), section 3), so a
retired host's record keeps its machine from being reinstalled by accident. There is no call that
reads one record by host id: list the records and find it. The coordinator keeps at most 10000 records (`capacity` past them).

The console's Inventory page is one table with five fields per server: Server name, BMC MAC, Data MAC,
Notes and Memory. It lists the records, adds a server in its last row, edits a row's MACs and notes (`update-record`) and
removes a row (`remove-record`, after a confirmation). Memory is the memory installed in the server and how many
modules hold it (`256 GiB in 16 modules`), which the host's hardware is judged against
([host-health-alerts.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/host-health-alerts.md) section 4.3): an edited row has a field for the size
(`256 GiB`, `1536 MiB`, `1 TiB`; a number alone is GiB, in whole bytes) and one for the count of modules; both are
sent with the edit (`update-record`'s `installed_memory_bytes` and `memory_modules`) only when they change, both or
neither, and emptying both clears the record's memory. A server added in the last row has no memory: set it with
Edit. Beside a server's name it says `enrolled` when a host
is enrolled against the record, `recorded at enrollment` for a record the coordinator wrote, and `no data MAC` for a record that holds none (a Mac's record written from its claims holds only its serial: add the
Mac's data MAC with Edit). On its first page it also lists every enrolled host no record matches, one row
each, `enrolled, no record`, with nothing to edit: a host whose claims gave no record (below), or one
that matches several. The page reads the hosts with `hosts list`; when that is refused it says so
above the table, and those hosts are not shown. A MAC is typed in any common spelling (`aa:bb:..`,
`AA-BB-..`, `aabb.ccdd.eeff`, twelve digits) and sent in the one spelling, and a field that is wrong is marked
under itself. A host group, role, serial, platform and window are not shown there and an edit never changes them; set them
with `hk enrollment add-record`. A server added on the page names no host group, so it approves no request by itself: its
name and MACs match a pending request on the Enrollment page, which an operator approves there.

### A host approved without a record

When an operator approves a request that no record matches (a Mac that came through the bootstrap
package and whose serial no record holds, or a server approved before its record was entered),
the coordinator writes the host's record itself, right after the approval, from what the host
claimed when it enrolled: its host id, a Mac's serial, the data MACs among its claimed addresses
that are universally administered (a bridge's or a virtual machine's made-up MAC is left out), at
most 16, and its BMC MAC. The record is added by `coordinator` (`added_by`, a name no token may
take) with the notes `Recorded at enrollment from the host's claims.` (for a Mac, `...: a Mac (darwin-arm64).`), and is audited `record_add` by `coordinator`, its reason starting `at enrollment, from the host's claims`. It names no host group and has no window, so it approves
nothing: a second key that claims the same serial or MAC waits for an operator, as one that
matches a closed record does. Its platform is left unstated (a record states one only for a
Linux server's network install). Edit it as any record (`update-record`), to add a Mac's data MAC
or a server's BMC MAC.

No record is written when a record already matches the host (one, or several), when a record
holds its host id, one of its MACs or its serial (the approval stands; fix the records and add
the host's own), when the inventory holds 10000 records, when the host claimed neither a Mac
serial nor such a MAC, or when a Mac's claimed serial is not one a record may hold (1 to 64 of
letters, digits, `.`, `_` and `-`). The Inventory page lists each such host as `enrolled, no record`, and a host the layout places as itself keeps that place.

Each start of the coordinator does the same for every enrolled host no record matches, so a host
approved before the coordinator wrote records at an approval is recorded at the next start, its
audit reason starting `at the coordinator's start, for a host enrolled without one`. A host that
has its record writes nothing at a start, so a start writes each record once, also on several
coordinators over one database. A record removed for a host that is still enrolled is written
again at the next start: retire the host (`hosts retire`) to take it out of the inventory.

A host the lab layout places as itself (`host:<id>`, the place of a host with no record) has that
place moved to the record of its host id (`inventory:<id>`) once one is written, on the same sled
and slot, audited `layout_place` by `coordinator`: the lab view shows a host whose host id a record
holds at the record's place. A host left without a record keeps its place.

## The record is the approval

The flow for each server, from the operator's side:

1. Note the server's data MAC and its BMC MAC, from the chassis label or the BMC.
2. Name the host (its host id) and its host group.
3. Enter the record:

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    enrollment add-record --host-id web-17 --host-group web \
    --data-macs 00:00:5e:00:53:01 --bmc-mac 00:00:5e:00:53:a1 \
    --approve-for-secs 43200 --notes "rack 4, unit 17"
```

4. Boot the server. It gets the network install ([network-install.md](network-install.md)), posts
   its request, and is enrolled with no approve step: the coordinator approves the request itself,
   as the record's host id, in the record's host group, and the daemon takes its certificate at
   its next poll. A
   server that booted before its record was entered is approved when the record is entered.

A MAC is not secret: it is on the label, and every frame the server sends carries it. What keeps
the wrong machine out is the record, its one use and its window, and nothing else: a request is
approved by a record only while the record is open, once, and only when the request matches that
one record exactly. After enrollment the host does not rely on its MAC at all: it proves itself by
its key, which the approval bound to the host id.

**The window.** A record that names a host group opens its window when it is added, and the coordinator
approves a matching request only while the window is open. The window is 24 hours unless you give
another: `--approve-for-secs` is its length from now, `--approve-until-unix` its end as a unix
time; give at most one. No window is longer than 7 days. The defaults are the coordinator's
flags `--record-approve-for` (24h) and `--record-approve-max` (7d), each written as digits and one
of `s`, `m`, `h`, `d`; the coordinator refuses to start with a default longer than the maximum.
They need no `--enrollment-dir`. A window longer than the maximum, an end that is not in the
future, both fields at once, or a window on a record that names no host group is refused
`invalid_window`. A record with no host group has no window and approves nothing.

**One use.** A record approves one enrollment. When the coordinator approves a request by it, the
record is used: it records the request and the time, and approves no other request, whatever its
window. The use is audited `enrollment.auto_approved` by `inventory`, with the request id, the
record's host id and host group (`group web`; the entry's `hostGroup` names it too), the request's
claims and the reason `approved by its inventory record <host id>`; a manual approval is audited `enroll_approve` by the operator's token, as before.
A coordinator that stopped between the approval and its audit line writes the entry and marks
the record used at its next start.

**What is checked.** The coordinator approves a request by a record only when all of these hold:

- the request matches exactly one record and no other, by a data MAC of the record among the
  claimed addresses; when the record holds a BMC MAC, the request must claim that same BMC MAC
  (a request that claims none, or another, is not approved), and a Mac matches by its serial;
- the record is open (its window is not over) and unused, and names a host group the coordinator
  holds (a record added before the coordinator held groups names one by its role, which may be
  no group's: that request waits for an operator);
- the request is not a renewal and is not a `duplicate_claim`;
- no other pending request matches the same record (`contested_by`);
- no other key holds the record's host id.

**What stays manual.** A request that fails any of those waits for an operator, as before, and
`list` shows it: unmatched, ambiguous, outside the window, used, contested, a duplicate claim
(approve it with `--replace true`), a renewal, a record with no host group (or whose role names
no group the coordinator holds), and a BMC MAC the request
does not claim or claims differently from the record's. [Approve](#approve) is for these.
`list` shows the match's `record_state` (`RECORD_STATE_OPEN`, `RECORD_STATE_CLOSED` or
`RECORD_STATE_USED`) and `record_approve_until_unix`, so you can see why a matched request still
waits.

**Open a record again.** A record whose window ended, a record added before windows existed, or
one whose window you want to move is opened again from now with `open-record`, with the same two
window fields; the end of the window is audited `record_open` with the reason. A pending request
that matches it is approved then.

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    enrollment open-record --host-id web-17 --approve-for-secs 86400 \
    --reason "rack delayed to Thursday"
```

`open-record` changes only the window, never the MACs. A used record is refused `record_used`:
its one use is spent, so to enroll another machine under that record, remove the record and add it
again. This is deliberate: it is what keeps a second request from riding a record that already
enrolled its server.

**See the state.** `list-records` says for each record `state`: `RECORD_STATE_OPEN` (the
window is open and the record unused), `RECORD_STATE_CLOSED` (unused, with its window over or
none) or `RECORD_STATE_USED` (with `used_by_request_id` and `used_unix`), and `approve_until_unix`.
`pxe` serves a record's data MAC a network install only while its state is open, unless
`reinstall` of its settings names its host id ([network-install.md](network-install.md)): a server whose window
is over, or whose record is used, is not installed from the network.

## Bootstrap a Linux node

A new Linux machine can instead be installed from the farm LAN, Ubuntu, the deb and the config
together: [network-install.md](network-install.md). By hand, the deb and the rpm are
[packaging/linux](https://github.com/komira-ai/hostkeeper/blob/main/packaging/linux/README.md). Install one as root:

```text
dpkg -i hostkeeper_<version>_amd64.deb
rpm -i hostkeeper-<version>-1.x86_64.rpm
```

(`arm64` and `aarch64` on an Arm host). On a first install the package makes the daemon's
directories and enables `hostkeeper.service`. It does not start it, and it places no config.

Place the config:

1. Copy the template: `cp /usr/share/hostkeeper/hostkeeper.toml.template /etc/hostkeeper/hostkeeper.toml`.
2. Replace each quoted value that holds an `@@NAME@@` placeholder, the quotes and the hint
   included. `release_channel` is optional: its line may be deleted instead (a daemon no longer
   reads it); the other six are required:

   | key | placeholder | value |
   |---|---|---|
   | `coordinator` | `@@COORDINATOR@@` | the coordinator's heartbeat listener (`--heartbeat-listen`), as a quoted `https://` URL, with a port if it is not 443 |
   | `ca_sha256` | `@@CA_SHA256@@` | the SHA-256 of the coordinator's enrollment CA certificate, 64 hex digits, quoted |
   | `release_channel` | `@@RELEASE_CHANNEL@@` | optional: where an earlier daemon fetched packages from, a quoted `https://` URL, or the line left out |
   | `organisation` | `@@SIGNER_ORGANISATION@@` | the GitHub organisation whose releases the host installs, quoted |
   | `workflow` | `@@SIGNER_WORKFLOW@@` | the release workflow, as a quoted path in each repository |
   | `refs` | `@@SIGNER_REFS@@` | one or more quoted ref globs, in the list's brackets |
   | `hosted_runner` | `@@SIGNER_HOSTED_RUNNER@@` | `true` or `false`, without quotes |

   The coordinator logs `ca_sha256` at its start, on the line `the enrollment CA`. It is also
   the `sha256sum` of `<ca-key-file>.cert`, the coordinator's CA certificate, which is DER. It is
   not the hash of `--server-cert-file`.
   On a Linux server whose BMC carries its serial console, take the `#` off the template's
   `serial_console = "ttyS1"` line: the daemon then keeps the serial console baseline
   ([console.md](console.md#the-daemon-keeps-the-serial-baseline)).
   When the name in `coordinator` is a record of a public DNS zone for an address on the hosts'
   own network, take the `#` off the template's `coordinator_ip` line and write that address.
   The daemon dials the addresses the name looks up to first, then the last address that answered
   as the coordinator, which it keeps in its state directory (`coordinator-address.json`), and
   `coordinator_ip` last, on the URL's port, once those have failed: the name cannot be looked up
   (the site's uplink is down), or it looks up to an address that does not answer or does not
   present the coordinator's certificate. Enrollment (its CA probe, `Enroll`, `Poll` and `Renew`)
   and heartbeats dial so alike, and each address has its own share of the call's time bound, so
   one that never answers does not use up the others' time. Whatever address answers, the
   coordinator's certificate is checked against the name, and the probe checks its CA against
   `ca_sha256`. Without the key, a host that never reached the coordinator cannot enroll while its
   name does not lead there. A daemon of an earlier release refuses a config with the key: write
   it once the host runs a release that reads it.
3. Check that no placeholder is left outside the comments, which the loader never reads as values
   (the template's header comment names the `@@` marks):
   `grep -n '^[^#]*@@' /etc/hostkeeper/hostkeeper.toml` prints nothing.
4. Make it root's and closed to writes by others: `chown root:root /etc/hostkeeper/hostkeeper.toml`
   and `chmod 0600 /etc/hostkeeper/hostkeeper.toml`.

The repository entries need no step here: once enrolled, the host's daemon writes
`/etc/hostkeeper/repositories/` from the coordinator's registry at its first heartbeat, for the
repositories its services name ([packages-repositories.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/packages-repositories.md)
section 3.2, [repository-keys.md](repository-keys.md#put-the-repository-in-the-registry)), and
announces `apt` from the heartbeat after. Place them by hand only on a host that must install
from the project's package repository before it reaches the coordinator; the registry's set then
adopts the files when they are the same bytes, and replaces them otherwise. As root:

1. Make the directory: `install -d -o root -g root -m 0755 /etc/hostkeeper/repositories`.
2. Fetch the repository's keyring into it:

   ```sh no_run
   curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location \
     --output /etc/hostkeeper/repositories/komira.gpg \
     https://packages.komira.ai/apt/komira-archive-keyring.gpg
   ```

3. Write one entry per channel, `komira-testing.sources` and `komira-stable.sources`, each one
   stanza. The testing one:

   ```text
   Types: deb
   URIs: https://packages.komira.ai/apt
   Suites: testing
   Components: main
   Signed-By: /etc/hostkeeper/repositories/komira.gpg
   ```

   The stable one is the same with `Suites: stable`. The entry's name is the file's stem, the
   name a release's entry gives as its `repository`. A host that runs hello's failing-build
   proof ([hello.md](../hello.md), step 4) also gets `komira-testing-fail.sources`, the same with
   `Suites: testing-fail`: the suite that lists that build alone
   ([package-repositories.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/deploy/package-repositories.md)). These are the bytes the
   registry's repository `komira` is written as (with the suite `testing-fail` listed when the
   proof runs), so the first set the coordinator sends keeps them.
4. Make every file root's and closed to writes by others:
   `chown root:root /etc/hostkeeper/repositories/*` and
   `chmod 0644 /etc/hostkeeper/repositories/*`.
5. Start the daemon. Its start refuses a defective directory, naming the file (see the journal,
   or the log on a host without systemd): fix that file and start it again. To judge the files
   before they are in place on a network install, `pxe serve` checks its directory at its start
   ([network-install.md](network-install.md)).

The directory holds those files and nothing else. The daemon checks it at its start and does not
start on any defect: another file, a `.sources` whose name is not 1 to 32 bytes of `[a-z0-9-]`,
a stanza that is not exactly one `deb` stanza with one `https://` or `file:/` URI, one suite, a
component and `Signed-By` a keyring of the directory, a key that turns off apt's checks
(`Trusted`, `Allow-Insecure`, `Allow-Weak`, `Allow-Downgrade-To-Insecure`, `Check-Valid-Until: no`), a keyring over 1 MiB, empty, or not of its name's kind (armor is read only from a file
named `.asc`, so fetch the `.gpg` for a `.gpg` name), or a file not root's or writable by group or others. A host installed by network gets the
same files from the boot server's `repositories` setting ([network-install.md](network-install.md)).
Rotating the key is [repository-keys.md](repository-keys.md).

Start the unit by hand, since the package does not: `systemctl start hostkeeper.service`. The unit
is `Type=notify`, so the command returns once the daemon has finished its boot work. Its lines go
to the journal (`journalctl -u hostkeeper.service`), each beginning `hostkeeper daemon: `:

- `not enrolled; waiting for approval`: the request is posted and waits for an operator. The
  enrollment loop asks again every 5 seconds and writes a line only when it changes.
- `not enrolled: waiting for /etc/updater/pki/current`: the heartbeat loop has no certificate yet
  and sends nothing.
- `/etc/hostkeeper/hostkeeper.toml: the daemon config's <key> <why>`: the config does not load
  (exit 3); nothing on the host changed. The loader reports one key at a time. systemd keeps
  starting the daemon again, so once the file is fixed the next start loads it; nothing needs
  resetting.
- `/etc/hostkeeper/repositories: /etc/hostkeeper/repositories/<file>: <why>`: the repository
  entries break a rule of the list above (exit 3); fix or remove the file named, and the next start
  reads the directory again.
- `the coordinator presents a CA whose SHA-256 is <hex>, not the pinned ca_sha256; nothing was sent`: `ca_sha256` or `coordinator` is wrong.
- `the coordinator could not be reached: Enroll was answered with the status <code>: "<token>"`:
  the coordinator refused the request; the token is in
  [Refusals of the host's calls](#refusals-of-the-hosts-calls).

On the host, as root, the daemon's journal (`journalctl -u hostkeeper`; [docs/admin.md](../admin.md)) says what the enrollment loop waits for, and a Linux node's console
shows the key hash ([Check the key hash](#check-the-key-hash)).

## The pending request and its match

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    enrollment list --limit 50
```

`list` gives the pending requests, oldest first, at most 256 a page. Each has its `request_id`
and `key_sha256` (the same value: the SHA-256 of the request's public key), the host's `claims`
(machine id, DMI serial and product UUID, network addresses, BMC MAC; serial and platform UUID on
a Mac), `image`, `first_seen_unix`, `renewal_of` for a returning host, `duplicate_claim` and
`mac_nonce_presented`, and how it matches the inventory. `hk` prints the gateway's JSON body,
with the field names in lower camel case (`keySha256`) and a field at its default (`false`, an
empty string) left out.

The match is worked out when the request is listed and again when it is approved, from the
records as they are then. A record matches a Linux request when one of its data MACs is among the
claimed addresses, and the request claims no BMC MAC or the record's; a BMC MAC that differs from
the record's means no match. A record that holds only a serial never matches a Linux request.

- **`INVENTORY_MATCH_MATCHED`**: exactly one record matches; `record_host_id` and
  `record_host_group` are its host id and host group (`record_role` carries the same name, for
  older readers), and `record_serial` and `record_bmc_mac` its serial and BMC MAC
  (empty when it holds none), and `record_state` and `record_approve_until_unix` where its window
  stands. A matched request is approved by the coordinator itself when its record is open and
  the other conditions of [the record is the approval](#the-record-is-the-approval) hold; one
  still listed is waiting for an operator. Check the key hash, then approve as that record
  (below).
- **`INVENTORY_MATCH_UNMATCHED`**: no record matches. Either the server has no record (add one,
  and list again) or its record has the wrong MACs (remove it, add the right one, and list
  again). An approval of an unmatched request must name the host id.
- **`INVENTORY_MATCH_AMBIGUOUS`**: several records match; `candidate_host_ids` lists them all and
  none is chosen. Two records share this server's MACs between them: remove the wrong ones until
  one matches, or approve naming the host id.

Matched is not proof, and it is what an open record approves on. A request that claims a data MAC of a record, and does not contradict its
BMC MAC, matches it, and the machine wrote those claims itself: anyone who read the label or the
network can write the same. The claims that are hard to copy are the DMI serial, the BMC MAC and
the product UUID, which are not on the data network; compare them with the record's
(`record_serial`, `record_bmc_mac`; the record holds no product UUID). The web app's Enrollment
page puts each beside the record's value, says "not recorded" for a value the record does not
hold and "not claimed" for a claim the request leaves out, and warns when the record holds a BMC
MAC the request does not claim (it matched on a data MAC alone; such a request is not approved by
its record). Approve by hand only the key hash shown on the machine's own console. For a record
you leave open, the safeguards are its short window and its one use: enter the record shortly
before the server boots, and look at `list-records` afterwards, where the record should be
`RECORD_STATE_USED` by the request you expected.

`contested_by` is set on a request when another pending request matches a record it matches: it
lists those requests' ids, and each of them lists this one. A contested request cannot be
approved (`record_contested`), with or without `--replace`, until all but one are rejected. One
of them is likely not the machine on the label, for example a request posted with the recorded
MACs before the machine first booted. Compare each request's `key_sha256` with the key hash on
the machine's console (below), reject the requests that are not it, then approve the one that
is. A request that matches several records (`INVENTORY_MATCH_AMBIGUOUS`) contests the requests
of each. `contested_by` is empty in the `--unenrolled` list: an expired request contests nothing.

`duplicate_claim` is set on a request that another host's identity collides with: another request
has the same machine id, a MAC it claims belongs to a host already enrolled (only universally
administered unicast MACs count), a renewal claims another machine id than the host's, or the
same key came back with another machine id. The coordinator logs `duplicate enrollment claim` at
warn level with the request id, the machine id and which of these it was. A server rebuilt with
a new key, or a cloned disk, looks like this. Approving it needs `--replace true`. A request
that is not one of your servers is not approved: [reject it](#reject), which takes it out of the
queue and refuses its key; otherwise it keeps its place in the queue until it expires (below).

## The Mac path

A Mac's daemon claims its serial and platform UUID (from `ioreg`) and no Linux claim. A record
matches a Mac request when its serial equals the claimed serial, letters compared without case;
MACs are not compared. Record a Mac with `--serial` and no MAC:

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    enrollment add-record --host-id mac-03 --host-group build --serial C02XK1ABJG5J
```

With a host group, that record is also the approval of the Mac, as a Linux record is
([The record is the approval](#the-record-is-the-approval)): a Mac request whose claimed serial
equals the record's, with the record open and unused, is approved by the coordinator.

A Mac's request waits for an operator, or for the record above, as a Linux request does. There is no
approval by a nonce: the coordinator's MDM, which gave a Mac a one-time nonce and approved it by an
allowlist of serials, was removed (2026-11-14), and a Mac comes to the coordinator through the
bootstrap package of its device management (`docs/operations/mac-bootstrap.md`), which installs
the daemon and its config; the daemon then enrolls as any host does. The serial a Mac claims is its
own claim: check the key hash below before approving, or open a record for the serial with a short
window.

A daemon of an earlier release still reads a nonce from the managed preferences of the domain
`dev.hostkeeper.enrollment` and posts it with its request; the coordinator ignores it, so
`mac_nonce_presented` is false and the request waits. The audit lines of the earlier release
(`enroll_approve` and `enroll_replace` by `mdm-nonce`, `mdm_nonce_pushed` and `mdm_install_sent` by
`mdm-gate`) stay in the audit file.

## Check the key hash

Claims identify nothing: any machine can claim any MAC. Before approving, check that the request
is the key of the server in front of you.

On a Linux node, the login prompt of its console shows the hash. After each step of its
enrollment, whenever the text changes, the daemon writes the request's state, the coordinator it
posts to and the key hash to `/run/hostkeeper/enrollment.issue`, and asks the gettys to draw
their prompt again (`agetty --reload`); the deb, the rpm and the boot-image overlay link
`/etc/issue.d/hostkeeper.issue` to that file, and agetty shows it above the prompt:

```text
hostkeeper enrollment: pending approval; approve only the request whose key_sha256 is the key sha256 below
  coordinator: https://coordinator.example
  key sha256:  4f2a9c0e8b7d6a5f4e3d2c1b0a99887766554433221100ffeeddccbbaa998877
```

The first line says instead `nothing sent: the coordinator's CA is not the pinned ca_sha256`
when `ca_sha256` or `coordinator` is wrong, `error: <why>` when the coordinator cannot be reached
or another step failed (the daemon's log says the same), `denied: <reason>` for a denied request,
and `approved, enrolled as host:<id>` once the host holds its certificate. The local console
(tty1) shows it; a serial console shows it only when a getty runs on it. The text is made of
printable ASCII only: any other character, and a backslash, is written as `?`.

Without a console, on the node, as root:

```sh no_run
openssl pkey -inform DER -in /etc/updater/pki/pending/key -pubout -outform DER | sha256sum
```

The key is a P-256 key, PKCS#8 DER; the hash is that of its public key's DER
SubjectPublicKeyInfo, and must equal `key_sha256` of the request. Once the host is enrolled, the
same key is `/etc/updater/pki/current/key`. The coordinator's `hk enrollment list` shows it as `key_sha256` ([docs/admin.md](../admin.md)).

## Approve

A server that matches an open record needs no approval ([The record is the
approval](#the-record-is-the-approval)). Approve by hand a request that waits: one that matches
no record or several, is outside its record's window, matches a used record, is contested, a
duplicate claim or a renewal, or whose record names no host group. Approving by hand does not
mark a record used. Approving a request no record matches writes the host's record from its
claims ([A host approved without a record](#a-host-approved-without-a-record)). An approval names the request and its key hash, and may name the host's
group and a reason. The group, when named, must be one the coordinator holds
(`unknown_host_group`), and is not taken from the record: the record's group is shown, not
applied. `--role` is accepted as an alias of `--host-group` for older scripts and is read as the
group's name when `--host-group` is left out; with both, they must be the same name
(`invalid_role`). With neither, the host is enrolled in no group, **unassigned**: there is no built-in group
([hostgroups.md](hostgroups.md#there-is-no-built-in-group)), so it is ordered no package at all,
`hostkeeper` included, and keeps what it runs, until `hk host-groups move` puts it in a group, and again
whenever it is moved back to none ([hostgroups.md](hostgroups.md#moving-a-host)). A group named
`all` is a group like any other, and an approval that names one the coordinator does not hold is
`unknown_host_group`. The console's Enrollment page approves this way: a Host group dropdown of
the groups with a blank choice, Unassigned, and nothing else to fill in (no role, no services, no
reason). The API's reason is optional (1 to 256 bytes when given); the console sends none. An approval names no services
(`services_retired`): the host's group decides what it runs, and a host in a group is installed
its group's packages from its first heartbeat. The approval's audit entry names the approver and
the group (`group web`, and `hostGroup`; `no group` for a host approved in none) and the reason
when one was given. The certificate is not in the answer: the host takes it at its next poll,
within seconds.

A host approved with no group (or any host in no group) is shown by `hosts list` with no role and
no `hostGroup`. A coordinator that holds no host groups (a role-placed one, before groups) still
requires `--role`.

A request that matches one record, approved as that record's host id (no `--host-id`):

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    enrollment approve --request-id <request-id> --key-sha256 <key-sha256> \
    --host-group web --reason "racked in row 4, key checked on the console"
```

The same, with no group and no reason (the host is put in a group later):

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    enrollment approve --request-id <request-id> --key-sha256 <key-sha256>
```

A request that matches no record or several, or a renewal, approved under a host id the operator
names:

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    enrollment approve --request-id <request-id> --key-sha256 <key-sha256> \
    --host-id web-17 --host-group web --reason "no record yet, key checked on the console"
```

`--replace true` is needed, and only applies, when the approval takes something from another:

- the host id is held by another key (`host_id_taken` without it): a server rebuilt with a new
  key, or a host moved to new hardware. The host id moves to the new key; the old key's
  certificate is no longer admitted (its heartbeats are refused `forbidden`) and cannot renew;
- the request is `duplicate_claim` (`duplicate_claim` without it);
- the request matches one record and the approval names another host id (`record_mismatch`
  without it);
- the host id was denied (`denied` without it).

A `--replace` keeps the group of the host it replaces, and naming no group leaves it there:
naming another group is refused `host_group_differs`, and changes nothing. A host changes group only by `hk host-groups move`
([hostgroups.md](hostgroups.md#moving-a-host)). The group of a denied host ended with its
retirement, so an approval that takes a denied host id puts the new key's host in the group it
names; so does one that replaces a host approved before the coordinator held groups.

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    enrollment approve --request-id <request-id> --key-sha256 <key-sha256> \
    --host-id web-17 --host-group web --replace true \
    --reason "web-17 rebuilt on new disks, key checked on the console"
```

Without `--replace` none of these is changed. For a renewal, `--replace` lifts only
`duplicate_claim`: a renewal is approved under the host id it renews, and no other.

**Several coordinators.** Over the database store ([coordinator-state.md](coordinator-state.md#several-coordinators-on-one-database))
any coordinator may take the call, and the enrollment store keeps no copy that could be stale. An
approval, a rejection, a renewal, an expiry and the issue of a certificate are each one conditional
write in a transaction: it lands only when the request, host, deny and certificate rows its
decision read are still as they were read, and otherwise writes nothing and decides again on what
the other writer left (`store/postgres/records.rs`, `enroll/store.rs` of `hostkeeper-enrollment`).
So when two coordinators are asked to approve one request at once, one approves it and the other
answers `not_pending`; the host's polls on either return the one certificate recorded, so a round
of enrollment issues one certificate. A deny row is read fresh at
each heartbeat and renewal, so a host retired through one coordinator is refused `denied` by all of
them from the commit. Over the files one process holds the store behind its lock, and the same
decisions are made one after the other.

## Reject

A rejection names the request, and a reason if you give one (1 to 256 bytes; it may be left
out, and the console's Enrollment page asks for none: its Reject button, after a confirmation,
sends the request alone). It asks nothing of the node: the request leaves the queue, which frees its place under the
[cap](#the-pending-enrollment-cap), and its key is refused from then on. The node's next `Poll`
is answered `DENIED`, and a repost of the same key changes nothing. The rejection is audited
`enroll_reject` with the request id, the claims and the reason; rejecting a request already
rejected succeeds and audits nothing.

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    enrollment reject --request-id <request-id> --reason "not one of ours"
```

The same, with no reason (`--reason` may be left out):

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    enrollment reject --request-id <request-id>
```

A request already approved or issued is `not_pending`: that host is retired, not rejected. A
rejected node gets in again only under a new key, as in [enrolling a node
again](#enrolling-a-node-again).

## The first heartbeat

On the node, the journal shows `enrolled as host:web-17 (generation 1)` once the certificate is
stored. The heartbeat loop then sends its first heartbeat within `--heartbeat-secs` (15 seconds
by default) over mutual TLS, and writes nothing while heartbeats succeed; a failed one is a line
beginning `error: `.

On the coordinator, nothing is logged for a host's first heartbeat; a refused heartbeat is logged
at warn level as `refused a heartbeat: <why>`. `releases status` lists the host, with `live: true`, under each service assigned to it once its heartbeat names that service, and keeps it
`live` while it heartbeats within 45 seconds:

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    releases status --service api
```

`hosts get --node-id <host id>` answers the host once it has heartbeated, with the inventory record
its enrollment matched (`inventory_record_id`, `data_macs`, `bmc_mac`, `serial`; empty when none
or several match), when it was approved (`enrolled_unix`), and when the coordinator accepted its
first heartbeat since that approval (`first_heartbeat_unix`, by the same clock; absent until
then). The first heartbeat time is kept in the enrollment store with the host, so a coordinator
restart keeps it, and each later approval of the host (a new key with `--replace`, or a renewal an
operator approves) clears it until the host is heard again; the time to first heartbeat of an
install is `first_heartbeat_unix - enrolled_unix`. The Host page of the operator web app shows it
as First heartbeat ("not yet" for an enrolled host not heard since). `first_serving_unix`, by the
same clock and kept and cleared the same way, is the first heartbeat since that approval that
reported a service the coordinator manages for the host (not hostkeeper itself) healthy, with no
update of it under way: when the host began serving (absent until then). `hosts list` answers every
host the same way, a page at a time, and lists with them the enrolled hosts that are not denied
and have not been heard since the coordinator started: not live, with no heartbeat time, and with
`running` and `running_unix` as the enrollment kept them (below). [Renewal](#renewal) says what they answer of its certificate.

## Renewal

A host certificate lasts 7 days, or what the coordinator's `--host-cert-validity-secs` says (60
seconds to 7 days). From half its life the daemon renews it with `Renew`, over
mutual TLS with the certificate it holds, for the same key; no operator is involved. The node
logs `renewed the certificate of host:<id> (generation <n>)` and the coordinator `renewed a host certificate`. A refused renewal is logged on the node as `renewal refused: <token>`.

A certificate that is not what the CA issues now is renewed at the daemon's first step instead of
at half its life, the same way: one whose DNS names are not exactly the host id (issued before
the CA named the host by a DNS name), or whose extended key usage is not `clientAuth` alone. A
daemon update restarts the daemon, so such a host gets the new certificate within seconds of it,
with no operator step. Each generation is renewed early once per daemon start: a coordinator that
answers with the same older profile, or refuses, is asked again only at half life or at the next
start. A certificate of another CA than the daemon's pinned `ca_sha256`, or one without
`clientAuth`, cannot authenticate `Renew`: the daemon returns with its key as an expired host does
(`renewal_of`, below), and that request waits for an operator's approval.

### Renew a certificate now

To have a host renew its certificate now rather than at half its life (for example once the CA's
issuance profile changed and a service that reads the host identity copy, below, needs the new
certificate), run on the host as root:

```sh no_run
hostkeeper renew
```

It writes the file `RENEW` in the pki directory (`/etc/updater/pki`, or `--pki-dir`), says
`renewal asked: the daemon renews generation <n> of /etc/updater/pki at its next enrollment step`
and exits 0. The daemon need not be stopped. Its next enrollment step (within 5 seconds; at its
start when it is not running) renews exactly as at half life: `Renew` over mutual TLS with the
certificate it holds, for the same key, so there is no new key, no request and no approval. The
node logs `renewed the certificate of host:<id> (generation <n+1>)`, and the host identity copy
takes the new certificate at the same step. The daemon removes `RENEW` once the new generation is
stored, or when the coordinator refuses the renewal (`renewal refused: <token>`, as at half
life). Any other failed step (the coordinator out of reach, its CA not the pinned one, an issued
certificate refused) keeps `RENEW`, and the next step asks again. A host whose certificate expired,
or cannot authenticate `Renew`, returns with `renewal_of` as above and keeps `RENEW` until that
returned generation is stored. An ask made while a renewal is already in flight is answered by that
renewal, whose certificate is issued within the same step.

`hostkeeper renew` exits 1 and writes nothing on a host with no certificate (`hostkeeper renew: refused: not_enrolled: ...`: its enrollment gives it its first), and on a pki directory it cannot
use (`refused: store_failed: ...`: missing, not root's own directory, or of a newer schema). A
daemon of an earlier release ignores `RENEW`, and renews at half life as before.

Every heartbeat also says when the host's certificate ends, why its last enrollment or renewal
step failed (until a step succeeds), and the host's own clock. `hk hosts get --node-id <id>` answers the first two as `cert_not_after_unix` and `last_renew_error`, and
`clock_skew_beats`: how many of the host's heartbeats since the coordinator started said a time
more than `--clock-skew-secs` (120 by default) from the coordinator's clock, either way. The Host
page of the operator web app shows the end and the error, warns while the end is less than 48
hours away (or past) or an error is reported, and shows the count. A daemon whose enroller
cannot be opened (its pki directory locked or unreadable, its coordinator address refused) logs
`error: the enrollment loop cannot start yet: <why>` (once, and again when the reason changes),
reports it as its
`last_renew_error`, and tries again after 5 seconds, then 10, 20 and so on, at most every 5
minutes, for as long as it runs.

A host that was offline until its certificate expired cannot renew it. Its daemon posts a new
request for the key it holds, with `renewal_of` set to its host id, and waits as a new host does
(`not enrolled; waiting for approval`). The request is listed with `renewal_of` and the same
`key_sha256` as before; its inventory match is shown but not used. Approve it with `--host-id`
equal to `renewal_of` and the host's group again: a renewal keeps the host's group, and naming
another is refused `host_group_differs`. The node
then logs `enrolled as host:<id> (generation <n>)`. A request whose `renewal_of` names a host that
is unknown, denied or certified for another key is refused `renewal_not_allowed`.

## Host identity

The daemon keeps a copy of the host's certificate and key where the services of the host may
read it (docs/design/host-identity.md). The pki directory stays root's alone.

| Path | Owner and group | Mode | Holds |
| --- | --- | --- | --- |
| `/var/lib/hostkeeper/identity/` | `root:hostkeeper-identity` | 0750 | the two files |
| `/var/lib/hostkeeper/identity/host.crt` | `root:hostkeeper-identity` | 0644 | the current certificate, PEM |
| `/var/lib/hostkeeper/identity/host.key` | `root:hostkeeper-identity` | 0640 | its key, PKCS#8 PEM |

- After every step of the enrollment loop (every 5 seconds) the daemon reads the pki directory's
  `current` generation and replaces a file whose bytes, owner, group or mode differ; one that
  already matches is not written. The key is written before the certificate. On a host with no
  current generation (not enrolled yet, or its pki directory moved aside) both files are removed,
  the key first, and `the host has no certificate and key, so none is kept in /var/lib/hostkeeper/identity` is logged once (a failure to remove one: `error: the host identity copy is not removed: <why>`).
- A renewal keeps the key, so only `host.crt` changes. Each file is replaced whole (a new file,
  `.host.key.tmp` or `.host.crt.tmp`, renamed over the old one), so a reader sees the old file or
  the new one; a temporary file a crash left is removed at the next step.
- The daemon looks the group up by name (`/etc/group` on Linux; the directory service on a Mac,
  asked again every 12 steps) and makes it when the host has none: `groupadd --system` under systemd, `addgroup -S` on Alpine,
  `dseditgroup -o create` on a Mac. When the group cannot be found or made, the daemon logs
  `error: the host identity copy is for root alone, since its group is not there: <why>` (once,
  and again when the reason changes), writes the directory 0700 and the key 0600 with the group
  `root`, and tries to make the group again every 12 steps (a minute). A group that only a network
  directory service knows, and `/etc/group` does not list, is not found on Linux. A failure to write the copy is logged as `error: the host identity copy is not made: <why>`; it never stops enrollment or renewal. The line
  `the host identity is kept for the group in /var/lib/hostkeeper/identity` is logged when the copy
  is first made, and again after a line of either error.
- **How a service uses it.** A service that presents the host's identity runs as root or as an
  account in `hostkeeper-identity` (its own package arranges that), and its own configuration
  names the two files. Every account in the group can act as the host until the certificate
  expires, so only a service that is to speak for the host belongs in it. hostkeeper writes no other service's configuration. A reader that fails to
  load the pair loads both files again.
- **Enrolling again changes the key.** After [Enrolling a node
  again](#enrolling-a-node-again) the copy is removed while the pki directory is aside, and the
  first step that finds the new `current` generation writes both files again.

## Retire a node

Retire a node that is lost, dead or replaced. A deny row is written for its host id: its
heartbeats and its `Renew` are refused `denied` at once, though its certificate stays valid until
it expires (7 days at most). Every entry of its own is dropped: an exclusion of the host, its
minimum version (`services set-min-version` of the host), and an uninstall it was ordered, which is
cancelled. Its group's list is not changed. It is sent no `uninstall`: what it runs stays as it
is. The reason may be left out.

```text
hk --endpoint https://<private-listener> --ca-file <ca.pem> --token-file <token-file> \
    hosts retire --node-id web-17 --reason "board failed, replaced by web-23"
```

The answer's `update_in_flight` says whether the node was updating. If it was, it keeps its
update slot until its heartbeat reports the update's record final; a node that is gone never
does, so free its slot with `hosts exclude --abandon true` for the service it was updating. A node
with no update in flight frees its slot at once. The retirement is audited `host_retire`;
retiring a node already retired succeeds and audits nothing. If a retirement is refused after its
deny row was written (`audit_unavailable` or `store_failed`), the node is refused already; ask
again once the coordinator can write, and the retirement is finished and audited. A host id no host was enrolled as is
`unknown_host` (NOT_FOUND).

A retired host id is taken again only by an approval with `--replace true`.

## Enrolling a node again

A node whose key no longer names a host (its host id was approved for another key, or the
coordinator lost the host), or whose host is marked duplicate, is refused `renewal_not_allowed`
for as long as it keeps that key. To enroll it again under a new key, on the node as root:

1. `systemctl stop hostkeeper.service`.
2. Move `/etc/updater/pki` aside (keep it until the node is enrolled again); do not edit inside
   it.
3. `systemctl start hostkeeper.service`. The daemon makes a new pki directory and key, and posts
   a new request.
4. Check the new key hash and approve the request as above. It is flagged `duplicate_claim`,
   since its machine id is that of the node's earlier request, so the approval needs
   `--replace true`.

## The pending-enrollment cap

The coordinator holds at most `--max-pending-enrollments` requests waiting for approval (256 by
default), `duplicate_claim` ones included. At the cap a new request, and a returning host's
request, is refused `pending_full` and nothing is written: the requests already pending are kept,
and a host whose request is already pending is still answered. The refused daemon logs the
refusal once and posts again every 5 seconds, so it gets in when a place frees. An approval or a
[rejection](#reject) frees a pending request's place, and so does its expiry. A request no
operator approves within `--enrollment-request-ttl` (72 hours by default) of when the coordinator
first received it expires and its host is unenrolled (over the files at the next reload tick, `--tls-reload-secs`; over the database in the claimed job `request-expiry`, run every 15 seconds by one coordinator of those serving, [coordinator-state.md](coordinator-state.md#the-database-store)): it is audited
`request_expired`, it is no longer approved (`not_pending`), and it is listed with
`enrollment list --unenrolled true` with the reason and when it expired. The host's poll still
answers pending; once its daemon restarts and posts the same key again, the request waits again,
from that post; reject an expired request to keep its key out. Reject the requests nobody will
approve; a queue that still fills needs a larger `--max-pending-enrollments` or a shorter
`--enrollment-request-ttl`, set at the coordinator's next start. Over the database the limit is
checked against the requests each coordinator reads when it posts, not inside the write: two
coordinators receiving new requests at one moment may each let one past the cap.

## Refusals of the operator calls

The `Enrollment` service (`list`, `approve`, `reject`, `add-record`, `list-records`,
`remove-record`, `open-record`)
refuses with exactly one of these tokens; `hk` exits 2 on INVALID_ARGUMENT and
FAILED_PRECONDITION, 3 on UNAUTHENTICATED and PERMISSION_DENIED, and 1 on the others.

| token | code | cause | fix |
|---|---|---|---|
| `unauthorized` | UNAUTHENTICATED | no bearer token, or one that is not an operator token | pass an operator token with `--token-file` |
| `forbidden` | PERMISSION_DENIED | a CI token | use an operator token |
| `unknown_request` | NOT_FOUND | `approve` names a request the coordinator does not hold, or enrollment is off (`--enrollment-dir` not given) | copy `request_id` from `list` again |
| `key_mismatch` | FAILED_PRECONDITION | `--key-sha256` is not the request's key hash | check the hash on the node and pass the listed `key_sha256` |
| `host_id_taken` | ALREADY_EXISTS | another key holds the host id | approve another host id, or `--replace true` when this server is that host now |
| `pending_full` | RESOURCE_EXHAUSTED | the pending queue is full; returned to the host's `Enroll`, never by these calls | see [the cap](#the-pending-enrollment-cap) |
| `duplicate_claim` | FAILED_PRECONDITION | the request is flagged `duplicate_claim` | find which server it is; `--replace true` when it is yours |
| `invalid_host_id` | INVALID_ARGUMENT | the host id breaks its rule (1 to 63 of `a-z0-9-`, not starting or ending with `-`), none is named for a request that matches no record or several or for a renewal, or a renewal is approved under another host id | name a valid host id; for a renewal, `renewal_of` |
| `invalid_role` | INVALID_ARGUMENT | the role breaks its rule; or `--role` beside `--host-group` is another name; or, from a coordinator that holds no host groups, `approve` names no `--role` (naming neither `--host-group` nor `--role` is allowed from one that holds groups: the host is enrolled in no group) | pass `--host-group` alone (or `--role` as the group's name): 1 to 32 of `a-z0-9-`, starting with a letter, not ending with `-`, with no `--` |
| `invalid_service` | INVALID_ARGUMENT | a service name breaks its rule (a coordinator started by `serve` refuses any `--services` as `services_retired` first) | leave out `--services` |
| `invalid_request` | INVALID_ARGUMENT | another field breaks its rule: a request id or key hash that is not 64 hex digits, a reason that breaks its rule (1 to 256 bytes, no control character; `approve` may leave it out), a page token, or a record's MAC, serial, notes or platform | correct the field; `--reason` is 1 to 256 bytes when given |
| `not_pending` | FAILED_PRECONDITION | the request was already approved, issued or denied, or it expired; a `reject` of a request approved or issued | list again; an expired request is approved only after its host posts again (retire an enrolled host with `hosts retire`) |
| `denied` | FAILED_PRECONDITION | the host id was retired (`hosts retire`) | `--replace true`, or another host id |
| `store_failed` | INTERNAL | the change could not be written (on the database store, also while its session is lost: the alert `store_unreachable` stands); nothing changed | read the coordinator's log and ask again |
| `record_exists` | ALREADY_EXISTS | `add-record` for a host id that has a record | remove the record first |
| `record_conflict` | ALREADY_EXISTS | `add-record` with a MAC or a serial another record holds | remove or correct the other record |
| `no_record` | NOT_FOUND | `remove-record` or `open-record` of a host id with no record | check the host id with `list-records` |
| `capacity` | RESOURCE_EXHAUSTED | `add-record` past the 10000 records the coordinator keeps | remove records no longer needed |
| `audit_unavailable` | UNAVAILABLE | `add-record`, `remove-record` or `open-record` whose audit line could not be appended (a full disk, on the file store; the database store commits the line with the change and never answers this); nothing changed | free the disk of the audit file, then ask again |
| `record_mismatch` | FAILED_PRECONDITION | `approve` names a host id other than that of the one record the request matches | leave out `--host-id`, or `--replace true` |
| `invalid_window` | INVALID_ARGUMENT | `add-record` or `open-record` with both `--approve-until-unix` and `--approve-for-secs`, an end not in the future, a window longer than the coordinator's `--record-approve-max`, or a window on a record that names no host group | give one field, within the maximum, for a record with a host group |
| `record_used` | FAILED_PRECONDITION | `open-record` of a record whose one use is spent (`RECORD_STATE_USED`) | `remove-record`, then `add-record` it again |
| `record_contested` | FAILED_PRECONDITION | `approve` of a request that another pending request contests: they match one record (`contested_by` names the others) | compare each `key_sha256` with the machine's console, and `reject` all but the one that is it; `--replace true` does not set it aside |
| `services_retired` | INVALID_ARGUMENT | `approve` with `--services`: the host's group decides what it runs | leave out `--services`; to change what the group runs, `hk host-groups put` ([hostgroups.md](hostgroups.md)) |
| `host_group_differs` | FAILED_PRECONDITION | `approve` of a renewal, or with `--replace`, that names another group than the one the host it renews or replaces is in | name the host's own group; to change it, approve in that group and then `hk host-groups move` ([hostgroups.md](hostgroups.md#moving-a-host)) |
| `unknown_host_group` | NOT_FOUND | `approve` or `add-record` naming, by `--host-group` or by `--role`, a group the coordinator does not hold, which is any group on a coordinator that holds none | name a group `hk host-groups list` shows, or make it with `hk host-groups put` ([hostgroups.md](hostgroups.md)) |
| `placement_invalid` | INVALID_ARGUMENT | `approve` with a `--rack` and no `--placement-u` or `--placement-height-u`, or either without a rack, or a height or U that is not a whole number of U | give the rack, the lowest U and the height together, or none of them |
| `unknown_rack` | NOT_FOUND | `approve` naming a `--rack` the lab layout does not hold (any, on a coordinator that holds none) | name a rack `hk layout get` shows, or make it with `hk layout put-rack` |
| `placement_overlap` | FAILED_PRECONDITION | `approve` whose placement shares a U with a server already in the rack | choose free U (`hk layout get` lists the placements) |
| `placement_out_of_rack` | FAILED_PRECONDITION | `approve` whose placement is not within the rack's U 1 to its height | choose a U and height inside the rack |

## Refusals of the host's calls

The daemon's `Enroll`, `Poll` and `Renew` are refused with one of these tokens. The node logs an
`Enroll` or `Poll` refusal as `the coordinator could not be reached: <call> was answered with the status <code>: "<token>"` and a `Renew` refusal as `renewal refused: <token>`, and tries again
every 5 seconds.

| token | code | cause | fix |
|---|---|---|---|
| `forbidden` | PERMISSION_DENIED | a `Renew` with no client certificate, or one the coordinator's CA did not issue to a host | none on the node; check the coordinator's CA |
| `pending_full` | RESOURCE_EXHAUSTED | an `Enroll` of a new request while the pending queue is full | approve waiting requests, or raise `--max-pending-enrollments` |
| `key_not_p256` | INVALID_ARGUMENT | the request's key is not an ECDSA P-256 key | none from a hostkeeper daemon, which makes only P-256 keys |
| `bad_csr` | INVALID_ARGUMENT | the CSR is over 4096 bytes, does not parse, is not signed by its own key, or its subject is not one `host:<id>` | none from a hostkeeper daemon; report it |
| `denied` | PERMISSION_DENIED | a `Renew` by a host an operator retired (`hosts retire`) | none on the node: it was retired; it comes back only under a new key, approved with `--replace true` |
| `unknown_request` | NOT_FOUND | a `Poll` for a request the coordinator does not hold | restart the unit: the daemon posts its request again at its start |
| `bad_signature` | UNAUTHENTICATED | a `Poll` whose signature does not verify, or whose nonce is not one the coordinator gave or was used | none: the daemon asks for a new nonce on its next try |
| `renewal_not_allowed` | FAILED_PRECONDITION | an `Enroll` whose `renewal_of` names a host that is unknown, denied or certified for another key; a `Renew` for another key than the certificate's, by a host whose host id went to another key, or by a host marked duplicate (two machines heartbeating under one host id; no path of this build sets that mark) | the node's key no longer names a host: [enroll it again](#enrolling-a-node-again); only such an approval, with `--replace true`, clears a duplicate mark |
