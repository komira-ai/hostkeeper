# =============================================================================
# arch.mojo -- the architecture a client states, the platform that takes, and the boot sets there are.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-packets/src/arch.rs: `ClientArch` (the first value of DHCP option 93), `LoaderNames`
# (the TFTP names of a platform's boot loaders), `BootSetsError` and `BootSets` (the platforms the sealed directory holds
# a boot set for, in `Platform`'s order). `Platform` is `hostkeeper_wire`'s.
#
# Where this differs from the Rust: the `BTreeMap<Platform, LoaderNames>` of `BootSets` is the sorted list of its
# platforms (the names follow from the platform: `LoaderNames.of(...)`); `BootSets.new(...)` takes a list.
# =============================================================================

from hostkeeper_wire import Platform


@fieldwise_init
struct ClientArch(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The client system architecture of DHCP option 93 (RFC 4578 and the IANA registry of "Processor Architecture
    Types"): the first value of the option. A 16-bit number."""

    var _value: Int

    comptime EFI_BC = ClientArch(7)
    """7: registered as EFI byte code; x86-64 UEFI firmware commonly sends it, so it is taken as x86-64."""
    comptime X86_64_UEFI = ClientArch(9)
    """9: x86-64 UEFI."""
    comptime ARM64_UEFI = ClientArch(11)
    """11: arm64 UEFI."""
    comptime X86_64_UEFI_HTTP = ClientArch(16)
    """16: x86-64 UEFI HTTP boot."""
    comptime ARM64_UEFI_HTTP = ClientArch(19)
    """19: arm64 UEFI HTTP boot."""

    @staticmethod
    def new(value: Int) -> Self:
        """The architecture of this option 93 value (0 to 65535)."""
        return Self(value)

    def value(self) -> Int:
        """The option 93 value."""
        return self._value

    def platform(self) -> Optional[Platform]:
        """The platform a client of this architecture is installed as: `linux-x86_64` for 7, 9 and 16, `linux-arm64`
        for 11 and 19, and none for every other value (0, legacy BIOS; 10, 32-bit ARM UEFI; the rest), which this design
        does not install."""
        if self._value == 7 or self._value == 9 or self._value == 16:
            return Optional[Platform](Platform.LINUX_X86_64)
        if self._value == 11 or self._value == 19:
            return Optional[Platform](Platform.LINUX_ARM64)
        return Optional[Platform]()

    def debug(self) -> String:
        """What Rust's `{:?}` writes: `ClientArch(11)`."""
        return String("ClientArch(") + String(self._value) + ")"

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        """The decimal value."""
        writer.write(self._value)


def same_arch(first: Optional[ClientArch], second: Optional[ClientArch]) -> Bool:
    """Whether two optional architectures are both none or both the same architecture."""
    if not first or not second:
        return not first and not second
    return first.value() == second.value()


def same_platform(first: Optional[Platform], second: Optional[Platform]) -> Bool:
    """Whether two optional platforms are both none or both the same platform."""
    if not first or not second:
        return not first and not second
    return first.value() == second.value()


@fieldwise_init
struct LoaderNames(Copyable, Equatable, Movable, Writable):
    """The names a platform's boot loaders are served by, by TFTP and under the HTTP root alike. Both are in the
    directory of `hostkeeper/boot.efi`: the shim reads GRUB by GRUB's own name from the directory it was itself read
    from, so a shim served as `hostkeeper/boot.efi` reads `hostkeeper/grubx64.efi`."""

    var shim: String
    """The signed shim: `hostkeeper/shimx64.efi` or `hostkeeper/shimaa64.efi`."""
    var grub: String
    """The signed network GRUB: `hostkeeper/grubx64.efi` or `hostkeeper/grubaa64.efi`."""

    @staticmethod
    def of(platform: Platform) -> Optional[LoaderNames]:
        """The names of `platform`'s boot loaders; none for a platform network install does not boot
        (`darwin-arm64`)."""
        if platform == Platform.LINUX_X86_64:
            return Optional[LoaderNames](LoaderNames(String("hostkeeper/shimx64.efi"), String("hostkeeper/grubx64.efi")))
        if platform == Platform.LINUX_ARM64:
            return Optional[LoaderNames](
                LoaderNames(String("hostkeeper/shimaa64.efi"), String("hostkeeper/grubaa64.efi"))
            )
        return Optional[LoaderNames]()

    def __eq__(self, other: Self) -> Bool:
        return self.shim == other.shim and self.grub == other.grub

    def write_to(self, mut writer: Some[Writer]):
        """Both names, in the form of Rust's `{:?}`."""
        writer.write("LoaderNames { shim: ", self.shim, ", grub: ", self.grub, " }")


@fieldwise_init
struct BootSetsError(Copyable, Equatable, Movable, Writable):
    """A boot set named for a platform network install does not boot."""

    var platform: Platform
    """The platform that has no boot loaders."""

    def __eq__(self, other: Self) -> Bool:
        return self.platform == other.platform

    def write_to(self, mut writer: Some[Writer]):
        """The Rust text."""
        writer.write(
            "no boot set is made for the platform ",
            self.platform,
            ": only linux-x86_64 and linux-arm64 boot from the network",
        )


struct BootSets(Copyable, Equatable, Movable, Writable):
    """The platforms the sealed directory holds a boot set for, with the names their boot loaders are served by."""

    var _platforms: List[Platform]

    def __init__(out self):
        """No boot set: what `Default` is in Rust."""
        self._platforms = List[Platform]()

    @staticmethod
    def new(platforms: List[Platform]) raises BootSetsError -> Self:
        """The boot sets of `platforms`; a platform listed twice is held once.

        Raises `BootSetsError` for the first platform that has no boot loaders (`LoaderNames.of`).
        """
        var out = Self()
        for i in range(len(platforms)):
            var platform = platforms[i]
            if not LoaderNames.of(platform):
                raise BootSetsError(platform)
            var at = 0
            while at < len(out._platforms) and out._platforms[at] < platform:
                at += 1
            if at < len(out._platforms) and out._platforms[at] == platform:
                continue
            out._platforms.insert(at, platform)
        return out^

    def loaders(self, platform: Platform) -> Optional[LoaderNames]:
        """The names of `platform`'s boot loaders when it has a boot set; none when it has none."""
        for i in range(len(self._platforms)):
            if self._platforms[i] == platform:
                return LoaderNames.of(platform)
        return Optional[LoaderNames]()

    def platforms(self) -> List[Platform]:
        """The platforms that have a boot set, in `Platform`'s order: what `serve` logs at start."""
        return self._platforms.copy()

    def __eq__(self, other: Self) -> Bool:
        if len(self._platforms) != len(other._platforms):
            return False
        for i in range(len(self._platforms)):
            if self._platforms[i] != other._platforms[i]:
                return False
        return True

    def write_to(self, mut writer: Some[Writer]):
        """The platforms, separated by a comma."""
        for i in range(len(self._platforms)):
            if i > 0:
                writer.write(",")
            writer.write(self._platforms[i])
