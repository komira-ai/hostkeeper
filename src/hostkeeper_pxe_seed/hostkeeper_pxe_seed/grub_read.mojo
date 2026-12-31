# =============================================================================
# grub_read.mojo -- a reader of GRUB's script language, for the tests: enough of
# it to read the files this package generates as GRUB reads them, and to refuse
# anything it does not model rather than read it some other way.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-seed/tests/support/grub.rs. It follows the
# lexer of GRUB 2's scripts (`grub-core/script/yylex.l` and the GRUB manual,
# "Shell-like scripting"):
#
#   * Commands end at a newline or an unquoted `;`.
#   * Words are split by unquoted blanks (space and tab).
#   * Outside quotes, `\` takes the next character literally, and a `\` before a
#     newline joins the two lines.
#   * Inside `'...'` every character is literal.
#   * Inside `"..."`, `\` escapes only `$`, `"`, `\` and a newline; any other `\`
#     stays as written.
#   * `$name` and `${name}` are variable references, outside single quotes. They
#     are kept as references, not expanded.
#   * `{` and `}` standing as words open and close a block. A `menuentry` command
#     takes the block that follows its arguments.
#   * `#` at the start of a word begins a comment, which runs to the end of the
#     line.
#
# The metacharacters `|`, `&`, `<` and `>`, and the words `if`, `for`, `while`,
# `function` and the like, are refused: these files never use them, so a file
# that did would not be read as GRUB reads it.
#
# Deviation from the Rust: a command's block is not a nested `Vec<Command>` but
# an index into `Script.blocks`, so a command holds no list of commands.
# =============================================================================

from hostkeeper_config import debug_char, debug_str
from hostkeeper_pxe_seed._text import is_alnum, same_optional, split


struct GrubError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a text is not read as a GRUB script."""

    var message: String
    """What the reader does not model, or GRUB would refuse."""

    def __init__(out self, message: String):
        self.message = message.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return self.message != other.message

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


struct Part(Copyable, Equatable, Movable, Writable):
    """One piece of a word: literal text, or a variable reference."""

    comptime TEXT: Int = 0
    """Literal text."""
    comptime VAR: Int = 1
    """A variable reference, by its name."""

    var kind: Int
    """`TEXT` or `VAR`."""
    var text: String
    """The text, or the variable's name."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    @staticmethod
    def literal(text: String) -> Self:
        """A piece of literal text."""
        return Self(Self.TEXT, text)

    @staticmethod
    def variable(name: String) -> Self:
        """A reference to the variable `name`."""
        return Self(Self.VAR, name)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.TEXT:
            writer.write(self.text)
        else:
            writer.write("${", self.text, "}")


struct Word(Copyable, Equatable, Movable, Writable):
    """One word: its pieces, adjacent pieces of text joined."""

    var parts: List[Part]
    """The pieces."""

    def __init__(out self, var parts: List[Part]):
        self.parts = parts^

    def text(self) -> Optional[String]:
        """The word's text when it holds no variable reference."""
        if len(self.parts) == 0:
            return Optional[String](String())
        if len(self.parts) == 1 and self.parts[0].kind == Part.TEXT:
            return Optional[String](self.parts[0].text.copy())
        return Optional[String]()

    def spelled(self) -> String:
        """The word written with each variable as `${name}`, for asserting a word that holds one."""
        var out = String()
        for i in range(len(self.parts)):
            out += String(self.parts[i])
        return out^

    def __eq__(self, other: Self) -> Bool:
        return self.parts == other.parts

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.spelled())


