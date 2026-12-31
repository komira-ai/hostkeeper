# =============================================================================
# test_shapes.mojo -- the shapes the Rust derives and the Mojo structs write by
# hand: equality, inequality, ordering and the text each type writes, for every
# type of the package's public surface; and the golden directory itself, so a
# golden that is added or dropped without a test reading it is caught.
# =============================================================================

from std.os import listdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import IpAddr
from hostkeeper_enrollment.names import MacAddress
from hostkeeper_pxe_seed.inputs import (
    BootServer,
    BootServerError,
    DaemonConfigText,
    InstallDisk,
    InstallDiskError,
    IsoName,
    IsoNameError,
    LinuxPlatform,
    RepositoryFile,
    RepositoryFiles,
    RepositoryFilesError,
    SerialConsole,
    SerialConsoleError,
    SocketAddrV4,
)
from hostkeeper_pxe_seed.kernel import (
    KernelParameter,
    KernelParameterError,
    KernelParameters,
    KernelParametersError,
)
from hostkeeper_pxe_seed.keys import KEY_TYPES, KeysError
from hostkeeper_pxe_seed.layout import (
    MENU_DIR,
    NO_MIRROR_PATH,
    VOLUME_DEB,
    VOLUME_LABEL,
    seed_dir,
)
from hostkeeper_pxe_seed.menu import (
    LocalDiskReason,
    MenuChoice,
    MenuRequest,
    Mode,
)
from hostkeeper_pxe_seed.partitions import (
    ExtraPartition,
    ExtraPartitionError,
    ExtraPartitions,
    ExtraPartitionsError,
    Filesystem,
)
from hostkeeper_pxe_seed.rig import DAEMON_CONFIG, NODE_MAC, install, one_key, record, several_keys
from hostkeeper_pxe_seed.seed import DebSource, Seed
from hostkeeper_wire import HostId


def _byte(value: Int) -> List[UInt8]:
    """A list of the one byte `value`."""
    var out = List[UInt8]()
    out.append(UInt8(value))
    return out^


def _same[T: Equatable & Copyable & Movable](a: T, b: T, other: T) raises:
    """That `a` equals `b` and differs from `other`, by both operators."""
    assert_true(a == b)
    assert_false(a != b)
    assert_true(a != other)
    assert_false(a == other)


def test_the_golden_directory_holds_exactly_the_goldens_the_tests_read() raises:
    """Proves the golden directory holds the twenty goldens the tests of this package read and no other file. Catches a golden added with no test that reads it, which would be a file no test holds to anything, and one dropped, which would make a test pass on nothing."""
    var names = listdir("golden")
    var want = List[String]()
    want.append("grub.cfg")
    want.append("install-arm64.cfg")
    want.append("install-x86_64-port-8080.cfg")
    want.append("install-x86_64.cfg")
    want.append("local-disk.cfg")
    want.append("meta-data.yaml")
    want.append("user-data-arm64.yaml")
    want.append("user-data-disk-model.yaml")
    want.append("user-data-disk-path.yaml")
    want.append("user-data-disk-serial.yaml")
    want.append("user-data-extra-partitions.yaml")
    want.append("user-data-kernel-parameters.yaml")
    want.append("user-data-node-volume.yaml")
    want.append("user-data-node.yaml")
    want.append("user-data-port-8080.yaml")
    want.append("user-data-repositories.yaml")
    want.append("user-data-serial-console-arm64.yaml")
    want.append("user-data-serial-console.yaml")
    want.append("user-data-several-keys.yaml")
    want.append("user-data-x86_64.yaml")
    assert_equal(len(names), len(want), "the number of goldens")
    for i in range(len(want)):
        var found = False
        for j in range(len(names)):
            if names[j] == want[i]:
                found = True
        assert_true(found, String("missing golden ", want[i]))


def test_the_platform_writes_and_orders_itself() raises:
    """Proves a platform writes its release spelling, orders x86_64 before arm64, and equals only itself. Catches an ordering that is not the Rust derive's, which `BTreeMap` keys of platforms would carry into every listing."""
    _same(LinuxPlatform.X86_64, LinuxPlatform.X86_64, LinuxPlatform.ARM64)
    assert_true(LinuxPlatform.X86_64 < LinuxPlatform.ARM64)
    assert_false(LinuxPlatform.ARM64 < LinuxPlatform.X86_64)
    assert_false(LinuxPlatform.X86_64 < LinuxPlatform.X86_64)
    assert_equal(String(LinuxPlatform.X86_64), "linux-x86_64")
    assert_equal(String(LinuxPlatform.ARM64), "linux-arm64")


