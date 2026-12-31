# =============================================================================
# answer.mojo -- the coordinator's answer to a heartbeat, with what it supports.
# =============================================================================
#
# The port of `Answer`, `VerdictAck` and the halt generations of
# crates/hostkeeper-wire/src/wire_report.rs.
#
# An `Answer` is the reply, and, to an agent that announced `agent_features`, the
# features the coordinator supports. It is written flat: the reply's keys, then
# the order terms (`order_id`, `order_try`, `package_digest`) when there are any,
# then `features` when there is one, then `halts` and `acks` when there are any.
# The terms are all present, on an `update` reply, or all absent: they go only
# to an agent that announced `ORDER_FEATURE`, and the reader refuses any other
# mix. An agent that never announced features reads only a `Reply` or a
# `ServiceReply`, both of which refuse an unknown field, so `features` is none
# and `halts` and `acks` are empty for it, and the bytes are those of the reply
# alone. Equality with a reply (`same_as`, `same_as_reply`) compares the reply
# and ignores the rest.
# =============================================================================

from json import JsonValue, parse_json_value

from hostkeeper_wire._json_read import (
    WireError,
    deny_unknown,
    expect_object,
    invalid_type,
    member,
    present,
    read_string,
    read_u64,
    required,
    struct_object,
)
from hostkeeper_wire.reply import Reply, ServiceReply
from hostkeeper_wire.version import Version
from hostkeeper_wire.wire_report import (
    MAX_SERVICES,
    OrderId,
    PackageDigest,
    check_features,
    is_service_name,
    put_element,
    put_member,
    read_string_list,
)

comptime MAX_ACKS: Int = MAX_SERVICES + 1
"""The most acks of an answer: one verdict of each service a heartbeat lists, at most `MAX_SERVICES`, and the legacy
service's."""


@fieldwise_init
struct VerdictAck(Copyable, Equatable, Movable):
    """A verdict the coordinator acknowledges: the service it is about, and the order id and try it ends. The service
    is named because an order id is the coordinator's per service: two services may each have a `force-1`. Ordered by
    service, then order id, then try."""

    var service: String
    """The service the verdict is about."""
    var order_id: OrderId
    """The order the verdict ends."""
    var order_try: UInt64
    """The try of the order, from 1."""

    @staticmethod
    def from_json(raw: JsonValue, strict: Bool = True) raises WireError -> Self:
        """Reads `raw`, an object or its array form: `service`, `order_id` and `order_try`, all required, and no other member."""
        var value = struct_object(raw, "struct VerdictAck", "service order_id order_try", strict)
        var allowed = List[String]()
        allowed.append("service")
        allowed.append("order_id")
        allowed.append("order_try")
        deny_unknown(value, allowed)
        var service = read_string(required(value, "service", strict))
        var order_id = OrderId.from_json(required(value, "order_id", strict), strict)
        var order_try = read_u64(required(value, "order_try", strict))
        return Self(service^, order_id^, order_try)

    def to_json(self) -> JsonValue:
        """The object."""
        var obj = JsonValue.empty_object()
        put_member(obj, "service", JsonValue.from_string(self.service.copy()))
        put_member(obj, "order_id", self.order_id.to_json())
        put_member(obj, "order_try", JsonValue.from_u64(self.order_try))
        return obj^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.service == other.service
            and self.order_id == other.order_id
            and self.order_try == other.order_try
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def __lt__(self, other: Self) -> Bool:
        if self.service != other.service:
            return self.service < other.service
        if self.order_id != other.order_id:
            return self.order_id < other.order_id
        return self.order_try < other.order_try


