# =============================================================================
# mac_verify.mojo -- the macOS checks of a package's files: whether an entry carries a `com.apple.quarantine` attribute, and
# whether a Mach-O binary carries a valid code signature (docs/design/hostkeeper-design.md, section 5.5, step 3, third row, last
# clause).
#
# This module holds the port the checks go through (`MacVerify`) and what it answers (`SignatureVerdict`, `VerifyIoError`).
# The daemon's `HostMacVerify` is the implementation that reads real attributes and runs `codesign`; the `macos-device` job runs
# it on a Mac.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/mac_verify.rs.
#
# Deviations from the Rust: `SignatureVerdict` and `VerifyIoError` are structs with a kind and the Rust `Display` text; a
# path is a `String`; the `source` of a `Spawn` is its text.
# =============================================================================


struct SignatureVerdict(Copyable, Equatable, Movable, Writable):
    """What the code signature check says of one binary."""

    comptime VALID: Int = 0
    """A valid signature of the binary's bytes."""
    comptime UNSIGNED: Int = 1
    """No signature at all."""
    comptime INVALID: Int = 2
    """A signature that does not verify; `note` is the tool's own words."""
    var kind: Int
    var note: String

    def __init__(out self, kind: Int, note: String):
        self.kind = kind
        self.note = note.copy()

    @staticmethod
    def valid() -> Self:
        return Self(Self.VALID, String())

    @staticmethod
    def unsigned() -> Self:
        return Self(Self.UNSIGNED, String())

    @staticmethod
    def invalid(note: String) -> Self:
        return Self(Self.INVALID, note)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.note == other.note

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.VALID:
            writer.write("Valid")
        elif self.kind == Self.UNSIGNED:
            writer.write("Unsigned")
        else:
            writer.write('Invalid { note: "', self.note, '" }')


struct VerifyIoError(Copyable, Equatable, Movable, Writable):
    """Why a check could not be made: the tool did not run or did not finish. The package is not judged."""

    comptime SPAWN: Int = 0
    """The tool could not be started."""
    comptime UNFINISHED: Int = 1
    """The tool was killed or ran out of time."""
    var kind: Int
    var tool: String
    var why: String

    def __init__(out self, kind: Int, tool: String, why: String):
        self.kind = kind
        self.tool = tool.copy()
        self.why = why.copy()

    @staticmethod
    def spawn(tool: String, source: String) -> Self:
        return Self(Self.SPAWN, tool, source)

    @staticmethod
    def unfinished(tool: String, why: String) -> Self:
        return Self(Self.UNFINISHED, tool, why)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.tool == other.tool and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.SPAWN:
            writer.write(self.tool, " could not be run: ", self.why)
        else:
            writer.write(self.tool, " did not finish: ", self.why)


trait MacVerify(Copyable, Deinitable, Movable):
    """The macOS checks of a package's files, made by the adapter the daemon provides."""

    def quarantine(self, path: String) raises VerifyIoError -> Bool:
        """Whether the entry at `path` (a file or a directory, a link not followed) carries a `com.apple.quarantine`
        extended attribute."""
        ...

    def signature(self, binary: String) raises VerifyIoError -> SignatureVerdict:
        """What `codesign --verify --strict` says of the Mach-O file `binary`: whether it holds a valid signature of its own
        bytes, ad-hoc or of any identity. Not a team identity, not notarisation."""
        ...
