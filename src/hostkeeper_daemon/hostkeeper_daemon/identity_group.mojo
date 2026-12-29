# =============================================================================
# identity_group.mojo -- the group `hostkeeper-identity`, found by name each time it is asked for, and made when the host has none.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/identity_group.rs (docs/design/host-identity.md, section 2). The group's members may
# read the host's identity copy.
#
#   * Linux, under systemd and under OpenRC: the group file is read (`/etc/group`, a path the caller gives): the line whose name
#     is the group's gives its gid, at every step.
#   * macOS: `dscl . -list /Groups PrimaryGroupID` is read for the group's line. The gid found is kept and used for
#     `LOOKUP_EVERY` steps before `dscl` is run again, or until `forget` says a write with it failed.
#
# When the host has no such group it is made by the platform's own tool, run once: `groupadd --system` under systemd,
# `addgroup -S` (busybox) under OpenRC, `dseditgroup -o create` on a Mac. The group is then looked up again; a tool that exited 0
# and made nothing is an error too. After a failure to make the group the tool is run again at the first step `LOOKUP_EVERY`
# steps after the try (steps are counted by calls, no clock is read); the steps between look the group up as always and give the
# failure of the try again. Every tool runs through a `ToolRunner`, so that the tests run none.
#
# Deviations from the Rust:
#   * A Rust `Launchctl` is bound to one program; a `ToolRunner` takes the program with each call. So one runner `R` runs both
#     the maker (`maker`, the program that makes the group) and, on a Mac, `dscl` (`DSCL`), and `in_group_file` and
#     `in_directory_service` take that runner (a Rust test passes one scripted tool per program; a Mojo test scripts one
#     `FakeToolRunner` with the answers in the order of the calls).
#   * `Directory` is the pair `file` (a group file) or none (the directory service, `dscl`): the Rust enum.
#   * `for_host` is the module function `identity_group_for_host` (a static method cannot return another instance of the
#     generic struct), over the `ProcessToolRunner`.
#   * `make_command` answers the whole argv, the tool first (`["/usr/sbin/groupadd", "--system", name]`): Rust answers the tuple.
#   * `GroupError` keeps the text the Rust Display prints, built when the error is made.
#   * The kept gid and the failed try are plain fields, not `Option` of a tuple and a struct (`kept`, `failed`).
# =============================================================================

from hostkeeper_steps._sys import IoError, read_text

from hostkeeper_daemon.platform import PlatformKind
from hostkeeper_daemon.tool_runner import ProcessToolRunner, ToolRunner, run_ok

comptime IDENTITY_GROUP = "hostkeeper-identity"
"""The name of the group."""
comptime GROUP_FILE = "/etc/group"
"""The group file of a Linux host."""
comptime GROUPADD = "/usr/sbin/groupadd"
"""The shadow-utils tool that makes a group under systemd."""
comptime ADDGROUP = "/usr/sbin/addgroup"
"""The busybox tool that makes a group on Alpine."""
comptime DSEDITGROUP = "/usr/sbin/dseditgroup"
"""The tool that makes a group on a Mac."""
comptime DSCL = "/usr/bin/dscl"
"""The tool that lists the groups of a Mac."""
comptime TOOL_DEADLINE_SECS: UInt64 = 30
"""How long a tool of this module may run."""
comptime LOOKUP_EVERY: Int = 12
"""How many steps pass between two tries to make the group that failed, and between two runs of `dscl` while the gid found is
kept."""
comptime GROUPS = "/Groups"
"""The directory service's node of the group records of a Mac."""


