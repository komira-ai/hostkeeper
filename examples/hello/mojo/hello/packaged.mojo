# =============================================================================
# hello/packaged.mojo -- the test build `hello-e2e`: hello answering the
# version its package says.
# =============================================================================
#
# Port of crates/hostkeeper-privileged/tests/bin/hello_e2e.rs, the Rust test
# build of hello. hello answers `GET /version` with the version it was
# compiled as (`served_version`), one version for every package a test builds
# from one binary, so its own `verify` would refuse every update but one as
# `wrong_version`. `hello-e2e` is hello with one difference: its server
# answers with the text of the file `version` in the directory of its
# executable (links resolved), which the test's `.deb` installs beside the
# program at `usr/lib/hello/version`. The update hook and every other command
# line are hello's, unchanged. A program of the tests, not shipped.
# =============================================================================

from std.io.file_descriptor import FileDescriptor

from hostkeeper_hook import real_path

from hello.cli import CallKind, parse
from hello.program import report_cli, run_hook
from hello.server import serve_as

comptime VERSION_FILE = "version"
"""The name of the file beside the executable that says the version."""

comptime SELF_EXE = "/proc/self/exe"
"""The link to the running executable."""


def version_file_of(exe: String) -> String:
    """The file `version` in the directory of the executable `exe` (an
    absolute path, links resolved): `/usr/lib/hello/version` for
    `/usr/lib/hello/hello`."""
    var slash = exe.rfind("/")
    if slash <= 0:
        return "/" + VERSION_FILE
    return String(exe[byte=0:slash]) + "/" + VERSION_FILE


def read_version(file: String) raises -> String:
    """The text of `file` without the space around it. Raises, naming the
    file, when it cannot be read or holds nothing but space."""
    var text: String
    try:
        with open(file, "r") as f:
            text = f.read()
    except e:
        raise Error("cannot read " + file + ": " + String(e))
    var version = String(text.strip())
    if version == "":
        raise Error(file + " is empty")
    return version^


def packaged_version(exe_link: String) raises -> String:
    """The version of the package of the executable `exe_link` names (a link
    or a path, resolved first): `read_version` of `version_file_of` it."""
    var exe: Optional[String]
    try:
        exe = real_path(exe_link)
    except e:
        raise Error("cannot find the executable: " + String(e))
    if not exe:
        raise Error("cannot find the executable: " + exe_link + " leads nowhere")
    return read_version(version_file_of(exe.value()))


def run_packaged(args: List[String], exe_link: String = SELF_EXE) -> Int:
    """`run` of hello, but serving the packaged version (`packaged_version`
    of `exe_link`); exit status 1, with the reason on standard error, when
    there is none."""
    try:
        var call = parse(args)
        if call.kind == CallKind.HOOK:
            if len(call.hook_args) > 0 and call.hook_args[0] == "cleanup":
                print("{}")
                return 0
            return run_hook(call.hook_args)
        var version: String
        try:
            version = packaged_version(exe_link)
        except e:
            print("hello-e2e: ", e, sep="", file=FileDescriptor(2))
            return 1
        return serve_as(call.port, version, call.fail_ready)
    except e:
        return report_cli(e)
