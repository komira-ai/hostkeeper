# =============================================================================
# conformance.mojo -- the contract of a Backend, as one suite run against every implementation.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/conformance_tests.rs (docs/design/coordinator-storage.md section 12):
# the clauses, `run`, and the fake's subject. It is a module of the package, not a test file, because a test file cannot
# be shared: the fake's test, the suite's own test (conformance_flawed.mojo) and the Postgres store's test each run it.
# Each clause answers how the backend fared (`Outcome`: none when it holds, else what it found), so that the suite's own
# test can run it against backends wrong in one way each and see the clause that names the fault fail, and only that one.
#
# The clauses:
# - `all_or_nothing`: a commit of several parts that fails leaves every part as it was. Its audit lines may stay in a log
#   that is only appended to; no number is held twice.
# - `load_gives_back`: a load gives back what was committed, every list in its order; an entry at its default may come
#   back as absent (`normal`), which the code reads the same. A state's audit ring is the entries of the lines committed
#   with it, as a store keeps it. The desired state holds a release (targets and an index digest), given back equal.
# - `failed_keeps`: a commit of one part (the verdicts, the accounts) that fails leaves that part as it was.
# - `numbering_continues`: a backend started again holds every audit line, in order, and its newest number
#   (`Backend.last_seq`), so a store numbers on from it.
# - `audit_pages`: `audit_page` answers every filter, `since_seq` and `newest` alike, as the lines held filtered by hand.
# - `spent_until_past`: a spent id is refused again until it is past, and after a restart.
#
# HOW TO RUN IT OVER A BACKEND. Write a struct that implements `Subject`: its comptime `Store` is the backend's type, `live`
# is a handle on the backend that commits, `restarted` a handle on one started again on what the live one made durable (a
# new store opened on the same database; for the fake, a copy that shares the memory), and `failing(on)` makes every commit
# of the live backend fail (`True`) or none (`False`). Write a struct that implements `SubjectFactory` whose `make(clause)`
# builds a subject of its own for the named clause (a new database), then call `run_all(factory)`: it answers the clauses
# that failed, each with what it found, and an empty list when the backend keeps the contract. Nothing in either trait is
# the fake's: `OnFake` below is the one example. A method of a subject that cannot do what it is asked raises `Found` with
# the reason, which fails the clause that asked.
#
# Differences from the Rust. `Subject` answers `Self`'s `Store` (the backend's type) where the Rust answers an `Arc<dyn
# Backend>`; `run` takes a factory in place of a closure; the subjects of the files are not ported (Decision D5) and the
# Postgres store's is its own test's; the clause table `CLAUSES` is `clause_names` and `run_clause`.
# =============================================================================

from hostkeeper_coordinator_store.accounts import Accounts
from hostkeeper_coordinator_store.audit import Actor, AuditEntry, AuditLine, Filter, Logged, Query
from hostkeeper_coordinator_store.backend import Backend, Loaded, LoggedVisitor
from hostkeeper_coordinator_store.commit import Commit, Pair
from hostkeeper_coordinator_store.conformance_data import (
    Found,
    desired_at,
    desired_with_release,
    komira_registry_after_two_puts,
    lines,
    normal,
    rich_accounts,
    rich_layout,
    rich_ops,
    rich_verdicts,
    ring,
    users_only,
    with_host_groups,
)
from hostkeeper_coordinator_store.desired import Held as DesiredHeld
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld

comptime Outcome = Optional[Found]
"""How one clause fared: none when it holds, else what it found."""


# =============================================================================
# The subject and its factory.
# =============================================================================


trait Subject(Movable, Deinitable):
    """A backend under the suite: the one live, and one started again on what it holds."""

    comptime Store: Backend
    """The type of the backend."""

    def live(self) raises Found -> Self.Store:
        """The backend that commits."""
        ...

    def restarted(self) raises Found -> Self.Store:
        """A backend started again on what the live one made durable."""
        ...

    def failing(self, on: Bool) raises Found:
        """From now on, every commit of the live backend fails (`True`), or none does."""
        ...


trait SubjectFactory:
    """What makes a subject of its own for each clause, so that no clause sees what another committed."""

    comptime Made: Subject

    def make(self, clause: String) raises Found -> Self.Made:
        """A subject on a backend that holds nothing."""
        ...


