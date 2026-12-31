# =============================================================================
# tftp_refused.mojo -- why a TFTP request is refused, and the names it is refused by.
# =============================================================================
#
# The port of `Refused` and `BOOT_EFI` of crates/hostkeeper-pxe-packets/src/tftp/mod.rs, and `MAX_BLOCKS` of
# `tftp/transfer.rs`. Mojo has no cyclic imports and the Rust `transfer` module names `Refused` while `tftp` names
# `Transfer`, so the type both need is in a module of its own, and the two constants its texts name are here with it:
# `tftp.mojo` and `tftp_transfer.mojo` import it.
#
# Where this differs from the Rust: `Refused` is one struct of a `kind` with the fields of every kind (the fields a kind
# does not use hold fixed placeholders, so two values compare field by field); its `Display` is `write_to`.
# =============================================================================

from hostkeeper_wire import Platform

from hostkeeper_pxe_packets._fmt import debug_str
from hostkeeper_pxe_packets.arch import ClientArch
from hostkeeper_pxe_packets.mac import Mac
from hostkeeper_pxe_packets.tftp_packet import ErrorCode, TftpError

comptime BOOT_EFI = "hostkeeper/boot.efi"
"""The name the router names in router mode, for every client: served as the shim of the client's platform."""

comptime MAX_BLOCKS: Int = 65535
"""The most blocks a transfer sends: a block number is 16 bits, and RFC 1350 says nothing of what follows block 65535, so a
file that needs more is refused rather than numbered past it. The final block is always short (empty when the size is a
multiple of the block size), so at the default block size the largest file served is 65535 * 512 - 1 bytes, 32 MiB less
513; the boot loaders and menus served by TFTP are a few MiB at most."""


