# =============================================================================
# rig.mojo -- the fixtures the tests share: a daemon config, SSH public keys,
# records and the boot server, and the reads of a seed the tests make.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-seed/tests/support/mod.rs, and of the helper
# `files_and_runcmd` of tests/seed.rs. It ships in the library, as the fakes of
# the other packages do; nothing outside tests calls it.
# =============================================================================

from encoding import base64_encode
from hostkeeper_enrollment.names import MacAddress
from hostkeeper_pxe_seed._text import find_byte, parse_u64, slice, tail
from hostkeeper_pxe_seed.inputs import (
    BootServer,
    DaemonConfigText,
    InstallDisk,
    IsoName,
    LinuxPlatform,
    Record,
    RepositoryFile,
    RepositoryFiles,
    SerialConsole,
    SocketAddrV4,
)
from hostkeeper_pxe_seed.kernel import KernelParameter, KernelParameters
from hostkeeper_pxe_seed.keys import AuthorizedKeys
from hostkeeper_pxe_seed.menu import AnswerSet, Install, MenuRequest, Mode
from hostkeeper_pxe_seed.partitions import ExtraPartition, ExtraPartitions
from hostkeeper_pxe_seed.seed import DebSource, Seed, SeedInputs, seed
from hostkeeper_pxe_seed.yaml_read import YamlScalar, yaml_scalars
from hostkeeper_wire import HostId, RoleName

comptime DAEMON_CONFIG = "# The farm's daemon config for network-installed hosts.\ncoordinator     = \"https://192.0.2.1:8443\"\nca_sha256       = \"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\"\nrelease_channel = \"https://releases.example\"\n\n[trusted_signers]\norganisation  = \"komira-ai\"\nworkflow      = \".github/workflows/release.yml\"\nrefs          = [\"refs/tags/*\"]\nhosted_runner = true\n\n[bounds]\nmax_entries = 30000\n"
"""A daemon config the daemon's parser accepts, with a comment, a `[bounds]` table and a trailing line, so the seed is
shown to carry it byte for byte."""

comptime NODE_MAC = "52:54:00:12:34:56"
"""The MAC of the machine the tests install."""


def repeat(text: String, count: Int) -> String:
    """`text` written `count` times."""
    var out = String()
    for _ in range(count):
        out += text
    return out^


def server_on(port: Int) raises -> BootServer:
    """The boot server of the goldens, 192.0.2.10, on `port`."""
    return BootServer.new(SocketAddrV4(UInt8(192), UInt8(0), UInt8(2), UInt8(10), UInt16(port)))


def server() raises -> BootServer:
    """The boot server of the goldens: 192.0.2.10 on HTTP's own port."""
    return server_on(80)


def record(host_id: String, role: Optional[String], platform: Optional[LinuxPlatform]) raises -> Record:
    """The record of `host_id`, with a role and a platform when they are given."""
    var named = Optional[RoleName]()
    if role:
        named = Optional[RoleName](RoleName.parse(role.value()))
    return Record(HostId.parse(host_id), named, platform)


def blob(kind: String, filler: Int) -> String:
    """The base64 blob of a public key of type `kind`: the SSH string of the type, then `filler` bytes standing in for
    the key itself."""
    var bytes = List[UInt8]()
    bytes.append(UInt8(0))
    bytes.append(UInt8(0))
    bytes.append(UInt8(0))
    bytes.append(UInt8(kind.byte_length()))
    bytes.extend(Span(kind.as_bytes()))
    bytes.append(UInt8(0))
    bytes.append(UInt8(0))
    bytes.append(UInt8(0))
    bytes.append(UInt8(32))
    for _ in range(32):
        bytes.append(UInt8(filler))
    return base64_encode(Span(bytes))


def key_line(kind: String, filler: Int, comment: String) -> String:
    """One `authorized_keys` line."""
    if comment.byte_length() == 0:
        return String(kind, " ", blob(kind, filler))
    return String(kind, " ", blob(kind, filler), " ", comment)


