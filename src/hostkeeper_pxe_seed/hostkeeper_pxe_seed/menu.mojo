# =============================================================================
# menu.mojo -- the boot menus (docs/design/network-install.md, section 4,
# "The boot chain").
# =============================================================================
#
# The port of crates/hostkeeper-pxe-seed/src/menu.rs. GRUB reads the fixed
# `GRUB_CFG`, the same for every machine, whose one command loads the menu of the
# machine's MAC from `hostkeeper/<grub cpu>/<mac>` below GRUB's `$prefix`.
# `MenuRequest.parse` reads that path and `MenuRequest.choose` decides the menu:
# the install menu of a platform, or the local-disk menu. Both menus have one
# entry and no wait.
#
# Deviations from the Rust:
#   * `MenuRequest` owns its two texts where the Rust borrows them.
#   * The answer set Rust's `choose` takes as a `&dyn Fn(MacAddress) ->
#     Option<&Record>` is a type parameter over the trait `AnswerSet`, whose
#     `lookup` returns an owned copy of the record; it takes `mut self`, so a
#     test can see that it was asked.
#   * `Install` and `MenuChoice` carry their kind and fields as structs do in
#     this package; `MenuChoice.kind` is `INSTALL` or `LOCAL_DISK`.
# =============================================================================

from hostkeeper_enrollment.names import MacAddress
from hostkeeper_pxe_seed._text import rsplit, same_optional
from hostkeeper_pxe_seed.inputs import BootServer, IsoName, LinuxPlatform, Record
from hostkeeper_pxe_seed.layout import MENU_DIR, initrd_path, iso_path, kernel_path, seed_dir
from hostkeeper_wire import HostId

comptime GRUB_CFG = "configfile ${prefix}/hostkeeper/${grub_cpu}/${net_default_mac}\n"
"""The fixed `grub.cfg`: one command, which loads the menu of GRUB's CPU and of the MAC GRUB booted from, from the
directory GRUB read this file from."""

comptime LOCAL_DISK_MENU = 'set timeout=0\nset default=0\nmenuentry "Boot the local disk" {\n\texit\n}\n'
"""The menu of every MAC that is not installed: one entry, GRUB's `exit`, which hands the boot back to the firmware to
try its next boot option."""


