# =============================================================================
# test_kernel_files_pstore.mojo -- the dumps of the kernel's log that pstore kept across a reboot, judged as records: panics, oopses,
# hardware faults, the line a record quotes, and the boot it is of.
# =============================================================================
#
# The port of the twelve pstore tests of crates/hostkeeper-daemon/src/kernel_files_tests.rs (of its 36):
# pstore_event_calls_a_panic_after_a_machine_check_a_hardware_crash, pstore_event_calls_an_oops_without_hardware_words_a_kernel_oops,
# pstore_event_calls_a_panic_without_hardware_words_a_kernel_panic, pstore_event_takes_a_panic_from_the_header_alone,
# pstore_event_calls_an_oops_naming_a_machine_check_a_hardware_crash,
# pstore_event_does_not_call_an_oops_after_a_corrected_error_a_hardware_crash, pstore_event_calls_any_other_dump_a_kernel_dump,
# pstore_event_does_not_call_hardware_words_alone_a_crash, pstore_event_gives_an_empty_raw_for_an_empty_dump,
# pstore_event_is_of_the_previous_boot_when_written_before_the_boot_began,
# pstore_event_is_of_the_previous_boot_when_the_boot_start_is_unknown and dump_id_joins_the_mtime_and_the_digest_of_the_name.
# Not ported: none.
#
# Files read, staged by the BUCK `test_data` of this file: `fixtures/kernel/pstore-panic-mce.txt` and `pstore-oops.txt`, from
# //crates/hostkeeper-daemon:tests/fixtures/kernel (the Rust tests include the same files).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import HardwareSeverity

from hostkeeper_daemon_health.kernel_files import dump_id, pstore_event
from hostkeeper_daemon_health.kernel_log import digest8
from hostkeeper_daemon_health.testing_kernel import assert_events, events_of, fixture
from hostkeeper_daemon_health.testing_kernel_files import dump, pstore_record

comptime _CRITICAL: Int = HardwareSeverity.HARDWARE_SEVERITY_CRITICAL
comptime _WARNING: Int = HardwareSeverity.HARDWARE_SEVERITY_WARNING
comptime _INFO: Int = HardwareSeverity.HARDWARE_SEVERITY_INFO


# Proves a panic after a machine check is a critical hardware crash whose raw is the panic line. Catches a crash after an
# uncorrected machine check called a plain panic.
def test_pstore_event_calls_a_panic_after_a_machine_check_a_hardware_crash() raises:
    var d = dump("dmesg-efi-1", 1000, fixture("pstore-panic-mce.txt"))
    assert_events(
        events_of(pstore_event(d, 2000)),
        events_of(
            pstore_record(
                d,
                True,
                _CRITICAL,
                "panic_hardware",
                "Kernel crash, suspected hardware fault (pstore dmesg-efi-1)",
                "<0>[86399.200000] Kernel panic - not syncing: Fatal machine check",
            )
        ),
    )


# Proves an oops without hardware words is a kernel oops warning whose raw is the `Oops:` line. Catches an oops called a hardware
# crash for want of a word.
def test_pstore_event_calls_an_oops_without_hardware_words_a_kernel_oops() raises:
    var d = dump("dmesg-efi-2", 1000, fixture("pstore-oops.txt"))
    assert_events(
        events_of(pstore_event(d, 2000)),
        events_of(
            pstore_record(
                d,
                True,
                _WARNING,
                "kernel_oops",
                "Kernel oops (pstore dmesg-efi-2)",
                "<4>[  512.000100] Oops: 0000 [#1] PREEMPT SMP NOPTI",
            )
        ),
    )


# Proves a panic with no hardware words is a kernel panic warning. Catches a panic that is called a hardware fault.
def test_pstore_event_calls_a_panic_without_hardware_words_a_kernel_panic() raises:
    var text = "Panic#1 Part1\n<0>[1.0] Kernel panic - not syncing: VFS: Unable to mount root fs\n"
    var d = dump("dmesg-efi-3", 1000, text)
    assert_events(
        events_of(pstore_event(d, 2000)),
        events_of(
            pstore_record(
                d,
                True,
                _WARNING,
                "kernel_panic",
                "Kernel panic (pstore dmesg-efi-3)",
                "<0>[1.0] Kernel panic - not syncing: VFS: Unable to mount root fs",
            )
        ),
    )


# Proves a dump marked as a panic only by its header is still a panic, with the first line as raw. Catches a panic whose message
# was cut out of the dump read as another kind.
def test_pstore_event_takes_a_panic_from_the_header_alone() raises:
    var d = dump("dmesg-efi-4", 1000, "Panic#2 Part1\n<6>[1.0] quiet\n")
    var event = pstore_event(d, 2000)
    assert_equal(event.code, "kernel_panic")
    assert_equal(event.raw, "Panic#2 Part1")