def one_key() raises -> AuthorizedKeys:
    """The keys file of one public key."""
    return AuthorizedKeys.parse(String(key_line("ssh-ed25519", 1, "operator-laptop"), "\n"))


def several_keys() raises -> AuthorizedKeys:
    """The keys file of three public keys, with a comment, a blank line and a comment that holds a quote and a
    backslash."""
    return AuthorizedKeys.parse(
        String(
            "# The farm's operators.\n",
            key_line("ssh-ed25519", 1, "operator-laptop"),
            "\n\n",
            key_line("ecdsa-sha2-nistp256", 2, 'on-call "pager" key \\ spare'),
            "\n",
            key_line("ssh-rsa", 3, ""),
            "\n",
        )
    )


def daemon_config() raises -> DaemonConfigText:
    """The fixture daemon config."""
    return DaemonConfigText.parse(DAEMON_CONFIG)


def partitions(values: List[String]) raises -> ExtraPartitions:
    """The extra partitions of `values`, each an `--extra-partition` value, in their order."""
    var list = List[ExtraPartition]()
    for i in range(len(values)):
        list.append(ExtraPartition.parse(values[i]))
    return ExtraPartitions.new(list)


def parameters(words: List[String]) raises -> KernelParameters:
    """The kernel parameters of `words`, each a `--kernel-parameter` value, in their order."""
    var list = List[KernelParameter]()
    for i in range(len(words)):
        list.append(KernelParameter.parse(words[i]))
    return KernelParameters.new(list)


def NODE_PARTITIONS() -> List[String]:
    """The partitions of a combined node of tierstore's design (fetch-cache-serve.md, sections 11 and 21.1): the node
    cache, 220 GiB, and the hot tier, 300 GiB, each its own xfs partition mounted `noatime`."""
    var out = List[String]()
    out.append("tierstore-cache:220GiB:xfs:/var/lib/tierstore-cache:noatime")
    out.append("tierstore-hot:300GiB:xfs:/var/lib/ts-hot:noatime")
    return out^


struct AlwaysIn(AnswerSet):
    """An answer set that holds one record, for every MAC."""

    var record: Record

    def __init__(out self, record: Record):
        self.record = record.copy()

    def lookup(mut self, mac: MacAddress) -> Optional[Record]:
        return Optional[Record](self.record.copy())


def install(record: Record, platform: LinuxPlatform) raises -> Install:
    """The install of `record` on `platform`, chosen as `pxe serve` chooses it: GRUB of `platform` asks for the menu of
    a MAC in the answer set, in proxy mode."""
    var request = MenuRequest.parse(String("grub/hostkeeper/", platform.grub_cpu(), "/", NODE_MAC))
    if not request:
        raise Error("not a menu path")
    var answers = AlwaysIn(record)
    var choice = request.value().choose(Mode.PROXY, answers)
    if not choice.is_install():
        raise Error(String("not an install: ", choice))
    return choice.install.take()


def iso(platform: LinuxPlatform) raises -> IsoName:
    """The served name of the platform's live-server ISO in the release's `netboot.json` today (the file name of its
    pinned URL, packaging/netboot/pins.toml)."""
    if platform == LinuxPlatform.X86_64:
        return IsoName.parse("ubuntu-26.04.1-live-server-amd64.iso")
    return IsoName.parse("ubuntu-26.04.1-live-server-arm64.iso")


def _entry(suite: String) -> List[UInt8]:
    """The bytes of a repository entry of `suite`."""
    var text = String(
        "Types: deb\nURIs: https://packages.example.com/apt\nSuites: ",
        suite,
        "\nComponents: main\nSigned-By: /etc/hostkeeper/repositories/example-archive-keyring.gpg\n",
    )
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def repository_files() raises -> RepositoryFiles:
    """The repository files of the golden: two entries and the keyring they share, given out of name order."""
    var files = List[RepositoryFile]()
    files.append(RepositoryFile("example-testing.sources", _entry("testing")))
    var keyring = List[UInt8]()
    keyring.append(UInt8(0x99))
    keyring.append(UInt8(0x01))
    keyring.append(UInt8(0x0D))
    keyring.append(UInt8(0x00))
    keyring.append(UInt8(0xFF))
    files.append(RepositoryFile("example-archive-keyring.gpg", keyring))
    files.append(RepositoryFile("example-stable.sources", _entry("stable")))
    return RepositoryFiles.new(files)


