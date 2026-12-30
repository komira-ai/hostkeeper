# =============================================================================
# inputs.mojo -- the inputs of a menu and a seed, each checked once when it is
# made, so the generators cannot fail.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-seed/src/inputs.rs: the install's platform
# (`LinuxPlatform`), the boot server's address (`BootServer`), the live-server
# ISO's served name (`IsoName`), the inventory record (`Record`), the install
# disk (`InstallDisk`), the serial console (`SerialConsole`), the daemon config
# (`DaemonConfigText`) and the repository files (`RepositoryFiles`).
#
# Deviations from the Rust:
#   * `FromStr` is a static `parse` that raises the Rust error type, and `new`
#     of a checked value raises as the Rust `Result` does; every error is a
#     struct with a `kind` and the Rust `#[error]` text word for word.
#   * Mojo has no `SocketAddrV4`: `SocketAddrV4` here is the four octets and
#     the port, which is all `BootServer` reads of one.
#   * `pub(crate)` has no spelling: `BootServer.url`, `BootServer.grub_device`
#     and `SerialConsole.port` are public, and the menu and the seed call them.
#   * A `&[(String, Vec<u8>)]` of files is a list of `RepositoryFile`.
# =============================================================================

from hostkeeper_config import ConfigError, DaemonConfig, IpAddr, debug_str
from hostkeeper_config.serial_console import SerialConsole as Port
from hostkeeper_pxe_seed._text import (
    all_word_bytes,
    find_byte,
    same_optional,
    slice,
    tail,
)
from hostkeeper_wire import HostId, RoleName


