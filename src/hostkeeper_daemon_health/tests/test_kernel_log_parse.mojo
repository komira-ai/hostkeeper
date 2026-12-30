# =============================================================================
# test_kernel_log_parse.mojo -- the reading of `/dev/kmsg` records and of `journalctl --output=json` lines (escapes, continuation
# lines, cut lines, stamps), the boot and device helpers, and the format of a record's id.
# =============================================================================
#
# The port of the reading half of crates/hostkeeper-daemon/src/kernel_log_tests.rs (17 of its 39 tests):
# kmsg_records_carry_sequence_stamp_and_text, kmsg_continuation_and_unparsable_lines_are_skipped,
# kmsg_text_keeps_later_semicolons_and_lossy_utf8, unescape_undoes_hex_escapes, unescape_keeps_malformed_escapes,
# journal_string_message_becomes_a_line, journal_byte_array_message_is_decoded,
# journal_object_with_no_text_or_no_stamp_is_skipped, journal_monotonic_stamp_is_the_fallback_of_the_source_stamp,
# journal_lines_are_sorted_by_kernel_stamp, journal_cut_last_line_and_other_lines_are_skipped,
# boot_key_strips_dashes_lowercases_and_keeps_sixteen_digits, same_boot_ignores_dashes_and_case,
# is_pci_address_accepts_only_full_addresses, is_physical_rejects_virtual_block_devices_and_empty_names, line_id_has_the_pinned_format
# and line_id_is_the_same_for_a_line_read_from_kmsg_and_from_the_journal. The fixtures' tests are in test_kernel_log_fixtures.mojo,
# the single lines' in test_kernel_log_lines.mojo and test_kernel_log_aer.mojo.
#
# Added here (the Rust has no test of them): a_message_array_drops_what_is_not_a_byte, an_object_that_names_a_key_twice_is_read_at_
# its_first_member, lines_of_one_stamp_keep_their_order and a_line_and_a_record_are_written_as_debug_and_compared_field_by_field.
# Not ported: none.
#
# Where the Mojo differs from the Rust: a text that is not UTF-8 is built from its bytes (a Mojo string literal holds valid UTF-8
# only), and a record is compared as `KmsgRecord`/`KernelLine` values, which have equality.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_health.kernel_log import (
    KernelLine,
    boot_key,
    digest8,
    is_pci_address,
    is_physical,
    line_id,
    parse_journal,
    parse_kmsg,
    same_boot,
    unescape,
)
from hostkeeper_daemon_health.testing_kernel import BOOT, assert_kmsgs, bytes_of, kmsg, strs


def _texts(lines: List[KernelLine]) -> String:
    var out = String()
    for i in range(len(lines)):
        out += lines[i].text + "@" + String(lines[i].usec) + ";"
    return out^


# Proves each record has its sequence number, stamp and text. Catches a record that reads its stamp as its sequence number.
def test_kmsg_records_carry_sequence_stamp_and_text() raises:
    var records = parse_kmsg(String("6,0,0,-;first\n4,1,523000,-;second line\n").as_bytes())
    assert_kmsgs(records, kmsg(0, 0, "first"), kmsg(1, 523_000, "second line"))


# Proves continuation lines (a leading space), blank lines and lines with no `;`, a bad priority, sequence or stamp, or too few
# fields are skipped. Catches a continuation line read as a record, or a bad line that stops the reading.
def test_kmsg_continuation_and_unparsable_lines_are_skipped() raises:
    var input = (
        "no semicolon at all\nx,1,2,-;bad priority\n6,x,2,-;bad seq\n"
        "6,1,x,-;bad usec\n6,1;short\n\n6,0,5,-;a\n KEY=val\n SECOND=x\n6,2,3,-;ok\n"
    )
    assert_kmsgs(parse_kmsg(input.as_bytes()), kmsg(0, 5, "a"), kmsg(2, 3, "ok"))
    assert_equal(len(parse_kmsg(String("").as_bytes())), 0)


# Proves the text is everything after the first `;`, fields after the stamp are accepted, and bytes that are not UTF-8 become the
# replacement character. Catches a text cut at a later `;`, or a record lost to a byte that is not UTF-8.
def test_kmsg_text_keeps_later_semicolons_and_lossy_utf8() raises:
    var input = bytes_of("6,0,1,-,caller=T1;a;b\n6,1,2,-;a")
    input.append(UInt8(0xFF))
    input.extend(bytes_of("b\n"))
    assert_kmsgs(parse_kmsg(Span(input)), kmsg(0, 1, "a;b"), kmsg(1, 2, "a" + chr(0xFFFD) + "b"))


