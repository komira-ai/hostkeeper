# =============================================================================
# metrics_text.mojo -- what the job server's Prometheus text says of each host.
# =============================================================================
#
# The reading half of crates/hostkeeper-coordinator/src/placements.rs: `Reading` and `parse`, which take three families of the
# text the job server serves on `GET /metrics`, by host, and nothing else:
#
# - `js_placement_refusals_total{host,reason}`: each refusal of the host to a queued job, by the predicate that refused;
# - `js_host_cpu_booked_millicores{host}` and `js_host_memory_booked_bytes{host}`: what is booked on the host now (above 0, the
#   host holds a job);
# - `js_host_providers_down{host,provider}`: the mount providers the host's agent reports down.
#
# A line that is not a sample of those families, or that lacks one of their labels, is passed over. The run of reads in which a
# host refuses jobs is placements.mojo's.
#
# Differences from the Rust: a text is read by bytes (a label value's bytes are kept as they are); white space is ASCII; a
# value is read by a reader of the forms Rust's `f64` parse takes (sign, digits with a point, an exponent, `inf`, `infinity`,
# `nan`) that answers only what the readings need: whether it is above 0 and what whole count it is (a value that is no finite
# count, negative, `NaN` or infinite, is 0).
# =============================================================================

from hostkeeper_decide.ordered import SMap, SSet, pair_key

comptime REFUSALS: StaticString = "js_placement_refusals_total"
"""The counter of the placement's refusals, by host and reason."""
comptime CPU_BOOKED: StaticString = "js_host_cpu_booked_millicores"
"""The gauge of the CPU booked on each host."""
comptime MEMORY_BOOKED: StaticString = "js_host_memory_booked_bytes"
"""The gauge of the memory booked on each host."""
comptime DOWN: StaticString = "js_host_providers_down"
"""The gauge of the mount providers each host's agent reports down, by host and provider."""
comptime PROVIDER_DOWN: StaticString = "provider-down"
"""The refusal of a job naming a mount provider its host reports down."""


struct Reading(Copyable, Movable):
    """What one read of the job server's metrics says of the hosts."""

    var refusals: SMap[UInt64]
    """The refusals counted so far, by host and reason (`pair_key`)."""
    var booked: SSet
    """The hosts something is booked on."""
    var listed: SSet
    """Every host any of the three families names."""
    var down: SMap[SSet]
    """The mount providers down, by host."""

    def __init__(out self):
        self.refusals = SMap[UInt64]()
        self.booked = SSet()
        self.listed = SSet()
        self.down = SMap[SSet]()


@fieldwise_init
struct _Label(Copyable, Movable):
    var name: String
    var value: String


struct _Sample(Copyable, Movable):
    """One sample line: its family's name, its labels and its value."""

    var name: String
    var labels: List[_Label]
    var above_zero: Bool
    """Whether the value is above 0."""
    var count: UInt64
    """The value as a count: 0 for a value that is no finite count."""

    def __init__(out self, var name: String, var labels: List[_Label], above_zero: Bool, count: UInt64):
        self.name = name^
        self.labels = labels^
        self.above_zero = above_zero
        self.count = count

    def label(self, key: String) -> Optional[String]:
        """The value of the first label `key`, if the line has it."""
        for i in range(len(self.labels)):
            if self.labels[i].name == key:
                return Optional[String](self.labels[i].value.copy())
        return Optional[String]()


def _is_space(b: UInt8) -> Bool:
    var c = Int(b)
    return c == 32 or (c >= 9 and c <= 13)


def _text_of(bytes: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(bytes))