struct LinuxPlatform(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A platform `hostkeeper-pxe` installs: one of the two Linux platforms of a release."""

    var _index: Int

    comptime X86_64 = LinuxPlatform(0)
    """`linux-x86_64`."""
    comptime ARM64 = LinuxPlatform(1)
    """`linux-arm64`."""

    def __init__(out self, index: Int):
        self._index = index

    @staticmethod
    def ALL() -> List[LinuxPlatform]:
        """Both platforms, in the order of `<`."""
        var platforms = List[LinuxPlatform]()
        platforms.append(Self.X86_64)
        platforms.append(Self.ARM64)
        return platforms^

    def as_str(self) -> String:
        """The spelling of the release: `linux-x86_64` or `linux-arm64`."""
        if self == Self.X86_64:
            return String("linux-x86_64")
        return String("linux-arm64")

    def deb_arch(self) -> String:
        """The Debian architecture of the platform's deb: `amd64` or `arm64`."""
        if self == Self.X86_64:
            return String("amd64")
        return String("arm64")

    def grub_cpu(self) -> String:
        """The value GRUB gives `${grub_cpu}` on the platform: `x86_64` or `arm64`."""
        if self == Self.X86_64:
            return String("x86_64")
        return String("arm64")

    @staticmethod
    def from_grub_cpu(cpu: String) -> Optional[LinuxPlatform]:
        """The platform whose `grub_cpu` is exactly `cpu`; nothing for every other text, such as `i386` (a legacy BIOS
        GRUB) or `arm` (32-bit ARM)."""
        var platforms = Self.ALL()
        for i in range(len(platforms)):
            if platforms[i].grub_cpu() == cpu:
                return Optional[LinuxPlatform](platforms[i])
        return Optional[LinuxPlatform]()

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def __lt__(self, other: Self) -> Bool:
        return self._index < other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct SocketAddrV4(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """An IPv4 address and a port: what `BootServer` reads of Rust's `SocketAddrV4`."""

    var a: UInt8
    """The first octet."""
    var b: UInt8
    """The second octet."""
    var c: UInt8
    """The third octet."""
    var d: UInt8
    """The fourth octet."""
    var port: UInt16
    """The port."""

    def __init__(out self, a: UInt8, b: UInt8, c: UInt8, d: UInt8, port: UInt16):
        self.a = a
        self.b = b
        self.c = c
        self.d = d
        self.port = port

    @staticmethod
    def from_ip(ip: IpAddr, port: UInt16) -> Optional[SocketAddrV4]:
        """The address of `ip` and `port`; nothing when `ip` is not an IPv4 address."""
        if not ip.is_v4():
            return Optional[SocketAddrV4]()
        var octets = ip.octets()
        return Optional[SocketAddrV4](SocketAddrV4(octets[0], octets[1], octets[2], octets[3], port))

    def ip(self) -> IpAddr:
        """The address, without the port."""
        return IpAddr.v4(self.a, self.b, self.c, self.d)

    def is_unspecified(self) -> Bool:
        """Whether the address is `0.0.0.0`."""
        return self.a == 0 and self.b == 0 and self.c == 0 and self.d == 0

    def is_broadcast(self) -> Bool:
        """Whether the address is `255.255.255.255`."""
        return self.a == 255 and self.b == 255 and self.c == 255 and self.d == 255

    def is_multicast(self) -> Bool:
        """Whether the address is multicast: its first octet is 224 to 239."""
        return self.a >= 224 and self.a <= 239

    def __eq__(self, other: Self) -> Bool:
        return (
            self.a == other.a
            and self.b == other.b
            and self.c == other.c
            and self.d == other.d
            and self.port == other.port
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.ip(), ":", Int(self.port))


struct BootServerError(Copyable, Equatable, Movable, Writable):
    """Why an address is not one a bare machine can reach `hostkeeper-pxe` at."""

    comptime NOT_ONE_HOST: Int = 0
    """`0.0.0.0`, a broadcast or a multicast address: it names no one host."""
    comptime PORT_ZERO: Int = 1
    """Port 0."""

    var kind: Int
    """Which refusal this is."""
    var ip: IpAddr
    """For `NOT_ONE_HOST`: the address; `0.0.0.0` otherwise."""

    def __init__(out self, kind: Int, ip: IpAddr):
        self.kind = kind
        self.ip = ip.copy()

    @staticmethod
    def not_one_host(ip: IpAddr) -> Self:
        """The refusal of `ip`, which names no one host."""
        return Self(Self.NOT_ONE_HOST, ip)

    @staticmethod
    def port_zero() -> Self:
        """The refusal of port 0."""
        return Self(Self.PORT_ZERO, IpAddr.v4(UInt8(0), UInt8(0), UInt8(0), UInt8(0)))

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.ip == other.ip

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NOT_ONE_HOST:
            writer.write("the boot server's address ", self.ip, " names no one host")
        else:
            writer.write("the boot server's HTTP port is 0")


struct BootServer(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The address of `hostkeeper-pxe`'s HTTP server, as a bare machine dials it: an IPv4 address and a port. A bare
    machine has no name service of ours, so it is an address, not a name."""

    var _address: SocketAddrV4

    def __init__(out self, *, _checked: SocketAddrV4):
        """For `new` alone, with an address that keeps the rules."""
        self._address = _checked

    @staticmethod
    def new(address: SocketAddrV4) raises BootServerError -> BootServer:
        """`address` as the boot server's: refused when it names no one host, or its port is 0."""
        if address.is_unspecified() or address.is_broadcast() or address.is_multicast():
            raise BootServerError.not_one_host(address.ip())
        if address.port == 0:
            raise BootServerError.port_zero()
        return BootServer(_checked=address)

    def address(self) -> SocketAddrV4:
        """The address and port."""
        return self._address

    def authority(self) -> String:
        """The URL authority: the address, then `:port` unless the port is HTTP's own, 80. A URL on port 80 names no
        port, so a GRUB that does not read a port in its `(http,...)` device still reaches the default port."""
        if self._address.port == 80:
            return String(self._address.ip())
        return String(self._address.ip(), ":", Int(self._address.port))

    def url(self, path: String) -> String:
        """`http://<authority><path>`; `path` starts with `/`."""
        return String("http://", self.authority(), path)

    def grub_device(self) -> String:
        """GRUB's device for a file on this server, `(http,<authority>)`."""
        return String("(http,", self.authority(), ")")

    def __eq__(self, other: Self) -> Bool:
        return self._address == other._address

    def __ne__(self, other: Self) -> Bool:
        return self._address != other._address

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._address)


comptime MAX_ISO_NAME: Int = 255
"""The longest `IsoName`, in bytes: a file name."""


struct IsoNameError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a live-server ISO's served name was refused."""

    def __init__(out self):
        pass

    def __eq__(self, other: Self) -> Bool:
        return True

    def __ne__(self, other: Self) -> Bool:
        return False

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "the ISO's served name is not 1 to 255 of A-Za-z0-9._+-, not starting with a dot and ending in .iso"
        )


struct IsoName(Copyable, Equatable, Movable, Writable):
    """The name a platform's live-server ISO is served under: its `name` in the release's `netboot.json`
    (network-install.md section 5), which is the file name of its URL, such as `ubuntu-26.04.1-live-server-amd64.iso`.
    It changes with the pinned Ubuntu release, so it is an input, not a constant. One file name: no `/`, nothing a URL
    or a GRUB word would need to quote."""

    var _name: String

    def __init__(out self, *, _checked: String):
        """For `parse` alone, with a name that keeps the rules."""
        self._name = _checked.copy()

    @staticmethod
    def parse(text: String) raises IsoNameError -> IsoName:
        """`text` as an ISO's served name, or `IsoNameError`."""
        var size = text.byte_length()
        var ok = (
            size >= 1
            and size <= MAX_ISO_NAME
            and all_word_bytes(text, "._+-")
            and not text.startswith(".")
            and text.endswith(".iso")
        )
        if not ok:
            raise IsoNameError()
        return IsoName(_checked=text)

    def as_str(self) -> String:
        """The name."""
        return self._name.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._name == other._name

    def __ne__(self, other: Self) -> Bool:
        return self._name != other._name

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._name)


