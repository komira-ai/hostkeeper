# =============================================================================
# facts_file.mojo -- the host's facts file: the host's own values, written for the services that read them.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/facts_file.rs (docs/design/hostgroups.md section 6.4). The coordinator sends the
# host's facts in the answer to a heartbeat (`facts-v1`); the daemon writes them as one JSON object of schema `FACTS_SCHEMA`,
# followed by a line feed:
#
#     {"schema":1,"host_id":"web-04","host_group":"web","platform":"linux-x86_64","labels":{"rack":"r12"}}
#
# **The write.** The file is written whole, owned by the daemon's user with mode 0644, so a service that runs as its own user
# reads it: `file_replace.replace` makes a temporary file beside it, syncs it, renames it over the file and syncs the directory.
# It is written only when its content changes: a file that holds the same bytes, with that owner and mode, is left as it is, so
# facts sent again (after a restart of the coordinator or of the daemon) write nothing. Writing them runs nothing.
#
# **The generation.** The sink reports the generation of the facts the file holds, as it last wrote them or found them already
# written (`FactsSink.generation`); none after the daemon starts, until the first facts come. A write that fails is logged and
# changes nothing the sink reports.
#
# Deviations from the Rust:
#   * `render` writes the JSON by hand (komira's JSON writer is not used): each string is escaped as `serde_json` escapes it
#     (`"` and `\`, the control characters below 0x20 as `\b`, `\f`, `\n`, `\r`, `\t` or `\u00xx` in lower-case hex; `/`, DEL and
#     every non-ASCII byte are written as they are). The labels are written in the order `PushedFacts.labels` holds them, which
#     is sorted by key (the Rust `BTreeMap`).
#   * `FactsFile` is not behind a `Mutex`: `FactsSink.apply` takes `mut self`, so the one `Optional[UInt64]` is a plain field.
#   * The `Platform` and `PushedFacts` types are the link seam's (`link_seam`) until H18 lands the link crate's.
# =============================================================================

from hostkeeper_steps._sys import geteuid

from hostkeeper_daemon.alerts import Log
from hostkeeper_daemon.file_replace import Rendered, replace
from hostkeeper_daemon.link_seam import FactsSink, LinkPlatform, PushedFacts

comptime FACTS_SCHEMA: Int = 1
"""The schema of the file this build writes."""

comptime TEMPORARY = "hostkeeper-facts"
"""The name the temporary file of a write starts with."""

comptime _HEX = "0123456789abcdef"


def _put(mut out: List[UInt8], text: String):
    """Appends the bytes of `text` to `out`."""
    var b = text.as_bytes()
    for i in range(len(b)):
        out.append(b[i])


def _put_json(mut out: List[UInt8], text: String):
    """Appends `text` as a JSON string, escaped as `serde_json` escapes it."""
    var hex = _HEX.as_bytes()
    var b = text.as_bytes()
    out.append(UInt8(ord('"')))
    for i in range(len(b)):
        var c = b[i]
        if c == UInt8(ord('"')):
            _put(out, '\\"')
        elif c == UInt8(ord("\\")):
            _put(out, "\\\\")
        elif c == 0x08:
            _put(out, "\\b")
        elif c == 0x0C:
            _put(out, "\\f")
        elif c == 0x0A:
            _put(out, "\\n")
        elif c == 0x0D:
            _put(out, "\\r")
        elif c == 0x09:
            _put(out, "\\t")
        elif c < 0x20:
            _put(out, "\\u00")
            out.append(hex[Int(c) // 16])
            out.append(hex[Int(c) % 16])
        else:
            out.append(c)
    out.append(UInt8(ord('"')))


def render(facts: PushedFacts, platform: LinkPlatform) -> List[UInt8]:
    """The bytes of the file that holds `facts` on a host of `platform`: its fields in the order of the module's example, each
    string escaped as JSON, the labels by key, a line feed at the end."""
    var out = List[UInt8]()
    _put(out, '{"schema":' + String(FACTS_SCHEMA) + ',"host_id":')
    _put_json(out, facts.host_id)
    _put(out, ',"host_group":')
    _put_json(out, facts.host_group)
    _put(out, ',"platform":')
    _put_json(out, platform.as_str())
    _put(out, ',"labels":{')
    for i in range(len(facts.labels)):
        if i > 0:
            _put(out, ",")
        _put_json(out, facts.labels[i].key)
        _put(out, ":")
        _put_json(out, facts.labels[i].value)
    _put(out, "}}\n")
    return out^


struct FactsFile[L: Log](FactsSink, Movable):
    """The daemon's facts file: the `FactsSink` of its heartbeat loop."""

    var path: String
    """The file (`--facts-file`)."""
    var platform: LinkPlatform
    """The platform the daemon reports in its heartbeat, written into the file."""
    var owner: UInt32
    """The user a file it finds must be owned by to be left as it is."""
    var held: Optional[UInt64]
    """The generation of the facts the file holds, as last written or found written; none until the first facts come."""
    var log: Self.L
    """Where what it wrote and what failed is said."""

    def __init__(out self, path: String, platform: LinkPlatform, var log: Self.L):
        """The facts file at `path` of a host of `platform`, written by the daemon's own user, which says what it wrote and what
        failed in `log`."""
        self.path = path.copy()
        self.platform = platform.copy()
        self.owner = geteuid()
        self.held = Optional[UInt64]()
        self.log = log^

    @staticmethod
    def owned_by(path: String, platform: LinkPlatform, owner: UInt32, var log: Self.L) -> Self:
        """`FactsFile(path, platform, log)`, with `owner` as the user a file it finds must be owned by to be left as it is."""
        var file = Self(path, platform, log^)
        file.owner = owner
        return file^

    def generation(self) -> Optional[UInt64]:
        """The generation of the facts the file holds: none after the daemon starts, until the first facts come."""
        return self.held.copy()

    def apply(mut self, facts: PushedFacts) -> Bool:
        """Writes `facts` when their bytes are not those of the file. True when the file holds them (written, or found as it
        was); false when the write failed, which changes nothing `generation` reports."""
        var bytes = render(facts, self.platform)
        var generation = facts.generation
        try:
            var written = replace(self.path, Span(bytes), self.owner, TEMPORARY)
            if written.kind == Rendered.WRITTEN:
                self.log.line("facts generation " + String(generation) + ": written to " + self.path)
            self.held = Optional[UInt64](generation)
            return True
        except error:
            self.log.line(
                "error: facts generation " + String(generation) + " is not written to " + self.path + ": " + String(error)
            )
            return False