# Proves `\xNN` escapes of either hex case become their byte. Catches an escape of one case only, or a multi-byte character that is
# not put back together.
def test_unescape_undoes_hex_escapes() raises:
    assert_equal(unescape("tab\\x09end"), "tab\tend")
    assert_equal(unescape("a\\x5cb"), "a\\b")
    assert_equal(unescape("\\x4A\\x4a"), "JJ")
    assert_equal(unescape("caf\\xc3\\xa9"), "café")
    assert_equal(unescape("plain"), "plain")
    assert_equal(unescape(""), "")


# Proves an escape that is not two hex digits (short, not hex, or not ASCII) is kept as written. Catches a malformed escape that is
# dropped or half read.
def test_unescape_keeps_malformed_escapes() raises:
    var kept = strs("\\xZZ", "\\x4", "end\\x", "\\x1g", "a\\", "\\x" + chr(0xE9))
    for i in range(len(kept)):
        assert_equal(unescape(kept[i]), kept[i])


# Proves a journal object with a string message gives its boot, stamp, seconds and text. Catches a stamp read in the wrong unit.
def test_journal_string_message_becomes_a_line() raises:
    var input = String(
        '{"MESSAGE":"hello","_BOOT_ID":"abc","_SOURCE_MONOTONIC_TIMESTAMP":"5","__REALTIME_TIMESTAMP":"1795661999123456"}\n'
    )
    var lines = parse_journal(input.as_bytes())
    assert_equal(len(lines), 1)
    assert_equal(lines[0], KernelLine("abc", 5, 1_795_661_999, "hello"))


# Proves a message that is an array of bytes is decoded, its entries that are not bytes dropped; with no boot id the boot is empty,
# and with no realtime stamp the seconds are 0. Catches an array message that is skipped, or a stray entry that stops the decoding.
def test_journal_byte_array_message_is_decoded() raises:
    var input = String('{"MESSAGE":[104,105,300,"x",33],"_SOURCE_MONOTONIC_TIMESTAMP":"1"}')
    var lines = parse_journal(input.as_bytes())
    assert_equal(len(lines), 1)
    assert_equal(lines[0].text, "hi!")
    assert_equal(lines[0].boot_id, "")
    assert_equal(lines[0].time_unix, UInt64(0))


# Proves an object whose message is null, missing, a number or an object, or with no usable stamp, is skipped. Catches a message of
# the wrong kind that makes a record, or a stamp of the wrong kind that is read as 0.
def test_journal_object_with_no_text_or_no_stamp_is_skipped() raises:
    var input = String(
        '{"MESSAGE":null,"_SOURCE_MONOTONIC_TIMESTAMP":"1"}\n'
        '{"_SOURCE_MONOTONIC_TIMESTAMP":"2"}\n'
        '{"MESSAGE":5,"_SOURCE_MONOTONIC_TIMESTAMP":"3"}\n'
        '{"MESSAGE":{"a":1},"_SOURCE_MONOTONIC_TIMESTAMP":"4"}\n'
        '{"MESSAGE":"kept","_SOURCE_MONOTONIC_TIMESTAMP":"5"}\n'
        '{"MESSAGE":"no stamp"}\n'
        '{"MESSAGE":"stamp not a number","__MONOTONIC_TIMESTAMP":"abc"}\n'
        '{"MESSAGE":"stamp not a string","_SOURCE_MONOTONIC_TIMESTAMP":5}\n'
    )
    var lines = parse_journal(input.as_bytes())
    assert_equal(len(lines), 1)
    assert_equal(lines[0].text, "kept")


# Proves the source stamp is used when it is a number, else the journal's own monotonic stamp. Catches a source stamp that is not
# preferred, or a bad source stamp that gives no fallback.
def test_journal_monotonic_stamp_is_the_fallback_of_the_source_stamp() raises:
    var input = String(
        '{"MESSAGE":"a","__MONOTONIC_TIMESTAMP":"7"}\n'
        '{"MESSAGE":"b","_SOURCE_MONOTONIC_TIMESTAMP":"3","__MONOTONIC_TIMESTAMP":"9"}\n'
        '{"MESSAGE":"c","_SOURCE_MONOTONIC_TIMESTAMP":"x","__MONOTONIC_TIMESTAMP":"11"}\n'
    )
    assert_equal(_texts(parse_journal(input.as_bytes())), "b@3;a@7;c@11;")