struct Command(Copyable, Equatable, Movable, Writable):
    """One command: its words, and for a `menuentry`, the block of commands it holds."""

    var words: List[Word]
    """The words."""
    var block: Optional[Int]
    """The index of the command's block in `Script.blocks`, for a `menuentry`."""

    def __init__(out self, var words: List[Word], block: Optional[Int]):
        self.words = words^
        self.block = block

    def texts(self) raises GrubError -> List[String]:
        """The command's words as text; a word that holds a variable is refused."""
        var out = List[String]()
        for i in range(len(self.words)):
            var text = self.words[i].text()
            if not text:
                raise GrubError("a word with no variable")
            out.append(text.take())
        return out^

    def spelled(self) -> List[String]:
        """The command's words, each spelled with its variables as `${name}`."""
        var out = List[String]()
        for i in range(len(self.words)):
            out.append(self.words[i].spelled())
        return out^

    def __eq__(self, other: Self) -> Bool:
        return self.words == other.words and same_optional(self.block, other.block)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        for i in range(len(self.words)):
            if i > 0:
                writer.write(" ")
            writer.write(self.words[i])


struct Script(Copyable, Movable):
    """The commands of a GRUB script, and the blocks they hold."""

    var commands: List[Command]
    """The commands of the top level."""
    var blocks: List[List[Command]]
    """Every block, by the index a command names."""

    def __init__(out self, var commands: List[Command], var blocks: List[List[Command]]):
        self.commands = commands^
        self.blocks = blocks^

    def block_of(self, command: Command) -> Optional[List[Command]]:
        """The commands of `command`'s block, or nothing when it has none."""
        if not command.block:
            return Optional[List[Command]]()
        return Optional[List[Command]](self.blocks[command.block.value()].copy())


struct _Token(Copyable, Movable):
    """A token of the lexer: a word, or the end of a command (a newline or an unquoted `;`)."""

    var is_word: Bool
    var word: Word

    def __init__(out self, is_word: Bool, var word: Word):
        self.is_word = is_word
        self.word = word^


comptime _RESERVED = "if then elif else fi for in do done while until function"
"""The reserved words, separated by spaces."""


def _chars(text: String) -> List[String]:
    """The characters of `text`, each as a text."""
    var out = List[String]()
    for c in text.codepoints():
        out.append(chr(Int(c.to_u32())))
    return out^


def _is_name_char(c: String) -> Bool:
    """Whether `c` is an ASCII letter, a digit or `_`."""
    var byte = Int(c.as_bytes()[0])
    return is_alnum(byte) or byte == 95


def _push_text(mut parts: List[Part], c: String):
    """Adds `c` to the last piece of `parts` when it is text, or as a new piece."""
    if len(parts) > 0 and parts[len(parts) - 1].kind == Part.TEXT:
        parts[len(parts) - 1].text += c
    else:
        parts.append(Part.literal(c))


def _variable(chars: List[String], mut i: Int) raises GrubError -> String:
    """Reads a variable reference after its `$`: `${name}` or `$name` (letters, digits and `_`)."""
    var name = String()
    if i < len(chars) and chars[i] == "{":
        i += 1
        while True:
            if i >= len(chars):
                raise GrubError("an unterminated ${...}")
            var c = chars[i].copy()
            i += 1
            if c == "}":
                break
            if not _is_name_char(c):
                raise GrubError(String(debug_char(c), " in a ${...} variable name"))
            name += c
        if name.byte_length() == 0:
            raise GrubError("an empty ${}")
        return name^
    while i < len(chars) and _is_name_char(chars[i]):
        name += chars[i]
        i += 1
    if name.byte_length() == 0:
        raise GrubError("a $ with no variable name")
    return name^


