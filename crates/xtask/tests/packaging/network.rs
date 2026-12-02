//! The networkd drop-in the packages install, which keeps a farm node's LAN address and routes
//! through a link networkd failed (docs/operations/host-network.md): what it sets, and that it
//! is installed where networkd reads it as a drop-in of the file netplan generates for `eno1`.
//! Its install by the deb, the rpm and the boot image is held by `package.rs` and `overlay.rs`;
//! networkd itself reading it is `crates/hostkeeper-privileged/tests/networkd_failed_link.rs`.

use crate::unit::Unit;
use crate::{NETWORK_DROP_IN, NETWORK_DROP_IN_INSTALLED, altered, read, refuses};

/// The value of `KeepConfiguration=` the drop-in sets: networkd 255 (Ubuntu 24.04) installs the
/// DHCPv4 address with an infinite lifetime and drops neither it nor its routes when the lease
/// expires. networkd 257 and later read it as `dynamic`.
const KEEP: &str = "dhcp";

/// Where networkd reads drop-ins its vendor ships: the drop-in directory of a network file, under
/// `/usr/lib/systemd/network` (systemd.network(5)); `/etc` is the administrator's.
const NETWORKD_VENDOR_DIR: &str = "/usr/lib/systemd/network/";

/// The drop-in directory of the network file netplan generates for the interface `eno1`
/// (`10-netplan-<id>.network`, the id being the interface's name in a netplan file the installer
/// writes).
const NETPLAN_ENO1_DROP_INS: &str = "10-netplan-eno1.network.d";

/// The drop-in: `[Network] KeepConfiguration=dhcp` and nothing else, so that it changes how
/// networkd keeps the DHCP address and routes of the interface and no other setting of the
/// network file it is a drop-in of.
fn check_network_drop_in(text: &str) -> Result<(), String> {
    let unit = Unit::parse(text)?;
    if let Some(other) = unit
        .entries
        .iter()
        .find(|e| e.section != "Network" || e.key != "KeepConfiguration")
    {
        return Err(format!(
            "line {}: [{}] {}= is not a key of this drop-in",
            other.line, other.section, other.key
        ));
    }
    let value = unit.single("Network", "KeepConfiguration")?;
    if value != KEEP {
        return Err(format!(
            "KeepConfiguration={value} is not KeepConfiguration={KEEP}"
        ));
    }
    Ok(())
}

/// The installed path: a `.conf` file (networkd reads no other name in a drop-in directory) in
/// [`NETPLAN_ENO1_DROP_INS`], under [`NETWORKD_VENDOR_DIR`].
fn check_installed_path(path: &str) -> Result<(), String> {
    let dir = format!("{NETWORKD_VENDOR_DIR}{NETPLAN_ENO1_DROP_INS}/");
    let name = path
        .strip_prefix(dir.as_str())
        .ok_or_else(|| format!("{path} is not in {dir}"))?;
    if name.contains('/') || !name.ends_with(".conf") || name == ".conf" {
        return Err(format!("{path} is not a .conf file of {dir}"));
    }
    Ok(())
}

/// Catches a drop-in that would leave a failed link's DHCP address to expire with its lease, or
/// would keep more than it: `KeepConfiguration=` missing, set twice, or set to `no`,
/// `dhcp-on-stop` (kept only when networkd stops, not when a lease expires), `static`, `yes`
/// (which also keeps, when networkd starts, static addresses and routes it did not configure), or
/// `dynamic` (a value networkd 255 does not know, so it ignores the line); the key in another
/// section than `[Network]`, where networkd reads it as another setting or not at all; and a
/// drop-in that sets anything else of the interface, such as its DHCP client.
#[test]
fn the_network_drop_in_keeps_the_dhcp_address_and_routes() {
    let text = read(NETWORK_DROP_IN);
    assert_eq!(check_network_drop_in(&text), Ok(()));
    let keep = "KeepConfiguration=dhcp\n";
    let cases = [
        (
            altered(&text, keep, ""),
            "[Network] has no KeepConfiguration=",
        ),
        (
            altered(&text, keep, &format!("{keep}{keep}")),
            "[Network] sets KeepConfiguration= 2 times",
        ),
        (
            altered(&text, keep, "KeepConfiguration=no\n"),
            "KeepConfiguration=no is not KeepConfiguration=dhcp",
        ),
        (
            altered(&text, keep, "KeepConfiguration=dhcp-on-stop\n"),
            "KeepConfiguration=dhcp-on-stop is not KeepConfiguration=dhcp",
        ),
        (
            altered(&text, keep, "KeepConfiguration=static\n"),
            "KeepConfiguration=static is not KeepConfiguration=dhcp",
        ),
        (
            altered(&text, keep, "KeepConfiguration=yes\n"),
            "KeepConfiguration=yes is not KeepConfiguration=dhcp",
        ),
        (
            altered(&text, keep, "KeepConfiguration=dynamic\n"),
            "KeepConfiguration=dynamic is not KeepConfiguration=dhcp",
        ),
        (
            altered(&text, "[Network]", "[DHCPv4]"),
            "[DHCPv4] KeepConfiguration= is not a key of this drop-in",
        ),
        (
            altered(&text, keep, &format!("{keep}DHCP=no\n")),
            "[Network] DHCP= is not a key of this drop-in",
        ),
    ];
    refuses(check_network_drop_in, &cases);
}

/// Catches a drop-in networkd would not read for the farm LAN interface: installed under `/etc`
/// (the administrator's place, where a host's own drop-in of the same name would be replaced by
/// a package upgrade), in the unit directory of systemd rather than networkd's, beside the
/// network file rather than in its drop-in directory, for another network file than netplan's for
/// `eno1`, or under a name without `.conf`, which networkd skips.
#[test]
fn the_network_drop_in_is_installed_where_networkd_reads_it() {
    assert_eq!(check_installed_path(NETWORK_DROP_IN_INSTALLED), Ok(()));
    let file = "hostkeeper-keep-dhcp.conf";
    let cases = [
        (
            format!("/etc/systemd/network/{NETPLAN_ENO1_DROP_INS}/{file}"),
            "is not in /usr/lib/systemd/network/10-netplan-eno1.network.d/",
        ),
        (
            format!("/usr/lib/systemd/system/{NETPLAN_ENO1_DROP_INS}/{file}"),
            "is not in /usr/lib/systemd/network/10-netplan-eno1.network.d/",
        ),
        (
            format!("{NETWORKD_VENDOR_DIR}{file}"),
            "is not in /usr/lib/systemd/network/10-netplan-eno1.network.d/",
        ),
        (
            format!("{NETWORKD_VENDOR_DIR}10-netplan-eth0.network.d/{file}"),
            "is not in /usr/lib/systemd/network/10-netplan-eno1.network.d/",
        ),
        (
            format!("{NETWORKD_VENDOR_DIR}{NETPLAN_ENO1_DROP_INS}/hostkeeper-keep-dhcp.cfg"),
            "is not a .conf file of",
        ),
        (
            format!("{NETWORKD_VENDOR_DIR}{NETPLAN_ENO1_DROP_INS}/.conf"),
            "is not a .conf file of",
        ),
        (
            format!("{NETWORKD_VENDOR_DIR}{NETPLAN_ENO1_DROP_INS}/sub/{file}"),
            "is not a .conf file of",
        ),
    ];
    for (path, words) in &cases {
        match check_installed_path(path) {
            Ok(()) => panic!("accepted {path}, which must be refused for {words:?}"),
            Err(message) => assert!(message.contains(words), "{message:?} lacks {words:?}"),
        }
    }
}
