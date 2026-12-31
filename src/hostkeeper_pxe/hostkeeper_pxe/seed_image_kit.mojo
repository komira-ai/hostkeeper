# =============================================================================
# seed_image_kit.mojo -- the kit of the tests of `seed-image`: a run's files (the kit of `serve`'s tests, a settings file beside
# them and the directory the image is written to), the image read back by the ISO reader, and the seeds the image must hold.
# =============================================================================
#
# The port of `Setup`, `file_of`, `install` and `node_seed` of crates/hostkeeper-pxe/src/seed_image_tests.rs, and of the
# `directory`, `stanza` and `KEYRING` of the repositories tests of `serve` that the image test shares. Where this differs from
# the Rust: `Setup.run(...)` parses the command line with the program's own command (`program`) and runs `seed_image`, raising the
# line that says why; the records of the fake coordinator are changed by reading and setting them as a whole; the arguments
# do not hold the program's name.
# =============================================================================

from libc.process_calls import geteuid

from hostkeeper_enrollment.names import MacAddress
from hostkeeper_proto.agent import Platform as ProtoPlatform
from hostkeeper_proto.enrollment import InventoryRecord
from hostkeeper_pxe_seed.inputs import (
    BootServer,
    DaemonConfigText,
    InstallDisk,
    LinuxPlatform,
    RepositoryFile,
    RepositoryFiles,
    SerialConsole,
    SocketAddrV4,
)
from hostkeeper_pxe_seed.kernel import KernelParameter, KernelParameters
from hostkeeper_pxe_seed.keys import AuthorizedKeys
from hostkeeper_pxe_seed.menu import Install, MenuRequest, Mode
from hostkeeper_pxe_seed.partitions import ExtraPartition, ExtraPartitions
from hostkeeper_pxe_seed.rig import AlwaysIn, record as seed_record
from hostkeeper_pxe_seed.seed import DebSource, Seed, SeedInputs, seed
from hostkeeper_steps._sys import chmod, join, list_names, mkdir, mkdir_p, open_nofollow, read_text

from hostkeeper_pxe._sys import write_bytes
from hostkeeper_pxe.cli import program
from hostkeeper_pxe.hook_flags import one_line
from hostkeeper_pxe.iso import Iso
from hostkeeper_pxe.seed_image import seed_image
from hostkeeper_pxe.seed_image_flags import SeedImageFlags
from hostkeeper_pxe.serve_kit import DAEMON_CONFIG, RECORDED, Kit, all_platforms, write_file
from hostkeeper_pxe.serve_text import Why
from hostkeeper_pxe.testing import bytes_of

comptime NODE = (
    'install-disk = "serial=S4EV*"\n'
    'serial-console = "ttyS1"\n'
    'extra-partition = ["tierstore-cache:220GiB:xfs:/var/lib/tierstore-cache:noatime"]\n'
    'kernel-parameter = ["fuse.enable_uring=1"]\n'
)
"""The settings of the node the image test writes: its install disk, serial console, one extra partition and one kernel
parameter."""


def keyring() -> List[UInt8]:
    """A keyring's bytes: not text, with a zero and a high byte."""
    var out = List[UInt8]()
    out.append(0x99)
    out.append(0x01)
    out.append(0x0D)
    out.append(0x00)
    out.append(0xFF)
    out.append(0x0A)
    return out^


def stanza(keyring_name: String) -> String:
    """The stanza of an entry whose keyring is `keyring_name`, as the host will see it."""
    return String(
        "Types: deb\nURIs: https://packages.example.com/apt\nSuites: testing\nComponents: main\n",
        "Signed-By: /etc/hostkeeper/repositories/",
        keyring_name,
        "\n",
    )


def repositories_directory(kit: Kit) raises -> String:
    """A directory `repositories` in the kit's scratch directory (mode 0755) holding the entry `a.sources` and its keyring
    `k.gpg`."""
    var dir = join(kit.root, "repositories")
    mkdir(dir)
    chmod(dir, 0o755)
    write_file(join(dir, "a.sources"), stanza("k.gpg"), 0o644)
    write_bytes(join(dir, "k.gpg"), keyring())
    chmod(join(dir, "k.gpg"), 0o644)
    return dir


