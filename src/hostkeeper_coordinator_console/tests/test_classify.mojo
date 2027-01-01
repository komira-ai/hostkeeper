# =============================================================================
# test_classify.mojo -- the classes a probe finds in a serial console's bytes, from pieces of bytes as they came (classify.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-coordinator/src/console/classify_tests.rs): no_byte_is_silent,
# a_login_prompt_is_a_line_that_ends_with_login,
# a_kernel_line_is_its_stamp_and_text_before_a_later_one_is_not_firmware,
# the_firmware_is_the_text_before_the_kernels_first_line, bytes_of_no_class_are_other_output,
# escapes_are_taken_out_and_lines_are_bounded.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.console import ConsoleProbeClass

from hostkeeper_coordinator_console.classify import MAX_EVIDENCE, MAX_LINE, Reading, Seen

comptime _SILENT = ConsoleProbeClass.CONSOLE_PROBE_CLASS_SILENT
comptime _LOGIN = ConsoleProbeClass.CONSOLE_PROBE_CLASS_LOGIN_PROMPT
comptime _KERNEL = ConsoleProbeClass.CONSOLE_PROBE_CLASS_KERNEL_OUTPUT
comptime _FIRMWARE = ConsoleProbeClass.CONSOLE_PROBE_CLASS_FIRMWARE_OUTPUT
comptime _OTHER = ConsoleProbeClass.CONSOLE_PROBE_CLASS_OTHER_OUTPUT


def _seen(pieces: List[List[UInt8]]) -> Seen:
    var reading = Reading()
    for i in range(len(pieces)):
        reading.take(Span(pieces[i]))
    return reading.finish()


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var raw = text.as_bytes()
    for i in range(len(raw)):
        out.append(raw[i])
    return out^


def _one(text: String) -> List[List[UInt8]]:
    var out = List[List[UInt8]]()
    out.append(_bytes(text))
    return out^


def _found(pieces: List[List[UInt8]]) -> List[String]:
    """Each finding as `<class value>:<evidence>`."""
    var seen = _seen(pieces)
    var out = List[String]()
    for i in range(len(seen.findings)):
        out.append(String(seen.findings[i].class_.value, ":", seen.findings[i].evidence))
    return out^


def _is(found: List[String], *expected: String) raises:
    assert_equal(len(found), len(expected))
    var i = 0
    for e in expected:
        assert_equal(found[i], e)
        i += 1


def _e(class_value: Int, evidence: String) -> String:
    return String(class_value, ":", evidence)


def _pieces(*texts: String) -> List[List[UInt8]]:
    var out = List[List[UInt8]]()
    for t in texts:
        out.append(_bytes(t))
    return out^


# Proves: no byte read is one `silent` finding with no evidence and not from the boot; the bytes are counted over the pieces.
# Catches: a probe of a dead console reporting nothing, and a byte count that resets at a piece.
def test_no_byte_is_silent() raises:
    var nothing = _seen(List[List[UInt8]]())
    assert_equal(Int(nothing.bytes), 0)
    assert_false(nothing.from_boot)
    _is(_found(List[List[UInt8]]()), _e(_SILENT, ""))
    assert_equal(Int(_seen(_pieces("ab", "c")).bytes), 3)


# Proves: a login prompt is a line that ends with `login:`, whatever follows it (blanks, a line end, a carriage return before it)
# and wherever the pieces were cut; a line that only contains the word is other output.
# Catches: a prompt missed when it arrives in three writes, and a `Login incorrect` line taken for a prompt.
def test_a_login_prompt_is_a_line_that_ends_with_login() raises:
    _is(_found(_pieces("node-02 login: ")), _e(_LOGIN, "node-02 login:"))
    _is(_found(_pieces("node-02 login:\r\n")), _e(_LOGIN, "node-02 login:"))
    _is(_found(_pieces("\rnode-02 login:   ")), _e(_LOGIN, "node-02 login:"))
    _is(_found(_pieces("Ubuntu 24.04 LTS\r\n\r\nnode", "-02 lo", "gin: ")), _e(_LOGIN, "node-02 login:"))
    _is(_found(_pieces("Login incorrect\r\nlogins: none\r\n")), _e(_OTHER, "Login incorrect"))


# Proves: a kernel line is its stamp and text; text before a later kernel line is not firmware when the stamp is not zero; lines
# that only look like a stamp are other output.
# Catches: a systemd status line taken for a kernel line, and a stamp without its digits accepted.
def test_a_kernel_line_is_its_stamp_and_text_before_a_later_one_is_not_firmware() raises:
    var line = "Press <DEL> to run setup\r\n[ 4211.000001] eth0: link up\r\n"
    _is(_found(_pieces(line)), _e(_KERNEL, "[ 4211.000001] eth0: link up"))
    assert_false(_seen(_pieces(line)).from_boot)
    var not_kernel = List[String]()
    not_kernel.append("[  OK  ] Started ssh.service")
    not_kernel.append("[5] item")
    not_kernel.append("[12.] item")
    not_kernel.append("[.5] item")
    not_kernel.append("[1.x] item")
    not_kernel.append("[1x.5] item")
    not_kernel.append("[ 1.5 item")
    not_kernel.append("[] item")
    for i in range(len(not_kernel)):
        _is(_found(_pieces(not_kernel[i])), _e(_OTHER, not_kernel[i]))