struct Record(Copyable, Equatable, Movable):
    """What a menu and a seed need of an inventory record."""

    var host_id: HostId
    """The host id: the installed system's host name."""
    var role: Optional[RoleName]
    """The record's role. The coordinator gives the role at approval, from the record, so the role is not in the seed:
    a record with a role and one without give the same seed."""
    var platform: Optional[LinuxPlatform]
    """The record's platform; nothing when it was not recorded."""

    def __init__(out self, host_id: HostId, role: Optional[RoleName], platform: Optional[LinuxPlatform]):
        self.host_id = host_id.copy()
        self.role = role.copy()
        self.platform = platform

    def __eq__(self, other: Self) -> Bool:
        return (
            self.host_id == other.host_id
            and same_optional(self.role, other.role)
            and same_optional(self.platform, other.platform)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


comptime MAX_DISK_GLOB: Int = 128
"""The longest glob of an `InstallDisk`, in bytes."""


struct InstallDiskError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a `--install-disk` value was refused."""

    comptime FORM: Int = 0
    """The value is not `serial=<glob>`, `model=<glob>` or `path=<glob>`."""
    comptime GLOB: Int = 1
    """The glob is not 1 to 128 printable ASCII characters without a quote or a backslash, or has a space at an end."""
    comptime NOT_DEV: Int = 2
    """A `path=` glob that does not start with `/dev/`."""

    var kind: Int
    """Which refusal this is."""

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.FORM:
            writer.write("--install-disk is not serial=<glob>, model=<glob> or path=<glob>")
        elif self.kind == Self.GLOB:
            writer.write("--install-disk's glob is not 1 to 128 printable ASCII characters without a quote or a backslash, and with no space at either end")
        else:
            writer.write("--install-disk path=<glob> does not start with /dev/")


struct InstallDisk(Copyable, Equatable, Movable, Writable):
    """The disk the installer writes, as an autoinstall storage match. Only that disk is written."""

    comptime SMALLEST_SSD: Int = 0
    """The smallest disk the kernel reports as not rotational: the default (Question 5 (a))."""
    comptime SERIAL: Int = 1
    """The smallest disk whose serial matches the glob."""
    comptime MODEL: Int = 2
    """The smallest disk whose model matches the glob."""
    comptime PATH: Int = 3
    """The smallest disk whose device path matches the glob, which starts with `/dev/`."""

    var kind: Int
    """Which match this is."""
    var glob: String
    """The glob; empty for `SMALLEST_SSD`."""

    def __init__(out self):
        """The default: the smallest SSD."""
        self.kind = Self.SMALLEST_SSD
        self.glob = String()

    def __init__(out self, kind: Int, glob: String):
        self.kind = kind
        self.glob = glob.copy()

    @staticmethod
    def parse(text: String) raises InstallDiskError -> InstallDisk:
        """The value of `--install-disk`: `serial=<glob>`, `model=<glob>` or `path=<glob>`."""
        var at = find_byte(text, 61)
        if at < 0:
            raise InstallDiskError(InstallDiskError.FORM)
        var form = slice(text, 0, at)
        var glob = tail(text, at + 1)
        var kind = Self.SERIAL
        if form == "serial":
            kind = Self.SERIAL
        elif form == "model":
            kind = Self.MODEL
        elif form == "path":
            kind = Self.PATH
        else:
            raise InstallDiskError(InstallDiskError.FORM)
        var bytes = glob.as_bytes()
        var printable = True
        for i in range(len(bytes)):
            var byte = Int(bytes[i])
            if byte < 32 or byte > 126 or byte == 34 or byte == 92:
                printable = False
        var size = len(bytes)
        var ok = size >= 1 and size <= MAX_DISK_GLOB and printable and not glob.startswith(" ") and not glob.endswith(" ")
        if not ok:
            raise InstallDiskError(InstallDiskError.GLOB)
        if kind == Self.PATH and not glob.startswith("/dev/"):
            raise InstallDiskError(InstallDiskError.NOT_DEV)
        return InstallDisk(kind, glob)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.glob == other.glob

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.SMALLEST_SSD:
            writer.write("smallest-ssd")
        elif self.kind == Self.SERIAL:
            writer.write("serial=", self.glob)
        elif self.kind == Self.MODEL:
            writer.write("model=", self.glob)
        else:
            writer.write("path=", self.glob)


struct SerialConsoleError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a `--serial-console` value was refused."""

    def __init__(out self):
        pass

    def __eq__(self, other: Self) -> Bool:
        return True

    def __ne__(self, other: Self) -> Bool:
        return False

    def write_to(self, mut writer: Some[Writer]):
        writer.write("--serial-console is not ttyS<n> or ttyAMA<n>, with n from 0 to 99")


struct SerialConsole(Copyable, Equatable, Movable, Writable):
    """The serial port the installed kernel's console and a getty use: `ttyS<n>` (a 16550 port) or `ttyAMA<n>` (an Arm
    PL011 port), `n` from 0 to 99, at 115200 baud, 8 bits, no parity. The grammar and the baseline's files are the
    daemon config's own (`hostkeeper_config.serial_console`), so the seed writes what the daemon keeps."""

    var _port: Port

    def __init__(out self, *, _checked: Port):
        """For `parse` alone, with a port that keeps the grammar."""
        self._port = _checked.copy()

    @staticmethod
    def parse(text: String) raises SerialConsoleError -> SerialConsole:
        """`text` as a serial console, or `SerialConsoleError`."""
        try:
            return SerialConsole(_checked=Port.parse(text))
        except:
            raise SerialConsoleError()

    def as_str(self) -> String:
        """The port's name, such as `ttyS1`."""
        return self._port.as_str()

    def port(self) -> Port:
        """The port, with the baseline's files."""
        return self._port.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._port == other._port

    def __ne__(self, other: Self) -> Bool:
        return self._port != other._port

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._port)


