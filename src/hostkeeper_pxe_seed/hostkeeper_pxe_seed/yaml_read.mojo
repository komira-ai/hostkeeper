# =============================================================================
# yaml_read.mojo -- a reader of the YAML subset the seeds are written in, for
# the tests: every scalar of a document, with its path.
# =============================================================================
#
# The port of the `scalars` function of crates/hostkeeper-pxe-seed/tests/seed.rs,
# which reads a seed with `saphyr-parser`'s events. Mojo has no YAML parser, so
# this reads the subset the seeds use and refuses everything else, rather than
# read it some other way:
#
#   * block mappings (`key: value`, `key:` and the lines below it, more
#     indented) and block sequences (`- item`, at the key's indent or more); an
#     item that is `key: value` opens a mapping whose other keys are at the
#     column of its first;
#   * plain scalars, with a comment after ` #`; double-quoted scalars on one line,
#     with the escapes `\"`, `\\`, `\/`, `\n`, `\t` and `\r`; flow sequences of
#     those on one line (`[a, "b"]`);
#   * blank lines and lines that are comments.
#
# What the Rust asserts (no anchor, no tag, no alias, one document) is a refusal
# here: so are the document markers `---` and `...`, a tab in an indent, a
# single-quoted scalar, a block scalar (`|`, `>`), a flow mapping, a directive,
# an empty value, and a line that is neither `key: value` nor an item.
#
# A scalar's path is the Rust test's: a mapping's entry is `.key`, a sequence's
# item `[index]`, so the third item of the sequence under `late-commands` of
# `autoinstall` is `.autoinstall.late-commands[2]` and a scalar of a flow
# sequence that is the item of a block sequence is `.runcmd[1][0]`. A scalar is
# its text as written, unquoted and unescaped: `1`, `true` and `-1` are the
# strings `1`, `true` and `-1`.
# =============================================================================

from hostkeeper_pxe_seed._text import find_byte, lines, slice, tail, trim


struct YamlError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a text is not read as a YAML document of the subset."""

    var message: String
    """What is wrong, with the line when there is one."""

    def __init__(out self, message: String):
        self.message = message.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return self.message != other.message

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


struct YamlScalar(Copyable, Equatable, Movable, Writable):
    """One scalar of a document: its path and its text."""

    var path: String
    """Where the scalar is: `.key` for a mapping's entry, `[index]` for a sequence's item."""
    var value: String
    """The scalar's text, unquoted and unescaped."""

    def __init__(out self, path: String, value: String):
        self.path = path.copy()
        self.value = value.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.path == other.path and self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.path, " = ", self.value)


struct _Line(Copyable, Movable):
    """A line that holds something: its number from 1, its indent in spaces and its text after the indent."""

    var number: Int
    var indent: Int
    var text: String

    def __init__(out self, number: Int, indent: Int, text: String):
        self.number = number
        self.indent = indent
        self.text = text.copy()


struct _Quoted(Copyable, Movable):
    """A double-quoted scalar read: its text, and the index just past its closing quote."""

    var value: String
    var end: Int

    def __init__(out self, var value: String, end: Int):
        self.value = value^
        self.end = end


def _fail(number: Int, what: String) -> YamlError:
    """The refusal for line `number`."""
    return YamlError(String("line ", number, ": ", what))


def _spaces(text: String) -> Int:
    """How many spaces `text` starts with."""
    var bytes = text.as_bytes()
    var count = 0
    while count < len(bytes) and Int(bytes[count]) == 32:
        count += 1
    return count


def _is_item(text: String) -> Bool:
    """Whether `text` is a block sequence's item: `-` alone or `- ` and more."""
    return text == "-" or text.startswith("- ")


def _key_end(text: String) -> Int:
    """The index of the `:` that ends the plain key `text` starts with (one followed by a space or the end), or -1
    when `text` does not start with a plain key."""
    var bytes = text.as_bytes()
    var first = Int(bytes[0])
    if first == 34 or first == 91 or first == 123:
        return -1
    for i in range(len(bytes)):
        if Int(bytes[i]) == 58 and (i + 1 == len(bytes) or Int(bytes[i + 1]) == 32):
            return i
    return -1


