# =============================================================================
# test_mac_panic.mojo -- a Mac's kernel panic reports, parsed and classified: each fixture gives exactly the expected report and
# record, compared whole; the timestamps, the ids and the classes at their edges.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/mac_panic.rs, all 14 tests (the same names, in Mojo's style), over the fixtures of
# `tests/fixtures/mac_health` staged at `fixtures/mac_health`.
#
# Not ported: none.
#
# Where the Mojo differs from the Rust: a `PanicReport` is compared field by field and its record through `describe` (the
# generated `HardwareEvent` has no equality); the text a test builds with a repeated letter is `repeat`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import HardwareComponent, HardwareEventState, HardwareSeverity

from hostkeeper_daemon_health.health_bounds import MAX_EVENT_ID, MAX_MESSAGE
from hostkeeper_daemon_health.mac_panic import (
    BOARD,
    FILE_ID_PREFIX,
    MAX_INCIDENT,
    PANIC_HARDWARE,
    PANIC_SOFTWARE,
    PANIC_SOURCE,
    PanicClass,
    PanicReport,
    classify,
    file_event_id,
    is_candidate,
    parse,
    parse_timestamp,
)
from hostkeeper_daemon_health.testing_core import repeat
from hostkeeper_daemon_health.testing_mac import BOOT, fixture_bytes, record
from hostkeeper_daemon_health.testing_smart import describe

comptime FILE_TIME: UInt64 = 1_795_000_123
"""When the fixtures' files were last modified, as their reader would say."""

comptime SERROR_LINE = 'panic(cpu 4 caller 0xfffffe0012345678): "SError interrupt, ESR 0xbe000011" @AppleARMPlatform.cpp:1234'


def _parsed(name: String) raises -> PanicReport:
    var report = parse(name, Span(fixture_bytes(name)), FILE_TIME)
    assert_true(Bool(report), name + " is a panic report")
    return report.take()


def _panic_event(
    event_id: String, time_unix: UInt64, severity: Int, code: String, message: String, raw: String, previous: Bool
) -> String:
    return describe(
        record(
            HardwareComponent.HARDWARE_COMPONENT_BOARD,
            BOARD,
            PANIC_SOURCE,
            code,
            event_id,
            time_unix,
            severity,
            HardwareEventState.HARDWARE_EVENT_STATE_EVENT,
            message,
            raw,
            "",
            previous,
        )
    )


# Proves the SError report gives the Mac record of the design's section 2.2: board, critical, `panic_hardware`, its incident id in
# lower case, the header's time and the panic line as `raw`. Catches an SError read as software, or the id left in upper case.
def test_an_serror_report_is_a_critical_hardware_record() raises:
    var report = _parsed("serror.panic")
    assert_equal(report.event_id, "panic:2b6f9c1e-7d1a-4c3e-9f20-6a1d0e5b8c44")
    assert_equal(report.time_unix, UInt64(1_795_143_600))
    assert_equal(report.panic_line, String(SERROR_LINE))
    assert_true(report.class_ == PanicClass.serror())
    assert_equal(
        describe(report.event(BOOT)),
        _panic_event(
            "panic:2b6f9c1e-7d1a-4c3e-9f20-6a1d0e5b8c44",
            1_795_143_600,
            HardwareSeverity.HARDWARE_SEVERITY_CRITICAL,
            PANIC_HARDWARE,
            "Kernel panic (SError), suspected hardware fault",
            SERROR_LINE,
            True,
        ),
    )


# Proves a `.ips` report whose header says `bug_type` 210 is read as a panic, and that an AMCC fault is hardware; its time is read
# with its offset from UTC. Catches an `.ips` panic passed over, or an AMCC fault read as software.
def test_an_amcc_report_in_ips_form_is_hardware() raises:
    var report = _parsed("amcc.ips")
    assert_equal(report.event_id, "panic:0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0")
    assert_equal(report.time_unix, UInt64(1_795_260_600))
    assert_true(report.class_ == PanicClass.amcc())
    var event = report.event(BOOT)
    assert_equal(event.code, PANIC_HARDWARE)
    assert_equal(event.severity.value, HardwareSeverity.HARDWARE_SEVERITY_CRITICAL)
    assert_equal(event.message, "Kernel panic (AMCC memory controller fault), suspected hardware fault")


