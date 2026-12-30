# =============================================================================
# own.mojo -- the packages hostkeeper itself installs, which a maintenance look never reports due.
# =============================================================================
#
# Ports crates/hostkeeper-daemon/src/maintenance_own.rs: the packages hostkeeper itself installs, which a maintenance look never
# reports due (`Look.own_packages`): hostkeeper's own native package, and each package the repository installer recorded in
# `placed.json` as installed for a service. They are updated by hostkeeper's own orders, never by a maintenance run.
#
# Deviations from the Rust:
#   * The Rust `PlacedPackages::new(&Placement)` takes the daemon's `Placement`, a type of the package above this one; here it is
#     built from the two fields it holds, `Roots` and an `Fs` (`PlacedPackages(roots, fs)`), and `placed_own` is the name the
#     daemon's wiring calls.
#   * `names` is a byte-sorted unique `List[String]` where the Rust returns a `BTreeSet`.
#   * The error text is `PlacedError`'s `Writable` text, the Rust `PlacedError::to_string`.
# =============================================================================

from hostkeeper_placed.error import PlacedError
from hostkeeper_placed.fs import Fs
from hostkeeper_placed.roots import Roots
from hostkeeper_placed.store import PlacedRecord, Store

from hostkeeper_daemon_maintenance.texts import name_set


comptime OWN_PACKAGE: String = "hostkeeper"
"""The name of hostkeeper's own native package (packaging/linux/nfpm.yaml)."""


trait OwnPackages(Copyable, Deinitable, Movable):
    """Where a maintenance look learns which packages are hostkeeper's own."""

    def names(self) raises String -> List[String]:
        """The package manager's names of the packages hostkeeper installs, byte-sorted, each once; why they could not be read,
        as the look's failed reason words it after `own packages: `."""
        ...


struct PlacedPackages[F: Fs](OwnPackages, Copyable, Movable):
    """The packages of a host's `placed.json`, and hostkeeper's own."""

    var roots: Roots
    var fs: Self.F

    def __init__(out self, var roots: Roots, var fs: Self.F):
        """The packages recorded in the `placed.json` in the state directory of `roots`, read through `fs`, as the repository
        installer writes it."""
        self.roots = roots^
        self.fs = fs^

    def names(self) raises String -> List[String]:
        """`OWN_PACKAGE` and the `package` of every installed entry that names one; a state directory with no `placed.json`
        holds `OWN_PACKAGE` alone."""
        var record = self._load()
        var names = List[String]()
        names.append(String(OWN_PACKAGE))
        var services = record.installed_services()
        for i in range(len(services)):
            var entry = record.installed_entry(services[i])
            if entry and entry.value().package:
                names.append(entry.value().package.value())
        return name_set(names)

    def _load(self) raises String -> PlacedRecord:
        try:
            return Store[Self.F](self.fs, self.roots.state_dir()).load()
        except e:
            raise String(e)


def placed_own[F: Fs](var roots: Roots, var fs: F) -> PlacedPackages[F]:
    """The own-package source of a daemon placed by `roots` through `fs`."""
    return PlacedPackages[F](roots^, fs^)
