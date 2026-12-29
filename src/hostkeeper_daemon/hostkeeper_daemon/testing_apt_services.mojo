# =============================================================================
# testing_apt_services.mojo -- services of any name on a host whose daemon announces apt, for the tests whose subject is not the
# installer but what the daemon does around an order.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/support_apt/services.rs: a service running a version that was installed earlier
# (`installed`), and a version published in the repository with the entry and the order that carry it (`publish`, `install_of`,
# `update_of`). An entry's manifest must run at least one unit, so these services run `<service>.service`: the daemon's test
# manifest with a `[units]` table added. Each package carries a hook at its fixed path, so its steps go through the rig's scripted
# launcher as a hook's do.
#
# Deviations from the Rust:
#   * `manifest_text` is `testing_manifest.manifest_text` with the `[units]` table added, as the Rust function of the same name.
#   * `installed` runs the install on a daemon whose launcher is a new `ScriptedLauncher` over the rig's `AptHook` (the hook is a
#     handle on the fake, so the tool runs reach the same host), and the rig's own launcher records nothing of it.
#   * The order builders take the `StdApt` of `testing_apt`.
# =============================================================================

from std.testing import assert_equal

from hostkeeper_install.fakes_apt import Deb
from hostkeeper_proto.agent import Order
from hostkeeper_proto.release import Target
from hostkeeper_steps._sys import join, lstat, remove_tree

from hostkeeper_daemon.testing_apt import StdApt
from hostkeeper_daemon.testing_assert import succeeded
from hostkeeper_daemon.testing_launcher import AptHook, ScriptedLauncher
from hostkeeper_daemon.testing_manifest import manifest_text as base_manifest_text
from hostkeeper_daemon.testing_orders import BASE, install_order, update_order, with_entry
from hostkeeper_daemon.testing_versions import entry_of


def manifest_text(service: String, version: String) -> String:
    """The test manifest of `service` at `version`, running the unit `<service>.service`."""
    return base_manifest_text(service, version) + '\n[units]\nrun = ["' + service + '.service"]\n'


def deb_of(service: String, package_version: String) -> Deb:
    """The package of `service` at `package_version`: a program, its unit and a hook at the fixed path."""
    return (
        Deb.new(service, package_version, "amd64")
        .file("usr/bin/" + service, 0o755, "#!/bin/sh\necho " + package_version + "\n")
        .file(
            "usr/lib/systemd/system/" + service + ".service",
            0o644,
            "[Unit]\nDescription="
            + service
            + "\n[Service]\nExecStart=/usr/bin/"
            + service
            + "\n[Install]\nWantedBy=multi-user.target\n",
        )
        .file("usr/lib/" + service + "/hostkeeper-hook", 0o755, "#!/bin/sh\nexit 0\n")
    )


def installed(apt: StdApt, service: String, version: String) raises:
    """`service` runs `version`, installed by an earlier order that left no record of its own: the order runs on a daemon of its
    own with a launcher of its own (so the rig's launcher records nothing of it and has no script consumed by it), and the step
    record it left is removed, as a host that was installed before the daemon under test started has none. What stays is what the
    installer leaves: the version directory with its copy of the index and the package, `current`, the record of `placed.json`,
    and the package installed and held."""
    var ports = apt.ports()
    ports.launcher = ScriptedLauncher[AptHook].new(apt.hook.copy())
    var daemon = apt.rig.daemon_with(ports^)
    var order = install_of(apt, service, version, 1)
    assert_equal(daemon.order(order), succeeded(), service + " " + version)
    remove_tree(join(apt.rig.state, service))


def based(apt: StdApt, service: String) raises:
    """A service with no `current` is installed at `BASE` first, so that an update of it runs."""
    var current = join(join(apt.rig.packages_dir, service), "current")
    if not lstat(current):
        installed(apt, service, String(BASE))


def publish(apt: StdApt, service: String, version: String) raises -> Target:
    """The package of `service` at `version` (as the package version `<version>-1`) published in the repository, and the entry
    that names it, pinned to its file."""
    var package_version = version + "-1"
    var pin = apt.publish(deb_of(service, package_version))
    var made = entry_of(service, version, manifest_text(service, version))
    var entry = made.entry.copy()
    entry.digest = pin
    return entry^


def install_of(apt: StdApt, service: String, version: String, order_try: UInt64) raises -> Order:
    """The order to install `service` at `version`, its package published for it."""
    var entry = publish(apt, service, version)
    return with_entry(install_order(service, version, entry.digest, order_try), entry)


def update_of(apt: StdApt, service: String, version: String, order_try: UInt64) raises -> Order:
    """The order to update `service` to `version`, its package published for it. A service that is not running yet runs `BASE`
    first (`based`)."""
    based(apt, service)
    var entry = publish(apt, service, version)
    return with_entry(update_order(service, version, entry.digest, order_try), entry)
