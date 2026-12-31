# =============================================================================
# test_dsn.mojo -- the connection string of `--database-dsn-file`: what it may
# say, what it is refused for (each refusal word for word), the secret-file rule
# on real files, and the configuration a session is made from.
# =============================================================================
#
# The port of the five tests of crates/hostkeeper-coordinator/src/store/postgres/
# dsn_tests.rs (`a_dsn_with_sslmode_require_is_refused`,
# `a_dsn_that_is_not_one_connection_string_is_refused_by_name`,
# `a_dsn_file_others_can_read_is_refused`,
# `a_dsn_shows_nothing_of_itself_and_names_the_application`,
# `the_config_of_a_session_carries_the_bounded_waits`), each asserting what the
# Rust one asserts, with these differences: the configuration is komira's
# `PgConfig` (the fields it has are asserted on it, the rest on `Dsn.waits`);
# the tests after those five cover what the Rust code gets from tokio-postgres's
# parser (quoting, host lists, numbers, addresses) and the `CONFIG` refusals of
# `config_at`. Each test that makes files makes them in a fresh `mkdtemp`
# directory and removes them at its end.
# =============================================================================

from std.os import remove, rmdir
from std.tempfile import mkdtemp
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, fchmodat, symlinkat

from hostkeeper_coordinator_store.dsn import (
    APPLICATION,
    FLAG,
    MAX_DSN_BYTES,
    TIMEOUTS,
    Dsn,
    DsnError,
    DsnErrorKind,
    SessionWaits,
    Timeouts,
)

comptime PASSWORD: StaticString = "s3cret-text"
comptime MALFORMED: StaticString = "--database-dsn-file: it does not hold one libpq connection string in keyword form"
comptime TLS: StaticString = (
    "--database-dsn-file: the connection string asks for TLS (sslmode), which this build does not connect with; set"
    " sslmode=disable for a database on this machine's loopback"
)


def _refused(text: String) raises -> DsnError:
    """The refusal `Dsn.parse` answers for `text`; raises when it is taken."""
    var err = Optional[DsnError]()
    try:
        _ = Dsn.parse(text)
    except e:
        err = Optional[DsnError](e.copy())
    if not err:
        raise Error("taken as a connection string: " + text)
    return err.take()


def _refused_read(path: String) raises -> DsnError:
    """The refusal `Dsn`'s `read` answers for the file at `path`; raises when it is read."""
    var err = Optional[DsnError]()
    try:
        _ = Dsn.read(path)
    except e:
        err = Optional[DsnError](e.copy())
    if not err:
        raise Error("read as a connection string file")
    return err.take()


def _refused_config(dsn: Dsn, index: Int) raises -> DsnError:
    """The refusal `Dsn.config_at` answers; raises when it makes a configuration."""
    var err = Optional[DsnError]()
    try:
        _ = dsn.config_at(index, TIMEOUTS)
    except e:
        err = Optional[DsnError](e.copy())
    if not err:
        raise Error("made a configuration")
    return err.take()


def _file(dir: String, name: String, bytes: Span[UInt8, _], mode: Int) raises -> String:
    """The file `name` of `dir` holding `bytes`, of mode `mode`."""
    var path = dir + "/" + name
    with open(path, "w") as f:
        f.write_bytes(bytes)
    fchmodat(at_cwd(), path, mode)
    return path


def _text_file(dir: String, name: String, text: String, mode: Int) raises -> String:
    return _file(dir, name, text.as_bytes(), mode)


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def test_a_dsn_with_sslmode_require_is_refused() raises:
    # Proves: a connection string that asks for TLS (`require`) is refused with
    # the one text that names the flag and says how to connect without it; the
    # client reads no other mode that asks for TLS (`verify-ca`, `verify-full`),
    # so those are refused as unreadable; the modes that allow a connection
    # without TLS (`disable`, `prefer`, none) are taken.
    # Catches: a build that quietly downgrades a string that asked for TLS, or
    # that refuses the client's own default.
    var err = _refused("host=db sslmode=require")
    assert_true(err.kind == DsnErrorKind.TLS)
    assert_equal(String(err), String(TLS))
    for mode in ["verify-ca", "verify-full"]:
        var unread = _refused("host=db sslmode=" + String(mode))
        assert_true(unread.kind == DsnErrorKind.MALFORMED, "sslmode=" + String(mode))
    for text in ["host=db sslmode=disable", "host=db sslmode=prefer", "host=db"]:
        _ = Dsn.parse(String(text))
    assert_equal(Dsn.parse("host=db sslmode=disable").sslmode, "disable")
    assert_equal(Dsn.parse("host=db sslmode=prefer").sslmode, "prefer")
    assert_equal(Dsn.parse("host=db").sslmode, "prefer")


