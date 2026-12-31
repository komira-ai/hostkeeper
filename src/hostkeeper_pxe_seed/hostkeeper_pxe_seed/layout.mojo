# =============================================================================
# layout.mojo -- where the files a menu and a seed name are served.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-seed/src/layout.rs: the contract between
# this package and `pxe serve`, which serves each of these paths and refuses
# every other.
#
# By TFTP, below GRUB's `$prefix`: the fixed `grub.cfg`, and the menu of a MAC at
# `hostkeeper/<grub cpu>/<mac>` (`MENU_DIR`). By HTTP, at the names the release's
# `netboot.json` serves them as (network-install.md section 5): the kernel
# `/vmlinuz-<platform>`, the initrd `/initrd-<platform>`, and the live-server ISO
# under its own file name (`IsoName`); then the deb of each platform under
# `/deb/`, and each machine's seed under `/seed/<mac>/`.
#
# On a seed volume, the second boot medium of the same install (a USB stick
# written by `pxe seed-image`): the volume label `VOLUME_LABEL`, and at the
# volume's root `user-data`, `meta-data` and the platform's deb as `VOLUME_DEB`.
#
# Rust's `const fn` returning `&'static str` is a function returning a `String`.
# =============================================================================

from hostkeeper_enrollment.names import MacAddress
from hostkeeper_pxe_seed.inputs import IsoName, LinuxPlatform

comptime MENU_DIR = "hostkeeper"
"""The directory, below GRUB's `$prefix`, that holds the menu of each MAC."""

comptime NO_MIRROR_PATH = "/no-mirror/"
"""The one apt mirror a seed names: a path the boot server never serves. The installer finds no usable mirror, so it
installs from the ISO's own pool (`fallback: offline-install`) and reaches no archive on the internet."""

comptime VOLUME_LABEL = "CIDATA"
"""The volume label of a seed volume: the one a NoCloud datasource looks for, `CIDATA`. The installer's environment
names the volume `/dev/disk/by-label/CIDATA`."""

comptime VOLUME_DEB = "hostkeeper.deb"
"""The file name of the platform's hostkeeper deb at the root of a seed volume."""


def kernel_path(platform: LinuxPlatform) -> String:
    """The HTTP path of the platform's kernel: `/` and its served name in `netboot.json`, `vmlinuz-<platform>`."""
    if platform == LinuxPlatform.X86_64:
        return String("/vmlinuz-linux-x86_64")
    return String("/vmlinuz-linux-arm64")


def initrd_path(platform: LinuxPlatform) -> String:
    """The HTTP path of the platform's initrd: `/` and its served name in `netboot.json`, `initrd-<platform>`."""
    if platform == LinuxPlatform.X86_64:
        return String("/initrd-linux-x86_64")
    return String("/initrd-linux-arm64")


def iso_path(iso: IsoName) -> String:
    """The HTTP path of a live-server ISO: `/` and its served name."""
    return String("/", iso.as_str())


def deb_path(platform: LinuxPlatform) -> String:
    """The HTTP path of the platform's hostkeeper deb."""
    if platform == LinuxPlatform.X86_64:
        return String("/deb/hostkeeper_amd64.deb")
    return String("/deb/hostkeeper_arm64.deb")


def seed_dir(mac: MacAddress) -> String:
    """The HTTP directory of a machine's seed, `/seed/<mac>/`, which holds `user-data` and `meta-data`. The MAC is in
    its one spelling, lower-case and colon-separated."""
    return String("/seed/", mac, "/")
