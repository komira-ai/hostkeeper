# =============================================================================
# apt_parse.mojo -- what the `apt` backend reads of apt's, dpkg's and dpkg-query's output, and how a failed run maps onto
# section 4.5's reasons.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/repository/apt/parse.rs. The daemon classifies by the step first; apt's messages
# are read only where apt has no other signal, in the forms each supported release prints (named below where they differ:
# apt before 3.0 verifies with gpgv and names gpg's status tokens, apt 3.0 and later with sqv, whose words differ; both end
# in the same `E:` line).
#
# Deviations from the Rust: each parser raises a `Failure` where Rust's is an `Err`; the phrase lists (`SIGNATURE`, `BUSY`,
# ...) are functions that answer a `List[String]`, as Mojo has no constant list of strings; `purge` answers a `Bool` (true:
# done, false: the lock is held, to be tried again); `installed` and `stanza` answer an `Optional`.
# =============================================================================

from hostkeeper_install._path import sorted_unique
from hostkeeper_install._text import ascii_lower, lines, trim, utf8_lossy
from hostkeeper_install.repository_backend import Fields, Installed, Stanza
from hostkeeper_install.repository_outcome import Failure, Reason
from hostkeeper_install.repository_tools import ToolOutput


def SIGNATURE() -> List[String]:
    """What apt prints for a suite whose signature did not verify. `E: The repository '...' is not signed.` and `... is no
    longer signed.` close every signature failure on apt 2.x and 3.x (gpgv's `NO_PUBKEY`, `BADSIG`, `EXPKEYSIG`,
    `REVKEYSIG` before it on 2.x; sqv's `Missing key` and `Message has been manipulated` on 3.x); a `Valid-Until` passed is
    `E: Release file for ... is expired`."""
    var out = List[String]()
    out.append("is not signed")
    out.append("is no longer signed")
    out.append("is expired")
    out.append("has expired")
    out.append("NO_PUBKEY")
    out.append("BADSIG")
    out.append("EXPKEYSIG")
    out.append("REVKEYSIG")
    out.append("Missing key")
    return out^


def BUSY() -> List[String]:
    """What apt and dpkg print when the dpkg lock is held: apt's `Could not get lock`, dpkg's `dpkg frontend lock was locked
    by another process` (2.x) and `... is locked by another process`."""
    var out = List[String]()
    out.append("Could not get lock")
    out.append("was locked by another process")
    out.append("is locked by another process")
    out.append("Unable to acquire the dpkg frontend lock")
    return out^


def INTERRUPTED() -> List[String]:
    """What apt and dpkg print when an earlier dpkg run was interrupted."""
    var out = List[String]()
    out.append("dpkg was interrupted")
    return out^


def UNMET() -> List[String]:
    """What apt prints when a dependency cannot be met."""
    var out = List[String]()
    out.append("unmet dependencies")
    out.append("Unable to correct problems")
    out.append("but it is not installable")
    return out^


def HASH() -> List[String]:
    """What apt prints when a downloaded file is not the bytes its index names."""
    var out = List[String]()
    out.append("Hash Sum mismatch")
    out.append("File has unexpected size")
    out.append("Hashes of expected file")
    return out^


def UNKNOWN() -> List[String]:
    """What apt-cache and dpkg-query print for a package or version they do not know."""
    var out = List[String]()
    out.append("No packages found")
    out.append("Unable to locate package")
    out.append("Can't select")
    out.append("no packages found matching")
    return out^


def DEPENDENTS() -> List[String]:
    """What dpkg prints when another installed package depends on the one being purged."""
    var out = List[String]()
    out.append("dependency problems")
    out.append("depends on")
    return out^


def _holds(text: String, needles: List[String]) -> Bool:
    """Whether `text` holds any of `needles`."""
    for needle in needles:
        if needle in text:
            return True
    return False


def _failed(reason: Reason, what: String, output: ToolOutput) -> Failure:
    """A failure of `reason` quoting the run's last line."""
    return Failure(reason, what + ": " + output.last_line())


def _stopped(what: String, output: ToolOutput) -> Optional[Failure]:
    """A run stopped at its bound (no exit code): the host's, not the release's (packages-tests.md: "a tool past its bound is
    stopped and the step fails `environment`")."""
    if output.code:
        return None
    return Optional[Failure](
        Failure(Reason.IO_ERROR, what + " was stopped at its bound: " + output.last_line())
    )