struct Mode(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Whether `hostkeeper-pxe` gives the boot file by proxyDHCP or the router names it (network-install.md section 3,
    "Two modes, one rule")."""

    var _index: Int

    comptime PROXY = Mode(0)
    """`--mode proxy`: only a MAC of the answer set gets a proxy offer, so a record with no platform installs the
    platform its firmware and GRUB state."""
    comptime ROUTER = Mode(1)
    """`--mode router`: every network-boot client of the LAN reaches GRUB, so the record is where the platform of an
    install is stated, and a record with none is not installed."""

    def __init__(out self, index: Int):
        self._index = index

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        if self == Self.PROXY:
            writer.write("proxy")
        else:
            writer.write("router")


trait AnswerSet(Movable, Deinitable):
    """The answer set `MenuRequest.choose` asks: the records of the MACs that may be installed now."""

    def lookup(mut self, mac: MacAddress) -> Optional[Record]:
        """The record of `mac` when it may be installed now, and nothing for every other MAC (`pxe serve` decides the
        answer set, network-install.md section 3)."""
        ...


struct LocalDiskReason(Copyable, Equatable, Movable, Writable):
    """Why a request got the local-disk menu, for `hostkeeper-pxe`'s log."""

    comptime MALFORMED_MAC: Int = 0
    """The MAC component is not a MAC address."""
    comptime UNKNOWN_CPU: Int = 1
    """The CPU component is not that of a Linux platform this design installs (`mac`)."""
    comptime NOT_IN_ANSWER_SET: Int = 2
    """The MAC is not in the answer set (`mac`)."""
    comptime PLATFORM_DISAGREES: Int = 3
    """The record's platform is not the platform GRUB states (`mac`, `host_id`, `recorded`, `stated`)."""
    comptime NO_PLATFORM: Int = 4
    """Router mode, and the record has no platform (`mac`, `host_id`)."""

    var kind: Int
    """Which reason this is."""
    var mac: Optional[MacAddress]
    """The MAC; every kind but `MALFORMED_MAC` has one."""
    var host_id: Optional[HostId]
    """The record's host id: for `PLATFORM_DISAGREES` and `NO_PLATFORM`."""
    var recorded: Optional[LinuxPlatform]
    """The record's platform: for `PLATFORM_DISAGREES`."""
    var stated: Optional[LinuxPlatform]
    """The platform GRUB states: for `PLATFORM_DISAGREES`."""

    def __init__(
        out self,
        kind: Int,
        mac: Optional[MacAddress],
        host_id: Optional[HostId],
        recorded: Optional[LinuxPlatform],
        stated: Optional[LinuxPlatform],
    ):
        self.kind = kind
        self.mac = mac.copy()
        self.host_id = host_id.copy()
        self.recorded = recorded
        self.stated = stated

    @staticmethod
    def malformed_mac() -> Self:
        """The MAC component is not a MAC address."""
        return Self(
            Self.MALFORMED_MAC,
            Optional[MacAddress](),
            Optional[HostId](),
            Optional[LinuxPlatform](),
            Optional[LinuxPlatform](),
        )

    @staticmethod
    def unknown_cpu(mac: MacAddress) -> Self:
        """The CPU component is not that of a Linux platform this design installs."""
        return Self(
            Self.UNKNOWN_CPU,
            Optional[MacAddress](mac.copy()),
            Optional[HostId](),
            Optional[LinuxPlatform](),
            Optional[LinuxPlatform](),
        )

    @staticmethod
    def not_in_answer_set(mac: MacAddress) -> Self:
        """The MAC is not in the answer set."""
        return Self(
            Self.NOT_IN_ANSWER_SET,
            Optional[MacAddress](mac.copy()),
            Optional[HostId](),
            Optional[LinuxPlatform](),
            Optional[LinuxPlatform](),
        )

    @staticmethod
    def platform_disagrees(
        mac: MacAddress, host_id: HostId, recorded: LinuxPlatform, stated: LinuxPlatform
    ) -> Self:
        """The record's platform is not the platform GRUB states."""
        return Self(
            Self.PLATFORM_DISAGREES,
            Optional[MacAddress](mac.copy()),
            Optional[HostId](host_id.copy()),
            Optional[LinuxPlatform](recorded),
            Optional[LinuxPlatform](stated),
        )

    @staticmethod
    def no_platform(mac: MacAddress, host_id: HostId) -> Self:
        """Router mode, and the record has no platform."""
        return Self(
            Self.NO_PLATFORM,
            Optional[MacAddress](mac.copy()),
            Optional[HostId](host_id.copy()),
            Optional[LinuxPlatform](),
            Optional[LinuxPlatform](),
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and same_optional(self.mac, other.mac)
            and same_optional(self.host_id, other.host_id)
            and same_optional(self.recorded, other.recorded)
            and same_optional(self.stated, other.stated)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        var mac = String(self.mac.value()) if self.mac else String()
        var host_id = String(self.host_id.value()) if self.host_id else String()
        if self.kind == Self.MALFORMED_MAC:
            writer.write("the menu path's MAC is not well-formed")
        elif self.kind == Self.UNKNOWN_CPU:
            writer.write(mac, ": the menu path's CPU is not x86_64 or arm64, a platform this server installs")
        elif self.kind == Self.NOT_IN_ANSWER_SET:
            writer.write(mac, ": not in the answer set")
        elif self.kind == Self.PLATFORM_DISAGREES:
            var recorded = String(self.recorded.value()) if self.recorded else String()
            var stated = String(self.stated.value()) if self.stated else String()
            writer.write(
                mac, ": the record of host ", host_id, " is ", recorded, ", and GRUB states ", stated
            )
        else:
            writer.write(mac, ": the record of host ", host_id, " has no platform, which router mode needs")


struct Install(Copyable, Equatable, Movable, Writable):
    """An install `MenuRequest.choose` decided: the machine's MAC, its record, and the platform to install, which is the
    record's, or in proxy mode the one GRUB stated when the record has none. Only `MenuRequest.choose` makes one, so a
    seed (`hostkeeper_pxe_seed.seed.seed`) cannot be made for a platform its menu did not choose."""

    var _mac: MacAddress
    var _record: Record
    var _platform: LinuxPlatform

    def __init__(out self, *, _mac: MacAddress, _record: Record, _platform: LinuxPlatform):
        """For `choose` alone."""
        self._mac = _mac.copy()
        self._record = _record.copy()
        self._platform = _platform

    def mac(self) -> MacAddress:
        """The MAC the machine booted from."""
        return self._mac.copy()

    def record(self) -> Record:
        """The machine's record."""
        return self._record.copy()

    def platform(self) -> LinuxPlatform:
        """The platform to install."""
        return self._platform

    def menu(self, server: BootServer, iso: IsoName) -> String:
        """The install menu of this install (`install_menu`), whose ISO is `iso`: the served name of the live-server ISO
        of `Install.platform`."""
        return install_menu(server, self._platform, iso, self._mac)

    def __eq__(self, other: Self) -> Bool:
        return self._mac == other._mac and self._record == other._record and self._platform == other._platform

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("install ", self._platform, " on ", self._mac, " as host ", self._record.host_id)


struct MenuChoice(Copyable, Equatable, Movable, Writable):
    """The menu `MenuRequest.choose` gave."""

    comptime INSTALL: Int = 0
    """Install on the machine (`install`)."""
    comptime LOCAL_DISK: Int = 1
    """Boot the local disk (`reason`)."""

    var kind: Int
    """Which menu this is."""
    var install: Optional[Install]
    """For `INSTALL`: the install."""
    var reason: Optional[LocalDiskReason]
    """For `LOCAL_DISK`: why."""

    def __init__(out self, kind: Int, install: Optional[Install], reason: Optional[LocalDiskReason]):
        self.kind = kind
        self.install = install.copy()
        self.reason = reason.copy()

    @staticmethod
    def for_install(install: Install) -> Self:
        """Install on the machine."""
        return Self(Self.INSTALL, Optional[Install](install.copy()), Optional[LocalDiskReason]())

    @staticmethod
    def local_disk(reason: LocalDiskReason) -> Self:
        """Boot the local disk, for `reason`."""
        return Self(Self.LOCAL_DISK, Optional[Install](), Optional[LocalDiskReason](reason.copy()))

    def is_install(self) -> Bool:
        """Whether this is an install."""
        return self.kind == Self.INSTALL

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and same_optional(self.install, other.install)
            and same_optional(self.reason, other.reason)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.install:
            writer.write(self.install.value())
        elif self.reason:
            writer.write("local disk: ", self.reason.value())


struct MenuRequest(Copyable, Equatable, Movable, Writable):
    """A request for the menu of a MAC: the last two components of a TFTP path `.../hostkeeper/<cpu>/<mac>`, as GRUB
    filled them in, not yet checked."""

    var cpu: String
    """The CPU component."""
    var mac: String
    """The MAC component."""

    def __init__(out self, cpu: String, mac: String):
        self.cpu = cpu.copy()
        self.mac = mac.copy()

    @staticmethod
    def parse(path: String) -> Optional[MenuRequest]:
        """The request of a TFTP path whose last three `/`-separated components are `MENU_DIR`, the CPU and the MAC;
        nothing for every other path, which is no menu."""
        var components = rsplit(path, 47)
        if len(components) < 3 or components[2] != MENU_DIR:
            return Optional[MenuRequest]()
        return Optional[MenuRequest](MenuRequest(components[1], components[0]))

    def choose[A: AnswerSet](self, mode: Mode, mut answers: A) -> MenuChoice:
        """The menu of this request. `answers` gives the record of a MAC that may be installed now, and nothing for
        every other MAC. It is not asked for a MAC that is not well-formed or a CPU this design does not install.

        The install menu is chosen exactly when the MAC is well-formed and in the answer set, the CPU is that of a Linux
        platform, and the record's platform is that platform; or, in proxy mode, the record has no platform. Every
        other request gets the local-disk menu, with the reason."""
        var mac: MacAddress
        try:
            mac = MacAddress.parse(self.mac)
        except:
            return MenuChoice.local_disk(LocalDiskReason.malformed_mac())
        var stated_cpu = LinuxPlatform.from_grub_cpu(self.cpu)
        if not stated_cpu:
            return MenuChoice.local_disk(LocalDiskReason.unknown_cpu(mac))
        var stated = stated_cpu.value()
        var found = answers.lookup(mac)
        if not found:
            return MenuChoice.local_disk(LocalDiskReason.not_in_answer_set(mac))
        var record = found.take()
        if record.platform:
            var recorded = record.platform.value()
            if recorded == stated:
                return MenuChoice.for_install(Install(_mac=mac, _record=record, _platform=stated))
            return MenuChoice.local_disk(LocalDiskReason.platform_disagrees(mac, record.host_id, recorded, stated))
        if mode == Mode.PROXY:
            return MenuChoice.for_install(Install(_mac=mac, _record=record, _platform=stated))
        return MenuChoice.local_disk(LocalDiskReason.no_platform(mac, record.host_id))

    def __eq__(self, other: Self) -> Bool:
        return self.cpu == other.cpu and self.mac == other.mac

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(MENU_DIR, "/", self.cpu, "/", self.mac)


def install_menu(server: BootServer, platform: LinuxPlatform, iso: IsoName, mac: MacAddress) -> String:
    """The install menu of `platform` for the machine of `mac`: one entry, no wait. It loads the platform's kernel and
    initrd from the boot server by HTTP, with the URL of the live-server ISO served as `iso`, `autoinstall`, and the
    NoCloud seed of the MAC. The `;` of `ds=nocloud;s=...` is escaped, where it would otherwise end GRUB's command."""
    var device = server.grub_device()
    var text = String("set timeout=0\nset default=0\n")
    text += String('menuentry "Install Ubuntu 26.04 and hostkeeper (', platform, ')" {\n')
    text += String(
        "\tlinux ",
        device,
        kernel_path(platform),
        " ip=dhcp url=",
        server.url(iso_path(iso)),
        " autoinstall ds=nocloud\\;s=",
        server.url(seed_dir(mac)),
        "\n",
    )
    text += String("\tinitrd ", device, initrd_path(platform), "\n}\n")
    return text^
