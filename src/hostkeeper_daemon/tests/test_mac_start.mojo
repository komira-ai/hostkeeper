# =============================================================================
# test_mac_start.mojo -- what a Mac's start does before it loads the daemon config: render the managed preferences.
# =============================================================================
#
# The port of the start of crates/hostkeeper-daemon/tests/mac_config.rs and mac_files.rs (the tests of `start_with` over the
# managed paths): the config is written from the managed preferences when it is not there, a failure of the config is
# `mac_config` and of the stores or signers file `mac_files`, and a host with no managed path is untouched.
#
# Deviations from the Rust: the start that follows (the config loaded, the state directories, the ports) is the start's own test;
# `at_mac_start` runs `pmset` and `defaults` of the host and is not run here (a test never changes the host's own settings).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install._sys import list_names, read_file
from hostkeeper_steps._sys import chmod, write_atomic

from hostkeeper_daemon.host_files import HostFiles
from hostkeeper_daemon.mac_start import render_managed
from hostkeeper_daemon.settings import Settings
from hostkeeper_daemon.start_error import StartError
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_rig import PlainRig

comptime LIST_HEAD = '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0">\n'
comptime CA = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


def _put(dir: String, name: String, body: String) raises:
    var bytes = List[UInt8]()
    for b in (LIST_HEAD + body + "</plist>\n").as_bytes():
        bytes.append(b)
    write_atomic(dir, name, Span(bytes))
    chmod(dir + "/" + name, 0o644)


def _files(rig: PlainRig) -> HostFiles:
    return HostFiles(
        stores=rig.dir.join("stores.toml"),
        pki=rig.dir.join("pki"),
        console=None,
        repositories=Optional[String](),
        os_root=rig.dir.join("os"),
        macos_pkg_signers=Optional[String](rig.dir.join("macos-pkg.toml")),
        managed_config=Optional[String](rig.dir.join("config.plist")),
        managed_stores=Optional[String](rig.dir.join("stores.plist")),
        managed_macos_pkg=Optional[String](rig.dir.join("pkg.plist")),
    )


# The settings of the rig with a config path where no file is.
def _fresh(rig: PlainRig) -> Settings:
    var settings = rig.settings()
    settings.config = rig.dir.join("daemon-config.toml")
    return settings^


def _refused(rig: PlainRig, files: HostFiles) raises -> StartError:
    var failure = StartError.no_notify_socket()
    var made = False
    try:
        render_managed(_fresh(rig), files)
        made = True
    except e:
        failure = e^
    if made:
        raise Error("the managed preferences were rendered")
    return failure^


# Proves a host with no managed path is untouched, and one with managed paths whose files are not there renders nothing and fails
# only for the config (neither a managed config nor a config). Catches a Linux start that renders, or a Mac start that goes on
# with no config.
def test_a_host_without_managed_files_renders_nothing() raises:
    var rig = PlainRig.new("mac-start-none", NoHook())
    var linux = HostFiles(
        stores=rig.dir.join("stores.toml"),
        pki=rig.dir.join("pki"),
        console=None,
        repositories=Optional[String](),
        os_root=rig.dir.join("os"),
    )
    render_managed(_fresh(rig), linux)
    var error = _refused(rig, _files(rig))
    assert_true(error.kind == StartError.MAC_CONFIG)
    assert_equal(error.exit_code(), 3)
    assert_true(String(error).startswith("the daemon config is not made from the managed preferences: neither a managed config ("))
    _ = rig^


# Proves the managed preferences are rendered: the config is made from the managed config, the stores file and the signers file from
# their domains (the first TOML the loader accepts, with the header), and a second start changes nothing. Catches a start that does
# not render, or renders again over what is there.
def test_the_managed_preferences_are_rendered_at_the_start() raises:
    var rig = PlainRig.new("mac-start-render", NoHook())
    var files = _files(rig)
    var settings = _fresh(rig)
    _put(
        rig.dir.path,
        "config.plist",
        "<dict><key>coordinator</key><string>https://coordinator.example:8443</string><key>ca_sha256</key><string>"
        + CA
        + "</string><key>trusted_signers</key><dict><key>organisation</key><string>komira-ai</string><key>workflow</key><string>.github/workflows/release.yml</string><key>refs</key><array><string>refs/tags/*</string></array><key>hosted_runner</key><true/></dict><key>release_channel</key><string>https://releases.example/path</string></dict>",
    )
    _put(rig.dir.path, "pkg.plist", "<dict><key>signers</key><array><string>" + CA + "</string></array></dict>")
    render_managed(settings, files)
    var config = String(unsafe_from_utf8=Span(read_file(settings.config)))
    assert_true(config.startswith("# Written by hostkeeper mac-config from the managed preferences of dev.hostkeeper.config.\n"))
    var signers = String(unsafe_from_utf8=Span(read_file(files.macos_pkg_signers.value())))
    assert_true(signers.startswith("# Written by hostkeeper from the managed preferences of dev.hostkeeper.macos-pkg.\n"))
    render_managed(settings, files)
    assert_equal(String(unsafe_from_utf8=Span(read_file(settings.config))), config)
    _ = rig^


# Proves a managed stores file the loader refuses is `mac_files` with exit status 3, and a signers file the same, each naming the
# managed file, and nothing is written. Catches a start that goes on with a file the next start would refuse.
def test_a_managed_file_that_is_refused_is_mac_files() raises:
    var rig = PlainRig.new("mac-start-refused", NoHook())
    var files = _files(rig)
    _put(rig.dir.path, "config.plist", "<dict/>")
    var config_error = _refused(rig, files)
    assert_true(config_error.kind == StartError.MAC_CONFIG)
    assert_true(String(config_error).startswith("the daemon config is not made from the managed preferences: the managed config does not make a daemon config: "))
    var no_config = HostFiles(
        stores=files.stores,
        pki=files.pki,
        console=None,
        repositories=Optional[String](),
        os_root=files.os_root,
        macos_pkg_signers=files.macos_pkg_signers,
        managed_stores=files.managed_stores,
        managed_macos_pkg=files.managed_macos_pkg,
    )
    _put(rig.dir.path, "stores.plist", "<dict><key>store</key><array><dict><key>name</key><string>x</string></dict></array></dict>")
    var stores_error = _refused(rig, no_config)
    assert_true(stores_error.kind == StartError.MAC_FILES)
    assert_equal(stores_error.exit_code(), 3)
    assert_true(String(stores_error).startswith("a file is not made from the managed preferences: the managed preferences "))
    _put(rig.dir.path, "stores.plist", "<dict/>")
    _put(rig.dir.path, "pkg.plist", "<dict><key>signers</key><array><string>not a leaf</string></array></dict>")
    var signers_error = _refused(rig, no_config)
    assert_true(signers_error.kind == StartError.MAC_FILES)
    assert_true(String(signers_error).find("do not make a signers file").or_else(-1) >= 0)
    _ = rig^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
