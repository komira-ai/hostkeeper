# =============================================================================
# test_tftp_request.mojo -- TFTP read requests: only names of the set are served, and `hostkeeper/boot.efi` is the shim of the
# reader's platform.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-packets/tests/packets/tftp_request.rs (names_of_the_set_are_served,
# a_single_leading_slash_names_the_root_of_the_served_tree, every_other_request_is_refused_with_its_error,
# the_mode_is_matched_without_case, each_error_packet_is_exact, a_malformed_request_is_refused_by_name,
# blksize_and_tsize_are_taken_and_every_other_option_left_out, boot_efi_is_the_shim_of_the_learned_architecture,
# boot_efi_falls_back_on_the_record_and_is_refused_otherwise, boot_efi_reads_only_the_lease_it_is_given,
# a_set_refuses_a_name_no_request_could_read, the_empty_set_serves_nothing). The twenty-one refusals, the thirteen malformed
# requests and the fifteen option cases are the Rust tables, in their order. No file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_wire import Platform

from hostkeeper_pxe_packets.arch import BootSets, ClientArch
from hostkeeper_pxe_packets.dhcp_learn import Lease
from hostkeeper_pxe_packets.ipv4 import Ipv4
from hostkeeper_pxe_packets.mac_map import RecordPlatforms
from hostkeeper_pxe_packets.testkit import (
    assert_bytes,
    bs,
    cat,
    both_sets,
    enrolled,
    offered,
    recorded,
    text,
)
from hostkeeper_pxe_packets.tftp import FileSet, NameError, Target, TftpRead, on_request
from hostkeeper_pxe_packets.tftp_packet import (
    MAX_BLKSIZE,
    MAX_REQUEST,
    ErrorCode,
    TftpError,
    TftpOptions,
    parse_request,
)
from hostkeeper_pxe_packets.tftp_refused import BOOT_EFI, Refused


def _strs(*items: String) -> List[String]:
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