# Proves: the firmware is the text before the kernel's first line (stamp zero), which also says the bytes are from the boot; a
# login prompt or systemd status after the last kernel line ends what the firmware may claim; a second first line claims no second
# firmware; across a reboot the findings are the kernel's last line, the firmware's and the new login prompt.
# Catches: a running system's shutdown text reported as firmware, and a firmware claimed twice.
def test_the_firmware_is_the_text_before_the_kernels_first_line() raises:
    var boot = _seen(
        _pieces("\x1b[2J\x1b[1;1HPress <DEL> to run setup\r\n\x1b[0m\r\n[    0.000000] Linux version 6.8.0\r\n")
    )
    assert_true(boot.from_boot)
    assert_equal(len(boot.findings), 2)
    assert_equal(boot.findings[0].class_.value, _FIRMWARE)
    assert_equal(boot.findings[0].evidence, "Press <DEL> to run setup")
    assert_equal(boot.findings[1].class_.value, _KERNEL)
    assert_equal(boot.findings[1].evidence, "[    0.000000] Linux version 6.8.0")

    var off = "\x1b[2J\r\n[    0.000000] Linux version 6.8.0\r\n"
    assert_true(_seen(_pieces(off)).from_boot)
    _is(_found(_pieces(off)), _e(_KERNEL, "[    0.000000] Linux version 6.8.0"))

    var befores = List[String]()
    befores.append("Ubuntu 24.04 LTS node-02 ttyS1\r\nnode-02 login: \r\n")
    befores.append("Ubuntu 24.04 LTS node-02 ttyS1\r\n[  OK  ] Reached target System Reboot.\r\n")
    for i in range(len(befores)):
        var read = _seen(_pieces(befores[i], "[    0.000000] Linux version 6.8.0\r\n"))
        assert_true(read.from_boot, befores[i])
        for j in range(len(read.findings)):
            assert_true(read.findings[j].class_.value != _FIRMWARE, befores[i])
    _is(
        _found(_pieces("[    0.000000] one\r\nIntel(R) Boot Agent\r\n[    0.000000] two\r\n")),
        _e(_KERNEL, "[    0.000000] one"),
    )
    _is(
        _found(
            _pieces(
                "Stopping services\r\n[ 4211.000001] reboot: Restarting system\r\n",
                "Intel(R) Boot Agent GE v1.5.88\r\n",
                "[    0.000000] Linux version 6.8.0\r\nnode-02 login: ",
                "\r\n[    0.000000] again\r\nlater text\r\n",
            )
        ),
        _e(_KERNEL, "[ 4211.000001] reboot: Restarting system"),
        _e(_FIRMWARE, "Intel(R) Boot Agent GE v1.5.88"),
        _e(_LOGIN, "node-02 login:"),
    )


# Proves: bytes of no other class are other output, a line of control bytes is other output with no evidence, and firmware text
# with no kernel line after it is other output.
# Catches: a shell prompt reported as silence, and firmware claimed before the kernel is seen.
def test_bytes_of_no_class_are_other_output() raises:
    _is(_found(_pieces("root@node-02:~# ")), _e(_OTHER, "root@node-02:~#"))
    _is(_found(_pieces("\x00\x00\x07\x7f\x1b[0m\x1b7\r\n\r\n")), _e(_OTHER, ""))
    _is(_found(_pieces("Press <DEL> to run setup\r\n")), _e(_OTHER, "Press <DEL> to run setup"))


# Proves: escape sequences are taken out across pieces, a line is bounded at MAX_LINE bytes and its evidence at MAX_EVIDENCE bytes
# on a character boundary, and a byte that is not text reads as the replacement character.
# Catches: an escape that splits a word, an unbounded line and evidence cut in the middle of a character.
def test_escapes_are_taken_out_and_lines_are_bounded() raises:
    _is(_found(_pieces("\x1b[1;3", "2mnode-02\x1b", "[0m\tlogin:")), _e(_LOGIN, "node-02 login:"))
    var raw = _bytes("\x1b\x1b[31mred\x1bcfull")
    raw.append(0xFF)
    var pieces = List[List[UInt8]]()
    pieces.append(raw^)
    _is(_found(pieces^), _e(_OTHER, "redfull\uFFFD"))
    var long = String("")
    for _ in range(MAX_LINE):
        long += "x"
    long += " login:"
    var cut = String("")
    for _ in range(MAX_EVIDENCE):
        cut += "x"
    _is(_found(_pieces(long)), _e(_OTHER, cut))
    var wide = String("")
    var half = String("")
    for _ in range(MAX_EVIDENCE):
        wide += "\u00e9"
    for _ in range(MAX_EVIDENCE // 2):
        half += "\u00e9"
    _is(_found(_pieces(wide)), _e(_OTHER, half))
    var odd = String("a")
    for _ in range(MAX_EVIDENCE // 2 - 1):
        odd += "\u00e9"
    _is(_found(_pieces(String("a", wide))), _e(_OTHER, odd))


# Proves: the count of bytes read stops at the largest number and does not wrap: a reading that has counted up to it counts no more.
# Catches: a count that wraps to a small number after the most, which would report a probe of a flood as silent.
def test_the_count_of_bytes_stops_at_the_largest_number() raises:
    var reading = Reading()
    reading._bytes = UInt64(18446744073709551615) - UInt64(1)
    reading.take(String("abc").as_bytes())
    assert_true(reading.bytes() == UInt64(18446744073709551615))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
