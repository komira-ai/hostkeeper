# =============================================================================
# test_inputs.mojo -- the inputs of a seed, each checked when it is made: the
# daemon config by the daemon's own parser, the SSH keys file with any private
# key refused, the install disk, the serial console, the boot server, the
# platform, the ISO's name and the repository files. Every refusal is asserted
# by its whole message.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-seed/tests/inputs.rs (a_daemon_config_the_daemon_refuses_is_refused_with_its_error,
# a_private_key_in_the_keys_file_is_refused_without_its_text, a_keys_file_with_a_line_that_is_not_a_public_key_is_refused,
# every_key_type_is_read_and_written_in_one_form, install_disk_forms_and_refusals, serial_console_ports_and_refusals,
# a_boot_server_is_one_host_on_a_port, each_platform_names_its_own_files, an_iso_name_is_one_file_name_ending_in_iso,
# repository_files_are_plain_names_in_order).
# =============================================================================

from encoding import base64_encode
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import DaemonConfig, debug_str
from hostkeeper_pxe_seed.inputs import (
    BootServer,
    BootServerError,
    DaemonConfigText,
    InstallDisk,
    InstallDiskError,
    IsoName,
    IsoNameError,
    LinuxPlatform,
    MAX_REPOSITORY_FILES,
    RepositoryFile,
    RepositoryFiles,
    RepositoryFilesError,
    SerialConsole,
    SerialConsoleError,
    SocketAddrV4,
)
from hostkeeper_pxe_seed.keys import AuthorizedKeys, KEY_TYPES, KeysError
from hostkeeper_pxe_seed.layout import deb_path, initrd_path, iso_path, kernel_path
from hostkeeper_pxe_seed.rig import DAEMON_CONFIG, blob, key_line, repeat