struct GroupError(Copyable, Equatable, Movable, Writable):
    """Why the group has no gid."""

    comptime READ: Int = 0
    """The group file could not be read."""
    comptime MALFORMED: Int = 1
    """The group's line does not give a gid."""
    comptime TOOL: Int = 2
    """A tool did not run or did not exit 0 (what the tool runner says of it)."""
    comptime STILL_MISSING: Int = 3
    """The group was made and is still not found."""
    comptime EARLIER: Int = 4
    """The failure of the last try to make the group, given again at a step that does not try."""

    var kind: Int
    var text: String
    """What the error writes."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    @staticmethod
    def read(path: String, source: IoError) -> Self:
        """`cannot read the group file {path}: {source}`."""
        return Self(Self.READ, "cannot read the group file " + path + ": " + String(source))

    @staticmethod
    def malformed(group: String, source_name: String) -> Self:
        """`the line of the group {group} in {source_name} does not give a gid`."""
        return Self(Self.MALFORMED, "the line of the group " + group + " in " + source_name + " does not give a gid")

    @staticmethod
    def tool(text: String) -> Self:
        """What the tool runner said."""
        return Self(Self.TOOL, text)

    @staticmethod
    def still_missing(group: String) -> Self:
        """`the group {group} is not there after it was made`."""
        return Self(Self.STILL_MISSING, "the group " + group + " is not there after it was made")

    @staticmethod
    def earlier(text: String) -> Self:
        """The failure of the last try, given again."""
        return Self(Self.EARLIER, text)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def make_command(kind: PlatformKind, name: String) -> List[String]:
    """The tool that makes the group `name` on a host of `kind`, then its arguments: `groupadd --system <name>` under systemd,
    `addgroup -S <name>` under OpenRC, `dseditgroup -o create <name>` on a Mac."""
    var argv = List[String]()
    if kind == PlatformKind.LINUX:
        argv.append(GROUPADD)
        argv.append("--system")
    elif kind == PlatformKind.OPENRC:
        argv.append(ADDGROUP)
        argv.append("-S")
    else:
        argv.append(DSEDITGROUP)
        argv.append("-o")
        argv.append("create")
    argv.append(name)
    return argv^


def _lines(text: String) -> List[String]:
    """The lines of `text` as `str::lines`: cut at a line feed, one carriage return before it dropped, no last empty line."""
    var out = List[String]()
    var parts = text.split("\n")
    for i in range(len(parts)):
        var line = String(parts[i])
        if i == len(parts) - 1 and line.byte_length() == 0:
            break
        if line.endswith("\r"):
            var shorter = String(line[byte=: line.byte_length() - 1])
            line = shorter^
        out.append(line^)
    return out^


def _parse_gid(field: String) -> Optional[UInt32]:
    """`field` as a `u32` as `str::parse` reads it (an optional `+`, then digits alone), or none."""
    var b = field.as_bytes()
    var at = 0
    if len(b) > 0 and b[0] == UInt8(ord("+")):
        at = 1
    if at >= len(b):
        return None
    var value: UInt64 = 0
    while at < len(b):
        var c = b[at]
        if c < UInt8(ord("0")) or c > UInt8(ord("9")):
            return None
        value = value * 10 + UInt64(Int(c) - ord("0"))
        if value > 4294967295:
            return None
        at += 1
    return Optional[UInt32](UInt32(value))


struct IdentityGroup[R: ToolRunner](Movable):
    """A group of the host that is found by name and made when it is missing."""

    var name: String
    var in_file: Bool
    """Whether the group is looked up in the group file `file` (Linux), or through `dscl` (a Mac)."""
    var file: String
    var runner: Self.R
    """Runs the maker and, on a Mac, `dscl`."""
    var maker: String
    """The program that makes the group."""
    var make_args: List[String]
    var kept_gid: UInt32
    """The gid `dscl` gave, while `has_kept`."""
    var has_kept: Bool
    var kept_used: Int
    """The steps the gid kept has been used for."""
    var failed: Bool
    """Whether the last try to make the group failed."""
    var failed_message: String
    var failed_wait: Int
    """The steps still to pass before the tool is run again."""

    def __init__(
        out self,
        var name: String,
        in_file: Bool,
        var file: String,
        var runner: Self.R,
        var maker: String,
        kind: PlatformKind,
    ):
        self.make_args = make_command(kind, name)
        _ = self.make_args.pop(0)
        self.name = name^
        self.in_file = in_file
        self.file = file^
        self.runner = runner^
        self.maker = maker^
        self.kept_gid = 0
        self.has_kept = False
        self.kept_used = 0
        self.failed = False
        self.failed_message = String()
        self.failed_wait = 0

    @staticmethod
    def in_group_file(name: String, file: String, var runner: Self.R, maker: String, kind: PlatformKind) -> Self:
        """The group `name` looked up in the group file `file`, made by `maker`, run through `runner`, with the arguments of the
        tool of `kind` (a Linux platform) that make `name`."""
        return Self(name, True, file, runner^, maker, kind)

    @staticmethod
    def in_directory_service(name: String, var dscl: Self.R, maker: String) -> Self:
        """The group `name` looked up through `dscl` (run by `dscl`, which also runs `maker`, `dseditgroup`)."""
        return Self(name, False, String(), dscl^, maker, PlatformKind.MACOS)

    def ensure(mut self) raises GroupError -> UInt32:
        """The group's gid for this step, after making the group when the host has none and the last try to make it was not
        within `LOOKUP_EVERY` steps. Each call is one step."""
        var found = self.find()
        if found:
            self.failed = False
            return found.value()
        if self.failed and self.failed_wait > 0:
            self.failed_wait -= 1
            raise GroupError.earlier(self.failed_message)
        try:
            var gid = self.make()
            self.failed = False
            return gid
        except error:
            self.failed = True
            self.failed_message = String(error)
            self.failed_wait = LOOKUP_EVERY - 1
            raise error^

    def forget(mut self):
        """Drops the gid kept from `dscl`, so that the next step looks the group up again."""
        self.has_kept = False

    def make(mut self) raises GroupError -> UInt32:
        """Runs the tool that makes the group, and looks the group up again."""
        try:
            _ = run_ok(self.runner, "making the identity group", self.maker, self.make_args)
        except text:
            raise GroupError.tool(text)
        self.has_kept = False
        var found = self.find()
        if not found:
            raise GroupError.still_missing(self.name)
        return found.value()

    def find(mut self) raises GroupError -> Optional[UInt32]:
        """The group's gid, or none when the host has no such group."""
        if self.in_file:
            return self._find_in_file()
        if self.has_kept and self.kept_used < LOOKUP_EVERY:
            self.kept_used += 1
            return Optional[UInt32](self.kept_gid)
        var args = List[String]()
        args.append(".")
        args.append("-list")
        args.append(GROUPS)
        args.append("PrimaryGroupID")
        var text: String
        try:
            text = run_ok(self.runner, "dscl list of groups", DSCL, args)
        except why:
            raise GroupError.tool(why)
        var found = Optional[UInt32]()
        var rows = _lines(text)
        for i in range(len(rows)):
            var words = rows[i].split()
            if len(words) > 0 and String(words[0]) == self.name:
                var field = String()
                if len(words) > 1:
                    field = String(words[1])
                found = self._gid(field, len(words) > 1, "the directory service")
                break
        if found:
            self.kept_gid = found.value()
            self.kept_used = 1
            self.has_kept = True
        else:
            self.has_kept = False
        return found

    def _find_in_file(self) raises GroupError -> Optional[UInt32]:
        """The gid of the group's line of the group file: the line whose name is the group's gives its third field."""
        var text: String
        try:
            text = read_text(self.file)
        except source:
            raise GroupError.read(self.file, source)
        var rows = _lines(text)
        for i in range(len(rows)):
            var fields = rows[i].split(":")
            if len(fields) > 0 and String(fields[0]) == self.name:
                var field = String()
                if len(fields) > 2:
                    field = String(fields[2])
                return self._gid(field, len(fields) > 2, self.file)
        return None

    def _gid(self, field: String, present: Bool, source: String) raises GroupError -> Optional[UInt32]:
        """`field` as a gid, or why the group's line in `source` does not give one."""
        if present:
            var gid = _parse_gid(field)
            if gid:
                return gid
        raise GroupError.malformed(self.name, source)


def identity_group_for_host(kind: PlatformKind) -> IdentityGroup[ProcessToolRunner]:
    """The group `IDENTITY_GROUP` of this host, looked up and made as `kind`'s platform does: through `dscl` on a Mac, in the
    group file `GROUP_FILE` on a Linux host (either init system)."""
    var maker = make_command(kind, IDENTITY_GROUP)[0].copy()
    if kind == PlatformKind.MACOS:
        return IdentityGroup[ProcessToolRunner].in_directory_service(IDENTITY_GROUP, ProcessToolRunner(), maker)
    return IdentityGroup[ProcessToolRunner].in_group_file(IDENTITY_GROUP, GROUP_FILE, ProcessToolRunner(), maker, kind)