def _tokens(text: String) raises GrubError -> List[_Token]:
    """The tokens of `text`."""
    var chars = _chars(text)
    var out = List[_Token]()
    var in_word = False
    var parts = List[Part]()
    var i = 0
    while i < len(chars):
        var c = chars[i].copy()
        i += 1
        if c == " " or c == "\t" or c == "\n" or c == ";":
            if in_word:
                out.append(_Token(True, Word(parts.copy())))
                parts = List[Part]()
                in_word = False
            if c == "\n" or c == ";":
                out.append(_Token(False, Word(List[Part]())))
        elif c == "#" and not in_word:
            while i < len(chars) and chars[i] != "\n":
                i += 1
        elif c == "|" or c == "&" or c == "<" or c == ">":
            raise GrubError(String("the metacharacter ", debug_char(c), " is not read"))
        elif c == "\\":
            if i >= len(chars):
                raise GrubError("a \\ at the end of the text")
            var next = chars[i].copy()
            i += 1
            if next != "\n":
                in_word = True
                _push_text(parts, next)
        elif c == "'":
            in_word = True
            while True:
                if i >= len(chars):
                    raise GrubError("an unterminated '...'")
                var inner = chars[i].copy()
                i += 1
                if inner == "'":
                    break
                _push_text(parts, inner)
            if len(parts) == 0:
                parts.append(Part.literal(String()))
        elif c == '"':
            in_word = True
            while True:
                if i >= len(chars):
                    raise GrubError('an unterminated "..."')
                var inner = chars[i].copy()
                i += 1
                if inner == '"':
                    break
                if inner == "\\":
                    if i >= len(chars):
                        raise GrubError('an unterminated "..."')
                    var next = chars[i].copy()
                    i += 1
                    if next == "$" or next == '"' or next == "\\":
                        _push_text(parts, next)
                    elif next != "\n":
                        _push_text(parts, "\\")
                        _push_text(parts, next)
                elif inner == "$":
                    parts.append(Part.variable(_variable(chars, i)))
                else:
                    _push_text(parts, inner)
            if len(parts) == 0:
                parts.append(Part.literal(String()))
        elif c == "$":
            var name = _variable(chars, i)
            in_word = True
            parts.append(Part.variable(name))
        else:
            in_word = True
            _push_text(parts, c)
    if in_word:
        out.append(_Token(True, Word(parts.copy())))
    return out^


def _is_bare(word: Word, text: String) -> Bool:
    """Whether `word` is the text `text`, with no variable."""
    var own = word.text()
    return Bool(own) and own.value() == text


def _is_reserved(word: Word) -> Bool:
    """Whether `word` is one of the reserved words."""
    var own = word.text()
    if not own:
        return False
    var reserved = split(String(_RESERVED), 32)
    for i in range(len(reserved)):
        if reserved[i] == own.value():
            return True
    return False


struct _Parser(Movable):
    """The tokens of a script, the next one to read, and the blocks read so far."""

    var tokens: List[_Token]
    var pos: Int
    var blocks: List[List[Command]]

    def __init__(out self, var tokens: List[_Token]):
        self.tokens = tokens^
        self.pos = 0
        self.blocks = List[List[Command]]()

    def commands(mut self, nested: Bool) raises GrubError -> List[Command]:
        """Reads commands until the end of the text (`nested` false) or a `}` word (`nested` true)."""
        var out = List[Command]()
        var words = List[Word]()
        while True:
            if self.pos >= len(self.tokens):
                if nested:
                    raise GrubError("a { block with no }")
                if len(words) > 0:
                    out.append(Command(words.copy(), Optional[Int]()))
                return out^
            var token = self.tokens[self.pos].copy()
            self.pos += 1
            if not token.is_word:
                if len(words) > 0:
                    out.append(Command(words.copy(), Optional[Int]()))
                    words = List[Word]()
            elif len(words) == 0 and _is_bare(token.word, "}"):
                if nested:
                    return out^
                raise GrubError("a } with no {")
            elif _is_bare(token.word, "}"):
                raise GrubError("a } in the middle of a command")
            elif _is_bare(token.word, "{"):
                if len(words) == 0 or not _is_bare(words[0], "menuentry"):
                    raise GrubError("a { block that does not follow menuentry")
                var block = self.commands(True)
                self.blocks.append(block^)
                out.append(Command(words.copy(), Optional[Int](len(self.blocks) - 1)))
                words = List[Word]()
            else:
                if len(words) == 0 and _is_reserved(token.word):
                    raise GrubError(String("the reserved word ", debug_str(token.word.spelled()), " is not read"))
                words.append(token.word.copy())


def read(text: String) raises GrubError -> Script:
    """The commands of a GRUB script, as GRUB reads them; an error for what the reader does not model or GRUB would
    refuse."""
    var parser = _Parser(_tokens(text))
    var commands = parser.commands(False)
    return Script(commands^, parser.blocks.copy())
