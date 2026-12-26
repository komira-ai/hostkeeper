# =============================================================================
# body.mojo -- the request body, and the files and stdin it is read from.
# =============================================================================
#
# The port of crates/hostkeeper-hk/src/body.rs: the request file's object with
# every field a flag or a secret gives added to it. The request file is not
# parsed as JSON, and not written again: the gateway reads it. It is scanned
# for its top-level keys, to refuse a field a flag sets again, and its text
# goes into the body as it is, with the flags' fields after it.
# =============================================================================

from std.os.path import isdir

from encoding import base64_encode

from hostkeeper_hk.args import Given
from hostkeeper_hk.command import FieldKind, Input, Label
from hostkeeper_hk.encode import json_string
from hostkeeper_hk.table import json_name
from hostkeeper_hk.text import is_space, join, slice_text, text_of, trim, without_newline
from hostkeeper_hk.world import Stop, World


def read_path(path: String) -> Optional[List[UInt8]]:
    """The file at `path`, when it can be read and is not a directory."""
    if isdir(path):
        return None
    try:
        with open(path, "r") as f:
            return f.read_bytes()
    except:
        return None


def _text(bytes: List[UInt8], what: String) raises Stop -> String:
    """A text from `bytes` without one trailing newline, or a usage error
    that `what` holds a NUL."""
    for b in bytes:
        if b == 0:
            raise Stop.usage(what + " holds a NUL byte")
    return without_newline(text_of(Span(bytes)))


def read_file(path: String, what: String) raises Stop -> String:
    """The text of the file `path` without one trailing newline; `what` names
    it in an error, and what it holds is never in one."""
    var bytes = read_path(path)
    if not bytes:
        raise Stop.usage("cannot read " + what + " from " + path)
    return _text(bytes.value(), what)


def read_stdin(w: World, what: String) raises Stop -> String:
    """The text of stdin without one trailing newline; `what` names it in an
    error."""
    return _text(w.read_stdin(), what)


struct Scanned(Copyable, Movable):
    """What a scan of a request file found."""

    var keys: List[String]
    """The top-level keys, as written."""
    var values: List[String]
    """The text of each key's value, trimmed; empty for a key with none."""
    var inner: String
    """What is between the braces, trimmed."""
    var key_escaped: Bool
    """Whether a key holds an escape."""

    def __init__(out self):
        self.keys = List[String]()
        self.values = List[String]()
        self.inner = String()
        self.key_escaped = False


def scan_object(text: String) -> Optional[Scanned]:
    """Whether `text` is one JSON object and what its top level holds. It is
    a scanner of strings and brackets: it tells the keys of the object, not
    whether the rest is JSON."""
    var found = Scanned()
    var b = text.as_bytes()
    var at = 0
    while at < len(b) and is_space(b[at]):
        at += 1
    if at >= len(b) or b[at] != UInt8(ord("{")):
        return None
    var open = at
    var depth = 1
    at += 1
    var in_string = False
    var escaped = False
    var in_key = False
    # Whether a key may open here, and whether one just closed.
    var expect = True
    var keyed = False
    var key = List[UInt8]()
    var value_start = -1
    var close = -1
    while at < len(b):
        var c = b[at]
        if in_string:
            if escaped:
                escaped = False
            elif c == UInt8(ord("\\")):
                escaped = True
                if in_key:
                    found.key_escaped = True
            elif c == UInt8(ord('"')):
                in_string = False
                if in_key:
                    in_key = False
                    found.keys.append(text_of(Span(key)))
                    found.values.append(String())
                    keyed = True
            elif in_key:
                key.append(c)
        elif c == UInt8(ord('"')):
            in_string = True
            if depth == 1 and expect:
                in_key = True
                key.clear()
        elif c == UInt8(ord("{")) or c == UInt8(ord("[")):
            depth += 1
        elif c == UInt8(ord("}")) or c == UInt8(ord("]")):
            depth -= 1
            if depth == 0:
                close = at
                break
        elif c == UInt8(ord(":")) and depth == 1:
            # A value with no key before it: not an object.
            if not keyed:
                return None
            keyed = False
            expect = False
            value_start = at + 1
        elif c == UInt8(ord(",")) and depth == 1 and value_start >= 0:
            found.values[len(found.keys) - 1] = trim(
                slice_text(text, value_start, at)
            )
            value_start = -1
            expect = True
        at += 1
    if close < 0:
        return None
    if value_start >= 0:
        found.values[len(found.keys) - 1] = trim(
            slice_text(text, value_start, close)
        )
    if trim(slice_text(text, close + 1, len(b))).byte_length() > 0:
        return None
    found.inner = trim(slice_text(text, open + 1, close))
    return found^


