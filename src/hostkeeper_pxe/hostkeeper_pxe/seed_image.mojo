# =============================================================================
# seed_image.mojo -- `pxe seed-image`: the seed of one recorded machine, written as a seed volume image (volume.mojo) for a
# server that cannot network boot. The operator writes the image to a second USB stick (or to a partition beside the Ubuntu
# ISO) and boots the machine from the Ubuntu ISO with the stick in: the installer finds the volume by its label, `CIDATA`, and
# installs as a network boot would, from the same seed but for the one late-command that copies the deb from the volume
# (`DebSource.VOLUME`).
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/seed_image.rs. It is made from what `serve` makes the network seed from, read the way
# `serve` reads it:
#
#   1. Nothing may be at `--output` yet: an image is never written over a file.
#   2. The settings file `--settings` names, owned by the starting user (root on a host), its `[serve]` table parsed by
#      `serve`'s own parser with `--dir`; then the files the table names (`read_seed_common`: the daemon config with the
#      daemon's loader, the repository directory, the SSH keys, the extra partitions and kernel parameters), the coordinator's
#      CA and the operator token.
#   3. The sealed directory `--dir`, checked against its seal as `serve` checks it at its start (`Sealed.open(...)`): a file of
#      another size or digest than the seal names, the deb included, refuses the image.
#   4. One read of the coordinator, and the answer set of it (`answers`), as `serve` would answer a proxy-mode menu of the
#      machine: the record of `--host-id` must hold `--mac`, no other record may hold that MAC, the record's platform must be
#      one this server installs, and, unless `--reinstall` (or the table's `reinstall`) names its host id, the record is not
#      enrolled, no host holds its host id, its approval window is open and no pending request matches it. Each `--reinstall`
#      must name a record. The machine's install is then chosen as that menu chooses it, for `--platform`, or the record's
#      platform when not given.
#   5. The seed of that install (`seed`), with the boot server's address and HTTP port of the table (`address`,
#      `http-listen`), the deb from the volume; then the image, written to a staging file beside `--output` (mode 0600),
#      synced, and moved to `--output` only if nothing is there by then. The deb is copied from the descriptor the seal check
#      opened, and its SHA-256 as copied must be the seal's. Any refusal removes the staging file, so a run that fails leaves
#      no image and no part of one.
#
# It runs as the starting user throughout. Unlike `serve`, it binds no socket and reads no packet from the LAN, so it does not
# drop its privileges: the one peer it reads is the coordinator, over TLS that trusts the coordinator's CA alone, and it writes
# the one file it is told to.
#
# Where this differs from the Rust: komira's `libc` has no `renameat` with `RENAME_NOREPLACE`, so the move to `--output` is
# made by making `--output` first, exclusively (`O_EXCL`, so a file that is there is never replaced and the refusal is the
# operating system's "File exists"), and renaming the staging file over that empty file, which the run made itself; a run that
# fails after making it removes it. `Path::file_name`'s reading of `--output` is made by hand (`_file_name`).
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_enrollment.names import MacAddress
from hostkeeper_pxe_packets.dhcp import Mode
from hostkeeper_pxe_seed.inputs import BootServer, LinuxPlatform, SocketAddrV4
from hostkeeper_pxe_seed.layout import MENU_DIR, VOLUME_LABEL, deb_path
from hostkeeper_pxe_seed.menu import Install, MenuRequest
from hostkeeper_pxe_seed.seed import DebSource, Seed, SeedInputs, seed
from hostkeeper_steps._sys import fstat_fd, lstat, read_file, rename, unlink_if_there
from hostkeeper_wire import HostId
from hostkeeper_wire.secret import read_token

from hostkeeper_pxe._sys import create_new
from hostkeeper_pxe._text import tail
from hostkeeper_pxe.fetch import FdSink
from hostkeeper_pxe.seed_image_flags import SeedImageFlags
from hostkeeper_pxe.serve import SeedCommon, check_reinstall, read_seed_common, shown, sorted_unique
from hostkeeper_pxe.serve_answers import MenuAnswers, RunFacts, answers, packet_mac
from hostkeeper_pxe.serve_flags import serve_flags
from hostkeeper_pxe.serve_inventory import Coordinator, Snapshot
from hostkeeper_pxe.serve_platforms import linux_of_boot
from hostkeeper_pxe.serve_sealed import OpenFile, Sealed
from hostkeeper_pxe.serve_server import menu_mode_of
from hostkeeper_pxe.serve_sys import current_pid
from hostkeeper_pxe.serve_text import Why, is_utf8
from hostkeeper_pxe.settings import Settings, read as read_settings
from hostkeeper_pxe.volume import Volume, write

comptime IMAGE_MODE: Int = 0o600
"""The mode of the image file: the starting user's alone, as the daemon config it carries is."""