def test_the_boot_server_and_its_address_read_and_write() raises:
    """Proves an IPv4 address and a port are an address that writes as `a.b.c.d:port`, the address of an IPv4 `IpAddr` is made and that of an IPv6 one is not, and the authority, URL and GRUB device name the port only when it is not 80. Catches a port 80 written into every URL, and a port dropped from the ones that need it."""
    var a = SocketAddrV4(UInt8(192), UInt8(0), UInt8(2), UInt8(10), UInt16(8080))
    var b = SocketAddrV4(UInt8(192), UInt8(0), UInt8(2), UInt8(10), UInt16(8080))
    var other_port = SocketAddrV4(UInt8(192), UInt8(0), UInt8(2), UInt8(10), UInt16(80))
    var other_host = SocketAddrV4(UInt8(192), UInt8(0), UInt8(2), UInt8(11), UInt16(8080))
    _same(a, b, other_port)
    assert_true(a != other_host)
    assert_equal(String(a), "192.0.2.10:8080")
    var made = SocketAddrV4.from_ip(IpAddr.v4(UInt8(10), UInt8(1), UInt8(2), UInt8(3)), UInt16(9))
    assert_true(made.value() == SocketAddrV4(UInt8(10), UInt8(1), UInt8(2), UInt8(3), UInt16(9)))
    var segments = List[UInt16]()
    for _ in range(8):
        segments.append(UInt16(1))
    assert_false(Bool(SocketAddrV4.from_ip(IpAddr.v6(segments), UInt16(9))))
    var plain = BootServer.new(other_port)
    var odd = BootServer.new(a)
    _same(plain, BootServer.new(other_port), odd)
    assert_equal(plain.authority(), "192.0.2.10")
    assert_equal(odd.authority(), "192.0.2.10:8080")
    assert_equal(plain.url("/x"), "http://192.0.2.10/x")
    assert_equal(odd.url("/x"), "http://192.0.2.10:8080/x")
    assert_equal(odd.grub_device(), "(http,192.0.2.10:8080)")
    assert_equal(String(odd), "192.0.2.10:8080")
    assert_true(odd.address() == a)
    var zero = SocketAddrV4(UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt16(0))
    _same(BootServerError.port_zero(), BootServerError.port_zero(), BootServerError.not_one_host(zero.ip()))
    assert_equal(String(BootServerError.not_one_host(zero.ip())), "the boot server's address 0.0.0.0 names no one host")


def test_the_inputs_compare_and_write_themselves() raises:
    """Proves the ISO name, the install disk, the serial console, the daemon config text and the repository files each equal themselves, differ from another value, and write the text they were made from. Catches an equality that compares nothing, or a text written other than the one read."""
    var iso = IsoName.parse("a.iso")
    _same(iso, IsoName.parse("a.iso"), IsoName.parse("b.iso"))
    assert_equal(String(iso), "a.iso")
    assert_true(IsoNameError() == IsoNameError())
    assert_false(IsoNameError() != IsoNameError())
    var disks = List[InstallDisk]()
    disks.append(InstallDisk())
    disks.append(InstallDisk.parse("serial=S1"))
    disks.append(InstallDisk.parse("model=M1"))
    disks.append(InstallDisk.parse("path=/dev/sda"))
    var texts = List[String]()
    texts.append("smallest-ssd")
    texts.append("serial=S1")
    texts.append("model=M1")
    texts.append("path=/dev/sda")
    for i in range(len(disks)):
        assert_equal(String(disks[i]), texts[i])
        assert_true(disks[i] == disks[i])
        assert_true(disks[i] != disks[(i + 1) % len(disks)])
    assert_true(InstallDisk.parse("serial=S1") != InstallDisk.parse("serial=S2"))
    _same(InstallDiskError(InstallDiskError.FORM), InstallDiskError(InstallDiskError.FORM), InstallDiskError(InstallDiskError.GLOB))
    var console = SerialConsole.parse("ttyS1")
    _same(console, SerialConsole.parse("ttyS1"), SerialConsole.parse("ttyS2"))
    assert_equal(String(console), "ttyS1")
    assert_equal(console.port().getty_drop_in_path(), "/etc/systemd/system/serial-getty@ttyS1.service.d/99_hostkeeper.conf")
    assert_true(SerialConsoleError() == SerialConsoleError())
    assert_false(SerialConsoleError() != SerialConsoleError())
    var config = DaemonConfigText.parse(DAEMON_CONFIG)
    assert_true(config == DaemonConfigText.parse(DAEMON_CONFIG))
    assert_equal(String(config), String(DAEMON_CONFIG))
    var file = RepositoryFile("a", _byte(1))
    _same(file, RepositoryFile("a", _byte(1)), RepositoryFile("a", _byte(2)))
    assert_true(file != RepositoryFile("b", _byte(1)))
    var files = List[RepositoryFile]()
    files.append(file.copy())
    var file_set = RepositoryFiles.new(files)
    var more = files.copy()
    more.append(RepositoryFile("b", List[UInt8]()))
    _same(file_set, RepositoryFiles.new(files), RepositoryFiles.new(more))
    var errors = List[RepositoryFilesError]()
    errors.append(RepositoryFilesError.empty())
    errors.append(RepositoryFilesError.too_many(65))
    errors.append(RepositoryFilesError.bad_name("x y"))
    errors.append(RepositoryFilesError.duplicate("x"))
    for i in range(len(errors)):
        assert_true(errors[i] == errors[i])
        assert_true(errors[i] != errors[(i + 1) % len(errors)])
    assert_true(RepositoryFilesError.too_many(65) != RepositoryFilesError.too_many(66))
    assert_true(RepositoryFilesError.bad_name("x") != RepositoryFilesError.bad_name("y"))
    assert_equal(String(RepositoryFilesError.duplicate("x")), 'the repository file name "x" is given twice')