struct OnFake(Subject):
    """The fake: copies share what it holds, so a copy is the fake started again."""

    comptime Store = Fake

    var fake: Fake

    def __init__(out self):
        self.fake = Fake()

    def live(self) raises Found -> Self.Store:
        return self.fake.copy()

    def restarted(self) raises Found -> Self.Store:
        return self.fake.copy()

    def failing(self, on: Bool) raises Found:
        if on:
            self.fake.fail()
        else:
            self.fake.heal()


struct FakeFactory(SubjectFactory):
    """Makes a fake of its own for each clause."""

    comptime Made = OnFake

    def __init__(out self):
        pass

    def make(self, clause: String) raises Found -> Self.Made:
        return OnFake()


# =============================================================================
# Helpers.
# =============================================================================


def _check(holds: Bool, what: String) raises Found:
    """Raises `what` unless `holds`."""
    if not holds:
        raise Found(what.copy())


def _commit[B: Backend](backend: B, change: Commit, what: String) raises Found:
    """Commits `change`, which must be taken."""
    try:
        backend.commit(change)
    except why:
        raise Found(what + ": " + String(why))


def _refused[B: Backend](backend: B, change: Commit) -> Bool:
    """Whether `backend` refuses `change`."""
    try:
        backend.commit(change)
    except:
        return True
    return False


def _loaded[B: Backend](backend: B) raises Found -> Loaded:
    """What `backend` loads, as every backend holds it alike."""
    try:
        return backend.load().alike()
    except why:
        raise Found(String("the load failed: ") + String(why))


struct _Seqs(LoggedVisitor):
    var seqs: List[UInt64]

    def __init__(out self):
        self.seqs = List[UInt64]()

    def visit(mut self, var line: Logged):
        self.seqs.append(line.entry.seq)


def _every_line[B: Backend](backend: B) raises Found -> List[UInt64]:
    """The number of every audit line `backend` holds, in the order it gives them."""
    var seen = _Seqs()
    try:
        backend.audit_each(seen)
    except why:
        raise Found(String("the audit could not be read: ") + String(why))
    return seen.seqs.copy()


def _pair[T: Copyable & Deinitable](before: T, after: T) -> Optional[Pair[T]]:
    return Optional[Pair[T]](Pair[T](before.copy(), after.copy()))


def _seqs_text(seqs: List[UInt64]) -> String:
    var out = String("[")
    for i in range(len(seqs)):
        if i > 0:
            out += ", "
        out += String(seqs[i])
    return out + "]"


# =============================================================================
# The clauses.
# =============================================================================


def _all_or_nothing[S: Subject](subject: S) raises Found:
    var live = subject.live()
    var empty_desired = DesiredHeld()
    var empty_ops = OpsState()
    var first_desired = desired_at("1.0", "a")
    var first_ops = OpsState()
    var rich = rich_ops()
    for i in range(1, len(rich.excluded)):
        first_ops.excluded.append(rich.excluded[i].copy())
    var first_lines = lines(1, 2)
    first_ops.audit = ring(first_lines)
    var first = Commit()
    first.desired = _pair(empty_desired, first_desired)
    first.ops = _pair(empty_ops, first_ops)
    first.audit = first_lines.copy()
    _commit(live, first, String("the first commit failed"))
    var second_desired = desired_at("2.0", "b")
    var second_ops = rich_ops()
    second_ops.audit = ring(lines(1, 3))
    var second = Commit()
    second.desired = _pair(first_desired, second_desired)
    second.ops = _pair(first_ops, second_ops)
    second.audit = lines(3, 3)
    subject.failing(True)
    var refused = _refused(live, second)
    subject.failing(False)
    _check(refused, String("a commit told to fail was taken"))
    var after = _loaded(subject.restarted())
    _check(after.desired == first_desired, String("the desired state of a failed commit landed"))
    _check(
        normal(after.ops) == normal(first_ops),
        String("the operations state of a failed commit landed"),
    )
    var seqs = _every_line(subject.restarted())
    var ordered = True
    for i in range(1, len(seqs)):
        if seqs[i - 1] >= seqs[i]:
            ordered = False
    _check(ordered, String("an audit number is held twice or out of order: ") + _seqs_text(seqs))
    _check(
        len(seqs) >= 2 and seqs[0] == 1 and seqs[1] == 2,
        String("the lines of the commit that landed are not held: ") + _seqs_text(seqs),
    )


