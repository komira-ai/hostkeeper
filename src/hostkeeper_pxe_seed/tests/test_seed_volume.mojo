# =============================================================================
# test_seed_volume.mojo -- the seed of a seed volume (`DebSource.VOLUME`), the
# USB stick `pxe seed-image` writes for a server that cannot network boot: the
# network seed of the same machine but for the one late-command that puts the deb
# into the target, which copies it from the volume instead of fetching it from the
# boot server. Its golden is the network golden of the same node with that one
# line changed, and both are held to that here, line by line.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-seed/tests/seed/volume.rs (the_volume_seed_is_the_network_seed_but_the_deb_line,
# the_volume_deb_line_mounts_the_volume_by_its_label_and_copies_the_deb, the_volume_seeds_meta_data_is_the_network_seeds).
#
# Files read, staged from //crates/hostkeeper-pxe-seed:tests/golden under golden/: user-data-node.yaml,
# user-data-node-volume.yaml, meta-data.yaml.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_pxe_seed._text import lines
from hostkeeper_pxe_seed.inputs import InstallDisk, LinuxPlatform, SerialConsole
from hostkeeper_pxe_seed.layout import VOLUME_DEB, VOLUME_LABEL
from hostkeeper_pxe_seed.rig import Build, NODE_PARTITIONS, parameters, partitions, value_at
from hostkeeper_pxe_seed.seed import DebSource
from hostkeeper_pxe_seed.yaml_read import YamlScalar, yaml_scalars

comptime _VOLUME_DEB_COMMAND = "mkdir -p /run/hostkeeper-cidata && mount -o ro /dev/disk/by-label/CIDATA /run/hostkeeper-cidata && cp /run/hostkeeper-cidata/hostkeeper.deb /target/var/tmp/hostkeeper.deb && umount /run/hostkeeper-cidata"
"""The late-command of a volume seed, as the installer's shell reads it."""


def _golden(name: String) raises -> String:
    """The checked-in golden `name`."""
    with open(String("golden/", name), "r") as f:
        return f.read()


def _node(source: DebSource) raises -> Build:
    """The node of the network golden `user-data-node.yaml`: its install disk, serial console, extra partitions and
    kernel parameter, with the deb taken from `source`."""
    var build = Build(LinuxPlatform.X86_64)
    build.disk = InstallDisk.parse("serial=S4EV*")
    build.console = Optional[SerialConsole](SerialConsole.parse("ttyS1"))
    build.partitions = partitions(NODE_PARTITIONS())
    var words = List[String]()
    words.append("fuse.enable_uring=1")
    build.parameters = parameters(words)
    build.deb_source = source
    return build^


def _get(scalars: List[YamlScalar], key: String) raises -> String:
    """The value of the scalar at `key`; raises when there is none."""
    var found = value_at(scalars, key)
    if not found:
        raise Error(String("no scalar at ", key))
    return found.value()


def test_the_volume_seed_is_the_network_seed_but_the_deb_line() raises:
    """Proves the volume seed of the node is its golden, the network seed of the same inputs is the network golden, and the two goldens differ in exactly one line, line 96: the first late-command, the curl from the boot server in one and the copy from the volume in the other. Catches a volume seed that differs from the network seed anywhere but the deb's source (a mirror, a disk, a file, an account or a key lost or changed), and a volume seed that still fetches the deb over HTTP."""
    var network = _node(DebSource.BOOT_SERVER).seed()
    var volume = _node(DebSource.VOLUME).seed()
    assert_equal(network.user_data, _golden("user-data-node.yaml"))
    assert_equal(volume.user_data, _golden("user-data-node-volume.yaml"))
    var left = lines(network.user_data)
    var right = lines(volume.user_data)
    assert_equal(len(left), len(right), "the same number of lines")
    var differing = List[Int]()
    for i in range(len(left)):
        if left[i] != right[i]:
            differing.append(i + 1)
    assert_equal(len(differing), 1)
    assert_equal(differing[0], 96)
    assert_equal(
        left[95],
        "    - \"curl --fail --silent --show-error --output /target/var/tmp/hostkeeper.deb http://192.0.2.10/deb/hostkeeper_amd64.deb\"",
    )
    assert_equal(
        right[95],
        "    - \"mkdir -p /run/hostkeeper-cidata && mount -o ro /dev/disk/by-label/CIDATA /run/hostkeeper-cidata && cp /run/hostkeeper-cidata/hostkeeper.deb /target/var/tmp/hostkeeper.deb && umount /run/hostkeeper-cidata\"",
    )


def test_the_volume_deb_line_mounts_the_volume_by_its_label_and_copies_the_deb() raises:
    """Proves on each platform, read back as YAML, the volume seed's first late-command is the mount and copy, by the volume label and deb name of the layout; the second is the network seed's `dpkg -i`; the apt mirror still names the boot server's address; and no other value differs from the network seed's. Catches the deb copied from another label or file name than the ones `pxe seed-image` writes, the volume mounted writable, a command quoted so that YAML reads other text, and a volume seed whose arm64 seed differs from its network seed beyond that line."""
    assert_equal(
        String(_VOLUME_DEB_COMMAND),
        String(
            "mkdir -p /run/hostkeeper-cidata && mount -o ro /dev/disk/by-label/",
            VOLUME_LABEL,
            " /run/hostkeeper-cidata && cp /run/hostkeeper-cidata/",
            VOLUME_DEB,
            " /target/var/tmp/hostkeeper.deb && umount /run/hostkeeper-cidata",
        ),
    )
    var platforms = LinuxPlatform.ALL()
    for p in range(len(platforms)):
        var platform = platforms[p]
        var network = Build(platform)
        network.deb_source = DebSource.BOOT_SERVER
        var volume = Build(platform)
        volume.deb_source = DebSource.VOLUME
        var network_scalars = yaml_scalars(network.seed().user_data)
        var volume_scalars = yaml_scalars(volume.seed().user_data)
        var what = String(platform)
        assert_equal(_get(volume_scalars, ".autoinstall.late-commands[0]"), String(_VOLUME_DEB_COMMAND), what)
        assert_equal(
            _get(volume_scalars, ".autoinstall.late-commands[1]"),
            "curtin in-target -- dpkg -i /var/tmp/hostkeeper.deb",
            what,
        )
        assert_equal(
            _get(volume_scalars, ".autoinstall.apt.mirror-selection.primary[0].uri"),
            "http://192.0.2.10/no-mirror/",
            what,
        )
        assert_equal(len(network_scalars), len(volume_scalars), what)
        var changed = List[String]()
        for i in range(len(network_scalars)):
            if network_scalars[i] != volume_scalars[i]:
                changed.append(network_scalars[i].path.copy())
        assert_equal(len(changed), 1, what)
        assert_equal(changed[0], ".autoinstall.late-commands[0]", what)


def test_the_volume_seeds_meta_data_is_the_network_seeds() raises:
    """Proves the volume seed's `meta-data` is the network seed's, byte for byte, on each platform and for the node: the instance id is the host id's either way. Catches a volume seed whose instance id differs, which cloud-init would take for another machine."""
    var platforms = LinuxPlatform.ALL()
    for p in range(len(platforms)):
        var volume = Build(platforms[p])
        volume.deb_source = DebSource.VOLUME
        assert_equal(volume.seed().meta_data, Build(platforms[p]).seed().meta_data, String(platforms[p]))
        assert_equal(volume.seed().meta_data, _golden("meta-data.yaml"))
    assert_equal(
        _node(DebSource.VOLUME).seed().meta_data,
        _node(DebSource.BOOT_SERVER).seed().meta_data,
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