def _host_state(text: String) -> Optional[Reason]:
    """The reason a run that ended badly gives in any step: the lock and an interrupted dpkg first, which no step's own check
    would explain."""
    if _holds(text, INTERRUPTED()):
        return Optional[Reason](Reason.DPKG_INTERRUPTED)
    if _holds(text, BUSY()):
        return Optional[Reason](Reason.PACKAGE_MANAGER_BUSY)
    return None


def update(output: ToolOutput) raises Failure:
    """`apt-get update`'s outcome: a signature failure, else the repository could not be read."""
    if output.succeeded():
        return
    var reason = Reason.FETCH_FAILED
    if _holds(output.text(), SIGNATURE()):
        reason = Reason.SIGNATURE
    raise _failed(reason, "apt-get update", output)


def _field(stanza: String, key: String) -> Optional[String]:
    """The value of `key` in a stanza's lines."""
    for line in lines(stanza):
        var cut = line.find(":").or_else(-1)
        if cut >= 0 and String(line[byte=:cut]) == key:
            return Optional[String](trim(String(line[byte = cut + 1 :])))
    return None


def _parse_u64(text: String) -> Optional[UInt64]:
    """`text.parse::<u64>()`: digits, with an optional leading `+`, and no more than fits."""
    var bytes = text.as_bytes()
    var at = 0
    if len(bytes) > 0 and bytes[0] == UInt8(ord("+")):
        at = 1
    if at >= len(bytes):
        return None
    var value = UInt64(0)
    while at < len(bytes):
        var c = Int(bytes[at])
        if c < ord("0") or c > ord("9"):
            return None
        var digit = UInt64(c - ord("0"))
        if value > (UInt64(0xFFFFFFFFFFFFFFFF) - digit) // 10:
            return None
        value = value * 10 + digit
        at += 1
    return Optional[UInt64](value)


def stanza(
    output: ToolOutput, package: String, version: String, architecture: String
) raises Failure -> Optional[Stanza]:
    """The stanza of `package` at `version` for `architecture` or `all` in `apt-cache show`'s output; `None` when it lists
    none."""
    var text = utf8_lossy(Span(output.stdout))
    if not output.succeeded():
        if _holds(output.text(), UNKNOWN()):
            return None
        raise _failed(Reason.IO_ERROR, "apt-cache show", output)
    if output.cut:
        raise Failure(Reason.IO_ERROR, "apt-cache show printed more than is kept")
    var found = Optional[String]()
    for block in text.split("\n\n"):
        var s = String(block)
        var named = _field(s, "Package")
        var versioned = _field(s, "Version")
        var arch = _field(s, "Architecture")
        if (
            named
            and named.value() == package
            and versioned
            and versioned.value() == version
            and arch
            and (arch.value() == architecture or arch.value() == "all")
        ):
            found = Optional[String](s^)
            break
    if not found:
        return None
    var sha256 = String()
    var digest = _field(found.value(), "SHA256")
    if digest:
        sha256 = ascii_lower(digest.value())
    var size = Optional[UInt64]()
    var sized = _field(found.value(), "Size")
    if sized:
        size = _parse_u64(sized.value())
    if sha256.byte_length() == 64 and size:
        return Optional[Stanza](Stanza(sha256, size.value(), _field(found.value(), "Filename")))
    raise Failure(
        Reason.MANIFEST_INVALID,
        "the index's stanza of " + package + " " + version + " has no SHA256 and Size",
    )


def _touched(text: String) -> List[String]:
    """The packages a simulated install would touch, from its `Inst`, `Conf`, `Remv` and `Purg` lines, each without its
    `:<architecture>`, sorted and each once."""
    var names = List[String]()
    for line in lines(text):
        var words = line.split()
        if len(words) < 2:
            continue
        var verb = String(words[0])
        if verb == "Inst" or verb == "Conf" or verb == "Remv" or verb == "Purg":
            var name = String(words[1])
            var colon = name.find(":").or_else(-1)
            if colon >= 0:
                var bare = String(name[byte=:colon])
                names.append(bare^)
            else:
                names.append(name^)
    return sorted_unique(names)