# Proves lines come out in the order of the kernel's stamps, not of the output. Catches `--reverse` output given back newest first.
def test_journal_lines_are_sorted_by_kernel_stamp() raises:
    var input = String(
        '{"MESSAGE":"third","__MONOTONIC_TIMESTAMP":"30"}\n'
        '{"MESSAGE":"first","__MONOTONIC_TIMESTAMP":"10"}\n'
        '{"MESSAGE":"second","__MONOTONIC_TIMESTAMP":"20"}\n'
    )
    assert_equal(_texts(parse_journal(input.as_bytes())), "first@10;second@20;third@30;")


# Proves a cut last line, text that is not JSON, JSON that is not an object and blank lines are skipped. Catches an output cut at
# its cap that loses the lines before the cut.
def test_journal_cut_last_line_and_other_lines_are_skipped() raises:
    var input = String(
        '{"MESSAGE":"ok","__MONOTONIC_TIMESTAMP":"1"}\nnot json\n[1,2]\n\n'
        '{"MESSAGE":"cut","__MONOTONIC_TIMESTAMP":"9","__REALT'
    )
    var lines = parse_journal(input.as_bytes())
    assert_equal(len(lines), 1)
    assert_equal(lines[0].text, "ok")
    assert_equal(len(parse_journal(String("").as_bytes())), 0)


# Proves a message array drops an entry that is negative, a fraction, past 255, a string or a null, and keeps the bytes between;
# a message array of nothing is the empty text. Catches an entry that is not a byte read as one, or one that stops the decoding.
def test_a_message_array_drops_what_is_not_a_byte() raises:
    var input = String(
        '{"MESSAGE":[104,-1,1.5,105,256,null,2e1,33],"_SOURCE_MONOTONIC_TIMESTAMP":"1"}\n'
        '{"MESSAGE":[],"_SOURCE_MONOTONIC_TIMESTAMP":"2"}\n'
    )
    var lines = parse_journal(input.as_bytes())
    assert_equal(len(lines), 2)
    assert_equal(lines[0].text, "hi!")
    assert_equal(lines[1].text, "")


# Proves an object that names a key twice is read at its first member, and a boot id or a realtime stamp of the wrong kind is
# read as none. Catches a repeated key that raises, or a boot id that is not text read as one.
def test_an_object_that_names_a_key_twice_is_read_at_its_first_member() raises:
    var input = String(
        '{"MESSAGE":"first","MESSAGE":"second","_BOOT_ID":7,"__REALTIME_TIMESTAMP":9,"_SOURCE_MONOTONIC_TIMESTAMP":"4"}\n'
    )
    var lines = parse_journal(input.as_bytes())
    assert_equal(len(lines), 1)
    assert_equal(lines[0], KernelLine("", 4, 0, "first"))


# Proves two lines of one stamp keep the order of the output. Catches an unstable sort that turns a pair of lines over.
def test_lines_of_one_stamp_keep_their_order() raises:
    var input = String(
        '{"MESSAGE":"one","__MONOTONIC_TIMESTAMP":"5"}\n'
        '{"MESSAGE":"two","__MONOTONIC_TIMESTAMP":"5"}\n'
        '{"MESSAGE":"zero","__MONOTONIC_TIMESTAMP":"1"}\n'
    )
    assert_equal(_texts(parse_journal(input.as_bytes())), "zero@1;one@5;two@5;")


# Proves a boot key is 16 lowercase hex digits with the dashes dropped; a short id keeps what it has, and an id with no hex digit is
# `unknown`. Catches a key that keeps dashes or capitals, or one cut at the wrong length.
def test_boot_key_strips_dashes_lowercases_and_keeps_sixteen_digits() raises:
    assert_equal(boot_key(BOOT), "6d3a1c0e9b2f4e57")
    assert_equal(boot_key("6D3A1C0E-9B2F-4E57-A1C4-2F8E7D6B5A49"), "6d3a1c0e9b2f4e57")
    assert_equal(boot_key("6d3a1c0e9b2f4e57a1c42f8e7d6b5a49"), "6d3a1c0e9b2f4e57")
    assert_equal(boot_key("ABC"), "abc")
    assert_equal(boot_key(""), "unknown")
    assert_equal(boot_key("unknown"), "unknown")
    assert_equal(boot_key("--"), "unknown")


