# =============================================================================
# dsn.mojo -- the connection string of `--database-dsn-file`.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/postgres/dsn.rs.
#
# One libpq connection string in keyword form, read from a secret file
# (`hostkeeper_wire.secret.read_secret`: a regular file, not a link, owned by the
# coordinator's user, mode 0600 or 0400, at most `MAX_DSN_BYTES`). Nothing about
# the database is on the command line or in the environment, and no error and no
# text of a `Dsn` shows the string or the file's path: an error names the flag.
#
# The first build connects without TLS, so a string that asks for TLS (`sslmode`
# `require`) is refused rather than quietly downgraded. `disable` and `prefer`
# are taken. The session's bounded waits (`TIMEOUTS`) are set over whatever the
# string says: a stalled database must not freeze the coordinator.
#
# The keyword form is read as tokio-postgres reads it (the client the Rust code
# parses with): `key = value` pairs split by white space, a value bare (a
# backslash makes the next character literal) or in single quotes, a key the
# client knows (`host`, `hostaddr`, `port`, `user`, `password`, `dbname`,
# `options`, `application_name`, `sslmode`, `sslnegotiation`, `connect_timeout`,
# `tcp_user_timeout`, `keepalives`, `keepalives_idle`, `keepalives_interval`,
# `keepalives_retries`, `target_session_attrs`, `channel_binding`,
# `load_balance_hosts`) with a value it takes, and nothing else.
#
# Differences from the Rust code, each said again where it happens:
# - komira's client has one host and no URL parser: a `postgres://` URL is
#   refused as malformed (tokio-postgres reads one), and `Dsn.config_at` makes
#   the `PgConfig` of one host of the list.
# - komira's `PgConfig` has no connect timeout, TCP user timeout, keepalives or
#   `idle_in_transaction_session_timeout`: `Dsn.waits` holds them for the code
#   that opens the socket.
# - tokio-postgres takes the process's user name as the user a string does not
#   name, and a database that is the user's: the first is an environment read,
#   so `config_at` refuses a string with no user.
# =============================================================================

from db_postgres.wire import PgConfig, PgTlsMode
from hostkeeper_wire.secret import SecretError, _is_space, _is_utf8, read_secret

comptime FLAG: StaticString = "--database-dsn-file"
"""The flag that names the file, which errors name instead of its path."""

comptime MAX_DSN_BYTES: UInt64 = 4096
"""The most bytes the file holds."""

comptime APPLICATION: StaticString = "hostkeeper-coordinator"
"""The application name a string that names none is given, which the server shows for the coordinator's sessions."""

comptime _DEFAULT_PORT: Int = 5432


# --- the bounded waits ------------------------------------------------------


@fieldwise_init
struct Timeouts(Equatable, ImplicitlyCopyable, Movable):
    """The bounded waits of every session, in milliseconds. A connect or a connection that runs out loses the session: a
    heartbeat waits at most one of them, once. A statement whose wait for a lock or whose run runs out is refused, and
    the session stays."""

    var connect: Int
    """How long a connect may take."""
    var statement: Int
    """How long one statement may run (`statement_timeout`)."""
    var lock: Int
    """How long a statement may wait for a lock (`lock_timeout`), shorter than a statement."""
    var tcp: Int
    """How long sent data may stay unacknowledged before the connection is dropped (`tcp_user_timeout`), and the
    keepalives' idle time before the first probe."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.connect == other.connect
            and self.statement == other.statement
            and self.lock == other.lock
            and self.tcp == other.tcp
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


comptime TIMEOUTS = Timeouts(connect=5000, statement=5000, lock=3000, tcp=5000)
"""The waits of the coordinator's sessions: each a few seconds."""