def _read_quoted(text: String, start: Int, number: Int) raises YamlError -> _Quoted:
    """The double-quoted scalar of `text` that starts at `start`, which holds the opening quote."""
    var bytes = text.as_bytes()
    var out = String()
    var piece = start + 1
    var i = start + 1
    while i < len(bytes):
        var byte = Int(bytes[i])
        if byte == 34:
            out += slice(text, piece, i)
            return _Quoted(out^, i + 1)
        if byte == 92 and i + 1 < len(bytes):
            out += slice(text, piece, i)
            var escaped = Int(bytes[i + 1])
            if escaped == 34:
                out += '"'
            elif escaped == 92:
                out += "\\"
            elif escaped == 47:
                out += "/"
            elif escaped == 110:
                out += "\n"
            elif escaped == 116:
                out += "\t"
            elif escaped == 114:
                out += "\r"
            else:
                raise _fail(number, String("the escape \\", chr(escaped), " is not read"))
            i += 2
            piece = i
        else:
            i += 1
    raise _fail(number, "a double-quoted scalar is not closed on its line")


def _expect_end(text: String, end: Int, number: Int) raises YamlError:
    """That `text` holds nothing after `end` but blanks and a comment."""
    var rest = tail(text, end)
    var trimmed = trim(rest)
    if trimmed.byte_length() == 0 or (rest.startswith(" ") and trimmed.startswith("#")):
        return
    raise _fail(number, "something follows a scalar on its line")


