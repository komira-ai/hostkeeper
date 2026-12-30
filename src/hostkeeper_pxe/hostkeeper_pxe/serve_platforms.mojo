# =============================================================================
# serve_platforms.mojo -- the one platform under its three spellings.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/platforms.rs: `BootPlatform` (a sealed boot set), `LinuxPlatform` (a menu and a
# seed, `hostkeeper_pxe_seed`) and `Platform` (a packet, `hostkeeper_pxe_packets`, and the release). Only the two Linux
# platforms boot from the network.
#
# Where this differs from the Rust: the set of platforms the server has a boot set for is a `List[LinuxPlatform]` where Rust
# holds a `BTreeSet`; `has_platform` is its `contains`.
# =============================================================================

from hostkeeper_pxe.platform import BootPlatform
from hostkeeper_pxe_packets.arch import BootSets, LoaderNames
from hostkeeper_pxe_packets.dhcp import Mode
from hostkeeper_pxe_seed.inputs import LinuxPlatform
from hostkeeper_pxe_seed.menu import Mode as MenuMode
from hostkeeper_wire import Platform


def linux_of_boot(platform: BootPlatform) -> LinuxPlatform:
    """The platform of a sealed boot set."""
    if platform == BootPlatform.LINUX_X86_64:
        return LinuxPlatform.X86_64
    return LinuxPlatform.ARM64


def wire_of(platform: LinuxPlatform) -> Platform:
    """The release's spelling of a Linux platform."""
    if platform == LinuxPlatform.X86_64:
        return Platform.LINUX_X86_64
    return Platform.LINUX_ARM64


def loaders_of(platform: LinuxPlatform) -> LoaderNames:
    """The names a Linux platform's boot loaders are served by. Both Linux platforms have them (`LoaderNames.of`); the empty
    names of the fallback match no sealed file, so a platform without them could never pass the seal check."""
    var found = LoaderNames.of(wire_of(platform))
    if found:
        return found.value().copy()
    return LoaderNames(String(), String())


def menu_mode(mode: Mode) -> MenuMode:
    """The menu crate's spelling of the mode."""
    if mode == Mode.PROXY:
        return MenuMode.PROXY
    return MenuMode.ROUTER


def boot_sets(platforms: List[LinuxPlatform]) -> BootSets:
    """The boot sets of the packet crate for `platforms`. Every Linux platform has boot loaders (`BootSets.new(...)` refuses
    only a Mac's), so the fallback, no boot set, is never taken."""
    var wired = List[Platform]()
    for i in range(len(platforms)):
        wired.append(wire_of(platforms[i]))
    try:
        return BootSets.new(wired)
    except:
        return BootSets()


def has_platform(platforms: List[LinuxPlatform], platform: LinuxPlatform) -> Bool:
    """Whether `platform` is among `platforms`."""
    for i in range(len(platforms)):
        if platforms[i] == platform:
            return True
    return False


def boot_of(platform: LinuxPlatform) -> BootPlatform:
    """The sealed boot set's spelling of a Linux platform."""
    if platform == LinuxPlatform.X86_64:
        return BootPlatform.LINUX_X86_64
    return BootPlatform.LINUX_ARM64