def _there(path: String) -> Bool:
    """Whether anything is at `path`, a link that leads nowhere included."""
    try:
        return Bool(lstat(path))
    except:
        return False


def _read_inventory(endpoint: String, ca_pem: List[UInt8], token: String) raises Why -> Snapshot:
    """One read of the coordinator at `endpoint`, trusting `ca_pem` alone, with `token`."""
    var coordinator: Coordinator
    try:
        coordinator = Coordinator.new(endpoint, ca_pem, token)
    except e:
        raise Why(String(e))
    try:
        return coordinator.snapshot()
    except e:
        raise Why(String("the coordinator could not be read: ", e))


struct Chosen(Copyable, Movable):
    """The install of the machine the flags name, and the sealed deb of its platform."""

    var install: Install
    var deb: ArcPointer[OpenFile]

    def __init__(out self, var install: Install, var deb: ArcPointer[OpenFile]):
        self.install = install^
        self.deb = deb^


def install_of(flags: SeedImageFlags, snapshot: Snapshot, sealed: Sealed, reinstall: List[HostId]) raises Why -> Chosen:
    """The install of the machine `flags` name, as `serve` would choose it for a proxy-mode menu of its MAC asked for by the
    GRUB of its platform, and the sealed deb of that platform; or why it is refused."""
    var machine = String("host ", flags.host_id, ", MAC ", flags.mac)
    var found = Optional[Int]()
    for i in range(len(snapshot.records)):
        if snapshot.records[i].host_id == flags.host_id:
            found = Optional[Int](i)
            break
    if not found:
        raise Why(String(machine, ": no inventory record has that host id"))
    var record = snapshot.records[found.value()].copy()
    var holds = False
    for i in range(len(record.data_macs)):
        if record.data_macs[i] == flags.mac:
            holds = True
    if not holds:
        raise Why(String(machine, ": the record of host ", record.host_id, " does not hold that MAC"))
    var platforms = List[LinuxPlatform]()
    var boot_platforms = sealed.platforms()
    for i in range(len(boot_platforms)):
        platforms.append(linux_of_boot(boot_platforms[i]))
    var set = answers(snapshot, RunFacts(Mode.PROXY, platforms^, reinstall.copy(), List[MacAddress]()))
    if not set.menus.get(packet_mac(flags.mac)):
        raise Why(String(machine, ": not installed: ", set.why_not(packet_mac(flags.mac))))
    var given = Optional[LinuxPlatform]()
    if flags.platform:
        given = Optional[LinuxPlatform](linux_of_boot(flags.platform.value()))
    if Bool(given) and Bool(record.platform) and not (given.value() == record.platform.value()):
        raise Why(
            String(
                machine,
                ": the record's platform is ",
                record.platform.value(),
                ", and --platform says ",
                given.value(),
            )
        )
    var platform = given.copy()
    if not platform:
        platform = record.platform.copy()
    if not platform:
        raise Why(
            String(machine, ": the record states no platform: give --platform linux-x86_64 or linux-arm64")
        )
    var chosen = platform.value()
    # A platform has a boot set exactly when the seal names its files, its deb among them.
    var deb = sealed.file(tail(deb_path(chosen), 1))
    if not deb:
        raise Why(String(machine, ": ", chosen, " has no boot set in ", flags.dir))
    var path = String(MENU_DIR, "/", chosen.grub_cpu(), "/", flags.mac)
    var request = MenuRequest.parse(path)
    if request:
        var lookup = MenuAnswers(set.menus.copy())
        var choice = request.value().choose(menu_mode_of(Mode.PROXY), lookup)
        # The MAC is in the answer set, the platform is one with a boot set and agrees with the record's: the menu of `path`
        # installs it.
        if choice.is_install():
            return Chosen(choice.install.value().copy(), deb.value().copy())
    raise Why(String(machine, ": a menu of ", path, " would not install it"))


def seed_of(install: Install, server: BootServer, common: SeedCommon) -> Seed:
    """The volume seed of `install`: the network seed `serve` would serve for it from `common` and `server`, with the deb
    taken from the volume."""
    return seed(
        SeedInputs(
            install,
            server,
            DebSource.VOLUME,
            common.daemon_config,
            common.keys,
            common.install_disk,
            common.serial_console,
            common.repositories,
            common.extra_partitions,
            common.kernel_parameters,
        )
    )


def _file_name(path: String) -> Optional[String]:
    """The last component of `path`, which `Path::file_name` reads: none for a path that ends in `..` or names none."""
    var last = Optional[String]()
    for part in path.split("/"):
        var piece = String(part)
        if piece.byte_length() > 0 and piece != ".":
            last = Optional[String](piece^)
    if last and last.value() == "..":
        return None
    return last^