def _load_gives_back[S: Subject](subject: S) raises Found:
    var live = subject.live()
    var desired = desired_with_release("2.0", "c")
    var ops = rich_ops()
    var verdicts = rich_verdicts()
    var accounts = rich_accounts()
    var layout = rich_layout()
    desired.repositories = komira_registry_after_two_puts()
    with_host_groups(desired, ops)
    var audit = lines(1, 3)
    audit[1].detail.host_group = Optional[String]("web")
    ops.audit = ring(audit)
    var first = Commit()
    first.desired = _pair(DesiredHeld(), desired)
    first.ops = _pair(OpsState(), ops)
    first.audit = audit^
    _commit(live, first, String("the commit failed"))
    var by_verdicts = Commit()
    by_verdicts.verdicts = _pair(VerdictsHeld(), verdicts)
    _commit(live, by_verdicts, String("the verdicts' commit failed"))
    var by_accounts = Commit()
    by_accounts.accounts = _pair(Accounts(), accounts)
    _commit(live, by_accounts, String("the accounts' commit failed"))
    var by_layout = Commit()
    by_layout.layout = _pair(Layout(), layout)
    _commit(live, by_layout, String("the layout's commit failed"))
    var back = _loaded(subject.restarted())
    _check(back.desired == desired, String("the desired state came back changed"))
    _check(back.desired.releases == desired.releases, String("the releases came back changed"))
    _check(back.desired.host_groups == desired.host_groups, String("the host groups came back changed"))
    _check(
        back.ops.host_groups.without_defaults() == ops.host_groups.without_defaults(),
        String("the groups' marks came back changed"),
    )
    _check(back.desired.repositories == desired.repositories, String("the repositories came back changed"))
    _check(normal(back.ops) == normal(ops), String("the operations state came back changed"))
    _check(back.verdicts == verdicts, String("the verdicts came back changed"))
    _check(back.accounts == accounts, String("the accounts came back changed"))
    _check(back.layout == layout, String("the layout came back changed"))


def _failed_keeps[S: Subject](subject: S) raises Found:
    var live = subject.live()
    var none = VerdictsHeld()
    var first = rich_verdicts()
    var second = VerdictsHeld()
    var put = Commit()
    put.verdicts = _pair(none, first)
    _commit(live, put, String("the first commit failed"))
    var refuse = Commit()
    refuse.verdicts = _pair(first, second)
    subject.failing(True)
    var refused = _refused(live, refuse)
    subject.failing(False)
    _check(refused, String("a commit told to fail was taken"))
    var held = users_only(rich_accounts())
    var changed = Accounts()
    var put_accounts = Commit()
    put_accounts.accounts = _pair(changed, held)
    _commit(live, put_accounts, String("the accounts' first commit failed"))
    var refuse_accounts = Commit()
    refuse_accounts.accounts = _pair(held, changed)
    subject.failing(True)
    var refused_accounts = _refused(live, refuse_accounts)
    subject.failing(False)
    _check(refused_accounts, String("an accounts' commit told to fail was taken"))
    var back = _loaded(subject.restarted())
    _check(back.verdicts == first, String("a failed commit changed the verdicts"))
    _check(back.accounts == held, String("a failed commit changed the accounts"))


def _numbering_continues[S: Subject](subject: S) raises Found:
    var live = subject.live()
    var state = OpsState()
    var held = lines(1, 3)
    for i in range(len(held)):
        var change = Commit()
        change.ops = _pair(state, state)
        change.audit.append(held[i].copy())
        _commit(live, change, String("a commit failed"))
    var again = subject.restarted()
    _check(
        again.last_seq() == 3,
        String("a restart holds ") + String(again.last_seq()) + " as its newest number",
    )
    var next = Commit()
    next.ops = _pair(state, state)
    next.audit = lines(4, 4)
    _commit(again, next, String("a commit after the restart failed"))
    var seqs = _every_line(subject.restarted())
    _check(
        len(seqs) == 4 and seqs[0] == 1 and seqs[1] == 2 and seqs[2] == 3 and seqs[3] == 4,
        String("the audit holds ") + _seqs_text(seqs),
    )


@fieldwise_init
struct _Named(Copyable, Movable):
    var name: String
    var filter: Filter


