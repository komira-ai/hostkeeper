# =============================================================================
# bmc_types.mojo -- the values of a call to a BMC: the power actions and states, the boot devices and flags, the steps and the errors.
# =============================================================================
#
# The types of crates/hostkeeper-console/src/bmc.rs. Each enum is a struct holding its index, with the names the audit line and
# the tool take; `BmcError` is the error of every call to a BMC and prints as its token alone.
# =============================================================================


struct PowerAction(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A power command."""

    comptime STATUS = PowerAction(0)
    """Read the state; send nothing."""
    comptime ON = PowerAction(1)
    """Power on."""
    comptime OFF = PowerAction(2)
    """Power off at once."""
    comptime SOFT = PowerAction(3)
    """Press the power button: the system shuts down in its own time."""
    comptime CYCLE = PowerAction(4)
    """Power off and on again."""
    comptime RESET = PowerAction(5)
    """Reset without powering off."""

    var index: Int

    def __init__(out self, index: Int):
        self.index = index

    def as_str(self) -> String:
        """The action's name, as the audit line and `chassis power` take it."""
        if self.index == 0:
            return String("status")
        if self.index == 1:
            return String("on")
        if self.index == 2:
            return String("off")
        if self.index == 3:
            return String("soft")
        if self.index == 4:
            return String("cycle")
        return String("reset")

    def acknowledgement(self) -> String:
        """What the tool prints when the BMC took the command: `Chassis Power Control: <this>`."""
        if self.index == 0:
            return String()
        if self.index == 1:
            return String("Up/On")
        if self.index == 2:
            return String("Down/Off")
        if self.index == 3:
            return String("Soft")
        if self.index == 4:
            return String("Cycle")
        return String("Reset")

    def __eq__(self, other: Self) -> Bool:
        return self.index == other.index

    def __ne__(self, other: Self) -> Bool:
        return self.index != other.index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct PowerState(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A host's power as its BMC reports it."""

    comptime ON = PowerState(0)
    comptime OFF = PowerState(1)

    var index: Int

    def __init__(out self, index: Int):
        self.index = index

    def __eq__(self, other: Self) -> Bool:
        return self.index == other.index

    def __ne__(self, other: Self) -> Bool:
        return self.index != other.index

    def write_to(self, mut writer: Some[Writer]):
        writer.write("On" if self.index == 0 else "Off")


struct PowerAnswer(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What a power call found and did."""

    var state: PowerState
    """The state before anything was sent."""
    var sent: PowerAction
    """The command sent: `PowerAction.STATUS` when none was."""

    def __init__(out self, state: PowerState, sent: PowerAction):
        self.state = state
        self.sent = sent

    def __eq__(self, other: Self) -> Bool:
        return self.state == other.state and self.sent == other.sent

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct BootDevice(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A device a BMC boots its host from."""

    comptime PXE = BootDevice(0)
    """The network (PXE)."""
    comptime DISK = BootDevice(1)
    """The first disk."""
    comptime BIOS = BootDevice(2)
    """The firmware's setup screen."""

    var index: Int

    def __init__(out self, index: Int):
        self.index = index

    def as_str(self) -> String:
        """The device as `chassis bootdev` and the audit line name it."""
        if self.index == 0:
            return String("pxe")
        if self.index == 1:
            return String("disk")
        return String("bios")

    @staticmethod
    def of_selector(selector: Int) -> Optional[BootDevice]:
        """The device of boot device selector `selector` (bits 5 to 2 of the flags' second byte), if it is one of the three."""
        if selector == 0x1:
            return Optional[BootDevice](BootDevice.PXE)
        if selector == 0x2:
            return Optional[BootDevice](BootDevice.DISK)
        if selector == 0x6:
            return Optional[BootDevice](BootDevice.BIOS)
        return Optional[BootDevice]()

    def __eq__(self, other: Self) -> Bool:
        return self.index == other.index

    def __ne__(self, other: Self) -> Bool:
        return self.index != other.index

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Pxe" if self.index == 0 else ("Disk" if self.index == 1 else "Bios"))


struct BootRequest(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """The boot flags a call sets."""

    var device: BootDevice
    var persistent: Bool
    """For every boot from now on, not only the next one."""
    var efi: Bool
    """Boot in UEFI mode."""

    def __init__(out self, device: BootDevice, persistent: Bool, efi: Bool):
        self.device = device
        self.persistent = persistent
        self.efi = efi

    def __eq__(self, other: Self) -> Bool:
        return self.device == other.device and self.persistent == other.persistent and self.efi == other.efi

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct BootFlags(Copyable, Equatable, Movable):
    """The boot flags a BMC holds, read back. With no valid override, all three are empty."""

    var device: Optional[BootDevice]
    """The device, when the flags are valid and name one of the three."""
    var persistent: Bool
    """The override is for every boot."""
    var efi: Bool
    """The override boots in UEFI mode."""

    def __init__(out self, device: Optional[BootDevice] = Optional[BootDevice](), persistent: Bool = False, efi: Bool = False):
        self.device = device
        self.persistent = persistent
        self.efi = efi

    def __eq__(self, other: Self) -> Bool:
        if Bool(self.device) != Bool(other.device):
            return False
        if self.device and self.device.value() != other.device.value():
            return False
        return self.persistent == other.persistent and self.efi == other.efi

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Step(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The step at which the BMC's answer could not be read or did not acknowledge the command."""

    comptime START = Step(0)
    """The tool could not be started."""
    comptime MAC_READ = Step(1)
    """`MAC_READ`."""
    comptime POWER_STATUS = Step(2)
    """`POWER_STATUS`."""
    comptime POWER_COMMAND = Step(3)
    """The power command."""
    comptime BOOT_DEVICE = Step(4)
    """`chassis bootdev`."""
    comptime BOOT_FLAGS = Step(5)
    """`BOOT_FLAGS_READ`."""
    comptime PAYLOAD_STATUS = Step(6)
    """`PAYLOAD_STATUS` of `sol.mojo`."""

    var index: Int

    def __init__(out self, index: Int):
        self.index = index

    def __eq__(self, other: Self) -> Bool:
        return self.index == other.index

    def __ne__(self, other: Self) -> Bool:
        return self.index != other.index

    def write_to(self, mut writer: Some[Writer]):
        """The step's name as Rust's `{:?}` of the enum writes it."""
        if self.index == 0:
            writer.write("Start")
        elif self.index == 1:
            writer.write("MacRead")
        elif self.index == 2:
            writer.write("PowerStatus")
        elif self.index == 3:
            writer.write("PowerCommand")
        elif self.index == 4:
            writer.write("BootDevice")
        elif self.index == 5:
            writer.write("BootFlags")
        else:
            writer.write("PayloadStatus")


struct BmcError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a call to a BMC did not do what it was asked. The text is the refusal's token and holds nothing of the tool's."""

    comptime UNREACHABLE = 0
    """Nothing answered at the address, or the tool gave no answer in time (`device_unreachable`)."""
    comptime BUSY = 1
    """The BMC has no free session (`bmc_busy`)."""
    comptime AUTH_FAILED = 2
    """The BMC refused the credential (`bmc_auth_failed`)."""
    comptime ADDRESS_MISMATCH = 3
    """The BMC at the address has another MAC than the host's record; nothing was sent to it (`address_mismatch`)."""
    comptime SOL_BUSY = 4
    """Another holder has the BMC's Serial over LAN payload, or took it from this session (`bmc_sol_busy`)."""
    comptime FAILED = 5
    """The tool could not be started, or an answer at `step` could not be read or did not acknowledge the command
    (`bmc_failed at <step>`)."""

    var kind: Int
    var step: Step
    """For `FAILED`, the step."""

    def __init__(out self, kind: Int, step: Step = Step.START):
        self.kind = kind
        self.step = step

    @staticmethod
    def failed(step: Step) -> Self:
        """The error `FAILED` at `step`."""
        return Self(Self.FAILED, step)

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        return self.kind != Self.FAILED or self.step == other.step

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.UNREACHABLE:
            writer.write("device_unreachable")
        elif self.kind == Self.BUSY:
            writer.write("bmc_busy")
        elif self.kind == Self.AUTH_FAILED:
            writer.write("bmc_auth_failed")
        elif self.kind == Self.ADDRESS_MISMATCH:
            writer.write("address_mismatch")
        elif self.kind == Self.SOL_BUSY:
            writer.write("bmc_sol_busy")
        else:
            writer.write("bmc_failed at ", self.step)