def _bytes_of(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _daemon_error(text: String) raises -> String:
    """The text of the refusal `DaemonConfigText.parse` gives `text`; raises when it is accepted."""
    try:
        _ = DaemonConfigText.parse(text)
    except e:
        return String(e)
    raise Error(String("accepted: ", debug_str(text)))


def _daemon_parser_error(text: String) raises -> String:
    """The text of the refusal `DaemonConfig.parse` gives `text`; raises when it is accepted."""
    try:
        _ = DaemonConfig.parse(text)
    except e:
        return String(e)
    raise Error(String("accepted: ", debug_str(text)))


def test_a_daemon_config_the_daemon_refuses_is_refused_with_its_error() raises:
    """Proves a daemon config the daemon's parser refuses is refused with the parser's own error, and an accepted text is kept byte for byte. Catches a seed made from a daemon config the daemon would refuse at its first start, on every machine of the run."""
    var config = String(DAEMON_CONFIG)
    var refused = List[String]()
    refused.append(String())
    refused.append("coordinator = ")
    refused.append(config.replace("https://192.0.2.1:8443", "http://192.0.2.1:8443"))
    refused.append(config.replace("[bounds]", "[bounds]\nmax_package_bytes = 0"))
    refused.append(config.replace("[trusted_signers]", 'token = "x"\n[trusted_signers]'))
    refused.append(config.replace('refs          = ["refs/tags/*"]\n', ""))
    for i in range(len(refused)):
        var expected = _daemon_parser_error(refused[i])
        assert_equal(_daemon_error(refused[i]), expected, debug_str(refused[i]))
    var accepted = DaemonConfigText.parse(DAEMON_CONFIG)
    assert_equal(accepted.as_str(), String(DAEMON_CONFIG))


def _keys_error(text: String) raises -> KeysError:
    """The refusal `AuthorizedKeys.parse` gives `text`; raises when it is accepted."""
    try:
        _ = AuthorizedKeys.parse(text)
    except e:
        return e.copy()
    raise Error(String("accepted: ", debug_str(text)))


def test_a_private_key_in_the_keys_file_is_refused_without_its_text() raises:
    """Proves every private key form refuses the whole file, naming only the line, and the message holds no byte of the key. Catches a private key given by mistake reaching a seed, or its text reaching a log."""
    var public = key_line("ssh-ed25519", 1, "operator-laptop")
    var texts = List[String]()
    var lines = List[Int]()
    texts.append("-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAA\n")
    lines.append(1)
    texts.append(String(public, "\n-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASC\n"))
    lines.append(2)
    texts.append(String(public, "\n\n-----BEGIN RSA PRIVATE KEY-----\n"))
    lines.append(3)
    texts.append(String(public, "\n# a note\n-----BEGIN EC PRIVATE KEY-----\n"))
    lines.append(3)
    texts.append(String(public, "\nPuTTY-User-Key-File-3: ssh-ed25519\nPrivate-Lines: 1\n"))
    lines.append(2)
    # A private key after a line that is not a key is still named as a private key.
    texts.append("not a key\n-----BEGIN OPENSSH PRIVATE KEY-----\n")
    lines.append(2)
    for i in range(len(texts)):
        var error = _keys_error(texts[i])
        assert_equal(error.kind, KeysError.PRIVATE_KEY)
        assert_equal(error.line, lines[i])
        assert_equal(
            String(error),
            String(
                "the SSH keys file holds a private key at line ",
                lines[i],
                "; it must hold public keys only",
            ),
        )


def _b64(prefix: List[UInt8], text: String) -> String:
    """The base64 of `prefix` and the bytes of `text`."""
    var bytes = prefix.copy()
    bytes.extend(Span(text.as_bytes()))
    return base64_encode(Span(bytes))


def _expect_keys_error(text: String, kind: Int, line: Int) raises:
    """That `AuthorizedKeys.parse` refuses `text` as `kind` at `line`."""
    var error = _keys_error(text)
    assert_equal(error.kind, kind, debug_str(text))
    assert_equal(error.line, line, debug_str(text))


def test_a_keys_file_with_a_line_that_is_not_a_public_key_is_refused() raises:
    """Proves each line that is no public key is refused, naming its line and kind and never its text, with the whole message of each kind. Catches a keys file that would leave the operator account unreachable or carry a line that is not a public key."""
    var good = key_line("ssh-ed25519", 1, "")
    var ed_blob = blob("ssh-ed25519", 1)
    var three = List[UInt8]()
    three.append(UInt8(0))
    three.append(UInt8(0))
    three.append(UInt8(0))
    three.append(UInt8(11))
    var short = _b64(three, "ssh")
    var ones = List[UInt8]()
    for _ in range(4):
        ones.append(UInt8(255))
    var huge = _b64(ones, "ssh-ed25519")
    var cafe = String("caf", chr(0xE9))
    _expect_keys_error(String(good, "\nssh-ed25519\n"), KeysError.NOT_A_PUBLIC_KEY, 2)
    _expect_keys_error(String("ssh-dss ", blob("ssh-dss", 1), "\n"), KeysError.NOT_A_PUBLIC_KEY, 1)
    _expect_keys_error(String('from="192.0.2.0/24" ', good, "\n"), KeysError.NOT_A_PUBLIC_KEY, 1)
    _expect_keys_error(String("SSH-ED25519 ", ed_blob, "\n"), KeysError.NOT_A_PUBLIC_KEY, 1)
    _expect_keys_error("ssh-ed25519 not*base64\n", KeysError.BLOB, 1)
    _expect_keys_error(String("ssh-rsa ", ed_blob, "\n"), KeysError.BLOB, 1)
    _expect_keys_error("ssh-ed25519 AAAA\n", KeysError.BLOB, 1)
    # A length longer than the blob, and one that does not fit in it at all.
    _expect_keys_error(String("ssh-ed25519 ", short, "\n"), KeysError.BLOB, 1)
    _expect_keys_error(String("ssh-ed25519 ", huge, "\n"), KeysError.BLOB, 1)
    _expect_keys_error(String(good, " ", cafe, "\n"), KeysError.COMMENT, 1)
    _expect_keys_error(String(good, " a", chr(7), "b\n"), KeysError.COMMENT, 1)
    _expect_keys_error(String(), KeysError.EMPTY, 0)
    _expect_keys_error("\n# only a comment\n   \n", KeysError.EMPTY, 0)
    assert_equal(
        String(KeysError(KeysError.NOT_A_PUBLIC_KEY, 4)),
        "the SSH keys file's line 4 is not <type> <base64> [comment] with a known key type",
    )
    assert_equal(
        String(KeysError(KeysError.BLOB, 5)),
        "the SSH keys file's line 5 has a key blob that is not base64 of its key type",
    )
    assert_equal(
        String(KeysError(KeysError.COMMENT, 6)),
        "the SSH keys file's line 6 has a comment that is not printable ASCII",
    )
    assert_equal(String(KeysError(KeysError.EMPTY, 0)), "the SSH keys file holds no public key")


def test_every_key_type_is_read_and_written_in_one_form() raises:
    """Proves every key type `ssh-keygen` makes is read, and its white space and line's CR are written as single spaces. Catches a key type that is refused, and a comment's white space or a line's CR kept as it was written."""
    var types = KEY_TYPES()
    for i in range(len(types)):
        var kind = types[i].copy()
        var text = String("  ", kind, "\t", blob(kind, 7), "   two\twords \r\n")
        var keys = AuthorizedKeys.parse(text).keys()
        assert_equal(len(keys), 1, kind)
        assert_equal(keys[0], String(kind, " ", blob(kind, 7), " two words"))


def _disk(text: String) raises -> InstallDisk:
    """The disk `InstallDisk.parse` reads from `text`."""
    return InstallDisk.parse(text)


def _disk_error(text: String) raises -> InstallDiskError:
    """The refusal `InstallDisk.parse` gives `text`; raises when it is accepted."""
    try:
        _ = InstallDisk.parse(text)
    except e:
        return e.copy()
    raise Error(String("accepted: ", debug_str(text)))


def test_install_disk_forms_and_refusals() raises:
    """Proves each `--install-disk` form is read, each refusal is the right kind and the three messages are exact. Catches an `--install-disk` value that is read as a form it does not name, or a glob that would need quoting the seed does not do."""
    assert_true(InstallDisk() == InstallDisk(InstallDisk.SMALLEST_SSD, String()))
    assert_true(_disk("serial=S4EV*") == InstallDisk(InstallDisk.SERIAL, "S4EV*"))
    assert_true(_disk("model=Samsung SSD 980*") == InstallDisk(InstallDisk.MODEL, "Samsung SSD 980*"))
    assert_true(_disk("path=/dev/nvme0n1") == InstallDisk(InstallDisk.PATH, "/dev/nvme0n1"))
    assert_true(_disk("path=/dev/disk/by-id/nvme-*") == InstallDisk(InstallDisk.PATH, "/dev/disk/by-id/nvme-*"))
    assert_true(_disk("serial=a=b") == InstallDisk(InstallDisk.SERIAL, "a=b"))
    assert_true(
        _disk(String("serial=", repeat("x", 128))) == InstallDisk(InstallDisk.SERIAL, repeat("x", 128))
    )
    var refused = List[String]()
    var kinds = List[Int]()
    refused.append(String())
    kinds.append(InstallDiskError.FORM)
    refused.append("smallest")
    kinds.append(InstallDiskError.FORM)
    refused.append("vendor=Samsung")
    kinds.append(InstallDiskError.FORM)
    refused.append("Serial=S4EV")
    kinds.append(InstallDiskError.FORM)
    refused.append("serial=")
    kinds.append(InstallDiskError.GLOB)
    refused.append(String("serial=", repeat("x", 129)))
    kinds.append(InstallDiskError.GLOB)
    refused.append("serial= S4EV")
    kinds.append(InstallDiskError.GLOB)
    refused.append("serial=S4EV ")
    kinds.append(InstallDiskError.GLOB)
    refused.append('model=a"b')
    kinds.append(InstallDiskError.GLOB)
    refused.append("model=a\\b")
    kinds.append(InstallDiskError.GLOB)
    refused.append("model=a\tb")
    kinds.append(InstallDiskError.GLOB)
    refused.append(String("model=caf", chr(0xE9)))
    kinds.append(InstallDiskError.GLOB)
    refused.append("path=nvme0n1")
    kinds.append(InstallDiskError.NOT_DEV)
    refused.append("path=/devices/x")
    kinds.append(InstallDiskError.NOT_DEV)
    for i in range(len(refused)):
        assert_equal(_disk_error(refused[i]).kind, kinds[i], debug_str(refused[i]))
    assert_equal(
        String(InstallDiskError(InstallDiskError.FORM)),
        "--install-disk is not serial=<glob>, model=<glob> or path=<glob>",
    )
    assert_equal(
        String(InstallDiskError(InstallDiskError.GLOB)),
        "--install-disk's glob is not 1 to 128 printable ASCII characters without a quote or a backslash, and with no space at either end",
    )
    assert_equal(
        String(InstallDiskError(InstallDiskError.NOT_DEV)),
        "--install-disk path=<glob> does not start with /dev/",
    )


def _console_error(text: String) raises -> SerialConsoleError:
    """The refusal `SerialConsole.parse` gives `text`; raises when it is accepted."""
    try:
        _ = SerialConsole.parse(text)
    except e:
        return e.copy()
    raise Error(String("accepted: ", debug_str(text)))


def test_serial_console_ports_and_refusals() raises:
    """Proves ttyS and ttyAMA ports from 0 to 99 are read as written, every other name is refused, and the message is exact. Catches a serial console that names no device, or a port name that would not be the kernel's."""
    var good = List[String]()
    good.append("ttyS0")
    good.append("ttyS1")
    good.append("ttyS10")
    good.append("ttyS99")
    good.append("ttyAMA0")
    good.append("ttyAMA12")
    for i in range(len(good)):
        assert_equal(SerialConsole.parse(good[i]).as_str(), good[i])
    var bad = List[String]()
    bad.append(String())
    bad.append("ttyS")
    bad.append("ttyS100")
    bad.append("ttyS01")
    bad.append("ttyS-1")
    bad.append("ttyAMA")
    bad.append("ttyUSB0")
    bad.append("tty1")
    bad.append("TTYS0")
    for i in range(len(bad)):
        assert_true(_console_error(bad[i]) == SerialConsoleError(), bad[i])
    assert_equal(
        String(SerialConsoleError()),
        "--serial-console is not ttyS<n> or ttyAMA<n>, with n from 0 to 99",
    )


def _at(a: Int, b: Int, c: Int, d: Int, port: Int) -> SocketAddrV4:
    """The address a.b.c.d on `port`."""
    return SocketAddrV4(UInt8(a), UInt8(b), UInt8(c), UInt8(d), UInt16(port))


def _boot_error(address: SocketAddrV4) raises -> BootServerError:
    """The refusal `BootServer.new(...)` gives `address`; raises when it is accepted."""
    try:
        _ = BootServer.new(address)
    except e:
        return e.copy()
    raise Error(String("accepted: ", address))


def test_a_boot_server_is_one_host_on_a_port() raises:
    """Proves an address of one host on a port is a boot server and the unspecified, broadcast and multicast addresses and port 0 are refused with their exact messages. Catches a boot server address no bare machine can dial."""
    var server = BootServer.new(_at(192, 0, 2, 10, 8080))
    assert_true(server.address() == _at(192, 0, 2, 10, 8080))
    var texts = List[String]()
    texts.append("0.0.0.0")
    texts.append("255.255.255.255")
    texts.append(String(224, ".0.0.1"))
    var addresses = List[SocketAddrV4]()
    addresses.append(_at(0, 0, 0, 0, 80))
    addresses.append(_at(255, 255, 255, 255, 80))
    addresses.append(_at(224, 0, 0, 1, 80))
    for i in range(3):
        var error = _boot_error(addresses[i])
        assert_true(error == BootServerError.not_one_host(addresses[i].ip()))
        assert_equal(
            String(error), String("the boot server's address ", texts[i], " names no one host")
        )
    var zero = _boot_error(_at(192, 0, 2, 10, 0))
    assert_true(zero == BootServerError.port_zero())
    assert_equal(String(zero), "the boot server's HTTP port is 0")


def test_each_platform_names_its_own_files() raises:
    """Proves each platform names its release spelling, deb architecture, GRUB CPU and boot files, and only those two GRUB CPUs are read. Catches a platform whose names disagree between the menu, the deb and the boot set, or a GRUB CPU of another platform read as one of ours."""
    var platforms = LinuxPlatform.ALL()
    assert_equal(len(platforms), 2)
    assert_true(platforms[0] == LinuxPlatform.X86_64)
    assert_true(platforms[1] == LinuxPlatform.ARM64)
    var names = List[String]()
    names.append("linux-x86_64")
    names.append("amd64")
    names.append("x86_64")
    names.append("/vmlinuz-linux-x86_64")
    names.append("/initrd-linux-x86_64")
    names.append("/deb/hostkeeper_amd64.deb")
    names.append("linux-arm64")
    names.append("arm64")
    names.append("arm64")
    names.append("/vmlinuz-linux-arm64")
    names.append("/initrd-linux-arm64")
    names.append("/deb/hostkeeper_arm64.deb")
    for i in range(2):
        var platform = platforms[i]
        var want = i * 6
        assert_equal(platform.as_str(), names[want])
        assert_equal(platform.deb_arch(), names[want + 1])
        assert_equal(platform.grub_cpu(), names[want + 2])
        assert_equal(String(platform), names[want])
        var found = LinuxPlatform.from_grub_cpu(names[want + 2])
        assert_true(Bool(found) and found.value() == platform)
        assert_equal(kernel_path(platform), names[want + 3])
        assert_equal(initrd_path(platform), names[want + 4])
        assert_equal(deb_path(platform), names[want + 5])
    var cpus = List[String]()
    cpus.append(String())
    cpus.append("i386")
    cpus.append("arm")
    cpus.append("riscv64")
    cpus.append("x86-64")
    cpus.append("aarch64")
    cpus.append("ARM64")
    for i in range(len(cpus)):
        assert_false(Bool(LinuxPlatform.from_grub_cpu(cpus[i])), cpus[i])


def _iso_error(name: String) raises -> IsoNameError:
    """The refusal `IsoName.parse` gives `name`; raises when it is accepted."""
    try:
        _ = IsoName.parse(name)
    except e:
        return e.copy()
    raise Error(String("accepted: ", debug_str(name)))


def test_an_iso_name_is_one_file_name_ending_in_iso() raises:
    """Proves the served names of `netboot.json` are read and every name that is not one plain file name ending in .iso is refused. Catches an ISO name that would need quoting in a URL or a GRUB word, or that is not one file name."""
    var good = List[String]()
    good.append("ubuntu-26.04.1-live-server-amd64.iso")
    good.append("ubuntu-26.04.1-live-server-arm64.iso")
    good.append("a.iso")
    good.append("x_y+z.iso")
    good.append(String(repeat("a", 251), ".iso"))
    for i in range(len(good)):
        var iso = IsoName.parse(good[i])
        assert_equal(iso.as_str(), good[i])
        assert_equal(iso_path(iso), String("/", good[i]))
    var bad = List[String]()
    bad.append(String())
    bad.append(".iso")
    bad.append(".hidden.iso")
    bad.append("ubuntu.img")
    bad.append("ubuntu.ISO")
    bad.append("boot/ubuntu.iso")
    bad.append("../ubuntu.iso")
    bad.append("ubuntu live.iso")
    bad.append("ubuntu;x.iso")
    bad.append("ubuntu$x.iso")
    bad.append(String("caf", chr(0xE9), ".iso"))
    bad.append(String(repeat("a", 252), ".iso"))
    for i in range(len(bad)):
        assert_true(_iso_error(bad[i]) == IsoNameError(), debug_str(bad[i]))
    assert_equal(
        String(IsoNameError()),
        "the ISO's served name is not 1 to 255 of A-Za-z0-9._+-, not starting with a dot and ending in .iso",
    )


def _file(name: String) -> RepositoryFile:
    """A repository file named `name`, whose bytes are its name."""
    return RepositoryFile(name, _bytes_of(name))


def _files_error(files: List[RepositoryFile]) raises -> RepositoryFilesError:
    """The refusal `RepositoryFiles.new(...)` gives `files`; raises when they are accepted."""
    try:
        _ = RepositoryFiles.new(files)
    except e:
        return e.copy()
    raise Error("accepted")


def _one(name: String) -> List[RepositoryFile]:
    """The files of one file named `name`."""
    var files = List[RepositoryFile]()
    files.append(_file(name))
    return files^


def test_repository_files_are_plain_names_in_order() raises:
    """Proves each refusal of repository files is asserted by its whole message, the accepted files are in name order and their bytes are kept. Catches repository files that could leave the directory or collide."""
    assert_equal(String(_files_error(List[RepositoryFile]())), "there is no repository file")
    var bad = List[String]()
    bad.append(String())
    bad.append(".hidden")
    bad.append("a/b")
    bad.append("../x")
    bad.append("a b")
    bad.append('a"b')
    bad.append(repeat("a", 256))
    for i in range(len(bad)):
        assert_equal(
            String(_files_error(_one(bad[i]))),
            String(
                "the repository file name ",
                debug_str(bad[i]),
                " is not 1 to 255 of A-Za-z0-9._+-, not starting with a dot",
            ),
        )
    var twice = List[RepositoryFile]()
    twice.append(_file("a.gpg"))
    twice.append(_file("b.sources"))
    twice.append(_file("a.gpg"))
    assert_equal(String(_files_error(twice)), 'the repository file name "a.gpg" is given twice')
    var many = List[RepositoryFile]()
    for i in range(MAX_REPOSITORY_FILES + 1):
        many.append(_file(String("f", i)))
    assert_true(_files_error(many) == RepositoryFilesError.too_many(MAX_REPOSITORY_FILES + 1))
    assert_equal(String(_files_error(many)), "there are 65 repository files, over 64")
    var longest = repeat("a", 255)
    var given = List[RepositoryFile]()
    given.append(_file("z.sources"))
    given.append(_file(longest))
    given.append(_file("a+b_c-d.gpg"))
    var ok = RepositoryFiles.new(given).files()
    assert_equal(len(ok), 3)
    assert_equal(ok[0].name, "a+b_c-d.gpg")
    assert_equal(ok[1].name, longest)
    assert_equal(ok[2].name, "z.sources")
    assert_true(ok[2].bytes == _bytes_of("z.sources"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
