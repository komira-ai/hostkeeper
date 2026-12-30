# =============================================================================
# test_smart_parse.mojo -- what `smartctl --json` printed for one disk, judged: each exit status bit and output shape, the facts
# of a disk that has a health verdict, and the arguments and the digest the source is built on.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/smart.rs, in part (6 of its 31 tests):
# the_arguments_are_fixed_and_write_nothing, the_serial_digest_is_the_first_eight_bytes_of_its_sha256,
# each_exit_status_and_output_is_judged, output_at_its_cap_is_unreadable, the_failing_bit_is_failing_whatever_the_json_says and
# the_failing_bit_with_no_verdict_is_failing. The other 25 are in test_smart_records.mojo and test_smart_listing.mojo, except
# the_keeper_holds_the_records_and_reports_the_state.
#
# Not ported: the_keeper_holds_the_records_and_reports_the_state (the `HealthKeeper` and `poll` come with the heartbeat loop,
# step H18; the source's name and interval it also asserts are asserted by the_source_names_itself_and_its_interval).
#
# Where the Mojo differs from the Rust: the recorded outputs are `testing_smart_fixtures`'s functions, not files (the BUCK
# `test_data` of the group stages none); `OUTPUT_MAX` is `MAX_STDOUT`, the cap of the runner. New in the Mojo port, for what the
# Rust reaches through the source alone: the_source_names_itself_and_its_interval, the_facts_of_an_nvme_log_are_one_line,
# numbers_that_are_not_counts_are_absent, an_ata_count_saturates, the_first_attribute_with_an_id_is_the_one_read,
# a_serial_is_trimmed, a_spare_at_its_threshold_is_not_low, messages_that_are_not_strings_are_ignored,
# a_signal_beats_every_other_reason, a_member_named_twice_reads_its_last_value, hex_is_padded_to_its_width and the_readings_print_as_rust_debug_and_compare.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_not_equal, assert_true

from hostkeeper_daemon_health.smart import (
    OUTPUT_MAX,
    SMART_EVERY_SECS,
    SOURCE,
    DiskFacts,
    DiskRead,
    SmartSource,
    hex_padded,
    parse_smartctl,
    serial_digest,
    smartctl_args,
)
from hostkeeper_daemon_health.smart_mark import DiskMark
from hostkeeper_daemon_health.testing_smart import ScriptedRunner, assert_strings
from hostkeeper_daemon_health.testing_smart_fixtures import (
    no_smart,
    nvme_critical_warning,
    nvme_pass,
    open_failed,
    sata_failing,
    sata_pass,
    standby,
)


def _bytes(text: String) -> List[UInt8]:
    return List[UInt8](text.as_bytes())


def _judged(what: String, code: Optional[Int], stdout: String, want: DiskRead) raises:
    assert_equal(parse_smartctl("sdb", code, _bytes(stdout)), want, what)


def _facts(code: Int, stdout: String) raises -> DiskFacts:
    var got = parse_smartctl("sdb", Optional[Int](code), _bytes(stdout))
    assert_equal(got.kind, DiskRead.READ, String(got))
    return got.facts.copy()


# Proves the arguments are the fixed ones and `/dev/<disk>` last, and none of them writes to the disk or sets anything. Catches
# an argument that starts a self-test or changes the disk's own settings.
def test_the_arguments_are_fixed_and_write_nothing() raises:
    var want = List[String]()
    want.append("--json=c")
    want.append("--nocheck=standby")
    want.append("--info")
    want.append("--health")
    want.append("--attributes")
    want.append("/dev/sda")
    assert_strings(smartctl_args("sda"), want)
    var writes = List[String]()
    writes.append("-t")
    writes.append("--test")
    writes.append("-s")
    writes.append("--smart")
    writes.append("-o")
    writes.append("--offlineauto")
    writes.append("-S")
    writes.append("--saveauto")
    var args = smartctl_args("sda")
    for i in range(len(args)):
        for j in range(len(writes)):
            assert_false(args[i] == writes[j], args[i])
        assert_false(args[i].startswith("--set"), args[i])


# Proves a serial's digest is the first eight bytes of its SHA-256, big-endian, and a key is that written as 16 hex digits.
# Catches a digest of another length or byte order, which would re-key every disk of a fleet.
def test_the_serial_digest_is_the_first_eight_bytes_of_its_sha256() raises:
    assert_equal(serial_digest("SN-DISK-0001"), UInt64(0xBC2D504F35703933))
    assert_equal(hex_padded(serial_digest("SN-NVME-0001"), 16), "3d4971c77e66e84b")


