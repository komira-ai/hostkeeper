# =============================================================================
# reply.mojo -- the coordinator's answer to a heartbeat: nothing, or an update.
# =============================================================================
#
# The port of `Reply` and `ServiceReply` of crates/hostkeeper-wire/src/wire.rs.
#
# A `Reply` is `nothing`, or `update` with a `Version`, and nothing else: it is
# written with exactly the keys `reply` and (for an update) `version`, and the
# reader refuses any other field. A `ServiceReply` is the reply to an updater
# that sent `services`: a `Reply`, or an update that names a service. An update
# without a service is written and read exactly as `Reply.update`, and a reply
# of nothing as `Reply.nothing`. An update with a `service` is a shape `Reply`
# refuses (an updater that reads only `Reply` fails on the extra field), so the
# coordinator sends it only to an updater that has sent `services`.
# =============================================================================

from json import JsonValue, parse_json_value

from hostkeeper_wire._json_read import WireError, deny_unknown, present, read_string, required, struct_object
from hostkeeper_wire.version import Version
from hostkeeper_wire.wire_report import is_service_name, put_member


def _reply_name(is_update: Bool) -> JsonValue:
    if is_update:
        return JsonValue.from_string(String("update"))
    return JsonValue.from_string(String("nothing"))


def _parse_text(text: String) raises WireError -> JsonValue:
    """The JSON value `text` holds; komira's refusal is the `WireError`."""
    try:
        return parse_json_value(text)
    except e:
        raise WireError(String(e))


