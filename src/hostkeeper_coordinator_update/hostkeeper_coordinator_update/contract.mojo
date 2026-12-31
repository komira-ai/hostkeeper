# =============================================================================
# contract.mojo -- the few names of the release contract the updater reads.
# =============================================================================
#
# A copy of what crates/xtask/src/coordinator_update reads of
# crates/xtask/src/release (contract.rs, check.rs and image_index.rs): the
# repository and the signer of hostkeeper's releases, the asset names, a
# release version, a commit, and one line of `SHA256SUMS`. The Rust updater
# shares those modules with CI tooling; this package keeps its own copy, and
# tests/test_contract.mojo holds each name to the text of contract.rs.
# =============================================================================

from hostkeeper_config import Platform, TrustedSigners, debug_str

comptime REPO = "komira-ai/hostkeeper"
"""The repository whose releases the updater installs."""

comptime SIGNER_REF = "refs/heads/main"
"""The one ref the signing run of a release ran on."""

comptime SIGNER_WORKFLOW = "komira-ai/hostkeeper/.github/workflows/artifacts.yml"
"""The workflow that signs every attestation, `<owner>/<repo>/<path>`."""

comptime ARTIFACTS_WORKFLOW = "artifacts.yml"
"""The file of `SIGNER_WORKFLOW` under `.github/workflows/`."""

comptime COORDINATOR = "hostkeeper-coordinator"
"""The coordinator's asset stem, and the repository of its image's tag."""

comptime COORDINATOR_UPDATE = "hostkeeper-coordinator-update"
"""The name of this program."""

comptime SUMS = "SHA256SUMS"
"""The asset that lists the SHA-256 of every other asset but the bundles."""

comptime BUNDLE_SUFFIX = ".sigstore.json"
"""What a provenance bundle's file name adds to its asset's."""


struct BadValue(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a text is not one of the values of this module, in the words of
    contract.rs's `BadValue`."""

    comptime COMMIT: Int = 0
    """Not 40 lowercase hex digits."""
    comptime VERSION: Int = 1
    """Not `X.Y.Z`."""

    var kind: Int
    """`COMMIT` or `VERSION`."""
    var text: String
    """The text that was refused."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.COMMIT:
            writer.write("not a commit: ", debug_str(self.text), " (expected 40 lowercase hex digits)")
        else:
            writer.write(
                "not a version: ",
                debug_str(self.text),
                " (expected X.Y.Z, decimal numbers without a leading zero)",
            )


def _is_digit(b: UInt8) -> Bool:
    return b >= 48 and b <= 57


def _is_lower_hex(b: UInt8) -> Bool:
    return _is_digit(b) or (b >= 97 and b <= 102)


def _number(part: String) -> Optional[UInt64]:
    """One number of a version: decimal digits, and no leading zero but in `0`
    itself; none past `UInt64`."""
    var bytes = part.as_bytes()
    if len(bytes) == 0:
        return Optional[UInt64]()
    if len(bytes) > 1 and bytes[0] == 48:
        return Optional[UInt64]()
    var value: UInt64 = 0
    for i in range(len(bytes)):
        if not _is_digit(bytes[i]):
            return Optional[UInt64]()
        var digit = UInt64(bytes[i] - 48)
        if value > (UInt64.max - digit) // 10:
            return Optional[UInt64]()
        value = value * 10 + digit
    return Optional[UInt64](value)


@fieldwise_init
struct Version(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A release version `X.Y.Z`, ordered by the three numbers in turn."""

    var major: UInt64
    """The first number."""
    var minor: UInt64
    """The second number."""
    var patch: UInt64
    """The third number."""

    @staticmethod
    def parse(text: String) raises BadValue -> Version:
        """`text` as exactly three dot-separated numbers (`_number`)."""
        var parts = text.split(".")
        if len(parts) != 3:
            raise BadValue(BadValue.VERSION, text)
        var numbers = List[UInt64]()
        for i in range(3):
            var number = _number(String(parts[i]))
            if not number:
                raise BadValue(BadValue.VERSION, text)
            numbers.append(number.value())
        return Version(numbers[0], numbers[1], numbers[2])

    @staticmethod
    def of_tag(tag: String) -> Optional[Version]:
        """The version a release tag names, none for anything that is not
        `v<X.Y.Z>`."""
        if not tag.startswith("v"):
            return Optional[Version]()
        try:
            return Optional[Version](Version.parse(String(tag[byte=1:])))
        except:
            return Optional[Version]()

    def tag(self) -> String:
        """The release tag of this version: `v<X.Y.Z>`."""
        return "v" + String(self)

    def __eq__(self, other: Self) -> Bool:
        return self.major == other.major and self.minor == other.minor and self.patch == other.patch

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def __lt__(self, other: Self) -> Bool:
        if self.major != other.major:
            return self.major < other.major
        if self.minor != other.minor:
            return self.minor < other.minor
        return self.patch < other.patch

    def __le__(self, other: Self) -> Bool:
        return not (other < self)

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not (self < other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.major, ".", self.minor, ".", self.patch)


struct Commit(Copyable, Equatable, Movable, Writable):
    """A full commit id: 40 lowercase hex digits."""

    var _text: String

    def __init__(out self, *, unchecked: String):
        self._text = unchecked.copy()

    @staticmethod
    def parse(text: String) raises BadValue -> Commit:
        """`text` when it is 40 lowercase hex digits."""
        var bytes = text.as_bytes()
        var ok = len(bytes) == 40
        for i in range(len(bytes)):
            ok = ok and _is_lower_hex(bytes[i])
        if not ok:
            raise BadValue(BadValue.COMMIT, text)
        return Commit(unchecked=text)

    def as_str(self) -> String:
        """The 40 digits."""
        return self._text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._text)