def simulate(output: ToolOutput, package: String) raises Failure:
    """The simulation's outcome: it may install, configure or downgrade `package` alone."""
    var text = output.text()
    var state = _host_state(text)
    if state:
        raise _failed(state.value(), "the dependency check", output)
    if _holds(text, UNMET()):
        raise _failed(Reason.DEPENDENCY_MISSING, "the dependency check", output)
    if not output.succeeded() or output.cut:
        raise _failed(Reason.IO_ERROR, "the dependency check", output)
    var others = String()
    var count = 0
    for name in _touched(text):
        if name != package:
            if count > 0:
                others += ", "
            others += name
            count += 1
    if count > 0:
        raise Failure(
            Reason.DEPENDENCY_CHANGES,
            "the install of " + package + " would also change " + others,
        )


def download(output: ToolOutput) raises Failure:
    """`apt-get download`'s outcome: other bytes than the index names, else a fetch failure."""
    if output.succeeded():
        return
    var reason = Reason.FETCH_FAILED
    if _holds(output.text(), HASH()):
        reason = Reason.STORE_DIGEST_MISMATCH
    raise _failed(reason, "apt-get download", output)


def fields(output: ToolOutput) raises Failure -> Fields:
    """The control fields `dpkg-deb --field <file> Package Version Architecture` prints."""
    var text = utf8_lossy(Span(output.stdout))
    var package = _field(text, "Package")
    var version = _field(text, "Version")
    var architecture = _field(text, "Architecture")
    if output.succeeded() and package and version and architecture:
        return Fields(package.value(), version.value(), architecture.value())
    raise _failed(Reason.MANIFEST_INVALID, "the package's control fields cannot be read", output)


def installed(output: ToolOutput) raises Failure -> Optional[Installed]:
    """The installed package as `dpkg-query -W -f '${Version}\\t${db:Status-Abbrev}\\n'` prints it; `None` for a package not
    installed, or of which only configuration files are left."""
    if not output.succeeded():
        if _holds(output.text(), UNKNOWN()):
            return None
        raise _failed(Reason.IO_ERROR, "dpkg-query", output)
    var rows = lines(utf8_lossy(Span(output.stdout)))
    var line = String()
    if len(rows) > 0:
        line = rows[0].copy()
    var version = line.copy()
    var status = String()
    var tab = line.find("\t").or_else(-1)
    if tab >= 0:
        version = String(line[byte=:tab])
        status = String(line[byte = tab + 1 :])
    var bytes = status.as_bytes()
    if len(bytes) < 2:
        return None
    var state = bytes[1]
    if state == UInt8(ord("n")) or state == UInt8(ord("c")):
        return None
    return Optional[Installed](Installed(trim(version), state == UInt8(ord("i"))))


def install(output: ToolOutput) raises Failure:
    """The install's outcome (`apt-get install --no-download`): its failure is the release's (`dpkg_error`, a maintainer
    script or the package itself) but for the host's state."""
    var text = output.text()
    if output.succeeded():
        return
    var stopped = _stopped("apt-get install", output)
    if stopped:
        raise stopped.take()
    var state = _host_state(text)
    if state:
        raise _failed(state.value(), "apt-get install", output)
    var reason = Reason.DPKG_ERROR
    if _holds(text, UNMET()):
        reason = Reason.DEPENDENCY_MISSING
    raise _failed(reason, "apt-get install", output)


def hold(output: ToolOutput) raises Failure:
    """`apt-mark hold` or `unhold`'s outcome."""
    if output.succeeded():
        return
    var state = _host_state(output.text())
    var reason = Reason.IO_ERROR
    if state:
        reason = state.value()
    raise _failed(reason, "apt-mark", output)


def purge(output: ToolOutput) raises Failure -> Bool:
    """`dpkg --purge`'s outcome: done (true), or the lock held, which is tried again (false)."""
    var text = output.text()
    if output.succeeded():
        return True
    var stopped = _stopped("dpkg --purge", output)
    if stopped:
        raise stopped.take()
    if _holds(text, INTERRUPTED()):
        raise _failed(Reason.DPKG_INTERRUPTED, "dpkg --purge", output)
    if _holds(text, BUSY()):
        return False
    var reason = Reason.DPKG_ERROR
    if _holds(text, DEPENDENTS()):
        reason = Reason.DEPENDENCY_CHANGES
    raise _failed(reason, "dpkg --purge", output)