def _slice(bytes: List[UInt8], start: Int, end: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(start, end):
        out.append(bytes[i])
    return out^


def _skip_space(bytes: List[UInt8], at: Int) -> Int:
    var i = at
    while i < len(bytes) and _is_space(bytes[i]):
        i += 1
    return i


def _trim_end(bytes: List[UInt8], start: Int, end: Int) -> Int:
    var i = end
    while i > start and _is_space(bytes[i - 1]):
        i -= 1
    return i


struct _Number(Copyable, Movable):
    """What the readings need of a sample's value."""

    var above_zero: Bool
    var count: UInt64

    def __init__(out self, above_zero: Bool, count: UInt64):
        self.above_zero = above_zero
        self.count = count


def _lower(text: String) -> String:
    return text.lower()


def _number(token: String) -> Optional[_Number]:
    """The value `token` is as Rust's `f64::from_str` reads it, as what the readings need of it; none when it is no number."""
    var bytes = List[UInt8]()
    for b in token.as_bytes():
        bytes.append(b)
    var n = len(bytes)
    var at = 0
    var negative = False
    if at < n and (bytes[at] == 43 or bytes[at] == 45):
        negative = bytes[at] == 45
        at += 1
    var rest = _lower(_text_of(_slice(bytes, at, n)))
    if rest == "nan":
        return Optional[_Number](_Number(False, 0))
    if rest == "inf" or rest == "infinity":
        return Optional[_Number](_Number(not negative, 0))
    var value = Float64(0)
    var digits = 0
    var i = at
    while i < n and bytes[i] >= 48 and bytes[i] <= 57:
        value = value * 10 + Float64(Int(bytes[i]) - 48)
        digits += 1
        i += 1
    if i < n and bytes[i] == 46:
        i += 1
        var scale = Float64(0.1)
        while i < n and bytes[i] >= 48 and bytes[i] <= 57:
            value += Float64(Int(bytes[i]) - 48) * scale
            scale = scale / 10
            digits += 1
            i += 1
    if digits == 0:
        return Optional[_Number]()
    if i < n and (bytes[i] == 101 or bytes[i] == 69):
        i += 1
        var exp_negative = False
        if i < n and (bytes[i] == 43 or bytes[i] == 45):
            exp_negative = bytes[i] == 45
            i += 1
        var exp_digits = 0
        var exponent = 0
        while i < n and bytes[i] >= 48 and bytes[i] <= 57:
            if exponent < 10000:
                exponent = exponent * 10 + (Int(bytes[i]) - 48)
            exp_digits += 1
            i += 1
        if exp_digits == 0:
            return Optional[_Number]()
        for _ in range(exponent):
            if exp_negative:
                value = value / 10
            else:
                value = value * 10
    if i != n:
        return Optional[_Number]()
    if negative:
        return Optional[_Number](_Number(False, 0))
    var count = UInt64(0)
    if value >= 18446744073709551615.0:
        count = UInt64(0xFFFF_FFFF_FFFF_FFFF)
    else:
        count = UInt64(value)
    return Optional[_Number](_Number(value > 0.0, count))


struct _Labelled(Copyable, Movable):
    """The labels read, and where what follows the closing brace begins."""

    var labels: List[_Label]
    var next: Int

    def __init__(out self, var labels: List[_Label], next: Int):
        self.labels = labels^
        self.next = next


def _labels(bytes: List[UInt8], start: Int) -> Optional[_Labelled]:
    """The labels of the text that follows a sample's `{` (at `start`), and where what follows the `}` begins: none when they
    are not `name="value"` pairs separated by commas (a value's `\\`, `\\"` and `\\n` read as the text format escapes them)."""
    var labels = List[_Label]()
    var at = start
    var n = len(bytes)
    while True:
        at = _skip_space(bytes, at)
        if at < n and bytes[at] == 125:
            return Optional[_Labelled](_Labelled(labels^, at + 1))
        var eq = -1
        for i in range(at, n):
            if bytes[i] == 61:
                eq = i
                break
        if eq < 0:
            return Optional[_Labelled]()
        var name_end = _trim_end(bytes, at, eq)
        var name_start = _skip_space(bytes, at)
        var name = String()
        if name_start < name_end:
            name = _text_of(_slice(bytes, name_start, name_end))
        var v = _skip_space(bytes, eq + 1)
        if v >= n or bytes[v] != 34:
            return Optional[_Labelled]()
        v += 1
        var value = List[UInt8]()
        var closed = False
        while v < n:
            var c = bytes[v]
            if c == 34:
                closed = True
                break
            if c == 92:
                v += 1
                if v >= n:
                    return Optional[_Labelled]()
                if bytes[v] == 110:
                    value.append(10)
                else:
                    value.append(bytes[v])
            else:
                value.append(c)
            v += 1
        if not closed:
            return Optional[_Labelled]()
        labels.append(_Label(name^, _text_of(value)))
        at = _skip_space(bytes, v + 1)
        if at < n and bytes[at] == 44:
            at += 1


def _sample(line: List[UInt8]) -> Optional[_Sample]:
    """The sample of `line`: none for a comment, a blank line or a line that is no sample."""
    var n = len(line)
    var start = _skip_space(line, 0)
    var end = _trim_end(line, start, n)
    if start >= end or line[start] == 35:
        return Optional[_Sample]()
    var bytes = _slice(line, start, end)
    n = len(bytes)
    var stop = -1
    for i in range(n):
        if bytes[i] == 123 or _is_space(bytes[i]):
            stop = i
            break
    if stop < 0:
        return Optional[_Sample]()
    var name = _text_of(_slice(bytes, 0, stop))
    var labels = List[_Label]()
    var rest = stop
    if bytes[stop] == 123:
        var read = _labels(bytes, stop + 1)
        if not read:
            return Optional[_Sample]()
        labels = read.value().labels.copy()
        rest = read.value().next
    var token_start = _skip_space(bytes, rest)
    var token_end = token_start
    while token_end < n and not _is_space(bytes[token_end]):
        token_end += 1
    if token_start >= token_end:
        return Optional[_Sample]()
    var number = _number(_text_of(_slice(bytes, token_start, token_end)))
    if not number:
        return Optional[_Sample]()
    return Optional[_Sample](_Sample(name^, labels^, number.value().above_zero, number.value().count))


def parse(text: String) -> Reading:
    """What the Prometheus text `text` says of the hosts. A line that is not a sample of the three families, or that lacks one
    of its labels, is passed over."""
    var reading = Reading()
    var all = List[UInt8]()
    for b in text.as_bytes():
        all.append(b)
    var line_start = 0
    var n = len(all)
    var lines = List[List[UInt8]]()
    for i in range(n):
        if all[i] == 10:
            lines.append(_slice(all, line_start, i))
            line_start = i + 1
    if line_start < n:
        lines.append(_slice(all, line_start, n))
    for k in range(len(lines)):
        var sample = _sample(lines[k])
        if not sample:
            continue
        var one = sample.value().copy()
        var found = one.label(String("host"))
        if not found:
            continue
        var host = found.value().copy()
        if one.name == String(REFUSALS):
            var reason = one.label(String("reason"))
            if not reason:
                continue
            reading.refusals.put(pair_key(host, reason.value()), one.count)
        elif one.name == String(CPU_BOOKED) or one.name == String(MEMORY_BOOKED):
            if one.above_zero:
                _ = reading.booked.add(host)
        elif one.name == String(DOWN):
            var provider = one.label(String("provider"))
            if not provider:
                continue
            if one.above_zero:
                var providers = reading.down.get(host).or_else(SSet())
                _ = providers.add(provider.value())
                reading.down.put(host, providers^)
        else:
            continue
        _ = reading.listed.add(host)
    return reading^