struct HaltGenerations(Copyable, Equatable, Movable, Sized):
    """How many times an operator has cleared a halt of each service, by service name: Rust's
    `BTreeMap<String, u64>`, a pair of lists ordered by the bytes of the name. A service never cleared is not
    listed."""

    var _names: List[String]
    var _generations: List[UInt64]

    def __init__(out self):
        """No service."""
        self._names = List[String]()
        self._generations = List[UInt64]()

    @staticmethod
    def from_json(value: JsonValue) raises WireError -> Self:
        """Reads `raw`, an object or its array form: service names (any text; `Answer` checks them) to `u64`, the last value of a
        name given twice."""
        var out = Self()
        expect_object(value, "a map")
        for i in range(value.num_members()):
            var key = String()
            var item = JsonValue()
            try:
                key = value.key_at(i)
                item = value.value_at(i)
            except:
                continue
            out.insert(key, read_u64(item))
        return out^

    def insert(mut self, name: String, generation: UInt64):
        """Sets the generation of `name`, replacing a present one and keeping the names in order."""
        for i in range(len(self._names)):
            if self._names[i] == name:
                self._generations[i] = generation
                return
            if name < self._names[i]:
                self._names.insert(i, name.copy())
                self._generations.insert(i, generation)
                return
        self._names.append(name.copy())
        self._generations.append(generation)

    def get(self, name: String) -> Optional[UInt64]:
        """The generation of `name`, none when it has none."""
        for i in range(len(self._names)):
            if self._names[i] == name:
                return Optional[UInt64](self._generations[i])
        return Optional[UInt64]()

    def __len__(self) -> Int:
        return len(self._names)

    def is_empty(self) -> Bool:
        """Whether no service has a generation."""
        return len(self._names) == 0

    def name_at(self, i: Int) -> String:
        """The service of the `i`-th entry, in name order."""
        return self._names[i].copy()

    def generation_at(self, i: Int) -> UInt64:
        """The generation of the `i`-th entry, in name order."""
        return self._generations[i]

    def to_json(self) -> JsonValue:
        """The object of service names to generations, in name order."""
        var obj = JsonValue.empty_object()
        for i in range(len(self._names)):
            put_member(obj, self._names[i], JsonValue.from_u64(self._generations[i]))
        return obj^

    def __eq__(self, other: Self) -> Bool:
        if len(self._names) != len(other._names):
            return False
        for i in range(len(self._names)):
            if self._names[i] != other._names[i] or self._generations[i] != other._generations[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _check_halts(halts: HaltGenerations) raises WireError:
    """The clear generations of an answer: at most `MAX_ACKS` (`MAX_SERVICES` and the legacy service), each named as
    a service: the services of a full services file."""
    if len(halts) > MAX_ACKS:
        raise WireError("too many services in halts")
    for i in range(len(halts)):
        if not is_service_name(halts.name_at(i)):
            raise WireError("a halts key is not a service name")


def _check_acks(acks: List[VerdictAck]) raises WireError:
    """The acks of an answer: at most `MAX_ACKS`, each of a service name, none twice."""
    if len(acks) > MAX_ACKS:
        raise WireError("too many acks")
    for i in range(len(acks)):
        if not is_service_name(acks[i].service):
            raise WireError("an ack's service is not a service name")
        for j in range(i):
            if acks[j] == acks[i]:
                raise WireError("an ack is listed twice")


struct Answer(Copyable, Equatable, Movable):
    """The coordinator's answer to a heartbeat: the reply, and, to an agent that announced `agent_features`, the
    features the coordinator supports. See the header of this file."""

    var reply: ServiceReply
    """What to do."""
    var order_id: Optional[OrderId]
    """The id of the order this update is, only for an agent that announced `ORDER_FEATURE`."""
    var order_try: Optional[UInt64]
    """Which try of the order this is, from 1 (the `order_try` of the verdict that ends it), with `order_id`."""
    var package_digest: Optional[PackageDigest]
    """The digest of the package of the version, with `order_id`."""
    var features: Optional[List[String]]
    """The supported features, only for an agent that announced `agent_features`."""
    var halts: HaltGenerations
    """How many times an operator has cleared a halt of each service, by service name. Only for an agent that announced
    `halt-v1`."""
    var acks: List[VerdictAck]
    """The verdicts of the heartbeat that the coordinator has stored: the agent sends none of them again. Only for an
    agent that announced `VERDICT_ACKS_FEATURE`."""

    def __init__(
        out self,
        var reply: ServiceReply,
        var order_id: Optional[OrderId],
        var order_try: Optional[UInt64],
        var package_digest: Optional[PackageDigest],
        var features: Optional[List[String]],
        var halts: HaltGenerations,
        var acks: List[VerdictAck],
    ):
        self.reply = reply^
        self.order_id = order_id^
        self.order_try = order_try^
        self.package_digest = package_digest^
        self.features = features^
        self.halts = halts^
        self.acks = acks^

    @staticmethod
    def of(var reply: ServiceReply) -> Self:
        """`reply` with no order terms and no features."""
        return Self(
            reply^,
            Optional[OrderId](),
            Optional[UInt64](),
            Optional[PackageDigest](),
            Optional[List[String]](),
            HaltGenerations(),
            List[VerdictAck](),
        )

    @staticmethod
    def from_json(raw: JsonValue, strict: Bool = True) raises WireError -> Self:
        """Reads `raw`, an object or its array form: the reply's fields, the order terms, `features`, `halts` and `acks`, and no other
        member. Checks the features, the halts, the acks, the reply and the order terms, in that order."""
        var fields = "reply service version order_id order_try package_digest features halts? acks?"
        var value = struct_object(raw, "struct RawAnswer", fields, strict)
        var allowed = List[String]()
        allowed.append("reply")
        allowed.append("service")
        allowed.append("version")
        allowed.append("order_id")
        allowed.append("order_try")
        allowed.append("package_digest")
        allowed.append("features")
        allowed.append("halts")
        allowed.append("acks")
        deny_unknown(value, allowed)

        var reply = read_string(required(value, "reply", strict))
        var service = Optional[String]()
        var found_service = present(value, "service", strict)
        if found_service:
            service = Optional[String](read_string(found_service.value()))
        var version = Optional[Version]()
        var found_version = present(value, "version", strict)
        if found_version:
            version = Optional[Version](Version.from_json(found_version.value(), strict))
        var order_id = Optional[OrderId]()
        var found_id = present(value, "order_id", strict)
        if found_id:
            order_id = Optional[OrderId](OrderId.from_json(found_id.value(), strict))
        var order_try = Optional[UInt64]()
        var found_try = present(value, "order_try", strict)
        if found_try:
            order_try = Optional[UInt64](read_u64(found_try.value()))
        var package_digest = Optional[PackageDigest]()
        var found_digest = present(value, "package_digest", strict)
        if found_digest:
            package_digest = Optional[PackageDigest](PackageDigest.from_json(found_digest.value(), strict))
        var features = Optional[List[String]]()
        var found_features = present(value, "features", strict)
        if found_features:
            features = Optional[List[String]](read_string_list(found_features.value()))
        var halts = HaltGenerations()
        var found_halts = member(value, "halts", strict)
        if found_halts:
            halts = HaltGenerations.from_json(found_halts.value())
        var acks = List[VerdictAck]()
        var found_acks = member(value, "acks", strict)
        if found_acks:
            if not found_acks.value().is_array():
                raise invalid_type(found_acks.value(), "a sequence")
            for i in range(found_acks.value().array_len()):
                var element = JsonValue()
                try:
                    element = found_acks.value().element_at(i)
                except:
                    continue
                acks.append(VerdictAck.from_json(element, strict))

        if features:
            check_features(features.value())
        _check_halts(halts)
        _check_acks(acks)
        var checked = ServiceReply.from_parts(reply, service, version)
        if not order_id and not order_try and not package_digest:
            pass
        elif order_id and order_try and package_digest:
            if not checked.is_update():
                raise WireError("a reply of nothing carries no order terms")
        else:
            raise WireError("order_id, order_try and package_digest come together or not at all")
        return Self(checked^, order_id^, order_try^, package_digest^, features^, halts^, acks^)

    @staticmethod
    def parse_json(text: String) raises WireError -> Self:
        """Reads the JSON text `text` as `from_json` does."""
        var value = JsonValue()
        try:
            value = parse_json_value(text)
        except e:
            raise WireError(String(e))
        return Self.from_json(value)

    def to_json(self) -> JsonValue:
        """The flat object: the reply's members, then the order terms, `features`, `halts` and `acks`, each only when
        there is one (`features`, when there is a list, even an empty one)."""
        var obj = JsonValue.empty_object()
        self.reply.put_into(obj)
        if self.order_id:
            put_member(obj, "order_id", self.order_id.value().to_json())
        if self.order_try:
            put_member(obj, "order_try", JsonValue.from_u64(self.order_try.value()))
        if self.package_digest:
            put_member(obj, "package_digest", self.package_digest.value().to_json())
        if self.features:
            var names = JsonValue.empty_array()
            for i in range(len(self.features.value())):
                put_element(names, JsonValue.from_string(self.features.value()[i].copy()))
            put_member(obj, "features", names^)
        if not self.halts.is_empty():
            put_member(obj, "halts", self.halts.to_json())
        if len(self.acks) > 0:
            var list = JsonValue.empty_array()
            for i in range(len(self.acks)):
                put_element(list, self.acks[i].to_json())
            put_member(obj, "acks", list^)
        return obj^

    def write(self) -> String:
        """The compact JSON text."""
        return self.to_json().serialize()

    def same_as_reply(self, reply: ServiceReply) -> Bool:
        """Whether the reply of this answer is `reply`, whatever else the answer says."""
        return self.reply == reply

    def same_as(self, reply: Reply) -> Bool:
        """Whether the reply of this answer is `reply`, the same answer about the legacy service."""
        return self.reply.same_as(reply)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.reply == other.reply
            and self.order_id == other.order_id
            and self.order_try == other.order_try
            and self.package_digest == other.package_digest
            and self.features == other.features
            and self.halts == other.halts
            and self.acks == other.acks
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
