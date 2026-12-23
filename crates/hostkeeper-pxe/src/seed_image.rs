//! `pxe seed-image`: the seed of one recorded machine, written as a seed volume image
//! ([`crate::volume`]) for a server that cannot network boot. The operator writes the image to a
//! second USB stick (or to a partition beside the Ubuntu ISO) and boots the machine from the
//! Ubuntu ISO with the stick in: the installer finds the volume by its label, `CIDATA`, and
//! installs as a network boot would, from the same seed but for the one late-command that copies
//! the deb from the volume ([`DebSource::Volume`]).
//!
//! It is made from what `serve` makes the network seed from, read the way `serve` reads it:
//!
//! 1. Nothing may be at `--output` yet: an image is never written over a file.
//! 2. The settings file `--settings` names, owned by the starting user (root on a host), its
//!    `[serve]` table parsed by `serve`'s own parser with `--dir`; then the files the table names
//!    ([`read_seed_common`]: the daemon config with the daemon's loader, the repository directory,
//!    the SSH keys, the extra partitions and kernel parameters), the coordinator's CA and the
//!    operator token.
//! 3. The sealed directory `--dir`, checked against its seal as `serve` checks it at its start
//!    ([`Sealed::open`]): a file of another size or digest than the seal names, the deb included,
//!    refuses the image.
//! 4. One read of the coordinator, and the answer set of it ([`answers`]), as `serve` would
//!    answer a proxy-mode menu of the machine: the record of `--host-id` must hold `--mac`,
//!    no other record may hold that MAC, the record's platform must be one this server installs,
//!    and, unless `--reinstall` (or the table's `reinstall`) names its host id, the record is not
//!    enrolled, no host holds its host id, its approval window is open and no pending request
//!    matches it. Each `--reinstall` must name a record. The machine's install is then chosen
//!    as that menu chooses it, for `--platform`, or the record's platform when not given.
//! 5. The seed of that install ([`seed`]), with the boot server's address and HTTP port of the
//!    table (`address`, `http-listen`), the deb from the volume; then the image, written to a
//!    staging file beside `--output` (mode 0600), synced, and renamed to `--output` only if
//!    nothing is there by then. The deb is copied from the descriptor the seal check opened, and
//!    its SHA-256 as copied must be the seal's. Any refusal removes the staging file, so a run
//!    that fails leaves no image and no part of one.
//!
//! It runs as the starting user throughout. Unlike `serve`, it binds no socket and reads no
//! packet from the LAN, so it does not drop its privileges: the one peer it reads is the
//! coordinator, over TLS that trusts the coordinator's CA alone, and it writes the one file it is
//! told to.

use std::collections::BTreeSet;
use std::fs::OpenOptions;
use std::io::{BufWriter, Write};
use std::net::SocketAddrV4;
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;

use hostkeeper_pxe_packets::dhcp::Mode;
use hostkeeper_pxe_seed::inputs::{BootServer, LinuxPlatform};
use hostkeeper_pxe_seed::layout::{MENU_DIR, VOLUME_LABEL, deb_path};
use hostkeeper_pxe_seed::menu::{Install, MenuChoice, MenuRequest, Mode as MenuMode};
use hostkeeper_pxe_seed::seed::{DebSource, SeedInputs, seed};
use hostkeeper_wire::HostId;
use hostkeeper_wire::secret::read_token;
use rustix::fs::{CWD, RenameFlags, renameat_with};

use crate::cli::{SeedImageFlags, serve_flags};
use crate::serve::answers::{RunFacts, answers};
use crate::serve::inventory::{Coordinator, Snapshot};
use crate::serve::platforms::linux_of_boot;
use crate::serve::sealed::OpenFile;
use crate::serve::{Sealed, SeedCommon, check_reinstall, read_seed_common, shown};
use crate::settings;
use crate::volume::{self, Volume};

/// The mode of the image file: the starting user's alone, as the daemon config it carries is.
const IMAGE_MODE: u32 = 0o600;

