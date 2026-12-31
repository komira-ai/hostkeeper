# =============================================================================
# hook_flags.mojo -- what the hook and the command line of crates/hostkeeper-pxe/src/cli.rs share: the defaults of `[prepare]`, the
# release URL, the one-line form of the parser's refusals, and the flags of the `[prepare]` table.
# =============================================================================
#
# The Rust module `cli` imports the hook and the hook imports `cli`; Mojo has no cyclic imports, so these pieces, which the
# hook needs and the command line shares, sit here, below both:
#
#   * the constants `CA_BUNDLE`, `GH`, `TRUSTED_ROOT`, `DOWNLOAD_TIMEOUT_SECS`, `CONNECT_TIMEOUT_SECS`, `MAX_REDIRECTS`;
#   * `release_url`: `https://`, then printable characters with no query or fragment;
#   * `one_line`: the words of the parser's refusal up to its usage text, on one line;
#   * `PrepareFlags`: the `[prepare]` table read as flags.
#
# The flags of `serve` are `serve_flags.mojo`'s, which reads the settings file's `[serve]` table with the same parser as the
# command line does.
#
# Deviations from the Rust: the value checks that clap makes as it reads a flag are made after the whole command line has
# been read; an error is the one line `one_line` makes of the text of komira's `cli_flags` (which writes clap's text, minus
# its `tip:` line).
# =============================================================================

from cli_flags import Command, Flag

from hostkeeper_pxe._text import is_ascii_graphic, tail
from hostkeeper_pxe.platform import BootPlatform

comptime CA_BUNDLE = "/etc/ssl/certs/ca-certificates.crt"
"""The default of `ca-bundle` in `[prepare]`: the Debian family's CA bundle."""
comptime GH = "/usr/lib/hostkeeper/gh"
"""The default of `gh` in `[prepare]`: the pinned `gh` the hostkeeper deb installs."""
comptime TRUSTED_ROOT = "/usr/lib/hostkeeper/trusted_root.json"
"""The default of `trusted-root` in `[prepare]`: the Sigstore trusted root the hostkeeper deb installs."""
comptime DOWNLOAD_TIMEOUT_SECS: UInt64 = 4 * 60 * 60
"""The default of `download-timeout-secs` in `[prepare]`: four hours."""
comptime CONNECT_TIMEOUT_SECS: UInt64 = 30
"""The longest a download waits to connect."""
comptime MAX_REDIRECTS: UInt32 = 5
"""The most redirects a download follows."""


struct FlagsRefused(Copyable, Equatable, Movable, Writable):
    """Why a flag table is refused: the parser's words on one line."""

    var text: String

    def __init__(out self, text: String):
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def one_line(text: String) -> String:
    """The message of the parser's refusal `text` on one line: its words up to the usage text."""
    var words = List[String]()
    for part in text.split("\n"):
        var line = String(part)
        if line.startswith("Usage:"):
            break
        var trimmed = String(line.strip())
        while trimmed.startswith("error: "):
            trimmed = tail(trimmed, 7)
        if trimmed.byte_length() == 0 or trimmed.startswith("For more information"):
            continue
        words.append(trimmed^)
    return String(" ").join(words)


def release_url(text: String) raises FlagsRefused -> String:
    """`text` as the release URL: `https://`, then printable characters with no query or fragment."""
    var rest = String()
    if text.startswith("https://"):
        rest = tail(text, 8)
    var plain = True
    for b in rest.as_bytes():
        if not is_ascii_graphic(Int(b)) or b == UInt8(ord("?")) or b == UInt8(ord("#")):
            plain = False
    if rest.byte_length() > 0 and plain:
        return text
    raise FlagsRefused("not an https:// URL without a query or fragment")


def _invalid(spec: String, value: String, reason: String) -> String:
    """The refusal of a value, as the parser writes it."""
    return "invalid value '" + value + "' for '" + spec + "': " + reason


struct PrepareFlags(Copyable, Movable):
    """The `[prepare]` table of the settings file, read as flags."""

    var platforms: List[BootPlatform]
    """The platforms to fetch (as named, in order); both when none is named."""
    var ca_bundle: String
    """The PEM bundle of the roots the HTTPS client trusts."""
    var gh: String
    """The pinned gh that checks the attestations."""
    var trusted_root: String
    """The Sigstore trusted root gh checks against."""
    var download_timeout_secs: UInt64
    """The bound of each download, in seconds."""

    def __init__(
        out self, var platforms: List[BootPlatform], ca_bundle: String, gh: String, trusted_root: String, download_timeout_secs: UInt64
    ):
        self.platforms = platforms^
        self.ca_bundle = ca_bundle.copy()
        self.gh = gh.copy()
        self.trusted_root = trusted_root.copy()
        self.download_timeout_secs = download_timeout_secs

    @staticmethod
    def parse(args: List[String]) raises FlagsRefused -> PrepareFlags:
        """The flags `args` (the arguments the table expands to) make. Raises the parser's message on one line."""
        var command = (
            Command("[prepare]")
            .flag(Flag.string("platform", "A platform to fetch (an array); both when none is named.").value("PLATFORMS").repeatable())
            .flag(Flag.string("ca-bundle", "The PEM bundle of the roots the HTTPS client trusts.").default(CA_BUNDLE))
            .flag(Flag.string("gh", "The pinned gh that checks the attestations.").default(GH))
            .flag(Flag.string("trusted-root", "The Sigstore trusted root gh checks against.").default(TRUSTED_ROOT))
            .flag(
                Flag.unsigned("download-timeout-secs", "The bound of each download, in seconds.")
                .default(String(DOWNLOAD_TIMEOUT_SECS))
            )
        )
        var platforms = List[BootPlatform]()
        var refusal = String()
        var ca_bundle = String()
        var gh = String()
        var trusted_root = String()
        var secs = UInt64(0)
        try:
            var flags = command.parse(args)
            var named_platforms = flags.strings("platform")
            for named in named_platforms:
                try:
                    platforms.append(BootPlatform.parse(named))
                except bad:
                    refusal = _invalid("--platform <PLATFORMS>", named, String(bad))
                    break
            ca_bundle = flags.string("ca-bundle")
            gh = flags.string("gh")
            trusted_root = flags.string("trusted-root")
            secs = flags.unsigned("download-timeout-secs")
        except e:
            refusal = one_line(e.text)
        if refusal.byte_length() > 0:
            raise FlagsRefused(refusal)
        return PrepareFlags(platforms^, ca_bundle, gh, trusted_root, secs)
