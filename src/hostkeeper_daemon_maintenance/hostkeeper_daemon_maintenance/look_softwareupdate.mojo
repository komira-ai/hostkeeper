# =============================================================================
# look_softwareupdate.mojo -- what `softwareupdate` lists on a Mac, and which of it is due.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_softwareupdate.rs, read for the maintenance look's `macos` collector
# (`look_macos`). `softwareupdate` has no machine-readable output, so its two listings are read by one function,
# `parse_softwareupdate_list`, pinned by the fixtures of each macOS release the farm runs: `--list` names each update in a
# `* Label: <label>` line followed by a line of its details (`Title: ..., Version: ..., Size: ..., Recommended: YES|NO,` and, for an
# update that restarts the Mac, `Action: restart,` or `Action: shut down,`), and `--list-full-installers` names each full installer
# in one line (`* Title: ..., Version: ..., Size: ..., Build: ..., Deferred: YES|NO`). A `Size` is kept in bytes when it is a whole
# number of KiB, and is unknown otherwise. A line the parser does not know is counted and never guessed at.
#
# What is due (`macos_due`): an update whose title starts with `macOS ` and whose major version (the number before the first `.`) is
# the running one's is a minor update, always due; one of a higher major version is a major upgrade, as is a full installer of a
# higher major version. Of the major upgrades only the newest is due, always: whether it counts is the coordinator's to say, by the
# group setting `macos_major`. Nothing else is due (the Command Line Tools, Safari), nor a macOS of a lower major version, nor one
# whose version has no major number.
#
# Deviations from the Rust:
#   * `Ordering` is the Int of `compare_versions` (-1, 0, 1); `Vec` is `List`; the due items are the generated `DueItem`.
#   * Lines are those of `hostkeeper_install._text.lines` (a line feed ends one, a trailing carriage return is dropped), each trimmed
#     with `trim` (Unicode White_Space, as `str::trim`).
#
# Not ported: nothing of the file.
# =============================================================================

from hostkeeper_install._text import lines, trim
from hostkeeper_proto.agent_maintenance import DueItem, MaintenanceKind

from hostkeeper_daemon_maintenance.collect import clip
from hostkeeper_daemon_maintenance.collect_proto import new_due
from hostkeeper_daemon_maintenance.report_bounds import MAX_DUE_LABEL, MAX_DUE_VERSION
from hostkeeper_daemon_maintenance.texts import parse_u64, sat_add_u32, split_once, strip_prefix, strip_suffix
from hostkeeper_daemon_maintenance.versions import compare_versions

comptime LABEL_LINE = "* Label:"
"""What starts the line that names an update of `--list`."""
comptime INSTALLER_LINE = "* Title:"
"""What starts the line that names a full installer of `--list-full-installers`."""
comptime DETAILS_LINE = "Title:"
"""What starts the line of an update's details in `--list`."""
comptime MACOS_TITLE = "macOS "
"""What the title of a macOS update or installer starts with."""


def _headings() -> List[String]:
    """The headings `softwareupdate` writes around its listings, which carry nothing."""
    return [
        String("Software Update Tool"),
        String("Finding available software"),
        String("Software Update found the following new or updated software:"),
        String("Software Update found the following full installers:"),
        String("No new software available."),
    ]


def _fields() -> List[String]:
    """The fields a details line or a full installer's line may hold."""
    return [
        String("Title"),
        String("Version"),
        String("Size"),
        String("Recommended"),
        String("Action"),
        String("Build"),
        String("Deferred"),
    ]


def _is_restart(action: String) -> Bool:
    """The `Action` values that restart the Mac."""
    return action == "restart" or action == "shut down"


def _in(items: List[String], text: String) -> Bool:
    for i in range(len(items)):
        if items[i] == text:
            return True
    return False


