# =============================================================================
# tftp.mojo -- TFTP for UEFI PXE: read requests resolved against the files `pxe` serves.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-packets/src/tftp/mod.rs. `on_request` reads a datagram from the server port and gives
# the `Target` it reads, or the `Refused` reason and the TFTP error to send. Only names of the `FileSet` are served: a
# write request, a name with a `..`, `.` or empty component, a backslash or a character that is not printable ASCII, and an
# unknown name are refused. One leading `/` names the root of the served tree, as a TFTP server confined to its directory
# reads it, so `/grub/grub.cfg` is `grub/grub.cfg` (GRUB asks with the leading `/`, firmware without); a name that then
# still starts with `/` is refused, and so is every other absolute path, because none is in the set.
#
# `BOOT_EFI` is the one name router mode's router gives every client. It is served as the shim of the architecture learned
# for the reader's address (`Lease`), or, when the client stated none, of its record's platform; an address with no lease,
# a client with neither, an architecture this design does not install and a platform with no boot set are refused with
# "file not found", so the firmware goes on to its next boot device.
#
# The transfer of the file is `tftp_transfer.mojo`'s, the packets are `tftp_packet.mojo`'s, and `Refused` and `BOOT_EFI`
# are `tftp_refused.mojo`'s (see there for why).
#
# Where this differs from the Rust: `Read` is `TftpRead`; `Target` is one struct of a `kind` with the fields of every kind
# (the fields a kind does not use hold fixed placeholders, so two values compare field by field); the two sets of a
# `FileSet` are sorted lists of names; `NameError` is a struct of the name.
# =============================================================================

from hostkeeper_wire import Platform

from hostkeeper_pxe_packets._fmt import debug_str, eq_ignore_ascii_case
from hostkeeper_pxe_packets.arch import BootSets
from hostkeeper_pxe_packets.dhcp_learn import Lease
from hostkeeper_pxe_packets.mac import Mac
from hostkeeper_pxe_packets.mac_map import RecordPlatforms
from hostkeeper_pxe_packets.tftp_packet import TftpOptions, TftpRequest, parse_request
from hostkeeper_pxe_packets.tftp_refused import BOOT_EFI, Refused


@fieldwise_init
struct NameError(Copyable, Equatable, Movable, Writable):
    """A name a `FileSet` is not given."""

    var name: String
    """The name that was refused."""

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name

    def write_to(self, mut writer: Some[Writer]):
        """The Rust text."""
        writer.write(
            debug_str(self.name),
            " is not a served name: one or more components of printable ASCII other than space and backslash,",
            " separated by single `/`, none `.` or `..`, with no leading `/`",
        )


def _unclean_part(part: String) -> Bool:
    """Whether `part` is a path component no name may have: empty, `.` or `..`."""
    return part == "" or part == "." or part == ".."


def clean(name: String) -> Bool:
    """Whether `name` is a relative path of components that are neither empty, `.` nor `..`, of printable ASCII other than
    space and `\\`."""
    var bytes = name.as_bytes()
    if len(bytes) == 0:
        return False
    var part = String()
    for i in range(len(bytes)):
        var byte = Int(bytes[i])
        if byte < 0x21 or byte > 0x7E or byte == 0x5C:
            return False
        if byte == 0x2F:
            if _unclean_part(part):
                return False
            part = String()
        else:
            part += chr(byte)
    return not _unclean_part(part)


def _add_sorted(mut names: List[String], name: String):
    """Puts `name` in the sorted list `names`, once."""
    var at = 0
    while at < len(names) and names[at] < name:
        at += 1
    if at < len(names) and names[at] == name:
        return
    names.insert(at, name.copy())


def _holds(names: List[String], name: String) -> Bool:
    """Whether the sorted list `names` holds `name`."""
    for i in range(len(names)):
        if names[i] == name:
            return True
    return False


struct FileSet(Copyable, Equatable, Movable, Writable):
    """The names served: files, by exact name, and the directories whose every name is generated at the moment it is asked
    for (the per-MAC boot menus, which give the local-disk menu for a name that is not a well-formed MAC)."""

    var _files: List[String]
    var _generated: List[String]

    def __init__(out self):
        """The empty set: every name refused."""
        self._files = List[String]()
        self._generated = List[String]()

    def add_file(mut self, name: String) raises NameError:
        """Serves the file `name`.

        Raises `NameError` for a name `on_request` would refuse before looking it up; the set is unchanged.
        """
        if not clean(name):
            raise NameError(name.copy())
        _add_sorted(self._files, name)

    def add_generated_dir(mut self, dir: String) raises NameError:
        """Serves every name directly under the directory `dir` as a generated file.

        Raises `NameError` for a directory name `on_request` would refuse; the set is unchanged.
        """
        if not clean(dir):
            raise NameError(dir.copy())
        _add_sorted(self._generated, dir)

    def __eq__(self, other: Self) -> Bool:
        if len(self._files) != len(other._files) or len(self._generated) != len(other._generated):
            return False
        for i in range(len(self._files)):
            if self._files[i] != other._files[i]:
                return False
        for i in range(len(self._generated)):
            if self._generated[i] != other._generated[i]:
                return False
        return True

    def write_to(self, mut writer: Some[Writer]):
        """A form for a failed assertion: the number of files and of generated directories."""
        writer.write("FileSet { files: ", len(self._files), ", generated: ", len(self._generated), " }")


