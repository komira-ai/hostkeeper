# =============================================================================
# daemon.mojo -- the daemon config: `/etc/hostkeeper/hostkeeper.toml`.
# =============================================================================
#
# The port of crates/hostkeeper-config/src/daemon.rs, without `load` (reading the
# file with the owner and mode check of trust.rs comes with komira's trusted
# open, step K57): `DaemonConfig.parse` reads the text of a config.
#
#     coordinator     = "https://coordinator.example:8443"
#     ca_sha256       = "<SHA-256 of the farm CA certificate>"
#     release_channel = "https://releases.example"
#
#     [trusted_signers]
#     organisation  = "komira-ai"
#     workflow      = ".github/workflows/release.yml"
#     refs          = ["refs/tags/*"]
#     hosted_runner = true
#
#     [bounds]
#     max_package_bytes        = 536870912
#     max_unpacked_bytes       = 2147483648
#     max_entries              = 20000
#     fetch_timeout_secs       = 2100
#     attestation_timeout_secs = 60
#     force_start_secs         = 60
#
# `force_settle_secs` (from 1, default 15) is how long a force watches the run
# units it saw active, after its start, before it reports `Succeeded`.
# `coordinator_ip` (an IPv4 or IPv6 address, without brackets or port; absent by
# default) is the coordinator's address beside its name. `keep_awake` (a
# boolean, default `true`) is read by a Mac's daemon alone. `serial_console` (a
# port, `ttyS<n>` or `ttyAMA<n>`; absent by default) is the host's serial
# console.
#
# Every table refuses a key it does not know, and the error names the key and
# its table. Every key is required except `release_channel`, `coordinator_ip`,
# `keep_awake`, `serial_console` and those of `[bounds]`, which default to the
# values above; a missing `[trusted_signers]` is refused, because there is no
# unsigned mode.
# =============================================================================

from toml import TomlKind, TomlValue, parse_toml

from hostkeeper_config._text import same_optional, split
from hostkeeper_config.debug_text import debug_str
from hostkeeper_config.ip import IpAddr
from hostkeeper_config.serial_console import SerialConsole
from hostkeeper_config.table import _Fields, _Problem, _Shape, _unknown_key
from hostkeeper_config.url import _url_parts

comptime MIN_FETCH_BYTES_PER_SEC: UInt64 = 262144
"""The slowest rate a package fetch is allowed to need: 256 KiB/s."""


struct ConfigError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why the daemon config was refused. The daemon does not start on any of them, and nothing on the host changes."""

    comptime SYNTAX: Int = 0
    """The text is not TOML."""
    comptime UNKNOWN_KEY: Int = 1
    """A table holds a key it does not know."""
    comptime INVALID: Int = 2
    """A value is missing or not what it must be."""
    comptime FETCH_BOUND_TOO_SMALL: Int = 3
    """The package bound cannot be fetched in the fetch timeout at the minimum rate."""

    var kind: Int
    """Which refusal this is."""
    var line: Int
    """For `SYNTAX`: the line of the error, from 1."""
    var message: String
    """For `SYNTAX`: the TOML reader's message."""
    var table: String
    """For `UNKNOWN_KEY`: the table that holds the key, empty for the top level."""
    var key: String
    """For `UNKNOWN_KEY`: the key; for `INVALID`: the dotted key (`bounds.max_entries`)."""
    var why: String
    """For `INVALID`: what is wrong with the value."""
    var max_package_bytes: UInt64
    """For `FETCH_BOUND_TOO_SMALL`: `bounds.max_package_bytes`."""
    var fetch_timeout_secs: UInt64
    """For `FETCH_BOUND_TOO_SMALL`: `bounds.fetch_timeout_secs`."""

    def __init__(
        out self,
        kind: Int,
        line: Int,
        message: String,
        table: String,
        key: String,
        why: String,
        max_package_bytes: UInt64,
        fetch_timeout_secs: UInt64,
    ):
        self.kind = kind
        self.line = line
        self.message = message.copy()
        self.table = table.copy()
        self.key = key.copy()
        self.why = why.copy()
        self.max_package_bytes = max_package_bytes
        self.fetch_timeout_secs = fetch_timeout_secs

    @staticmethod
    def syntax(line: Int, message: String) -> Self:
        """The refusal of a text that is not TOML: `message` at `line`."""
        return Self(Self.SYNTAX, line, message, String(), String(), String(), UInt64(0), UInt64(0))

    @staticmethod
    def unknown_key(table: String, key: String) -> Self:
        """The refusal of `key` in `table` (empty for the top level), which does not know it."""
        return Self(Self.UNKNOWN_KEY, 0, String(), table, key, String(), UInt64(0), UInt64(0))

    @staticmethod
    def invalid(key: String, why: String) -> Self:
        """The refusal of the value of the dotted `key`, for `why`."""
        return Self(Self.INVALID, 0, String(), String(), key, why, UInt64(0), UInt64(0))

    @staticmethod
    def fetch_bound_too_small(max_package_bytes: UInt64, fetch_timeout_secs: UInt64) -> Self:
        """The refusal of a package bound that cannot be fetched in the fetch timeout."""
        return Self(
            Self.FETCH_BOUND_TOO_SMALL, 0, String(), String(), String(), String(), max_package_bytes, fetch_timeout_secs
        )

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.SYNTAX:
            writer.write("the daemon config is not TOML: line ", self.line, ": ", self.message)
        elif self.kind == Self.UNKNOWN_KEY:
            writer.write(
                "the daemon config has the unknown key ", debug_str(self.key), " in the table ", debug_str(self.table)
            )
        elif self.kind == Self.INVALID:
            writer.write("the daemon config's ", self.key, " ", self.why)
        else:
            writer.write(
                "bounds.max_package_bytes ",
                self.max_package_bytes,
                " cannot be fetched in bounds.fetch_timeout_secs ",
                self.fetch_timeout_secs,
                " at 256 KiB/s",
            )