struct DaemonConfigText(Copyable, Equatable, Movable, Writable):
    """The text of a daemon config the daemon's own parser accepts, kept byte for byte: the seed writes exactly this text
    to `/etc/hostkeeper/hostkeeper.toml`."""

    var _text: String

    def __init__(out self, *, _checked: String):
        """For `parse` alone, with a text the daemon's parser accepts."""
        self._text = _checked.copy()

    @staticmethod
    def parse(text: String) raises ConfigError -> DaemonConfigText:
        """`text` once `DaemonConfig.parse` accepts it; the parser's refusal otherwise."""
        _ = DaemonConfig.parse(text)
        return DaemonConfigText(_checked=text)

    def as_str(self) -> String:
        """The text."""
        return self._text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._text)


comptime MAX_REPOSITORY_NAME: Int = 255
"""The longest repository file name, in bytes: a file name."""
comptime MAX_REPOSITORY_FILES: Int = 64
"""The most files of a host's repository directory a seed carries."""


struct RepositoryFilesError(Copyable, Equatable, Movable, Writable):
    """Why the repository files of a seed were refused."""

    comptime EMPTY: Int = 0
    """No file: the directory names nothing an install could use."""
    comptime TOO_MANY: Int = 1
    """More than `MAX_REPOSITORY_FILES`."""
    comptime NAME: Int = 2
    """A name that is not one plain file name."""
    comptime DUPLICATE: Int = 3
    """Two files of one name."""

    var kind: Int
    """Which refusal this is."""
    var count: Int
    """For `TOO_MANY`: how many files were given."""
    var name: String
    """For `NAME` and `DUPLICATE`: the name."""

    def __init__(out self, kind: Int, count: Int, name: String):
        self.kind = kind
        self.count = count
        self.name = name.copy()

    @staticmethod
    def empty() -> Self:
        """The refusal of no file."""
        return Self(Self.EMPTY, 0, String())

    @staticmethod
    def too_many(count: Int) -> Self:
        """The refusal of `count` files."""
        return Self(Self.TOO_MANY, count, String())

    @staticmethod
    def bad_name(name: String) -> Self:
        """The refusal of the name `name`."""
        return Self(Self.NAME, 0, name)

    @staticmethod
    def duplicate(name: String) -> Self:
        """The refusal of the name `name`, given twice."""
        return Self(Self.DUPLICATE, 0, name)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.count == other.count and self.name == other.name

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.EMPTY:
            writer.write("there is no repository file")
        elif self.kind == Self.TOO_MANY:
            writer.write("there are ", self.count, " repository files, over ", MAX_REPOSITORY_FILES)
        elif self.kind == Self.NAME:
            writer.write(
                "the repository file name ",
                debug_str(self.name),
                " is not 1 to 255 of A-Za-z0-9._+-, not starting with a dot",
            )
        else:
            writer.write("the repository file name ", debug_str(self.name), " is given twice")