def test_the_keys_the_kernel_words_and_the_partitions_compare_and_write_themselves() raises:
    """Proves the keys, their refusals, the kernel words and the partitions each equal themselves, differ from another value and write the text they were made from. Catches an equality that ignores a field, and a text written other than the one read."""
    _same(one_key(), one_key(), several_keys())
    assert_true(len(KEY_TYPES()) > 0)
    _same(KeysError(KeysError.BLOB, 1), KeysError(KeysError.BLOB, 1), KeysError(KeysError.BLOB, 2))
    assert_true(KeysError(KeysError.BLOB, 1) != KeysError(KeysError.COMMENT, 1))
    assert_equal(
        String(KeysError(KeysError.PRIVATE_KEY, 3)),
        "the SSH keys file holds a private key at line 3; it must hold public keys only",
    )
    var word = KernelParameter.parse("a=1")
    _same(word, KernelParameter.parse("a=1"), KernelParameter.parse("a=2"))
    assert_equal(String(word), "a=1")
    assert_true(KernelParameterError() == KernelParameterError())
    assert_false(KernelParameterError() != KernelParameterError())
    var words = List[KernelParameter]()
    words.append(word.copy())
    _same(KernelParameters.new(words), KernelParameters.new(words), KernelParameters())
    _same(KernelParametersError.too_many(33), KernelParametersError.too_many(33), KernelParametersError.too_many(34))
    assert_true(KernelParametersError.too_many(33) != KernelParametersError.duplicate("a"))
    assert_true(KernelParametersError.duplicate("a") != KernelParametersError.duplicate("b"))
    assert_equal(String(KernelParametersError.duplicate("a")), "--kernel-parameter's name a is given twice")
    _same(Filesystem.XFS, Filesystem.XFS, Filesystem.EXT4)
    assert_equal(String(Filesystem.EXT4), "ext4")
    var plain = ExtraPartition.parse("a:1GiB:xfs:/a")
    var with_options = ExtraPartition.parse("a:1GiB:xfs:/a:noatime")
    _same(plain, ExtraPartition.parse("a:1GiB:xfs:/a"), with_options)
    assert_true(plain != ExtraPartition.parse("b:1GiB:xfs:/a"))
    assert_true(plain != ExtraPartition.parse("a:2GiB:xfs:/a"))
    assert_true(plain != ExtraPartition.parse("a:1GiB:ext4:/a"))
    assert_true(plain != ExtraPartition.parse("a:1GiB:xfs:/b"))
    assert_equal(String(plain), "a:1073741824:xfs:/a")
    assert_equal(String(with_options), "a:1073741824:xfs:/a:noatime")
    _same(ExtraPartitionError(ExtraPartitionError.FORM), ExtraPartitionError(ExtraPartitionError.FORM), ExtraPartitionError(ExtraPartitionError.LABEL))
    assert_true(ExtraPartitionError.boot("/boot") != ExtraPartitionError.boot("/boot/efi"))
    var parts = List[ExtraPartition]()
    parts.append(plain.copy())
    _same(ExtraPartitions.new(parts), ExtraPartitions.new(parts), ExtraPartitions())
    _same(ExtraPartitionsError.too_many(17), ExtraPartitionsError.too_many(17), ExtraPartitionsError.too_many(18))
    assert_true(ExtraPartitionsError.duplicate_label("a") != ExtraPartitionsError.duplicate_mount_point("a"))
    assert_true(ExtraPartitionsError.duplicate_label("a") != ExtraPartitionsError.duplicate_label("b"))
    assert_equal(String(ExtraPartitionsError.duplicate_mount_point("/a")), "--extra-partition's mount point /a is given twice")


