# =============================================================================
# macos_pkg.mojo -- the `macos-pkg` installer (packages-repositories.md section 4.7): a service from a signed flat `.pkg`,
# installed by `installer` as root.
#
# An artifact installer: the core fetches the `.pkg` and checks its size and digest against the entry's pin before any step here
# reads a byte of it (a `macos-pkg` entry carries no attestation; the pin and the package's signature are the whole check,
# packages-native.md section 10.3), gives `stage` the file and a staging directory, then walks, checks (`MacVerify`) and seals
# what `stage` made, and switches `current` after `activate`. The order is A6's `StageOrder`, read by `Order.of`. The steps:
#
#   stage     The identifier no other service records; `pkgutil --check-signature` against the host's signers; `pkgutil
#             --expand-full`; the shape of the expansion; the `Bom` against the payload, and the jobs; the manifest's hook
#             program, an executable regular file of the payload; `artifact`, `tree/` and `macos-pkg/{PackageInfo,Bom,
#             artifact.pkg}` in the staging directory.
#   activate  Under the installer lock: the parents of the payload paths safe, no payload file another receipt lists, the record
#             pending, `installer -allowUntrusted -pkg <dir>/macos-pkg/artifact.pkg -target /` (which runs the package's
#             scripts), the receipt's version and every installed file proved against `tree/`, the files of the version it
#             replaces that this one does not list deleted, then the created directories left empty, the `run` labels enabled
#             and each label the replaced version's `run` named that this one's does not, and whose plist this one does not
#             ship, disabled, the record done. A rollback is the `activate` of the kept previous version.
#   retire    The version directory and its seal deleted; no tool runs.
#   remove    Under the lock: every file and link the receipt or a kept version's `Bom` lists, changed or not, but one another
#             receipt lists or one under a linked parent; the created directories left empty, deepest first; `pkgutil
#             --forget`.
#
# `macos_drift.observe` is the observer's check at every heartbeat, with no tool run.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/macos_pkg/mod.rs (the struct `MacosPkg` and its methods).
#
# Deviations from the Rust: `MacosInstaller` holds its ports by value (`MacosPorts`) and its methods call the steps of
# `macos_stage`, `macos_activate` and `macos_remove`; a directory is a `String`; a deadline is whole seconds.
# =============================================================================

from hostkeeper_launchd.label import Label

from hostkeeper_install.lock import InstallerLock
from hostkeeper_install.host import Host
from hostkeeper_install.macos_activate import Activated, Replaced, activate as activate_step, enable as enable_step
from hostkeeper_install.macos_order import Order
from hostkeeper_install.macos_ports import MacosPorts
from hostkeeper_install.macos_record import PkgRecords
from hostkeeper_install.macos_remove import remove as remove_step, retire as retire_step
from hostkeeper_install.macos_signers import Signers
from hostkeeper_install.macos_stage import stage as stage_step
from hostkeeper_install.outcome import Failure
from hostkeeper_install.tools import Tools


struct MacosInstaller[T: Tools, R: PkgRecords](Copyable, Movable):
    """The installer, over the host's tools, file system, records, lock and signers."""

    var ports: MacosPorts[Self.T, Self.R]

    def __init__(
        out self, var tools: Self.T, var host: Host, var records: Self.R, var lock: InstallerLock, var signers: Signers
    ):
        self.ports = MacosPorts[Self.T, Self.R](tools^, host^, records^, lock^, signers^)

    def stage(self, order: Order, artifact: String, staging: String) raises Failure:
        """Stages `order`'s verified package at `artifact` into `staging`, an empty directory of the version's."""
        stage_step(self.ports, order, artifact, staging)

    def activate(self, order: Order, dir: String, from_: Optional[Replaced]) raises Failure -> Activated:
        """Activates the version staged at `dir`; `from_` is the version it replaces, or rolls back from."""
        return activate_step(self.ports, order, dir, from_)

    def enable(self, label: Label, deadline_secs: UInt64) raises Failure:
        """`launchctl enable system/<label>`."""
        enable_step(self.ports, label, deadline_secs)

    def remove(self, order: Order, kept: List[String]) raises Failure:
        """Removes `order`'s service; `kept` are the version directories still on the host."""
        remove_step(self.ports, order, kept)

    def retire(self, dir: String) raises Failure:
        """Deletes the version directory `dir` and its seal; no tool runs."""
        retire_step(dir)