def test_a_dsn_that_is_not_one_connection_string_is_refused_by_name() raises:
    # Proves: a string is refused when it is empty, spans lines, does not parse,
    # or names no host, each with a text that names the flag, and an accepted
    # string is trimmed.
    # Catches: a text that shows the string, or a string with no host that
    # reaches a connect.
    var cases = List[String]()
    cases.append("   \n ")
    cases.append("host=db\nport=5432")
    cases.append("host=db port=notanumber")
    for i in range(len(cases)):
        var err = _refused(cases[i])
        assert_true(err.kind == DsnErrorKind.MALFORMED)
        assert_equal(String(err), String(MALFORMED), cases[i])
    var no_host = _refused("dbname=x")
    assert_true(no_host.kind == DsnErrorKind.NO_HOST)
    assert_equal(String(no_host), "--database-dsn-file: the connection string names no host")
    _ = Dsn.parse("  host=db  \n")


def test_a_dsn_file_others_can_read_is_refused() raises:
    # Proves: a file others can read, a link, a missing file, a file over 4096
    # bytes, one that is not UTF-8 and an empty one are each refused with a text
    # that names the flag and the rule and shows neither the path nor the
    # password; a file of mode 0600 or 0400 is read.
    # Catches: a secret file read with the wrong mode, followed through a link,
    # or an error that leaks where the file is or what it holds.
    var dir = mkdtemp()
    var good = "host=db user=u password=" + String(PASSWORD)
    var open_file = _text_file(dir, "open", good, 0o644)
    var wide = _refused_read(open_file)
    assert_true(wide.kind == DsnErrorKind.FILE)
    assert_equal(String(wide), "--database-dsn-file: its mode must be 0600 or 0400")

    var ok = _text_file(dir, "ok", good, 0o600)
    _ = Dsn.read(ok)
    var read_only = _text_file(dir, "ro", good, 0o400)
    _ = Dsn.read(read_only)
    var read = Dsn.read(ok)
    assert_equal(read.user.value(), "u")

    var link = dir + "/link"
    symlinkat(ok, at_cwd(), link)
    var long = _text_file(dir, "long", "host=db password=" + _repeat("x", 5000), 0o600)
    var binary_bytes: List[UInt8] = [0xFF, 0xFE, 0x00]
    var binary = _file(dir, "binary", Span(binary_bytes), 0o600)
    var empty = _text_file(dir, "empty", "", 0o600)
    var missing = dir + "/missing"
    var paths = List[String]()
    paths.append(link.copy())
    paths.append(missing.copy())
    paths.append(long.copy())
    paths.append(binary.copy())
    paths.append(empty.copy())
    var want: List[String] = [
        "--database-dsn-file: filesystem loop or indirection limit (e.g. symlink loop)",
        "--database-dsn-file: entity not found",
        "--database-dsn-file: it holds more than 4096 bytes",
        String(MALFORMED),
        String(MALFORMED),
    ]
    var kinds: List[DsnErrorKind] = [
        DsnErrorKind.FILE, DsnErrorKind.FILE, DsnErrorKind.TOO_LONG, DsnErrorKind.MALFORMED, DsnErrorKind.MALFORMED
    ]
    for i in range(len(paths)):
        var err = _refused_read(paths[i])
        assert_true(err.kind == kinds[i], want[i])
        assert_equal(String(err), want[i])
        assert_equal(String(err).find(dir).or_else(-1), -1, "path in " + String(err))
        assert_equal(String(err).find(String(PASSWORD)).or_else(-1), -1, "password in " + String(err))
    assert_equal(MAX_DSN_BYTES, 4096)
    var names: List[String] = ["open", "ok", "ro", "link", "long", "binary", "empty"]
    for i in range(len(names)):
        remove(dir + "/" + names[i])
    rmdir(dir)