struct Refused(Copyable, Equatable, Movable, Writable):
    """Why a request is refused. `code` is the TFTP error sent for it."""

    comptime MALFORMED: Int = 0
    """Not a well-formed request (`error`)."""
    comptime WRITE: Int = 1
    """A write request: nothing is ever written (`text` is the name)."""
    comptime MODE: Int = 2
    """A mode other than `octet` (`text`)."""
    comptime UNSAFE: Int = 3
    """A name that could leave the served tree, or that no set holds (`text`)."""
    comptime UNKNOWN: Int = 4
    """A clean name that is not served (`text`)."""
    comptime NO_LEASE: Int = 5
    """`BOOT_EFI` from an address router mode learned no client for."""
    comptime NO_PLATFORM: Int = 6
    """`BOOT_EFI` for a client that stated no architecture and has no record platform (`mac`)."""
    comptime UNSUPPORTED_ARCH: Int = 7
    """`BOOT_EFI` for an architecture this design does not install (`mac`, `arch`)."""
    comptime NO_BOOT_SET: Int = 8
    """`BOOT_EFI` for a platform with no boot set (`mac`, `platform`)."""
    comptime TOO_LARGE: Int = 9
    """A file with more blocks than a block number counts (`size`, `blksize`)."""

    var kind: Int
    """Which refusal this is."""
    var error: TftpError
    """The error of `MALFORMED`."""
    var text: String
    """The name of `WRITE`, `UNSAFE` and `UNKNOWN`, the mode of `MODE`: as the client sent it."""
    var mac: Mac
    """The client of `NO_PLATFORM`, `UNSUPPORTED_ARCH` and `NO_BOOT_SET`."""
    var arch: ClientArch
    """The architecture of `UNSUPPORTED_ARCH`."""
    var platform: Platform
    """The platform of `NO_BOOT_SET`."""
    var size: Int
    """The file's size, of `TOO_LARGE`."""
    var blksize: Int
    """The block size of `TOO_LARGE`."""

    def __init__(
        out self,
        kind: Int,
        error: TftpError,
        text: String,
        mac: Mac,
        arch: ClientArch,
        platform: Platform,
        size: Int,
        blksize: Int,
    ):
        self.kind = kind
        self.error = error.copy()
        self.text = text.copy()
        self.mac = mac
        self.arch = arch
        self.platform = platform
        self.size = size
        self.blksize = blksize

    @staticmethod
    def _blank(kind: Int) -> Self:
        """A refusal of `kind` whose fields hold their placeholders."""
        return Self(
            kind, TftpError.unterminated(), String(), Mac(0), ClientArch(0), Platform.LINUX_X86_64, 0, 0
        )

    @staticmethod
    def malformed(error: TftpError) -> Self:
        """Not a well-formed request (Rust's `From<TftpError>`)."""
        var out = Self._blank(Self.MALFORMED)
        out.error = error.copy()
        return out^

    @staticmethod
    def write_request(name: String) -> Self:
        """A write request for `name`."""
        var out = Self._blank(Self.WRITE)
        out.text = name.copy()
        return out^

    @staticmethod
    def bad_mode(mode: String) -> Self:
        """The mode `mode`: only octet is served."""
        var out = Self._blank(Self.MODE)
        out.text = mode.copy()
        return out^

    @staticmethod
    def unsafe_name(name: String) -> Self:
        """The name `name` is not a relative path of plain components."""
        var out = Self._blank(Self.UNSAFE)
        out.text = name.copy()
        return out^

    @staticmethod
    def unknown(name: String) -> Self:
        """The name `name` is not served."""
        var out = Self._blank(Self.UNKNOWN)
        out.text = name.copy()
        return out^

    @staticmethod
    def no_lease() -> Self:
        """`BOOT_EFI` from an address with no lease."""
        return Self._blank(Self.NO_LEASE)

    @staticmethod
    def no_platform(mac: Mac) -> Self:
        """`BOOT_EFI` for `mac`, which stated no architecture and has no record platform."""
        var out = Self._blank(Self.NO_PLATFORM)
        out.mac = mac
        return out^

    @staticmethod
    def unsupported_arch(mac: Mac, arch: ClientArch) -> Self:
        """`BOOT_EFI` for `mac`, whose architecture `arch` is not installed."""
        var out = Self._blank(Self.UNSUPPORTED_ARCH)
        out.mac = mac
        out.arch = arch
        return out^

    @staticmethod
    def no_boot_set(mac: Mac, platform: Platform) -> Self:
        """`BOOT_EFI` for `mac`, which is `platform`, with no boot set."""
        var out = Self._blank(Self.NO_BOOT_SET)
        out.mac = mac
        out.platform = platform
        return out^

    @staticmethod
    def too_large(size: Int, blksize: Int) -> Self:
        """`size` bytes need more than `MAX_BLOCKS` blocks of `blksize`."""
        var out = Self._blank(Self.TOO_LARGE)
        out.size = size
        out.blksize = blksize
        return out^

    def code(self) -> ErrorCode:
        """The TFTP error code sent for this refusal."""
        if self.kind == Self.MALFORMED:
            return ErrorCode.ILLEGAL_OPERATION
        if self.kind == Self.WRITE or self.kind == Self.UNSAFE:
            return ErrorCode.ACCESS_VIOLATION
        if self.kind == Self.MODE or self.kind == Self.TOO_LARGE:
            return ErrorCode.NOT_DEFINED
        return ErrorCode.FILE_NOT_FOUND

    def packet(self) -> List[UInt8]:
        """The ERROR packet sent for this refusal."""
        return self.code().packet()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.error == other.error
            and self.text == other.text
            and self.mac == other.mac
            and self.arch == other.arch
            and self.platform == other.platform
            and self.size == other.size
            and self.blksize == other.blksize
        )

    def write_to(self, mut writer: Some[Writer]):
        """The Rust `Display`: what `serve` logs when a request is refused."""
        if self.kind == Self.MALFORMED:
            writer.write(self.error)
        elif self.kind == Self.WRITE:
            writer.write("a write request for ", debug_str(self.text))
        elif self.kind == Self.MODE:
            writer.write("the mode ", debug_str(self.text), ": only octet is served")
        elif self.kind == Self.UNSAFE:
            writer.write("the name ", debug_str(self.text), " is not a relative path of plain components")
        elif self.kind == Self.UNKNOWN:
            writer.write(debug_str(self.text), " is not served")
        elif self.kind == Self.NO_LEASE:
            writer.write(BOOT_EFI, " from an address with no lease")
        elif self.kind == Self.NO_PLATFORM:
            writer.write(BOOT_EFI, " for ", self.mac, ", which stated no architecture and has no record platform")
        elif self.kind == Self.UNSUPPORTED_ARCH:
            writer.write(BOOT_EFI, " for ", self.mac, ", whose architecture ", self.arch, " is not installed")
        elif self.kind == Self.NO_BOOT_SET:
            writer.write(BOOT_EFI, " for ", self.mac, ", which is ", self.platform, ", with no boot set")
        else:
            writer.write(self.size, " bytes need more than ", MAX_BLOCKS, " blocks of ", self.blksize)
