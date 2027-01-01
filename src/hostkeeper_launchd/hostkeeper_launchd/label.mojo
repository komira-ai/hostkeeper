# =============================================================================
# label.mojo -- the reverse-DNS prefix and the launchd labels of the daemon and of each step job.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/src/label.rs. A label is 1 to 255 bytes of ASCII letters, digits, `.`, `_` and `-`. The
# step job of a unit `updater-<service>-<step>-<generation>` has the label `<prefix>.hostkeeper.step.<service>.<step>.<generation>`,
# the unit being read from the right (the service may hold dashes); the word of a `[hook] boot` step, `boot`, is accepted for the
# step.
#
# Deviations from the Rust: an error is a struct with a `kind` and the fields of every case (H16's shape), its `Display` text
# is `write_to`; the generation is read as a number of at most 64 bits as `u64::parse` does (digits only, no sign).
# =============================================================================

from hostkeeper_config.debug_text import debug_str
from hostkeeper_config._text import parse_u64, rfind_byte, slice
from hostkeeper_hook import Step

comptime REVERSE_DNS_PREFIX = "dev.hostkeeper"
"""The reverse-DNS prefix of every label hostkeeper gives a launchd job."""
comptime MAX_LABEL: Int = 255
"""The longest label, in bytes."""
comptime _UNIT_PREFIX = "updater-"
comptime _BOOT_WORD = "boot"


struct LabelError(Copyable, Equatable, Movable, Writable):
    """Why a label could not be made."""

    comptime EMPTY: Int = 0
    comptime TOO_LONG: Int = 1
    comptime BAD_CHARACTER: Int = 2
    comptime NOT_A_STEP_UNIT: Int = 3
    var kind: Int
    """Which refusal this is."""
    var len: Int
    """The length of `TOO_LONG`."""
    var label: String
    """The label of `BAD_CHARACTER`."""
    var byte: Int
    """The first byte of the label that a label may not hold."""
    var unit: String
    """The unit of `NOT_A_STEP_UNIT`."""

    def __init__(out self, kind: Int, len: Int, label: String, byte: Int, unit: String):
        self.kind = kind
        self.len = len
        self.label = label.copy()
        self.byte = byte
        self.unit = unit.copy()

    @staticmethod
    def empty() -> Self:
        return Self(Self.EMPTY, 0, String(), 0, String())

    @staticmethod
    def too_long(len: Int) -> Self:
        return Self(Self.TOO_LONG, len, String(), 0, String())

    @staticmethod
    def bad_character(label: String, byte: Int) -> Self:
        return Self(Self.BAD_CHARACTER, 0, label, byte, String())

    @staticmethod
    def not_a_step_unit(unit: String) -> Self:
        return Self(Self.NOT_A_STEP_UNIT, 0, String(), 0, unit)

    def reason(self) -> String:
        """The short token that names the refusal."""
        if self.kind == Self.EMPTY:
            return "label_empty"
        if self.kind == Self.TOO_LONG:
            return "label_too_long"
        if self.kind == Self.BAD_CHARACTER:
            return "label_bad_character"
        return "label_not_a_step_unit"

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.len == other.len
            and self.label == other.label
            and self.byte == other.byte
            and self.unit == other.unit
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.EMPTY:
            writer.write("a launchd label may not be empty")
        elif self.kind == Self.TOO_LONG:
            writer.write("a launchd label is at most 255 bytes, this one is ", self.len)
        elif self.kind == Self.BAD_CHARACTER:
            var hex = String()
            var digits = "0123456789abcdef"
            hex += String(digits[byte = self.byte // 16 : self.byte // 16 + 1])
            hex += String(digits[byte = self.byte % 16 : self.byte % 16 + 1])
            writer.write("launchd label ", debug_str(self.label), " holds the byte 0x", hex, ", which a label may not")
        else:
            writer.write(debug_str(self.unit), " is not the name of a step unit (updater-<service>-<step>-<generation>)")


def _is_label_byte(byte: UInt8) -> Bool:
    var n = Int(byte)
    return (
        (n >= 48 and n <= 57)
        or (n >= 65 and n <= 90)
        or (n >= 97 and n <= 122)
        or n == ord(".")
        or n == ord("_")
        or n == ord("-")
    )


struct Label(Copyable, Equatable, Movable, Writable):
    """A launchd label: 1 to 255 bytes of ASCII letters, digits, `.`, `_` and `-`."""

    var _text: String

    def __init__(out self, *, _checked: String):
        self._text = _checked.copy()

    @staticmethod
    def parse(text: String) raises LabelError -> Label:
        """Checks `text` and wraps it: refused when empty, when over 255 bytes, or at its first byte of another class."""
        var bytes = text.as_bytes()
        if len(bytes) == 0:
            raise LabelError.empty()
        if len(bytes) > MAX_LABEL:
            raise LabelError.too_long(len(bytes))
        for i in range(len(bytes)):
            if not _is_label_byte(bytes[i]):
                raise LabelError.bad_character(text, Int(bytes[i]))
        return Label(_checked=text)

    def as_str(self) -> String:
        """The label text."""
        return self._text.copy()

    @staticmethod
    def daemon() -> Label:
        """The label of the daemon's own job: `<prefix>.hostkeeper`."""
        return Label(_checked=String(REVERSE_DNS_PREFIX) + ".hostkeeper")

    @staticmethod
    def step(service: String, step: Step, generation: UInt64) raises LabelError -> Label:
        """The label of the job `step` of `service` runs in during update `generation`."""
        return Label.parse(
            String(REVERSE_DNS_PREFIX) + ".hostkeeper.step." + service + "." + String(step.name()) + "." + String(generation)
        )

    @staticmethod
    def from_unit(unit: String) raises LabelError -> Label:
        """The step label of a unit name `updater-<service>-<step>-<generation>`, read from the right: the generation digits,
        then the step word (a step's name, or `boot`), then the service, which may hold dashes."""
        var prefix = String(_UNIT_PREFIX)
        if not unit.startswith(prefix):
            raise LabelError.not_a_step_unit(unit)
        var rest = slice(unit, prefix.byte_length(), unit.byte_length())
        var dash = rfind_byte(rest, ord("-"))
        if dash < 0:
            raise LabelError.not_a_step_unit(unit)
        var digits = slice(rest, dash + 1, rest.byte_length())
        var generation = parse_u64(digits)
        if not generation:
            raise LabelError.not_a_step_unit(unit)
        rest = slice(rest, 0, dash)
        dash = rfind_byte(rest, ord("-"))
        if dash < 0:
            raise LabelError.not_a_step_unit(unit)
        var word = slice(rest, dash + 1, rest.byte_length())
        var service = slice(rest, 0, dash)
        if service.byte_length() == 0 or not _is_word(word):
            raise LabelError.not_a_step_unit(unit)
        return Label.parse(
            String(REVERSE_DNS_PREFIX) + ".hostkeeper.step." + service + "." + word + "." + String(generation.value())
        )

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def __lt__(self, other: Self) -> Bool:
        return self._text < other._text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._text)


def _is_word(word: String) -> Bool:
    """Whether `word` is `boot` or the name of one of the eight steps."""
    if word == _BOOT_WORD:
        return True
    var steps = Step.all()
    steps.append(Step.UNINSTALL)
    steps.append(Step.DRAIN)
    steps.append(Step.RESUME)
    for step in steps:
        if String(step.name()) == word:
            return True
    return False
