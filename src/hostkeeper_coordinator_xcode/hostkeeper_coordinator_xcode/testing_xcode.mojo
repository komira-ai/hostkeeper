# =============================================================================
# testing_xcode.mojo -- the builders the tests of the Xcode list are written with.
# =============================================================================
#
# Ports the helpers of crates/hostkeeper-coordinator/src/xcode_feed_tests.rs (`version`, `id`, `release`, `entry`, `body`), and
# adds the reader of the fixture (a copy of the 12 newest entries of the Xcode Releases site's `data.json`, which the test's
# `test_data` stages at `data.json`). Public, because a test cannot import another test file.
# =============================================================================

from std.pathlib import Path

from hostkeeper_coordinator_xcode.xcode_feed import parse
from hostkeeper_coordinator_xcode.xcode_version import Channel, XcodeId, XcodeRelease, XcodeVersion


def bytes_of(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def version(text: String) raises -> XcodeVersion:
    """The version `text`; raises for one that is no version."""
    return XcodeVersion.parse(text)


def id(number: String, build: String) raises -> XcodeId:
    """The Xcode `number` of `build`."""
    return XcodeId(version(number), build)


def release(number: String, build: String, channel: UInt8) raises -> XcodeRelease:
    """A release of `channel` requiring macOS 26.6."""
    return XcodeRelease(id(number, build), Channel(channel), "26.6")


def entry(number: String, build: String, kind: String, requires: String) -> String:
    """An entry of the list with the given fields, and a link that is never read."""
    return (
        String('{"version": {"number": "')
        + number
        + '", "build": "'
        + build
        + '", "release": {"'
        + kind
        + '": true}}, "requires": "'
        + requires
        + '", "links": {"download": {"url": "https://example.invalid/Xcode.xip"}}}'
    )


def body(entries: List[String]) -> List[UInt8]:
    """The body of a list of `entries` (each the text of one JSON value)."""
    var text = String("[")
    for i in range(len(entries)):
        if i > 0:
            text += ", "
        text += entries[i]
    text += "]"
    return bytes_of(text)


def fixture() raises -> List[UInt8]:
    """The fixture's bytes."""
    return Path("data.json").read_bytes()


def fixture_releases() raises -> List[XcodeRelease]:
    """The releases of the fixture: what the tests of `waiting` judge."""
    return parse(fixture()).releases.copy()
