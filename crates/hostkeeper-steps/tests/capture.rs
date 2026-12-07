//! What is kept of a hook's output: the last bytes of each stream, and the last line of standard
//! output read as `Report::read` reads it, within its bound.

use std::io::Write;

use hostkeeper_hook::Report;
use hostkeeper_steps::{
    LAST_LINE_MAX, RING_BYTES, Ring, STDERR_TAIL_BYTES, STDERR_TAIL_LINE, STDERR_TAIL_LINES,
};

fn ring_of(bytes: &[u8]) -> Ring {
    let mut ring = Ring::new();
    ring.push(bytes);
    ring
}

/// Catches a change of the documented limits.
#[test]
fn the_limits_are_one_mib_kept_and_a_64_kib_line() {
    assert_eq!(RING_BYTES, 1_048_576);
    assert_eq!(LAST_LINE_MAX, 65_536);
}

/// Catches a ring that keeps the first bytes instead of the last, loses bytes at the boundary, or
/// says it dropped nothing when it did: writes of odd sizes cross the capacity several times, and
/// after each the ring holds exactly the tail of everything written; then the same at the real
/// capacity, with the last line found in what is kept.
#[test]
fn the_last_line_is_found_across_ring_wraps() {
    let mut ring = Ring::with_capacity(10);
    let mut all = Vec::new();
    for (n, size) in [3, 7, 5, 11, 2, 9, 1, 13, 4].into_iter().enumerate() {
        let chunk: Vec<u8> = (0..size).map(|i| b'a' + ((n * 7 + i) % 26) as u8).collect();
        ring.push(&chunk);
        all.extend_from_slice(&chunk);
        let tail = &all[all.len().saturating_sub(10)..];
        assert_eq!(ring.bytes(), tail, "after {} bytes", all.len());
        assert_eq!(ring.cut(), all.len() > 10, "after {} bytes", all.len());
    }

    let mut ring = Ring::new();
    let mut all = Vec::new();
    let mut n = 0;
    while all.len() < 3 * RING_BYTES + 12_345 {
        let mut chunk = Vec::new();
        // Chunks of an odd size, so no boundary falls on a line.
        while chunk.len() < 65_537 {
            chunk.extend_from_slice(format!("line {n}\n").as_bytes());
            n += 1;
        }
        chunk.truncate(65_537);
        ring.push(&chunk);
        all.extend_from_slice(&chunk);
    }
    // The last chunk ends inside a line; end it, then write the report.
    all.extend_from_slice(b"\n{\"reason\":\"done\"}\n");
    ring.push(b"\n{\"reason\":\"done\"}\n");
    assert_eq!(ring.bytes(), &all[all.len() - RING_BYTES..]);
    assert!(ring.cut());
    assert_eq!(ring.last_line().as_deref(), Some("{\"reason\":\"done\"}"));
}

/// Catches an off-by-one at the bound of the last line: a line of exactly 64 KiB is read, one
/// byte more is not (and its report is `{}`); the line feed and a carriage return before it are
/// not counted.
#[test]
fn a_last_line_of_exactly_64_kib_is_read_and_one_byte_more_is_not() {
    let line = |len: usize| {
        let mut text = b"{\"pad\":\"".to_vec();
        text.resize(len - 2, b'x');
        text.extend_from_slice(b"\"}");
        text
    };
    for (len, end) in [(LAST_LINE_MAX, &b"\n"[..]), (LAST_LINE_MAX, b"\r\n")] {
        let mut out = b"log\n".to_vec();
        out.extend_from_slice(&line(len));
        out.extend_from_slice(end);
        let got = ring_of(&out).last_line().expect("a line of 64 KiB is read");
        assert_eq!(got.len(), LAST_LINE_MAX);
        assert_eq!(got.as_bytes(), line(len));
    }
    let mut out = b"log\n".to_vec();
    out.extend_from_slice(&line(LAST_LINE_MAX + 1));
    out.push(b'\n');
    let ring = ring_of(&out);
    assert_eq!(ring.last_line(), None);
    assert_eq!(
        Report::read(ring.last_line().as_deref().unwrap_or("")),
        Report::default()
    );
}

/// Catches a last line read differently from how `Report::read` reads the whole output (blank
/// lines after it, a carriage return, bytes that are not UTF-8, no line at all): for each sample
/// the report of the kept line is the report of the whole text.
#[test]
fn the_last_line_is_read_as_report_read_reads_the_output() {
    let samples: [(&[u8], Option<&str>); 10] = [
        (b"", None),
        (b"\n\n  \n\t\n", None),
        (
            b"starting\n{\"reason\":\"ok_now\"}\n",
            Some("{\"reason\":\"ok_now\"}"),
        ),
        (b"{\"reason\":\"a\"}\n\n   \n", Some("{\"reason\":\"a\"}")),
        (b"{\"reason\":\"b\"}", Some("{\"reason\":\"b\"}")),
        (b"x\n{\"reason\":\"c\"}\r\n", Some("{\"reason\":\"c\"}")),
        // A carriage return with no line feed after it stays, as `str::lines` leaves it.
        (b"{\"reason\":\"d\"}\r", Some("{\"reason\":\"d\"}\r")),
        (
            b"log\n\xff{\"reason\":\"e\"}\n",
            Some("\u{fffd}{\"reason\":\"e\"}"),
        ),
        (b"one line, no report", Some("one line, no report")),
        (
            b"{\"retry_after_secs\":5}\n\r\n",
            Some("{\"retry_after_secs\":5}"),
        ),
    ];
    for (bytes, want) in samples {
        let ring = ring_of(bytes);
        assert!(!ring.cut());
        let got = ring.last_line();
        assert_eq!(got.as_deref(), want, "{:?}", String::from_utf8_lossy(bytes));
        assert_eq!(
            Report::read(got.as_deref().unwrap_or("")),
            Report::read(&String::from_utf8_lossy(bytes)),
            "{:?}",
            String::from_utf8_lossy(bytes)
        );
    }
}