struct Signer(Copyable, Movable):
    """Who signs a release's attestations: the workflow, as `gh` names it,
    and the rules a verified attestation must meet."""

    var repo: String
    """The repository, `<owner>/<name>`."""
    var workflow: String
    """The workflow that signs, `<owner>/<repo>/<path>`."""
    var signers: TrustedSigners
    """The workflow's path, the refs it may run on and whether it must run on
    a hosted runner."""

    def __init__(out self, repo: String, workflow: String, var signers: TrustedSigners):
        self.repo = repo.copy()
        self.workflow = workflow.copy()
        self.signers = signers^

    @staticmethod
    def hostkeeper() -> Signer:
        """The signer of hostkeeper's own releases: `SIGNER_WORKFLOW` of
        `REPO` on `SIGNER_REF`, on a hosted runner."""
        var refs = List[String]()
        refs.append(String(SIGNER_REF))
        return Signer(
            String(REPO),
            String(SIGNER_WORKFLOW),
            TrustedSigners(
                String("komira-ai"),
                String(".github/workflows/") + ARTIFACTS_WORKFLOW,
                refs^,
                True,
            ),
        )

    def exact_ref(self) -> Optional[String]:
        """The one ref the signing run must have run on, when the signer
        allows exactly one and it is not a glob."""
        if len(self.signers.refs) == 1 and self.signers.refs[0].find("*").or_else(-1) < 0:
            return Optional[String](self.signers.refs[0].copy())
        return Optional[String]()

    def refs_text(self) -> String:
        """The refs the signer allows, for a message: `a`, or `a or b`."""
        var out = String()
        for i in range(len(self.signers.refs)):
            if i > 0:
                out += " or "
            out += self.signers.refs[i]
        return out^


def bundle_of(name: String) -> String:
    """The file name of the bundle of the asset `name`."""
    return name + BUNDLE_SUFFIX


def image_name(version: Version, platform: Platform) -> String:
    """The name of the coordinator's image tarball of `platform`:
    `hostkeeper-coordinator-<X.Y.Z>-<platform>.image.tar`."""
    return String(COORDINATOR) + "-" + String(version) + "-" + platform.as_str() + ".image.tar"


@fieldwise_init
struct SumsLine(Copyable, Movable):
    """One line of `SHA256SUMS`: a digest and the name it is the digest of."""

    var digest: String
    """64 lowercase hex digits."""
    var name: String
    """The asset's file name, not empty."""


def sums_line(line: String) -> Optional[SumsLine]:
    """One line of `SHA256SUMS` as its digest and name, none when it is not
    `<64 lowercase hex>  <name>`."""
    var cut = line.find("  ").or_else(-1)
    if cut < 0:
        return Optional[SumsLine]()
    var digest = String(line[byte=:cut])
    var name = String(line[byte = cut + 2 :])
    var bytes = digest.as_bytes()
    var hex = len(bytes) == 64
    for i in range(len(bytes)):
        hex = hex and _is_lower_hex(bytes[i])
    if not hex or name.byte_length() == 0:
        return Optional[SumsLine]()
    return Optional[SumsLine](SumsLine(digest^, name^))


def linux_platform(text: String) -> Optional[Platform]:
    """The Linux platform named `text` (`linux-x86_64` or `linux-arm64`): the
    platforms of the coordinator's image."""
    if text == Platform.LINUX_X86_64.as_str():
        return Optional[Platform](Platform.LINUX_X86_64)
    if text == Platform.LINUX_ARM64.as_str():
        return Optional[Platform](Platform.LINUX_ARM64)
    return Optional[Platform]()