# Proves an oops that names an uncorrected machine check is a critical hardware crash whose raw is that line. Catches an oops after
# a machine check called a software fault.
def test_pstore_event_calls_an_oops_naming_a_machine_check_a_hardware_crash() raises:
    var text = "Oops#1 Part1\n<4>[2.0] Machine Check Exception: 5 Bank 4\n<4>[2.1] Oops: 0000 [#1]\n"
    var d = dump("dmesg-efi-5", 1000, text)
    assert_events(
        events_of(pstore_event(d, 2000)),
        events_of(
            pstore_record(
                d,
                True,
                _CRITICAL,
                "panic_hardware",
                "Kernel crash, suspected hardware fault (pstore dmesg-efi-5)",
                "<4>[2.0] Machine Check Exception: 5 Bank 4",
            )
        ),
    )


# Proves an oops whose log holds only a corrected error's lines is a plain oops, never a hardware crash: a corrected error does not
# make a crash a hardware fault. Catches an old corrected error that turns a crash into a hardware fault.
def test_pstore_event_does_not_call_an_oops_after_a_corrected_error_a_hardware_crash() raises:
    var text = (
        "Oops#1 Part1\n<4>[1.0] mce: [Hardware Error]: Machine check events logged\n"
        "<4>[1.1] {1}[Hardware Error]: event severity: corrected\n<4>[2.1] Oops: 0000 [#1]\n"
    )
    var event = pstore_event(dump("dmesg-efi-9", 1000, text), 2000)
    assert_equal(event.code, "kernel_oops")
    assert_equal(event.severity.value, _WARNING)
    assert_equal(event.raw, "<4>[2.1] Oops: 0000 [#1]")


# Proves a dump that is neither a panic nor an oops is an info dump whose raw is its first non-empty line. Catches a blank line
# quoted as the raw text.
def test_pstore_event_calls_any_other_dump_a_kernel_dump() raises:
    var d = dump("dmesg-efi-6", 1000, "\n  \n  first line here  \nsecond\n")
    assert_events(
        events_of(pstore_event(d, 2000)),
        events_of(
            pstore_record(
                d,
                True,
                _INFO,
                "kernel_dump",
                "Kernel log dump kept by pstore (dmesg-efi-6)",
                "first line here",
            )
        ),
    )


# Proves a hardware word without a panic or an oops stays an info dump, raw its first line. Catches a dump of a corrected error
# called a crash.
def test_pstore_event_does_not_call_hardware_words_alone_a_crash() raises:
    var d = dump("dmesg-efi-7", 1000, "<4>[1.0] [Hardware Error]: corrected\n")
    var event = pstore_event(d, 2000)
    assert_equal(event.code, "kernel_dump")
    assert_equal(event.severity.value, _INFO)
    assert_equal(event.raw, "<4>[1.0] [Hardware Error]: corrected")


# Proves an empty dump has an empty raw. Catches a dump with nothing in it that fails to give a record.
def test_pstore_event_gives_an_empty_raw_for_an_empty_dump() raises:
    var event = pstore_event(dump("dmesg-efi-8", 1000, ""), 2000)
    assert_equal(event.code, "kernel_dump")
    assert_equal(event.raw, "")


# Proves a dump written before the boot began is of the previous boot; one written at or after is not. Catches a dump of this boot
# marked as of the one before, or the other way about.
def test_pstore_event_is_of_the_previous_boot_when_written_before_the_boot_began() raises:
    var before = dump("a", 1999, fixture("pstore-oops.txt"))
    var at = dump("b", 2000, fixture("pstore-oops.txt"))
    var after = dump("c", 2001, fixture("pstore-oops.txt"))
    assert_true(pstore_event(before, 2000).of_previous_boot)
    assert_false(pstore_event(at, 2000).of_previous_boot)
    assert_false(pstore_event(after, 2000).of_previous_boot)


# Proves that with an unknown boot start every dump is of a previous boot. Catches a dump read with no boot time called this
# boot's.
def test_pstore_event_is_of_the_previous_boot_when_the_boot_start_is_unknown() raises:
    assert_true(pstore_event(dump("a", 5000, fixture("pstore-oops.txt")), 0).of_previous_boot)


# Proves the id is `sysfs:pstore:<mtime>:<digest8 of the name>`. Catches an id made of the dump's text, which would change when
# the dump is read again.
def test_dump_id_joins_the_mtime_and_the_digest_of_the_name() raises:
    var d = dump("dmesg-efi-171234567801001", 171_234_567, "x")
    assert_equal(dump_id(d), "sysfs:pstore:171234567:" + digest8("dmesg-efi-171234567801001"))
    assert_equal(digest8("dmesg-efi-171234567801001").byte_length(), 8)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
