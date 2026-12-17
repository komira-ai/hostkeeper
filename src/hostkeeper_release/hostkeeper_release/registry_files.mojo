# =============================================================================
# registry_files.mojo -- the files a host holds for a set of repositories.
# =============================================================================
#
# The port of `render` and `digest` of crates/hostkeeper-release/src/registry.rs:
# per entry its keyring as `<name>.gpg`, and per suite `<name>-<suite>.sources`
# naming `<dir>/<name>.gpg` as its `Signed-By`, and the digest the coordinator and
# the host agree on. The hash is komira's `crypto`.
# =============================================================================

from crypto import hex_lower_array_32, sha256
from hostkeeper_proto.release import Repository

from hostkeeper_release.registry import (
    MIRROR_DIR,
    REPOSITORIES_DIR,
    SOURCES_SUFFIX,
    channel,
    is_private,
    keyring_file,
    mirror_uri,
)


@fieldwise_init
struct HostFile(Copyable, Equatable, Movable):
    """A file of a host's repositories directory."""

    var name: String
    """The file's name."""
    var bytes: List[UInt8]
    """Its bytes."""

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.bytes == other.bytes

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _bytes_of(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    var raw = text.as_bytes()
    for i in range(len(raw)):
        out.append(raw[i])
    return out^


def _joined(items: List[String], separator: String) -> String:
    """`items` joined by `separator`."""
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += separator
        out += items[i]
    return out^


def _before(a: String, b: String) -> Bool:
    """Whether the bytes of `a` sort before those of `b`."""
    var x = a.as_bytes()
    var y = b.as_bytes()
    var common = len(x) if len(x) < len(y) else len(y)
    for i in range(common):
        if x[i] != y[i]:
            return x[i] < y[i]
    return len(x) < len(y)


def render(entries: List[Repository], dir: String, mirror: String) -> List[HostFile]:
    """The files a host holds for `entries`, sorted by name: per entry its keyring as `<name>.gpg`, and per suite
    `<name>-<suite>.sources` naming `dir/<name>.gpg` as its `Signed-By`; its `URIs` is the entry's `uri`, or for a
    private entry its local mirror under `mirror`. `entries` are taken as valid."""
    var files = List[HostFile]()
    for i in range(len(entries)):
        ref entry = entries[i]
        files.append(HostFile(keyring_file(entry.name), entry.keyring.copy()))
        var uri = mirror_uri(mirror, entry.name) if is_private(entry) else entry.uri.copy()
        for j in range(len(entry.suites)):
            var text = (
                "Types: deb\nURIs: "
                + uri
                + "\nSuites: "
                + entry.suites[j]
                + "\nComponents: "
                + _joined(entry.components, " ")
                + "\nSigned-By: "
                + dir
                + "/"
                + keyring_file(entry.name)
                + "\n"
            )
            files.append(HostFile(channel(entry.name, entry.suites[j]) + SOURCES_SUFFIX, _bytes_of(text)))
    for i in range(1, len(files)):
        var at = i
        while at > 0 and _before(files[at].name, files[at - 1].name):
            var held = files[at].copy()
            files[at] = files[at - 1].copy()
            files[at - 1] = held^
            at -= 1
    return files^


def repositories_digest(entries: List[Repository]) -> String:
    """The digest of `entries` as a host holds them: the SHA-256, in lower-case hex, over the files of `render` at
    `REPOSITORIES_DIR` and `MIRROR_DIR` in the order of their names, each as its name, a zero byte, its length as
    eight big-endian bytes and its bytes."""
    var hashed = List[UInt8]()
    var files = render(entries, REPOSITORIES_DIR, MIRROR_DIR)
    for i in range(len(files)):
        hashed.extend(Span(files[i].name.as_bytes()))
        hashed.append(0)
        var size = len(files[i].bytes)
        for shift in range(7, -1, -1):
            hashed.append(UInt8((size >> (shift * 8)) & 0xFF))
        hashed.extend(Span(files[i].bytes))
    return hex_lower_array_32(sha256(Span(hashed)))
