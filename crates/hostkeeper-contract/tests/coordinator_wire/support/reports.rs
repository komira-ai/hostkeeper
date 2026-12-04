//! The maintenance reports a stand-in host sends (`HeartbeatRequest.maintenance`): what a Mac or
//! a Linux host says it runs and what is due on it, with the facts that make a Mac eligible for
//! a macOS update (an update account that is an administrator with a Secure Token, FileVault
//! off, no device-management conflict).

use hostkeeper_proto::hostkeeper::agent::v1 as agent;

/// The report of a Mac running macOS `os_version` with each of `due` as a macOS update due on
/// it, `(from, to)`, each needing a reboot.
pub fn mac_report(os_version: &str, due: &[(&str, &str)]) -> agent::MaintenanceReport {
    agent::MaintenanceReport {
        host: Some(agent::MaintenanceHost {
            os_name: "macOS".to_owned(),
            os_version: os_version.to_owned(),
            os_build: "25B78".to_owned(),
            hardware_serial: "C02CONTRACT1".to_owned(),
            boot_id: "boot-1".to_owned(),
            boot_unix: 1,
            ..agent::MaintenanceHost::default()
        }),
        mac: Some(agent::MacUpdateFacts {
            filevault: agent::FileVaultState::Off as i32,
            authrestart_supported: false,
            data_free_bytes: Some(200 << 30),
            update_account: Some(agent::UpdateAccountState {
                present: true,
                admin: true,
                secure_token: true,
                hidden: true,
            }),
            command_line_tools: Some(agent::CommandLineToolsState {
                receipt: true,
                files: true,
                version: "26.0".to_owned(),
            }),
            mdm_conflicts: Vec::new(),
        }),
        due: due
            .iter()
            .map(|(from, to)| agent::DueItem {
                kind: agent::MaintenanceKind::Macos as i32,
                from: (*from).to_owned(),
                to: (*to).to_owned(),
                needs_reboot: true,
                label: format!("macOS {to}"),
                security: false,
            })
            .collect(),
        looked_unix: 1,
        ..agent::MaintenanceReport::default()
    }
}

/// The report of a Linux host with each of `due` as a package update due on it, `(from, to)`,
/// each a security update.
pub fn linux_report(due: &[(&str, &str)]) -> agent::MaintenanceReport {
    agent::MaintenanceReport {
        host: Some(agent::MaintenanceHost {
            os_name: "ubuntu".to_owned(),
            os_version: "24.04".to_owned(),
            running_kernel: "6.8.0-1".to_owned(),
            newest_kernel: "6.8.0-1".to_owned(),
            boot_id: "boot-1".to_owned(),
            boot_unix: 1,
            ..agent::MaintenanceHost::default()
        }),
        due: due
            .iter()
            .map(|(from, to)| agent::DueItem {
                kind: agent::MaintenanceKind::Linux as i32,
                from: (*from).to_owned(),
                to: (*to).to_owned(),
                needs_reboot: false,
                label: "openssl".to_owned(),
                security: true,
            })
            .collect(),
        looked_unix: 1,
        ..agent::MaintenanceReport::default()
    }
}