struct Reply(Copyable, Equatable, Movable):
    """The coordinator's answer to a heartbeat. Read strictly: a field other than `reply` and `version`, a `version` on
    `nothing`, or an `update` with none is refused."""

    var _is_update: Bool
    var _version: Optional[Version]

    def __init__(out self, *, _is_update: Bool, _version: Optional[Version]):
        """For `nothing` and `update` alone."""
        self._is_update = _is_update
        self._version = _version.copy()

    @staticmethod
    def nothing() -> Self:
        """Nothing to do."""
        return Self(_is_update=False, _version=Optional[Version]())

    @staticmethod
    def update(version: Version) -> Self:
        """Update to this version now."""
        return Self(_is_update=True, _version=Optional[Version](version.copy()))

    def is_update(self) -> Bool:
        """Whether this orders an update."""
        return self._is_update

    def version(self) -> Optional[Version]:
        """The version of an update; none for nothing."""
        return self._version.copy()

    @staticmethod
    def from_json(raw: JsonValue, strict: Bool = True) raises WireError -> Self:
        """Reads `raw`, an object or its array form: `reply` (`nothing` or `update`) and `version`, which an update carries and
        nothing does not; any other member is refused."""
        var value = struct_object(raw, "struct RawReply", "reply version", strict)
        var allowed = List[String]()
        allowed.append("reply")
        allowed.append("version")
        deny_unknown(value, allowed)
        var reply = read_string(required(value, "reply", strict))
        var version = Optional[Version]()
        var found = present(value, "version", strict)
        if found:
            version = Optional[Version](Version.from_json(found.value(), strict))
        if reply == "nothing":
            if version:
                raise WireError("a reply of nothing carries no version")
            return Self.nothing()
        if reply == "update":
            if not version:
                raise WireError("an update reply carries a version")
            return Self.update(version.value())
        raise WireError("not a reply: nothing or update")

    @staticmethod
    def parse_json(text: String) raises WireError -> Self:
        """Reads the JSON text `text` as `from_json` does."""
        return Self.from_json(_parse_text(text))

    def to_json(self) -> JsonValue:
        """The object: `reply`, and `version` for an update."""
        var obj = JsonValue.empty_object()
        put_member(obj, "reply", _reply_name(self._is_update))
        if self._version:
            put_member(obj, "version", self._version.value().to_json())
        return obj^

    def write(self) -> String:
        """The compact JSON text."""
        return self.to_json().serialize()

    def __eq__(self, other: Self) -> Bool:
        return self._is_update == other._is_update and self._version == other._version

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct ServiceReply(Copyable, Equatable, Movable):
    """The reply to an updater that sent `services`: a `Reply`, or an update that names a service. Read strictly, as
    `Reply` is."""

    var _is_update: Bool
    var _service: Optional[String]
    var _version: Optional[Version]

    def __init__(out self, *, _is_update: Bool, _service: Optional[String], _version: Optional[Version]):
        """For `nothing`, `update` and `from_parts` alone."""
        self._is_update = _is_update
        self._service = _service.copy()
        self._version = _version.copy()

    @staticmethod
    def nothing() -> Self:
        """Nothing to do."""
        return Self(_is_update=False, _service=Optional[String](), _version=Optional[Version]())

    @staticmethod
    def update(service: Optional[String], version: Version) -> Self:
        """Update `service` to `version` now; none is the legacy service."""
        return Self(_is_update=True, _service=service.copy(), _version=Optional[Version](version.copy()))

    @staticmethod
    def of(reply: Reply) -> Self:
        """The reply about the legacy service that `reply` is."""
        if not reply.is_update():
            return Self.nothing()
        return Self.update(Optional[String](), reply.version().value())

    def is_update(self) -> Bool:
        """Whether this orders an update."""
        return self._is_update

    def service(self) -> Optional[String]:
        """The service to update; none is the legacy service, and for nothing."""
        return self._service.copy()

    def version(self) -> Optional[Version]:
        """The version of an update; none for nothing."""
        return self._version.copy()

    def same_as(self, reply: Reply) -> Bool:
        """Whether this is that reply: the same answer about the legacy service."""
        if not self._is_update:
            return not reply.is_update()
        if not reply.is_update() or self._service:
            return False
        return self._version == reply.version()

    @staticmethod
    def from_parts(
        reply: String, service: Optional[String], version: Optional[Version]
    ) raises WireError -> Self:
        """The reply the three fields of a service reply say, if they say one."""
        if service and not is_service_name(service.value()):
            raise WireError("not a service name")
        if reply == "nothing":
            if service or version:
                raise WireError("a reply of nothing carries no service or version")
            return Self.nothing()
        if reply == "update":
            if not version:
                raise WireError("an update reply carries a version")
            return Self.update(service, version.value())
        raise WireError("not a reply: nothing or update")

    @staticmethod
    def from_json(raw: JsonValue, strict: Bool = True) raises WireError -> Self:
        """Reads `raw`, an object or its array form: `reply`, `service` and `version`; any other member is refused."""
        var value = struct_object(raw, "struct RawServiceReply", "reply service version", strict)
        var allowed = List[String]()
        allowed.append("reply")
        allowed.append("service")
        allowed.append("version")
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
        return Self.from_parts(reply, service, version)

    @staticmethod
    def parse_json(text: String) raises WireError -> Self:
        """Reads the JSON text `text` as `from_json` does."""
        return Self.from_json(_parse_text(text))

    def put_into(self, mut obj: JsonValue):
        """Appends this reply's members to `obj`, an object: `reply`, then `service` when there, then `version`."""
        put_member(obj, "reply", _reply_name(self._is_update))
        if self._service:
            put_member(obj, "service", JsonValue.from_string(self._service.value().copy()))
        if self._version:
            put_member(obj, "version", self._version.value().to_json())

    def to_json(self) -> JsonValue:
        """The object: `reply`, `service` when there, and `version` for an update."""
        var obj = JsonValue.empty_object()
        self.put_into(obj)
        return obj^

    def write(self) -> String:
        """The compact JSON text."""
        return self.to_json().serialize()

    def __eq__(self, other: Self) -> Bool:
        return (
            self._is_update == other._is_update
            and self._service == other._service
            and self._version == other._version
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
