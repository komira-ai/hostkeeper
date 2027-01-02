# =============================================================================
# ssh_book_conformance.mojo -- the one suite both books pass.
# =============================================================================
#
# The port of the rules of crates/hostkeeper-coordinator/src/ssh_book_tests.rs, written once over `BookWorld` (what the book's tests need
# beside the book: certificates to open tunnels with, the audit to read, ways to age rows and to make the audit refuse a write). The test
# file of the memory book and the one of the Postgres book run every case. The suite is for the tests only.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_coordinator_ssh.ssh_book import (
    ADDRESS_CHANGED,
    HOSTKEY_CHANGED,
    HOSTKEY_PINNED,
    TUNNEL_CLOSE,
    TUNNEL_OPEN,
    BookError,
    Cause,
    Closing,
    HostKeys,
    OpenRefused,
    Opened,
    Opening,
    PinRefused,
    Polled,
)
from hostkeeper_coordinator_ssh.ssh_book_any import AnyBook

comptime HOST: StaticString = "node-07"
comptime ADDRESS: StaticString = "192.0.2.7"


trait BookWorld:
    """What the suite needs beside the book."""

    def book(self) -> AnyBook:
        ...

    def issue(self, operator: String, host: String, ttl_secs: UInt64) raises -> UInt64:
        """A certificate for `operator` and `host` good for `ttl_secs`: its serial."""
        ...

    def revoke(self, serial: UInt64) raises:
        ...

    def lines(self) raises -> List[String]:
        """Every line of the audit, in order, as `by|action|subject|detail`."""
        ...

    def tunnel_ids(self) raises -> List[UInt64]:
        ...

    def seen(self, host: String) raises -> Optional[UInt64]:
        """When the host was last heard from."""
        ...

    def shift_host(self, host: String, secs: UInt64, back: Bool) raises:
        """Moves the host's last heartbeat `secs` back, or forward when `back` is false."""
        ...

    def age_tunnel(self, id: UInt64, secs: UInt64) raises:
        """Moves the time the tunnel was opened and last refreshed `secs` back."""
        ...

    def break_audit(self) raises:
        """From now on the audit takes no line."""
        ...

    def fix_audit(self) raises:
        ...