def test_a_dsn_shows_nothing_of_itself_and_names_the_application() raises:
    # Proves: the text of a connection string shows nothing of it, and an
    # application name the string names is kept while one it does not is the
    # coordinator's.
    # Catches: a password in a log line, and an application name that overrides
    # the operator's.
    var dsn = Dsn.parse("host=db user=u password=" + String(PASSWORD))
    assert_equal(String(dsn), "Dsn(..)")
    assert_equal(dsn.config(TIMEOUTS).session.application_name.value(), String(APPLICATION))
    var named = Dsn.parse("host=db user=u application_name=mine")
    assert_equal(named.config(TIMEOUTS).session.application_name.value(), "mine")
    assert_equal(named.named("theirs").config(TIMEOUTS).session.application_name.value(), "theirs")
    assert_equal(String(APPLICATION), "hostkeeper-coordinator")
    assert_equal(String(FLAG), "--database-dsn-file")


def test_the_config_of_a_session_carries_the_bounded_waits() raises:
    # Proves: the configuration for a session carries the bounded waits over
    # whatever the string says: the statement and lock timeouts as komira's
    # session options, TLS off; and `waits` holds what komira has no field for:
    # connect timeout, TCP user timeout, keepalives, the idle in transaction
    # timeout and the options text tokio-postgres sent.
    # Catches: a session that can wait forever on a stalled database.
    var dsn = Dsn.parse("host=db user=u connect_timeout=99 keepalives=0 keepalives_idle=77 options=-c")
    var timeouts = Timeouts(connect=2000, statement=4500, lock=1500, tcp=7000)
    var config = dsn.config(timeouts)
    assert_equal(config.session.statement_timeout_ms.value(), UInt32(4500))
    assert_equal(config.session.lock_timeout_ms.value(), UInt32(1500))
    assert_equal(config.tls.name(), "disable")
    var waits = dsn.waits(timeouts)
    assert_equal(waits.connect_timeout_ms, 2000)
    assert_equal(waits.tcp_user_timeout_ms, 7000)
    assert_true(waits.keepalives)
    assert_equal(waits.keepalives_idle_ms, 7000)
    assert_equal(waits.keepalives_interval_ms, 1000)
    assert_equal(waits.keepalives_retries, 3)
    assert_equal(waits.idle_in_transaction_timeout_ms, 4500)
    assert_equal(
        waits.options, "-c statement_timeout=4500 -c lock_timeout=1500 -c idle_in_transaction_session_timeout=4500"
    )
    # The coordinator's own waits, as the Rust constant gives them.
    assert_true(TIMEOUTS == Timeouts(connect=5000, statement=5000, lock=3000, tcp=5000))
    assert_true(TIMEOUTS != timeouts)
    assert_true(SessionWaits(TIMEOUTS) == dsn.waits(TIMEOUTS))
    assert_true(SessionWaits(TIMEOUTS) != waits)


def test_a_session_is_made_from_the_fields_of_the_string() raises:
    # Proves: the host, port, user, password and database of the string are those
    # of the configuration; a database the string does not name is the user's; a
    # password it does not name is empty.
    # Catches: a field mapped to another, or a database that is not the user's
    # when none is named.
    var config = Dsn.parse("host=db.example port=6543 user=ana password=pw dbname=hk").config(TIMEOUTS)
    assert_equal(config.host, "db.example")
    assert_equal(config.port, UInt16(6543))
    assert_equal(config.user, "ana")
    assert_equal(config.password, "pw")
    assert_equal(config.database, "hk")
    var bare = Dsn.parse("host=127.0.0.1 user=ana").config(TIMEOUTS)
    assert_equal(bare.port, UInt16(5432))
    assert_equal(bare.password, "")
    assert_equal(bare.database, "ana")


def test_the_keyword_form_reads_as_tokio_postgres_reads_it() raises:
    # Proves: pairs are split by white space (around the `=` too), a value is
    # bare with a backslash taking the next character, or in single quotes
    # (spaces, an escaped quote and an empty value allowed), a later value of
    # one key replaces an earlier, a pair with no key ends the string, and the
    # `host` of a quoted value may hold a comma list.
    # Catches: a password with a space or a quote cut short, and a string that
    # reads past a missing key.
    var dsn = Dsn.parse("host = db  user='a b'\tpassword=p\\ q\\'r dbname='it\\'s' user=last")
    assert_equal(dsn.hosts[0], "db")
    assert_equal(dsn.user.value(), "last")
    assert_equal(dsn.password.value(), "p q'r")
    assert_equal(dsn.dbname.value(), "it's")
    assert_equal(Dsn.parse("host=db password=''").password.value(), "")
    assert_equal(Dsn.parse("host=db password=x\\").password.value(), "x")
    var stopped = Dsn.parse("host=db =ignored user=u")
    assert_false(Bool(stopped.user))
    var no_host = _refused("=x host=db")
    assert_true(no_host.kind == DsnErrorKind.NO_HOST)
    assert_equal(Dsn.parse("host='é-ü'").hosts[0], "é-ü")
    var unread = List[String]()
    unread.append("host")  # a key with no `=`
    unread.append("host =")  # no value
    unread.append("host=db user=")  # an empty bare value
    unread.append("host=db password='open")  # an unterminated quote
    unread.append("host=db password='open\\")  # a quote ended by a backslash
    unread.append("host=db unknown=1")  # a key the client does not know
    unread.append("postgres://db.example/x")  # a URL
    for i in range(len(unread)):
        var err = _refused(unread[i])
        assert_true(err.kind == DsnErrorKind.MALFORMED)
        assert_equal(String(err), String(MALFORMED))