def test_the_menu_types_compare_and_write_themselves() raises:
    """Proves the mode, the request, the install, the reasons and the choices each equal themselves, differ from another value and write the text a log line holds. Catches a log line that names no machine, and an equality that ignores a field."""
    _same(Mode.PROXY, Mode.PROXY, Mode.ROUTER)
    assert_equal(String(Mode.PROXY), "proxy")
    assert_equal(String(Mode.ROUTER), "router")
    _same(MenuRequest("x86_64", "m"), MenuRequest("x86_64", "m"), MenuRequest("arm64", "m"))
    assert_true(MenuRequest("x86_64", "m") != MenuRequest("x86_64", "n"))
    assert_equal(String(MenuRequest("x86_64", "m")), String(MENU_DIR, "/x86_64/m"))
    var node = record("node-a", Optional[String](), Optional[LinuxPlatform](LinuxPlatform.X86_64))
    var other = record("node-b", Optional[String]("role"), Optional[LinuxPlatform]())
    _same(node, node.copy(), other)
    assert_true(node != record("node-a", Optional[String]("role"), Optional[LinuxPlatform](LinuxPlatform.X86_64)))
    assert_true(node != record("node-a", Optional[String](), Optional[LinuxPlatform](LinuxPlatform.ARM64)))
    var chosen = install(node, LinuxPlatform.X86_64)
    var chosen_other = install(other, LinuxPlatform.ARM64)
    _same(chosen, install(node, LinuxPlatform.X86_64), chosen_other)
    assert_equal(String(chosen), String("install linux-x86_64 on ", NODE_MAC, " as host node-a"))
    var mac = MacAddress.parse(NODE_MAC)
    var host = HostId.parse("node-a")
    var reasons = List[LocalDiskReason]()
    reasons.append(LocalDiskReason.malformed_mac())
    reasons.append(LocalDiskReason.unknown_cpu(mac))
    reasons.append(LocalDiskReason.not_in_answer_set(mac))
    reasons.append(LocalDiskReason.platform_disagrees(mac, host, LinuxPlatform.X86_64, LinuxPlatform.ARM64))
    reasons.append(LocalDiskReason.no_platform(mac, host))
    for i in range(len(reasons)):
        assert_true(reasons[i] == reasons[i].copy())
        assert_true(reasons[i] != reasons[(i + 1) % len(reasons)])
    var mac_two = MacAddress.parse("52:54:00:12:34:57")
    assert_true(LocalDiskReason.not_in_answer_set(mac) != LocalDiskReason.not_in_answer_set(mac_two))
    assert_true(
        LocalDiskReason.platform_disagrees(mac, host, LinuxPlatform.X86_64, LinuxPlatform.ARM64)
        != LocalDiskReason.platform_disagrees(mac, host, LinuxPlatform.ARM64, LinuxPlatform.X86_64)
    )
    assert_true(
        LocalDiskReason.platform_disagrees(mac, host, LinuxPlatform.X86_64, LinuxPlatform.ARM64)
        != LocalDiskReason.platform_disagrees(mac, host, LinuxPlatform.X86_64, LinuxPlatform.X86_64)
    )
    assert_true(LocalDiskReason.no_platform(mac, host) != LocalDiskReason.no_platform(mac, HostId.parse("node-b")))
    var install_choice = MenuChoice.for_install(chosen)
    var disk_choice = MenuChoice.local_disk(reasons[2])
    _same(install_choice, MenuChoice.for_install(chosen), disk_choice)
    assert_true(disk_choice != MenuChoice.local_disk(reasons[1]))
    assert_true(install_choice.is_install())
    assert_false(disk_choice.is_install())
    assert_equal(String(install_choice), String(chosen))
    assert_equal(String(disk_choice), String("local disk: ", NODE_MAC, ": not in the answer set"))
    assert_true(chosen.mac() == mac)
    assert_true(chosen.record() == node)


def test_the_seed_types_compare_and_write_themselves() raises:
    """Proves the seed source and the seed each equal themselves, differ from another value and write the name a log line holds, and the layout names its paths. Catches a seed volume that is told from the network seed by nothing but its position."""
    _same(DebSource.BOOT_SERVER, DebSource.BOOT_SERVER, DebSource.VOLUME)
    assert_equal(String(DebSource.BOOT_SERVER), "boot server")
    assert_equal(String(DebSource.VOLUME), "volume")
    _same(Seed("u", "m"), Seed("u", "m"), Seed("u", "n"))
    assert_true(Seed("u", "m") != Seed("v", "m"))
    var mac = MacAddress.parse(NODE_MAC)
    assert_equal(seed_dir(mac), String("/seed/", NODE_MAC, "/"))
    assert_equal(String(MENU_DIR), "hostkeeper")
    assert_equal(String(NO_MIRROR_PATH), "/no-mirror/")
    assert_equal(String(VOLUME_LABEL), "CIDATA")
    assert_equal(String(VOLUME_DEB), "hostkeeper.deb")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
