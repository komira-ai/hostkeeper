# =============================================================================
# testing_macos.mojo -- what the tests of the `macos` and `xcode` kinds stand on: the listings of a Mac, its orders and its account file.
# =============================================================================
#
# The scripted answers of a Mac (`sw_vers`, `softwareupdate`), the orders (`MaintainParams`) of a run on it and the update-account file a
# test writes in its scratch directory (mode 0600, the test's own user as the owner). Test support only: no program of the package uses
# it. The listings are written here, in the shape of the fixtures of the maintenance look.
# =============================================================================

from hostkeeper_proto.agent_maintenance import MacosPath, XcodeEntry
from hostkeeper_daemon_mac.say import KeptSay
from hostkeeper_steps._sys import chmod, geteuid, join, mkdir_p, write_atomic

from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.hook_params import Kind, MaintainParams, maintain_of
from hostkeeper_daemon_maintenance.mac_tools import FDESETUP, SOFTWAREUPDATE, SW_VERS
from hostkeeper_daemon_maintenance.macos_apply import Apply, UpdateAccountFile
from hostkeeper_daemon_maintenance.macos_installers import FakeInstallers
from hostkeeper_daemon_maintenance.testing_mac import put_bytes
from hostkeeper_daemon_maintenance.testing_tool import KeyedToolRunner, args, success

comptime SW_VERS_26_6 = "ProductName:\t\tmacOS\nProductVersion:\t\t26.6\nBuildVersion:\t\t25G62\n"
"""`sw_vers` on a Mac of macOS 26.6, build 25G62."""


def list_major() -> String:
    """`softwareupdate --list` on macOS 26: the minor update 26.7 (4718592 KiB) and the major upgrade 27.1."""
    return String(
        "Software Update Tool\n\nFinding available software\nSoftware Update found the following new or updated software:\n",
        "* Label: macOS Tahoe 26.7-25H62\n",
        "\tTitle: macOS Tahoe 26.7, Version: 26.7, Size: 4718592KiB, Recommended: YES, Action: restart, \n",
        "* Label: macOS 27.1-26B70\n",
        "\tTitle: macOS 27.1, Version: 27.1, Size: 15728640KiB, Recommended: NO, Action: restart, \n",
    )


def list_two() -> String:
    """`softwareupdate --list` offering two macOS updates of macOS 26 (26.6.1, then 26.7) among an update that is no macOS's."""
    return String(
        "Software Update Tool\n\nFinding available software\nSoftware Update found the following new or updated software:\n",
        "* Label: macOS Tahoe 26.6.1-25G110\n",
        "\tTitle: macOS Tahoe 26.6.1, Version: 26.6.1, Size: 3215472KiB, Recommended: YES, Action: restart, \n",
        "* Label: Command Line Tools for Xcode 26.4-26.4\n",
        "\tTitle: Command Line Tools for Xcode 26.4, Version: 26.4, Size: 912346KiB, Recommended: YES, \n",
        "* Label: macOS Tahoe 26.7-25H62\n",
        "\tTitle: macOS Tahoe 26.7, Version: 26.7, Size: 4718592KiB, Recommended: YES, Action: restart, \n",
    )


comptime LIST_NONE = "Software Update Tool\n\nFinding available software\nNo new software available.\n"
"""`softwareupdate --list` offering nothing."""
def full_26() -> String:
    """`softwareupdate --list-full-installers` on macOS 26: macOS 27.1 (16252928 KiB), 26.7 and 15.7.4."""
    return String(
        "Software Update Tool\n\nFinding available software\nSoftware Update found the following full installers:\n",
        "* Title: macOS 27.1, Version: 27.1, Size: 16252928KiB, Build: 26B70, Deferred: NO\n",
        "* Title: macOS Tahoe, Version: 26.7, Size: 15204352KiB, Build: 25H62, Deferred: NO\n",
        "* Title: macOS Sequoia, Version: 15.7.4, Size: 14680064KiB, Build: 24G517, Deferred: NO\n",
    )


