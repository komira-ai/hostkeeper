# =============================================================================
# testing_book.mojo -- what the tests of the book and of the alert rows build, and the scenarios every store of the rows must keep.
# =============================================================================
#
# Ports the helpers of crates/hostkeeper-coordinator/src/alerts_book_tests.rs, alerts_rowless_tests.rs and
# store/postgres/tests/alert_rows.rs (`halt_alert`, `alert`, `firsts`, `key`, the logged-line counts) and the runs that test file makes of a
# coordinator over rows, as runs of a `Book` over rows of any kind (`AlertRows`): the same scenarios run over `MemoryAlertRows` and
# over `PgAlerts`, so the two tables are held to one meaning. Not a test itself: the test files import it.
#
# Differences from the Rust: the two coordinators of a scenario are two books over the rows (the database is what they share), and what
# a book logged is read from `Book.logged` where the Rust reads the process's log.
# =============================================================================

from std.testing import assert_equal

from hostkeeper_coordinator_alerts.alert_rows import AlertRows, Key, Noted, key
from hostkeeper_coordinator_alerts.alerts import Alert, Observed, Said, Subject
from hostkeeper_coordinator_alerts.book import Book
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.thresholds import Thresholds

comptime UNIX: UInt64 = 1_800_000_000
"""The unix time of the coordinator's clock at 0."""


def halt_alert(host: String) -> Alert:
    """The halt of `kbf` at version 2.0 that `host` reported."""
    return Alert(
        Subject.of(Kind.HALT, service="kbf", host=host, version="2.0"), "kbf is halted by " + host, Said()
    )


def service_halt(service: String) -> Alert:
    """The halt of `service`, with no host."""
    return Alert(Subject.of(Kind.HALT, service=service, version="9.4271"), service + " is halted", Said())


def alert_of(kind: Kind, host: String, finding: String, message: String) -> Alert:
    """An alert of `kind` about `host` and `finding`, with `message`."""
    return Alert(Subject.of(kind, host=host, finding=finding), message, Said())


def key_of(kind: String, service: String, host: String) -> Key:
    """The key of an alert of kind `kind` about `service` and `host`, the rest empty."""
    return Key(kind, service, host)


def firsts_text(observed: List[Observed]) -> String:
    """The host, finding and first observed second of each of `observed`, in their order, as text."""
    var out = String()
    for i in range(len(observed)):
        if i > 0:
            out += "; "
        var one = observed[i].alert.subject.host + "/" + observed[i].alert.subject.finding
        out += one + "@" + String(observed[i].first_unix - UNIX)
    return out^


def services_text(observed: List[Observed]) -> String:
    """The service and first observed second of each of `observed`, as text: the second is seconds past `UNIX`."""
    var out = String()
    for i in range(len(observed)):
        if i > 0:
            out += "; "
        out += observed[i].alert.subject.service + "@" + String(observed[i].first_unix - UNIX)
    return out^


def noted_text(noted: List[Noted]) -> String:
    """Each of `noted` as `second/made`, in order."""
    var out = String()
    for i in range(len(noted)):
        if i > 0:
            out += " "
        out += String(noted[i].first_unix) + ("/new" if noted[i].made else "/held")
    return out^


def held_text[R: AlertRows](rows: R, keys: List[Key]) raises -> String:
    """The first second the rows hold of each of `keys` (`-` for none), in order, as text."""
    var firsts = rows.firsts(keys)
    var out = String()
    for i in range(len(firsts)):
        if i > 0:
            out += " "
        out += String(firsts[i].value()) if firsts[i] else String("-")
    return out^


def count_lines(logged: List[String], token: String) -> Int:
    """How many of the lines `logged` contain `token`."""
    var count = 0
    for i in range(len(logged)):
        if token in logged[i]:
            count += 1
    return count


def new_book[R: AlertRows](rows: R) -> Book[R]:
    """A book of the default thresholds that notes its alerts in `rows`."""
    return Book[R].over(Thresholds(), rows.copy())


def note_contract[R: AlertRows](rows: R) raises:
    """What noting a found set answers, of any rows: each alert's first second and whether this note made its row (new ones with
    the second of the note and new, held ones with the held second and held, in the order of the found set); an alert that differs in
    one text only is another row; one subject twice in a set is one row with one second; the rows of the alerts not found are deleted
    in the same note; an empty set deletes every row; a second past what the column holds is kept at its largest."""
    var a = key_of("halt", "web", "n1")
    var b = key_of("silent_host", "", "n2")
    var c = key_of("halt", "db", "")
    var other = key_of("halt", "web", "n1")
    other.other_host = "n9"
    var all = List[Key]()
    all.append(a.copy())
    all.append(b.copy())
    all.append(c.copy())
    all.append(other.copy())

    assert_equal(noted_text(rows.note(List[Key](), 50)), "")
    var ab = List[Key]()
    ab.append(a.copy())
    ab.append(b.copy())
    assert_equal(noted_text(rows.note(ab^, 100)), "100/new 100/new")
    var cab = List[Key]()
    cab.append(c.copy())
    cab.append(a.copy())
    cab.append(b.copy())
    assert_equal(noted_text(rows.note(cab^, 200)), "200/new 100/held 100/held")
    assert_equal(held_text(rows, all), "100 100 200 -")

    # Not found: deleted; found again later: new, with the later second.
    var only_b = List[Key]()
    only_b.append(b.copy())
    assert_equal(noted_text(rows.note(only_b^, 300)), "100/held")
    assert_equal(held_text(rows, all), "- 100 - -")
    var again = List[Key]()
    again.append(a.copy())
    again.append(b.copy())
    assert_equal(noted_text(rows.note(again^, 400)), "400/new 100/held")

    # The same subject twice is one row, with one second.
    var twice = List[Key]()
    twice.append(c.copy())
    twice.append(c.copy())
    twice.append(other.copy())
    assert_equal(noted_text(rows.note(twice.copy(), 500)), "500/new 500/held 500/new")
    assert_equal(held_text(rows, all), "- - 500 500")
    assert_equal(noted_text(rows.note(twice^, 600)), "500/held 500/held 500/held")

    # A second that does not fit the column is its largest.
    var last = List[Key]()
    last.append(a.copy())
    assert_equal(noted_text(rows.note(last^, UInt64.MAX)), "9223372036854775807/new")

    # An empty set clears every row.
    assert_equal(noted_text(rows.note(List[Key](), 700)), "")
    assert_equal(held_text(rows, all), "- - - -")