@fieldwise_init
struct Body(Copyable, Movable):
    """The body of a call, and the text of the hold's value if the request
    names one."""

    var bytes: String
    var hold_text: String


def build(
    w: World, given: Given, request: Optional[String], hold: Int
) raises Stop -> Body:
    """The body of a call: the request file's object (`request`: a path, or
    `-` for stdin) with every field `given` sets added to it, in the table's
    order. `hold` is the index of the field that holds the call, or -1."""
    var scanned = Scanned()
    if request:
        var path = request.value()
        var text: String
        if path == "-":
            text = read_stdin(w, "the request")
        else:
            text = read_file(path, "the request")
        var got = scan_object(text)
        if not got:
            raise Stop.usage("the request file is not a JSON object")
        scanned = got.take()
        if scanned.key_escaped:
            raise Stop.usage(
                "the request file has a key with an escape in it; spell each key plainly"
            )
    var hold_text = String()
    var seen = List[Bool](length=len(given.fields), fill=False)
    for k in range(len(scanned.keys)):
        ref key = scanned.keys[k]
        for at in range(len(given.fields)):
            ref field = given.fields[at]
            if key != field.name and key != json_name(field.name):
                continue
            if seen[at]:
                raise Stop.usage(
                    "the request file names `"
                    + field.name
                    + "` twice, by its proto name and its JSON name"
                )
            seen[at] = True
            if given.slots[at].set:
                var file = "-file" if field.input == Input.SECRET_FILE else ""
                raise Stop.usage(
                    "--"
                    + field.flag
                    + file
                    + " and the request file both set `"
                    + field.name
                    + "`"
                )
            if hold == at:
                hold_text = scanned.values[k]
    var parts = List[String]()
    for at in range(len(given.fields)):
        ref field = given.fields[at]
        ref slot = given.slots[at]
        if not slot.set:
            continue
        var vals = slot.vals
        if field.input == Input.SECRET_FILE:
            var source = slot.source
            var what = "`" + field.name + "`"
            if field.kind == FieldKind.BYTES:
                var bytes: List[UInt8]
                if source == "-":
                    bytes = w.read_stdin()
                else:
                    var read = read_path(source)
                    if not read:
                        raise Stop.usage("cannot read " + what + " from " + source)
                    bytes = read.take()
                if len(bytes) > 0 and bytes[len(bytes) - 1] == UInt8(ord("\n")):
                    _ = bytes.pop()
                vals = '"' + base64_encode(Span(bytes)) + '"'
            elif source == "-":
                vals = json_string(read_stdin(w, what))
            else:
                vals = json_string(read_file(source, what))
        var value: String
        if field.label == Label.REPEATED:
            value = "[" + vals + "]"
        elif field.label == Label.MAP:
            value = "{" + vals + "}"
        else:
            value = vals
        parts.append('"' + json_name(field.name) + '":' + value)
        if hold == at:
            hold_text = vals
    var joined = join(parts, ",")
    var bytes: String
    if scanned.inner.byte_length() == 0 or joined.byte_length() == 0:
        bytes = "{" + scanned.inner + joined + "}"
    else:
        bytes = "{" + scanned.inner + "," + joined + "}"
    return Body(bytes^, hold_text^)