/// Writes the seed volume `flags` ask for, reading the settings file and the daemon config as
/// files `owner` owns (root, 0, on a host); returns the line that says what was written.
///
/// # Errors
/// The line that says why nothing was written.
pub(crate) fn seed_image(flags: &SeedImageFlags, owner: u32) -> Result<String, String> {
    if flags.output.symlink_metadata().is_ok() {
        return Err(shown(
            &flags.output,
            &"something is there already: name a new file",
        ));
    }
    let table = settings::read(&flags.settings, owner)?;
    let serve = serve_flags(&flags.settings, &table.serve, &flags.dir)?;
    let common = read_seed_common(&serve, owner)?;
    let ca_pem = std::fs::read(&serve.ca_file).map_err(|e| shown(&serve.ca_file, &e))?;
    let token = read_token(&serve.token_file).map_err(|e| e.to_string())?;
    let sealed = Sealed::open(&flags.dir).map_err(|e| shown(&flags.dir, &e))?;
    let server = BootServer::new(SocketAddrV4::new(serve.address, serve.http_listen.port()))
        .map_err(|e| format!("--address {}: {e}", serve.address))?;
    let snapshot = read_inventory(&serve.coordinator, &ca_pem, &token)?;
    let reinstall: BTreeSet<HostId> = serve
        .reinstall
        .iter()
        .chain(&flags.reinstall)
        .cloned()
        .collect();
    check_reinstall(&reinstall, &snapshot)?;
    let install = install_of(flags, &snapshot, &sealed, &reinstall)?;
    let made = seed_of(&install, server, &common);
    let deb = deb_of(&sealed, install.platform())?;
    let volume = Volume {
        user_data: &made.user_data,
        meta_data: &made.meta_data,
        deb: &deb,
    };
    let bytes = write_image(&flags.output, &volume)?;
    Ok(format!(
        "wrote {}: the seed volume {VOLUME_LABEL} of host {} ({}, {}), {bytes} bytes, with the deb of hostkeeper {} (SHA-256 {})",
        flags.output.display(),
        install.record().host_id,
        install.mac(),
        install.platform(),
        sealed.version(),
        deb.sha256(),
    ))
}

/// One read of the coordinator at `endpoint`, trusting `ca_pem` alone, with `token`.
fn read_inventory(endpoint: &str, ca_pem: &[u8], token: &str) -> Result<Snapshot, String> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| format!("cannot start the runtime: {e}"))?;
    runtime.block_on(async {
        let coordinator = Coordinator::new(endpoint, ca_pem, token).map_err(|e| e.to_string())?;
        coordinator
            .snapshot()
            .await
            .map_err(|e| format!("the coordinator could not be read: {e}"))
    })
}

/// The install of the machine `flags` name, as `serve` would choose it for a proxy-mode menu of
/// its MAC asked for by the GRUB of its platform, or why it is refused.
fn install_of(
    flags: &SeedImageFlags,
    snapshot: &Snapshot,
    sealed: &Sealed,
    reinstall: &BTreeSet<HostId>,
) -> Result<Install, String> {
    let machine = format!("host {}, MAC {}", flags.host_id, flags.mac);
    let Some(record) = snapshot
        .records
        .iter()
        .find(|record| record.host_id == flags.host_id)
    else {
        return Err(format!("{machine}: no inventory record has that host id"));
    };
    if !record.data_macs.contains(&flags.mac) {
        return Err(format!(
            "{machine}: the record of host {} does not hold that MAC",
            record.host_id
        ));
    }
    let platforms: BTreeSet<LinuxPlatform> = sealed.platforms().collect();
    let set = answers(
        snapshot,
        &RunFacts {
            mode: Mode::Proxy,
            platforms: &platforms,
            reinstall,
            seeded: &BTreeSet::new(),
        },
    );
    if !set.menus.contains_key(&flags.mac) {
        return Err(format!(
            "{machine}: not installed: {}",
            set.why_not(flags.mac.octets())
        ));
    }
    let platform = match (flags.platform.map(linux_of_boot), record.platform) {
        (Some(given), Some(recorded)) if given != recorded => {
            return Err(format!(
                "{machine}: the record's platform is {recorded}, and --platform says {given}"
            ));
        }
        (given, recorded) => given.or(recorded),
    };
    let Some(platform) = platform else {
        return Err(format!(
            "{machine}: the record states no platform: give --platform linux-x86_64 or linux-arm64"
        ));
    };
    if !platforms.contains(&platform) {
        return Err(format!(
            "{machine}: {platform} has no boot set in {}",
            flags.dir.display()
        ));
    }
    let path = format!("{MENU_DIR}/{}/{}", platform.grub_cpu(), flags.mac);
    let choice = MenuRequest::parse(&path)
        .map(|request| request.choose(MenuMode::Proxy, &|mac| set.menus.get(&mac)));
    // The MAC is in the answer set, the platform is one with a boot set and agrees with the
    // record's: the menu of `path` installs it.
    match choice {
        Some(MenuChoice::Install(install)) => Ok(install),
        _ => Err(format!("{machine}: a menu of {path} would not install it")),
    }
}