def _request(opcode: Int, name: List[UInt8], mode: String, options: List[String]) -> List[UInt8]:
    """A request of `opcode` for `name` in `mode`, with `options` as name and value pairs, flat."""
    var out = bs(opcode // 256, opcode % 256)
    out.extend(name.copy())
    out.append(0)
    out.extend(text(mode))
    out.append(0)
    for i in range(len(options)):
        out.extend(text(options[i]))
        out.append(0)
    return out^


def _rrq(name: String) -> List[UInt8]:
    return _request(1, text(name), "octet", List[String]())


def _files() raises -> FileSet:
    """The served set of the tests: both boot loaders of each platform, the fixed `grub.cfg`, and the generated menus under
    `grub/menu`."""
    var files = FileSet()
    files.add_file("hostkeeper/shimx64.efi")
    files.add_file("hostkeeper/grubx64.efi")
    files.add_file("hostkeeper/shimaa64.efi")
    files.add_file("hostkeeper/grubaa64.efi")
    files.add_file("grub/grub.cfg")
    files.add_generated_dir("grub/menu")
    return files^


def _read(bytes: List[UInt8]) raises -> TftpRead:
    """What a read request reads, with no lease and no records."""
    return on_request(bytes, _files(), Optional[Lease](), RecordPlatforms(), both_sets())


def _refusal(bytes: List[UInt8]) raises -> Refused:
    """The refusal of a request that is refused (no lease, no records)."""
    var files = _files()
    var boot = both_sets()
    try:
        _ = on_request(bytes, files, Optional[Lease](), RecordPlatforms(), boot)
    except e:
        return e.copy()
    raise Error("the request was read")


def _target(name: String) raises -> Target:
    return _read(_rrq(name)).target.copy()


def _generated(dir: String, name: String) -> Target:
    return Target.generated(dir, name)


def test_names_of_the_set_are_served() raises:
    """Proves a file of the set is served by its name, and a name directly under a generated directory is a generated name,
    for a MAC and for text that is not a MAC alike. Catches a name of the set refused, and a bad MAC refused by the TFTP layer
    where the generator gives it the local-disk menu."""
    var names = _strs("hostkeeper/shimx64.efi", "hostkeeper/grubaa64.efi", "grub/grub.cfg")
    for i in range(len(names)):
        assert_equal(_target(names[i]), Target.file(names[i]), names[i])
    assert_equal(
        _target("grub/menu/0c:c4:7a:1f:ab:02"), _generated("grub/menu", "0c:c4:7a:1f:ab:02")
    )
    assert_equal(
        _target("grub/menu/not-a-mac"),
        _generated("grub/menu", "not-a-mac"),
        "the generator, not the TFTP layer, gives a bad MAC its local-disk menu",
    )


def test_a_single_leading_slash_names_the_root_of_the_served_tree() raises:
    """Proves one leading `/` names the root of the served tree: GRUB asks for `/grub/grub.cfg`. Catches GRUB's request
    for its configuration refused."""
    assert_equal(_target("/grub/grub.cfg"), Target.file("grub/grub.cfg"))
    assert_equal(
        _target("/grub/menu/0c:c4:7a:1f:ab:02"), _generated("grub/menu", "0c:c4:7a:1f:ab:02")
    )


struct _Refusal(Copyable, Movable):
    var what: String
    var bytes: List[UInt8]
    var refused: Refused
    var code: ErrorCode

    def __init__(out self, what: String, var bytes: List[UInt8], var refused: Refused, code: ErrorCode):
        self.what = what.copy()
        self.bytes = bytes^
        self.refused = refused^
        self.code = code


def _refusals() raises -> List[_Refusal]:
    var no_options = List[String]()
    var cases = List[_Refusal]()
    cases.append(
        _Refusal(
            "a write request",
            _request(2, text("grub/grub.cfg"), "octet", no_options),
            Refused.write_request("grub/grub.cfg"),
            ErrorCode.ACCESS_VIOLATION,
        )
    )
    cases.append(
        _Refusal(
            "a write request for boot.efi",
            _request(2, text(BOOT_EFI), "octet", no_options),
            Refused.write_request(BOOT_EFI),
            ErrorCode.ACCESS_VIOLATION,
        )
    )
    cases.append(
        _Refusal(
            "an absolute host path", _rrq("/etc/passwd"), Refused.unknown("/etc/passwd"), ErrorCode.FILE_NOT_FOUND
        )
    )
    cases.append(
        _Refusal(
            "a doubled leading slash",
            _rrq("//grub/grub.cfg"),
            Refused.unsafe_name("//grub/grub.cfg"),
            ErrorCode.ACCESS_VIOLATION,
        )
    )
    cases.append(
        _Refusal(
            "a `..` out of the tree",
            _rrq("../etc/passwd"),
            Refused.unsafe_name("../etc/passwd"),
            ErrorCode.ACCESS_VIOLATION,
        )
    )
    cases.append(
        _Refusal(
            "a `..` inside a served path",
            _rrq("hostkeeper/../grub/grub.cfg"),
            Refused.unsafe_name("hostkeeper/../grub/grub.cfg"),
            ErrorCode.ACCESS_VIOLATION,
        )
    )
    cases.append(
        _Refusal(
            "a `..` after the leading slash",
            _rrq("/../grub/grub.cfg"),
            Refused.unsafe_name("/../grub/grub.cfg"),
            ErrorCode.ACCESS_VIOLATION,
        )
    )
    cases.append(
        _Refusal(
            "a `..` as the generated name",
            _rrq("grub/menu/.."),
            Refused.unsafe_name("grub/menu/.."),
            ErrorCode.ACCESS_VIOLATION,
        )
    )
    cases.append(
        _Refusal(
            "a `.` component",
            _rrq("grub/./grub.cfg"),
            Refused.unsafe_name("grub/./grub.cfg"),
            ErrorCode.ACCESS_VIOLATION,
        )
    )
    cases.append(
        _Refusal(
            "an empty component",
            _rrq("grub//grub.cfg"),
            Refused.unsafe_name("grub//grub.cfg"),
            ErrorCode.ACCESS_VIOLATION,
        )
    )
    cases.append(
        _Refusal(
            "a trailing slash", _rrq("grub/menu/"), Refused.unsafe_name("grub/menu/"), ErrorCode.ACCESS_VIOLATION
        )
    )
    cases.append(
        _Refusal(
            "a backslash",
            _rrq("grub\\grub.cfg"),
            Refused.unsafe_name("grub\\grub.cfg"),
            ErrorCode.ACCESS_VIOLATION,
        )
    )
    cases.append(
        _Refusal(
            "a space",
            _rrq("grub/grub .cfg"),
            Refused.unsafe_name("grub/grub .cfg"),
            ErrorCode.ACCESS_VIOLATION,
        )
    )
    cases.append(_Refusal("an empty name", _rrq(""), Refused.unsafe_name(String()), ErrorCode.ACCESS_VIOLATION))
    cases.append(_Refusal("the root alone", _rrq("/"), Refused.unsafe_name("/"), ErrorCode.ACCESS_VIOLATION))
    cases.append(
        _Refusal(
            "a name that is not ASCII",
            _request(1, text("grub/gr" + chr(0xFC) + "b.cfg"), "octet", no_options),
            Refused.malformed(TftpError.not_text()),
            ErrorCode.ILLEGAL_OPERATION,
        )
    )
    cases.append(
        _Refusal(
            "an unknown name",
            _rrq("hostkeeper/grubia32.efi"),
            Refused.unknown("hostkeeper/grubia32.efi"),
            ErrorCode.FILE_NOT_FOUND,
        )
    )
    cases.append(
        _Refusal(
            "a generated directory itself",
            _rrq("grub/menu"),
            Refused.unknown("grub/menu"),
            ErrorCode.FILE_NOT_FOUND,
        )
    )
    cases.append(
        _Refusal(
            "a name below a generated name",
            _rrq("grub/menu/a/b"),
            Refused.unknown("grub/menu/a/b"),
            ErrorCode.FILE_NOT_FOUND,
        )
    )
    cases.append(
        _Refusal(
            "netascii mode",
            _request(1, text("grub/grub.cfg"), "netascii", no_options),
            Refused.bad_mode("netascii"),
            ErrorCode.NOT_DEFINED,
        )
    )
    cases.append(
        _Refusal(
            "mail mode",
            _request(1, text("grub/grub.cfg"), "mail", no_options),
            Refused.bad_mode("mail"),
            ErrorCode.NOT_DEFINED,
        )
    )
    return cases^


def test_every_other_request_is_refused_with_its_error() raises:
    """Proves a write request (even for a served name), a path with `..`, an absolute path, an unknown name and every other
    name that could leave the tree are refused, each with its own reason, its TFTP error code, and the ERROR packet
    of opcode 5, the code, its message and a NUL. Catches a server that writes, or that reads a host file through `..` or an
    absolute path."""
    var cases = _refusals()
    assert_equal(len(cases), 21)
    for i in range(len(cases)):
        var what = cases[i].what.copy()
        var got = _refusal(cases[i].bytes)
        assert_equal(got, cases[i].refused, what)
        assert_equal(cases[i].refused.code(), cases[i].code, what)
        var packet = bs(0, 5, cases[i].code.value() // 256, cases[i].code.value() % 256)
        packet.extend(text(cases[i].code.message()))
        packet.append(0)
        assert_bytes(cases[i].refused.packet(), packet, what)


def test_the_mode_is_matched_without_case() raises:
    """Proves the mode is matched without case: `OCTET` is octet. Catches a client that sends its mode in capitals refused."""
    var bytes = _request(1, text("grub/grub.cfg"), "OCTET", List[String]())
    assert_equal(_read(bytes).target, Target.file("grub/grub.cfg"))


def test_each_error_packet_is_exact() raises:
    """Proves each ERROR packet is, byte for byte, opcode 5, the code, its message and a NUL. Catches a message with a
    different text, or a code written in the wrong byte."""
    var codes = List[ErrorCode]()
    codes.append(ErrorCode.NOT_DEFINED)
    codes.append(ErrorCode.FILE_NOT_FOUND)
    codes.append(ErrorCode.ACCESS_VIOLATION)
    codes.append(ErrorCode.ILLEGAL_OPERATION)
    codes.append(ErrorCode.UNKNOWN_TID)
    var values = bs(0, 1, 2, 4, 5)
    var messages = _strs(
        "not served", "file not found", "access violation", "illegal TFTP operation", "unknown transfer ID"
    )
    for i in range(5):
        var want = bs(0, 5, 0, Int(values[i]))
        want.extend(text(messages[i]))
        want.append(0)
        assert_bytes(codes[i].packet(), want, String(codes[i]))


def _parse_error(bytes: List[UInt8]) raises -> TftpError:
    """The error `parse_request` refuses `bytes` with."""
    try:
        _ = parse_request(bytes)
    except e:
        return e.copy()
    raise Error("the request was read")


def _malformed(what: String, bytes: List[UInt8], error: TftpError) raises:
    assert_equal(_parse_error(bytes), error, what)
    assert_equal(_refusal(bytes), Refused.malformed(error), what)


def test_a_malformed_request_is_refused_by_name() raises:
    """Proves a request of exactly `MAX_REQUEST` bytes is read, and each of thirteen requests that are not well formed is
    refused by name with illegal operation, by the reader and by `on_request`. Catches a bound off by one, and a datagram
    that is not a request, has an unterminated or non-text field, or names an option badly, that is read."""
    var oversized = _request(1, List[UInt8](length=MAX_REQUEST, fill=97), "octet", List[String]())
    var at_bound = _request(1, text("grub/grub.cfg"), "octet", List[String]())
    var fill = MAX_REQUEST - len(at_bound) - 2
    at_bound.extend(List[UInt8](length=fill // 2, fill=120))
    at_bound.append(0)
    at_bound.extend(List[UInt8](length=fill - fill // 2, fill=121))
    at_bound.append(0)
    assert_equal(len(at_bound), MAX_REQUEST)
    _ = _read(at_bound)
    _malformed("an empty datagram", List[UInt8](), TftpError.truncated(0))
    _malformed("one byte", bs(0), TftpError.truncated(1))
    _malformed("an opcode alone", bs(0, 1), TftpError.unterminated())
    _malformed("an oversized request", oversized, TftpError.oversized(len(oversized)))
    _malformed("an ACK on the server port", bs(0, 4, 0, 1), TftpError.not_request(4))
    _malformed("a DATA on the server port", bs(0, 3, 0, 1, 7), TftpError.not_request(3))
    _malformed("an OACK on the server port", bs(0, 6, 0), TftpError.not_request(6))
    _malformed("a name with no NUL", cat(bs(0, 1), text("grub/grub.cfg")), TftpError.unterminated())
    _malformed(
        "a mode with no NUL",
        cat(cat(bs(0, 1), text("grub/grub.cfg")), cat(bs(0), text("octet"))),
        TftpError.unterminated(),
    )
    _malformed("no mode", cat(cat(bs(0, 1), text("grub/grub.cfg")), bs(0)), TftpError.truncated(16))
    _malformed(
        "an option with no value",
        cat(cat(bs(0, 1), text("grub/grub.cfg")), cat(cat(bs(0), text("octet")), cat(bs(0), cat(text("blksize"), bs(0))))),
        TftpError.no_value("blksize"),
    )
    _malformed(
        "an option named twice",
        _request(1, text("grub/grub.cfg"), "octet", _strs("blksize", "512", "BLKSIZE", "1024")),
        TftpError.duplicate_option("blksize"),
    )
    _malformed(
        "a control character in the mode",
        _request(1, text("grub/grub.cfg"), "oc\ttet", List[String]()),
        TftpError.not_text(),
    )


def _options_of(pairs: List[String]) raises -> TftpOptions:
    return parse_request(_request(1, text("grub/grub.cfg"), "octet", pairs)).options.copy()


def _taken(pairs: List[String], blksize: Int, tsize: Bool) raises:
    """Fails unless a request with the option pairs `pairs` takes block size `blksize` (none when negative) and, when
    `tsize` is set, the transfer size."""
    var size = Optional[Int]()
    if blksize >= 0:
        size = Optional[Int](blksize)
    assert_equal(_options_of(pairs), TftpOptions(size^, tsize), String(" ").join(pairs))


def test_blksize_and_tsize_are_taken_and_every_other_option_left_out() raises:
    """Proves `blksize` within RFC 2348's range is taken, at most `MAX_BLKSIZE`, `tsize` with a decimal value is taken, and
    every other option, and either with a value that is not decimal or out of range, is left out; and `on_request` hands the
    options on. Catches a block size above the frame taken, a signed or overlong number read, and an unknown option echoed."""
    _taken(List[String](), -1, False)
    _taken(_strs("blksize", "1024"), 1024, False)
    _taken(_strs("BlkSize", "8"), 8, False)
    _taken(_strs("blksize", "1468"), MAX_BLKSIZE, False)
    _taken(_strs("blksize", "1469"), MAX_BLKSIZE, False)
    _taken(_strs("blksize", "65464"), MAX_BLKSIZE, False)
    _taken(_strs("blksize", "65465"), -1, False)
    _taken(_strs("blksize", "7"), -1, False)
    _taken(_strs("blksize", ""), -1, False)
    _taken(_strs("blksize", "+512"), -1, False)
    _taken(_strs("blksize", "1234567890"), -1, False)
    _taken(_strs("tsize", "0"), -1, True)
    _taken(_strs("tsize", "zero"), -1, False)
    _taken(_strs("timeout", "5", "windowsize", "4"), -1, False)
    _taken(_strs("tsize", "0", "blksize", "1432", "multicast", ""), 1432, True)
    var read = _read(_request(1, text("grub/grub.cfg"), "octet", _strs("tsize", "0")))
    assert_equal(read.options, TftpOptions(Optional[Int](), True))


def _boot_efi(lease: Optional[Lease], records: RecordPlatforms, boot: BootSets) raises -> Target:
    """The target of `hostkeeper/boot.efi` for `lease`, `records` and `boot`."""
    return on_request(_rrq(BOOT_EFI), _files(), lease, records, boot).target.copy()


def _boot_efi_refusal(lease: Optional[Lease], records: RecordPlatforms, boot: BootSets) raises -> Refused:
    """The refusal of `hostkeeper/boot.efi` for `lease`, `records` and `boot`."""
    var files = _files()
    var request = _rrq(BOOT_EFI)
    try:
        _ = on_request(request, files, lease, records, boot)
    except e:
        return e.copy()
    raise Error("the request was read")


def _lease(arch: Int) -> Optional[Lease]:
    """The lease of the recorded MAC at the offered address, stating `arch` (none when negative)."""
    var stated = Optional[ClientArch]()
    if arch >= 0:
        stated = Optional[ClientArch](ClientArch.new(arch))
    return Optional[Lease](Lease(offered(), recorded(), stated))


def _shim(platform: Platform) -> Target:
    var shim = String("hostkeeper/shimx64.efi")
    if platform == Platform.LINUX_ARM64:
        shim = String("hostkeeper/shimaa64.efi")
    return Target.boot_efi(recorded(), platform, shim)


def test_boot_efi_is_the_shim_of_the_learned_architecture() raises:
    """Proves `hostkeeper/boot.efi` is the shim of the architecture learned for the reader's address: 7, 9 and 16 the
    x86-64 shim, 11 and 19 the arm64 one, whatever its record says, and a leading slash names it too. Catches an arm64
    machine sent the x86-64 shim in router mode."""
    var arm_record = RecordPlatforms()
    arm_record.put(recorded(), Platform.LINUX_ARM64)
    var archs = bs(7, 9, 16, 11, 19)
    for i in range(5):
        var arch = Int(archs[i])
        var platform = Platform.LINUX_X86_64
        if arch == 11 or arch == 19:
            platform = Platform.LINUX_ARM64
        assert_equal(
            _boot_efi(_lease(arch), RecordPlatforms(), both_sets()), _shim(platform), "arch " + String(arch)
        )
        assert_equal(
            _boot_efi(_lease(arch), arm_record, both_sets()),
            _shim(platform),
            "arch " + String(arch) + ", an arm64 record",
        )
    var slash = "/" + String(BOOT_EFI)
    var got = on_request(_rrq(slash), _files(), _lease(11), RecordPlatforms(), both_sets())
    assert_equal(got.target, _shim(Platform.LINUX_ARM64))


def _x86_only() raises -> BootSets:
    var platforms = List[Platform]()
    platforms.append(Platform.LINUX_X86_64)
    return BootSets.new(platforms)


def _expect_refused(
    what: String, lease: Optional[Lease], records: RecordPlatforms, boot: BootSets, refused: Refused
) raises:
    assert_equal(_boot_efi_refusal(lease, records, boot), refused, what)
    assert_equal(refused.code(), ErrorCode.FILE_NOT_FOUND, what)


def test_boot_efi_falls_back_on_the_record_and_is_refused_otherwise() raises:
    """Proves with no architecture learned `hostkeeper/boot.efi` is the shim of the record platform of the client's MAC,
    and every other case (no lease, no record, an architecture not installed, a platform with no boot set) is "file not
    found" with its reason. Catches a boot file served to a client the design cannot place."""
    var records = RecordPlatforms()
    records.put(recorded(), Platform.LINUX_ARM64)
    records.put(enrolled(), Platform.LINUX_X86_64)
    assert_equal(_boot_efi(_lease(-1), records, both_sets()), _shim(Platform.LINUX_ARM64))
    var other_record = RecordPlatforms()
    other_record.put(enrolled(), Platform.LINUX_ARM64)
    _expect_refused("no lease", Optional[Lease](), records, both_sets(), Refused.no_lease())
    _expect_refused(
        "no architecture and no record", _lease(-1), other_record, both_sets(), Refused.no_platform(recorded())
    )
    _expect_refused(
        "architecture 0",
        _lease(0),
        records,
        both_sets(),
        Refused.unsupported_arch(recorded(), ClientArch.new(0)),
    )
    _expect_refused(
        "architecture 10",
        _lease(10),
        records,
        both_sets(),
        Refused.unsupported_arch(recorded(), ClientArch.new(10)),
    )
    _expect_refused(
        "an architecture with no boot set",
        _lease(11),
        records,
        _x86_only(),
        Refused.no_boot_set(recorded(), Platform.LINUX_ARM64),
    )
    _expect_refused(
        "a record platform with no boot set",
        _lease(-1),
        records,
        _x86_only(),
        Refused.no_boot_set(recorded(), Platform.LINUX_ARM64),
    )


def test_boot_efi_reads_only_the_lease_it_is_given() raises:
    """Proves a lease is looked up by address by the caller: another address's lease is the one given and is used as
    given. Catches a lease replaced by one for the recorded MAC."""
    var other = Lease(Ipv4.of(192, 0, 2, 78), enrolled(), Optional[ClientArch](ClientArch.ARM64_UEFI))
    assert_equal(
        _boot_efi(Optional[Lease](other^), RecordPlatforms(), both_sets()),
        Target.boot_efi(enrolled(), Platform.LINUX_ARM64, "hostkeeper/shimaa64.efi"),
    )


def _add_file_error(mut files: FileSet, name: String) raises -> NameError:
    try:
        files.add_file(name)
    except e:
        return e.copy()
    raise Error("the name was added")


def _add_dir_error(mut files: FileSet, name: String) raises -> NameError:
    try:
        files.add_generated_dir(name)
    except e:
        return e.copy()
    raise Error("the directory was added")


def test_a_set_refuses_a_name_no_request_could_read() raises:
    """Proves a set is given only names a request could name: eight names no request could read are refused as a file and
    as a generated directory, naming the name, and leave the set as it was; the refusal reads as the Rust text. Catches a
    name added that `on_request` would refuse before it looked it up."""
    var bad = _strs("", "/grub/grub.cfg", "grub/../x", "./x", "grub//x", "a b", "a\\b", "grub/")
    for i in range(len(bad)):
        var files = FileSet()
        assert_equal(_add_file_error(files, bad[i]), NameError(bad[i].copy()), bad[i])
        assert_equal(_add_dir_error(files, bad[i]), NameError(bad[i].copy()), bad[i])
        assert_true(files == FileSet(), bad[i])
    assert_equal(
        String(NameError("a b")),
        '"a b" is not a served name: one or more components of printable ASCII other than space and backslash, separated by'
        " single `/`, none `.` or `..`, with no leading `/`",
    )


def test_the_empty_set_serves_nothing() raises:
    """Proves the empty set serves nothing but `hostkeeper/boot.efi`, which is not a file of it. Catches a default file
    served."""
    var got = Optional[Refused]()
    var boot = both_sets()
    try:
        _ = on_request(_rrq("grub/grub.cfg"), FileSet(), Optional[Lease](), RecordPlatforms(), boot)
    except e:
        got = Optional[Refused](e.copy())
    assert_true(Bool(got))
    assert_equal(got.value(), Refused.unknown("grub/grub.cfg"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
