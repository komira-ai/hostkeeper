# =============================================================================
# macos_order.mojo -- what an order says that `macos-pkg` acts on (packages-repositories.md section 4.7), and whether a Mac
# announces the installer.
# =============================================================================
#
# The port of `Order`, `Bounds`, `Order::of`, `run_of` and `announces` of crates/hostkeeper-install/src/macos_pkg/mod.rs.
#
# Deviations from the Rust: the bounds are whole seconds (`UInt64`), as `Tools.run(...)` takes its deadline; `announces` takes the
# signers as an `Optional[Signers]` and the presence of a tool is a file of the host (`is_file` of the real path).
# =============================================================================

from hostkeeper_config.names import ServiceName, Version
from hostkeeper_launchd.label import Label
from hostkeeper_proto.release import Manifest

from hostkeeper_install._sys import is_file
from hostkeeper_install.host import Host
from hostkeeper_install.installer import StageOrder
from hostkeeper_install.macos_signers import Signers
from hostkeeper_install.outcome import Failure, Reason
from hostkeeper_install.tools import Tool

comptime ARTIFACT = "artifact"
"""The kept, verified `.pkg` in a version directory."""
comptime TREE = "tree"
"""The component's payload in a version directory, standing for `/`."""
comptime META = "macos-pkg"
"""The component's `PackageInfo` and `Bom` in a version directory."""
comptime INSTALLER_PKG = "artifact.pkg"
"""The kept `.pkg` under the name `installer` takes, in `META`: a hard link of `ARTIFACT`, made by `stage` and sealed with the
rest. `installer -pkg` refuses a path that does not end in `.pkg`."""


struct Bounds(Copyable, Equatable, Movable):
    """The bounds of the installer's steps (the manifest's `installer_bounds`), in seconds; each tool run of a step is waited
    for at most the step's bound."""

    var stage: UInt64
    var activate: UInt64
    var remove: UInt64

    def __init__(out self, stage: UInt64, activate: UInt64, remove: UInt64):
        self.stage = stage
        self.activate = activate
        self.remove = remove

    def __eq__(self, other: Self) -> Bool:
        return self.stage == other.stage and self.activate == other.activate and self.remove == other.remove

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Order(Copyable, Movable):
    """What an order says that `macos-pkg` acts on."""

    var service: ServiceName
    var version: Version
    """The order's `desired.version`, which the package's `PackageInfo` must carry."""
    var identifier: String
    """The entry's manifest's `package`: the component's identifier."""
    var run: List[Label]
    """The entry's manifest's `run`: the launchd labels of the jobs the package installs."""
    var bounds: Bounds
    var hook: Optional[String]
    """The program of the entry's manifest's `hook.command` (its first word, an absolute path), when the command is not
    empty: `stage` checks that the payload installs it as an executable regular file."""

    def __init__(
        out self,
        var service: ServiceName,
        var version: Version,
        identifier: String,
        var run: List[Label],
        var bounds: Bounds,
        var hook: Optional[String],
    ):
        self.service = service^
        self.version = version^
        self.identifier = identifier.copy()
        self.run = run^
        self.bounds = bounds^
        self.hook = hook^

    @staticmethod
    def of(stage: StageOrder) raises Failure -> Order:
        """The order of A6's `stage` as `macos-pkg` acts on it: its entry's manifest's `package` (the identifier), `run` (the
        jobs), `installer_bounds` and `hook.command`'s program. An order with no entry, or whose entry names a repository, a
        package version or an attestation (a `macos-pkg` entry carries none: packages-native.md section 10.3), is
        `order_invalid`; a manifest missing what `macos-pkg` needs is `manifest_invalid`."""
        if not stage.entry:
            raise Failure(Reason.ORDER_INVALID, "a macos-pkg order carries no entry")
        ref entry = stage.entry.value()
        if entry.repository:
            raise Failure(Reason.ORDER_INVALID, "a macos-pkg entry names a repository")
        if entry.package_version:
            raise Failure(Reason.ORDER_INVALID, "a macos-pkg entry names a package version")
        if entry.attestation:
            raise Failure(Reason.ORDER_INVALID, "a macos-pkg entry carries an attestation")
        if not entry.manifest:
            raise Failure(Reason.MANIFEST_INVALID, "the entry carries no manifest")
        ref manifest = entry.manifest.value()
        if not manifest.package or manifest.package.value().byte_length() == 0:
            raise Failure(Reason.MANIFEST_INVALID, "the manifest names no package")
        var identifier = manifest.package.value().copy()
        var run = run_of(manifest)
        if not manifest.installer_bounds:
            raise Failure(Reason.MANIFEST_INVALID, "the manifest has no installer_bounds")
        ref bounds = manifest.installer_bounds.value()
        var hook = Optional[String]()
        if manifest.hook and len(manifest.hook.value().command) > 0:
            var program = manifest.hook.value().command[0].copy()
            if not program.startswith("/"):
                raise Failure(
                    Reason.MANIFEST_INVALID,
                    'the hook command\'s program "' + program + '" is not an absolute path',
                )
            hook = Optional[String](program^)
        return Order(
            stage.service.copy(),
            stage.version.copy(),
            identifier,
            run^,
            Bounds(bounds.stage_secs, bounds.activate_secs, bounds.remove_secs),
            hook^,
        )

    def runs(self, label: Label) -> Bool:
        """Whether `label` is one of the order's `run` labels."""
        for one in self.run:
            if one == label:
                return True
        return False


def run_of(manifest: Manifest) raises Failure -> List[Label]:
    """The launchd labels of a manifest's `run`; a label that does not parse is `manifest_invalid`."""
    var out = List[Label]()
    for label in manifest.run:
        try:
            out.append(Label.parse(label))
        except e:
            raise Failure(Reason.MANIFEST_INVALID, 'the run label "' + label + '": ' + String(e))
    return out^


def announces(host: Host, signers: Optional[Signers]) -> Bool:
    """Whether a Mac announces `macos-pkg`: `installer` and `pkgutil` are present under `host`, and the signers file named at
    least one signer (a file the loader refused stopped the start)."""
    return (
        Bool(signers)
        and is_file(host.real(Tool.INSTALLER.path()))
        and is_file(host.real(Tool.PKGUTIL.path()))
    )
