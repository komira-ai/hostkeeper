# =============================================================================
# testing_mac.mojo -- what the tests of a Mac's maintenance collectors share: fixture files, files of a fake host, a boot id, a data
# volume and an update account that say what a test tells them.
# =============================================================================
#
# Test support; it counts toward the coverage of the package. `fixture_text` and `fixture_bytes` read a file of
# `crates/hostkeeper-daemon/tests/fixtures/maintenance` that the BUCK `test_data` of the test stages as `fixtures/maintenance`;
# `put_bytes` writes bytes (a binary property list) as a file of a fake host root; `FixedBoot` is a `BootIdSource`, `FixedSpace` a
# `FreeSpace` and `FixedName` an `AccountName` whose answer the test gives; `section_of_mac` makes the section the Mac's collectors
# give. Nothing here sleeps or reads a clock.
# =============================================================================

from hostkeeper_proto.agent_maintenance import DueItem, InstalledXcode, MacUpdateFacts
from hostkeeper_steps._sys import IoError, join, mkdir_p, read_file, read_text, write_atomic
from hostkeeper_steps.clock import BootId, BootIdError, BootIdSource

from hostkeeper_daemon_maintenance.collect import Section
from hostkeeper_daemon_maintenance.collect_proto import new_host
from hostkeeper_daemon_maintenance.look_account import AccountName
from hostkeeper_daemon_maintenance.look_mac import FreeSpace

comptime FIXTURES = "fixtures/maintenance/"
"""Where a test's `test_data` stages the fixtures of the maintenance look."""


def fixture_text(path: String) raises IoError -> String:
    """The text of the fixture `path` below `fixtures/maintenance`."""
    return read_text(String(FIXTURES) + path)


def fixture_bytes(path: String) raises IoError -> List[UInt8]:
    """The bytes of the fixture `path` below `fixtures/maintenance`."""
    return read_file(String(FIXTURES) + path)


def _below(root: String, path: String) -> String:
    var rest = path.copy()
    while rest.startswith("/"):
        var tail = String(rest[byte=1:])
        rest = tail^
    return join(root, rest)


def put_bytes(root: String, path: String, bytes: List[UInt8]) raises IoError:
    """The file `path` (a host path) under `root` holding `bytes`, its parents made."""
    var full = _below(root, path)
    var cut = full.rfind("/").or_else(-1)
    var dir = String(full[byte=0:cut])
    mkdir_p(dir)
    write_atomic(dir, String(full[byte = cut + 1 :]), Span(bytes))


struct FixedBoot(BootIdSource, Copyable, Movable):
    """A boot id source that gives the text it was made with as a UUID (`BootId.uuid`), the text as it is (`BootId.new(...)`, for a
    length no kernel gives), or cannot be read."""

    comptime UUID: Int = 0
    comptime ANY_TEXT: Int = 1
    comptime UNREADABLE: Int = 2

    var kind: Int
    var text: String

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    @staticmethod
    def uuid(text: String) -> Self:
        """The value of `kern.bootsessionuuid`, read as the step record reads it."""
        return Self(Self.UUID, text)

    @staticmethod
    def any_text(text: String) -> Self:
        """A boot id of any text."""
        return Self(Self.ANY_TEXT, text)

    @staticmethod
    def unreadable() -> Self:
        """A source that cannot be read."""
        return Self(Self.UNREADABLE, String())

    def read(self) raises BootIdError -> BootId:
        if self.kind == Self.UUID:
            return BootId.uuid("kern.bootsessionuuid", self.text)
        if self.kind == Self.ANY_TEXT:
            return BootId.new("kern.bootsessionuuid", self.text)
        raise BootIdError.read("kern.bootsessionuuid", IoError.other("sysctlbyname failed"))


struct FixedSpace(FreeSpace, Copyable, Movable):
    """A data volume whose free space, or whose failure, is what the test says."""

    var free: UInt64
    var failure: Optional[String]

    def __init__(out self, free: UInt64, var failure: Optional[String] = None):
        self.free = free
        self.failure = failure^

    def free_bytes(self) raises String -> UInt64:
        if self.failure:
            raise self.failure.value().copy()
        return self.free


struct FixedName(AccountName, Copyable, Movable):
    """A source of the update account's name that says what it is told: a name, none, or a failure."""

    var name_text: Optional[String]
    var failure: Optional[String]

    def __init__(out self, var name_text: Optional[String], var failure: Optional[String] = None):
        self.name_text = name_text^
        self.failure = failure^

    def name(self) raises String -> Optional[String]:
        if self.failure:
            raise self.failure.value().copy()
        return self.name_text.copy()


def section_of_mac(var mac: Optional[MacUpdateFacts], unparsed: UInt32 = 0) -> Section:
    """A section with only these Mac facts and this count of unparsed lines."""
    return Section(new_host(), List[InstalledXcode](), mac^, List[DueItem](), unparsed)