def _filters() -> List[_Named]:
    """The ten filters of `audit_pages`."""
    var out = List[_Named]()
    out.append(_Named("every", Filter()))
    var by = Filter()
    by.by_name = Optional[String]("alice")
    out.append(_Named("by", by^))
    var action = Filter()
    action.actions.append("halt")
    out.append(_Named("action", action^))
    var actions = Filter()
    actions.actions.append("halt")
    actions.actions.append("exclude")
    out.append(_Named("actions", actions^))
    var service = Filter()
    service.service = Optional[String]("web")
    out.append(_Named("service", service^))
    var node = Filter()
    node.node_id = Optional[String]("s1")
    out.append(_Named("node", node^))
    var operator = Filter()
    operator.actor = Optional[Actor](Actor.OPERATOR)
    out.append(_Named("operator", operator^))
    var ci = Filter()
    ci.actor = Optional[Actor](Actor.CI)
    ci.service = Optional[String]("kbf")
    out.append(_Named("ci", ci^))
    var group = Filter()
    group.host_group = Optional[String]("alpha")
    out.append(_Named("group", group^))
    var both = Filter()
    both.host_group = Optional[String]("beta")
    both.service = Optional[String]("kbf")
    out.append(_Named("group and service", both^))
    return out^


def _page_by_hand(held: List[AuditLine], since_seq: UInt64, limit: Int, newest: Bool, filter: Filter) -> List[Logged]:
    """The page the lines `held` make for the query, filtered by hand."""
    var want = List[Logged]()
    for line in held:
        var logged = line.copy().into_logged()
        if logged.entry.seq > since_seq and filter.keeps(logged.entry):
            want.append(logged^)
    var out = List[Logged]()
    if newest:
        var skip = len(want) - limit
        if skip < 0:
            skip = 0
        for i in range(skip, len(want)):
            out.append(want[i].copy())
    else:
        for i in range(min(limit, len(want))):
            out.append(want[i].copy())
    return out^


def _seqs_of(page: List[Logged]) -> List[UInt64]:
    var out = List[UInt64]()
    for one in page:
        out.append(one.entry.seq)
    return out^


@fieldwise_init
struct _Window(Copyable, Movable):
    var since_seq: UInt64
    var limit: Int
    var newest: Bool


def _windows() -> List[_Window]:
    """The four pages asked of each filter."""
    var out = List[_Window]()
    out.append(_Window(0, 5, False))
    out.append(_Window(4, 3, False))
    out.append(_Window(0, 4, True))
    out.append(_Window(9, 5, True))
    return out^