def test_hosts_ports_and_addresses_are_read_as_lists() raises:
    # Proves: `host`, `hostaddr` and `port` take comma lists and add up across
    # repeats, an empty port is 5432, a port is a `u16` (a `+` allowed), a
    # `hostaddr` is an IPv4 or IPv6 address, and a host that is a path is kept as
    # the Unix socket it names.
    # Catches: a list read as one host, a port past 65535 taken, and a hostaddr
    # that is not an address taken.
    var dsn = Dsn.parse("host=a,b host=/run/pg port=,+7 hostaddr=127.0.0.1,::1,2001:db8::1")
    assert_equal(len(dsn.hosts), 3)
    assert_equal(dsn.hosts[1], "b")
    assert_equal(dsn.hosts[2], "/run/pg")
    assert_equal(len(dsn.hostaddrs), 3)
    assert_equal(dsn.ports[0], UInt16(5432))
    assert_equal(dsn.ports[1], UInt16(7))
    assert_equal(dsn.host_count(), 3)
    assert_equal(Dsn.parse("host=a port=65535").ports[0], UInt16(65535))
    var bad_ports: List[String] = ["65536", "-1", "+", "x", "1.5", "99999999999999999999"]
    for i in range(len(bad_ports)):
        assert_true(_refused("host=a port=" + bad_ports[i]).kind == DsnErrorKind.MALFORMED, bad_ports[i])
    var good_addrs: List[String] = [
        "0.0.0.0",
        "255.255.255.255",
        "198.51.100.3",
        "::",
        "::1",
        "1::",
        "1:2:3:4:5:6:7:8",
        "1:2:3:4:5:6::",
        "1:2:3:4:5:6:7::",
        "FE80::1",
        "::ffff:127.0.0.1",
        "1:2:3:4:5:6:192.0.2.4",
    ]
    for i in range(len(good_addrs)):
        _ = Dsn.parse("host=a hostaddr=" + good_addrs[i])
    var bad_addrs: List[String] = [
        "",
        "db",
        "1.2.3",
        "192.0.2.4.5",
        "256.0.2.1",
        "192.0.02.1",
        "1.2.3.-4",
        "1..3.4",
        "1:2:3:4:5:6:7",
        "1:2:3:4:5:6:7:8:9",
        "1::2::3",
        ":::",
        ":1::",
        "1:::2",
        "12345::",
        "g::",
        "1:2:3:4:5:6:7:8::",
        "::1.2.3",
        "192.0.2.4::",
    ]
    for i in range(len(bad_addrs)):
        var text = "host=a hostaddr='" + bad_addrs[i] + "'"
        assert_true(_refused(text).kind == DsnErrorKind.MALFORMED, text)


