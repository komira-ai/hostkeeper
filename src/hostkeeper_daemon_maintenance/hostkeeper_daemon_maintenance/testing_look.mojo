# =============================================================================
# testing_look.mojo -- what the DM tests share beside the collectors: scratch directories, files, the log, own packages, the
# equality of generated messages and small makers.
# =============================================================================
#
# A scratch directory and the files of a fake host root (`scratch`, `put`, `put_empty`, `mkdir`: the `Scratch` of
# hostkeeper_testkit and the fixture writes of the Rust tests), `RecordingLog` (the `RecordingLog` of hostkeeper_link::testing,
# over `Notes`), `FixedOwn` (the `Own` of maintenance_facts_tests.rs), `START`, the equality of the generated messages
# (`report_eq`, `section_eq`, `due_eq`, `host_eq`, `mac_eq` and `describe`: the generated structs have no `__eq__`, so two
# messages are equal when `encode_proto` gives the same bytes, which is presence-sensitive: `host = None` and
# `host = Some(default)` differ, as the Rust `PartialEq` does) and small makers. Nothing here sleeps or reads a clock. A
# scratch directory is `name` below komira's `test_tmpdir()`, emptied when made, never a literal path (T12); a test names it
# after itself.
#
# Beyond the list the API gave: `expect_report` (a report equal to another, or a failure that describes both) and `repeat`
# (a text repeated, the Rust `"x".repeat(n)`); both are test support only.
# =============================================================================

from std.testing import assert_true

from runtime_paths import test_tmpdir
from proto_codec import Serializable, encode_proto

from hostkeeper_steps._sys import IoError, join, mkdir_p, write_atomic
from hostkeeper_steps.fakes import Notes, scratch as make_scratch

from hostkeeper_proto.agent_maintenance import (
    CommandLineToolsState,
    DueItem,
    FileVaultState,
    InstalledXcode,
    MacUpdateFacts,
    MaintenanceHost,
    MaintenanceReport,
    UpdateAccountState,
)

from hostkeeper_daemon_maintenance.collect import Section
from hostkeeper_daemon_maintenance.collect_proto import new_host
from hostkeeper_daemon_maintenance.look_ports import MaintenanceLog
from hostkeeper_daemon_maintenance.own import OwnPackages
from hostkeeper_daemon_maintenance.texts import name_set


comptime START: UInt64 = 2_000_000_000
"""The second the fake clock starts at."""


def scratch(name: String) raises IoError -> String:
    """A new empty directory `name` below the test's temporary directory (what an earlier run left is removed)."""
    var base: String
    try:
        base = test_tmpdir()
    except e:
        raise IoError.own(IoError.OTHER, String(e))
    return make_scratch(base, name)


def _below(root: String, path: String) -> String:
    """The host path `path` under `root`: leading slashes of `path` are dropped."""
    var rest = path.copy()
    while rest.startswith("/"):
        var tail = String(rest[byte=1:])
        rest = tail^
    return join(root, rest)


def _parent(full: String) -> String:
    """The directory part of `full` (the text before its last slash)."""
    var cut = full.rfind("/").or_else(-1)
    if cut <= 0:
        return String("/")
    return String(full[byte=0:cut])


def _leaf(full: String) -> String:
    """The last part of `full`."""
    var cut = full.rfind("/").or_else(-1)
    return String(full[byte = cut + 1 :])


def put(root: String, path: String, text: String) raises IoError:
    """The file `path` (a host path such as `/etc/os-release`) under `root` with `text`, its parents made."""
    var full = _below(root, path)
    var dir = _parent(full)
    mkdir_p(dir)
    write_atomic(dir, _leaf(full), text.as_bytes())


def put_empty(root: String, path: String) raises IoError:
    """The same file, empty."""
    put(root, path, "")


def mkdir(root: String, path: String) raises IoError:
    """The directory `path` under `root`, its parents made."""
    mkdir_p(_below(root, path))


def repeat(text: String, count: Int) -> String:
    """`text` written `count` times."""
    var out = String()
    for _ in range(count):
        out += text
    return out^


struct RecordingLog(MaintenanceLog, Copyable, Movable):
    """The log of a test: every line kept, in order. A handle: its copies share the lines."""

    var _notes: Notes

    def __init__(out self):
        self._notes = Notes()

    def line(self, text: String):
        self._notes.add(text)

    def lines(self) -> List[String]:
        """Every line, in order."""
        return self._notes.lines()


struct FixedOwn(OwnPackages, Copyable, Movable):
    """The own packages of a test: the names given, or a given failure."""

    var _names: List[String]
    var _error: Optional[String]

    def __init__(out self, var names: List[String], var error: Optional[String]):
        self._names = names^
        self._error = error^

    @staticmethod
    def of(names: List[String]) -> Self:
        """These names (as a byte-sorted set); reading them never fails."""
        return Self(name_set(names), None)

    @staticmethod
    def none() -> Self:
        """No package of hostkeeper's own."""
        return Self(List[String](), None)

    @staticmethod
    def failing(why: String) -> Self:
        """Own packages whose `names` raises `why`."""
        return Self(List[String](), Optional[String](why.copy()))

    def names(self) raises String -> List[String]:
        if self._error:
            raise self._error.value().copy()
        return self._names.copy()


