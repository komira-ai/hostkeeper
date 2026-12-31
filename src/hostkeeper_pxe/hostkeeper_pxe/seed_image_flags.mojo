# =============================================================================
# seed_image_flags.mojo -- the flags of `pxe seed-image`: their declaration, the struct `seed_image` takes and the checks of
# their values.
# =============================================================================
#
# The port of `SeedImageFlags` of crates/hostkeeper-pxe/src/cli.rs, over komira's `cli_flags`. It is a module of its own because
# `cli.mojo` imports `seed_image.mojo` and `seed_image.mojo` takes these flags, and Mojo has no cyclic imports. A value that is
# refused is `invalid value '<value>' for '--<flag> <NAME>': <why>`, as clap writes it; the checks run after the whole command
# line has been read.
# =============================================================================

from cli_flags import CliError, CliErrorKind, Command, EXIT_USAGE, Flag, Parsed

from hostkeeper_enrollment.names import MacAddress
from hostkeeper_wire.names import HostId

from hostkeeper_pxe.platform import BootPlatform


struct SeedImageFlags(Copyable, Movable):
    """The flags of `seed-image`."""

    var settings: String
    """The settings file serve runs with (root-owned, not writable by group or others): its `[serve]` table gives the seed's
    inputs and the coordinator."""
    var dir: String
    """A directory the prepare step sealed, such as `/var/lib/pxe/current`: the deb is taken from it."""
    var host_id: HostId
    """The host id of the machine's inventory record."""
    var mac: MacAddress
    """The data MAC of the record the machine is installed by."""
    var platform: Optional[BootPlatform]
    """The platform to install: `linux-x86_64` or `linux-arm64`; the record's when not given."""
    var reinstall: List[HostId]
    """A host id to reinstall (repeatable), as serve's `--reinstall`."""
    var output: String
    """The image file to write; nothing may be at that path."""

    def __init__(
        out self,
        settings: String,
        dir: String,
        var host_id: HostId,
        var mac: MacAddress,
        var platform: Optional[BootPlatform],
        var reinstall: List[HostId],
        output: String,
    ):
        self.settings = settings.copy()
        self.dir = dir.copy()
        self.host_id = host_id^
        self.mac = mac^
        self.platform = platform^
        self.reinstall = reinstall^
        self.output = output.copy()

    @staticmethod
    def from_parsed(parsed: Parsed) raises CliError -> SeedImageFlags:
        """The flags `parsed` (read with `seed_image_command`) holds, each value checked as its type reads it. Raises the
        refusal of the first value that is not one."""
        var host_id: HostId
        var host_text = parsed.string("host-id")
        try:
            host_id = HostId.parse(host_text)
        except e:
            var refused = parsed.value_error("host-id", String(e))
            raise refused^
        var mac: MacAddress
        var mac_text = parsed.string("mac")
        try:
            mac = MacAddress.parse(mac_text)
        except e:
            var refused = parsed.value_error("mac", String(e))
            raise refused^
        var platform = Optional[BootPlatform]()
        if parsed.has("platform"):
            var platform_text = parsed.string("platform")
            try:
                platform = Optional[BootPlatform](BootPlatform.parse(platform_text))
            except e:
                var refused = parsed.value_error("platform", String(e))
                raise refused^
        var reinstall = List[HostId]()
        var hosts = parsed.strings("reinstall")
        for value in hosts:
            try:
                reinstall.append(HostId.parse(value))
            except e:
                raise CliError(
                    CliErrorKind.INVALID_VALUE,
                    String("--reinstall"),
                    String(
                        "error: invalid value '",
                        value,
                        "' for '--reinstall <REINSTALL>': ",
                        e,
                        "\n\nFor more information, try '--help'.\n",
                    ),
                    EXIT_USAGE,
                )
        return SeedImageFlags(
            parsed.string("settings"),
            parsed.string("dir"),
            host_id^,
            mac^,
            platform^,
            reinstall^,
            parsed.string("output"),
        )


def seed_image_command() -> Command:
    """The flags of `seed-image`."""
    return (
        Command(
            "seed-image",
            (
                "Write the seed of one recorded machine as a seed volume image labelled CIDATA (user-data, meta-data and the"
                " platform's deb), for a server that cannot network boot."
            ),
        )
        .flag(
            Flag.string(
                "settings",
                (
                    "The settings file serve runs with (root-owned, not writable by group or others): its [serve] table gives"
                    " the seed's inputs and the coordinator."
                ),
            ).required()
        )
        .flag(
            Flag.string(
                "dir", "A directory the prepare step sealed, such as /var/lib/pxe/current: the deb is taken from it."
            ).required()
        )
        .flag(Flag.string("host-id", "The host id of the machine's inventory record.").required())
        .flag(Flag.string("mac", "The data MAC of the record the machine is installed by.").required())
        .flag(Flag.string("platform", "The platform to install: linux-x86_64 or linux-arm64; the record's when not given."))
        .flag(Flag.string("reinstall", "A host id to reinstall (repeatable), as serve's --reinstall.").repeatable())
        .flag(Flag.string("output", "The image file to write; nothing may be at that path.").required())
    )