struct HttpsUrl(Copyable, Equatable, Movable, Writable):
    """An `https://` URL: a host, an optional port and an optional path; no user name, query or fragment."""

    var _url: String

    def __init__(out self, *, _checked: String):
        """For the reader of the config alone, with a URL that keeps the grammar."""
        self._url = _checked.copy()

    def as_str(self) -> String:
        """The URL as text."""
        return self._url.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._url == other._url

    def __ne__(self, other: Self) -> Bool:
        return self._url != other._url

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._url)


struct Sha256Hex(Copyable, Equatable, Movable, Writable):
    """A SHA-256 as 64 hex digits, kept in lowercase."""

    var _hex: String

    def __init__(out self, *, _checked: String):
        """For `parse` alone, with 64 lower-case hex digits."""
        self._hex = _checked.copy()

    @staticmethod
    def parse(text: String) -> Optional[Sha256Hex]:
        """`text` as a SHA-256: 64 hex digits, either case, kept in lowercase; nothing otherwise."""
        var bytes = text.as_bytes()
        if len(bytes) != 64:
            return Optional[Sha256Hex]()
        for i in range(64):
            var byte = Int(bytes[i])
            var hex = (byte >= 48 and byte <= 57) or (byte >= 65 and byte <= 70) or (byte >= 97 and byte <= 102)
            if not hex:
                return Optional[Sha256Hex]()
        return Optional[Sha256Hex](Sha256Hex(_checked=text.lower()))

    def as_str(self) -> String:
        """The digest as 64 lower-case hex digits."""
        return self._hex.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._hex == other._hex

    def __ne__(self, other: Self) -> Bool:
        return self._hex != other._hex

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._hex)


def _component_matches(pattern: String, text: String) -> Bool:
    """`ref_matches` for one component. On a mismatch after a `*` the `*` takes one more character and the rest is tried again."""
    var wanted = pattern.as_bytes()
    var given = text.as_bytes()
    var p = 0
    var t = 0
    # After the last `*` seen: where the pattern resumes, and where in the text it was tried.
    var star = False
    var resume = 0
    var tried = 0
    while t < len(given):
        if p < len(wanted) and Int(wanted[p]) == 42:
            star = True
            resume = p + 1
            tried = t
            p += 1
        elif p < len(wanted) and wanted[p] == given[t]:
            p += 1
            t += 1
        else:
            if not star:
                return False
            p = resume
            tried += 1
            t = tried
    while p < len(wanted):
        if Int(wanted[p]) != 42:
            return False
        p += 1
    return True


