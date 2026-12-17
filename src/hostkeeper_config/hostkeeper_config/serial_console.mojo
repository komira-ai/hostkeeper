# =============================================================================
# serial_console.mojo -- the serial console baseline of a Linux server.
# =============================================================================
#
# The port of crates/hostkeeper-config/src/serial_console.rs: the port the
# kernel's console, GRUB's terminal and a login prompt use, and the two files
# that put them there. The network install's seed writes these files at
# install, and the daemon keeps them on a host whose daemon config names the
# port (`serial_console`), so both write the same bytes.
#
#   * `GRUB_CONSOLE_FILE`, `SerialConsole.grub_defaults`: the kernel's
#     `console=tty0 console=<port>,115200n8`, and on a `ttyS<n>` port GRUB's
#     terminal on that port too. An Arm `ttyAMA<n>` port has no GRUB unit and
#     gets the kernel line alone.
#   * The getty's drop-in (`SerialConsole.getty_drop_in_path`, `GETTY_DROP_IN`),
#     which holds the login prompt's port at 115200 baud.
# =============================================================================

from hostkeeper_config._text import all_digits, tail

comptime GRUB_CONSOLE_FILE = "/etc/default/grub.d/99_hostkeeper.cfg"
"""The GRUB defaults file that adds the serial console."""

comptime GETTY_DROP_IN = "[Service]\nExecStart=\nExecStart=-/sbin/agetty -o '-p -- \\\\u' 115200 - $TERM\n"
"""The text of the getty's drop-in: an empty `ExecStart=` clears the stock unit's command, and agetty at 115200 baud alone runs."""

comptime _GETTY_DROP_IN_FILE = "99_hostkeeper.conf"


struct NotASerialPort(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a port was refused."""

    comptime NOT_A_SERIAL_PORT: Int = 0
    """The one kind: the text is no serial port."""

    var kind: Int
    """Which refusal this is: `NOT_A_SERIAL_PORT`."""

    def __init__(out self, kind: Int):
        self.kind = kind

    @staticmethod
    def not_a_serial_port() -> Self:
        """The refusal."""
        return Self(Self.NOT_A_SERIAL_PORT)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        writer.write("is not ttyS<n> or ttyAMA<n>, with n from 0 to 99")


struct SerialConsole(Copyable, Equatable, Movable, Writable):
    """The serial port the kernel's console and a getty use: `ttyS<n>` or `ttyAMA<n>`, `n` from 0 to 99 written with no leading 0, at 115200 baud, 8 bits, no parity."""

    var _port: String

    def __init__(out self, *, _checked: String):
        """For `parse` alone, with a port that keeps the grammar."""
        self._port = _checked.copy()

    @staticmethod
    def parse(text: String) raises NotASerialPort -> SerialConsole:
        """`text` as a port, or `NotASerialPort`."""
        var number = String()
        if text.startswith("ttyAMA"):
            number = tail(text, 6)
        elif text.startswith("ttyS"):
            number = tail(text, 4)
        else:
            raise NotASerialPort.not_a_serial_port()
        var width = number.byte_length()
        var digits = width >= 1 and width <= 2 and all_digits(number)
        # `ttyS01` would name no device: a number is written without a leading 0.
        var canonical = width == 1 or not number.startswith("0")
        if not (digits and canonical):
            raise NotASerialPort.not_a_serial_port()
        return SerialConsole(_checked=text)

    def as_str(self) -> String:
        """The port's name, such as `ttyS1`."""
        return self._port.copy()

    def grub_unit(self) -> Optional[String]:
        """GRUB's `serial --unit` for the port: `n` of a `ttyS<n>`; nothing for a `ttyAMA<n>`, which has no such unit."""
        if self._port.startswith("ttyS"):
            return Optional[String](tail(self._port, 4))
        return Optional[String]()

    def kernel_argument(self) -> String:
        """The kernel argument that puts the kernel's console on the port: `console=ttyS1,115200n8`."""
        return String("console=", self._port, ",115200n8")

    def grub_defaults(self) -> String:
        """The text of `GRUB_CONSOLE_FILE` for the port."""
        var text = String(
            'GRUB_CMDLINE_LINUX="$GRUB_CMDLINE_LINUX console=tty0 ',
            self.kernel_argument(),
            '"\n',
        )
        var unit = self.grub_unit()
        if unit:
            text += String(
                'GRUB_TERMINAL="console serial"\n',
                'GRUB_SERIAL_COMMAND="serial --unit=',
                unit.value(),
                ' --speed=115200"\n',
            )
        return text^

    def getty_unit(self) -> String:
        """The port's getty unit: `serial-getty@ttyS1.service`."""
        return String("serial-getty@", self._port, ".service")

    def getty_drop_in_path(self) -> String:
        """Where the getty's drop-in (`GETTY_DROP_IN`) is: `/etc/systemd/system/serial-getty@ttyS1.service.d/99_hostkeeper.conf`."""
        return String("/etc/systemd/system/", self.getty_unit(), ".d/", _GETTY_DROP_IN_FILE)

    def __eq__(self, other: Self) -> Bool:
        return self._port == other._port

    def __ne__(self, other: Self) -> Bool:
        return self._port != other._port

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._port)