struct _Reader(Movable):
    """The lines of a document, the next one to read, and the scalars found so far."""

    var rows: List[_Line]
    var pos: Int
    var found: List[YamlScalar]

    def __init__(out self, var rows: List[_Line]):
        self.rows = rows^
        self.pos = 0
        self.found = List[YamlScalar]()

    def node(mut self, indent: Int, path: String) raises YamlError:
        """The block collection that starts at the next line, which is indented by `indent`."""
        if _is_item(self.rows[self.pos].text):
            self.sequence(indent, path)
        else:
            self.mapping(indent, path)

    def nested(mut self, indent: Int, path: String, same_indent_ok: Bool, number: Int) raises YamlError:
        """The value of a key or an item whose own line holds none: the collection on the lines below, more indented
        than `indent`, or a sequence at `indent` itself under a key."""
        if self.pos < len(self.rows):
            var next_indent = self.rows[self.pos].indent
            if next_indent > indent:
                self.node(next_indent, path)
                return
            if same_indent_ok and next_indent == indent and _is_item(self.rows[self.pos].text):
                self.sequence(indent, path)
                return
        raise _fail(number, "an empty value is not read")

    def sequence(mut self, indent: Int, path: String) raises YamlError:
        """The items of the block sequence at `indent`."""
        var index = 0
        while self.pos < len(self.rows) and self.rows[self.pos].indent == indent and _is_item(self.rows[self.pos].text):
            var item_path = String(path, "[", index, "]")
            index += 1
            var line = self.rows[self.pos].copy()
            var after = tail(line.text, 1)
            var gap = _spaces(after)
            var content = tail(after, gap)
            if content.byte_length() == 0:
                self.pos += 1
                self.nested(indent, item_path, False, line.number)
            elif _is_item(content):
                raise _fail(line.number, "a sequence in a sequence item is not read")
            elif _key_end(content) >= 0:
                # The item is a mapping whose first key is on this line, at the column of its text.
                self.rows[self.pos] = _Line(line.number, indent + 1 + gap, content)
                self.mapping(indent + 1 + gap, item_path)
            else:
                self.pos += 1
                self.value(content, item_path, line.number)
        self._expect_dedent(indent)

    def mapping(mut self, indent: Int, path: String) raises YamlError:
        """The entries of the block mapping at `indent`."""
        while self.pos < len(self.rows) and self.rows[self.pos].indent == indent and not _is_item(
            self.rows[self.pos].text
        ):
            var line = self.rows[self.pos].copy()
            var colon = _key_end(line.text)
            if colon < 0:
                raise _fail(line.number, "this is neither `key: value` nor an item")
            var key = trim(slice(line.text, 0, colon))
            if key.byte_length() == 0:
                raise _fail(line.number, "a key is empty")
            var child = String(path, ".", key)
            var rest = tail(line.text, colon + 1)
            rest = tail(rest, _spaces(rest))
            self.pos += 1
            if rest.byte_length() == 0:
                self.nested(indent, child, True, line.number)
            else:
                self.value(rest, child, line.number)
        self._expect_dedent(indent)

    def _expect_dedent(self, indent: Int) raises YamlError:
        """That the next line, if there is one, is not indented more than the collection that just ended."""
        if self.pos < len(self.rows) and self.rows[self.pos].indent > indent:
            raise _fail(self.rows[self.pos].number, "this line is indented otherwise than the lines before it")

    def value(mut self, text: String, path: String, number: Int) raises YamlError:
        """The scalar or flow sequence `text` writes, at `path`."""
        var first = Int(text.as_bytes()[0])
        if first == 34:
            var quoted = _read_quoted(text, 0, number)
            _expect_end(text, quoted.end, number)
            self.found.append(YamlScalar(path, quoted.value))
        elif first == 91:
            self.flow(text, path, number)
        elif find_byte("{&*!|>'%@`", first) >= 0:
            raise _fail(number, String("a scalar starting with ", chr(first), " is not read"))
        else:
            var cut = text.find(" #").or_else(-1)
            var plain = text.copy()
            if cut >= 0:
                plain = slice(text, 0, cut)
            self.found.append(YamlScalar(path, trim(plain)))

    def flow(mut self, text: String, path: String, number: Int) raises YamlError:
        """The scalars of the flow sequence `text`, which starts with `[` and holds plain and double-quoted items."""
        var bytes = text.as_bytes()
        var size = len(bytes)
        var i = 1
        var index = 0
        var closed = False
        while not closed:
            i += _spaces(tail(text, i))
            if i >= size:
                raise _fail(number, "a flow sequence is not closed on its line")
            var byte = Int(bytes[i])
            if byte == 93:
                closed = True
                i += 1
                continue
            var item_path = String(path, "[", index, "]")
            index += 1
            if byte == 34:
                var quoted = _read_quoted(text, i, number)
                self.found.append(YamlScalar(item_path, quoted.value))
                i = quoted.end
            elif byte == 91 or byte == 123:
                raise _fail(number, "a collection inside a flow sequence is not read")
            else:
                var end = i
                while end < size and Int(bytes[end]) != 44 and Int(bytes[end]) != 93:
                    end += 1
                var plain = trim(slice(text, i, end))
                if plain.byte_length() == 0:
                    raise _fail(number, "an empty item of a flow sequence is not read")
                self.found.append(YamlScalar(item_path, plain))
                i = end
            i += _spaces(tail(text, i))
            if i < size and Int(bytes[i]) == 44:
                i += 1
            elif i < size and Int(bytes[i]) != 93:
                raise _fail(number, "an item of a flow sequence is not followed by , or ]")
        _expect_end(text, i, number)


def yaml_scalars(text: String) raises YamlError -> List[YamlScalar]:
    """Every scalar of the one YAML document `text` holds, as `(path, value)` in document order, or `YamlError` for
    what is not of the subset the module reads."""
    var rows = List[_Line]()
    var all_lines = lines(text)
    for i in range(len(all_lines)):
        var number = i + 1
        var indent = _spaces(all_lines[i])
        var rest = tail(all_lines[i], indent)
        if rest.startswith("\t"):
            raise _fail(number, "a tab in the indentation is not read")
        if rest.byte_length() == 0 or rest.startswith("#"):
            continue
        if rest == "---" or rest.startswith("--- ") or rest == "...":
            raise _fail(number, "a document marker is not read")
        rows.append(_Line(number, indent, rest))
    if len(rows) == 0:
        raise YamlError("there is no YAML document")
    var first_indent = rows[0].indent
    var reader = _Reader(rows^)
    reader.node(first_indent, String())
    if reader.pos < len(reader.rows):
        raise _fail(reader.rows[reader.pos].number, "this line is indented otherwise than the lines before it")
    return reader.found.copy()