# Proves every exit status bit and output shape is judged as `smartctl(8)` documents. Catches a disk asleep read as failed, a
# disk with no SMART read as unreadable (or the reverse), or a refusal or a non-JSON output read as a verdict.
def test_each_exit_status_and_output_is_judged() raises:
    _judged("standby", Optional[Int](2), standby(), DiskRead.standby())
    _judged("no SMART, bit 2", Optional[Int](4), no_smart(), DiskRead.unsupported("/dev/sdb reports no SMART"))
    _judged(
        "no SMART, bit 1",
        Optional[Int](2),
        '{"smartctl":{"messages":[{"string":"/dev/sdb: Unable to detect device type"}]}}',
        DiskRead.unsupported("/dev/sdb reports no SMART"),
    )
    _judged(
        "open failed",
        Optional[Int](2),
        open_failed(),
        DiskRead.unreadable("/dev/sdb did not open: Smartctl open device: /dev/sdb failed: No such device"),
    )
    _judged(
        "command line refused",
        Optional[Int](1),
        '{"smartctl":{"messages":[{"string":"unrecognized option"}]}}',
        DiskRead.unreadable("/dev/sdb: smartctl refused: unrecognized option"),
    )
    _judged(
        "a command failed, no verdict",
        Optional[Int](4),
        '{"smartctl":{}}',
        DiskRead.unreadable("/dev/sdb: a SMART command failed: no message"),
    )
    _judged(
        "no verdict",
        Optional[Int](0),
        '{"device":{"name":"/dev/sdb"}}',
        DiskRead.unsupported("/dev/sdb reports no SMART"),
    )
    _judged(
        "not JSON",
        Optional[Int](1),
        "smartctl 6.6: unknown option --json",
        DiskRead.unreadable("/dev/sdb: output is not JSON (exit 1)"),
    )
    _judged(
        "a signal",
        Optional[Int](),
        sata_pass(),
        DiskRead.unreadable("/dev/sdb: smartctl ended by a signal"),
    )
    _judged(
        "an unknown USB bridge",
        Optional[Int](2),
        '{"smartctl":{"messages":[{"string":"Unknown USB bridge [0x1234:0x5678 (0x100)]"}]}}',
        DiskRead.unsupported("/dev/sdb reports no SMART"),
    )


# Proves an output of `OUTPUT_MAX` bytes is unreadable (the runner kept only the cap's worth of a longer one) and one byte less
# is read. Catches a truncated output parsed as if it were whole.
def test_output_at_its_cap_is_unreadable() raises:
    var stdout = _bytes(sata_pass())
    stdout.resize(OUTPUT_MAX, UInt8(ord(" ")))
    assert_equal(
        parse_smartctl("sda", Optional[Int](0), stdout),
        DiskRead.unreadable("/dev/sda: output past " + String(OUTPUT_MAX) + " bytes"),
    )
    stdout.resize(OUTPUT_MAX - 1, UInt8(ord(" ")))
    assert_equal(parse_smartctl("sda", Optional[Int](0), stdout).kind, DiskRead.READ)


# Proves bit 3 of the exit status is failing whatever the JSON's verdict says. Catches a disk that says it is failing read as
# passing because its JSON says `passed`.
def test_the_failing_bit_is_failing_whatever_the_json_says() raises:
    var got = parse_smartctl("sda", Optional[Int](8), _bytes(sata_pass()))
    assert_equal(got.kind, DiskRead.READ, String(got))
    assert_equal(got.facts.failing.value(), "SMART health check failed")
    assert_equal(got.facts.serial, "SN-DISK-0001")
    assert_equal(got.facts.media.value(), UInt64(0))


# Proves bit 3 with no verdict in the JSON is a failing disk, with the facts of what was printed and no media count. Catches a
# disk that says it is failing but prints no verdict read as one with no SMART.
def test_the_failing_bit_with_no_verdict_is_failing() raises:
    var facts = _facts(8, '{"serial_number":"S-1"}')
    assert_equal(facts.failing.value(), "SMART health check failed")
    assert_equal(facts.raw, "exit_status=8 passed=false")
    assert_false(Bool(facts.media))


# Proves the source says its token and its interval (an hour). Catches a source that polls at another pace than the design's.
def test_the_source_names_itself_and_its_interval() raises:
    var source = SmartSource("/nowhere", "/nowhere/smartctl", ScriptedRunner())
    assert_equal(source.name(), String(SOURCE))
    assert_equal(source.every_secs(), SMART_EVERY_SECS)
    assert_equal(source.every_secs(), UInt64(3600))


