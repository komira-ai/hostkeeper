# =============================================================================
# conformance.mojo -- the contract of `Records`, as a suite every implementation's tests run.
# =============================================================================
#
# The port of crates/hostkeeper-enrollment/src/enroll/records/conformance.rs: `run_all` holds a subject to each clause and
# answers the first it breaks, with why; `run_clause` runs one. An implementation conforms when none fails.
#
# The suite writes records of every kind directly, not through the store: the store's own rules are the store's tests'. It asks no
# more of a failed commit than that one which fails before it writes anything leaves the records as they were, which both a
# commit that writes all or nothing and a database transaction keep.
#
# The clauses, in order:
# - `Empty`: empty records load nothing and list nothing.
# - `RoundTrip`: a record of every kind, committed together, loads back field for field after the records are opened again.
# - `Overwrite`: a commit of a record whose key is kept already replaces it.
# - `RequestsInOrder`: `requests` lists every request, in the order of the ids, whatever its state, one this release does not
#   know included.
# - `HostIdsSorted`: `host_ids` lists every host, sorted, and no record of another kind.
# - `Serial`: serials start at `FIRST_SERIAL`, go up by one, survive a reopen, and a reserving take writes the request with the
#   serial taken and nothing else changed.
# - `HostMarks`: the first heartbeat, the first serving heartbeat, what the host runs and the duplicate mark change that field of
#   the host only.
# - `FailedCommit`: a commit that fails before it writes leaves the records as they were.
# - `Unkeyed`: a commit holding a record whose key does not parse is refused and writes nothing; a serial reserved in such a request
#   is refused and not taken.
# - `Lock`: the lock can be taken, and taken again once released.
# - `Checked`: a write lands only when every record its decision saw is as seen (`Seen`): a commit of a record of each kind seen
#   absent, or seen as it is, lands; one whose record was written where it was seen absent or changed since it was seen, a serial
#   taken and a host marked over a record changed since, are refused `StoreError.RACED` and write nothing, and the refused serial
#   is not taken.
#
# HOW TO RUN IT OVER RECORDS. Write a struct that implements `Subject`: its comptime `R` is the records' type, `open` makes the
# records (every call opens the same durable records again, as a restart does) and `fail_next_commit` makes the next commit of the
# records opened last fail before it writes anything. Write a struct that implements `SubjectFactory` whose `fresh()` makes a
# subject over records that hold nothing, then call `run_all(factory)`.
#
# Differences from the Rust:
# - `Subject` answers `Self.R` (the records' type) where Rust answers an `Arc<dyn Records>`; the suite is generic over it. A factory
#   makes a subject for each clause (`fresh`), where Rust takes a closure.
# - `run_all` answers the first clause that fails, `run_clause` one clause by its name (`Failure.clause` is the clause's name,
#   where Rust's is the `Clause` enum): the Rust `run` answers every failing clause; here each is run on its own with
#   `run_clause`, which is the same list.
# - The "a value of ..." texts of a failure name the record by its place, not the Rust `Debug` of the message.
# =============================================================================

from crypto import hex_lower

from hostkeeper_enrollment.names import HostId, KeyHash
from hostkeeper_enrollment.record_key import MacNonceHash, Record, RecordKey, Seen
from hostkeeper_enrollment.records import FIRST_SERIAL, Records
from hostkeeper_enrollment.store_errors import StoreError
from hostkeeper_enrollment_store.store import (
    Approval,
    Claims,
    Deny,
    DenyState,
    Host,
    Issued,
    MacNonce,
    Request,
    RequestState,
    Running,
    RunningService,
)


# =============================================================================
# The subject, its factory, and what a clause finds.
# =============================================================================


trait Subject(Movable, Deinitable):
    """Records under the suite: one set of durable records, empty when the subject is made."""

    comptime R: Records
    """The type of the records."""

    def open(self) raises StoreError -> Self.R:
        """The records, opened: every call opens the same durable records again, as a restart does."""
        ...

    def fail_next_commit(self) raises StoreError:
        """Makes the next commit of the records opened last fail before it writes anything."""
        ...


trait SubjectFactory:
    """What makes a subject of its own for each clause, so that no clause sees what another wrote."""

    comptime Made: Subject

    def fresh(self) raises StoreError -> Self.Made:
        """A subject over records that hold nothing."""
        ...