struct ListedUpdate(Copyable, Equatable, Movable, Writable):
    """One update `softwareupdate --list` names."""

    var label: String
    """Its label, which names it to `softwareupdate --install`."""
    var title: String
    """Its title (`macOS Tahoe 26.2`)."""
    var version: String
    """Its version (`26.2`)."""
    var restart: Bool
    """Whether it restarts the Mac (`Action: restart` or `Action: shut down`)."""
    var size: Optional[UInt64]
    """Its download in bytes, from its `Size` in KiB; none when the line gives no size in KiB."""

    def __init__(out self, label: String, title: String, version: String, restart: Bool, size: Optional[UInt64]):
        self.label = label.copy()
        self.title = title.copy()
        self.version = version.copy()
        self.restart = restart
        self.size = size

    def __eq__(self, other: Self) -> Bool:
        return (
            self.label == other.label
            and self.title == other.title
            and self.version == other.version
            and self.restart == other.restart
            and self.size == other.size
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("ListedUpdate(", self.label, ", ", self.title, ", ", self.version, ", ", self.restart, ")")


struct FullInstaller(Copyable, Equatable, Movable, Writable):
    """One full installer `softwareupdate --list-full-installers` names."""

    var title: String
    """Its title (`macOS Tahoe`)."""
    var version: String
    """Its version (`26.2`), which names it to `softwareupdate --fetch-full-installer`."""
    var build: String
    """Its build (`25C56`)."""
    var size: Optional[UInt64]
    """Its download in bytes, from its `Size` in KiB; none when the line gives no size in KiB."""

    def __init__(out self, title: String, version: String, build: String, size: Optional[UInt64]):
        self.title = title.copy()
        self.version = version.copy()
        self.build = build.copy()
        self.size = size

    def __eq__(self, other: Self) -> Bool:
        return (
            self.title == other.title
            and self.version == other.version
            and self.build == other.build
            and self.size == other.size
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("FullInstaller(", self.title, ", ", self.version, ", ", self.build, ")")


struct SoftwareUpdateListing(Copyable, Equatable, Movable, Writable):
    """What `parse_softwareupdate_list` read."""

    var updates: List[ListedUpdate]
    """The updates `--list` names, in its order."""
    var installers: List[FullInstaller]
    """The full installers `--list-full-installers` names, in its order."""
    var unparsed: UInt32
    """How many lines it did not know."""

    def __init__(out self, var updates: List[ListedUpdate], var installers: List[FullInstaller], unparsed: UInt32):
        self.updates = updates^
        self.installers = installers^
        self.unparsed = unparsed

    def __eq__(self, other: Self) -> Bool:
        return (
            self.updates == other.updates
            and self.installers == other.installers
            and self.unparsed == other.unparsed
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "SoftwareUpdateListing(", len(self.updates), " updates, ", len(self.installers), " installers, ", self.unparsed, " unparsed)"
        )

    def _count_unparsed(mut self):
        self.unparsed = sat_add_u32(self.unparsed, 1)

    def _count_pending(mut self, label: Optional[String]):
        """Counts a `* Label:` line no details line followed."""
        if label:
            self._count_unparsed()

    def _update(mut self, label: String, line: String):
        """The update `label` of the details `line`: kept when it names a title and a version; the line counted when it holds
        anything else or lacks either."""
        var found = _read_fields(line)
        if found.title and found.version and label.byte_length() > 0:
            var size = Optional[UInt64]()
            if found.size:
                size = kib_bytes(found.size.value())
            var restart = False
            if found.action:
                restart = _is_restart(found.action.value())
            self.updates.append(ListedUpdate(label, found.title.value(), found.version.value(), restart, size))
            if found.strange:
                self._count_unparsed()
        else:
            self._count_unparsed()

    def _installer(mut self, line: String):
        """The full installer of `line` (its `* ` taken off): kept when it names a title, a version and a build; the line counted
        when it holds anything else or lacks one of them."""
        var found = _read_fields(line)
        if found.title and found.version and found.build:
            var size = Optional[UInt64]()
            if found.size:
                size = kib_bytes(found.size.value())
            self.installers.append(FullInstaller(found.title.value(), found.version.value(), found.build.value(), size))
            if found.strange or found.action:
                self._count_unparsed()
        else:
            self._count_unparsed()


struct _Fields(Movable):
    """The fields of one line: the value of each known field, and whether the line held anything else (a piece that is no
    `<field>: <value>`, a field it does not know, a field twice, or a known field with a value it does not know)."""

    var title: Optional[String]
    var version: Optional[String]
    var action: Optional[String]
    var build: Optional[String]
    var size: Optional[String]
    var strange: Bool

    def __init__(out self):
        self.title = None
        self.version = None
        self.action = None
        self.build = None
        self.size = None
        self.strange = False


def _trim_commas_end(text: String) -> String:
    """`text` without its white space at the end, then without the commas at the end."""
    var body = trim(text)
    var end = body.byte_length()
    var bytes = body.as_bytes()
    while end > 0 and bytes[end - 1] == UInt8(ord(",")):
        end -= 1
    return String(body[byte=:end])


def _read_fields(line: String) -> _Fields:
    """The fields of `line`: its pieces between `, `, the last ending with `,` or not; each piece a field of `_fields()`, `: `, and a
    value that is not empty."""
    var out = _Fields()
    var seen = List[String]()
    var known = _fields()
    var body = _trim_commas_end(line)
    for piece_slice in body.split(", "):
        var piece = String(piece_slice)
        var parts = split_once(piece, ": ")
        if not parts:
            out.strange = True
            continue
        var name = parts.value()[0].copy()
        var value = trim(parts.value()[1])
        if not _in(known, name) or _in(seen, name) or value.byte_length() == 0:
            out.strange = True
            continue
        seen.append(name)
        if name == "Title":
            out.title = Optional[String](value^)
        elif name == "Version":
            out.version = Optional[String](value^)
        elif name == "Build":
            out.build = Optional[String](value^)
        elif name == "Action":
            if not _is_restart(value):
                out.strange = True
            out.action = Optional[String](value^)
        elif name == "Recommended" or name == "Deferred":
            if value != "YES" and value != "NO":
                out.strange = True
        else:
            out.size = Optional[String](value^)
    return out^


def parse_softwareupdate_list(text: String) -> SoftwareUpdateListing:
    """Reads what `softwareupdate --list` or `softwareupdate --list-full-installers` wrote to its standard output."""
    var listing = SoftwareUpdateListing(List[ListedUpdate](), List[FullInstaller](), 0)
    var label = Optional[String]()
    var headings = _headings()
    var all = lines(text)
    for i in range(len(all)):
        var line = trim(all[i])
        var rest = strip_prefix(line, LABEL_LINE)
        if rest:
            if label:
                listing._count_unparsed()
            label = Optional[String](trim(rest.value()))
            continue
        var installer = strip_prefix(line, INSTALLER_LINE)
        if installer:
            listing._count_pending(label)
            label = None
            listing._installer(String(DETAILS_LINE) + installer.value())
        elif line.startswith(DETAILS_LINE):
            if label:
                var name = label.value().copy()
                label = None
                listing._update(name, line)
            else:
                listing._count_unparsed()
        else:
            listing._count_pending(label)
            label = None
            if not (line.byte_length() == 0 or _in(headings, line)):
                listing._count_unparsed()
    listing._count_pending(label)
    return listing^


def kib_bytes(size: String) -> Optional[UInt64]:
    """The bytes of a `Size` of whole KiB (`4718592KiB`): its digits times 1024; none for any other text, or more bytes than a u64
    holds."""
    var digits = strip_suffix(size, "KiB")
    if not digits:
        return None
    var text = digits.value().copy()
    if text.byte_length() == 0:
        return None
    for b in text.as_bytes():
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            return None
    var value = parse_u64(text)
    if not value:
        return None
    if value.value() > UInt64.max // 1024:
        return None
    return Optional[UInt64](value.value() * 1024)


def major_of(version: String) -> Optional[UInt64]:
    """The major version of a macOS version: the number before its first `.` (`26` of `26.2`, and of `26`); none when that is not
    a number."""
    var cut = version.find(".").or_else(-1)
    var head = version
    if cut >= 0:
        head = String(version[byte=:cut])
    return parse_u64(trim(head))


def _item(from_: String, to: String, needs_reboot: Bool, label: String) -> DueItem:
    """A due `macos` item from `from_` to `to`, named `label`, each text cut to its bound."""
    return new_due(
        MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_MACOS),
        clip(from_, MAX_DUE_VERSION),
        clip(to, MAX_DUE_VERSION),
        needs_reboot,
        clip(label, MAX_DUE_LABEL),
        False,
    )


def _consider(mut newest: Optional[DueItem], var item: DueItem):
    """Keeps `item` when it is newer than the one held."""
    if not newest or compare_versions(item.to, newest.value().to) > 0:
        newest = Optional[DueItem](item^)


def macos_due(running: String, listing: SoftwareUpdateListing) -> List[DueItem]:
    """What of `listing` is due on a Mac running macOS `running`: the minor updates in the listing's order, then the newest major
    upgrade (of equal versions, a listed update before a full installer, and the first of each)."""
    var due = List[DueItem]()
    var running_major = major_of(running)
    if not running_major:
        return due^
    var newest = Optional[DueItem]()
    for i in range(len(listing.updates)):
        ref update = listing.updates[i]
        if not update.title.startswith(MACOS_TITLE):
            continue
        var to = major_of(update.version)
        if not to:
            continue
        if to.value() == running_major.value():
            due.append(_item(running, update.version, update.restart, update.label))
        elif to.value() > running_major.value():
            _consider(newest, _item(running, update.version, True, update.label))
    for i in range(len(listing.installers)):
        ref installer = listing.installers[i]
        var to = major_of(installer.version)
        if installer.title.startswith(MACOS_TITLE) and to and to.value() > running_major.value():
            _consider(newest, _item(running, installer.version, True, installer.title))
    if newest:
        due.append(newest.take())
    return due^
