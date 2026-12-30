# =============================================================================
# mac_start.mojo -- what a Mac's start does before and after it loads the daemon config.
# =============================================================================
#
# The port of the Mac's lines of `start_with` of crates/hostkeeper-daemon/src/cli.rs (lines 672 to 704):
#
#   * `render_managed`, before the config is loaded: when the host has managed preferences (`HostFiles.managed_config`, ...) the
#     daemon config is made from them if it is not there (`hostkeeper_daemon_mac.mac_config`), and the stores file and the signers
#     file are rendered from their domains when those are there (`mac_files`). A Linux host has none of the three paths and this
#     does nothing.
#   * `at_mac_start`, once the config is loaded: the Mac is kept awake as the config says (`keep_awake`) and macOS's own automatic
#     install of macOS updates is turned off (`auto_install`), each saying what it did on standard error. Neither fails the start.
#
# Deviations from the Rust:
#   * `at_mac_start` is called by the Mac's ports maker, once the state directories are made, where the Rust ran it before them
#     (nothing of the state directories is read by either).
#   * The Rust's `update_account_make::at_host_start` is not ported (the account's making is step H23).
#   * The kind of host is not an argument: the Rust passed `platform.kind` to each step and they did nothing off a Mac; here the
#     Mac's maker is the only caller.
# =============================================================================

from hostkeeper_config.daemon import DaemonConfig

from hostkeeper_daemon_mac.auto_install import at_host_start as auto_install_at_host_start
from hostkeeper_daemon_mac.keep_awake import at_host_start as keep_awake_at_host_start
from hostkeeper_daemon_mac.mac_config import at_start as mac_config_at_start
from hostkeeper_daemon_mac.mac_files import macos_pkg as render_macos_pkg
from hostkeeper_daemon_mac.mac_files import stores as render_stores

from hostkeeper_daemon.host_files import HostFiles
from hostkeeper_daemon.settings import Settings
from hostkeeper_daemon.start_error import StartError


def render_managed(settings: Settings, files: HostFiles) raises StartError:
    """The daemon config, the stores file and the signers file made from the managed preferences of `files`, each as far as
    `files` names its managed path (and, for the signers file, its target). The first failure stops the start:
    `StartError.mac_config` or `StartError.mac_files`."""
    if files.managed_config:
        try:
            mac_config_at_start(files.managed_config.value(), settings.config, settings.trusted_uid)
        except e:
            raise StartError.mac_config(String(e))
    if files.managed_stores:
        try:
            _ = render_stores(files.managed_stores.value(), files.stores, settings.trusted_uid)
        except e:
            raise StartError.mac_files(String(e))
    if files.managed_macos_pkg and files.macos_pkg_signers:
        try:
            _ = render_macos_pkg(files.managed_macos_pkg.value(), files.macos_pkg_signers.value(), settings.trusted_uid)
        except e:
            raise StartError.mac_files(String(e))


def at_mac_start(config: DaemonConfig):
    """The Mac's own settings at the start: kept awake as `config` says, and macOS's automatic install of macOS updates off."""
    _ = keep_awake_at_host_start(config)
    _ = auto_install_at_host_start()