struct Build(Copyable, Movable):
    """The seed of `record` with the defaults of the goldens: one key, the default disk, no serial console, no extra
    partition, no kernel parameter, the boot server on port 80, the deb fetched from it."""

    var record: Record
    var platform: LinuxPlatform
    var server: BootServer
    var deb_source: DebSource
    var keys: AuthorizedKeys
    var disk: InstallDisk
    var console: Optional[SerialConsole]
    var repositories: Optional[RepositoryFiles]
    var partitions: ExtraPartitions
    var parameters: KernelParameters

    def __init__(out self, platform: LinuxPlatform) raises:
        self.record = record("node-a", Optional[String](), Optional[LinuxPlatform](platform))
        self.platform = platform
        self.server = server()
        self.deb_source = DebSource.BOOT_SERVER
        self.keys = one_key()
        self.disk = InstallDisk()
        self.console = Optional[SerialConsole]()
        self.repositories = Optional[RepositoryFiles]()
        self.partitions = ExtraPartitions()
        self.parameters = KernelParameters()

    def seed(self) raises -> Seed:
        """The seed of the build."""
        var config = daemon_config()
        var chosen = install(self.record, self.platform)
        return seed(
            SeedInputs(
                chosen,
                self.server,
                self.deb_source,
                config,
                self.keys,
                self.disk,
                self.console,
                self.repositories,
                self.partitions,
                self.parameters,
            )
        )


def value_at(scalars: List[YamlScalar], path: String) -> Optional[String]:
    """The value of the scalar at `path`, or nothing."""
    for i in range(len(scalars)):
        if scalars[i].path == path:
            return Optional[String](scalars[i].value.copy())
    return Optional[String]()


struct WrittenFile(Copyable, Equatable, Movable, Writable):
    """One `write_files` entry of a seed: its path and its content."""

    var path: String
    var content: String

    def __init__(out self, path: String, content: String):
        self.path = path.copy()
        self.content = content.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.path == other.path and self.content == other.content

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.path)


struct Written(Copyable, Movable):
    """Every `write_files` entry of a seed, and its `runcmd` lines each as its words."""

    var files: List[WrittenFile]
    var runcmd: List[List[String]]

    def __init__(out self, var files: List[WrittenFile], var runcmd: List[List[String]]):
        self.files = files^
        self.runcmd = runcmd^


def files_and_runcmd(user_data: String) raises -> Written:
    """`(path, content)` of every `write_files` entry of a seed, and its `runcmd` lines, each as its words, read back
    as YAML."""
    var all_scalars = yaml_scalars(user_data)
    var files = List[WrittenFile]()
    var index = 0
    while True:
        var at = String(".autoinstall.user-data.write_files[", index, "].")
        var path = value_at(all_scalars, String(at, "path"))
        var content = value_at(all_scalars, String(at, "content"))
        if not path or not content:
            break
        files.append(WrittenFile(path.value(), content.value()))
        index += 1
    var runcmd = List[List[String]]()
    var prefix = String(".autoinstall.user-data.runcmd[")
    for i in range(len(all_scalars)):
        if not all_scalars[i].path.startswith(prefix):
            continue
        var rest = tail(all_scalars[i].path, prefix.byte_length())
        var line = parse_u64(slice(rest, 0, find_byte(rest, 93)))
        if not line:
            raise Error(String("a runcmd path with no index: ", all_scalars[i].path))
        if len(runcmd) == Int(line.value()):
            runcmd.append(List[String]())
        runcmd[Int(line.value())].append(all_scalars[i].value.copy())
    return Written(files^, runcmd^)