# Proves every software class is a warning of `panic_software`, with its own message: the SoC watchdog, a userspace watchdog naming
# its process, a kernel extension that is not Apple's, and anything else. Catches a watchdog or a kernel extension read as
# hardware, or a class with another class's message.
def test_watchdogs_kernel_extensions_and_other_panics_are_software_warnings() raises:
    var names = List[String]()
    names.append("soc-watchdog.panic")
    names.append("userspace-watchdog.panic")
    names.append("kext.panic")
    names.append("software.panic")
    var ids = List[String]()
    ids.append("panic:1a2b3c4d-2222-3333-4444-555555555555")
    ids.append("panic:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
    ids.append("panic:12345678-90ab-cdef-1234-567890abcdef")
    ids.append("panic:fedcba98-7654-3210-fedc-ba9876543210")
    var times = List[UInt64]()
    times.append(1_795_353_330)
    times.append(1_795_471_262)
    times.append(1_795_514_400)
    times.append(1_795_579_506)
    var classes = List[PanicClass]()
    classes.append(PanicClass.soc_watchdog())
    classes.append(PanicClass.userspace_watchdog("WindowServer"))
    classes.append(PanicClass.kext("com.example.driver.netcard"))
    classes.append(PanicClass.software())
    var messages = List[String]()
    messages.append("Kernel panic (SoC watchdog), software or load")
    messages.append("Kernel panic (userspace watchdog: WindowServer), software or load")
    messages.append("Kernel panic in kernel extension com.example.driver.netcard")
    messages.append("Kernel panic (software)")
    for i in range(len(names)):
        var report = _parsed(names[i])
        assert_equal(report.event_id, ids[i], names[i])
        assert_equal(report.time_unix, times[i], names[i])
        assert_true(report.class_ == classes[i], names[i])
        assert_true(report.panic_line.startswith("panic(cpu "), names[i])
        var event = report.event(BOOT)
        assert_equal(event.code, PANIC_SOFTWARE, names[i])
        assert_equal(event.severity.value, HardwareSeverity.HARDWARE_SEVERITY_WARNING, names[i])
        assert_equal(event.message, messages[i], names[i])
        assert_equal(event.raw, report.panic_line, names[i])


# Proves a report in the text form, with no JSON and no incident id, is known by its file's name and timed by the file, its panic
# line read as printed. Catches a text report with no id, or timed at 0.
def test_a_text_report_is_known_by_its_file_name_and_time() raises:
    var report = _parsed("text.panic")
    assert_equal(report.event_id, "panic:file:28d4040ef8ab122a")
    assert_equal(report.time_unix, FILE_TIME)
    assert_equal(
        report.panic_line,
        "panic(cpu 0 caller 0xffffff8012345678): Kernel trap at 0xffffff8012345678, type 14=page fault, registers:",
    )
    assert_true(report.class_ == PanicClass.software())
    assert_equal(file_event_id("text.panic"), report.event_id)


# Proves a report cut short in its body keeps its header's id and time, and its panic line is read from the JSON text there is (to
# the escaped line end, escaped quotes read as quotes), and classified. Catches a cut report lost whole, or its panic line left
# with its escapes.
def test_a_report_cut_short_keeps_its_header_and_its_panic_line() raises:
    var report = _parsed("truncated.panic")
    assert_equal(report.event_id, "panic:99999999-8888-7777-6666-555555555555")
    assert_equal(report.time_unix, UInt64(1_795_654_923))
    assert_equal(
        report.panic_line,
        'panic(cpu 5 caller 0xfffffe0078901234): "SError interrupt, ESR 0xbe000000" @AppleARMPlatform.cpp:1234',
    )
    assert_true(report.class_ == PanicClass.serror())


# Proves an empty `.panic` file is still a panic, with no panic line: a warning, no `raw`. Catches an empty report dropped, or
# read as a hardware fault.
def test_an_empty_panic_report_is_a_record_with_no_raw() raises:
    var report = _parsed("empty.panic")
    assert_equal(report.event_id, "panic:file:338fed85e676a0e7")
    assert_true(report.class_ == PanicClass.unreadable())
    var event = report.event(BOOT)
    assert_equal(event.raw, "")
    assert_equal(event.code, PANIC_SOFTWARE)
    assert_equal(event.message, "Kernel panic (its report has no panic line)")


# Proves a `.ips` report that is not a kernel panic (an app's crash), one whose header is not JSON, one with no `bug_type` and one
# that is empty are no panic reports; a number `bug_type` of 210 is one. Catches an app's crash held as a kernel panic.
def test_ips_reports_that_are_not_panics_are_passed_over() raises:
    assert_false(Bool(parse("app-crash.ips", Span(fixture_bytes("app-crash.ips")), FILE_TIME)))
    assert_false(Bool(parse("x.ips", "not json\n{}".as_bytes(), FILE_TIME)))
    assert_false(Bool(parse("x.ips", '{"timestamp":"x"}\n{}'.as_bytes(), FILE_TIME)))
    assert_false(Bool(parse("x.ips", "".as_bytes(), FILE_TIME)))
    assert_false(Bool(parse("x.ips", '{"bug_type":[210]}\n{}'.as_bytes(), FILE_TIME)))
    assert_false(Bool(parse("x.ips", '{"bug_type":211}\n{}'.as_bytes(), FILE_TIME)))
    var numbered = parse("x.ips", '{"bug_type":210}\npanic(cpu 1 caller 0x1): watchdog\n'.as_bytes(), FILE_TIME)
    assert_true(Bool(numbered), "a number bug_type of 210 is a panic")
    assert_true(numbered.value().class_ == PanicClass.soc_watchdog())
    assert_equal(numbered.value().time_unix, FILE_TIME, "no timestamp: the file's time")


# Proves the `.panic` and the `.ips` report of one panic (ids differing only by case) give one record id, and the record is the
# same. Catches one panic held twice.
def test_two_reports_of_one_panic_are_one_record() raises:
    var panic = _parsed("serror.panic")
    var ips = _parsed("serror-copy.ips")
    assert_equal(panic.event_id, ips.event_id)
    assert_equal(describe(panic.event(BOOT)), describe(ips.event(BOOT)))


# Proves an incident id that cannot be the record's id (too long, not hex, empty) gives way to the body's `incident`, then to the
# file's name; the header's time gives way to the body's `date`, then to the file's. Catches a record whose id is past its bound or
# holds more than hex digits and dashes.
def test_an_unusable_incident_id_or_time_falls_back_in_order() raises:
    var long = repeat("a", MAX_INCIDENT + 1)
    var first = parse(
        "r.panic",
        (
            '{"bug_type":"210","incident_id":"'
            + long
            + '","timestamp":"yesterday"}\n{"incident":"ABCD-EF01","date":"2026-11-20 03:00:00.41 +0000",'
            + '"panicString":"panic(cpu 0 caller 0x1): x"}'
        ).as_bytes(),
        FILE_TIME,
    )
    assert_true(Bool(first))
    assert_equal(first.value().event_id, "panic:abcd-ef01")
    assert_equal(first.value().time_unix, UInt64(1_795_143_600))
    var ids = List[String]()
    ids.append("")
    ids.append("   ")
    ids.append("2b6f9c1e/../x")
    ids.append(long)
    for i in range(len(ids)):
        var report = parse(
            "r.panic", ('{"bug_type":"210","incident_id":"' + ids[i] + '"}\n{}').as_bytes(), FILE_TIME
        )
        assert_true(Bool(report), ids[i])
        assert_equal(report.value().event_id, file_event_id("r.panic"), ids[i])
        assert_true(report.value().event_id.startswith(FILE_ID_PREFIX))
        assert_true(report.value().event_id.byte_length() <= MAX_EVENT_ID)
        assert_equal(report.value().time_unix, FILE_TIME)
        assert_true(report.value().class_ == PanicClass.unreadable(), "no panic line")
    var longest = repeat("b", MAX_INCIDENT)
    var report = parse("r.panic", ('{"bug_type":"210","incident_id":"' + longest + '"}').as_bytes(), FILE_TIME)
    assert_true(Bool(report))
    assert_equal(report.value().event_id, "panic:" + longest)
    assert_equal(report.value().event_id.byte_length(), MAX_EVENT_ID)


# Proves a panic body whose `panicString` holds no panic line is read by the panic line found elsewhere in the file, and with none
# at all is unreadable. Catches a panic line in another field lost.
def test_a_body_with_no_panic_line_in_its_panic_string_is_scanned() raises:
    var report = parse(
        "r.panic",
        (
            '{"bug_type":"210"}\n{"panicString":"Debugger message","otherString":'
            + '"panic(cpu 9 caller 0x2): AMCC fault"}'
        ).as_bytes(),
        FILE_TIME,
    )
    assert_true(Bool(report))
    assert_equal(report.value().panic_line, 'panic(cpu 9 caller 0x2): AMCC fault"}')
    assert_true(report.value().class_ == PanicClass.amcc())


# Proves a record is of the boot before only when it happened before this boot began, and never when the boot's start is not
# known. Catches a panic of this boot read as the boot before's, or any panic of an unknown boot.
def test_a_record_is_of_the_boot_before_only_when_it_happened_before_it() raises:
    var report = _parsed("serror.panic")
    assert_true(report.event(report.time_unix + 1).of_previous_boot)
    assert_false(report.event(report.time_unix).of_previous_boot)
    assert_false(report.event(0).of_previous_boot)


# Proves the classes at their edges: case is not minded; hardware wins over a watchdog and a kernel extension; a userspace watchdog
# with no process named; Apple's kernel extensions are not named, a list that ends at a blank line or that names only Apple's is
# software; a process name is cut to its bound. Catches a class decided by case, or a list read past its blank line.
def test_the_classes_at_their_edges() raises:
    assert_true(classify("panic(cpu 1): serror on watchdog") == PanicClass.serror())
    assert_true(classify("panic(cpu 1): Amcc0 fault") == PanicClass.amcc())
    assert_true(classify("panic(cpu 1): Userspace Watchdog timeout") == PanicClass.userspace_watchdog(""))
    assert_equal(
        PanicClass.userspace_watchdog("").message(), "Kernel panic (userspace watchdog), software or load"
    )
    assert_true(
        classify("panic(cpu 1): watchdog timeout: no successful checkins from ") == PanicClass.userspace_watchdog("")
    )
    var long = repeat("p", 100)
    var cut = classify("panic(cpu 1): no successful checkins from " + long + " in 90 seconds")
    assert_true(cut == PanicClass.userspace_watchdog(repeat("p", 48)))
    var apple_only = (
        "panic(cpu 1): data abort\nKernel Extensions in backtrace:\n  com.apple.iokit.IOPCIFamily(2.9)\n\n"
        + "  com.example.later(1.0)\n"
    )
    assert_true(classify(apple_only) == PanicClass.software())
    var no_list = "panic(cpu 1): data abort\nKernel Extensions in backtrace:\n"
    assert_true(classify(no_list) == PanicClass.software())
    var blank_name = "panic(cpu 1): data abort\nKernel Extensions in backtrace:\n  (1.0)\n  com.example.x(2)\n"
    assert_true(classify(blank_name) == PanicClass.kext("com.example.x"))
    assert_true(classify("") == PanicClass.software())
    var classes = List[PanicClass]()
    classes.append(PanicClass.serror())
    classes.append(PanicClass.amcc())
    classes.append(PanicClass.userspace_watchdog("x"))
    classes.append(PanicClass.soc_watchdog())
    classes.append(PanicClass.kext("x"))
    classes.append(PanicClass.software())
    classes.append(PanicClass.unreadable())
    var words = List[String]()
    words.append("SError")
    words.append("AMCC")
    words.append("userspace watchdog")
    words.append("SoC watchdog")
    words.append("kernel extension")
    words.append("software")
    words.append("unreadable")
    for i in range(len(classes)):
        assert_equal(classes[i].word(), words[i])
        assert_true(classes[i].message().byte_length() <= MAX_MESSAGE)
    assert_equal(PanicClass.kext(repeat("k", 200)).message().byte_length(), MAX_MESSAGE, "cut to its bound")


def _bad(text: String) raises:
    assert_false(Bool(parse_timestamp(text)), text)


# Proves the report's time at its edges: fractions dropped, offsets either way, a leap day, a January, and each malformed part
# refused. Catches a date read a day off, an offset applied the wrong way, or a malformed time read as a time.
def test_timestamps_are_read_with_their_offset_and_refused_when_malformed() raises:
    assert_equal(parse_timestamp("2026-11-20 03:00:00.00 +0000").value(), UInt64(1_795_143_600))
    assert_equal(parse_timestamp("2026-11-20 03:00:00 +0000").value(), UInt64(1_795_143_600))
    assert_equal(parse_timestamp("2026-11-22 08:15:30.99 -0500").value(), UInt64(1_795_353_330))
    assert_equal(parse_timestamp("2028-02-29 00:00:00 +0000").value(), UInt64(1_835_395_200))
    assert_equal(parse_timestamp("2027-01-01 00:30:00 +0000").value(), UInt64(1_798_763_400))
    _bad("")
    _bad("2026-11-20")
    _bad("2026-11-20 03:00:00")
    _bad("2026-11-20 03:00:00 +0000 extra")
    _bad("2026-11 03:00:00 +0000")
    _bad("2026-11-20-01 03:00:00 +0000")
    _bad("2026-13-20 03:00:00 +0000")
    _bad("2026-00-20 03:00:00 +0000")
    _bad("2026-11-32 03:00:00 +0000")
    _bad("2026-11-00 03:00:00 +0000")
    _bad("26-11-20 03:00:00 +0000")
    _bad("2026-9-20 03:00:00 +0000")
    _bad("2026-11-2x 03:00:00 +0000")
    _bad("2026-11-20 24:00:00 +0000")
    _bad("2026-11-20 03:60:00 +0000")
    _bad("2026-11-20 03:00:61 +0000")
    _bad("2026-11-20 03:00 +0000")
    _bad("2026-11-20 03:00:00:00 +0000")
    _bad("2026-11-20 03:00:00 0000")
    _bad("2026-11-20 03:00:00 +000")
    _bad("2026-11-20 03:00:00 +00x0")
    _bad("2026-11-20 03:00:00 +")
    _bad("2026-11-20 03:00:00 +0é0")
    _bad("2026-11-20 03:00:00 é000")
    _bad("1969" + "-12-31 23:59:59 +0000")


# Proves only `.panic` and `.ips` files are read. Catches a compressed or other report read as a panic.
def test_only_panic_and_ips_files_are_candidates() raises:
    assert_true(is_candidate("panic-full-2026-11-20-030000.panic"))
    assert_true(is_candidate("Kernel-2026-11-20.ips"))
    assert_false(is_candidate("x.diag"))
    assert_false(is_candidate("x.panic.gz"))
    assert_false(is_candidate("Retired"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
