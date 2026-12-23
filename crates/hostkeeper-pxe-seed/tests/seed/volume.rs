//! The seed of a seed volume (`DebSource::Volume`), the USB stick `pxe seed-image` writes for a
//! server that cannot network boot: the network seed of the same machine but for the one
//! late-command that puts the deb into the target, which copies it from the volume instead of
//! fetching it from the boot server. Its golden is the network golden of the same node with that
//! one line changed, and both are held to that here, line by line.

use hostkeeper_pxe_seed::inputs::LinuxPlatform;
use hostkeeper_pxe_seed::layout::{VOLUME_DEB, VOLUME_LABEL};
use hostkeeper_pxe_seed::seed::DebSource;

use super::scalars;
use super::support::{self, Build, NODE_PARTITIONS};

/// The late-command of a volume seed, as the installer's shell reads it.
const VOLUME_DEB_COMMAND: &str = "mkdir -p /run/hostkeeper-cidata && mount -o ro /dev/disk/by-label/CIDATA /run/hostkeeper-cidata && cp /run/hostkeeper-cidata/hostkeeper.deb /target/var/tmp/hostkeeper.deb && umount /run/hostkeeper-cidata";

/// The node of the network golden `user-data-node.yaml`: its install disk, serial console, extra
/// partitions and kernel parameter, with the deb taken from `source`.
fn node(source: DebSource) -> Build {
    let mut build = Build::new(LinuxPlatform::X86_64);
    build.disk = "serial=S4EV*".parse().expect("a disk");
    build.console = Some("ttyS1".parse().expect("a serial port"));
    build.partitions = support::partitions(&NODE_PARTITIONS);
    build.parameters = support::parameters(&["fuse.enable_uring=1"]);
    build.deb_source = source;
    build
}

/// The lines of `left` and `right` that differ, as `(line number, left, right)`, once both have
/// the same number of lines.
fn differing<'a>(left: &'a str, right: &'a str) -> Vec<(usize, &'a str, &'a str)> {
    let (left, right): (Vec<&str>, Vec<&str>) = (left.lines().collect(), right.lines().collect());
    assert_eq!(left.len(), right.len(), "the same number of lines");
    left.into_iter()
        .zip(right)
        .enumerate()
        .filter(|(_, (l, r))| l != r)
        .map(|(n, (l, r))| (n + 1, l, r))
        .collect()
}

/// The volume seed of the node is its golden, the network seed of the same inputs is the network
/// golden, and the two goldens differ in exactly one line: the first late-command, the curl from
/// the boot server in one and the copy from the volume in the other.
///
/// Catches a volume seed that differs from the network seed anywhere but the deb's source (a
/// mirror, a disk, a file, an account or a key lost or changed), and a volume seed that still
/// fetches the deb over HTTP.
#[test]
fn the_volume_seed_is_the_network_seed_but_the_deb_line() {
    let network = node(DebSource::BootServer).seed();
    let volume = node(DebSource::Volume).seed();
    assert_eq!(
        network.user_data,
        include_str!("../golden/user-data-node.yaml")
    );
    assert_eq!(
        volume.user_data,
        include_str!("../golden/user-data-node-volume.yaml")
    );
    assert_eq!(
        differing(&network.user_data, &volume.user_data),
        [(
            96,
            "    - \"curl --fail --silent --show-error --output /target/var/tmp/hostkeeper.deb http://192.0.2.10/deb/hostkeeper_amd64.deb\"",
            "    - \"mkdir -p /run/hostkeeper-cidata && mount -o ro /dev/disk/by-label/CIDATA /run/hostkeeper-cidata && cp /run/hostkeeper-cidata/hostkeeper.deb /target/var/tmp/hostkeeper.deb && umount /run/hostkeeper-cidata\"",
        )]
    );
}

/// On each platform, read back as YAML: the volume seed's first late-command is the mount and
/// copy, by the volume label and deb name of the layout; the second is the network seed's
/// `dpkg -i`; the apt mirror still names the boot server's address; and no other value differs
/// from the network seed's. The command names no platform: the volume holds the one deb it was
/// written with.
///
/// Catches the deb copied from another label or file name than the ones `pxe seed-image` writes,
/// the volume mounted writable, a command quoted so that YAML reads other text, and a volume
/// seed whose arm64 seed differs from its network seed beyond that line.
#[test]
fn the_volume_deb_line_mounts_the_volume_by_its_label_and_copies_the_deb() {
    assert_eq!(
        VOLUME_DEB_COMMAND,
        format!(
            "mkdir -p /run/hostkeeper-cidata && mount -o ro /dev/disk/by-label/{VOLUME_LABEL} /run/hostkeeper-cidata && cp /run/hostkeeper-cidata/{VOLUME_DEB} /target/var/tmp/hostkeeper.deb && umount /run/hostkeeper-cidata"
        )
    );
    for platform in LinuxPlatform::ALL {
        let mut network = Build::new(platform);
        network.deb_source = DebSource::BootServer;
        let mut volume = Build::new(platform);
        volume.deb_source = DebSource::Volume;
        let (network, volume) = (
            scalars(&network.seed().user_data),
            scalars(&volume.seed().user_data),
        );
        let get = |list: &[(String, String)], key: &str| {
            list.iter()
                .find(|(path, _)| path == key)
                .map(|(_, value)| value.clone())
                .expect(key)
        };
        assert_eq!(
            get(&volume, ".autoinstall.late-commands[0]"),
            VOLUME_DEB_COMMAND,
            "{platform}"
        );
        assert_eq!(
            get(&volume, ".autoinstall.late-commands[1]"),
            "curtin in-target -- dpkg -i /var/tmp/hostkeeper.deb",
            "{platform}"
        );
        assert_eq!(
            get(&volume, ".autoinstall.apt.mirror-selection.primary[0].uri"),
            "http://192.0.2.10/no-mirror/",
            "{platform}"
        );
        let changed: Vec<&str> = network
            .iter()
            .zip(&volume)
            .filter(|(n, v)| n != v)
            .map(|(n, _)| n.0.as_str())
            .collect();
        assert_eq!(network.len(), volume.len(), "{platform}");
        assert_eq!(changed, [".autoinstall.late-commands[0]"], "{platform}");
    }
}

/// The volume seed's `meta-data` is the network seed's, byte for byte, on each platform and for
/// the node: the instance id is the host id's either way.
///
/// Catches a volume seed whose instance id differs, which cloud-init would take for another
/// machine.
#[test]
fn the_volume_seeds_meta_data_is_the_network_seeds() {
    for platform in LinuxPlatform::ALL {
        let mut volume = Build::new(platform);
        volume.deb_source = DebSource::Volume;
        assert_eq!(
            volume.seed().meta_data,
            Build::new(platform).seed().meta_data,
            "{platform}"
        );
        assert_eq!(
            volume.seed().meta_data,
            include_str!("../golden/meta-data.yaml")
        );
    }
    assert_eq!(
        node(DebSource::Volume).seed().meta_data,
        node(DebSource::BootServer).seed().meta_data
    );
}