def _keys(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(String(name))
    return out^


def _ids(*ids: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for id in ids:
        out.append(id)
    return out^


def book_lines[W: BookWorld](world: W) raises -> List[String]:
    """The lines the book wrote: the audit without the ledger's own."""
    var out = List[String]()
    var all = world.lines()
    for i in range(len(all)):
        var action = String(all[i].split("|")[1])
        if action != "ssh_cert_signed" and action != "ssh_revoke" and action != "ssh_denied":
            out.append(all[i].copy())
    return out^


def _entry(by: String, action: String, subject: String, detail: String) -> String:
    return by + "|" + action + "|" + subject + "|" + detail


def _opening(operator: String, host: String, serial: UInt64, per_operator: UInt64) -> Opening:
    return Opening(operator.copy(), host.copy(), serial, "inst-a", 120, per_operator)


def _closing(id: UInt64, cause: Cause) -> Closing:
    return Closing(id, cause, 100, 2000)


def _hear[W: BookWorld](world: W, host: String, address: String, reported: List[String]) raises:
    world.book().heard(host, address, reported)


struct Tried(Movable):
    """What an open came to: the tunnel, or the kind of the refusal."""

    var opened: Optional[Opened]
    var refused: Int

    def __init__(out self, var opened: Optional[Opened], refused: Int):
        self.opened = opened^
        self.refused = refused


def _try_open[W: BookWorld](world: W, opening: Opening) raises -> Tried:
    try:
        return Tried(Optional[Opened](world.book().open(opening)), -1)
    except refused:
        return Tried(Optional[Opened](), Int(refused.kind))


def _open_under[W: BookWorld](world: W, operator: String, host: String, per_operator: UInt64) raises -> Tried:
    var serial = world.issue(operator, host, 3600)
    return _try_open(world, _opening(operator, host, serial, per_operator))


def _open_ok[W: BookWorld](world: W, operator: String, host: String) raises -> Opened:
    var tried = _open_under(world, operator, host, 4)
    assert_equal(tried.refused, -1)
    return tried.opened.take()


def _pin_refusal[W: BookWorld](world: W, by: String, host: String, fingerprints: List[String]) raises -> Int:
    """The kind of the refusal of a pin, or -1 when it was taken."""
    try:
        world.book().pin(by, host, fingerprints)
    except refused:
        return Int(refused.kind)
    return -1


def _poll[W: BookWorld](world: W, instance: String, ids: List[UInt64]) raises -> Polled:
    return world.book().poll(instance, ids, 120)


def _same(got: Polled, revoked: List[UInt64], gone: List[UInt64], reaped: UInt64) -> Bool:
    return got == Polled(revoked.copy(), gone.copy(), reaped)


def _seconds_of(detail: String) raises -> UInt64:
    """The `seconds_open` a close line's detail ends with."""
    var at = detail.find(',"seconds_open":')
    assert_true(Bool(at))
    var tail = String(detail[byte = at.value() + 16 :])
    return UInt64(Int(tail.replace("}", "")))


def _head_of(detail: String) raises -> String:
    """The detail of a close line before its `seconds_open`."""
    var at = detail.find(',"seconds_open":')
    assert_true(Bool(at))
    return String(detail[byte=0 : at.value()])


def _line_fields(line: String) -> List[String]:
    """The four parts of `by|action|subject|detail` (the detail may hold bars, so it is the rest)."""
    var parts = line.split("|", 3)
    var out = List[String]()
    for part in parts:
        out.append(String(part))
    return out^


def case_an_open_records_the_tunnel_and_its_line[W: BookWorld](world: W) raises:
    """Proves: an open of a good certificate for a host heard from records one tunnel, gives its id and the address the host was heard
    from, and writes the `ssh_tunnel_open` line by the operator for the host, its detail the tunnel, serial, address and instance, exactly."""
    _hear(world, HOST, ADDRESS, List[String]())
    var serial = world.issue("alice", HOST, 3600)
    var opened = world.book().open(_opening("alice", HOST, serial, 4))
    assert_equal(opened.address, ADDRESS)
    var ids = world.tunnel_ids()
    assert_equal(len(ids), 1)
    assert_equal(ids[0], opened.id)
    var lines = book_lines(world)
    assert_equal(len(lines), 1)
    assert_equal(
        lines[0],
        _entry(
            "alice",
            TUNNEL_OPEN,
            HOST,
            '{"tunnel":' + String(opened.id) + ',"serial":' + String(serial) + ',"address":"192.0.2.7","instance":"inst-a"}',
        ),
    )


def case_an_open_is_refused_for_the_first_defect_in_the_documented_order[W: BookWorld](world: W) raises:
    """Proves: an open is refused for the first defect in this order: a certificate that is none, another operator's, for another host,
    expired or revoked (`BAD_SERIAL`, even when the host was never heard from or is stale); a host never heard from (`NO_ADDRESS`); a
    heartbeat older than `live_secs` (`HOST_NOT_LIVE`); and each refusal records nothing and writes no line."""
    assert_equal(_try_open(world, _opening("alice", HOST, 999, 4)).refused, Int(OpenRefused.BAD_SERIAL))
    var own = world.issue("alice", HOST, 3600)
    assert_equal(_try_open(world, _opening("alice", HOST, own, 4)).refused, Int(OpenRefused.NO_ADDRESS))
    _hear(world, HOST, ADDRESS, List[String]())
    var bobs = world.issue("bob", HOST, 3600)
    var other_host = world.issue("alice", "node-08", 3600)
    var expired = world.issue("alice", HOST, 0)
    var revoked = world.issue("alice", HOST, 3600)
    world.revoke(revoked)
    for bad in [bobs, other_host, expired, revoked]:
        assert_equal(_try_open(world, _opening("alice", HOST, bad, 4)).refused, Int(OpenRefused.BAD_SERIAL))
    world.shift_host(HOST, 500, True)
    assert_equal(_try_open(world, _opening("alice", HOST, bobs, 4)).refused, Int(OpenRefused.BAD_SERIAL))
    assert_equal(_try_open(world, _opening("alice", HOST, own, 4)).refused, Int(OpenRefused.HOST_NOT_LIVE))
    _hear(world, HOST, ADDRESS, List[String]())
    assert_equal(len(world.tunnel_ids()), 0)
    assert_equal(len(book_lines(world)), 0)
    assert_equal(_try_open(world, _opening("alice", HOST, own, 4)).refused, -1)


def case_the_limits_are_one_tunnel_per_operator_per_host_and_a_count_per_operator[W: BookWorld](world: W) raises:
    """Proves: one operator holds one tunnel to a host (a second open is `TOO_MANY`) and at most `per_operator` in all; another operator
    is held by neither; a stale host is `HOST_NOT_LIVE` before the limit is looked at; and a closed tunnel frees its place."""
    for host in ["node-07", "node-08", "node-09"]:
        _hear(world, String(host), ADDRESS, List[String]())
    var first = _open_under(world, "alice", HOST, 2)
    assert_equal(first.refused, -1)
    assert_equal(_open_under(world, "alice", HOST, 2).refused, Int(OpenRefused.TOO_MANY))
    assert_equal(_open_under(world, "alice", "node-08", 2).refused, -1)
    assert_equal(_open_under(world, "alice", "node-09", 2).refused, Int(OpenRefused.TOO_MANY))
    assert_equal(_open_under(world, "bob", HOST, 2).refused, -1)
    assert_equal(len(world.tunnel_ids()), 3)
    assert_equal(len(book_lines(world)), 3)
    world.shift_host("node-09", 500, True)
    assert_equal(_open_under(world, "alice", "node-09", 2).refused, Int(OpenRefused.HOST_NOT_LIVE))
    _hear(world, "node-09", ADDRESS, List[String]())
    world.book().close(_closing(first.opened.value().id, Cause.EOF))
    assert_equal(_open_under(world, "alice", "node-09", 2).refused, -1)
    assert_equal(_open_under(world, "alice", HOST, 3).refused, -1)


def case_a_close_removes_the_tunnel_and_writes_its_line_once[W: BookWorld](world: W) raises:
    """Proves: closing a tunnel removes it and writes the `ssh_tunnel_close` line by its operator for its host with the cause, the bytes
    each way and the seconds it was open (at least those it was aged by), exactly; closing it again is no error and writes nothing."""
    _hear(world, HOST, ADDRESS, List[String]())
    var opened = _open_ok(world, "alice", HOST)
    world.age_tunnel(opened.id, 30)
    world.book().close(_closing(opened.id, Cause.EOF))
    assert_equal(len(world.tunnel_ids()), 0)
    var lines = book_lines(world)
    assert_equal(len(lines), 2)
    var parts = _line_fields(lines[1])
    assert_equal(parts[0], "alice")
    assert_equal(parts[1], TUNNEL_CLOSE)
    assert_equal(parts[2], HOST)
    assert_equal(_head_of(parts[3]), '{"tunnel":' + String(opened.id) + ',"cause":"eof","bytes_up":100,"bytes_down":2000')
    assert_true(_seconds_of(parts[3]) >= 30)
    world.book().close(_closing(opened.id, Cause.ERROR))
    var again = book_lines(world)
    assert_equal(len(again), 2)
    assert_equal(again[1], lines[1])


def case_a_poll_reports_the_revoked_and_the_gone_and_refreshes_its_own[W: BookWorld](world: W) raises:
    """Proves: a poll of an instance with its tunnels' ids says which were revoked and which the book does not hold, counts none reaped
    while no other instance's tunnel is stale, refreshes its own tunnels so another instance's poll does not reap them, and reports nothing
    of another instance's tunnel as revoked."""
    _hear(world, HOST, ADDRESS, List[String]())
    var alice_serial = world.issue("alice", HOST, 3600)
    var first = world.book().open(_opening("alice", HOST, alice_serial, 4))
    var second = _open_ok(world, "bob", HOST)
    world.revoke(alice_serial)
    var count = len(book_lines(world))
    assert_true(_same(_poll(world, "inst-a", _ids(first.id, second.id, 9999)), _ids(first.id), _ids(9999), 0))
    assert_true(_same(_poll(world, "inst-b", _ids(first.id)), _ids(), _ids(), 0))
    assert_equal(len(book_lines(world)), count)
    world.age_tunnel(first.id, 400)
    assert_true(_same(_poll(world, "inst-a", _ids(first.id)), _ids(first.id), _ids(), 0))
    assert_true(_same(_poll(world, "inst-b", _ids()), _ids(), _ids(), 0))
    var held = world.tunnel_ids()
    assert_equal(len(held), 2)
    assert_equal(held[0], first.id)
    assert_equal(held[1], second.id)


def case_a_poll_reaps_the_stale_tunnels_of_other_instances[W: BookWorld](world: W) raises:
    """Proves: a poll closes, as `instance_lost`, each tunnel of another instance not refreshed for `stale_secs`, with one line each by the
    tunnel's operator, its detail without byte counts, in the order of the ids; counts them; and the instance that held them then finds them gone."""
    for host in ["node-07", "node-08"]:
        _hear(world, String(host), ADDRESS, List[String]())
    var alice = _open_ok(world, "alice", HOST)
    var bob = _open_ok(world, "bob", HOST)
    var carol = _open_ok(world, "carol", "node-08")
    world.age_tunnel(alice.id, 400)
    world.age_tunnel(carol.id, 400)
    assert_true(_same(_poll(world, "inst-b", _ids()), _ids(), _ids(), 2))
    var held = world.tunnel_ids()
    assert_equal(len(held), 1)
    assert_equal(held[0], bob.id)
    var lines = book_lines(world)
    assert_equal(len(lines), 5)
    var who = _keys("alice", "carol")
    var hosts = _keys("node-07", "node-08")
    var ids = _ids(alice.id, carol.id)
    for i in range(2):
        var parts = _line_fields(lines[3 + i])
        assert_equal(parts[0], who[i])
        assert_equal(parts[1], TUNNEL_CLOSE)
        assert_equal(parts[2], hosts[i])
        assert_equal(_head_of(parts[3]), '{"tunnel":' + String(ids[i]) + ',"cause":"instance_lost"')
        assert_true(_seconds_of(parts[3]) >= 400)
    assert_true(_same(_poll(world, "inst-a", _ids(alice.id, bob.id, carol.id)), _ids(), _ids(alice.id, carol.id), 0))


def case_a_poll_reaps_its_own_stale_row_that_it_does_not_hold_and_keeps_the_ones_it_does[W: BookWorld](world: W) raises:
    """Proves: a stale row of the polling instance that it no longer holds is reaped as `instance_lost`, the one it holds is kept and
    refreshed."""
    for host in ["node-07", "node-08"]:
        _hear(world, String(host), ADDRESS, List[String]())
    var held = _open_ok(world, "alice", HOST)
    var forgotten = _open_ok(world, "bob", "node-08")
    world.age_tunnel(held.id, 400)
    world.age_tunnel(forgotten.id, 400)
    assert_true(_same(_poll(world, "inst-a", _ids(held.id)), _ids(), _ids(), 1))
    var ids = world.tunnel_ids()
    assert_equal(len(ids), 1)
    assert_equal(ids[0], held.id)
    var lines = book_lines(world)
    var parts = _line_fields(lines[len(lines) - 1])
    assert_equal(parts[0], "bob")
    assert_equal(parts[1], TUNNEL_CLOSE)
    assert_equal(parts[2], "node-08")
    assert_equal(_head_of(parts[3]), '{"tunnel":' + String(forgotten.id) + ',"cause":"instance_lost"')
    assert_true(_seconds_of(parts[3]) >= 400)
    assert_true(_same(_poll(world, "inst-a", _ids(held.id)), _ids(), _ids(), 0))
    assert_equal(len(world.tunnel_ids()), 1)


def case_a_heartbeat_from_another_address_writes_one_line[W: BookWorld](world: W) raises:
    """Proves: a heartbeat from the same address writes nothing, from another writes one `ssh_address_changed` line by `coordinator`, and
    the next open gives the new address."""
    _hear(world, HOST, "192.0.2.7", List[String]())
    _hear(world, HOST, "192.0.2.7", List[String]())
    assert_equal(len(book_lines(world)), 0)
    _hear(world, HOST, "192.0.2.9", List[String]())
    _hear(world, HOST, "192.0.2.9", List[String]())
    var lines = book_lines(world)
    assert_equal(len(lines), 1)
    assert_equal(lines[0], _entry("coordinator", ADDRESS_CHANGED, HOST, '{"before":"192.0.2.7","after":"192.0.2.9"}'))
    assert_equal(_open_ok(world, "alice", HOST).address, "192.0.2.9")


def case_a_changed_host_key_writes_one_line_per_change_and_only_with_a_pin[W: BookWorld](world: W) raises:
    """Proves: with no pin no line is written for a changed set; with one, a set that is not the pin writes one `ssh_hostkey_changed` line
    (not again for the same set, or the same set in another order), a return to the pin writes none, a new change writes one, and the state is `changed`."""
    _hear(world, HOST, ADDRESS, _keys("a"))
    _hear(world, HOST, ADDRESS, _keys("b"))
    assert_equal(len(book_lines(world)), 0)
    assert_equal(_pin_refusal(world, "carol", HOST, _keys("b")), -1)
    var pinned = len(book_lines(world))
    _hear(world, HOST, ADDRESS, _keys("b"))
    _hear(world, HOST, ADDRESS, _keys("c"))
    _hear(world, HOST, ADDRESS, _keys("c"))
    var lines = book_lines(world)
    assert_equal(len(lines), pinned + 1)
    assert_equal(lines[pinned], _entry("coordinator", HOSTKEY_CHANGED, HOST, '{"pinned":["b"],"reported":["c"]}'))
    _hear(world, HOST, ADDRESS, _keys("c", "d"))
    _hear(world, HOST, ADDRESS, _keys("d", "c"))
    assert_equal(len(book_lines(world)), pinned + 2)
    _hear(world, HOST, ADDRESS, _keys("b"))
    assert_equal(len(book_lines(world)), pinned + 2)
    _hear(world, HOST, ADDRESS, _keys("c"))
    assert_equal(len(book_lines(world)), pinned + 3)
    assert_equal(world.book().host_keys(HOST).state(), "changed")


def case_an_empty_report_keeps_the_reported_set_and_two_changes_write_two_lines[W: BookWorld](world: W) raises:
    """Proves: a heartbeat that reports no keys keeps the reported set and writes nothing; a heartbeat that changes the address and the
    keys writes the address line and then the key line."""
    _hear(world, HOST, ADDRESS, List[String]())
    assert_true(world.book().host_keys(HOST) == HostKeys())
    _hear(world, HOST, ADDRESS, _keys("a"))
    assert_equal(_pin_refusal(world, "carol", HOST, _keys("a")), -1)
    var before = len(book_lines(world))
    _hear(world, HOST, ADDRESS, List[String]())
    var kept = world.book().host_keys(HOST)
    assert_equal(len(kept.reported), 1)
    assert_equal(kept.reported[0], "a")
    assert_equal(kept.state(), "pinned")
    assert_equal(len(book_lines(world)), before)
    _hear(world, HOST, "192.0.2.9", _keys("b"))
    var lines = book_lines(world)
    assert_equal(len(lines), before + 2)
    assert_equal(String(_line_fields(lines[before])[1]), ADDRESS_CHANGED)
    assert_equal(String(_line_fields(lines[before + 1])[1]), HOSTKEY_CHANGED)


def case_a_pin_is_taken_only_for_the_reported_set_and_replaces_an_earlier_one[W: BookWorld](world: W) raises:
    """Proves: a pin of keys the host did not report as that set (none reported, a part, a superset, the empty set) is `NOT_REPORTED` and
    writes nothing; the reported set in any order is taken, writes one `ssh_hostkey_pinned` line, keeps the order of the pin; a later pin replaces it."""
    var not_reported = Int(PinRefused.NOT_REPORTED)
    assert_equal(_pin_refusal(world, "carol", HOST, _keys("a")), not_reported)
    _hear(world, HOST, ADDRESS, List[String]())
    assert_equal(_pin_refusal(world, "carol", HOST, _keys("a")), not_reported)
    _hear(world, HOST, ADDRESS, _keys("a", "b"))
    assert_equal(_pin_refusal(world, "carol", HOST, _keys("a")), not_reported)
    assert_equal(_pin_refusal(world, "carol", HOST, _keys("a", "b", "c")), not_reported)
    assert_equal(_pin_refusal(world, "carol", HOST, List[String]()), not_reported)
    assert_false(Bool(world.book().host_keys(HOST).pinned))
    assert_equal(len(book_lines(world)), 0)
    assert_equal(_pin_refusal(world, "carol", HOST, _keys("b", "a")), -1)
    var pinned = world.book().host_keys(HOST)
    assert_equal(pinned.pinned.value()[0], "b")
    assert_equal(pinned.pinned.value()[1], "a")
    assert_equal(pinned.reported[0], "a")
    assert_equal(pinned.reported[1], "b")
    assert_equal(pinned.state(), "pinned")
    var lines = book_lines(world)
    assert_equal(len(lines), 1)
    assert_equal(lines[0], _entry("carol", HOSTKEY_PINNED, HOST, '{"pinned":["b","a"],"reported":["a","b"]}'))
    _hear(world, HOST, ADDRESS, _keys("c"))
    assert_equal(world.book().host_keys(HOST).state(), "changed")
    assert_equal(_pin_refusal(world, "dave", HOST, _keys("c")), -1)
    var replaced = world.book().host_keys(HOST)
    assert_equal(len(replaced.pinned.value()), 1)
    assert_equal(replaced.pinned.value()[0], "c")
    assert_equal(replaced.state(), "pinned")


def case_a_refused_audit_write_changes_nothing[W: BookWorld](world: W) raises:
    """Proves: while the audit takes no line, an open is `UNWRITTEN` and records no tunnel, a pin is `UNWRITTEN` and changes nothing, a
    heartbeat that would write a line is an error and leaves no trace, a heartbeat with no line to write goes through, a close and a poll
    that must write are errors that leave the tunnel, and a poll with nothing to close needs no line; when the audit is mended the same calls work."""
    _hear(world, HOST, ADDRESS, _keys("a"))
    var serial = world.issue("alice", HOST, 3600)
    world.break_audit()
    assert_equal(_try_open(world, _opening("alice", HOST, serial, 4)).refused, Int(OpenRefused.UNWRITTEN))
    assert_equal(len(world.tunnel_ids()), 0)
    assert_equal(_pin_refusal(world, "carol", HOST, _keys("a")), Int(PinRefused.UNWRITTEN))
    assert_false(Bool(world.book().host_keys(HOST).pinned))
    var failed = False
    try:
        world.book().heard(HOST, "192.0.2.9", _keys("a"))
    except BookError:
        failed = True
    assert_true(failed)
    world.book().heard(HOST, ADDRESS, _keys("a"))
    world.fix_audit()
    assert_equal(len(book_lines(world)), 0)
    var opened = world.book().open(_opening("alice", HOST, serial, 4))
    assert_equal(opened.address, ADDRESS)
    world.break_audit()
    assert_true(_same(_poll(world, "inst-a", _ids(opened.id)), _ids(), _ids(), 0))
    world.age_tunnel(opened.id, 400)
    var close_failed = False
    try:
        world.book().close(_closing(opened.id, Cause.EOF))
    except BookError:
        close_failed = True
    assert_true(close_failed)
    var poll_failed = False
    try:
        _ = world.book().poll("inst-b", _ids(), 120)
    except BookError:
        poll_failed = True
    assert_true(poll_failed)
    var ids = world.tunnel_ids()
    assert_equal(len(ids), 1)
    assert_equal(ids[0], opened.id)
    world.fix_audit()
    assert_true(_same(_poll(world, "inst-b", _ids()), _ids(), _ids(), 1))
    assert_equal(len(world.tunnel_ids()), 0)


def case_an_unknown_host_has_no_keys[W: BookWorld](world: W) raises:
    """Proves: a host never heard from has no pin and no reported keys, and was never seen."""
    assert_true(world.book().host_keys("nobody") == HostKeys())
    assert_false(Bool(world.seen("nobody")))


def case_the_last_heartbeat_time_never_goes_back[W: BookWorld](world: W) raises:
    """Proves: a heartbeat does not move the host's last time back when it is ahead of the clock, and moves it forward when it is behind."""
    _hear(world, HOST, ADDRESS, List[String]())
    world.shift_host(HOST, 1000, False)
    var ahead = world.seen(HOST).value()
    _hear(world, HOST, ADDRESS, List[String]())
    assert_equal(world.seen(HOST).value(), ahead)
    world.shift_host(HOST, 5000, True)
    var behind = world.seen(HOST).value()
    _hear(world, HOST, ADDRESS, List[String]())
    assert_true(world.seen(HOST).value() > behind)