# Proves an NVMe disk's critical warning, spare and counts are judged and written into the `raw` line in their fixed order, the
# warning in two hex digits, and an ATA disk's two sector counts are summed. Catches a `raw` that differs from what the Rust
# writes, which would change every record's text.
def test_the_facts_of_an_nvme_log_are_one_line() raises:
    var facts = _facts(8, nvme_critical_warning())
    assert_equal(facts.failing.value(), "NVMe critical warning 0x04")
    assert_equal(
        facts.raw,
        "exit_status=8 passed=false critical_warning=4 available_spare=100 available_spare_threshold=10 media_errors=0",
    )
    assert_equal(facts.serial, "SN-NVME-0001")
    var more = _facts(
        0, '{"smart_status":{"passed":true},"nvme_smart_health_information_log":{"critical_warning":31}}'
    )
    assert_equal(more.failing.value(), "NVMe critical warning 0x1f")
    var ata = _facts(24, sata_failing())
    assert_equal(ata.media.value(), UInt64(1920))
    assert_equal(ata.raw, "exit_status=24 passed=false reallocated_sectors=1904 pending_sectors=16")
    var healthy = _facts(0, nvme_pass())
    assert_false(Bool(healthy.failing))


# Proves a number that is not a count (negative, a fraction, a string) is as good as absent. Catches a negative count read as a
# huge one, or a string read as a number.
def test_numbers_that_are_not_counts_are_absent() raises:
    var facts = _facts(
        0,
        (
            '{"smart_status":{"passed":true},"nvme_smart_health_information_log":'
            + '{"media_errors":-1,"critical_warning":1.5,"available_spare":"5","available_spare_threshold":10}}'
        ),
    )
    assert_equal(facts.raw, "exit_status=0 passed=true available_spare_threshold=10")
    assert_false(Bool(facts.media))
    assert_false(Bool(facts.failing))


# Proves the sum of an ATA disk's counts stops at the largest count instead of wrapping. Catches a wrapped sum, which would read
# as a disk with no sector trouble.
def test_an_ata_count_saturates() raises:
    var facts = _facts(
        0,
        (
            '{"smart_status":{"passed":true},"ata_smart_attributes":{"table":['
            + '{"id":5,"raw":{"value":18446744073709551615}},{"id":197,"raw":{"value":5}}]}}'
        ),
    )
    assert_equal(facts.media.value(), UInt64(18446744073709551615))
    assert_equal(
        facts.raw,
        "exit_status=0 passed=true reallocated_sectors=18446744073709551615 pending_sectors=5",
    )


# Proves an attribute is read from the first table entry that has its id, and an entry with no id or no raw value counts for
# nothing. Catches a later entry of the same id read in place of the first.
def test_the_first_attribute_with_an_id_is_the_one_read() raises:
    var facts = _facts(
        0,
        (
            '{"smart_status":{"passed":true},"ata_smart_attributes":{"table":[{"name":"x"},{"id":5},'
            + '{"id":5,"raw":{"value":9}},{"id":197,"raw":{"value":2}}]}}'
        ),
    )
    assert_equal(facts.media.value(), UInt64(2))
    assert_equal(facts.raw, "exit_status=0 passed=true pending_sectors=2")
    var none = _facts(0, '{"smart_status":{"passed":true},"ata_smart_attributes":{"table":[{"id":9}]}}')
    assert_false(Bool(none.media))


# Proves the white space around a serial is dropped, and a serial that is not a string is none. Catches a disk keyed by its
# padded serial, which differs between two reads.
def test_a_serial_is_trimmed() raises:
    assert_equal(_facts(0, '{"smart_status":{"passed":true},"serial_number":"  S-1 \\t"}').serial, "S-1")
    assert_equal(_facts(0, '{"smart_status":{"passed":true},"serial_number":7}').serial, "")


# Proves a spare equal to its threshold, or a spare with no threshold, is not low. Catches `<=` where the design says under.
def test_a_spare_at_its_threshold_is_not_low() raises:
    var at = _facts(
        0,
        (
            '{"smart_status":{"passed":true},"nvme_smart_health_information_log":'
            + '{"available_spare":10,"available_spare_threshold":10}}'
        ),
    )
    assert_false(Bool(at.failing))
    var alone = _facts(
        0, '{"smart_status":{"passed":true},"nvme_smart_health_information_log":{"available_spare":1}}'
    )
    assert_false(Bool(alone.failing))
    var under = _facts(
        0,
        (
            '{"smart_status":{"passed":true},"nvme_smart_health_information_log":'
            + '{"available_spare":9,"available_spare_threshold":10}}'
        ),
    )
    assert_equal(under.failing.value(), "available spare 9% under its threshold 10%")