struct SessionWaits(Copyable, Equatable, Movable):
    """What `Dsn.config` sets over the string's own values that komira's `PgConfig` has no field for: for the code that
    opens the socket (the connect timeout, the TCP user timeout, the keepalives) and the session (the idle in
    transaction timeout, which komira's `PgSessionOptions` lacks). `options` is the text tokio-postgres sent as the
    startup `options` (the three server timeouts as `-c` settings), which `PgConfig` takes as
    `statement_timeout_ms` and `lock_timeout_ms` and these fields."""

    var connect_timeout_ms: Int
    var tcp_user_timeout_ms: Int
    var keepalives: Bool
    var keepalives_idle_ms: Int
    var keepalives_interval_ms: Int
    var keepalives_retries: Int
    var idle_in_transaction_timeout_ms: Int
    var options: String

    def __init__(out self, timeouts: Timeouts):
        self.connect_timeout_ms = timeouts.connect
        self.tcp_user_timeout_ms = timeouts.tcp
        self.keepalives = True
        self.keepalives_idle_ms = timeouts.tcp
        self.keepalives_interval_ms = 1000
        self.keepalives_retries = 3
        self.idle_in_transaction_timeout_ms = timeouts.statement
        self.options = (
            "-c statement_timeout="
            + String(timeouts.statement)
            + " -c lock_timeout="
            + String(timeouts.lock)
            + " -c idle_in_transaction_session_timeout="
            + String(timeouts.statement)
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.connect_timeout_ms == other.connect_timeout_ms
            and self.tcp_user_timeout_ms == other.tcp_user_timeout_ms
            and self.keepalives == other.keepalives
            and self.keepalives_idle_ms == other.keepalives_idle_ms
            and self.keepalives_interval_ms == other.keepalives_interval_ms
            and self.keepalives_retries == other.keepalives_retries
            and self.idle_in_transaction_timeout_ms == other.idle_in_transaction_timeout_ms
            and self.options == other.options
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


# --- the refusals -----------------------------------------------------------


@fieldwise_init
struct DsnErrorKind(Equatable, ImplicitlyCopyable, Movable):
    """Which refusal a `DsnError` is, one per variant of the Rust enum, and `CONFIG` for what tokio-postgres refuses
    when it connects."""

    var _kind: Int

    comptime FILE = DsnErrorKind(0)
    """The file breaks the rule of a secret file, or cannot be read."""
    comptime TOO_LONG = DsnErrorKind(1)
    """The file holds more than `MAX_DSN_BYTES`."""
    comptime MALFORMED = DsnErrorKind(2)
    """The file does not hold one connection string the client reads."""
    comptime NO_HOST = DsnErrorKind(3)
    """The string names no host."""
    comptime TLS = DsnErrorKind(4)
    """The string asks for TLS, which this build does not connect with."""
    comptime CONFIG = DsnErrorKind(5)
    """The string cannot make a connection configuration (not in the Rust enum: see `Dsn.config_at`)."""

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind


struct DsnError(Copyable, Equatable, Movable, Writable):
    """Why the connection string is refused. The text names the flag, never the path or the string."""

    var kind: DsnErrorKind
    var text: String

    def __init__(out self, kind: DsnErrorKind, var text: String):
        self.kind = kind
        self.text = text^

    @staticmethod
    def file(e: SecretError) -> Self:
        """The file breaks the rule of a secret file, or cannot be read: the text is the secret error's."""
        return Self(DsnErrorKind.FILE, String(e))

    @staticmethod
    def too_long() -> Self:
        return Self(DsnErrorKind.TOO_LONG, String(FLAG) + ": it holds more than 4096 bytes")

    @staticmethod
    def malformed() -> Self:
        return Self(
            DsnErrorKind.MALFORMED, String(FLAG) + ": it does not hold one libpq connection string in keyword form"
        )

    @staticmethod
    def no_host() -> Self:
        return Self(DsnErrorKind.NO_HOST, String(FLAG) + ": the connection string names no host")

    @staticmethod
    def tls() -> Self:
        return Self(
            DsnErrorKind.TLS,
            String(FLAG)
            + ": the connection string asks for TLS (sslmode), which this build does not connect with; set"
            " sslmode=disable for a database on this machine's loopback",
        )

    @staticmethod
    def config(why: String) -> Self:
        return Self(DsnErrorKind.CONFIG, String(FLAG) + ": " + why)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


# --- numbers and addresses as Rust parses them --------------------------------


def _magnitude(digits: Span[UInt8, _], limit: UInt64) -> Optional[UInt64]:
    """The value of `digits` (at least one ASCII digit) when it is at most `limit`."""
    if len(digits) == 0:
        return None
    var acc = UInt64(0)
    for i in range(len(digits)):
        var b = digits[i]
        if b < 48 or b > 57:
            return None
        var d = UInt64(b - 48)
        if acc > (limit - d) // 10:
            return None
        acc = acc * 10 + d
    return Optional[UInt64](acc)


def _unsigned(text: String, limit: UInt64) -> Optional[UInt64]:
    """What Rust's `u16`, `u32` and `u64` `from_str` read (an optional `+`, then digits) when at most `limit`."""
    var b = text.as_bytes()
    if len(b) > 0 and b[0] == UInt8(ord("+")):
        return _magnitude(b[1:], limit)
    return _magnitude(b, limit)


def _is_i64(text: String) -> Bool:
    """Whether Rust's `i64::from_str` reads `text`."""
    var b = text.as_bytes()
    if len(b) > 0 and b[0] == UInt8(ord("-")):
        return Bool(_magnitude(b[1:], UInt64(1) << 63))
    if len(b) > 0 and b[0] == UInt8(ord("+")):
        return Bool(_magnitude(b[1:], (UInt64(1) << 63) - 1))
    return Bool(_magnitude(b, (UInt64(1) << 63) - 1))


def _split(text: String, sep: UInt8) -> List[String]:
    """The pieces of `text` between `sep`, as Rust's `str::split` gives them (an empty text is one empty piece)."""
    var out = List[String]()
    var b = text.as_bytes()
    var start = 0
    for i in range(len(b)):
        if b[i] == sep:
            out.append(String(text[byte=start:i]))
            start = i + 1
    out.append(String(text[byte=start : len(b)]))
    return out^


def _is_hex_group(text: String) -> Bool:
    var b = text.as_bytes()
    if len(b) < 1 or len(b) > 4:
        return False
    for i in range(len(b)):
        var c = b[i]
        var digit = c >= 48 and c <= 57
        var lower = c >= 97 and c <= 102
        var upper = c >= 65 and c <= 70
        if not (digit or lower or upper):
            return False
    return True


def _is_ipv4(text: String) -> Bool:
    """Whether Rust's `Ipv4Addr::from_str` reads `text`: four decimal parts of at most 255, none with a leading zero."""
    var parts = _split(text, UInt8(ord(".")))
    if len(parts) != 4:
        return False
    for i in range(4):
        var b = parts[i].as_bytes()
        if len(b) > 1 and b[0] == UInt8(ord("0")):
            return False
        var v = _magnitude(b, 255)
        if not v:
            return False
    return True


def _groups(text: String, last: Bool, mut count: Int) -> Bool:
    """Count the groups of one side of an IPv6 address into `count`; false when one is not one. `last` says the group
    at the end may be an IPv4 address (two groups)."""
    if len(text.as_bytes()) == 0:
        return True
    var parts = _split(text, UInt8(ord(":")))
    for i in range(len(parts)):
        if last and i == len(parts) - 1 and parts[i].find(".").or_else(-1) >= 0:
            if not _is_ipv4(parts[i]):
                return False
            count += 2
        else:
            if not _is_hex_group(parts[i]):
                return False
            count += 1
    return True


def _is_ipv6(text: String) -> Bool:
    """Whether Rust's `Ipv6Addr::from_str` reads `text`: groups of one to four hex digits, one `::` at most standing for
    at least one group, an IPv4 address as the last two groups."""
    var gap = text.find("::").or_else(-1)
    var count = 0
    if gap < 0:
        if not _groups(text, True, count):
            return False
        return count == 8
    var head = String(text[byte=0:gap])
    var tail = String(text[byte = gap + 2 : len(text.as_bytes())])
    if tail.find("::").or_else(-1) >= 0 or tail.startswith(":"):
        return False
    if not _groups(head, False, count):
        return False
    if not _groups(tail, True, count):
        return False
    return count <= 7


def _is_ip(text: String) -> Bool:
    """Whether Rust's `IpAddr::from_str` reads `text`."""
    return _is_ipv4(text) or _is_ipv6(text)


# --- the connection string ----------------------------------------------------


def _slice(p: List[Int], a: Int, b: Int) -> String:
    var out = String()
    for k in range(a, b):
        out += chr(p[k])
    return out^


def _skip_white(p: List[Int], mut i: Int):
    while i < len(p) and _is_space(p[i]):
        i += 1


struct Dsn(Copyable, Movable, Writable):
    """A connection string, read and checked. What it writes shows nothing of it: `Dsn(..)`.

    The fields are what the string said and the Rust `Dsn` keeps in its `postgres::Config`: the hosts (a path is a Unix
    socket), the `hostaddr`s, the ports, the user, the password, the database, the application name (the
    coordinator's when the string names none) and the `sslmode` (`disable` or `prefer`; `require` is refused). The four client switches
    `sslnegotiation`, `target_session_attrs`, `channel_binding` and `load_balance_hosts` are read and checked and held
    as the words the string gave (or tokio-postgres's defaults `postgres`, `any`, `prefer`, `disable`); komira's client
    has none of them. The rest of the string (the timeouts, the keepalives, `options`) is read and checked, and
    `config` sets its own over it as the Rust code does."""

    var hosts: List[String]
    var hostaddrs: List[String]
    var ports: List[UInt16]
    var user: Optional[String]
    var password: Optional[String]
    var dbname: Optional[String]
    var application_name: String
    var sslmode: String
    """The string's `sslmode`, `prefer` (the client's default) or `disable`; `config` connects without TLS in both."""
    var sslnegotiation: String
    var target_session_attrs: String
    var channel_binding: String
    var load_balance_hosts: String

    def __init__(out self):
        self.hosts = List[String]()
        self.hostaddrs = List[String]()
        self.ports = List[UInt16]()
        self.user = None
        self.password = None
        self.dbname = None
        self.application_name = String(APPLICATION)
        self.sslmode = "prefer"
        self.sslnegotiation = "postgres"
        self.target_session_attrs = "any"
        self.channel_binding = "prefer"
        self.load_balance_hosts = "disable"

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Dsn(..)")

    @staticmethod
    def read(path: String) raises DsnError -> Dsn:
        """The connection string in the file at `path`: a `DsnError` when the file breaks the secret file's rule, is
        too long, or holds no string this build connects with."""
        var bytes: List[UInt8]
        try:
            bytes = read_secret(path, String(FLAG), MAX_DSN_BYTES)
        except e:
            raise DsnError.file(e)
        if UInt64(len(bytes)) > MAX_DSN_BYTES:
            raise DsnError.too_long()
        if not _is_utf8(bytes):
            raise DsnError.malformed()
        return Dsn.parse(String(unsafe_from_utf8=Span(bytes)))

    @staticmethod
    def parse(text: String) raises DsnError -> Dsn:
        """The connection string `text`, surrounding white space dropped: a `DsnError` when it does not parse, names no
        host, or asks for TLS."""
        var points = List[Int]()
        for c in text.codepoints():
            points.append(Int(c.to_u32()))
        var lo = 0
        var hi = len(points)
        while lo < hi and _is_space(points[lo]):
            lo += 1
        while hi > lo and _is_space(points[hi - 1]):
            hi -= 1
        if lo == hi:
            raise DsnError.malformed()
        var p = List[Int]()
        for k in range(lo, hi):
            if points[k] == 10:
                raise DsnError.malformed()
            p.append(points[k])
        var dsn = Dsn()
        dsn._keywords(p)
        if len(dsn.hosts) == 0:
            raise DsnError.no_host()
        if dsn.sslmode == "require":
            raise DsnError.tls()
        return dsn^

    def _keywords(mut self, p: List[Int]) raises DsnError:
        """Read the `key = value` pairs of `p` as tokio-postgres's parser does."""
        var n = len(p)
        var i = 0
        while True:
            _skip_white(p, i)
            var start = i
            while i < n and not _is_space(p[i]) and p[i] != 61:
                i += 1
            if i == start:
                return
            var key = _slice(p, start, i)
            _skip_white(p, i)
            if i >= n or p[i] != 61:
                raise DsnError.malformed()
            i += 1
            _skip_white(p, i)
            var value = String()
            if i < n and p[i] == 39:
                i += 1
                var closed = False
                while i < n:
                    var c = p[i]
                    i += 1
                    if c == 39:
                        closed = True
                        break
                    if c == 92:
                        if i < n:
                            value += chr(p[i])
                            i += 1
                    else:
                        value += chr(c)
                if not closed:
                    raise DsnError.malformed()
            else:
                while i < n and not _is_space(p[i]):
                    var c = p[i]
                    i += 1
                    if c == 92:
                        if i < n:
                            value += chr(p[i])
                            i += 1
                    else:
                        value += chr(c)
                if len(value.as_bytes()) == 0:
                    raise DsnError.malformed()
            self._param(key, value)

    def _param(mut self, key: String, value: String) raises DsnError:
        """Take one `key = value` of the string as tokio-postgres's `Config::param` does."""
        if key == "user":
            self.user = Optional[String](value.copy())
        elif key == "password":
            self.password = Optional[String](value.copy())
        elif key == "dbname":
            self.dbname = Optional[String](value.copy())
        elif key == "options":
            pass  # Read and dropped: `config` sets the options.
        elif key == "application_name":
            self.application_name = value.copy()
        elif key == "sslmode":
            if value != "disable" and value != "prefer" and value != "require":
                raise DsnError.malformed()
            self.sslmode = value.copy()
        elif key == "sslnegotiation":
            if value != "postgres" and value != "direct":
                raise DsnError.malformed()
            self.sslnegotiation = value.copy()
        elif key == "host":
            var hosts = _split(value, UInt8(ord(",")))
            for i in range(len(hosts)):
                self.hosts.append(hosts[i].copy())
        elif key == "hostaddr":
            var addrs = _split(value, UInt8(ord(",")))
            for i in range(len(addrs)):
                if not _is_ip(addrs[i]):
                    raise DsnError.malformed()
                self.hostaddrs.append(addrs[i].copy())
        elif key == "port":
            var ports = _split(value, UInt8(ord(",")))
            for i in range(len(ports)):
                if len(ports[i].as_bytes()) == 0:
                    self.ports.append(UInt16(_DEFAULT_PORT))
                else:
                    var port = _unsigned(ports[i], 65535)
                    if not port:
                        raise DsnError.malformed()
                    self.ports.append(UInt16(port.value()))
        elif key == "connect_timeout" or key == "tcp_user_timeout" or key == "keepalives_idle" or key == "keepalives_interval":
            if not _is_i64(value):
                raise DsnError.malformed()
        elif key == "keepalives":
            if not _unsigned(value, UInt64(0xFFFFFFFFFFFFFFFF)):
                raise DsnError.malformed()
        elif key == "keepalives_retries":
            if not _unsigned(value, 4294967295):
                raise DsnError.malformed()
        elif key == "target_session_attrs":
            if value != "any" and value != "read-write" and value != "read-only":
                raise DsnError.malformed()
            self.target_session_attrs = value.copy()
        elif key == "channel_binding":
            if value != "disable" and value != "prefer" and value != "require":
                raise DsnError.malformed()
            self.channel_binding = value.copy()
        elif key == "load_balance_hosts":
            if value != "disable" and value != "random":
                raise DsnError.malformed()
            self.load_balance_hosts = value.copy()
        else:
            raise DsnError.malformed()

    def host_count(self) -> Int:
        """How many hosts the string names for a connect: the larger of its `host`s and its `hostaddr`s."""
        if len(self.hostaddrs) > len(self.hosts):
            return len(self.hostaddrs)
        return len(self.hosts)

    def waits(self, timeouts: Timeouts) -> SessionWaits:
        """The waits `config` sets that komira's `PgConfig` has no field for."""
        return SessionWaits(timeouts)

    def config(self, timeouts: Timeouts) raises DsnError -> PgConfig:
        """The client's configuration for the first host, with the bounded waits of `timeouts` set over the string's:
        `config_at(0, timeouts)`."""
        return self.config_at(0, timeouts)

    def config_at(self, index: Int, timeouts: Timeouts) raises DsnError -> PgConfig:
        """The client's configuration for host number `index` of the string, TLS off, with the statement and lock
        timeouts of `timeouts` as session options (the connect timeout, TCP user timeout, keepalives and idle in
        transaction timeout are `waits`). The address dialled is the `hostaddr` of that position when the string has
        one, else its host; the port is that position's, else the first, else 5432; the database is the string's,
        else the user's.

        A `DsnError` of kind `CONFIG`: the counts of hosts and `hostaddr`s differ, the ports are neither one nor as many
        as the hosts, `index` names no host, the address is a Unix socket (komira's client dials TCP), or the string
        names no user (tokio-postgres takes the process's user name; this port reads no environment)."""
        if len(self.hosts) > 0 and len(self.hostaddrs) > 0 and len(self.hosts) != len(self.hostaddrs):
            raise DsnError.config(
                "invalid configuration: number of hosts ("
                + String(len(self.hosts))
                + ") is different from number of hostaddrs ("
                + String(len(self.hostaddrs))
                + ")"
            )
        var count = self.host_count()
        if len(self.ports) > 1 and len(self.ports) != count:
            raise DsnError.config("invalid configuration: invalid number of ports")
        if index < 0 or index >= count:
            raise DsnError.config("invalid configuration: the connection string has no host number " + String(index))
        var address: String
        if index < len(self.hostaddrs):
            address = self.hostaddrs[index].copy()
        else:
            address = self.hosts[index].copy()
            if address.startswith("/"):
                raise DsnError.config("the host is a Unix socket path, which this build does not connect to")
        var port = UInt16(_DEFAULT_PORT)
        if index < len(self.ports):
            port = self.ports[index]
        elif len(self.ports) > 0:
            port = self.ports[0]
        if not self.user:
            raise DsnError.config("the connection string names no user")
        var user = self.user.value().copy()
        var database = user.copy()
        if self.dbname:
            database = self.dbname.value().copy()
        var password = String()
        if self.password:
            password = self.password.value().copy()
        var config = PgConfig(address^, port, user^, password^, database^)
        config.tls = PgTlsMode.disable()
        config.session.application_name = Optional[String](self.application_name.copy())
        config.session.statement_timeout_ms = Optional[UInt32](UInt32(timeouts.statement))
        config.session.lock_timeout_ms = Optional[UInt32](UInt32(timeouts.lock))
        return config^

    def named(self, name: String) -> Dsn:
        """The same string with its application name set to `name`: what a test finds the sessions of one coordinator
        by."""
        var out = self.copy()
        out.application_name = name.copy()
        return out^
