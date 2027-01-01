# =============================================================================
# book.mojo -- the book of alerts: what the last observation found, with when each alert was first observed, and the error log line
# an alert is logged with when an observation first finds it.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_book.rs (`Book`, `Book::new`, `observe_with`) and the `Book::over` and
# `Book::list_with` of alerts_rows.rs: the alerts the last observation found, each with when it was first observed, in memory and,
# over rows (`Book.over`), in the rows too for the kinds that have rows (`Kind.noted_in_rows`), which decide which coordinator logs an
# alert. An alert the last observation did not find is first observed now and logged; one it found keeps its time; one it found and
# this did not is forgotten. Over rows, the alerts of the kinds the rows hold are noted in them, and the others, or all of them when
# the rows cannot be written, are judged by the book's memory.
#
# Differences from the Rust:
# - `observe` takes the alerts already found and the second they were found at, where the Rust's `observe_with` takes the closure
#   that finds them under the book's lock: there is no second thread to hold a lock against (the observation is a tick the caller
#   drives, step H14), so the book has no mutex; a failed find is a caller that does not call `observe`, and nothing is noted.
# - The book is generic over its rows (`Book[R: AlertRows]`); a book with none is a `Book[NoRows]`, and `Book.over` is a constructor
#   of a book over rows.
# - `logged` is the text of each line the book logged, in order (`alert_line`): komira's log has no capture, so a test reads what
#   was logged here.
#
# Not here: the observation that finds the alerts (`observe_alerts`, `find_alerts`) and `Alerts.List`, which are observe.mojo's.
# =============================================================================

from log import ArgStr, Field, warn

from hostkeeper_coordinator_alerts.alert_rows import AlertRows, logged_alert, observed, rowed_keys
from hostkeeper_coordinator_alerts.alerts import Alert, Observed, Subject
from hostkeeper_coordinator_alerts.thresholds import Thresholds

comptime _MODULE = "hostkeeper_coordinator_alerts.book"


struct Seen(Copyable, Movable):
    """An alert of the last observation and when it was first observed."""

    var subject: Subject
    var first_unix: UInt64

    def __init__(out self, var subject: Subject, first_unix: UInt64):
        self.subject = subject^
        self.first_unix = first_unix


def _first_seen(seen: List[Seen], subject: Subject) -> Optional[UInt64]:
    """When the last observation first observed the alert of `subject`; none when it did not find it."""
    for i in range(len(seen)):
        if seen[i].subject == subject:
            return Optional[UInt64](seen[i].first_unix)
    return Optional[UInt64]()


struct Book[R: AlertRows](Movable):
    """The alerts the last observation found, each with when it was first observed."""

    var thresholds: Thresholds
    """What the derivation of the alerts is judged by."""
    var seen: List[Seen]
    """The alerts of the last observation, in their order."""
    var rows: Optional[Self.R]
    """The rows the book notes the alerts of the kinds that have rows in, when it is over a database."""
    var logged: List[String]
    """The text of every line the book logged, oldest first."""

    def __init__(out self, var thresholds: Thresholds):
        """A book that derives with `thresholds` and has no rows."""
        self.thresholds = thresholds^
        self.seen = List[Seen]()
        self.rows = Optional[Self.R]()
        self.logged = List[String]()

    @staticmethod
    def over(var thresholds: Thresholds, var rows: Self.R) -> Self:
        """A book that derives with `thresholds` and notes its alerts in `rows`."""
        var out = Self(thresholds^)
        out.rows = Optional[Self.R](rows^)
        return out^

    def observe(mut self, alerts: List[Alert], unix: UInt64) -> List[Observed]:
        """Notes `alerts`, found at `unix`: an alert the last observation did not find is first observed now and logged; one it
        found keeps its time; one it found and this did not is forgotten. Over rows, the alerts of the kinds the rows hold are
        noted in them (and the first second is the row's), and the others, or all of them when the rows cannot be written, are
        judged by the book's memory."""
        var noted = observed(self.rows, alerts, unix, self.logged)
        var out = List[Observed]()
        var next = 0
        for i in range(len(alerts)):
            if noted and alerts[i].subject.kind.noted_in_rows():
                out.append(noted.value()[next].copy())
                next += 1
                continue
            var first = _first_seen(self.seen, alerts[i].subject)
            if not first:
                logged_alert(alerts[i], self.logged)
                first = Optional[UInt64](unix)
            out.append(Observed(alerts[i].copy(), first.value()))
        var kept = List[Seen]()
        for i in range(len(out)):
            kept.append(Seen(out[i].alert.subject.copy(), out[i].first_unix))
        self.seen = kept^
        return out^

    def list_with(mut self, alerts: List[Alert], unix: UInt64) -> List[Observed]:
        """The `alerts` found at `unix`, for a list: over rows, each of the kinds the rows hold with the first observed second
        its row holds (`unix` for one with no row yet), each of the others with the second the book's memory holds (`unix` for
        one it does not hold), nothing written or logged; without rows, or when they cannot be read, an observation
        (`Book.observe`)."""
        if not self.rows:
            return self.observe(alerts, unix)
        var firsts: List[Optional[UInt64]]
        try:
            firsts = self.rows.value().firsts(rowed_keys(alerts))
        except why:
            warn["the alert rows could not be read: the alerts are observed by this coordinator", _MODULE](
                Field("why", ArgStr(String(why)))
            )
            return self.observe(alerts, unix)
        var out = List[Observed]()
        var next = 0
        for i in range(len(alerts)):
            var first: Optional[UInt64]
            if alerts[i].subject.kind.noted_in_rows():
                first = firsts[next]
                next += 1
            else:
                first = _first_seen(self.seen, alerts[i].subject)
            out.append(Observed(alerts[i].copy(), first.value() if first else unix))
        return out^