def proto_eq[T: Serializable](a: T, b: T) raises -> Bool:
    """Whether the two messages encode to the same bytes: presence-sensitive."""
    return encode_proto(a) == encode_proto(b)


def report_eq(a: MaintenanceReport, b: MaintenanceReport) raises -> Bool:
    return proto_eq(a, b)


def due_eq(a: DueItem, b: DueItem) raises -> Bool:
    return proto_eq(a, b)


def dues_eq(a: List[DueItem], b: List[DueItem]) raises -> Bool:
    """Same length and each pair equal."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if not due_eq(a[i], b[i]):
            return False
    return True


def host_eq(a: MaintenanceHost, b: MaintenanceHost) raises -> Bool:
    return proto_eq(a, b)


def mac_eq(a: Optional[MacUpdateFacts], b: Optional[MacUpdateFacts]) raises -> Bool:
    """Both absent, or both present and equal."""
    if not a and not b:
        return True
    if not a or not b:
        return False
    return proto_eq(a.value(), b.value())


def _xcodes_eq(a: List[InstalledXcode], b: List[InstalledXcode]) raises -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if not proto_eq(a[i], b[i]):
            return False
    return True


def section_eq(a: Section, b: Section) raises -> Bool:
    """Host, Xcodes, Mac facts, due items and unparsed count all equal."""
    if not host_eq(a.host, b.host):
        return False
    if not _xcodes_eq(a.xcodes, b.xcodes):
        return False
    if not mac_eq(a.mac, b.mac):
        return False
    if not dues_eq(a.due, b.due):
        return False
    return a.unparsed == b.unparsed


def _flag(value: Bool) -> String:
    if value:
        return String("true")
    return String("false")


def describe_due(item: DueItem) -> String:
    """`<kind> <from>-><to> <label> sec=<bool> reboot=<bool>`, the kind by its proto name."""
    return (
        item.kind.json_name()
        + " "
        + item.from_
        + "->"
        + item.to
        + " "
        + item.label
        + " sec="
        + _flag(item.security)
        + " reboot="
        + _flag(item.needs_reboot)
    )


def describe_host(host: MaintenanceHost) -> String:
    """Every text of the host, named."""
    return (
        "os="
        + host.os_name
        + " "
        + host.os_version
        + " build="
        + host.os_build
        + " serial="
        + host.hardware_serial
        + " running="
        + host.running_kernel
        + " newest="
        + host.newest_kernel
        + " boot_id="
        + host.boot_id
        + " boot_unix="
        + String(host.boot_unix)
    )


def describe(report: MaintenanceReport) -> String:
    """The fields of a report that the look sets, for a failure message."""
    var text = (
        "looked_unix="
        + String(report.looked_unix)
        + ' look_failed="'
        + report.look_failed
        + '" unparsed='
        + String(report.unparsed_lines)
        + " due_left_out="
        + String(report.due_left_out)
        + " host="
    )
    if report.host:
        text += describe_host(report.host.value())
    else:
        text += "none"
    text += " due=["
    for i in range(len(report.due)):
        if i > 0:
            text += "; "
        text += describe_due(report.due[i])
    text += "] mac="
    if report.mac:
        text += "present"
    else:
        text += "absent"
    return text^


def expect_report(actual: MaintenanceReport, expected: MaintenanceReport) raises:
    """Fails, describing both reports, when they are not equal."""
    assert_true(report_eq(actual, expected), "report " + describe(actual) + ", expected " + describe(expected))


def due_section(var items: List[DueItem]) -> Section:
    """A section with only these due items."""
    return Section(new_host(), List[InstalledXcode](), None, items^, 0)


def mac_section(var mac: Optional[MacUpdateFacts]) -> Section:
    """A section with only these Mac facts."""
    return Section(new_host(), List[InstalledXcode](), mac^, List[DueItem](), 0)


def new_account(admin: Bool) -> UpdateAccountState:
    """An update account that is present, has a secure token and is hidden, and is an admin as told."""
    return UpdateAccountState(True, admin, True, True)


def new_tools(receipt: Bool = False, files: Bool = False, version: String = "") -> CommandLineToolsState:
    return CommandLineToolsState(receipt, files, version)


def mac_facts(
    filevault: Int = 0,
    authrestart_supported: Bool = False,
    data_free_bytes: Optional[UInt64] = None,
    var update_account: Optional[UpdateAccountState] = None,
    var command_line_tools: Optional[CommandLineToolsState] = None,
    var mdm_conflicts: List[String] = List[String](),
) -> MacUpdateFacts:
    """Mac facts; `filevault` is the `FileVaultState` number (0 unspecified, 1 off, 2 on)."""
    return MacUpdateFacts(
        FileVaultState(filevault),
        authrestart_supported,
        data_free_bytes,
        update_account^,
        command_line_tools^,
        mdm_conflicts^,
    )


def labels_of(report: MaintenanceReport) -> List[String]:
    """The label of each due item, in order."""
    var out = List[String]()
    for i in range(len(report.due)):
        out.append(report.due[i].label.copy())
    return out^
