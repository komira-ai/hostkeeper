# =============================================================================
# mac.mojo -- the real adapters of a Mac's package checks and enrollment claims, behind the ports their libraries own.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/mac.rs:
#
#   * `HostMacVerify`, hostkeeper_install's `MacVerify`: the quarantine attribute of a staged entry, read with `getxattr` without
#     following a link, and the code signature of a Mach-O file, judged by `codesign --verify --strict`;
#   * `HostIoreg`, the `Ioreg` of the enrollment claims: the `IOPlatformExpertDevice` entry of `ioreg`, which the claims read the
#     serial and the platform UUID from.
#
# Each tool runs through the process port the launchd adapters use (`Launchctl`, whose real side `LaunchctlProcess` runs any
# program): a fixed argument list, no shell, a fixed environment, at most 64 KiB of each stream, and a deadline after which the tool
# is killed. A signature is valid by `codesign --verify --strict`'s own rule: an ad-hoc signature or one of any identity, over the
# binary's own bytes; which identities are trusted is the attestation's business, not this check's.
#
# Deviations from the Rust:
#   * `HostIoreg` is an `Ioreg` of `hostkeeper_enroll.claims` (step H18), the trait `MacClaims` reads; its error is an `IoError`.
#     `host_mac_claims()` is `MacClaims` over the host's reader, as the Rust's `host_claims` makes it for a Mac, and
#     `host_managed()` is the Mac's managed preferences (`ManagedFile::host()`, the Rust's `host_managed`).
#   * The host's verifier and reader are `host_mac_verify()` and `host_ioreg()`, free functions.
#   * A path is UTF-8 text, so the Rust's refusal of a path that is not UTF-8 has no counterpart.
#   * The error of `getxattr` is the `IoError` of its errno (`<strerror> (os error <n>)`).
# Not ported: nothing.
# =============================================================================

from libc.sys_error import SysError
from libc.xattr_calls import getxattr_size

from hostkeeper_enroll.claims import Ioreg, MacClaims
from hostkeeper_enroll.managed import ManagedFile
from hostkeeper_install.mac_verify import MacVerify, SignatureVerdict, VerifyIoError
from hostkeeper_launchd.launchctl import Launchctl, LaunchctlError, LaunchctlOutput, LaunchctlProcess
from hostkeeper_steps._sys import IoError
from hostkeeper_install._text import is_utf8, trim, utf8_lossy

comptime QUARANTINE_ATTRIBUTE = "com.apple.quarantine"
"""The attribute macOS sets on what came from the network, and a tool that unpacks it can propagate to its output."""
comptime CODESIGN = "/usr/bin/codesign"
"""The tool that checks a code signature."""
comptime IOREG = "/usr/sbin/ioreg"
"""The tool that prints the I/O registry."""
comptime TOOL_DEADLINE_SECS: UInt64 = 30
"""How long `codesign` or `ioreg` may run before it is killed and the check is not made."""
comptime NOT_SIGNED = "code object is not signed at all"
"""What `codesign` writes for a file that has no signature at all."""
comptime _GETXATTR = "getxattr"
comptime _CODESIGN_TOOL = "codesign"


def codesign_args(binary: String) -> List[String]:
    """The arguments of `codesign` for `binary`."""
    var args = List[String]()
    args.append("--verify")
    args.append("--strict")
    args.append(binary)
    return args^


def ioreg_args() -> List[String]:
    """The arguments of `ioreg` for the platform expert device's own properties."""
    var args = List[String]()
    args.append("-rd1")
    args.append("-c")
    args.append("IOPlatformExpertDevice")
    return args^


def has_attribute(path: String, name: String) raises VerifyIoError -> Bool:
    """Whether `path` itself (a link is not followed) carries the attribute `name`. An attribute that cannot be read for another
    reason than its absence is an error: the check was not made."""
    try:
        return Bool(getxattr_size(path, name))
    except e:
        raise VerifyIoError.spawn(_GETXATTR, String(IoError.os(Int(e.code))))


def not_run(tool: String, error: LaunchctlError) -> VerifyIoError:
    """A tool that did not run to an exit, as the check reports it."""
    if error.kind == LaunchctlError.SPAWN:
        return VerifyIoError.spawn(tool, error.why)
    return VerifyIoError.unfinished(tool, "killed at its deadline of " + String(TOOL_DEADLINE_SECS) + " seconds")


