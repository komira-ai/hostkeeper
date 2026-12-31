# =============================================================================
# kernel.mojo -- the parameters a seed adds to the installed kernel's command
# line (`--kernel-parameter`, repeatable).
# =============================================================================
#
# The port of crates/hostkeeper-pxe-seed/src/kernel.rs. Each is checked once
# when it is made, so the seed cannot fail: a setting read only at boot, such as
# `fuse.enable_uring=1` for a kernel whose fuse is built in.
#
# One value is one word, `<name>` or `<name>=<value>`: 1 to 256 printable ASCII
# characters with no space, `"`, `\`, `$` or a backtick (the word is written
# inside a double-quoted shell string), and a name of `A-Za-z0-9._-`.
# `KernelParameters` holds the words of one run, in the order given: at most
# `MAX_KERNEL_PARAMETERS`, no name twice.
#
# The seed writes them to their own GRUB defaults file, `KERNEL_PARAMETERS_FILE`,
# added to `GRUB_CMDLINE_LINUX`, and not to the serial console's file, which the
# daemon keeps at the console's bytes alone (`GRUB_CONSOLE_FILE`).
# =============================================================================

from hostkeeper_pxe_seed._text import all_word_bytes, find_byte, slice

comptime KERNEL_PARAMETERS_FILE = "/etc/default/grub.d/98_hostkeeper_parameters.cfg"
"""The GRUB defaults file of the kernel parameters. GRUB reads each file of `/etc/default/grub.d/` in name order, and
each of these files adds to `GRUB_CMDLINE_LINUX`, so the order of this file and the serial console's does not change
the command line's words."""

comptime MAX_KERNEL_PARAMETERS: Int = 32
"""The most kernel parameters one seed adds."""

comptime MAX_KERNEL_PARAMETER: Int = 256
"""The longest kernel parameter, in bytes."""


struct KernelParameterError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a `--kernel-parameter` value was refused."""

    def __init__(out self):
        pass

    def __eq__(self, other: Self) -> Bool:
        return True

    def __ne__(self, other: Self) -> Bool:
        return False

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "--kernel-parameter is not <name> or <name>=<value>: 1 to 256 printable ASCII characters without a space, a quote, a backslash, a $ or a backtick, and a name of A-Za-z0-9._-"
        )


struct KernelParameter(Copyable, Equatable, Movable, Writable):
    """One word of the kernel's command line, as `KernelParameter.parse` reads it."""

    var _text: String

    def __init__(out self, *, _checked: String):
        """For `parse` alone, with a word that keeps the rules."""
        self._text = _checked.copy()

    @staticmethod
    def parse(text: String) raises KernelParameterError -> KernelParameter:
        """`text` as one word of the command line, or `KernelParameterError`."""
        var bytes = text.as_bytes()
        var printable = True
        for i in range(len(bytes)):
            var byte = Int(bytes[i])
            if byte < 33 or byte > 126 or byte == 34 or byte == 92 or byte == 36 or byte == 96:
                printable = False
        var at = find_byte(text, 61)
        var name = text.copy()
        if at >= 0:
            name = slice(text, 0, at)
        var named = name.byte_length() > 0 and all_word_bytes(name, "._-")
        var size = len(bytes)
        if size >= 1 and size <= MAX_KERNEL_PARAMETER and printable and named:
            return KernelParameter(_checked=text)
        raise KernelParameterError()

    def as_str(self) -> String:
        """The word, such as `fuse.enable_uring=1`."""
        return self._text.copy()

    def name(self) -> String:
        """The name: the word up to its first `=`, or the whole word."""
        var at = find_byte(self._text, 61)
        if at < 0:
            return self._text.copy()
        return slice(self._text, 0, at)

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._text)


struct KernelParametersError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why the kernel parameters of a run were refused."""

    comptime TOO_MANY: Int = 0
    """More than `MAX_KERNEL_PARAMETERS` (`count`)."""
    comptime DUPLICATE: Int = 1
    """Two words of one name, whose order would decide which the kernel takes (`name`)."""

    var kind: Int
    """Which refusal this is."""
    var count: Int
    """For `TOO_MANY`: how many words were given."""
    var name: String
    """For `DUPLICATE`: the name."""

    def __init__(out self, kind: Int, count: Int, name: String):
        self.kind = kind
        self.count = count
        self.name = name.copy()

    @staticmethod
    def too_many(count: Int) -> Self:
        """The refusal of `count` words."""
        return Self(Self.TOO_MANY, count, String())

    @staticmethod
    def duplicate(name: String) -> Self:
        """The refusal of the name `name`, given twice."""
        return Self(Self.DUPLICATE, 0, name)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.count == other.count and self.name == other.name

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.TOO_MANY:
            writer.write("--kernel-parameter is given ", self.count, " times, over ", MAX_KERNEL_PARAMETERS)
        else:
            writer.write("--kernel-parameter's name ", self.name, " is given twice")


struct KernelParameters(Copyable, Equatable, Movable):
    """The kernel parameters of a run, in the order given: none by default, and then the seed writes no file of them, as
    without this input."""

    var _parameters: List[KernelParameter]

    def __init__(out self):
        """No parameter."""
        self._parameters = List[KernelParameter]()

    def __init__(out self, *, _checked: List[KernelParameter]):
        """For `new` alone, with parameters that keep the rules."""
        self._parameters = _checked.copy()

    @staticmethod
    def new(parameters: List[KernelParameter]) raises KernelParametersError -> KernelParameters:
        """`parameters`, in their order, once there are at most `MAX_KERNEL_PARAMETERS` and no two share a name."""
        if len(parameters) > MAX_KERNEL_PARAMETERS:
            raise KernelParametersError.too_many(len(parameters))
        for index in range(len(parameters)):
            var name = parameters[index].name()
            for earlier in range(index):
                if parameters[earlier].name() == name:
                    raise KernelParametersError.duplicate(name)
        return KernelParameters(_checked=parameters)

    def parameters(self) -> List[KernelParameter]:
        """The parameters, in their order."""
        return self._parameters.copy()

    def grub_defaults(self) -> String:
        """The text of `KERNEL_PARAMETERS_FILE`: one line that adds the words, in their order, to
        `GRUB_CMDLINE_LINUX`."""
        var words = String()
        for index in range(len(self._parameters)):
            if index > 0:
                words += " "
            words += self._parameters[index].as_str()
        return String('GRUB_CMDLINE_LINUX="$GRUB_CMDLINE_LINUX ', words, '"\n')

    def __eq__(self, other: Self) -> Bool:
        return self._parameters == other._parameters

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