# Proves the same boot is recognised with or without dashes and in either case; an empty id names none. Catches two empty ids that
# are called one boot.
def test_same_boot_ignores_dashes_and_case() raises:
    assert_true(same_boot(BOOT, "6d3a1c0e9b2f4e57a1c42f8e7d6b5a49"))
    assert_true(same_boot("6D3A1C0E9B2F4E57A1C42F8E7D6B5A49", BOOT))
    assert_true(same_boot(BOOT, BOOT))
    assert_false(same_boot(BOOT, "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0"))
    assert_false(same_boot("", ""))
    assert_false(same_boot("", BOOT))
    assert_false(same_boot(BOOT, ""))


# Proves a PCI address is exactly `dddd:bb:dd.f` in hex, with a dot before the function. Catches an address of the wrong length or
# with a colon in place of the dot.
def test_is_pci_address_accepts_only_full_addresses() raises:
    assert_true(is_pci_address("0000:3b:00.0"))
    assert_true(is_pci_address("0000:AF:00.1"))
    var bad = strs("", "000:3b:00.0", "0000:3b:00.00", "0000-3b-00.0", "0000:3b:00:0", "0000:3g:00.0", "id=00e0")
    for i in range(len(bad)):
        assert_false(is_pci_address(bad[i]), bad[i] + " is not an address")


# Proves disks are physical; empty names and loop, ram, zram, dm-, md, nbd and sr devices are not. Catches a virtual device whose
# I/O errors would be called a disk's.
def test_is_physical_rejects_virtual_block_devices_and_empty_names() raises:
    var disks = strs("sda", "nvme0n1", "vda", "mmcblk0")
    for i in range(len(disks)):
        assert_true(is_physical(disks[i]), disks[i] + " is physical")
    var others = strs("", "loop3", "ram0", "zram0", "dm-0", "md127", "nbd0", "sr0")
    for i in range(len(others)):
        assert_false(is_physical(others[i]), others[i] + " is not physical")


# Proves a record id is `journal:<boot key>:<usec>:<8 hex digits of the text's SHA-256>`, the digest being the first four bytes of
# the hash. Catches an id whose digest is of another text or another length.
def test_line_id_has_the_pinned_format() raises:
    var line = KernelLine(BOOT, 523_100, 1, "[Hardware Error]: event severity: fatal")
    assert_equal(line_id(line), "journal:6d3a1c0e9b2f4e57:523100:436d24d1")
    assert_equal(digest8(""), "e3b0c442")
    assert_equal(digest8("abc"), "ba7816bf")


# Proves the same line has the same id whether its boot is written with dashes (kmsg) or without (journal), and whatever its
# wall-clock time. Catches an id that changes between the two readings of one line.
def test_line_id_is_the_same_for_a_line_read_from_kmsg_and_from_the_journal() raises:
    var from_kmsg = KernelLine(BOOT, 42, 1, "x")
    var from_journal = KernelLine("6D3A1C0E9B2F4E57A1C42F8E7D6B5A49", 42, 999, "x")
    assert_equal(line_id(from_kmsg), line_id(from_journal))
    var other_text = KernelLine(BOOT, 42, 1, "y")
    assert_true(line_id(from_kmsg) != line_id(other_text))


# Proves a line and a record are written as Rust's `Debug` writes them (text quoted and escaped), and are unequal when any field
# differs. Catches a field left out of the comparison, or a text written bare in a failure message.
def test_a_line_and_a_record_are_written_as_debug_and_compared_field_by_field() raises:
    var line = KernelLine("abc", 5, 7, "a\tb")
    assert_equal(String(line), 'KernelLine { boot_id: "abc", usec: 5, time_unix: 7, text: "a\\tb" }')
    assert_equal(String(kmsg(2, 9, "x\"y")), 'KmsgRecord { seq: 2, usec: 9, text: "x\\"y" }')
    assert_true(line != KernelLine("abd", 5, 7, "a\tb"))
    assert_true(line != KernelLine("abc", 6, 7, "a\tb"))
    assert_true(line != KernelLine("abc", 5, 8, "a\tb"))
    assert_true(line != KernelLine("abc", 5, 7, "a b"))
    assert_false(line != line.copy())
    assert_true(kmsg(1, 2, "t") != kmsg(2, 2, "t"))
    assert_true(kmsg(1, 2, "t") != kmsg(1, 3, "t"))
    assert_true(kmsg(1, 2, "t") != kmsg(1, 2, "u"))
    assert_false(kmsg(1, 2, "t") != kmsg(1, 2, "t"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