struct Failure(Copyable, Equatable, Movable, Writable):
    """A clause broken, and how."""

    var clause: String
    """The name of the clause."""
    var why: String
    """What the suite found."""

    def __init__(out self, var clause: String, var why: String):
        self.clause = clause^
        self.why = why^

    def __eq__(self, other: Self) -> Bool:
        return self.clause == other.clause and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.clause, ": ", self.why)


@fieldwise_init
struct _Why(Copyable, Movable, Writable):
    """What a clause found wrong, in words: the error a check raises."""

    var text: String

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def clause_names() -> List[String]:
    """The names of the eleven clauses, in the order they are run."""
    var out = List[String]()
    out.append("Empty")
    out.append("RoundTrip")
    out.append("Overwrite")
    out.append("RequestsInOrder")
    out.append("HostIdsSorted")
    out.append("Serial")
    out.append("HostMarks")
    out.append("FailedCommit")
    out.append("Unkeyed")
    out.append("Lock")
    out.append("Checked")
    return out^


# =============================================================================
# The suite's data.
# =============================================================================

comptime _SPKI_PREFIX = "3059301306072a8648ce3d020106082a8648ce3d030107034200"
"""The DER of a P-256 SubjectPublicKeyInfo before its point."""


def _points() -> List[String]:
    """Nine P-256 public keys (uncompressed points), so the suite's requests carry real keys whose SHA-256 is their id, as the
    store checks every request it reads."""
    var out = List[String]()
    out.append(
        "04234d2f154c381dcf7e5b013de103fb3d2a9dda67248a278cdfdb89ddd462c04e22c75de3660f763fa0436e300938649156c9fbe3d621efa362231424898413eb"
    )
    out.append(
        "04fa93f7b81ecee483785d6e6cc8307f081c347ba12da883d950c360f124cf62097deaae582443038cd64428f74b5faf696a2573d0e000b88703d4ca9dc60eee33"
    )
    out.append(
        "049822d192787a454ace630e22928c9904301a5103d36f579d01a84b8199bdd51a89fcf85b6e5267bc8a0a6af0c28bdc0a141f2e6e829421435bb7a941b783353c"
    )
    out.append(
        "04a8e8c8bf6398ab0b6af769b56c51dfc561559abb0f645a9887619dc9dab14d8578f26dedd8026763e3a45e303a763c02e1426fd3c4519d37202987c745cc44d5"
    )
    out.append(
        "049e44a43fdae505f33c159df5fd34c66e1819a6c6cfbde580543b06d5fd0c248e9abb8fd1f89bc3edb163660737b64f3c1091c49dd17c1259137f6e48b8ca3d97"
    )
    out.append(
        "04a3e46bbf65af534d4b680c782b41863eefb7d4e14786e131a8defcfdf1d4aeb62f202a642fe3cf85cc4c3939eef6f2e5632806594ed6e4d4dbe4b95167e8d91a"
    )
    out.append(
        "04e2a1a499c4e81c53e4d18038427e920d04721cbb484e92cc9536f170d975d49a5edc61fc5092991cded5c6aa2b0b848d09825cd83882d97b4aa97d2aa302baa6"
    )
    out.append(
        "04f64d3685d163cb89e2c1493fb6402434ea7656afa311cd9aa5d0391c9d0eb51bb723f480d3ea553b45030415e5ff986b21047d7fd466e936d934238e5bfe4e64"
    )
    out.append(
        "04ac78ceaea6f08d3dcb17c704307ebf21c532cc61fa12eb1eadd81e427c20e6e7dd62d7a7d670b5e6df2756fa1dcdca87389da50a383b52ca68f88167a044d76f"
    )
    return out^


def _nibble(c: UInt8) -> UInt8:
    if c >= 97:
        return c - 87
    return c - 48


