# A farm node's LAN address through a stall

How a Linux farm node keeps its LAN address and its default route when systemd-networkd fails
the link, what the hostkeeper packages ship for it, what they leave to an operator, and how to
check a node. The memory protection that makes such a failure less likely is
[packaging/linux/README.md](https://github.com/komira-ai/hostkeeper/blob/main/packaging/linux/README.md#memory-protection).

## What fails

A node installed from the network runs Ubuntu 26.04, whose systemd-networkd is version 259. The
failure below, and the way out of it, were found and tested on networkd 255 (Ubuntu 24.04, which
the privileged jobs run); they were not measured on 259, and the sections that follow name
networkd 255 where they mean that measurement. The farm's nodes name their LAN interface `eno1`, and Ubuntu's installer, given no network section
by the seed (`crates/hostkeeper-pxe-seed`), writes a netplan file that defines the interface under
its own name; netplan names the network file it generates after that id
(`10-netplan-<id>.network`), so networkd configures the interface from
`/run/systemd/network/10-netplan-eno1.network`, and takes its address from the farm router's
DHCP as a lease with a lifetime.

In a host-wide memory stall networkd runs late. systemd's netlink library gives up on a request
after 25 seconds, and when networkd wakes after that it looks at the timeout before the reply
that is waiting, so a request the kernel carried out is still reported as timed out. A route
request that times out this way makes networkd log `<link>: Could not set route: Connection timed out` and then `<link>: Failed`. In the failed state networkd 255 stops the link's DHCP
client, ignores the client's events and never configures the link again by itself. The address
keeps the lifetime of its lease. When the lease runs out the kernel removes the address, and
with it the default route. The node is then off the network, though it runs and its memory is
back, until someone runs `networkctl reconfigure <link>`, restarts networkd or reboots it.

## What the packages ship

The deb, the rpm and the boot-image overlay install one networkd drop-in,
`/usr/lib/systemd/network/10-netplan-eno1.network.d/hostkeeper-keep-dhcp.conf`:

```ini
[Network]
KeepConfiguration=dhcp
```

networkd reads a drop-in directory of `/usr/lib/systemd/network` for a network file of the same
name in any of its directories, `/run/systemd/network` among them. With it, networkd 255:

- installs the DHCP address with an infinite lifetime, so the kernel never removes it, and the
  routes that use it (the default route among them) stay too. A link networkd fails keeps the
  node reachable at its address and through its router.
- keeps the address and its routes when a lease expires while the DHCP client runs (a router
  that does not answer for longer than a lease), logging `DHCPv4 connection considered critical, ignoring request to reconfigure it.` instead of dropping them.
- also ignores a DHCP server that hands the node another address; that is why each node's
  address is reserved for it (below).

It does not restart the DHCP client of a failed link: networkd 255 renews no lease on that link
until it configures the link again, at its next start (a reboot, an upgrade of systemd),
`networkctl reload` or `networkctl reconfigure <link>`. Until then the node keeps the address and
routes it had. A route networkd fails to set before the kernel holds it is not set again. In the
stalls this answers, the kernel did hold it: the default route stayed until the lease's end
took the address away. networkd 256 and later also configure a failed link again by themselves,
unless it failed more than five times within ten seconds, and networkd 257 and later read `dhcp`
as their `dynamic`, so the same file works on later releases.

Nothing of hostkeeper restarts networkd, watches the link or runs on a timer for it. The
packages' scripts do not reload networkd either, and neither does the daemon when it writes the
drop-in for another port (below). The coordinator's `silent_host` alert, a critical one, still
marks a node that goes silent.

**Where it applies.** The packaged copy applies only to a host whose netplan file defines an
interface `eno1`, the name both netplan and networkd use. A build server whose cabled port has
another name (`ens3f0np0`, say) gets the same setting from its daemon
(`crates/hostkeeper-daemon/src/keep_dhcp.rs`), on Linux under systemd:

- After a heartbeat, the daemon looks up the host's route to the address its heartbeat link last
  reached the coordinator at (`ip route get <address>`), and takes the interface the route leaves
  by as the port.
- It writes `/etc/systemd/network/10-netplan-<port>.network.d/hostkeeper-keep-dhcp.conf`, the
  same `[Network]` `KeepConfiguration=dhcp` with a shorter comment, only when the file does not
  hold those bytes already, and removes the packaged `eno1` copy when netplan has no network file
  for `eno1` (a host with a second port named `eno1` keeps it for that port). A host whose port
  is `eno1` keeps the packaged copy as it is and gets no other. A
  drop-in it wrote for a port the coordinator is no longer reached by is removed. An upgrade of
  the package brings the `eno1` copy back, and the next look removes it again.
- It writes nothing, and its log says why, when the coordinator has not been reached yet, when
  the route cannot be looked up, or when the port has no netplan network file
  (`/run/systemd/network/10-netplan-<port>.network`: a host with NetworkManager or without
  netplan, or whose netplan id is not the interface's name).
- It looks at the first heartbeat, again every ten minutes, and when the address the coordinator
  is reached at changes. It never restarts or reloads networkd and never runs netplan: networkd
  reads the file at its next start or `networkctl reload`. It reports in its log alone, no
  heartbeat field: each file written or removed, and what a look came to when that changes
  (`keep_dhcp <port>: the coordinator is reached by <port>; its keep-DHCP drop-in is <path>`, or
  the reason nothing was written).

The Alpine package (OpenRC) ships none of it, and the daemon writes none there.

**Why this setting.** The others considered:

- A longer lease only moves the loss later; a stall can outlast any lease, and the lease is the
  router's setting, not the node's.
- A static address on each node needs per-node configuration, which the packages cannot carry.
  It keeps the address as this setting does, without DHCP, and still does not set again a route
  networkd failed.
- networkd 255 has no setting that takes a link out of the failed state; that is networkd 256's
  automatic reconfiguration, above.
- A timer or watchdog that restarts networkd is a supervisor around it, which hostkeeper does
  not add: the node keeps its address because of how networkd is configured, and needs no
  recovery for it.

## What an operator does

1. **Reserve each farm node's address in the router's DHCP** (a fixed address for the node's
   MAC). `KeepConfiguration=dhcp` holds the address past its lease, against the DHCP
   specification. With a reservation the router gives that address to no other client, so a
   node that holds it after its lease ran out conflicts with no one.
2. **Install the drop-in on the nodes.** A node installed from the network with a release that
   carries it has it from its first boot. A node installed before gets it from an upgrade of the
   deb or the rpm: hostkeeper's update of itself replaces its binary, not the files of its
   package. A node whose port is not `eno1` gets it from its daemon at the first heartbeat of a
   release that writes it (above), with no step of the operator's. networkd reads it at its next
   start or on `networkctl reload`. A reload configures
   again every link whose network file or drop-ins changed, a link in the failed state included,
   so on a node whose link is failed now it is also the repair.
3. **Check a node.** The daemon's log names the port and the drop-in in force for it
   (`keep_dhcp <port>: ...`), or why it wrote none. `networkctl status <port>` names
   `/run/systemd/network/10-netplan-<port>.network` as the link's network file, which is also the
   check that the node's netplan id is the port's name, and `ip -4 address show dev <port>` shows
   the DHCP address with `valid_lft forever preferred_lft forever`.
4. **A node whose link is failed today** (`networkctl list` shows `failed` in its SETUP column,
   or `networkctl status <port>` shows `(failed)` beside the link's state) and that has no drop-in
   yet: `networkctl reconfigure <port>` starts the link's DHCP client again. Once the drop-in is
   installed, `networkctl reload` does the same and loads it. A node with the drop-in whose link
   failed stays reachable, so its reconfigure can wait for a convenient time.

## The tests

- `cargo test -p xtask --test packaging`: the drop-in sets `KeepConfiguration=dhcp` and nothing
  else (`network.rs`), it is installed where networkd reads it for `eno1` (`network.rs`), the deb
  and the rpm carry it with mode 0644 (`package.rs`) and the boot-image overlay holds a copy of
  it (`overlay.rs`).
- `cargo test -p hostkeeper-daemon keep_dhcp`, on a scratch root with an injected route lookup:
  the daemon writes the drop-in for a port of another name and removes the packaged `eno1` copy,
  leaves a host on `eno1` with the packaged copy alone, changes nothing at a second look, writes
  nothing and says why when the route lookup fails or the port has no netplan file, and runs no
  program but `ip route get`; `the_host_link_keeps_the_drop_in_for_the_port_its_heartbeat_reached_the_coordinator_by`
  (`crates/hostkeeper-daemon/tests/coordinator_link.rs`) runs the look from the heartbeat link
  for the address the heartbeat reached.
- `crates/hostkeeper-privileged/tests/networkd_failed_link.rs`, as root against the runner's own
  networkd 255 in the `privileged` job of `pr-device.yml` and `privileged.yml`: a link of the test
  that gets a DHCP lease and is then failed by a route the kernel refuses (one of host scope with a gateway) keeps its address with
  an infinite lifetime, and its default route, with the shipped drop-in placed in
  `/usr/lib/systemd/network` for the test's network file; without it, the same link loses the
  address when the lease runs out.