struct RepositoryFile(Copyable, Equatable, Movable):
    """One file of the installed host's `/etc/hostkeeper/repositories/`: its name and its bytes."""

    var name: String
    """The file's name."""
    var bytes: List[UInt8]
    """The file's bytes."""

    def __init__(out self, name: String, bytes: List[UInt8]):
        self.name = name.copy()
        self.bytes = bytes.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.bytes == other.bytes

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct RepositoryFiles(Copyable, Equatable, Movable):
    """The files of the installed host's `/etc/hostkeeper/repositories/` (packages-repositories.md section 3.2), as the
    seed writes them: each a file name and its bytes, in name order. The caller has checked the files with the daemon's
    own loader; this checks only that each name is one plain file name, so a seed's `write_files` path cannot leave the
    directory."""

    var _files: List[RepositoryFile]

    def __init__(out self, *, _checked: List[RepositoryFile]):
        """For `new` alone, with files in name order that keep the rules."""
        self._files = _checked.copy()

    @staticmethod
    def new(files: List[RepositoryFile]) raises RepositoryFilesError -> RepositoryFiles:
        """`files` sorted by name, once each name is one plain file name, none is given twice, and there is at least
        one and at most `MAX_REPOSITORY_FILES`."""
        if len(files) == 0:
            raise RepositoryFilesError.empty()
        if len(files) > MAX_REPOSITORY_FILES:
            raise RepositoryFilesError.too_many(len(files))
        var ordered = files.copy()
        for i in range(1, len(ordered)):
            var current = ordered[i].copy()
            var j = i - 1
            while j >= 0 and current.name < ordered[j].name:
                ordered[j + 1] = ordered[j].copy()
                j -= 1
            ordered[j + 1] = current^
        for i in range(len(ordered)):
            var name = ordered[i].name.copy()
            var size = name.byte_length()
            var plain = (
                size >= 1 and size <= MAX_REPOSITORY_NAME and all_word_bytes(name, "._+-") and not name.startswith(".")
            )
            if not plain:
                raise RepositoryFilesError.bad_name(name)
        for i in range(1, len(ordered)):
            if ordered[i - 1].name == ordered[i].name:
                raise RepositoryFilesError.duplicate(ordered[i].name)
        return RepositoryFiles(_checked=ordered)

    def files(self) -> List[RepositoryFile]:
        """The files, in name order."""
        return self._files.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._files == other._files

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