def _numbers(*seqs: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for i in range(len(seqs)):
        out.append(seqs[i])
    return out^


def _audit_pages[S: Subject](subject: S) raises Found:
    var live = subject.live()
    var state = OpsState()
    # The lines numbered 1 to 8 name a host group: `alpha` for the odd ones, `beta` for 2 and 6.
    var held = List[AuditLine]()
    var twelve = lines(1, 12)
    for line in twelve:
        var logged = line.copy().into_logged()
        var seq = logged.entry.seq
        if seq >= 1 and seq <= 8 and seq % 2 == 1:
            logged.entry.host_group = Optional[String]("alpha")
        elif seq == 2 or seq == 6:
            logged.entry.host_group = Optional[String]("beta")
        else:
            logged.entry.host_group = Optional[String]()
        var at = UInt64(0)
        if logged.at_unix:
            at = logged.at_unix.value()
        held.append(AuditLine.of(logged.entry, at))
    var put = Commit()
    put.ops = _pair(state, state)
    put.audit = held.copy()
    _commit(live, put, String("the commit failed"))
    var filters = _filters()
    var windows = _windows()
    for f in range(len(filters)):
        for w in range(len(windows)):
            var since_seq = windows[w].since_seq
            var limit = windows[w].limit
            var newest = windows[w].newest
            var want = _page_by_hand(held, since_seq, limit, newest, filters[f].filter)
            var page: List[Logged]
            try:
                page = live.audit_page(Query(since_seq, limit, newest, filters[f].filter.copy()))
            except why:
                raise Found(String("a page could not be read: ") + String(why))
            _check(
                page == want,
                filters[f].name
                + " since "
                + String(since_seq)
                + " limit "
                + String(limit)
                + " newest "
                + String(newest)
                + ": "
                + _seqs_text(_seqs_of(page)),
            )
    var groups = List[String]()
    groups.append("alpha")
    groups.append("beta")
    groups.append("gamma")
    var wanted = List[List[UInt64]]()
    wanted.append(_numbers(1, 3, 5, 7))
    wanted.append(_numbers(2, 6))
    wanted.append(List[UInt64]())
    for g in range(len(groups)):
        var filter = Filter()
        filter.host_group = Optional[String](groups[g])
        var page: List[Logged]
        try:
            page = live.audit_page(Query(0, 50, False, filter^))
        except why:
            raise Found(String("a page could not be read: ") + String(why))
        var found = _seqs_of(page)
        _check(found == wanted[g], String("the lines of ") + groups[g] + " are " + _seqs_text(found))


def _spent_until_past[S: Subject](subject: S) raises Found:
    var live = subject.live()
    try:
        live.spend("j1", 100, 10)
    except why:
        raise Found(String("a first spend failed: ") + String(why))
    var replayed = False
    try:
        live.spend("j1", 100, 50)
    except why:
        replayed = why.kind == BackendError.SPENT
    _check(replayed, String("an id spent and not past was taken again"))
    try:
        live.spend("j1", 200, 100)
    except why:
        raise Found(String("an id past was refused: ") + String(why))
    var again = subject.restarted()
    var back = _loaded(again)
    var kept = False
    for one in back.spent:
        if one.jti == "j1" and one.until == 200:
            kept = True
    _check(kept, String("a restart lost the spent id"))
    var refused = False
    try:
        again.spend("j1", 300, 150)
    except why:
        refused = why.kind == BackendError.SPENT
    _check(refused, String("a restart takes an id it holds as spent"))


# =============================================================================
# The public clauses: each answers how the backend fared.
# =============================================================================


def all_or_nothing[S: Subject](subject: S) -> Outcome:
    """A commit of several parts that fails leaves every part as it was."""
    try:
        _all_or_nothing(subject)
    except found:
        return Outcome(found^)
    return Outcome()


def load_gives_back[S: Subject](subject: S) -> Outcome:
    """A load gives back what was committed, every list in its order."""
    try:
        _load_gives_back(subject)
    except found:
        return Outcome(found^)
    return Outcome()


def failed_keeps[S: Subject](subject: S) -> Outcome:
    """A commit of one part that fails leaves that part as it was."""
    try:
        _failed_keeps(subject)
    except found:
        return Outcome(found^)
    return Outcome()


def numbering_continues[S: Subject](subject: S) -> Outcome:
    """A backend started again holds every audit line, in order, and its newest number."""
    try:
        _numbering_continues(subject)
    except found:
        return Outcome(found^)
    return Outcome()


def audit_pages[S: Subject](subject: S) -> Outcome:
    """`audit_page` answers every filter, `since_seq` and `newest` alike, as the lines held filtered by hand."""
    try:
        _audit_pages(subject)
    except found:
        return Outcome(found^)
    return Outcome()


def spent_until_past[S: Subject](subject: S) -> Outcome:
    """A spent id is refused again until it is past, and after a restart."""
    try:
        _spent_until_past(subject)
    except found:
        return Outcome(found^)
    return Outcome()


# =============================================================================
# The suite.
# =============================================================================


def clause_names() -> List[String]:
    """The clauses, by name, in the order `run_all` runs them."""
    var out = List[String]()
    out.append("all_or_nothing")
    out.append("load_gives_back")
    out.append("failed_keeps")
    out.append("numbering_continues")
    out.append("audit_pages")
    out.append("spent_until_past")
    return out^


@fieldwise_init
struct Failure(Copyable, Equatable, Movable, Writable):
    """A clause that failed, with what it found."""

    var clause: String
    var found: String

    def __eq__(self, other: Self) -> Bool:
        return self.clause == other.clause and self.found == other.found

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.clause, ": ", self.found)


def run_clause[F: SubjectFactory](factory: F, name: String) -> Outcome:
    """The clause `name` on a subject of its own, which `factory` makes with the clause's name."""
    var subject: F.Made
    try:
        subject = factory.make(name)
    except found:
        return Outcome(found^)
    if name == "all_or_nothing":
        return all_or_nothing(subject)
    if name == "load_gives_back":
        return load_gives_back(subject)
    if name == "failed_keeps":
        return failed_keeps(subject)
    if name == "numbering_continues":
        return numbering_continues(subject)
    if name == "audit_pages":
        return audit_pages(subject)
    if name == "spent_until_past":
        return spent_until_past(subject)
    return Outcome(Found(String("there is no clause ") + name))


def run_all[F: SubjectFactory](factory: F) -> List[Failure]:
    """Runs every clause on a subject of its own: the clauses that failed, each with what it found (`run`)."""
    var failed = List[Failure]()
    var names = clause_names()
    for name in names:
        var outcome = run_clause(factory, name)
        if outcome:
            failed.append(Failure(name.copy(), outcome.value().text.copy()))
    return failed^