struct Setup(Movable):
    """A run's files: the kit of `serve`'s tests, a settings file beside them and the directory the image is written to."""

    var kit: Kit
    var settings: String
    var images: String
    var output: String

    def __init__(out self, name: String, extra: String, platforms: List[LinuxPlatform] = all_platforms()) raises:
        """The setup named `name` sealing `platforms` (both by default), whose `[serve]` table ends with `extra`."""
        self.kit = Kit(name, platforms)
        self.settings = join(self.kit.root, "pxe.toml")
        self.images = join(self.kit.root, "images")
        mkdir_p(self.images)
        self.output = join(self.images, "new-1.iso")
        self.write_settings(extra)

    def write_settings(self, extra: String) raises:
        """Writes the settings file, whose `[serve]` table ends with `extra`."""
        var text = String(
            '[serve]\nmode = "proxy"\naddress = "192.0.2.10"\ncoordinator = "',
            self.kit.coordinator.endpoint(),
            '"\nca-file = "',
            self.kit.ca,
            '"\ntoken-file = "',
            self.kit.token,
            '"\ndaemon-config = "',
            self.kit.config,
            '"\nssh-authorized-keys = "',
            self.kit.keys,
            '"\nuser-id = 65534\ngroup-id = 65534\n',
            extra,
        )
        write_file(self.settings, text, 0o644)

    def args(self, host: String, mac: String, extra: List[String]) -> List[String]:
        """The command line of an image of `host` and `mac` to `--output`, with `extra` after it."""
        var args = List[String]()
        args.append("seed-image")
        for part in [
            "--settings",
            self.settings,
            "--dir",
            self.kit.dir,
            "--host-id",
            host,
            "--mac",
            mac,
            "--output",
            self.output,
        ]:
            args.append(String(part))
        args.extend(extra.copy())
        return args^

    def run(self, host: String, mac: String, extra: List[String] = List[String]()) raises Why -> String:
        """Runs `seed-image` for `host` and `mac` with `extra`, as the test's own user; the line it prints, or why it was
        refused."""
        return self.run_args(self.args(host, mac, extra))

    def run_args(self, args: List[String]) raises Why -> String:
        """Runs `seed-image` for the command line `args` (the verb first), as the test's own user."""
        var flags: SeedImageFlags
        try:
            var parsed = program().parse(args)
            flags = SeedImageFlags.from_parsed(parsed.subcommand())
        except e:
            raise Why(one_line(e.text))
        return seed_image(flags, geteuid())

    def listed(self) raises -> List[String]:
        """The names in the images directory, in order: the image alone after a success, nothing after a refusal."""
        return list_names(self.images)

    def set_platform(self, host_id: String, platform: Int):
        """Sets the platform of the record of `host_id` to `platform` (a `Platform` number of the protocol)."""
        var fake = self.kit.fake()
        var records = fake.records()
        for i in range(len(records)):
            if records[i].host_id == host_id:
                records[i].platform = ProtoPlatform(platform)
        fake.set_records(records^)


def _read(iso: Iso, name: String) raises -> List[UInt8]:
    """The file `name` of `iso`; `iso` is borrowed, so its descriptor lives until the whole file is read."""
    var reader = iso.reader(iso.find(name))
    var bytes = List[UInt8]()
    while True:
        var chunk = reader.read(65536)
        if len(chunk) == 0:
            break
        bytes.extend(chunk^)
    return bytes^


def file_of(path: String, name: String) raises -> List[UInt8]:
    """The file `name` of the image at `path`."""
    var iso = Iso.open(open_nofollow(path, False))
    return _read(iso, name)


def install_of_recorded(platform: LinuxPlatform) raises -> Install:
    """The install `serve` chooses for the record of `new-1` (no role, no platform) when the GRUB of `platform` asks for the
    menu of `RECORDED` in proxy mode."""
    var record = seed_record("new-1", None, None)
    var request = MenuRequest.parse(String("grub/hostkeeper/", platform.grub_cpu(), "/", RECORDED))
    var answers = AlwaysIn(record)
    var choice = request.value().choose(Mode.PROXY, answers)
    if not choice.is_install():
        raise Error("not an install")
    return choice.install.value().copy()


def node_seed(kit: Kit, source: DebSource) raises -> Seed:
    """The seed of the node of `NODE` with the kit's files and the repository directory of the repositories test, the boot
    server 192.0.2.10 on port 80, the deb from `source`."""
    var config = DaemonConfigText.parse(DAEMON_CONFIG)
    var keys = AuthorizedKeys.parse(read_text(kit.keys))
    var listed = List[RepositoryFile]()
    listed.append(RepositoryFile("a.sources", bytes_of(stanza("k.gpg"))))
    listed.append(RepositoryFile("k.gpg", keyring()))
    var repositories = RepositoryFiles.new(listed)
    var partitions = List[ExtraPartition]()
    partitions.append(ExtraPartition.parse("tierstore-cache:220GiB:xfs:/var/lib/tierstore-cache:noatime"))
    var parameters = List[KernelParameter]()
    parameters.append(KernelParameter.parse("fuse.enable_uring=1"))
    return seed(
        SeedInputs(
            install_of_recorded(LinuxPlatform.X86_64),
            BootServer.new(SocketAddrV4(192, 0, 2, 10, 80)),
            source,
            config,
            keys,
            InstallDisk.parse("serial=S4EV*"),
            Optional[SerialConsole](SerialConsole.parse("ttyS1")),
            Optional[RepositoryFiles](repositories^),
            ExtraPartitions.new(partitions),
            KernelParameters.new(parameters),
        )
    )