def in_turn[R: AlertRows](rows: R) raises:
    """Two books over the rows, each of a coordinator: one that observes two halts logs each once; the other, that observes them
    later by a clock of its own, logs none of them and answers the first second the rows hold; the other way round, after the rows
    are emptied, the second book's clock is the one the rows hold."""
    var one = new_book(rows)
    var two = new_book(rows)
    var halts = List[Alert]()
    halts.append(service_halt("db"))
    halts.append(service_halt("web"))
    var first = one.observe(halts, UNIX)
    assert_equal(services_text(first), "db@0; web@0")
    assert_equal(len(one.logged), 2)
    var second = two.observe(halts, UNIX + 500)
    assert_equal(len(two.logged), 0)
    assert_equal(services_text(second), "db@0; web@0")
    assert_equal(len(one.observe(halts, UNIX + 15)), 2)
    assert_equal(len(one.logged), 2)

    _ = rows.note(List[Key](), 0)
    var later = two.observe(halts, UNIX + 500)
    assert_equal(services_text(later), "db@500; web@500")
    assert_equal(len(two.logged), 2)
    assert_equal(services_text(one.observe(halts, UNIX + 515)), "db@500; web@500")
    assert_equal(len(one.logged), 2)


def cleared[R: AlertRows](rows: R) raises:
    """An alert whose condition ends is deleted from the rows by the next observation (the other one's row stays), and when the
    condition returns it is logged again and first observed anew."""
    var book = new_book(rows)
    var both = List[Alert]()
    both.append(service_halt("db"))
    both.append(service_halt("web"))
    _ = book.observe(both, UNIX)
    assert_equal(len(book.logged), 2)
    var keys = List[Key]()
    keys.append(key(both[0]))
    keys.append(key(both[1]))

    var only_db = List[Alert]()
    only_db.append(service_halt("db"))
    assert_equal(services_text(book.observe(only_db, UNIX + 15)), "db@0")
    assert_equal(len(book.logged), 2)
    assert_equal(held_text(rows, keys), String(UNIX) + " -")

    assert_equal(services_text(book.observe(both, UNIX + 500)), "db@0; web@500")
    assert_equal(len(book.logged), 3)
    assert_equal(count_lines(book.logged, "web is halted"), 2)


def listed[R: AlertRows](rows: R) raises:
    """Over rows, a list writes and logs nothing: an alert the job has not noted is answered with the second of the list, no row is
    made and nothing is logged; once the observation has noted them, a list on another book answers the rows' first second and not
    its own clock's; and a list that derives fewer alerts deletes no row."""
    var one = new_book(rows)
    var two = new_book(rows)
    var halts = List[Alert]()
    halts.append(service_halt("db"))
    halts.append(service_halt("web"))
    var keys = List[Key]()
    keys.append(key(halts[0]))
    keys.append(key(halts[1]))
    assert_equal(services_text(two.list_with(halts, UNIX + 500)), "db@500; web@500")
    assert_equal(held_text(rows, keys), "- -")
    assert_equal(len(two.logged), 0)

    _ = one.observe(halts, UNIX)
    assert_equal(len(one.logged), 2)
    assert_equal(services_text(two.list_with(halts, UNIX + 500)), "db@0; web@0")
    assert_equal(len(two.logged), 0)

    var only_db = List[Alert]()
    only_db.append(service_halt("db"))
    assert_equal(services_text(one.list_with(only_db, UNIX + 500)), "db@0")
    assert_equal(held_text(rows, keys), String(UNIX) + " " + String(UNIX))
    assert_equal(len(one.logged), 2)


def host_health_has_no_row[R: AlertRows](rows: R) raises:
    """An alert of host health (the kinds the rows' key, with no finding, cannot tell apart) is observed over rows with the second of
    its observation and logged, but makes no row, while the halts beside it make theirs; a later observation and a list answer it
    with the same second and delete no row."""
    var book = new_book(rows)
    var full = alert_of(Kind.STORAGE_FAILING, "n1", "filesystem_full//", "n1: a filesystem is full")
    var found = List[Alert]()
    found.append(service_halt("db"))
    found.append(full.copy())
    found.append(service_halt("web"))
    var keys = List[Key]()
    keys.append(key(found[0]))
    keys.append(key(found[1]))
    keys.append(key(found[2]))

    assert_equal(firsts_text(book.observe(found, UNIX)), "/@0; n1/filesystem_full//@0; /@0")
    assert_equal(held_text(rows, keys), String(UNIX) + " - " + String(UNIX))
    assert_equal(len(book.logged), 3)

    assert_equal(firsts_text(book.observe(found, UNIX + 15)), "/@0; n1/filesystem_full//@0; /@0")
    assert_equal(len(book.logged), 3)
    assert_equal(firsts_text(book.list_with(found, UNIX + 30)), "/@0; n1/filesystem_full//@0; /@0")
    assert_equal(held_text(rows, keys), String(UNIX) + " - " + String(UNIX))
    assert_equal(len(book.logged), 3)