# Proves a message that is not a string, or a list of messages that is not a list, is passed over. Catches a crash on an output
# of another shape than the one smartctl documents.
def test_messages_that_are_not_strings_are_ignored() raises:
    _judged(
        "odd messages",
        Optional[Int](1),
        '{"smartctl":{"messages":[{"string":5},{"x":1},"s"]}}',
        DiskRead.unreadable("/dev/sdb: smartctl refused: no message"),
    )
    _judged(
        "messages that are no list",
        Optional[Int](1),
        '{"smartctl":{"messages":"x"}}',
        DiskRead.unreadable("/dev/sdb: smartctl refused: no message"),
    )
    _judged("a scalar", Optional[Int](0), "5", DiskRead.unsupported("/dev/sdb reports no SMART"))


# Proves output that is too long is judged before the exit status is looked at, and a signal before the JSON. Catches the
# reasons given in another order than the Rust gives them.
def test_a_signal_beats_every_other_reason() raises:
    var long = List[UInt8]()
    long.resize(OUTPUT_MAX, UInt8(ord("x")))
    assert_equal(
        parse_smartctl("sdb", Optional[Int](), long),
        DiskRead.unreadable("/dev/sdb: output past " + String(OUTPUT_MAX) + " bytes"),
    )
    assert_equal(
        parse_smartctl("sdb", Optional[Int](), _bytes("not json")),
        DiskRead.unreadable("/dev/sdb: smartctl ended by a signal"),
    )


# Proves a member that the output names twice reads its last value, as serde's `Value` keeps it. Catches the first of two
# verdicts read, which would call a disk passing that the last of the output says is failing.
def test_a_member_named_twice_reads_its_last_value() raises:
    var facts = _facts(0, '{"smart_status":{"passed":true},"smart_status":{"passed":false},"serial_number":"A","serial_number":"B"}')
    assert_equal(facts.failing.value(), "SMART health check failed")
    assert_equal(facts.serial, "B")
    assert_equal(facts.raw, "exit_status=0 passed=false")


# Proves a key is written in lower-case hex, padded to its width and never cut. Catches a key without its leading zeros.
def test_hex_is_padded_to_its_width() raises:
    assert_equal(hex_padded(255, 2), "ff")
    assert_equal(hex_padded(5, 2), "05")
    assert_equal(hex_padded(0, 4), "0000")
    assert_equal(hex_padded(4096, 2), "1000")
    assert_equal(hex_padded(UInt64(0xBC2D504F35703933), 16), "bc2d504f35703933")


# Proves the readings print as Rust's `Debug` prints them and compare field by field. Catches a failure message that hides what
# differed.
def test_the_readings_print_as_rust_debug_and_compare() raises:
    assert_equal(String(DiskRead.standby()), "Standby")
    assert_equal(String(DiskRead.unsupported("a\"b")), 'Unsupported("a\\"b")')
    assert_equal(String(DiskRead.unreadable("c")), 'Unreadable("c")')
    var facts = DiskFacts("S", Optional[String]("why"), Optional[UInt64](3), "raw")
    assert_equal(
        String(DiskRead.read(facts)),
        'Read(DiskFacts { serial: "S", failing: Some("why"), media: Some(3), raw: "raw" })',
    )
    var bare = DiskFacts("", Optional[String](), Optional[UInt64](), "")
    assert_equal(String(bare), 'DiskFacts { serial: "", failing: None, media: None, raw: "" }')
    assert_not_equal(bare, facts)
    assert_not_equal(DiskRead.read(facts), DiskRead.read(bare))
    assert_not_equal(DiskRead.standby(), DiskRead.unreadable(""))
    var mark = DiskMark("sda", "id", Optional[UInt64](0))
    assert_equal(String(mark), 'DiskMark { name: "sda", failing: "id", media: Some(0) }')
    assert_equal(String(DiskMark()), 'DiskMark { name: "", failing: "", media: None }')
    assert_not_equal(mark, DiskMark())
    assert_true(mark == DiskMark("sda", "id", Optional[UInt64](0)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
