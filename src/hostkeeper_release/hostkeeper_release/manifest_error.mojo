# =============================================================================
# manifest_error.mojo -- why a manifest is refused.
# =============================================================================
#
# The port of the `ManifestError` enum of crates/hostkeeper-release/src/manifest.rs.
# One struct for every variant: `kind` is one of the constants, the factory of a
# variant (its name in snake case) fills the fields that variant carries and
# leaves the others empty, and the text is the Rust `#[error]` text of the
# variant. A nested grammar error (a path, a unit, a health URL, a version) is
# kept as the text it writes, in `why`. The field `absent` is the Rust
# `missing` of the maintenance pair (a field cannot share the name of the
# factory `missing`).
# =============================================================================

from hostkeeper_config import debug_str

from hostkeeper_release.limits import MAX_MANIFEST_BYTES

comptime _STEP_LIST = "prepare, cutover, verify, rollback, cleanup, uninstall, drain, resume"


struct ManifestError(Copyable, ImplicitlyCopyable, Equatable, Movable, Writable):
    """Why a manifest is refused: on the daemon `manifest_invalid`, on the coordinator `target_invalid`. Each kind
    names the field and the value that break the rule.
    """

    comptime TOO_LARGE: Int = 0
    """Over 16384 bytes encoded."""

    comptime TOO_MANY: Int = 1
    """More entries of a repeated field than its limit."""

    comptime MIN_HOSTKEEPER: Int = 2
    """`min_hostkeeper` is not a version."""

    comptime MISSING: Int = 3
    """A field the entry's installer needs is absent."""

    comptime REFUSED: Int = 4
    """A field the entry's installer refuses is present."""

    comptime HOOK_PROGRAM: Int = 5
    """`hook.command[0]` of an entry that is not native is not a relative path of plain names."""

    comptime NATIVE_HOOK_PROGRAM: Int = 6
    """`hook.command[0]` of a native entry is not an absolute path of plain names."""

    comptime BOOT: Int = 7
    """`hook.boot` is not the name of an additive step."""

    comptime BOOT_WITHOUT_COMMAND: Int = 8
    """`hook.boot` with an empty `command`."""

    comptime MAINTENANCE_STEP: Int = 9
    """`hook.drain` or `hook.resume` is not the name of its step."""

    comptime MAINTENANCE_PAIR: Int = 10
    """One of `hook.drain` and `hook.resume` without the other."""

    comptime STEP_NAMED_TWICE: Int = 11
    """Two of `hook.boot`, `hook.drain` and `hook.resume` name one step."""

    comptime MAINTENANCE_WITHOUT_COMMAND: Int = 12
    """`hook.drain` or `hook.resume` with an empty `command`."""

    comptime NO_STEP_BOUNDS: Int = 13
    """`hook.timeout_secs` is absent."""

    comptime ZERO_BOUND: Int = 14
    """A step bound other than `prepare` is 0."""

    comptime DEADLINE_TOO_SHORT: Int = 15
    """`verify_deadline_secs` is less than `verify` and `rollback` together."""

    comptime ZERO_PROMOTION_CEILING: Int = 16
    """`promotion_ceiling_secs` is 0."""

    comptime ZERO_ROLLBACK_DEFER: Int = 17
    """`rollback_defer_secs` is 0."""

    comptime RUN_UNIT: Int = 18
    """A `run` entry is not a unit or a label of the service."""

    comptime HEALTH_URL: Int = 19
    """`health_url` breaks the rule of a health URL."""

    comptime PLACE_KIND: Int = 20
    """A `place` entry's `kind` is neither `unit` nor `file`."""

    comptime PLACE_SOURCE: Int = 21
    """A `place` entry's `source` is not a relative path of plain names."""

    comptime PLACE_UNIT: Int = 22
    """A unit `place` entry's `path` is not a unit file of the service."""

    comptime PLACE_PATH: Int = 23
    """A file `place` entry's `path` is not an absolute path of the grammar."""

    comptime RESERVED_PATH: Int = 24
    """A file `place` entry's `path` is a refused prefix or below one."""

    comptime DUPLICATE_PLACE: Int = 25
    """Two `place` entries of one kind have one `path`."""

    comptime RESERVED_PARAM: Int = 26
    """A param's key is `updater` or in `updater.`."""

    comptime EMPTY_PARAM: Int = 27
    """A param holds no value."""

    comptime CONTAINER_UNIT: Int = 28
    """A container's `unit` is not a unit of the service."""

    comptime CONTAINER_NOT_SERVICE: Int = 29
    """A container's `unit` is a unit of another kind than `.service`."""

    comptime CONTAINER_NOT_RUN: Int = 30
    """A container's `unit` is not in `run`."""

    comptime DUPLICATE_CONTAINER: Int = 31
    """Two containers have one `unit`."""

    comptime HOST_PORT: Int = 32
    """A container's host port is below 1024 or above 65535."""

    comptime CONTAINER_PORT: Int = 33
    """A container's port in the container is 0 or above 65535."""

    comptime VOLUME_HOST_PATH: Int = 34
    """A volume's `host_path` is not an absolute path of the grammar."""

    comptime VOLUME_OUTSIDE: Int = 35
    """A volume's `host_path` is outside the service's data directory."""

    comptime VOLUME_CONTAINER_PATH: Int = 36
    """A volume's `container_path` is not an absolute path of the grammar."""

    comptime INSTALLER_BOUND: Int = 37
    """An installer bound is 0 or over 3600."""

    comptime READINESS_WITHOUT_HEALTH_URL: Int = 38
    """`readiness` is set and the manifest has no `health_url`."""

    comptime READINESS_RESTART_AFTER: Int = 39
    """`readiness.restart_after_secs` is outside 60 to 3600."""

    comptime READINESS_MAX_RESTARTS: Int = 40
    """`readiness.max_restarts_per_hour` is outside 1 to 12."""

    var kind: Int
    """One of the kind constants."""
    var bytes: Int
    """The encoded size, for `TOO_LARGE`."""
    var count: Int
    """How many entries, for `TOO_MANY`."""
    var limit: Int
    """The most entries, for `TOO_MANY`."""
    var field: String
    """The field named."""
    var installer: String
    """The entry's installer."""
    var program: String
    """The hook program as given."""
    var name: String
    """A step name as given."""
    var given: String
    """The field given, for `MAINTENANCE_PAIR`."""
    var absent: String
    """The field missing, for `MAINTENANCE_PAIR`."""
    var first: String
    """The first field, for `STEP_NAMED_TWICE`."""
    var second: String
    """The second field, for `STEP_NAMED_TWICE`."""
    var step: String
    """The step whose bound is 0."""
    var deadline: UInt64
    """`hook.verify_deadline_secs`."""
    var verify: UInt64
    """`hook.timeout_secs.verify`."""
    var rollback: UInt64
    """`hook.timeout_secs.rollback`."""
    var secs: UInt64
    """A value in seconds."""
    var unit: String
    """A unit or label as given."""
    var url: String
    """The health URL as given."""
    var entry: String
    """A `place` entry's source."""
    var kind_: String
    """A `place` entry's kind, for `PLACE_KIND`."""
    var path: String
    """A path as given."""
    var prefix: String
    """The refused prefix a path is within."""
    var key: String
    """A params key."""
    var port: UInt32
    """A port number."""
    var dir: String
    """The service's data directory."""
    var count32: UInt32
    """`readiness.max_restarts_per_hour`."""
    var why: String
    """The text of the nested rule the value breaks."""

    def __init__(out self, kind: Int):
        self.kind = kind
        self.bytes = 0
        self.count = 0
        self.limit = 0
        self.field = String()
        self.installer = String()
        self.program = String()
        self.name = String()
        self.given = String()
        self.absent = String()
        self.first = String()
        self.second = String()
        self.step = String()
        self.deadline = 0
        self.verify = 0
        self.rollback = 0
        self.secs = 0
        self.unit = String()
        self.url = String()
        self.entry = String()
        self.kind_ = String()
        self.path = String()
        self.prefix = String()
        self.key = String()
        self.port = 0
        self.dir = String()
        self.count32 = 0
        self.why = String()

    @staticmethod
    def too_large(bytes: Int) -> Self:
        """The manifest is `bytes` bytes encoded."""
        var e = Self(Self.TOO_LARGE)
        e.bytes = bytes
        return e^

    @staticmethod
    def too_many(field: String, count: Int, limit: Int) -> Self:
        """The repeated field `field` has `count` entries, more than `limit`."""
        var e = Self(Self.TOO_MANY)
        e.field = field.copy()
        e.count = count
        e.limit = limit
        return e^

    @staticmethod
    def min_hostkeeper(why: String) -> Self:
        """`min_hostkeeper` breaks the version rule `why`."""
        var e = Self(Self.MIN_HOSTKEEPER)
        e.why = why.copy()
        return e^

    @staticmethod
    def missing(installer: String, field: String) -> Self:
        """The entry of `installer` needs `field`."""
        var e = Self(Self.MISSING)
        e.installer = installer.copy()
        e.field = field.copy()
        return e^

    @staticmethod
    def refused(installer: String, field: String) -> Self:
        """The entry of `installer` may not have `field`."""
        var e = Self(Self.REFUSED)
        e.installer = installer.copy()
        e.field = field.copy()
        return e^

    @staticmethod
    def hook_program(program: String, why: String) -> Self:
        """The program `program` breaks the path rule `why`."""
        var e = Self(Self.HOOK_PROGRAM)
        e.program = program.copy()
        e.why = why.copy()
        return e^

    @staticmethod
    def native_hook_program(program: String, why: String) -> Self:
        """The native program `program` breaks the path rule `why`."""
        var e = Self(Self.NATIVE_HOOK_PROGRAM)
        e.program = program.copy()
        e.why = why.copy()
        return e^

    @staticmethod
    def boot(name: String) -> Self:
        """`hook.boot` `name` is not an additive step."""
        var e = Self(Self.BOOT)
        e.name = name.copy()
        return e^

    @staticmethod
    def boot_without_command(name: String) -> Self:
        """`hook.boot` `name` without a command."""
        var e = Self(Self.BOOT_WITHOUT_COMMAND)
        e.name = name.copy()
        return e^

    @staticmethod
    def maintenance_step(field: String, name: String) -> Self:
        """`hook.<field>` `name` is not its step."""
        var e = Self(Self.MAINTENANCE_STEP)
        e.field = field.copy()
        e.name = name.copy()
        return e^

    @staticmethod
    def maintenance_pair(given: String, absent: String, name: String) -> Self:
        """`hook.<given>` `name` without `hook.<absent>`."""
        var e = Self(Self.MAINTENANCE_PAIR)
        e.given = given.copy()
        e.absent = absent.copy()
        e.name = name.copy()
        return e^

    @staticmethod
    def step_named_twice(first: String, second: String, name: String) -> Self:
        """`hook.<first>` and `hook.<second>` both name `name`."""
        var e = Self(Self.STEP_NAMED_TWICE)
        e.first = first.copy()
        e.second = second.copy()
        e.name = name.copy()
        return e^

    @staticmethod
    def maintenance_without_command(field: String, name: String) -> Self:
        """`hook.<field>` `name` without a command."""
        var e = Self(Self.MAINTENANCE_WITHOUT_COMMAND)
        e.field = field.copy()
        e.name = name.copy()
        return e^

    @staticmethod
    def no_step_bounds() -> Self:
        """`hook.timeout_secs` is missing."""
        var e = Self(Self.NO_STEP_BOUNDS)
        return e^

    @staticmethod
    def zero_bound(step: String) -> Self:
        """The bound of `step` is 0."""
        var e = Self(Self.ZERO_BOUND)
        e.step = step.copy()
        return e^

    @staticmethod
    def deadline_too_short(deadline: UInt64, verify: UInt64, rollback: UInt64) -> Self:
        """The deadline is less than the verify and rollback bounds together."""
        var e = Self(Self.DEADLINE_TOO_SHORT)
        e.deadline = deadline
        e.verify = verify
        e.rollback = rollback
        return e^

    @staticmethod
    def zero_promotion_ceiling() -> Self:
        """`hook.promotion_ceiling_secs` is 0."""
        var e = Self(Self.ZERO_PROMOTION_CEILING)
        return e^

    @staticmethod
    def zero_rollback_defer() -> Self:
        """`hook.rollback_defer_secs` is 0."""
        var e = Self(Self.ZERO_ROLLBACK_DEFER)
        return e^

    @staticmethod
    def run_unit(unit: String, why: String) -> Self:
        """The `run` entry `unit` breaks the unit rule `why`."""
        var e = Self(Self.RUN_UNIT)
        e.unit = unit.copy()
        e.why = why.copy()
        return e^

    @staticmethod
    def health_url(url: String, why: String) -> Self:
        """The health URL `url` breaks the rule `why`."""
        var e = Self(Self.HEALTH_URL)
        e.url = url.copy()
        e.why = why.copy()
        return e^

    @staticmethod
    def place_kind(entry: String, kind_: String) -> Self:
        """The `place` entry `entry` has the kind `kind_`."""
        var e = Self(Self.PLACE_KIND)
        e.entry = entry.copy()
        e.kind_ = kind_.copy()
        return e^

    @staticmethod
    def place_source(entry: String, why: String) -> Self:
        """The `place` source `entry` breaks the path rule `why`."""
        var e = Self(Self.PLACE_SOURCE)
        e.entry = entry.copy()
        e.why = why.copy()
        return e^

    @staticmethod
    def place_unit(path: String, why: String) -> Self:
        """The unit `place` path `path` breaks the unit rule `why`."""
        var e = Self(Self.PLACE_UNIT)
        e.path = path.copy()
        e.why = why.copy()
        return e^

    @staticmethod
    def place_path(path: String, why: String) -> Self:
        """The file `place` path `path` breaks the path rule `why`."""
        var e = Self(Self.PLACE_PATH)
        e.path = path.copy()
        e.why = why.copy()
        return e^

    @staticmethod
    def reserved_path(path: String, prefix: String) -> Self:
        """The file `place` path `path` is within `prefix`."""
        var e = Self(Self.RESERVED_PATH)
        e.path = path.copy()
        e.prefix = prefix.copy()
        return e^

    @staticmethod
    def duplicate_place(path: String) -> Self:
        """Two `place` entries have the path `path`."""
        var e = Self(Self.DUPLICATE_PLACE)
        e.path = path.copy()
        return e^

    @staticmethod
    def reserved_param(key: String) -> Self:
        """The params key `key` is in the namespace `updater.`."""
        var e = Self(Self.RESERVED_PARAM)
        e.key = key.copy()
        return e^

    @staticmethod
    def empty_param(key: String) -> Self:
        """The params key `key` holds no value."""
        var e = Self(Self.EMPTY_PARAM)
        e.key = key.copy()
        return e^

    @staticmethod
    def container_unit(unit: String, why: String) -> Self:
        """The container unit `unit` breaks the unit rule `why`."""
        var e = Self(Self.CONTAINER_UNIT)
        e.unit = unit.copy()
        e.why = why.copy()
        return e^

    @staticmethod
    def container_not_service(unit: String) -> Self:
        """The container unit `unit` is not a `.service`."""
        var e = Self(Self.CONTAINER_NOT_SERVICE)
        e.unit = unit.copy()
        return e^

    @staticmethod
    def container_not_run(unit: String) -> Self:
        """The container unit `unit` is not in `run`."""
        var e = Self(Self.CONTAINER_NOT_RUN)
        e.unit = unit.copy()
        return e^

    @staticmethod
    def duplicate_container(unit: String) -> Self:
        """Two containers have the unit `unit`."""
        var e = Self(Self.DUPLICATE_CONTAINER)
        e.unit = unit.copy()
        return e^

    @staticmethod
    def host_port(unit: String, port: UInt32) -> Self:
        """The container `unit` publishes the host port `port`."""
        var e = Self(Self.HOST_PORT)
        e.unit = unit.copy()
        e.port = port
        return e^

    @staticmethod
    def container_port(unit: String, port: UInt32) -> Self:
        """The container `unit` publishes the container port `port`."""
        var e = Self(Self.CONTAINER_PORT)
        e.unit = unit.copy()
        e.port = port
        return e^

    @staticmethod
    def volume_host_path(path: String, why: String) -> Self:
        """The volume host path `path` breaks the path rule `why`."""
        var e = Self(Self.VOLUME_HOST_PATH)
        e.path = path.copy()
        e.why = why.copy()
        return e^

    @staticmethod
    def volume_outside(path: String, dir: String) -> Self:
        """The volume host path `path` is not within `dir`."""
        var e = Self(Self.VOLUME_OUTSIDE)
        e.path = path.copy()
        e.dir = dir.copy()
        return e^

    @staticmethod
    def volume_container_path(path: String, why: String) -> Self:
        """The volume container path `path` breaks the path rule `why`."""
        var e = Self(Self.VOLUME_CONTAINER_PATH)
        e.path = path.copy()
        e.why = why.copy()
        return e^

    @staticmethod
    def installer_bound(field: String, secs: UInt64) -> Self:
        """The installer bound `field` is `secs`."""
        var e = Self(Self.INSTALLER_BOUND)
        e.field = field.copy()
        e.secs = secs
        return e^

    @staticmethod
    def readiness_without_health_url() -> Self:
        """`readiness` without a `health_url`."""
        var e = Self(Self.READINESS_WITHOUT_HEALTH_URL)
        return e^

    @staticmethod
    def readiness_restart_after(secs: UInt64) -> Self:
        """`readiness.restart_after_secs` is `secs`."""
        var e = Self(Self.READINESS_RESTART_AFTER)
        e.secs = secs
        return e^

    @staticmethod
    def readiness_max_restarts(count32: UInt32) -> Self:
        """`readiness.max_restarts_per_hour` is `count32`."""
        var e = Self(Self.READINESS_MAX_RESTARTS)
        e.count32 = count32
        return e^

    def write_to(self, mut writer: Some[Writer]):
        var k = self.kind
        if k == Self.TOO_LARGE:
            writer.write("the manifest is ", self.bytes, " bytes encoded, more than ", MAX_MANIFEST_BYTES)
        elif k == Self.TOO_MANY:
            writer.write("the manifest has ", self.count, " ", self.field, " entries, more than ", self.limit)
        elif k == Self.MIN_HOSTKEEPER:
            writer.write("min_hostkeeper ", self.why)
        elif k == Self.MISSING:
            writer.write("the manifest of the ", self.installer, " entry needs ", self.field)
        elif k == Self.REFUSED:
            writer.write("the manifest of the ", self.installer, " entry may not have ", self.field)
        elif k == Self.HOOK_PROGRAM:
            writer.write(
                "hook.command names the program ", debug_str(self.program), ", which ", self.why,
                "; it is a path relative to the tree",
            )
        elif k == Self.NATIVE_HOOK_PROGRAM:
            writer.write(
                "hook.command names the program ", debug_str(self.program), ", which ", self.why,
                "; on a native entry it is the absolute path of a file the package installs",
            )
        elif k == Self.BOOT:
            writer.write(
                "hook.boot ", debug_str(self.name),
                " is not the name of an additive step: 1 to 64 of a-z, 0-9 and `_`, and none of ",
                _STEP_LIST,
            )
        elif k == Self.BOOT_WITHOUT_COMMAND:
            writer.write(
                "hook.boot ", debug_str(self.name),
                " needs a hook.command; the built-in steps have no boot step",
            )
        elif k == Self.MAINTENANCE_STEP:
            writer.write(
                "hook.", self.field, " ", debug_str(self.name), " is not the name of the ", self.field,
                " step: ", self.field, " itself, or 1 to 64 of a-z, 0-9 and `_` and none of ", _STEP_LIST,
            )
        elif k == Self.MAINTENANCE_PAIR:
            writer.write(
                "hook.", self.given, " ", debug_str(self.name), " needs a hook.", self.absent,
                "; drain and resume go together",
            )
        elif k == Self.STEP_NAMED_TWICE:
            writer.write(
                "hook.", self.first, " and hook.", self.second, " both name the step ",
                debug_str(self.name),
            )
        elif k == Self.MAINTENANCE_WITHOUT_COMMAND:
            writer.write(
                "hook.", self.field, " ", debug_str(self.name),
                " needs a hook.command; the built-in steps have no ", self.field, " step",
            )
        elif k == Self.NO_STEP_BOUNDS:
            writer.write("hook.timeout_secs is missing")
        elif k == Self.ZERO_BOUND:
            writer.write("hook.timeout_secs.", self.step, " is 0; only prepare may be unbounded")
        elif k == Self.DEADLINE_TOO_SHORT:
            writer.write(
                "hook.verify_deadline_secs ", self.deadline, " is less than the verify (", self.verify,
                ") and rollback (", self.rollback, ") bounds together",
            )
        elif k == Self.ZERO_PROMOTION_CEILING:
            writer.write("hook.promotion_ceiling_secs is 0; leave it out for no ceiling")
        elif k == Self.ZERO_ROLLBACK_DEFER:
            writer.write("hook.rollback_defer_secs is 0; leave it out for the rollback bound")
        elif k == Self.RUN_UNIT:
            writer.write("the run entry ", debug_str(self.unit), " ", self.why)
        elif k == Self.HEALTH_URL:
            writer.write("health_url ", debug_str(self.url), " ", self.why)
        elif k == Self.PLACE_KIND:
            writer.write(
                "the place entry ", debug_str(self.entry), " has the kind ", debug_str(self.kind_),
                ", neither unit nor file",
            )
        elif k == Self.PLACE_SOURCE:
            writer.write("the place source ", debug_str(self.entry), " ", self.why)
        elif k == Self.PLACE_UNIT:
            writer.write("the unit place path ", debug_str(self.path), " ", self.why)
        elif k == Self.PLACE_PATH:
            writer.write("the file place path ", debug_str(self.path), " ", self.why)
        elif k == Self.RESERVED_PATH:
            writer.write(
                "the file place path ", debug_str(self.path), " is ", self.prefix,
                " or below it, where a package may not place a file",
            )
        elif k == Self.DUPLICATE_PLACE:
            writer.write("two place entries have the path ", debug_str(self.path))
        elif k == Self.RESERVED_PARAM:
            writer.write(
                "the params key ", debug_str(self.key),
                " is in the namespace `updater.`, which only the daemon writes",
            )
        elif k == Self.EMPTY_PARAM:
            writer.write(
                "the params key ", debug_str(self.key),
                " holds no value: a string, an integer, a float or a boolean",
            )
        elif k == Self.CONTAINER_UNIT:
            writer.write("the container unit ", debug_str(self.unit), " ", self.why)
        elif k == Self.CONTAINER_NOT_SERVICE:
            writer.write("the container unit ", debug_str(self.unit), " is not a .service")
        elif k == Self.CONTAINER_NOT_RUN:
            writer.write("the container unit ", debug_str(self.unit), " is not in run")
        elif k == Self.DUPLICATE_CONTAINER:
            writer.write("two containers have the unit ", debug_str(self.unit))
        elif k == Self.HOST_PORT:
            writer.write(
                "the container ", debug_str(self.unit), " publishes the host port ", self.port,
                ", not 1024 to 65535",
            )
        elif k == Self.CONTAINER_PORT:
            writer.write(
                "the container ", debug_str(self.unit), " publishes the container port ", self.port,
                ", not 1 to 65535",
            )
        elif k == Self.VOLUME_HOST_PATH:
            writer.write("the volume host path ", debug_str(self.path), " ", self.why)
        elif k == Self.VOLUME_OUTSIDE:
            writer.write(
                "the volume host path ", debug_str(self.path), " is not ", self.dir, " or below it"
            )
        elif k == Self.VOLUME_CONTAINER_PATH:
            writer.write("the volume container path ", debug_str(self.path), " ", self.why)
        elif k == Self.INSTALLER_BOUND:
            writer.write("installer_bounds.", self.field, " is ", self.secs, ", not 1 to 3600")
        elif k == Self.READINESS_WITHOUT_HEALTH_URL:
            writer.write("readiness needs a health_url; the restart is decided by it")
        elif k == Self.READINESS_RESTART_AFTER:
            writer.write("readiness.restart_after_secs is ", self.secs, ", not 60 to 3600")
        else:
            writer.write("readiness.max_restarts_per_hour is ", self.count32, ", not 1 to 12")

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