def ref_matches(pattern: String, source_ref: String) -> Bool:
    """Whether `source_ref` matches the glob `pattern`. A `*` matches any run of characters within one `/`-separated component, none included; every other character matches itself. So `refs/tags/*` matches `refs/tags/v1.2.3`, and neither `refs/tags` nor `refs/tags/a/b`."""
    var patterns = split(pattern, 47)
    var parts = split(source_ref, 47)
    if len(patterns) != len(parts):
        return False
    for i in range(len(patterns)):
        if not _component_matches(patterns[i], parts[i]):
            return False
    return True


@fieldwise_init
struct TrustedSigners(Copyable, Equatable, Movable):
    """Whose attestation a package must carry: one organisation-level entry."""

    var organisation: String
    """The GitHub organisation the attested repository belongs to."""
    var workflow: String
    """The signing workflow, as a path in the repository."""
    var refs: List[String]
    """The refs the workflow may run on, as globs (`refs/tags/*`); at least one."""
    var hosted_runner: Bool
    """Whether the workflow must have run on a hosted runner."""

    def allows_ref(self, source_ref: String) -> Bool:
        """Whether one of the signer's ref globs matches `source_ref` (`ref_matches`)."""
        for i in range(len(self.refs)):
            if ref_matches(self.refs[i], source_ref):
                return True
        return False

    def __eq__(self, other: Self) -> Bool:
        return (
            self.organisation == other.organisation
            and self.workflow == other.workflow
            and self.refs == other.refs
            and self.hosted_runner == other.hosted_runner
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Bounds(Copyable, Equatable, Movable):
    """The bounds of a fetch and an unpack. Each is from 1 up."""

    var max_package_bytes: UInt64
    """The most bytes of a package."""
    var max_unpacked_bytes: UInt64
    """The most bytes of its unpacked files."""
    var max_entries: UInt64
    """The most entries of its archive."""
    var fetch_timeout_secs: UInt64
    """The bound of the whole fetch."""
    var attestation_timeout_secs: UInt64
    """The bound of the attestation check."""
    var force_start_secs: UInt64
    """The bound of a force's start."""
    var force_settle_secs: UInt64
    """How long a force watches the units it saw active after its start; left out of a config, 15 seconds."""

    def __init__(out self):
        """The values of the design's example."""
        self.max_package_bytes = 536870912
        self.max_unpacked_bytes = 2147483648
        self.max_entries = 20000
        self.fetch_timeout_secs = 2100
        self.attestation_timeout_secs = 60
        self.force_start_secs = 60
        self.force_settle_secs = 15

    def __init__(
        out self,
        *,
        max_package_bytes: UInt64,
        max_unpacked_bytes: UInt64,
        max_entries: UInt64,
        fetch_timeout_secs: UInt64,
        attestation_timeout_secs: UInt64,
        force_start_secs: UInt64,
        force_settle_secs: UInt64,
    ):
        self.max_package_bytes = max_package_bytes
        self.max_unpacked_bytes = max_unpacked_bytes
        self.max_entries = max_entries
        self.fetch_timeout_secs = fetch_timeout_secs
        self.attestation_timeout_secs = attestation_timeout_secs
        self.force_start_secs = force_start_secs
        self.force_settle_secs = force_settle_secs

    def check(self) raises ConfigError:
        """The rules between the bounds: none is 0, the unpacked bound is at least the package bound, and `max_package_bytes` can be fetched in `fetch_timeout_secs` at `MIN_FETCH_BYTES_PER_SEC`. A timeout whose product with the rate does not fit in 64 bits is refused."""
        var keys = List[String]()
        var values = List[UInt64]()
        keys.append("max_package_bytes")
        values.append(self.max_package_bytes)
        keys.append("max_unpacked_bytes")
        values.append(self.max_unpacked_bytes)
        keys.append("max_entries")
        values.append(self.max_entries)
        keys.append("fetch_timeout_secs")
        values.append(self.fetch_timeout_secs)
        keys.append("attestation_timeout_secs")
        values.append(self.attestation_timeout_secs)
        keys.append("force_start_secs")
        values.append(self.force_start_secs)
        keys.append("force_settle_secs")
        values.append(self.force_settle_secs)
        for i in range(len(keys)):
            if values[i] == 0:
                raise ConfigError.invalid("bounds." + keys[i], "is 0; every bound is from 1 up")
        if self.max_unpacked_bytes < self.max_package_bytes:
            raise ConfigError.invalid("bounds.max_unpacked_bytes", "is less than max_package_bytes")
        if self.fetch_timeout_secs > UInt64.MAX // MIN_FETCH_BYTES_PER_SEC:
            raise ConfigError.invalid(
                "bounds.fetch_timeout_secs",
                "is too large: the bytes it allows at 256 KiB/s do not fit in 64 bits",
            )
        if self.max_package_bytes > self.fetch_timeout_secs * MIN_FETCH_BYTES_PER_SEC:
            raise ConfigError.fetch_bound_too_small(self.max_package_bytes, self.fetch_timeout_secs)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.max_package_bytes == other.max_package_bytes
            and self.max_unpacked_bytes == other.max_unpacked_bytes
            and self.max_entries == other.max_entries
            and self.fetch_timeout_secs == other.fetch_timeout_secs
            and self.attestation_timeout_secs == other.attestation_timeout_secs
            and self.force_start_secs == other.force_start_secs
            and self.force_settle_secs == other.force_settle_secs
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct DaemonConfig(Copyable, Equatable, Movable):
    """The daemon config, loaded and checked."""

    var coordinator: HttpsUrl
    """Where the heartbeat goes."""
    var coordinator_ip: Optional[IpAddr]
    """The coordinator's address beside its name, dialed when the name cannot be looked up; nothing when the config leaves the key out."""
    var ca_sha256: Sha256Hex
    """The SHA-256 of the CA certificate the coordinator's certificate chains to."""
    var release_channel: Optional[HttpsUrl]
    """The release channel an earlier daemon fetched packages from; nothing when the config leaves the key out."""
    var trusted_signers: TrustedSigners
    """The signer an earlier daemon checked packages against."""
    var bounds: Bounds
    """The bounds of a fetch and an unpack."""
    var keep_awake: Bool
    """Whether a Mac's daemon keeps its host from sleeping (default `True`)."""
    var serial_console: Optional[SerialConsole]
    """The host's serial console; nothing when the config leaves the key out."""

    @staticmethod
    def parse(text: String) raises ConfigError -> DaemonConfig:
        """Reads the text of a config: the syntax, then every key against the tables that may hold it, then each value, then the bounds."""
        var document: TomlValue
        try:
            document = parse_toml(text.as_bytes())
        except e:
            raise ConfigError.syntax(e.line, e.message)
        var unknown = _unknown_key(document, _top_shape())
        if unknown:
            var problem = unknown.value().copy()
            raise ConfigError.unknown_key(problem.table, problem.key)
        var config: DaemonConfig
        try:
            config = _read(document)
        except problem:
            raise ConfigError.invalid(problem.key, problem.why)
        config.bounds.check()
        return config^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.coordinator == other.coordinator
            and same_optional(self.coordinator_ip, other.coordinator_ip)
            and self.ca_sha256 == other.ca_sha256
            and same_optional(self.release_channel, other.release_channel)
            and self.trusted_signers == other.trusted_signers
            and self.bounds == other.bounds
            and self.keep_awake == other.keep_awake
            and same_optional(self.serial_console, other.serial_console)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _top_shape() -> _Shape:
    """The keys the config knows: its own, and those of `[trusted_signers]` and `[bounds]`."""
    var keys = List[String]()
    keys.append("coordinator")
    keys.append("coordinator_ip")
    keys.append("ca_sha256")
    keys.append("release_channel")
    keys.append("keep_awake")
    keys.append("serial_console")
    keys.append("trusted_signers")
    keys.append("bounds")
    var tables = List[String]()
    tables.append("trusted_signers")
    tables.append("bounds")
    var signers = List[String]()
    signers.append("organisation")
    signers.append("workflow")
    signers.append("refs")
    signers.append("hosted_runner")
    var bounds = List[String]()
    bounds.append("max_package_bytes")
    bounds.append("max_unpacked_bytes")
    bounds.append("max_entries")
    bounds.append("fetch_timeout_secs")
    bounds.append("attestation_timeout_secs")
    bounds.append("force_start_secs")
    bounds.append("force_settle_secs")
    var below = List[List[String]]()
    below.append(signers^)
    below.append(bounds^)
    return _Shape(keys, tables, below)


def _serial_console(fields: _Fields) raises _Problem -> SerialConsole:
    var key = "serial_console"
    var text = fields.string(key)
    try:
        return SerialConsole.parse(text)
    except why:
        raise fields.invalid(key, String(why))


def _ip(fields: _Fields, key: String) raises _Problem -> IpAddr:
    var address = IpAddr.parse(fields.string(key))
    if not address:
        raise fields.invalid(key, "is not an IPv4 or IPv6 address")
    return address.take()


def _https(fields: _Fields, key: String) raises _Problem -> HttpsUrl:
    var text = fields.string(key)
    var scheme = String()
    try:
        scheme = _url_parts(text, False).scheme
    except why:
        raise fields.invalid(key, why.reason)
    if scheme != "https":
        raise fields.invalid(key, "is not an https:// URL")
    return HttpsUrl(_checked=text)


def _sha256(fields: _Fields, key: String) raises _Problem -> Sha256Hex:
    var digest = Sha256Hex.parse(fields.string(key))
    if not digest:
        raise fields.invalid(key, "is not a SHA-256 of 64 hex digits")
    return digest.take()


def _is_word(text: String) -> Bool:
    """Whether `text` is 1 to 256 bytes of printable ASCII, white space excluded."""
    var bytes = text.as_bytes()
    if len(bytes) < 1 or len(bytes) > 256:
        return False
    for i in range(len(bytes)):
        var byte = Int(bytes[i])
        if byte < 33 or byte > 126:
            return False
    return True


def _word(fields: _Fields, key: String) raises _Problem -> String:
    """A string from 1 to 256 bytes with no control character or white space."""
    var text = fields.string(key)
    if not _is_word(text):
        raise fields.invalid(key, "is not 1 to 256 printable characters without white space")
    return text^


def _signers(top: _Fields) raises _Problem -> TrustedSigners:
    var table = top.table_of("trusted_signers")
    if not table:
        raise top.invalid("trusted_signers", "is missing; there is no unsigned mode")
    var fields = _Fields("trusted_signers", table.value())
    var organisation = _word(fields, "organisation")
    var workflow = _word(fields, "workflow")
    var refs = fields.strings("refs")
    if len(refs) == 0:
        raise fields.invalid("refs", "is empty; at least one ref glob is needed")
    for i in range(len(refs)):
        if not _is_word(refs[i]):
            raise fields.invalid(
                "refs",
                "holds " + debug_str(refs[i]) + ", which is not 1 to 256 printable characters without white space",
            )
    return TrustedSigners(organisation^, workflow^, refs^, fields.boolean("hosted_runner"))


def _bounds(top: _Fields) raises _Problem -> Bounds:
    var table = top.table_of("bounds")
    var inner = TomlValue(TomlKind.TABLE)
    if table:
        inner = table.take()
    var fields = _Fields("bounds", inner)
    var default = Bounds()
    return Bounds(
        max_package_bytes=fields.number_or("max_package_bytes", default.max_package_bytes),
        max_unpacked_bytes=fields.number_or("max_unpacked_bytes", default.max_unpacked_bytes),
        max_entries=fields.number_or("max_entries", default.max_entries),
        fetch_timeout_secs=fields.number_or("fetch_timeout_secs", default.fetch_timeout_secs),
        attestation_timeout_secs=fields.number_or("attestation_timeout_secs", default.attestation_timeout_secs),
        force_start_secs=fields.number_or("force_start_secs", default.force_start_secs),
        force_settle_secs=fields.number_or("force_settle_secs", default.force_settle_secs),
    )


def _read(document: TomlValue) raises _Problem -> DaemonConfig:
    """The config a parsed document holds, its values judged in the order the Rust loader judges them."""
    var top = _Fields(String(), document)
    var coordinator = _https(top, "coordinator")
    var coordinator_ip = Optional[IpAddr]()
    if top.has("coordinator_ip"):
        coordinator_ip = Optional[IpAddr](_ip(top, "coordinator_ip"))
    var ca_sha256 = _sha256(top, "ca_sha256")
    var release_channel = Optional[HttpsUrl]()
    if top.has("release_channel"):
        release_channel = Optional[HttpsUrl](_https(top, "release_channel"))
    var trusted_signers = _signers(top)
    var bounds = _bounds(top)
    var keep_awake = True
    if top.has("keep_awake"):
        keep_awake = top.boolean("keep_awake")
    var serial_console = Optional[SerialConsole]()
    if top.has("serial_console"):
        serial_console = Optional[SerialConsole](_serial_console(top))
    return DaemonConfig(
        coordinator^,
        coordinator_ip^,
        ca_sha256^,
        release_channel^,
        trusted_signers^,
        bounds^,
        keep_awake,
        serial_console^,
    )
