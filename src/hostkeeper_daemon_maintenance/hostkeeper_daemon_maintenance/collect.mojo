# =============================================================================
# collect.mojo -- what a look is made under, what a collector gives, and the makers of due items.
# =============================================================================
#
# Ports crates/hostkeeper-daemon/src/maintenance_collect.rs lines 1 to 100 and 336 to 380: what a look is made under (`Look`), what
# a collector gives (`Section`), the two traits (`Collector`, and `CollectorSet` for the Rust `Vec<Box<dyn Collector>>`), `clip`,
# `linux_item` and `reboot_item`, and the macOS half of the file: `APPLICATIONS` and `xcode_apps`, the Xcodes a Mac holds. `LinuxScope` is in
# linux_scope.mojo; `HostRoot` in collect_root.mojo; `listing` and `LockWait` in collect_listing.mojo; `compare_versions` in
# versions.mojo.
#
# Deviations from the Rust:
#   * The own packages are a byte-sorted unique `List[String]` (`texts.name_set`), not a borrowed `BTreeSet`; `Look` holds a copy.
#   * `MAX_DUE_LABEL` and `MAX_DUE_VERSION` are imported from `report_bounds` (one home), not declared here.
#   * `Section.xcodes` and `Section.mac` are filled by the Mac's collectors (`look_xcode`, `look_mac`, `look_account`, `look_mdm`) and
#     by no Linux collector.
#   * `Collector.collect` raises a `String`, so a collector cannot kill the worker.
#   * `CollectorSet` stands for `Vec<Box<dyn Collector>>`: a count, a name and a collect by index, since Mojo has no `dyn`.
#   * `clip` is `hostkeeper_observe.limits.cut_text`.
# =============================================================================

from hostkeeper_observe.limits import cut_text
from hostkeeper_proto.agent_maintenance import DueItem, InstalledXcode, MacUpdateFacts, MaintenanceHost, MaintenanceKind

from hostkeeper_daemon_maintenance.collect_proto import new_due, new_host
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.report_bounds import MAX_DUE_LABEL, MAX_DUE_VERSION
from hostkeeper_daemon_maintenance.texts import contains_name


struct Look(Copyable, Movable):
    """What a look is made under, the same for every collector of it."""

    var scope: LinuxScope
    """Which Linux updates are due."""
    var own_packages: List[String]
    """The packages hostkeeper itself installs, by the package manager's name: never due. Byte-sorted, each once."""

    def __init__(out self, scope: LinuxScope, var own_packages: List[String]):
        self.scope = scope
        self.own_packages = own_packages^

    def due(self, package: String, security: Bool, kernel: Bool) -> Bool:
        """Whether a Linux update of `package` is due under this look: never for a package of hostkeeper's own (by its name without
        an architecture suffix `:amd64`); under `Security`, when it is a security update or a kernel; under `All`, always."""
        var name = package
        var colon = package.find(":").or_else(-1)
        if colon >= 0:
            name = String(package[byte=:colon])
        if contains_name(self.own_packages, name):
            return False
        if self.scope == LinuxScope(LinuxScope.ALL):
            return True
        return security or kernel


struct Section(Copyable, Movable):
    """What one collector found: the facts of the report it gives. The look joins the sections in the collectors' order: a host
    text a section leaves empty (and a boot time it leaves 0) is taken from the others, the first that is not empty winning; the
    lists are joined in order; the Mac facts are joined field by field; the unparsed lines are added up."""

    var host: MaintenanceHost
    """What the host runs, as far as this collector reads it."""
    var xcodes: List[InstalledXcode]
    """The Xcodes installed."""
    var mac: Optional[MacUpdateFacts]
    """On a Mac, what a macOS update needs."""
    var due: List[DueItem]
    """What is due."""
    var unparsed: UInt32
    """How many lines of its listings no parser knew."""

    def __init__(
        out self,
        var host: MaintenanceHost,
        var xcodes: List[InstalledXcode],
        var mac: Optional[MacUpdateFacts],
        var due: List[DueItem],
        unparsed: UInt32,
    ):
        self.host = host^
        self.xcodes = xcodes^
        self.mac = mac^
        self.due = due^
        self.unparsed = unparsed

    @staticmethod
    def empty() -> Self:
        """`Section::default()`: an empty host, nothing else."""
        return Self(new_host(), List[InstalledXcode](), Optional[MacUpdateFacts](), List[DueItem](), UInt32(0))


trait Collector(Copyable, Deinitable, Movable):
    """One source of the facts of a maintenance look."""

    def name(self) -> String:
        """Its name, which a failed look's reason starts with (`apt`, `host`)."""
        ...

    def collect(self, look: Look) raises String -> Section:
        """Reads the host under `look`; why it could not is the reason a failed look reports after the collector's name."""
        ...


trait CollectorSet(Copyable, Deinitable, Movable):
    """The collectors of a look, in order (the Rust `Vec<Box<dyn Collector>>`)."""

    def count(self) -> Int:
        """How many collectors."""
        ...

    def name_at(self, i: Int) -> String:
        """The name of collector `i`."""
        ...

    def collect_at(self, i: Int, look: Look) raises String -> Section:
        """Collector `i` reads the host under `look`."""
        ...


comptime APPLICATIONS = "/Applications"
"""Where a Mac's applications are, among them its Xcodes."""


def xcode_apps(root: HostRoot) raises String -> List[String]:
    """The names of the Xcodes in `APPLICATIONS` under `root`: the directories named `Xcode*.app`, byte-sorted; none when there is
    no such directory; why `APPLICATIONS` could not be read when it is there and cannot be listed."""
    var out = List[String]()
    if not root.exists(APPLICATIONS):
        return out^
    var names = root.dirs_in(APPLICATIONS)
    for i in range(len(names)):
        if names[i].startswith("Xcode") and names[i].endswith(".app"):
            out.append(names[i].copy())
    return out^


def clip(text: String, max: Int) -> String:
    """`text` cut to at most `max` bytes, at a character's boundary."""
    return cut_text(text, max)


def linux_item(package: String, from_: String, to: String, security: Bool, kernel: Bool) -> DueItem:
    """A due Linux package update: `package` from `from_` (empty for a package not yet installed) to `to`, its `security`, and a
    reboot needed when it is a `kernel`; each text cut to its bound."""
    return new_due(
        MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_LINUX),
        clip(from_, MAX_DUE_VERSION),
        clip(to, MAX_DUE_VERSION),
        kernel,
        clip(package, MAX_DUE_LABEL),
        security,
    )


def reboot_item(reason: String, from_: String) -> DueItem:
    """A due reboot for `reason` (`reboot-required`, `kernel`), from `from_` (the running kernel, or empty), cut to its bounds."""
    return new_due(
        MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_REBOOT),
        clip(from_, MAX_DUE_VERSION),
        String(),
        True,
        clip(reason, MAX_DUE_LABEL),
        False,
    )