def test_the_numbers_of_the_string_are_checked_as_rust_reads_them() raises:
    # Proves: the timeouts and keepalive settings of the string are read as Rust
    # reads them (`i64`, `u64` and `u32`) and a value that is not one is
    # refused, though `config` sets its own over them; `sslnegotiation`,
    # `target_session_attrs`, `channel_binding` and `load_balance_hosts` take
    # their words and are kept, and any other word is refused.
    # Catches: a setting that is ignored unread, and a word the client refuses
    # that is taken.
    var fine: List[String] = [
        "connect_timeout=-5",
        "connect_timeout=+5",
        "tcp_user_timeout=0",
        "keepalives_idle=-9223372036854775808",
        "keepalives_interval=9223372036854775807",
        "keepalives=18446744073709551615",
        "keepalives=+1",
        "keepalives_retries=4294967295",
        "options='-c work_mem=1MB'",
        "sslnegotiation=direct",
        "target_session_attrs=read-write",
        "target_session_attrs=read-only",
        "target_session_attrs=any",
        "channel_binding=require",
        "channel_binding=disable",
        "load_balance_hosts=random",
    ]
    for i in range(len(fine)):
        _ = Dsn.parse("host=a " + fine[i])
    var unread: List[String] = [
        "connect_timeout=5x",
        "connect_timeout=''",
        "connect_timeout=-",
        "tcp_user_timeout=9223372036854775808",
        "keepalives_idle=-9223372036854775809",
        "keepalives_interval=+9223372036854775808",
        "keepalives=-1",
        "keepalives=18446744073709551616",
        "keepalives_retries=-1",
        "keepalives_retries=4294967296",
        "sslnegotiation=tls",
        "target_session_attrs=primary",
        "channel_binding=always",
        "load_balance_hosts=first",
        "sslmode=allow",
    ]
    for i in range(len(unread)):
        var text = "host=a " + unread[i]
        assert_true(_refused(text).kind == DsnErrorKind.MALFORMED, text)
    var kept = Dsn.parse(
        "host=a sslnegotiation=direct target_session_attrs=read-only channel_binding=require load_balance_hosts=random"
    )
    assert_equal(kept.sslnegotiation, "direct")
    assert_equal(kept.target_session_attrs, "read-only")
    assert_equal(kept.channel_binding, "require")
    assert_equal(kept.load_balance_hosts, "random")
    var plain = Dsn.parse("host=a")
    assert_equal(plain.sslnegotiation, "postgres")
    assert_equal(plain.target_session_attrs, "any")
    assert_equal(plain.channel_binding, "prefer")
    assert_equal(plain.load_balance_hosts, "disable")


def test_a_string_that_makes_no_configuration_is_refused_by_name() raises:
    # Proves: `config_at` refuses, with a text that names the flag, a string with
    # no user, hosts and hostaddrs that differ in number, ports that are neither
    # one nor as many as the hosts, a host number the string does not have, and
    # a Unix socket host; and it picks the address (a hostaddr over its host) and
    # the port (that position's, else the first, else 5432) of the host asked for.
    # Catches: a connect to the wrong host or port, and a missing user that
    # reaches the server as an empty name.
    var no_user = _refused_config(Dsn.parse("host=db"), 0)
    assert_true(no_user.kind == DsnErrorKind.CONFIG)
    assert_equal(String(no_user), "--database-dsn-file: the connection string names no user")
    var counts = _refused_config(Dsn.parse("host=a,b hostaddr=127.0.0.1 user=u"), 0)
    assert_equal(
        String(counts),
        "--database-dsn-file: invalid configuration: number of hosts (2) is different from number of hostaddrs (1)",
    )
    var ports = _refused_config(Dsn.parse("host=a,b,c port=1,2 user=u"), 0)
    assert_equal(String(ports), "--database-dsn-file: invalid configuration: invalid number of ports")
    var past = Dsn.parse("host=a user=u")
    assert_equal(
        String(_refused_config(past, 1)),
        "--database-dsn-file: invalid configuration: the connection string has no host number 1",
    )
    assert_equal(
        String(_refused_config(past, -1)),
        "--database-dsn-file: invalid configuration: the connection string has no host number -1",
    )
    var socket = Dsn.parse("host=/run/pg user=u")
    assert_equal(
        String(_refused_config(socket, 0)),
        "--database-dsn-file: the host is a Unix socket path, which this build does not connect to",
    )

    var two = Dsn.parse("host=a,b port=1,2 user=u")
    assert_equal(two.config_at(0, TIMEOUTS).host, "a")
    assert_equal(two.config_at(1, TIMEOUTS).host, "b")
    assert_equal(two.config_at(1, TIMEOUTS).port, UInt16(2))
    var shared = Dsn.parse("host=a,b port=9 user=u")
    assert_equal(shared.config_at(1, TIMEOUTS).port, UInt16(9))
    var addressed = Dsn.parse("host=/run/pg,b hostaddr=127.0.0.1,::1 user=u")
    assert_equal(addressed.config_at(0, TIMEOUTS).host, "127.0.0.1")
    assert_equal(addressed.config_at(1, TIMEOUTS).host, "::1")
    assert_equal(addressed.host_count(), 2)
    # `hostaddr` alone names no host: the Rust `get_hosts` is empty.
    assert_true(_refused("hostaddr=127.0.0.1").kind == DsnErrorKind.NO_HOST)
    assert_true(DsnError.malformed() != DsnError.no_host())
    assert_true(DsnError.malformed() == DsnError.malformed())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
