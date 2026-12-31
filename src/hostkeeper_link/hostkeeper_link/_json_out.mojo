# =============================================================================
# _json_out.mojo -- compact JSON text as `serde_json::Value::to_string` writes it.
# =============================================================================
#
# Not a port of one Rust file. The Rust link measures a heartbeat on its JSON as
# a `serde_json::Value`, whose text is compact and whose objects keep their keys
# in byte order. `JsonObject` collects members in any order and writes them in
# byte order; strings are escaped as serde_json escapes them (komira's `json`
# writes the same escapes), so the length of the text is the length Rust counts.
#
# Private to the package.
# =============================================================================

from json import write_json_string


def quoted(text: String) -> String:
    """`text` as a JSON string, quotes included."""
    var out = List[UInt8]()
    write_json_string(out, text)
    return String(unsafe_from_utf8=Span(out))


def quoted_or_null(text: Optional[String]) -> String:
    """`text` as a JSON string, or `null` for none."""
    if text:
        return quoted(text.value())
    return String("null")


def number_or_null(value: Optional[UInt64]) -> String:
    """`value` as a JSON number, or `null` for none."""
    if value:
        return String(value.value())
    return String("null")


def array_of(items: List[String]) -> String:
    """A JSON array of members that are already JSON text."""
    var out = String("[")
    for i in range(len(items)):
        if i > 0:
            out += ","
        out += items[i]
    out += "]"
    return out^


def strings_array(items: List[String]) -> String:
    """A JSON array of the strings `items`."""
    var parts = List[String]()
    for i in range(len(items)):
        parts.append(quoted(items[i]))
    return array_of(parts)


struct JsonObject(Movable):
    """A JSON object under construction: members are put in any order and written in the byte order of their keys."""

    var _keys: List[String]
    var _values: List[String]

    def __init__(out self):
        self._keys = List[String]()
        self._values = List[String]()

    def put(mut self, key: String, json: String):
        """Adds the member `key` whose value is the JSON text `json`."""
        self._keys.append(key.copy())
        self._values.append(json.copy())

    def put_string(mut self, key: String, value: String):
        """Adds the member `key` with the string `value`."""
        self.put(key, quoted(value))

    def put_u64(mut self, key: String, value: UInt64):
        """Adds the member `key` with the number `value`."""
        self.put(key, String(value))

    def put_bool(mut self, key: String, value: Bool):
        """Adds the member `key` with `true` or `false`."""
        if value:
            self.put(key, String("true"))
        else:
            self.put(key, String("false"))

    def put_opt_string(mut self, key: String, value: Optional[String]):
        """Adds the member `key` with the string `value`, or `null`."""
        self.put(key, quoted_or_null(value))

    def put_opt_u64(mut self, key: String, value: Optional[UInt64]):
        """Adds the member `key` with the number `value`, or `null`."""
        self.put(key, number_or_null(value))

    def text(self) -> String:
        """The object as compact JSON, its members in the byte order of their keys."""
        var order = List[Int]()
        for i in range(len(self._keys)):
            var at = len(order)
            while at > 0 and self._keys[i] < self._keys[order[at - 1]]:
                at -= 1
            order.insert(at, i)
        var out = String("{")
        for n in range(len(order)):
            if n > 0:
                out += ","
            out += quoted(self._keys[order[n]])
            out += ":"
            out += self._values[order[n]]
        out += "}"
        return out^
