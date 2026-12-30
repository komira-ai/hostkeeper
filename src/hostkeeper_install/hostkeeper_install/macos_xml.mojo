# =============================================================================
# macos_xml.mojo -- a reader of the little XML a `.pkg` holds (`Distribution`, `PackageInfo`): its elements in document order,
# each with its name, its attributes and the text before the next tag. It reads no DTD and resolves only the five predefined
# entities and character references; anything else it cannot read is an error, so a document is never read as holding less
# than it does.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/macos_pkg/xml.rs.
#
# Deviations from the Rust: the attributes are two parallel lists (`attribute_names`, `attribute_values`) in the order the tag
# gives them, where the Rust holds a `BTreeMap`; an error is one struct with a kind and the Rust `Display` text; the white space
# that ends a tag's name and that surrounds an attribute is ASCII white space (the Rust `char::is_whitespace` also takes the
# Unicode kinds, which no `pkgbuild` or `productbuild` output holds); `start_tag` is public so that its one refusal no document
# reaches (a value with no closing quote, which `tag_end` finds unclosed first) is tested.
# =============================================================================

from hostkeeper_install._text import trim


struct XmlError(Copyable, Equatable, Movable, Writable):
    """Why a document was not read."""

    comptime UNCLOSED: Int = 0
    comptime NO_NAME: Int = 1
    comptime BAD_ATTRIBUTE: Int = 2
    comptime DOUBLE_ATTRIBUTE: Int = 3
    comptime ENTITY: Int = 4
    comptime DOCTYPE: Int = 5
    var kind: Int
    """Which refusal this is."""
    var a: String
    """The element (`BAD_ATTRIBUTE`, `DOUBLE_ATTRIBUTE`) or the entity's text (`ENTITY`)."""
    var b: String
    """The attribute (`DOUBLE_ATTRIBUTE`)."""

    def __init__(out self, kind: Int, a: String, b: String):
        self.kind = kind
        self.a = a.copy()
        self.b = b.copy()

    @staticmethod
    def unclosed() -> Self:
        return Self(Self.UNCLOSED, String(), String())

    @staticmethod
    def no_name() -> Self:
        return Self(Self.NO_NAME, String(), String())

    @staticmethod
    def bad_attribute(element: String) -> Self:
        return Self(Self.BAD_ATTRIBUTE, element, String())

    @staticmethod
    def double_attribute(element: String, attribute: String) -> Self:
        return Self(Self.DOUBLE_ATTRIBUTE, element, attribute)

    @staticmethod
    def entity(name: String) -> Self:
        return Self(Self.ENTITY, name, String())

    @staticmethod
    def doctype() -> Self:
        return Self(Self.DOCTYPE, String(), String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.a == other.a and self.b == other.b

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.UNCLOSED:
            writer.write("a tag is not closed")
        elif self.kind == Self.NO_NAME:
            writer.write("a tag has no name")
        elif self.kind == Self.BAD_ATTRIBUTE:
            writer.write("an attribute of <", self.a, "> is not name=\"value\"")
        elif self.kind == Self.DOUBLE_ATTRIBUTE:
            writer.write("<", self.a, "> names the attribute ", self.b, " twice")
        elif self.kind == Self.ENTITY:
            writer.write("an entity \"", self.a, "\" that is not one of XML's own")
        else:
            writer.write("a document type declaration, which is not read")


struct Element(Copyable, Movable):
    """One element: its name, its attributes, and the text that follows its start tag up to the next tag, entities resolved and
    trimmed."""

    var name: String
    var attribute_names: List[String]
    var attribute_values: List[String]
    var text: String

    def __init__(out self, name: String):
        self.name = name.copy()
        self.attribute_names = List[String]()
        self.attribute_values = List[String]()
        self.text = String()

    def attribute(self, name: String) -> Optional[String]:
        """The attribute `name`'s value."""
        for i in range(len(self.attribute_names)):
            if self.attribute_names[i] == name:
                return Optional[String](self.attribute_values[i].copy())
        return None


def _is_space(b: UInt8) -> Bool:
    return b == 32 or b == 9 or b == 10 or b == 13 or b == 11 or b == 12


def _slice(text: String, start: Int, end: Int) -> String:
    return String(text[byte=start:end])


def _find(text: String, needle: String, from_at: Int) -> Int:
    """The byte place of the first `needle` of `text` at or after `from_at`; -1 when there is none."""
    var hay = text.as_bytes()
    var pin = needle.as_bytes()
    var n = len(hay)
    var m = len(pin)
    var at = from_at
    while at + m <= n:
        var same = True
        for k in range(m):
            if hay[at + k] != pin[k]:
                same = False
                break
        if same:
            return at
        at += 1
    return -1


def _starts_at(text: String, at: Int, prefix: String) -> Bool:
    var hay = text.as_bytes()
    var pin = prefix.as_bytes()
    if at + len(pin) > len(hay):
        return False
    for k in range(len(pin)):
        if hay[at + k] != pin[k]:
            return False
    return True


def _tag_end(text: String, start: Int) -> Int:
    """Where the tag that starts at `start` ends: its first `>` outside a quoted value; -1 when it is not closed."""
    var bytes = text.as_bytes()
    var quote = UInt8(0)
    var at = start
    while at < len(bytes):
        var c = bytes[at]
        if quote == 0:
            if c == UInt8(ord(">")):
                return at
            if c == UInt8(ord('"')) or c == UInt8(ord("'")):
                quote = c
        elif c == quote:
            quote = 0
        at += 1
    return -1


def elements(text: String) raises XmlError -> List[Element]:
    """The elements of `text`, in document order. Comments, processing instructions and end tags are skipped; CDATA is read as
    text."""
    var found = List[Element]()
    var rest = 0
    var n = text.byte_length()
    while rest < n:
        var start = _find(text, "<", rest)
        if start < 0:
            break
        if _starts_at(text, start, "<!--"):
            var end = _find(text, "-->", start + 4)
            if end < 0:
                raise XmlError.unclosed()
            rest = end + 3
            continue
        if _starts_at(text, start, "<![CDATA["):
            var end = _find(text, "]]>", start + 9)
            if end < 0:
                raise XmlError.unclosed()
            if len(found) > 0:
                found[len(found) - 1].text += trim(_slice(text, start + 9, end))
            rest = end + 3
            continue
        if _starts_at(text, start, "<!"):
            raise XmlError.doctype()
        if _starts_at(text, start, "<?"):
            var end = _find(text, "?>", start + 2)
            if end < 0:
                raise XmlError.unclosed()
            rest = end + 2
            continue
        var end = _tag_end(text, start)
        if end < 0:
            raise XmlError.unclosed()
        var tag = _slice(text, start + 1, end)
        rest = end + 1
        if tag.startswith("/"):
            continue
        if tag.endswith("/"):
            tag = _slice(tag, 0, tag.byte_length() - 1)
        var element = start_tag(tag)
        var next = _find(text, "<", rest)
        if next < 0:
            next = n
        element.text = _unescape(trim(_slice(text, rest, next)))
        found.append(element^)
    return found^


def _leading_space(text: String) -> Int:
    """How many bytes of white space `text` starts with."""
    var bytes = text.as_bytes()
    var at = 0
    while at < len(bytes) and _is_space(bytes[at]):
        at += 1
    return at


def _first_byte(text: String) -> Int:
    """The first byte of `text`; -1 when it is empty."""
    var bytes = text.as_bytes()
    if len(bytes) == 0:
        return -1
    return Int(bytes[0])


def start_tag(tag: String) raises XmlError -> Element:
    """The element of a start tag's inside: `name a="1" b='2'`."""
    var inside = trim(tag)
    var bytes = inside.as_bytes()
    var name_end = len(bytes)
    for i in range(len(bytes)):
        if _is_space(bytes[i]):
            name_end = i
            break
    var name = _slice(inside, 0, name_end)
    if name.byte_length() == 0:
        raise XmlError.no_name()
    var element = Element(name)
    var rest = trim(_slice(inside, name_end, inside.byte_length()))
    while rest.byte_length() > 0:
        var eq = _find(rest, "=", 0)
        if eq < 0:
            raise XmlError.bad_attribute(name)
        var key = trim(_slice(rest, 0, eq))
        var raw = _slice(rest, eq + 1, rest.byte_length())
        # `trim_start`: the value starts at its quote.
        var value = _slice(raw, _leading_space(raw), raw.byte_length())
        var first = _first_byte(value)
        if first != ord('"') and first != ord("'"):
            raise XmlError.bad_attribute(name)
        var quote = chr(first)
        var close = _find(value, quote, 1)
        if close < 0:
            raise XmlError.bad_attribute(name)
        var key_bytes = key.as_bytes()
        var key_bad = len(key_bytes) == 0
        for b in key_bytes:
            if _is_space(b):
                key_bad = True
        if key_bad:
            raise XmlError.bad_attribute(name)
        var text = _unescape(_slice(value, 1, close))
        for existing in element.attribute_names:
            if existing == key:
                raise XmlError.double_attribute(name, key)
        element.attribute_names.append(key)
        element.attribute_values.append(text^)
        rest = trim(_slice(value, close + 1, value.byte_length()))
    return element^


def _unescape(text: String) raises XmlError -> String:
    """`text` with its entities and character references resolved."""
    var out = String()
    var rest = text.copy()
    while True:
        var at = _find(rest, "&", 0)
        if at < 0:
            break
        out += _slice(rest, 0, at)
        var after = _slice(rest, at + 1, rest.byte_length())
        var end = _find(after, ";", 0)
        if end < 0:
            raise XmlError.entity(after)
        var name = _slice(after, 0, end)
        if name == "amp":
            out += "&"
        elif name == "lt":
            out += "<"
        elif name == "gt":
            out += ">"
        elif name == "quot":
            out += '"'
        elif name == "apos":
            out += "'"
        else:
            var code = _character(name)
            if code < 0:
                raise XmlError.entity(name)
            out += chr(code)
        rest = _slice(after, end + 1, after.byte_length())
    out += rest
    return out^


def _digit(b: UInt8, hex: Bool) -> Int:
    if b >= UInt8(ord("0")) and b <= UInt8(ord("9")):
        return Int(b) - ord("0")
    if hex and b >= UInt8(ord("a")) and b <= UInt8(ord("f")):
        return Int(b) - ord("a") + 10
    if hex and b >= UInt8(ord("A")) and b <= UInt8(ord("F")):
        return Int(b) - ord("A") + 10
    return -1


def _character(name: String) -> Int:
    """A character reference's code point: `#38` or `#x26`; -1 when it is no reference or no character."""
    var bytes = name.as_bytes()
    if len(bytes) < 2 or bytes[0] != UInt8(ord("#")):
        return -1
    var hex = bytes[1] == UInt8(ord("x"))
    var from_at = 1
    if hex:
        from_at = 2
    if from_at >= len(bytes):
        return -1
    var value = 0
    for i in range(from_at, len(bytes)):
        var d = _digit(bytes[i], hex)
        if d < 0:
            return -1
        value = value * (16 if hex else 10) + d
        if value > 0x10FFFF:
            return -1
    if value >= 0xD800 and value <= 0xDFFF:
        return -1
    return value