struct Target(Copyable, Equatable, Movable, Writable):
    """What a read request reads."""

    comptime FILE: Int = 0
    """A file of the set, by its `name`."""
    comptime GENERATED: Int = 1
    """A `name` directly under the generated directory `dir`."""
    comptime BOOT_SHIM: Int = 2
    """`BOOT_EFI`: the shim of `platform` for `mac`, served as the file `shim` is."""

    var kind: Int
    """Which target this is."""
    var name: String
    """The file of `FILE`, the name in the directory of `GENERATED`."""
    var dir: String
    """The directory of `GENERATED`."""
    var mac: Mac
    """The client of `BOOT_EFI`."""
    var platform: Platform
    """Its platform."""
    var shim: String
    """The name of that platform's shim."""

    def __init__(
        out self, kind: Int, name: String, dir: String, mac: Mac, platform: Platform, shim: String
    ):
        self.kind = kind
        self.name = name.copy()
        self.dir = dir.copy()
        self.mac = mac
        self.platform = platform
        self.shim = shim.copy()

    @staticmethod
    def file(name: String) -> Self:
        """The file `name` of the set."""
        return Self(Self.FILE, name, String(), Mac(0), Platform.LINUX_X86_64, String())

    @staticmethod
    def generated(dir: String, name: String) -> Self:
        """The name `name` under the generated directory `dir`."""
        return Self(Self.GENERATED, name, dir, Mac(0), Platform.LINUX_X86_64, String())

    @staticmethod
    def boot_efi(mac: Mac, platform: Platform, shim: String) -> Self:
        """`BOOT_EFI` for `mac`: the shim `shim` of `platform`."""
        return Self(Self.BOOT_SHIM, String(), String(), mac, platform, shim)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.name == other.name
            and self.dir == other.dir
            and self.mac == other.mac
            and self.platform == other.platform
            and self.shim == other.shim
        )

    def write_to(self, mut writer: Some[Writer]):
        """A form for a failed assertion."""
        if self.kind == Self.FILE:
            writer.write("File(", debug_str(self.name), ")")
        elif self.kind == Self.GENERATED:
            writer.write("Generated { dir: ", debug_str(self.dir), ", name: ", debug_str(self.name), " }")
        else:
            writer.write(
                "BootEfi { mac: ", self.mac, ", platform: ", self.platform, ", shim: ", debug_str(self.shim), " }"
            )


struct TftpRead(Copyable, Equatable, Movable, Writable):
    """A read request taken: what it reads, and the options it asked for."""

    var target: Target
    """What it reads."""
    var options: TftpOptions
    """The options to start its transfer with."""

    def __init__(out self, var target: Target, options: TftpOptions):
        self.target = target^
        self.options = options.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.target == other.target and self.options == other.options

    def write_to(self, mut writer: Some[Writer]):
        """A form for a failed assertion."""
        writer.write("Read { target: ", self.target, ", options: ", self.options, " }")


def _boot_efi(client: Optional[Lease], records: RecordPlatforms, boot: BootSets) raises Refused -> Target:
    """The shim `BOOT_EFI` is for `client`: by its architecture, or else its record's platform."""
    if not client:
        raise Refused.no_lease()
    var lease = client.value().copy()
    var mac = lease.mac
    var platform = Platform.LINUX_X86_64
    if lease.arch:
        var firmware = lease.arch.value().platform()
        if not firmware:
            raise Refused.unsupported_arch(mac, lease.arch.value())
        platform = firmware.value()
    else:
        var record = records.get(mac)
        if not record:
            raise Refused.no_platform(mac)
        platform = record.value()
    var loaders = boot.loaders(platform)
    if not loaders:
        raise Refused.no_boot_set(mac, platform)
    return Target.boot_efi(mac, platform, loaders.value().shim)


def on_request(
    bytes: List[UInt8], files: FileSet, client: Optional[Lease], records: RecordPlatforms, boot: BootSets
) raises Refused -> TftpRead:
    """What the request `bytes` reads. `client` is what router mode learned for the address it came from; `records` and
    `boot` are those of this run.

    Raises `Refused`, whose `packet()` is the answer to send. The checks are in the order of the Rust: the request is read
    (`Malformed`), it is not a write (`Write`), its mode is octet in any case (`Mode`), its name, after one leading `/` is
    taken off, is clean (`Unsafe`, with the name as sent), and it is `BOOT_EFI`, a file of the set, or a name directly
    under a generated directory (`Unknown`, with the name as sent, for any other).
    """
    var request = TftpRequest(False, String(), String(), TftpOptions.none())
    try:
        request = parse_request(bytes)
    except error:
        raise Refused.malformed(error)
    if request.write:
        raise Refused.write_request(request.name)
    if not eq_ignore_ascii_case(request.mode, "octet"):
        raise Refused.bad_mode(request.mode)
    var name = request.name.copy()
    if name.byte_length() > 0 and name.as_bytes()[0] == 0x2F:
        name = String(request.name[byte=1 : request.name.byte_length()])
    if not clean(name):
        raise Refused.unsafe_name(request.name)
    var target = Target.file(name)
    if name == BOOT_EFI:
        target = _boot_efi(client, records, boot)
    elif _holds(files._files, name):
        target = Target.file(name)
    else:
        var slash = -1
        var name_bytes = name.as_bytes()
        for i in range(len(name_bytes)):
            if name_bytes[i] == 0x2F:
                slash = i
        if slash < 0:
            raise Refused.unknown(request.name)
        var dir = String(name[byte=0:slash])
        if not _holds(files._generated, dir):
            raise Refused.unknown(request.name)
        target = Target.generated(dir, String(name[byte = slash + 1 : name.byte_length()]))
    return TftpRead(target^, request.options)