def _beside(path: String, name: String) -> String:
    """The path of `name` in the directory of `path`."""
    var end = path.byte_length()
    var bytes = path.as_bytes()
    while end > 1 and bytes[end - 1] == UInt8(ord("/")):
        end -= 1
    var cut = String(path[byte=:end]).rfind("/").or_else(-1)
    if cut < 0:
        return name.copy()
    return String(path[byte=: cut + 1]) + name


def _discard(path: String):
    """Removes the staging file `path`; one that cannot be removed is left, as the Rust's `let _ =` does."""
    try:
        _ = unlink_if_there(path)
    except:
        pass


def _filled(output: String, volume: Volume, mut sink: FdSink) raises Why -> Int:
    """Writes the volume to the staging file `sink`, checks the deb's digest as copied, syncs, and returns the file's size."""
    var digest: String
    try:
        digest = write(volume, sink)
        sink.flush()
    except e:
        raise shown(output, String(e))
    if digest != volume.deb[].sha256():
        raise Why(
            String(
                volume.deb[].name(),
                ": its SHA-256 as copied onto the volume is ",
                digest,
                ", and the seal says ",
                volume.deb[].sha256(),
                ": the deb changed after the seal was checked",
            )
        )
    try:
        sink.sync_all()
        return fstat_fd(sink.fd).size
    except e:
        raise shown(output, String(e))


def write_image(output: String, volume: Volume) raises Why -> Int:
    """Writes the image of `volume` to a staging file beside `output`, syncs it and moves it to `output` unless something is
    there by then; returns its size. On any refusal the staging file is removed. Raises the line that says why: the staging
    file, the write, a deb whose SHA-256 as copied is not the seal's, or the move."""
    var name = _file_name(output)
    if not name:
        raise shown(output, "names no file")
    var staging = _beside(output, String(".", name.value(), ".", current_pid(), ".partial"))
    var sink: FdSink
    try:
        sink = FdSink(create_new(staging, IMAGE_MODE), staging)
    except e:
        raise shown(staging, String(e))
    var bytes = 0
    try:
        bytes = _filled(output, volume, sink)
    except why:
        _discard(staging)
        raise why^
    var reserved = False
    try:
        # Makes `output` exclusively, so that what is there is never replaced, then renames the staging file over it.
        _ = create_new(output, IMAGE_MODE)
        reserved = True
        rename(staging, output)
    except e:
        _discard(staging)
        if reserved:
            _discard(output)
        raise shown(output, String(e))
    return bytes


def seed_image(flags: SeedImageFlags, owner: UInt32) raises Why -> String:
    """Writes the seed volume `flags` ask for, reading the settings file and the daemon config as files `owner` owns (root, 0,
    on a host); returns the line that says what was written. Raises the line that says why nothing was written."""
    if _there(flags.output):
        raise shown(flags.output, "something is there already: name a new file")
    var table: Settings
    try:
        table = read_settings(flags.settings, owner)
    except e:
        raise Why(String(e))
    var serve = serve_flags(flags.settings, table.serve, flags.dir)
    var common = read_seed_common(serve, owner)
    var ca_pem: List[UInt8]
    try:
        ca_pem = read_file(serve.ca_file)
    except e:
        raise shown(serve.ca_file, String(e))
    if not is_utf8(ca_pem):
        raise shown(serve.ca_file, "not UTF-8")
    var token: String
    try:
        token = read_token(serve.token_file)
    except e:
        raise Why(String(e))
    var sealed: Sealed
    try:
        sealed = Sealed.open(flags.dir)
    except e:
        raise shown(flags.dir, String(e))
    var octets = serve.address.octets()
    var server: BootServer
    try:
        server = BootServer.new(SocketAddrV4(octets[0], octets[1], octets[2], octets[3], serve.http_listen.port))
    except e:
        raise Why(String("--address ", serve.address, ": ", e))
    var snapshot = _read_inventory(serve.coordinator, ca_pem, token)
    var both = serve.reinstall.copy()
    both.extend(flags.reinstall.copy())
    var reinstall = sorted_unique(both)
    check_reinstall(reinstall, snapshot)
    var chosen = install_of(flags, snapshot, sealed, reinstall)
    var made = seed_of(chosen.install, server, common)
    var volume = Volume(made.user_data, made.meta_data, chosen.deb.copy())
    var bytes = write_image(flags.output, volume)
    return String(
        "wrote ",
        flags.output,
        ": the seed volume ",
        VOLUME_LABEL,
        " of host ",
        chosen.install.record().host_id,
        " (",
        chosen.install.mac(),
        ", ",
        chosen.install.platform(),
        "), ",
        bytes,
        " bytes, with the deb of hostkeeper ",
        sealed.version(),
        " (SHA-256 ",
        chosen.deb[].sha256(),
        ")",
    )
