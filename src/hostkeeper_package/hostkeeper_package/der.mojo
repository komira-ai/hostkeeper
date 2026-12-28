# =============================================================================
# der.mojo -- just enough DER to read one extension of an X.509 certificate.
# =============================================================================
#
# The port of crates/hostkeeper-package/src/der.rs: the certificate's `tbsCertificate`, its `[3]` extensions, and an
# extension's value by its object identifier. Nothing here checks a signature; the verifier does that. What cannot be read is
# none.
#
# A byte string is a `List[UInt8]` in the API; the walk inside reads the list in place by offsets and copies only the element
# `tlv` answers.
# =============================================================================

from hostkeeper_package._text import is_utf8

comptime _BOOLEAN: UInt8 = 0x01
comptime _OCTET_STRING: UInt8 = 0x04
comptime _OBJECT_IDENTIFIER: UInt8 = 0x06
comptime _UTF8_STRING: UInt8 = 0x0C
comptime _SEQUENCE: UInt8 = 0x30
comptime _EXTENSIONS: UInt8 = 0xA3
"""`[3]`, constructed: the extensions of a `tbsCertificate`."""

comptime SOURCE_REPOSITORY_REF: UInt8 = 14
"""`1.3.6.1.4.1.57264.1.14`: the git ref the build ran on (`refs/tags/v1.2.3`)."""


def fulcio(arc: UInt8) -> List[UInt8]:
    """The DER content of the object identifier `1.3.6.1.4.1.57264.1.<arc>`, for an arc below 128 (a larger one is masked to
    seven bits), under which Sigstore's certificate authority (Fulcio) puts what it read from the build's identity token."""
    var oid = List[UInt8]()
    oid.append(0x2B)
    oid.append(0x06)
    oid.append(0x01)
    oid.append(0x04)
    oid.append(0x01)
    oid.append(0x83)
    oid.append(0xBF)
    oid.append(0x30)
    oid.append(0x01)
    oid.append(arc & 0x7F)
    return oid^


struct _Elem(Copyable, Movable):
    """One element of a byte string: its tag and where its content is, `[start, end)`."""

    var tag: UInt8
    var start: Int
    var end: Int

    def __init__(out self, tag: UInt8, start: Int, end: Int):
        self.tag = tag
        self.start = start
        self.end = end


def _elem(input: Span[UInt8, _], at: Int, limit: Int) -> Optional[_Elem]:
    """The element that starts at `at` in `input[:limit]`. Only the low tag numbers and the definite lengths of at most four
    bytes are read."""
    if at >= limit:
        return None
    var tag = input[at]
    if tag & 0x1F == 0x1F:
        return None
    var pos = at + 1
    if pos >= limit:
        return None
    var first = Int(input[pos])
    pos += 1
    var length = first
    if first >= 0x80:
        var count = first & 0x7F
        if count < 1 or count > 4:
            return None
        if limit - pos < count:
            return None
        length = 0
        for k in range(count):
            length = (length << 8) | Int(input[pos + k])
        pos += count
    if length > limit - pos:
        return None
    return Optional[_Elem](_Elem(tag, pos, pos + length))


def _take(tag: UInt8, input: Span[UInt8, _], at: Int, limit: Int) -> Optional[_Elem]:
    """The element at `at` when its tag is `tag`."""
    var found = _elem(input, at, limit)
    if found and found.value().tag == tag:
        return found^
    return None


struct Tlv(Copyable, Movable):
    """The first element of a byte string: its tag, its content and what follows it."""

    var tag: UInt8
    """The tag byte."""
    var content: List[UInt8]
    """The element's content."""
    var rest: List[UInt8]
    """What follows the element."""

    def __init__(out self, tag: UInt8, var content: List[UInt8], var rest: List[UInt8]):
        self.tag = tag
        self.content = content^
        self.rest = rest^


def tlv(input: List[UInt8]) -> Optional[Tlv]:
    """The first element of `input`: its tag, its content and what follows it. Only the low tag numbers and the definite
    lengths of at most four bytes are read."""
    var span = Span(input)
    var found = _elem(span, 0, len(input))
    if not found:
        return None
    var e = found.value().copy()
    var content = List[UInt8]()
    content.extend(span[e.start : e.end])
    var rest = List[UInt8]()
    rest.extend(span[e.end : len(input)])
    return Optional[Tlv](Tlv(e.tag, content^, rest^))


def _same(input: Span[UInt8, _], e: _Elem, oid: List[UInt8]) -> Bool:
    """Whether the content of `e` is `oid`."""
    if e.end - e.start != len(oid):
        return False
    for k in range(len(oid)):
        if input[e.start + k] != oid[k]:
            return False
    return True


def _value_of(input: Span[UInt8, _], ext: _Elem, oid: List[UInt8]) -> Optional[_Elem]:
    """The value of one `Extension` (`SEQUENCE { extnID, critical BOOLEAN OPTIONAL, extnValue }`) when its identifier is `oid`."""
    var id = _take(_OBJECT_IDENTIFIER, input, ext.start, ext.end)
    if not id:
        return None
    var at = id.value().end
    var flag = _take(_BOOLEAN, input, at, ext.end)
    if flag:
        at = flag.value().end
    var value = _take(_OCTET_STRING, input, at, ext.end)
    if not value:
        return None
    if _same(input, id.value(), oid):
        return value^
    return None


def _extension(input: Span[UInt8, _], oid: List[UInt8]) -> Optional[_Elem]:
    """The value (the content of `extnValue`) of the extension `oid` in the certificate `input`."""
    var certificate = _take(_SEQUENCE, input, 0, len(input))
    if not certificate:
        return None
    var tbs = _take(_SEQUENCE, input, certificate.value().start, certificate.value().end)
    if not tbs:
        return None
    var wrapped: Optional[_Elem] = None
    var at = tbs.value().start
    while True:
        var next = _elem(input, at, tbs.value().end)
        if not next:
            break
        at = next.value().end
        if next.value().tag == _EXTENSIONS:
            wrapped = next^
            break
    if not wrapped:
        return None
    var list = _take(_SEQUENCE, input, wrapped.value().start, wrapped.value().end)
    if not list:
        return None
    at = list.value().start
    while True:
        var one = _elem(input, at, list.value().end)
        if not one:
            break
        at = one.value().end
        if one.value().tag == _SEQUENCE:
            var value = _value_of(input, one.value(), oid)
            if value:
                return value^
    return None


def utf8_extension(cert: List[UInt8], oid: List[UInt8]) -> Optional[String]:
    """The extension `oid` of the certificate `cert`, when its value is a DER `UTF8String`, as Sigstore's own extensions are."""
    var input = Span(cert)
    var value = _extension(input, oid)
    if not value:
        return None
    var text = _take(_UTF8_STRING, input, value.value().start, value.value().end)
    if not text:
        return None
    var content = input[text.value().start : text.value().end]
    if not is_utf8(content):
        return None
    return Optional[String](String(unsafe_from_utf8=content))