/// Catches a line whose beginning was dropped being read as the report: once the ring has dropped
/// bytes, its first kept line is not read, and a whole line after it is.
#[test]
fn a_last_line_cut_at_the_start_of_the_ring_is_not_read() {
    let mut ring = Ring::with_capacity(16);
    ring.push(b"{\"reason\":\"long_lost_reason\"}");
    assert!(ring.cut());
    assert_eq!(ring.last_line(), None);
    ring.push(b"\n{\"a\":1}\n\n");
    assert_eq!(ring.bytes(), b"ason\"}\n{\"a\":1}\n\n");
    assert_eq!(ring.last_line().as_deref(), Some("{\"a\":1}"));
    // A cut ring whose only line is blank has no line.
    let mut ring = Ring::with_capacity(4);
    ring.push(b"xxxxxx    ");
    assert_eq!(ring.last_line(), None);
}

/// Catches a ring of no capacity keeping anything, and the writer side of a ring (what
/// `io::copy` uses) not keeping what it was given.
#[test]
fn a_ring_is_a_writer_and_keeps_at_most_its_capacity() {
    let mut ring = Ring::with_capacity(0);
    ring.push(b"gone");
    assert_eq!((ring.bytes(), ring.cut()), (Vec::new(), true));

    let mut ring = Ring::default();
    assert_eq!(ring, Ring::new());
    assert_eq!(ring.write(b"abc").unwrap(), 3);
    ring.flush().unwrap();
    assert_eq!((ring.bytes(), ring.cut()), (b"abc".to_vec(), false));
}

/// Catches a change of the documented bounds of the standard error an update reports.
#[test]
fn the_reported_standard_error_is_20_lines_of_200_bytes_from_the_last_2_kib() {
    assert_eq!(STDERR_TAIL_BYTES, 2048);
    assert_eq!(STDERR_TAIL_LINES, 20);
    assert_eq!(STDERR_TAIL_LINE, 200);
}

/// Catches blank lines, line ends or white space reported as text: nothing written, or only
/// white space, is no line; a carriage return before a line feed, trailing blanks and blank
/// lines are dropped; a line with no line feed at the end is kept.
#[test]
fn blank_lines_and_line_ends_are_dropped_from_the_standard_error() {
    assert_eq!(Ring::new().tail_lines(), Vec::<String>::new());
    assert_eq!(ring_of(b" \n\r\n\t\n").tail_lines(), Vec::<String>::new());
    assert_eq!(
        ring_of(b"first\r\n\r\n   \nsecond  \nthird").tail_lines(),
        ["first", "second", "third"]
    );
}

/// Catches the first lines kept instead of the last: of 25 short lines, the last 20.
#[test]
fn the_last_20_lines_of_the_standard_error_are_kept() {
    let text: String = (0..25).map(|n| format!("line {n}\n")).collect();
    let want: Vec<String> = (5..25).map(|n| format!("line {n}")).collect();
    assert_eq!(ring_of(text.as_bytes()).tail_lines(), want);
}

/// Catches the end of a line cut by the 2 KiB bound reported as if it were a whole line: of
/// 15 lines of 200 bytes, the last 2048 bytes begin 48 bytes before the end of the fifth, which
/// is left out; the ten whole lines after it are kept.
#[test]
fn a_line_cut_by_the_byte_bound_is_left_out() {
    let line = |n: usize| format!("{n:02}{}", "x".repeat(197));
    let text: String = (0..15).map(|n| line(n) + "\n").collect();
    assert_eq!(text.len(), 3000);
    let want: Vec<String> = (5..15).map(line).collect();
    assert_eq!(ring_of(text.as_bytes()).tail_lines(), want);
}

/// Catches a cut line dropped when it is all that is left, so that a hook that wrote one long
/// line reports nothing: a ring that dropped bytes and holds a single line, with or without
/// its line feed, reports it.
#[test]
fn a_cut_line_that_is_the_only_one_is_kept() {
    let mut ring = Ring::with_capacity(10);
    ring.push(b"abcdefghijklmnop");
    assert!(ring.cut());
    assert_eq!(ring.tail_lines(), ["ghijklmnop"]);
    let mut ring = Ring::with_capacity(10);
    ring.push(b"0123456789abc\n");
    assert_eq!(ring.tail_lines(), ["456789abc"]);
}

/// Catches a long line reported whole, cut inside a character, or cut without a mark: a line of
/// 201 bytes is cut to 197 and the mark; one of 300 bytes of two-byte characters is cut at the
/// character boundary before byte 197; a line of exactly 200 bytes is kept whole; bytes that
/// are not UTF-8 are replaced, not dropped.
#[test]
fn a_long_line_is_cut_at_a_character_with_a_mark() {
    let exact = "e".repeat(200);
    let long = "e".repeat(201);
    let wide = "é".repeat(150);
    let text = format!("{exact}\n{long}\n{wide}\nbad \u{fffd}");
    let mut bytes = text.into_bytes();
    // The replacement character above becomes a byte that is not UTF-8.
    let at = bytes.len() - 3;
    bytes.splice(at.., [0xff]);
    assert_eq!(
        ring_of(&bytes).tail_lines(),
        [
            exact,
            format!("{}…", "e".repeat(197)),
            format!("{}…", "é".repeat(98)),
            "bad \u{fffd}".to_owned(),
        ]
    );
}