comptime ACCOUNT_NAME = "hkupdate"
"""The name in the update-account file the tests write."""


def bytes_of(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def write_account(dir: String, password: String) raises -> UpdateAccountFile:
    """The update-account file in `dir` naming `ACCOUNT_NAME` with `password`, mode 0600, owned by the test's own user."""
    var text = bytes_of("name=" + String(ACCOUNT_NAME) + "\npassword=" + password + "\n")
    write_atomic(dir, "update-account", Span(text))
    chmod(join(dir, "update-account"), 0o600)
    return UpdateAccountFile(join(dir, "update-account"), geteuid())


def macos_params(run_id: String, path: Int, major: Bool) raises -> MaintainParams:
    """The order of a run of the `macos` kind on the macOS path `path` (1 install, 2 wait, 0 none), a major upgrade allowed when
    `major`."""
    var maintain = maintain_of(run_id, [Kind.macos().wire()])
    maintain.macos_path = MacosPath(path)
    maintain.macos_major = major
    return MaintainParams.new(maintain^)


def xcode_entry(version: String, build: String, size: UInt64, sha256: String) -> XcodeEntry:
    """An entry of an order's `xcodes`."""
    return XcodeEntry(version, build, size, sha256)


comptime FDESETUP_LIST = "admin,6F1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D\nhkupdate,2A3B4C5D-6E7F-4081-92A3-B4C5D6E7F809\n"
"""`fdesetup list` on a Mac whose FileVault users include the update account."""


def base_mac() raises -> KeyedToolRunner:
    """A Mac of macOS 26.6 offering the minor update 26.7 and the major upgrade 27.1, FileVault off."""
    var tool = KeyedToolRunner()
    tool.always(SW_VERS, List[String](), success(SW_VERS_26_6))
    tool.always(SOFTWAREUPDATE, args("--list"), success(list_major()))
    tool.always(SOFTWAREUPDATE, args("--list-full-installers"), success(full_26()))
    tool.always(FDESETUP, args("status"), success("FileVault is Off.\n"))
    answer_downloads(tool)
    return tool^


def answer_downloads(tool: KeyedToolRunner) raises:
    """Gives every download of the listings of `list_major`, `list_two` and `full_26` the answer of a download that succeeds."""
    tool.always(SOFTWAREUPDATE, args("--download", "macOS Tahoe 26.7-25H62"), success(""))
    tool.always(SOFTWAREUPDATE, args("--download", "macOS Tahoe 26.6.1-25G110"), success(""))
    tool.always(SOFTWAREUPDATE, args("--fetch-full-installer", "--full-installer-version", "27.1"), success(""))


def filevault_on(tool: KeyedToolRunner) raises:
    """`tool`'s Mac with FileVault on, authenticated restart supported and the update account a FileVault user."""
    tool.always(FDESETUP, args("status"), success("FileVault is On.\n"))
    tool.always(FDESETUP, args("supportsauthrestart"), success("true\n"))
    tool.always(FDESETUP, args("list"), success(FDESETUP_LIST))


def rig_apply(
    dir: String, tool: KeyedToolRunner, installers: FakeInstallers, say: KeptSay, password: String
) raises -> Apply[KeyedToolRunner, FakeInstallers, KeptSay]:
    """The apply of a Mac in the scratch directory `dir`: the account file there, the run directory `dir/run`, the host's files under
    `dir/root`."""
    var account = write_account(dir, password)
    mkdir_p(join(dir, "run"))
    mkdir_p(join(dir, "root"))
    return Apply[KeyedToolRunner, FakeInstallers, KeptSay](
        tool.copy(),
        installers.copy(),
        account^,
        Optional[String](join(dir, "run")),
        HostRoot.at(join(dir, "root")),
        say.copy(),
    )


def put_installer(dir: String, name: String) raises:
    """An installer app `name` with its `startosinstall` under the host's files of `dir`."""
    put_bytes(join(dir, "root"), "/Applications/" + name + "/Contents/Resources/startosinstall", bytes_of("#!/bin/sh\n"))
