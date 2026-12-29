# =============================================================================
# retries.mojo -- the failed reports set aside, the orders the coordinator named, and the runs of failures it retries.
# =============================================================================
#
# The port of the data of crates/hostkeeper-coordinator/src/fleet_retry.rs (`Aside`, `Retries`, `Outstanding`) and
# fleet_autoretry.rs (`Failing`, `Run`). A host keeps the report of its last failed update until it runs another, and the
# coordinator reads an acknowledged one back from the verdicts file, so the gate's `failed_here` holds the host back from
# the version it failed for as long as the report stands. A report set aside, by an operator with `Hosts.Retry` or by the
# coordinator itself for a failure the host can clear by itself, is taken out of each heartbeat of the host and service
# before any rule of the fleet reads it, so the host is ordered again, and its try still counts towards the next one,
# which is past it. A report stays set aside until the host reports another, or reports the same one again once it was
# seen updating, or, for a report that names no try, once a second order was given (a daemon that names no try in its
# verdicts could fail the new order with a report equal to the old one, before a heartbeat said it was updating). Like the
# orders, it is kept in memory only.
#
# What reads and changes the fleet's own records (`set_aside`, `retryable`, `retry_by_itself`) is in fleet_state.mojo,
# which holds a `Retries` beside the fleet; this module is what `Retries` keeps and the one step that needs no fleet,
# `observe`. Every key is `pair_key(host id, service)`.
#
# Differences from the Rust: the maps are `SMap`s keyed by `pair_key`, in the order Rust's `BTreeMap` of a `(HostId,
# String)` key has; the `at` of `Failing` is whole seconds.
# =============================================================================

from hostkeeper_wire import HostId, Heartbeat, UpdateResult, Version

from hostkeeper_decide.ordered import SMap, pair_first


struct Aside(Copyable, Movable):
    """A failed report set aside."""

    var report: UpdateResult
    """The report."""
    var started: Bool
    """Whether the same report heard again is the new order's verdict: the host was seen updating since, or, for a
    report that names no try, a second order was given since (the first went unanswered, so the host may have failed it
    before a heartbeat said it was updating)."""
    var first_try: Optional[UInt64]
    """The try of the first order given since the report was set aside."""

    def __init__(out self, var report: UpdateResult):
        self.report = report^
        self.started = False
        self.first_try = Optional[UInt64]()


struct NamedOrder(Copyable, Movable):
    """The target and the id of the update or install the coordinator ordered last."""

    var target: Version
    var order_id: String

    def __init__(out self, var target: Version, var order_id: String):
        self.target = target^
        self.order_id = order_id^


struct Failing(Copyable, Movable):
    """A run of failures of one version the host can clear by itself."""

    var target: Version
    """The version it failed."""
    var failures: UInt32
    """How many failures of it in a row."""
    var at: Int
    """When the last was heard."""
    var report: UpdateResult
    """The last."""
    var next_is_new: Bool
    """Whether the next failure heard is a new one: none is counted yet, or the coordinator set the last aside."""

    def __init__(out self, var target: Version, at: Int, var report: UpdateResult):
        self.target = target^
        self.failures = 0
        self.at = at
        self.report = report^
        self.next_is_new = True


struct Run(Copyable, Movable):
    """What the alert of a run of failures reads: the last failure and how many of the version in a row."""

    var report: UpdateResult
    var failures: UInt32

    def __init__(out self, var report: UpdateResult, failures: UInt32):
        self.report = report^
        self.failures = failures


struct Retryable(Copyable, Movable):
    """The failed report of a service a host last made, with whether it is set aside already."""

    var report: UpdateResult
    var already: Bool

    def __init__(out self, var report: UpdateResult, already: Bool):
        self.report = report^
        self.already = already


struct Outstanding(Copyable, Movable):
    """An order a host was given and has not answered: it has not said it is updating, reported a verdict of it or
    declined it, and the order is still outstanding."""

    var order_id: Optional[String]
    """The order's id: an uninstall's, or the update's or install's the coordinator named."""
    var order_try: UInt64
    """Its try."""
    var target: Version
    """The version ordered; for an uninstall, the version the host ran when it was ordered."""
    var uninstall: Bool
    """Whether it is an uninstall."""

    def __init__(out self, var order_id: Optional[String], order_try: UInt64, var target: Version, uninstall: Bool):
        self.order_id = order_id^
        self.order_try = order_try
        self.target = target^
        self.uninstall = uninstall


def _same_report(a: Optional[UpdateResult], b: UpdateResult) -> Bool:
    """Whether `a` is a report and equals `b`."""
    return Bool(a) and a.value() == b


struct Retries(Copyable, Movable):
    """The reports set aside, the ids of the orders the coordinator gave, and the runs of failures it retries."""

    var set_aside: SMap[Aside]
    """Per host and service, the failed report set aside."""
    var named: SMap[NamedOrder]
    """Per host and service, the target and the id of the update or install the coordinator ordered last."""
    var failing: SMap[Failing]
    """Per host and service, the run of failures the host can clear by itself that the coordinator retries."""

    def __init__(out self):
        self.set_aside = SMap[Aside]()
        self.named = SMap[NamedOrder]()
        self.failing = SMap[Failing]()

    def observe(mut self, key: String, mut beat: Heartbeat) -> Optional[UInt64]:
        """Takes the report set aside for `key` out of `beat`, if `beat` carries it, and returns its try, which the next
        order numbers past; ends the setting aside when `beat` carries another report, or carries it again once it is
        the new order's verdict (`Aside.started`)."""
        var at = self.set_aside.find(key)
        if at < 0:
            return Optional[UInt64]()
        var aside = self.set_aside.value_at(at)
        var updating = Bool(beat.updating)
        var same = _same_report(beat.last_update, aside.report)
        if same and (updating or not aside.started):
            aside.started = aside.started or updating
            self.set_aside.set_at(at, aside^)
            var taken = beat.last_update.take()
            return taken.order_try.copy()
        if Bool(beat.last_update):
            _ = self.set_aside.remove(key)
        else:
            aside.started = aside.started or updating
            self.set_aside.set_at(at, aside^)
        return Optional[UInt64]()

    def forget_host(mut self, id: HostId):
        """Forgets what is set aside, named and retried for the host `id`, which the fleet forgets."""
        _forget(self.set_aside, id)
        _forget(self.named, id)
        _forget(self.failing, id)


def _forget[V: Copyable & Deinitable](mut map: SMap[V], id: HostId):
    """Removes every entry of `map` whose key is of the host `id`."""
    var keys = map.keys()
    for i in range(len(keys)):
        if pair_first(keys[i]) == id.as_str():
            _ = map.remove(keys[i])
