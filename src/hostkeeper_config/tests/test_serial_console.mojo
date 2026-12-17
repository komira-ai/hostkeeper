# =============================================================================
# test_serial_console.mojo -- the serial console port and the two files of its
# baseline (docs/design/console-broker.md, section 5.2), which the seed and the
# daemon both write. The port of crates/hostkeeper-config/tests/serial_console.rs.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import (
    GETTY_DROP_IN,
    GRUB_CONSOLE_FILE,
    NotASerialPort,
    SerialConsole,
)


def _port(text: String) raises -> SerialConsole:
    return SerialConsole.parse(text)


def _refused(text: String) raises -> NotASerialPort:
    """The error `text` is refused with; raises when it is a serial port."""
    var caught = Optional[NotASerialPort]()
    try:
        _ = SerialConsole.parse(text)
    except e:
        caught = Optional[NotASerialPort](e)
    if not caught:
        raise Error(String("read as a serial port: ") + text)
    return caught.take()


# Proves ttyS<n> and ttyAMA<n> with n from 0 to 99 and no leading 0 are taken,
# and nothing else. Catches a port that names no device being taken, or a real
# one refused.
def test_a_port_is_ttys_or_ttyama_with_a_number_up_to_99() raises:
    var good = List[String]()
    good.append("ttyS0")
    good.append("ttyS1")
    good.append("ttyS10")
    good.append("ttyS99")
    good.append("ttyAMA0")
    good.append("ttyAMA42")
    for i in range(len(good)):
        assert_equal(_port(good[i]).as_str(), good[i])
    var bad = List[String]()
    bad.append("")
    bad.append("ttyS")
    bad.append("ttyS01")
    bad.append("ttyS100")
    bad.append("ttyS1a")
    bad.append("ttyAMA")
    bad.append("ttyAMA00")
    bad.append("ttyUSB0")
    bad.append("COM2")
    bad.append(" ttyS1")
    bad.append("ttyS1 ")
    bad.append("/dev/ttyS1")
    for i in range(len(bad)):
        var refused = _refused(bad[i])
        assert_equal(refused.kind, NotASerialPort.NOT_A_SERIAL_PORT)
        assert_equal(
            String(refused), "is not ttyS<n> or ttyAMA<n>, with n from 0 to 99"
        )
    assert_equal(
        String(NotASerialPort.not_a_serial_port()),
        "is not ttyS<n> or ttyAMA<n>, with n from 0 to 99",
    )


# Proves the fleet's port, COM2 = ttyS1, gets a GRUB file that puts the kernel's
# console and GRUB's terminal on GRUB's unit 1 at 115200 baud, byte for byte.
# Catches a changed byte in the file the seed and the daemon both write.
def test_the_grub_file_of_ttys1_puts_the_kernel_and_grub_on_unit_1() raises:
    var ttys1 = _port("ttyS1")
    assert_equal(GRUB_CONSOLE_FILE, "/etc/default/grub.d/99_hostkeeper.cfg")
    assert_equal(
        ttys1.grub_defaults(),
        'GRUB_CMDLINE_LINUX="$GRUB_CMDLINE_LINUX console=tty0 console=ttyS1,115200n8"\n'
        'GRUB_TERMINAL="console serial"\n'
        'GRUB_SERIAL_COMMAND="serial --unit=1 --speed=115200"\n',
    )
    assert_equal(ttys1.kernel_argument(), "console=ttyS1,115200n8")
    assert_equal(ttys1.grub_unit().value(), "1")
    assert_equal(_port("ttyS12").grub_unit().value(), "12")


# Proves an Arm port gets the kernel line alone and no GRUB unit. Catches an Arm
# port given a GRUB serial unit, which numbers the PC's COM ports only.
def test_an_arm_port_gets_the_kernel_line_alone() raises:
    var arm = _port("ttyAMA0")
    assert_false(Bool(arm.grub_unit()))
    assert_equal(
        arm.grub_defaults(),
        'GRUB_CMDLINE_LINUX="$GRUB_CMDLINE_LINUX console=tty0 console=ttyAMA0,115200n8"\n',
    )


# Proves the getty's drop-in is the port's own, holds agetty at 115200 baud with
# no --keep-baud, and doubles the backslash of \u for systemd. Catches a wrong
# unit or path, a changed baud rate, or a single backslash.
def test_the_getty_drop_in_is_the_ports_own_at_115200_baud() raises:
    var ttys1 = _port("ttyS1")
    assert_equal(ttys1.getty_unit(), "serial-getty@ttyS1.service")
    assert_equal(
        ttys1.getty_drop_in_path(),
        "/etc/systemd/system/serial-getty@ttyS1.service.d/99_hostkeeper.conf",
    )
    assert_equal(
        GETTY_DROP_IN,
        "[Service]\nExecStart=\nExecStart=-/sbin/agetty -o '-p -- \\\\u' 115200 - $TERM\n",
    )
    assert_false("keep-baud" in GETTY_DROP_IN)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
