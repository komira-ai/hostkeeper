# =============================================================================
# collect_proto.mojo -- makers of the generated maintenance messages.
# =============================================================================
#
# Makers of the generated maintenance messages: they take every field positionally and have no default, no `__eq__`
# (hostkeeper_proto README), so the look, its joins and the tests make them here. Each maker's defaults are the Rust `Default`
# (empty text, 0, no presence, empty list). No Rust file ports here.
# =============================================================================

from hostkeeper_proto.agent_maintenance import (
    CommandLineToolsState,
    DueItem,
    FileVaultState,
    InstalledXcode,
    MacUpdateFacts,
    MaintainRefusal,
    MaintenanceHost,
    MaintenanceKind,
    MaintenanceProbe,
    MaintenanceReport,
    MaintenanceRunState,
    UpdateAccountState,
)


def new_host(
    os_name: String = "",
    os_version: String = "",
    os_build: String = "",
    hardware_serial: String = "",
    running_kernel: String = "",
    newest_kernel: String = "",
    boot_id: String = "",
    boot_unix: UInt64 = 0,
) -> MaintenanceHost:
    """A host's facts; every field not given is empty or 0."""
    return MaintenanceHost(
        os_name, os_version, os_build, hardware_serial, running_kernel, newest_kernel, boot_id, boot_unix
    )


def new_section_host(
    os_name: String,
    os_version: String,
    running_kernel: String,
    newest_kernel: String,
    boot_id: String,
    boot_unix: UInt64,
) -> MaintenanceHost:
    """The six fields a Linux host collector gives; the build and the serial are empty."""
    return new_host(os_name, os_version, "", "", running_kernel, newest_kernel, boot_id, boot_unix)


def new_due(
    kind: MaintenanceKind, from_: String, to: String, needs_reboot: Bool, label: String, security: Bool
) -> DueItem:
    """A due item with every field given."""
    return DueItem(kind, from_, to, needs_reboot, label, security)


def new_xcode(
    version: String = "", build: String = "", path: String = "", selected: Bool = False, foreign: Bool = False
) -> InstalledXcode:
    """An installed Xcode; every field not given is empty or false."""
    return InstalledXcode(version, build, path, selected, foreign)


def new_mac() -> MacUpdateFacts:
    """The Mac facts of a Mac that has said nothing: FileVault unspecified, nothing present, no conflict."""
    return MacUpdateFacts(
        FileVaultState(FileVaultState.FILE_VAULT_STATE_UNSPECIFIED),
        False,
        Optional[UInt64](),
        Optional[UpdateAccountState](),
        Optional[CommandLineToolsState](),
        List[String](),
    )


def new_report() -> MaintenanceReport:
    """`MaintenanceReport::default()`: no part, no entry, zeros."""
    return MaintenanceReport(
        Optional[MaintenanceHost](),
        List[InstalledXcode](),
        Optional[MacUpdateFacts](),
        List[DueItem](),
        UInt32(0),
        UInt64(0),
        UInt32(0),
        Optional[MaintenanceRunState](),
        String(),
        Optional[MaintenanceProbe](),
        List[MaintenanceKind](),
        Optional[MaintainRefusal](),
    )