def _unhex(text: String) -> List[UInt8]:
    """The bytes of lower-case hex `text` (the suite's own constants: well formed)."""
    var chars = text.as_bytes()
    var out = List[UInt8]()
    for i in range(len(chars) // 2):
        out.append(_nibble(chars[2 * i]) * 16 + _nibble(chars[2 * i + 1]))
    return out^


def _spki(n: Int) -> List[UInt8]:
    """The SubjectPublicKeyInfo of the suite's key `n`, 1 to 9."""
    var at = n
    if at < 1:
        at = 1
    if at > 9:
        at = 9
    return _unhex(String(_SPKI_PREFIX) + _points()[at - 1])


def _key(n: Int) -> KeyHash:
    return KeyHash.of_spki(Span(_spki(n)))


def _host_id(text: String) raises _Why -> HostId:
    try:
        return HostId.parse(text)
    except e:
        raise _Why(String("a host id of the suite: ") + String(e))


def _filled(byte: UInt8, count: Int) -> List[UInt8]:
    return List[UInt8](length=count, fill=byte)


def _strings(first: String, second: String = String()) -> List[String]:
    var out = List[String]()
    out.append(first.copy())
    if len(second.as_bytes()) > 0:
        out.append(second.copy())
    return out^


def _request(n: Int, state: Int) -> Request:
    """The request of the suite's key `n` in the stored state `state`, with every field set."""
    var id = _key(n)
    var addresses = List[String]()
    addresses.append("aa:bb:cc:dd:ee:01")
    addresses.append("192.0.2.1")
    var claims = Claims(
        machine_id=String("m-") + id.to_hex(),
        dmi_serial=String("dmi"),
        dmi_product_uuid=String("uuid"),
        addresses=addresses^,
        mac_serial=String("C02"),
        mac_platform_uuid=String("platform"),
        bmc_mac=String("aa:bb:cc:dd:ee:02"),
    )
    var approval = Approval(
        host_id=String("web-1"),
        role=String("web"),
        services=_strings("api", "db"),
        replace=True,
        approver=String("ops"),
        approved_unix=UInt64(1_800_000_100),
        reason=String("racked"),
        mac_nonce_sha256=_filled(7, 32),
        host_group=String("web"),
    )
    return Request(
        schema=UInt32(1),
        request_id=id.as_bytes(),
        csr_der=_unhex("300102"),
        claims=Optional[Claims](claims^),
        image=String("image-1"),
        posted_unix=UInt64(1_800_000_000),
        renewal_of=String("web-0"),
        state=RequestState(state),
        approved=Optional[Approval](approval^),
        spki_der=_spki(n),
        round=UInt32(2),
        serial=UInt64(0),
        mac_nonce_presented=True,
        expired_unix=UInt64(1_800_000_200),
        expired_after_secs=UInt64(86_400),
    )


def _host(name: String, key: KeyHash) -> Host:
    return Host(
        schema=UInt32(1),
        host_id=name.copy(),
        key_hash=key.as_bytes(),
        machine_id=String("m-") + name,
        role=String("web"),
        services=_strings("api"),
        duplicate=False,
        first_heartbeat_unix=Optional[UInt64](),
        first_serving_unix=Optional[UInt64](),
        running=Optional[Running](),
        host_group=String(),
        moving_from=Optional[String](),
        facts_generation=Optional[UInt64](),
    )


def _running(version: String, at_unix: UInt64) -> Running:
    """What a daemon said it runs, with one service of `version`."""
    var services = List[RunningService]()
    services.append(
        RunningService(
            service=String("api"), version=version.copy(), installer=String("deb"), updating=Optional[String]()
        )
    )
    return Running(
        agent_name=String("hostkeeper"),
        agent_version=String("0.2.0"),
        services=services^,
        at_unix=at_unix,
        bmc=None,
    )


def _deny(host: String, state: Int, cleared_by: List[UInt8]) -> Deny:
    return Deny(schema=UInt32(1), host_id=host.copy(), state=DenyState(state), cleared_by=cleared_by.copy())


def _host_record(host: Host) -> Record:
    return Record.of_host_message(host)


def _deny_record(deny: Deny) -> Record:
    return Record.of_deny_message(deny)


def _every_kind() -> List[Record]:
    """One record of every kind (no serial counter)."""
    var id = _key(1)
    var out = List[Record]()
    out.append(_deny_record(_deny("web-1", DenyState.DENY_STATE_CLEARED, id.as_bytes())))
    var host = _host("web-1", id)
    host.duplicate = True
    host.first_heartbeat_unix = Optional[UInt64](1_800_000_300)
    host.first_serving_unix = Optional[UInt64](1_800_000_360)
    host.running = Optional[Running](_running("1.0", 1_800_000_380))
    host.host_group = String("web")
    host.moving_from = Optional[String]("db")
    host.facts_generation = Optional[UInt64](4)
    out.append(_host_record(host))
    var request = _request(1, RequestState.REQUEST_STATE_ISSUED)
    request.serial = 9
    out.append(Record.of_request(request))
    out.append(
        Record.of_issued(
            Issued(
                schema=UInt32(1),
                request_id=id.as_bytes(),
                round=UInt32(2),
                serial=UInt64(9),
                certificate_der=_unhex("300405"),
                host_id=String("web-1"),
                not_after=UInt64(1_800_604_800),
            )
        )
    )
    out.append(
        Record.of_mac_nonce_message(
            MacNonce(
                schema=UInt32(1),
                nonce_sha256=_filled(7, 32),
                serial=String("C02"),
                issued_unix=UInt64(1_800_000_050),
                consumed_by=id.as_bytes(),
                request_id=id.as_bytes(),
            )
        )
    )
    return out^


def _describe(record: Record) -> String:
    """A record named by its kind and place, for a failure's text."""
    try:
        return String("the ") + record.key().place()
    except:
        return String("an unkeyed record")


# =============================================================================
# Reading and writing through a subject, every failure a `_Why`.
# =============================================================================


def _failed(what: String, e: StoreError) -> _Why:
    return _Why(what + ": " + String(e))


def _opened[S: Subject](subject: S) raises _Why -> S.R:
    try:
        return subject.open()
    except e:
        raise _failed("open", e)


def _key_of(bytes: List[UInt8]) raises _Why -> KeyHash:
    var id = KeyHash.from_bytes(Span(bytes))
    if not id:
        raise _Why(String("a key of the suite is not 32 bytes"))
    return id.take()


def _load_like[R: Records](records: R, record: Record) raises _Why -> Optional[Record]:
    """What `records` holds for the key of `record`, as a record of the same kind."""
    if record.kind == Record.REQUEST:
        var id = _key_of(record.request.value().request_id)
        try:
            var held = records.request(id)
            if held:
                return Optional[Record](Record.of_request(held.value()))
        except e:
            raise _failed("a load", e)
    elif record.kind == Record.ISSUED:
        var id = _key_of(record.issued.value().request_id)
        try:
            var held = records.issued(id)
            if held:
                return Optional[Record](Record.of_issued(held.value()))
        except e:
            raise _failed("a load", e)
    elif record.kind == Record.HOST:
        var id = _host_id(record.host.value().host_id)
        try:
            var held = records.host(id)
            if held:
                return Optional[Record](Record.of_host(id, held.value()))
        except e:
            raise _failed("a load", e)
    elif record.kind == Record.DENY:
        var id = _host_id(record.deny.value().host_id)
        try:
            var held = records.deny(id)
            if held:
                return Optional[Record](Record.of_deny(id, held.value()))
        except e:
            raise _failed("a load", e)
    else:
        var hash = MacNonceHash.from_bytes(Span(record.mac_nonce.value().nonce_sha256))
        if not hash:
            raise _Why(String("a nonce of the suite is not 32 bytes"))
        try:
            var held = records.mac_nonce(hash.value())
            if held:
                return Optional[Record](Record.of_mac_nonce(hash.value(), held.value()))
        except e:
            raise _failed("a load", e)
    return Optional[Record]()


def _holds_all[R: Records](records: R, wanted: List[Record]) raises _Why:
    """Every record of `wanted` loads back from `records` as it is."""
    for i in range(len(wanted)):
        var loaded = _load_like(records, wanted[i])
        if not loaded:
            raise _Why(String("committed ") + _describe(wanted[i]) + ", loaded nothing")
        if not wanted[i].same_as(loaded.value()):
            raise _Why(String("committed ") + _describe(wanted[i]) + ", loaded it changed")


def _holds_none[R: Records](records: R, absent: List[Record]) raises _Why:
    """No record of `absent` loads from `records`."""
    for i in range(len(absent)):
        var loaded = _load_like(records, absent[i])
        if loaded:
            raise _Why(String("never committed, yet loaded ") + _describe(absent[i]))


def _commit[R: Records](records: R, seen: List[Seen], writes: List[Record], what: String) raises _Why:
    try:
        records.commit(seen, writes)
    except e:
        raise _failed(what, e)


def _try_commit[R: Records](records: R, seen: List[Seen], writes: List[Record]) -> Optional[StoreError]:
    """The refusal of a commit, if it is refused."""
    try:
        records.commit(seen, writes)
    except e:
        return Optional[StoreError](e^)
    return Optional[StoreError]()


def _take[R: Records](records: R, seen: List[Seen], reserving: Optional[Request], what: String) raises _Why -> UInt64:
    try:
        return records.take_serial(seen, reserving)
    except e:
        raise _failed(what, e)


def _try_take[R: Records](records: R, seen: List[Seen], reserving: Optional[Request]) -> Optional[StoreError]:
    """The refusal of a serial taken, if it is refused."""
    try:
        _ = records.take_serial(seen, reserving)
    except e:
        return Optional[StoreError](e^)
    return Optional[StoreError]()


def _none() -> List[Seen]:
    return List[Seen]()


def _one(record: Record) -> List[Record]:
    var out = List[Record]()
    out.append(record.copy())
    return out^


def _seen_one(one: Seen) -> List[Seen]:
    var out = List[Seen]()
    out.append(one.copy())
    return out^


def _seen_of(record: Record, present: Bool) raises _Why -> Seen:
    """What a decision that read `record` (`present`) or found its key empty saw."""
    try:
        var key = record.key()
        if present:
            return Seen.of(key, record)
        return Seen.absent(key)
    except e:
        raise _failed("the key of a record of the suite", e)


def _changed(record: Record) -> Record:
    """`record` with one field changed, as another writer would write it."""
    if record.kind == Record.REQUEST:
        var m = record.request.value().copy()
        m.serial += 1
        return Record.of_request(m)
    if record.kind == Record.ISSUED:
        var m = record.issued.value().copy()
        m.serial += 1
        return Record.of_issued(m)
    if record.kind == Record.HOST:
        var m = record.host.value().copy()
        m.role = m.role + "-changed"
        return _host_record(m)
    if record.kind == Record.DENY:
        var m = record.deny.value().copy()
        m.state = DenyState(DenyState.DENY_STATE_RETIRED)
        return _deny_record(m)
    var m = record.mac_nonce.value().copy()
    m.issued_unix += 1
    return Record.of_mac_nonce_message(m)


def _raced(what: String, answer: Optional[StoreError]) raises _Why:
    """Raises unless `answer` is a refusal for a record changed since it was seen."""
    if answer and answer.value().raced():
        return
    var said = String("Ok")
    if answer:
        said = String(answer.value())
    raise _Why(what + " answered " + said)


# =============================================================================
# The clauses.
# =============================================================================


def _empty[S: Subject](subject: S) raises _Why:
    var records = _opened(subject)
    _holds_none(records, _every_kind())
    var all = List[Request]()
    var hosts = List[HostId]()
    try:
        all = records.requests()
    except e:
        raise _failed("a list", e)
    try:
        hosts = records.host_ids()
    except e:
        raise _failed("a list", e)
    if len(all) != 0:
        raise _Why(String("empty records list ") + String(len(all)) + " requests")
    if len(hosts) != 0:
        raise _Why(String("empty records list ") + String(len(hosts)) + " hosts")


def _round_trip[S: Subject](subject: S) raises _Why:
    var wanted = _every_kind()
    _commit(_opened(subject), _none(), wanted, "the commit")
    _holds_all(_opened(subject), wanted)


def _overwrite[S: Subject](subject: S) raises _Why:
    var records = _opened(subject)
    _commit(records, _none(), _every_kind(), "the commit")
    var second = List[Record]()
    second.append(Record.of_request(_request(1, RequestState.REQUEST_STATE_DENIED)))
    second.append(_host_record(_host("web-1", _key(2))))
    second.append(_deny_record(_deny("web-1", DenyState.DENY_STATE_RETIRED, List[UInt8]())))
    _commit(records, _none(), second, "the second commit")
    _holds_all(_opened(subject), second)


def _requests_in_order[S: Subject](subject: S) raises _Why:
    var records = _opened(subject)
    var numbers = List[Int]()
    var states = List[Int]()
    numbers.append(9)
    states.append(RequestState.REQUEST_STATE_APPROVED)
    numbers.append(3)
    states.append(RequestState.REQUEST_STATE_PENDING)
    numbers.append(7)
    states.append(RequestState.REQUEST_STATE_ISSUED)
    numbers.append(1)
    states.append(RequestState.REQUEST_STATE_DUPLICATE_CLAIM)
    numbers.append(5)
    states.append(RequestState.REQUEST_STATE_DENIED)
    numbers.append(4)
    states.append(9)
    var all = List[Request]()
    for i in range(len(numbers)):
        var request = _request(numbers[i], RequestState.REQUEST_STATE_PENDING)
        request.state = RequestState(states[i])
        all.append(request^)
    # One commit per request, in an order that is not the ids'.
    for i in range(len(all)):
        _commit(records, _none(), _one(Record.of_request(all[i])), "a commit")
    # Sorted by id (insertion sort: six requests).
    for i in range(1, len(all)):
        var j = i
        while j > 0 and KeyHash.from_bytes(Span(all[j].request_id)).value() < KeyHash.from_bytes(
            Span(all[j - 1].request_id)
        ).value():
            var held = all[j].copy()
            all[j] = all[j - 1].copy()
            all[j - 1] = held^
            j -= 1
    var listed = List[Request]()
    try:
        listed = records.requests()
    except e:
        raise _failed("a list", e)
    var same = len(listed) == len(all)
    if same:
        for i in range(len(all)):
            if not Record.of_request(listed[i]).same_as(Record.of_request(all[i])):
                same = False
    if not same:
        var told = String("listed ")
        for i in range(len(listed)):
            told += String(listed[i].state.value) + " "
        told += "of " + String(len(listed)) + ", not the " + String(len(all)) + " in the order of their ids"
        raise _Why(told)


def _host_ids_sorted[S: Subject](subject: S) raises _Why:
    var records = _opened(subject)
    # Records of other kinds are no hosts.
    var others = List[Record]()
    var every = _every_kind()
    for i in range(len(every)):
        if every[i].kind != Record.HOST:
            others.append(every[i].copy())
    _commit(records, _none(), others, "a commit")
    var names = List[String]()
    names.append("web-10")
    names.append("db-1")
    names.append("web-1-a")
    names.append("web-1")
    var wanted = List[HostId]()
    for i in range(len(names)):
        _commit(records, _none(), _one(_host_record(_host(names[i], _key(1)))), "a commit")
        wanted.append(_host_id(names[i]))
    for i in range(1, len(wanted)):
        var j = i
        while j > 0 and wanted[j] < wanted[j - 1]:
            var held = wanted[j].copy()
            wanted[j] = wanted[j - 1].copy()
            wanted[j - 1] = held^
            j -= 1
    var reopened = _opened(subject)
    var listed = List[HostId]()
    try:
        listed = reopened.host_ids()
    except e:
        raise _failed("a list", e)
    var same = len(listed) == len(wanted)
    if same:
        for i in range(len(wanted)):
            if listed[i] != wanted[i]:
                same = False
    if not same:
        var told = String("listed ")
        for i in range(len(listed)):
            told += String(listed[i]) + " "
        told += "of " + String(len(listed)) + ", not the sorted hosts"
        raise _Why(told)


def _serial[S: Subject](subject: S) raises _Why:
    var first = _take(_opened(subject), _none(), Optional[Request](), "a serial")
    var second = _take(_opened(subject), _none(), Optional[Request](), "a serial")
    var pending = _request(3, RequestState.REQUEST_STATE_APPROVED)
    var records = _opened(subject)
    _commit(records, _none(), _one(Record.of_request(pending)), "a commit")
    var third = _take(records, _none(), Optional[Request](pending.copy()), "a serial")
    var fourth = _take(_opened(subject), _none(), Optional[Request](), "a serial")
    if (
        first != FIRST_SERIAL
        or second != FIRST_SERIAL + 1
        or third != FIRST_SERIAL + 2
        or fourth != FIRST_SERIAL + 3
    ):
        raise _Why(
            String("took ")
            + String(first)
            + ", "
            + String(second)
            + ", "
            + String(third)
            + ", "
            + String(fourth)
            + ", not "
            + String(FIRST_SERIAL)
            + " up by one"
        )
    var reserved = pending.copy()
    reserved.serial = third
    _holds_all(_opened(subject), _one(Record.of_request(reserved)))


def _host_marks[S: Subject](subject: S) raises _Why:
    var records = _opened(subject)
    # In a group and moving, so that each mark below is seen to keep the group, the move and the facts' generation.
    var plain = _host("web-1", _key(1))
    plain.services = _strings("api", "db")
    plain.host_group = String("web")
    plain.moving_from = Optional[String]("db")
    plain.facts_generation = Optional[UInt64](2)
    _commit(records, _none(), _one(_host_record(plain)), "a commit")
    try:
        records.set_first_heartbeat(plain, 1_800_000_400)
    except e:
        raise _failed("the first heartbeat", e)
    var heard = plain.copy()
    heard.first_heartbeat_unix = Optional[UInt64](1_800_000_400)
    _holds_all(_opened(subject), _one(_host_record(heard)))
    var again = _opened(subject)
    try:
        again.set_first_serving(heard, 1_800_000_460)
    except e:
        raise _failed("the first serving heartbeat", e)
    var serving = heard.copy()
    serving.first_serving_unix = Optional[UInt64](1_800_000_460)
    _holds_all(_opened(subject), _one(_host_record(serving)))
    var third = _opened(subject)
    try:
        third.set_running(serving, _running("1.0", 1_800_000_480))
    except e:
        raise _failed("what the host runs", e)
    var runs = serving.copy()
    runs.running = Optional[Running](_running("1.0", 1_800_000_480))
    _holds_all(_opened(subject), _one(_host_record(runs)))
    var fourth = _opened(subject)
    try:
        fourth.set_running(runs, _running("1.1", 1_800_000_500))
    except e:
        raise _failed("what the host runs, again", e)
    var newer = runs.copy()
    newer.running = Optional[Running](_running("1.1", 1_800_000_500))
    _holds_all(_opened(subject), _one(_host_record(newer)))
    var fifth = _opened(subject)
    try:
        fifth.set_duplicate(newer)
    except e:
        raise _failed("the duplicate mark", e)
    var marked = newer.copy()
    marked.duplicate = True
    _holds_all(_opened(subject), _one(_host_record(marked)))


def _failed_commit[S: Subject](subject: S) raises _Why:
    var records = _opened(subject)
    var before = _one(_host_record(_host("web-1", _key(1))))
    _commit(records, _none(), before, "a commit")
    try:
        subject.fail_next_commit()
    except e:
        raise _failed("telling the commit to fail", e)
    var refused = List[Record]()
    refused.append(_host_record(_host("web-1", _key(2))))
    var request = Record.of_request(_request(2, RequestState.REQUEST_STATE_PENDING))
    refused.append(request.copy())
    if not _try_commit(records, _none(), refused):
        raise _Why(String("the commit told to fail succeeded"))
    var reopened = _opened(subject)
    _holds_all(reopened, before)
    _holds_none(reopened, _one(request))


def _unkeyed[S: Subject](subject: S) raises _Why:
    var records = _opened(subject)
    var good = _host_record(_host("web-1", _key(1)))
    var bad = List[Record]()
    var request = _request(1, RequestState.REQUEST_STATE_PENDING)
    request.request_id = _unhex("0102")
    bad.append(Record.of_request(request^))
    bad.append(
        Record.of_issued(
            Issued(
                schema=UInt32(0),
                request_id=_unhex("01"),
                round=UInt32(0),
                serial=UInt64(0),
                certificate_der=List[UInt8](),
                host_id=String(),
                not_after=UInt64(0),
            )
        )
    )
    bad.append(_host_record(_host("Not_A_Host", _key(1))))
    bad.append(_deny_record(Deny(schema=UInt32(0), host_id=String("../web-1"), state=DenyState(0), cleared_by=List[UInt8]())))
    bad.append(
        Record.of_mac_nonce_message(
            MacNonce(
                schema=UInt32(0),
                nonce_sha256=_filled(1, 31),
                serial=String(),
                issued_unix=UInt64(0),
                consumed_by=List[UInt8](),
                request_id=List[UInt8](),
            )
        )
    )
    for i in range(len(bad)):
        var writes = List[Record]()
        writes.append(good.copy())
        writes.append(bad[i].copy())
        var refused = _try_commit(records, _none(), writes)
        if not refused or refused.value().kind != StoreError.UNKEYED:
            var said = String("Ok")
            if refused:
                said = String(refused.value())
            raise _Why(String("a commit of record ") + String(i + 1) + " of the bad ones answered " + said)
    _holds_none(_opened(subject), _one(good))
    var unkeyed = _request(3, RequestState.REQUEST_STATE_APPROVED)
    unkeyed.request_id = _unhex("03")
    var refused = _try_take(records, _none(), Optional[Request](unkeyed^))
    if not refused or refused.value().kind != StoreError.UNKEYED:
        var said = String("Ok")
        if refused:
            said = String(refused.value())
        raise _Why(String("a serial reserved in an unkeyed request answered ") + said)
    var first = _take(records, _none(), Optional[Request](), "a serial")
    if first != FIRST_SERIAL:
        raise _Why(String("a refused reservation took a serial: the next is ") + String(first))


def _lock[S: Subject](subject: S) raises _Why:
    var records = _opened(subject)
    try:
        _ = records.lock()
    except e:
        raise _failed("the lock", e)
    try:
        _ = records.lock()
    except e:
        raise _failed("the lock again", e)


def _checked[S: Subject](subject: S) raises _Why:
    var records = _opened(subject)
    # Written beside each refused record: a refusal writes none of it.
    var bystander = Record.of_request(_request(5, RequestState.REQUEST_STATE_PENDING))
    var every = _every_kind()
    for i in range(len(every)):
        var record = every[i].copy()
        var after = _changed(record)
        var absent = _seen_of(record, False)
        var seen = _seen_of(record, True)
        _commit(records, _seen_one(absent), _one(record), "a commit of a record seen absent")
        var over_absent = List[Record]()
        over_absent.append(after.copy())
        over_absent.append(bystander.copy())
        _raced(
            String("a commit of ") + _describe(record) + " seen absent, written since",
            _try_commit(records, _seen_one(absent), over_absent),
        )
        _commit(records, _seen_one(seen), _one(after), "a commit of a record as seen")
        var over_changed = List[Record]()
        over_changed.append(record.copy())
        over_changed.append(bystander.copy())
        _raced(
            String("a commit over ") + _describe(record) + ", changed since",
            _try_commit(records, _seen_one(seen), over_changed),
        )
        _holds_all(_opened(subject), _one(after))
    var host = _host("db-1", _key(2))
    var newer = _changed(_host_record(host))
    var both = List[Record]()
    both.append(_host_record(host))
    both.append(newer.copy())
    _commit(records, _none(), both, "a commit")
    var stale = _seen_one(_seen_of(_host_record(host), True))
    var first = _take(records, _none(), Optional[Request](), "a serial")
    _raced(String("a serial taken over a host changed since"), _try_take(records, stale, Optional[Request]()))
    var reserving = _request(6, RequestState.REQUEST_STATE_APPROVED)
    _raced(
        String("a serial reserved over a host changed since"),
        _try_take(records, stale, Optional[Request](reserving.copy())),
    )
    var next = _take(records, _none(), Optional[Request](), "a serial")
    if next != first + 1:
        raise _Why(String("a refused serial was taken: ") + String(first) + " then " + String(next))
    var answer = Optional[StoreError]()
    try:
        records.set_first_heartbeat(host, 1_800_000_400)
    except e:
        answer = Optional[StoreError](e^)
    _raced(String("a first heartbeat of a host changed since"), answer)
    answer = Optional[StoreError]()
    try:
        records.set_first_serving(host, 1_800_000_460)
    except e:
        answer = Optional[StoreError](e^)
    _raced(String("a first serving heartbeat of a host changed since"), answer)
    answer = Optional[StoreError]()
    try:
        records.set_running(host, _running("1.0", 1_800_000_480))
    except e:
        answer = Optional[StoreError](e^)
    _raced(String("what a host changed since runs"), answer)
    answer = Optional[StoreError]()
    try:
        records.set_duplicate(host)
    except e:
        answer = Optional[StoreError](e^)
    _raced(String("the duplicate mark of a host changed since"), answer)
    var reopened = _opened(subject)
    _holds_all(reopened, _one(newer))
    var absent_after = List[Record]()
    absent_after.append(bystander.copy())
    absent_after.append(Record.of_request(reserving))
    _holds_none(reopened, absent_after)


# =============================================================================
# Running them.
# =============================================================================


def _run_on[S: Subject](name: String, subject: S) -> Optional[Failure]:
    """The clause `name` on `subject`: what it found wrong, or none."""
    try:
        if name == "Empty":
            _empty(subject)
        elif name == "RoundTrip":
            _round_trip(subject)
        elif name == "Overwrite":
            _overwrite(subject)
        elif name == "RequestsInOrder":
            _requests_in_order(subject)
        elif name == "HostIdsSorted":
            _host_ids_sorted(subject)
        elif name == "Serial":
            _serial(subject)
        elif name == "HostMarks":
            _host_marks(subject)
        elif name == "FailedCommit":
            _failed_commit(subject)
        elif name == "Unkeyed":
            _unkeyed(subject)
        elif name == "Lock":
            _lock(subject)
        elif name == "Checked":
            _checked(subject)
        else:
            return Optional[Failure](Failure(name.copy(), String("there is no clause of this name")))
    except why:
        return Optional[Failure](Failure(name.copy(), why.text.copy()))
    return Optional[Failure]()


def run_clause[F: SubjectFactory](name: String, factory: F) -> Optional[Failure]:
    """Runs the clause `name` on a subject of its own (`factory.fresh()`): what it found wrong, or none."""
    try:
        var subject = factory.fresh()
        return _run_on(name, subject)
    except e:
        return Optional[Failure](Failure(name.copy(), String("a subject could not be made: ") + String(e)))


def run_all[F: SubjectFactory](factory: F) -> Optional[Failure]:
    """Runs every clause, each on a subject of its own: the first that fails, with why, or none when the records conform."""
    var names = clause_names()
    for name in names:
        var found = run_clause(name, factory)
        if found:
            return found^
    return Optional[Failure]()