def _debug_code(code: Optional[Int]) -> String:
    if code:
        return "Some(" + String(code.value()) + ")"
    return "None"


def codesign_verdict(output: LaunchctlOutput) raises VerifyIoError -> SignatureVerdict:
    """What `codesign --verify --strict` said, as a verdict: exit 0 is a valid signature; exit 1 (a failed verification) or 3
    (code or signature modified) is a refusal, `Unsigned` when it says the file is `NOT_SIGNED` and `Invalid` with its words
    otherwise; any other end (a usage error, a signal) means the check was not made."""
    var said = trim(output.stderr_text())
    if output.code:
        var code = output.code.value()
        if code == 0:
            return SignatureVerdict.valid()
        if code == 1 or code == 3:
            if said.find(NOT_SIGNED).or_else(-1) >= 0:
                return SignatureVerdict.unsigned()
            return SignatureVerdict.invalid(said)
    raise VerifyIoError.unfinished(_CODESIGN_TOOL, "it ended with " + _debug_code(output.code) + ": " + said)


struct HostMacVerify[L: Launchctl](MacVerify, Copyable, Movable):
    """The Mac's `MacVerify`: the quarantine attribute by `getxattr`, the signature by `codesign` run through `codesign`, a
    `Launchctl` port."""

    var codesign: Self.L
    var attribute: String

    def __init__(out self, var codesign: Self.L, attribute: String):
        """A verifier that runs `codesign` (given the arguments of `codesign_args`) and reads the attribute `attribute` as the
        quarantine mark."""
        self.codesign = codesign^
        self.attribute = attribute.copy()

    def quarantine(self, path: String) raises VerifyIoError -> Bool:
        return has_attribute(path, self.attribute)

    def signature(self, binary: String) raises VerifyIoError -> SignatureVerdict:
        var output: LaunchctlOutput
        try:
            output = self.codesign.run(codesign_args(binary))
        except e:
            raise not_run(_CODESIGN_TOOL, e)
        return codesign_verdict(output)


def host_mac_verify() -> HostMacVerify[LaunchctlProcess]:
    """The host's: `CODESIGN` with its deadline, and `QUARANTINE_ATTRIBUTE`."""
    return HostMacVerify[LaunchctlProcess](
        LaunchctlProcess(CODESIGN, TOOL_DEADLINE_SECS * 1000), QUARANTINE_ATTRIBUTE
    )


struct HostIoreg[L: Launchctl](Ioreg, Copyable, Movable):
    """The Mac's `Ioreg`: `ioreg -rd1 -c IOPlatformExpertDevice`, run through `ioreg`, a `Launchctl` port. Anything but exit 0
    with UTF-8 output is an error, which stops the enrollment before a request is made."""

    var ioreg: Self.L

    def __init__(out self, var ioreg: Self.L):
        self.ioreg = ioreg^

    def platform_expert(self) raises IoError -> String:
        var output: LaunchctlOutput
        try:
            output = self.ioreg.run(ioreg_args())
        except e:
            raise IoError.other(String(not_run("ioreg", e)))
        if not output.code or output.code.value() != 0:
            raise IoError.other(
                "ioreg ended with " + _debug_code(output.code) + ": " + trim(output.stderr_text())
            )
        if not is_utf8(Span(output.stdout)):
            raise IoError.own(IoError.INVALID_DATA, "ioreg wrote output that is not UTF-8")
        return utf8_lossy(Span(output.stdout))


def host_ioreg() -> HostIoreg[LaunchctlProcess]:
    """The host's: `IOREG` with its deadline."""
    return HostIoreg[LaunchctlProcess](LaunchctlProcess(IOREG, TOOL_DEADLINE_SECS * 1000))


def host_mac_claims() -> MacClaims[HostIoreg[LaunchctlProcess]]:
    """The claims of a Mac, read through the host's `ioreg`: its serial number and platform UUID, and nothing of Linux's."""
    return MacClaims[HostIoreg[LaunchctlProcess]](host_ioreg())


def host_managed() -> ManagedFile:
    """The managed preferences the enroller of a Mac reads a nonce from: the file macOS writes them to, owned by root."""
    return ManagedFile.host()