/// The volume seed of `install`: the network seed `serve` would serve for it from `common` and
/// `server`, with the deb taken from the volume.
fn seed_of(
    install: &Install,
    server: BootServer,
    common: &SeedCommon,
) -> hostkeeper_pxe_seed::seed::Seed {
    seed(&SeedInputs {
        install,
        server,
        deb_source: DebSource::Volume,
        daemon_config: &common.daemon_config,
        keys: &common.keys,
        install_disk: &common.install_disk,
        serial_console: common.serial_console.as_ref(),
        repositories: common.repositories.as_ref(),
        extra_partitions: &common.extra_partitions,
        kernel_parameters: &common.kernel_parameters,
    })
}

/// The sealed deb of `platform`.
fn deb_of(sealed: &Sealed, platform: LinuxPlatform) -> Result<std::sync::Arc<OpenFile>, String> {
    let name = deb_path(platform).trim_start_matches('/');
    sealed
        .file(name)
        .ok_or_else(|| format!("{name}: the seal names no deb of {platform}"))
}

/// Writes the image of `volume` to a staging file beside `output`, syncs it and renames it to
/// `output` unless something is there by then; returns its size. On any refusal the staging file
/// is removed.
///
/// # Errors
/// The line that says why: the staging file, the write, a deb whose SHA-256 as copied is not the
/// seal's, or the rename.
pub(crate) fn write_image(output: &Path, volume: &Volume<'_>) -> Result<u64, String> {
    let Some(name) = output.file_name() else {
        return Err(shown(output, &"names no file"));
    };
    let staging = output.with_file_name(format!(
        ".{}.{}.partial",
        name.to_string_lossy(),
        std::process::id()
    ));
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(IMAGE_MODE)
        .open(&staging)
        .map_err(|e| shown(&staging, &e))?;
    let written = (|| {
        let mut out = BufWriter::new(&mut file);
        let digest = volume::write(volume, &mut out).map_err(|e| shown(output, &e))?;
        out.flush().map_err(|e| shown(output, &e))?;
        drop(out);
        if digest != volume.deb.sha256() {
            return Err(format!(
                "{}: its SHA-256 as copied onto the volume is {digest}, and the seal says {}: the deb changed after the seal was checked",
                volume.deb.name(),
                volume.deb.sha256()
            ));
        }
        file.sync_all().map_err(|e| shown(output, &e))?;
        let bytes = file.metadata().map_err(|e| shown(output, &e))?.len();
        renameat_with(CWD, &staging, CWD, output, RenameFlags::NOREPLACE)
            .map_err(|e| shown(output, &std::io::Error::from(e)))?;
        Ok(bytes)
    })();
    if written.is_err() {
        let _ = std::fs::remove_file(&staging);
    }
    written
}

#[cfg(test)]
#[path = "seed_image_tests.rs"]
pub(crate) mod tests;
