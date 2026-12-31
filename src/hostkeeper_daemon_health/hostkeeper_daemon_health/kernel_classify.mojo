# =============================================================================
# kernel_classify.mojo -- the kernel's log lines turned into hardware records.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/kernel_log.rs (docs/design/host-health-alerts.md section 3.1, the source `journal`),
# its classifying half (`kernel_log` has the reading half): pure functions over lines, with no file, program or clock of their
# own.
#
# **Classifying** (`classify`). Each line is judged by its own words, never by its syslog priority:
#
#   - machine checks: `mce: [Hardware Error]: CPU <n>: Machine Check...: Bank <b>: <status>` is `cpu`, critical
#     `cpu_machine_check` when the status's UC bit (61) is set, else `info` `cpu_corrected`; `mce: [Hardware Error]: Machine
#     check events logged` is `info` `cpu_corrected`; `mce: Uncorrected hardware memory error` is `memory`, critical
#     `memory_uncorrectable`; `Kernel panic - not syncing:` naming a machine check is critical `cpu_machine_check`. The other
#     `mce:` lines (TSC, ADDR, MISC, PROCESSOR) are the same event's details and give nothing.
#   - EDAC: `EDAC ...: <n> UE ... on <label> (...)` is `memory` by the DIMM label, critical `memory_uncorrectable`; `<n> CE` is
#     `info` `memory_corrected`, standing for `n` errors.
#   - AER: `AER: <kind> error received: <device>`, and the newer kernels' `AER: <kind> error message received from <device>`,
#     is `pcie` by the device (else the reporting port's address): `Corrected` or `Correctable` `info` `pcie_corrected`,
#     `Uncorrected (Fatal)` or `Uncorrectable (Fatal)` critical `pcie_fatal`, `(Non-Fatal)` critical `pcie_uncorrected`.
#   - APEI's `[Hardware Error]:` lines, `{<n>}[Hardware Error]: ...` from a GHES source, are read as one record per error: it
#     begins at `Hardware error from APEI` or at an `event severity:` line, takes its component from `section_type:` (memory,
#     PCIe, processor, else `board`) and its subject from `DIMM location:` or `device_id:`. `fatal` and `recoverable` are
#     critical, `corrected` and anything else `info`; an error with no `event severity:` line gives nothing. The lines with no
#     `{<n>}` are BERT's, the errors the firmware kept of the boot before: their records are `of_previous_boot`. But AMD's
#     machine check decoder also prints lines with no `{<n>}`: `[Hardware Error]: Corrected error, ...` is `cpu`, `info`
#     `cpu_corrected`, and `[Hardware Error]: Uncorrected, ...` critical `cpu_machine_check`; its other lines give nothing.
#   - I/O errors: `I/O error, dev <disk>,` is `disk`, warning `io_error`, for a physical disk only (no `loop`, `ram`, `zram`,
#     `dm-`, `md`, `nbd` or `sr` device).
#   - Every other line gives nothing.
#
# **Coalescing.** The records of one call that agree in code, subject, severity and boot are one record: the first line's id
# and time, the last line's text as `raw`, and a message that says how many times (`..., 37 times`). So a storm of corrected
# errors or of I/O errors of one disk is one record per read, never hundreds.
#
# Deviations from the Rust:
#   * A finding holds its component and severity as the proto enums' numbers (`Int`), and the records it makes are built from
#     them.
#   * The open APEI errors are a list of groups and a `Dict` of each source key's place in it, not a `BTreeMap`; the errors
#     still open at the end are given in the order they began, and the findings are then ordered by their first line, so the
#     records come out in the same order.
#   * The findings are put in the order of their first lines by an insertion sort (stable, as Rust's `sort_by_key`), and the
#     coalescing key is one text of the four parts, not a tuple.
#   * White space inside a line is ASCII white space (see `kernel_text`).
# =============================================================================

from hostkeeper_proto.host_health import HardwareComponent, HardwareEvent, HardwareEventState, HardwareSeverity
from hostkeeper_steps._text import trim, trim_end

from hostkeeper_daemon_health.kernel_log import (
    MCE_STATUS_UC,
    SOURCE,
    KernelLine,
    is_pci_address,
    is_physical,
    line_id,
)
from hostkeeper_daemon_health.kernel_text import (
    Pair,
    contains,
    find_from,
    is_blank,
    lower_ascii,
    parse_hex_u64,
    parse_u64,
    part,
    rfind_byte,
    split_once,
    strip_prefix,
    tail_from,
    trim_end_matches,
    trim_matches,
    trim_start_matches,
    words,
)

comptime _MEMORY: Int = HardwareComponent.HARDWARE_COMPONENT_MEMORY
comptime _CPU: Int = HardwareComponent.HARDWARE_COMPONENT_CPU
comptime _PCIE: Int = HardwareComponent.HARDWARE_COMPONENT_PCIE
comptime _DISK: Int = HardwareComponent.HARDWARE_COMPONENT_DISK
comptime _BOARD: Int = HardwareComponent.HARDWARE_COMPONENT_BOARD
comptime _INFO: Int = HardwareSeverity.HARDWARE_SEVERITY_INFO
comptime _WARNING: Int = HardwareSeverity.HARDWARE_SEVERITY_WARNING
comptime _CRITICAL: Int = HardwareSeverity.HARDWARE_SEVERITY_CRITICAL
comptime _APEI_MARK = "[Hardware Error]: "
comptime _MCE_PREFIX = "mce: [Hardware Error]: "


struct Finding(Copyable, Movable):
    """What one line, or one APEI error of several lines, says."""

    var component: Int
    """The number of its `HardwareComponent`."""
    var subject: String
    var severity: Int
    """The number of its `HardwareSeverity`."""
    var code: String
    var message: String
    """The message of one occurrence."""
    var count: UInt64
    """How many errors it stands for."""
    var of_previous_boot: Bool
    var raw: String
    var first: Int
    """The index of its first line."""

    def __init__(out self, component: Int, subject: String, severity: Int, code: String, message: String):
        self.component = component
        self.subject = subject.copy()
        self.severity = severity
        self.code = code.copy()
        self.message = message.copy()
        self.count = 1
        self.of_previous_boot = False
        self.raw = String()
        self.first = 0


def classify(lines: List[KernelLine], of_previous_boot: Bool) -> List[HardwareEvent]:
    """The records of `lines`, in the order of their first lines (the module's header). Every record is `of_previous_boot` when
    `of_previous_boot` is set (lines of the boot before, from the journal), and so are BERT's whatever it is."""
    var findings = List[Finding]()
    var groups = Groups()
    for index in range(len(lines)):
        var text = trim_end(lines[index].text)
        var apei = _apei_line(text)
        if apei:
            var key = apei.value().before.copy()
            var body = apei.value().after.copy()
            var decoded = _amd_decoded(key, body)
            if decoded:
                var finding = decoded.take()
                finding.first = index
                finding.raw = text.copy()
                findings.append(finding^)
            else:
                var done = groups.line(key, body, text, index)
                if done:
                    findings.append(done.take())
            continue
        var one = _classify_line(text)
        if one:
            var finding = one.take()
            finding.first = index
            finding.raw = text.copy()
            findings.append(finding^)
    findings.extend(groups.finish())
    var ordered = _by_first_line(findings)
    for i in range(len(ordered)):
        ordered[i].of_previous_boot = ordered[i].of_previous_boot or of_previous_boot
    var events = List[HardwareEvent]()
    var folded = _coalesce(ordered)
    for i in range(len(folded)):
        events.append(_event(lines[folded[i].first], folded[i]))
    return events^


def _by_first_line(findings: List[Finding]) -> List[Finding]:
    """`findings` in the order of their first lines; findings of one line keep their order."""
    var order = List[Int]()
    for i in range(len(findings)):
        var at = len(order)
        while at > 0 and findings[order[at - 1]].first > findings[i].first:
            at -= 1
        order.insert(at, i)
    var out = List[Finding]()
    for i in range(len(order)):
        out.append(findings[order[i]].copy())
    return out^


def _coalesce_key(finding: Finding) -> String:
    """What findings that fold into one agree in: code, subject, severity and boot."""
    var prev = String("0")
    if finding.of_previous_boot:
        prev = String("1")
    return String(finding.subject.byte_length()) + ":" + finding.subject + "|" + finding.code + "|" + String(finding.severity) + "|" + prev


def _coalesce(findings: List[Finding]) -> List[Finding]:
    """The findings that agree in code, subject, severity and boot, folded into the first of them."""
    var out = List[Finding]()
    var at = Dict[String, Int]()
    for i in range(len(findings)):
        var key = _coalesce_key(findings[i])
        var found = at.get(key)
        if found:
            var kept = found.value()
            var sum = out[kept].count + findings[i].count
            if sum < out[kept].count:
                sum = UInt64.max
            out[kept].count = sum
            out[kept].raw = findings[i].raw.copy()
        else:
            at[key] = len(out)
            out.append(findings[i].copy())
    return out^


def _event(first: KernelLine, finding: Finding) -> HardwareEvent:
    """The record of `finding`, whose first line is `first`."""
    var message = finding.message.copy()
    if finding.count > 1:
        message = finding.message + ", " + String(finding.count) + " times"
    return HardwareEvent(
        line_id(first),
        first.time_unix,
        finding.of_previous_boot,
        HardwareComponent(finding.component),
        finding.subject.copy(),
        HardwareSeverity(finding.severity),
        HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_EVENT),
        String(SOURCE),
        finding.code.copy(),
        message^,
        finding.raw.copy(),
        String(),
    )


def _classify_line(text: String) -> Optional[Finding]:
    """What one line says on its own: a machine check, EDAC, AER or an I/O error; none for any other line."""
    var found = _machine_check(text)
    if found:
        return found^
    found = _edac(text)
    if found:
        return found^
    found = _aer(text)
    if found:
        return found^
    return _io_error(text)


def _machine_check(text: String) -> Optional[Finding]:
    if text.startswith(_MCE_PREFIX):
        var body = tail_from(text, String(_MCE_PREFIX).byte_length())
        if body.startswith("Machine check events logged"):
            return Optional[Finding](
                Finding(_CPU, "CPU", _INFO, "cpu_corrected", "Corrected machine check events logged")
            )
        if not body.startswith("CPU "):
            return Optional[Finding]()
        var rest = tail_from(body, 4)
        if not contains(rest, "Machine Check"):
            return Optional[Finding]()
        var colon = find_from(rest, ":", 0)
        var cpu = rest.copy()
        if colon >= 0:
            cpu = part(rest, 0, colon)
        cpu = trim(cpu)
        var found = _bank_status(rest)
        var uncorrected = contains(rest, "Exception")
        if found.status:
            uncorrected = (found.status.value() & MCE_STATUS_UC) != 0
        var subject = "CPU " + cpu
        var bank = String()
        if found.bank:
            bank = ", bank " + String(found.bank.value())
        if uncorrected:
            return Optional[Finding](
                Finding(
                    _CPU, subject, _CRITICAL, "cpu_machine_check", "Uncorrected machine check on " + subject + bank
                )
            )
        return Optional[Finding](
            Finding(_CPU, subject, _INFO, "cpu_corrected", "Corrected machine check on " + subject + bank)
        )
    if text.startswith("mce: Uncorrected hardware memory error"):
        return Optional[Finding](
            Finding(
                _MEMORY, "memory", _CRITICAL, "memory_uncorrectable", "Uncorrected hardware memory error (machine check)"
            )
        )
    if text.startswith("Kernel panic - not syncing:") and contains(text, "achine check"):
        return Optional[Finding](
            Finding(_CPU, "CPU", _CRITICAL, "cpu_machine_check", "Kernel panic on a fatal machine check")
        )
    return Optional[Finding]()


struct BankStatus(Copyable, Movable):
    """The bank number and the status of `... Bank <b>: <hex>`, each none when it does not parse."""

    var bank: Optional[UInt64]
    var status: Optional[UInt64]

    def __init__(out self, bank: Optional[UInt64], status: Optional[UInt64]):
        self.bank = bank.copy()
        self.status = status.copy()


def _bank_status(text: String) -> BankStatus:
    """The bank number and the status of `... Bank <b>: <hex>`."""
    var cut = split_once(text, "Bank ")
    if not cut:
        return BankStatus(Optional[UInt64](), Optional[UInt64]())
    var after = cut.value().after.copy()
    var bank = after.copy()
    var rest = String()
    var colon = split_once(after, ":")
    if colon:
        bank = colon.value().before.copy()
        rest = colon.value().after.copy()
    var status = Optional[UInt64]()
    var named = words(rest)
    if len(named) > 0:
        status = parse_hex_u64(trim_start_matches(named[0], "0x"))
    return BankStatus(parse_u64(trim(bank)), status)


def _edac(text: String) -> Optional[Finding]:
    if not text.startswith("EDAC "):
        return Optional[Finding]()
    var ue = find_from(text, " UE ", 0)
    var ce = find_from(text, " CE ", 0)
    var at = ce
    var uncorrectable = False
    if ue >= 0 and (ce < 0 or ue < ce):
        at = ue
        uncorrectable = True
    if at < 0:
        return Optional[Finding]()
    var before = part(text, 0, at)
    var number = parse_u64(tail_from(before, rfind_byte(before, UInt8(ord(" "))) + 1))
    if not number:
        return Optional[Finding]()
    var count = number.value()
    if count == 0:
        count = 1
    var after = tail_from(text, at + 4)
    var label = String("memory")
    var on = split_once(after, " on ")
    if on:
        var named = on.value().after.copy()
        var paren = find_from(named, " (", 0)
        if paren >= 0:
            named = part(named, 0, paren)
        named = trim(named)
        if named.byte_length() != 0:
            label = named^
    var finding: Finding
    if uncorrectable:
        finding = Finding(
            _MEMORY, label, _CRITICAL, "memory_uncorrectable", "Uncorrectable memory error on " + label + " (EDAC)"
        )
    else:
        finding = Finding(_MEMORY, label, _INFO, "memory_corrected", "Corrected memory error on " + label + " (EDAC)")
    finding.count = count
    return Optional[Finding](finding^)


def _aer(text: String) -> Optional[Finding]:
    var cut = split_once(text, "AER: ")
    if not cut:
        return Optional[Finding]()
    var before = cut.value().before.copy()
    var after = cut.value().after.copy()
    var received = split_once(after, " error message received")
    if not received:
        received = split_once(after, " error received")
    if not received:
        return Optional[Finding]()
    var kind = received.value().before.copy()
    var subject = String("pcie")
    var named = Optional[String]()
    var listed = words(received.value().after)
    for i in range(len(listed)):
        var device = trim_matches(listed[i], UInt8(ord(":")))
        if is_pci_address(device):
            named = Optional[String](device^)
            break
    if named:
        subject = named.take()
    else:
        var near = words(before)
        if len(near) > 0:
            var port = trim_end_matches(near[len(near) - 1], UInt8(ord(":")))
            if is_pci_address(port):
                subject = port^
    if contains(kind, "Uncorrect"):
        if contains(kind, "Non-Fatal"):
            return Optional[Finding](
                Finding(_PCIE, subject, _CRITICAL, "pcie_uncorrected", "Uncorrected PCIe error on " + subject + " (AER)")
            )
        return Optional[Finding](
            Finding(_PCIE, subject, _CRITICAL, "pcie_fatal", "Fatal PCIe error on " + subject + " (AER)")
        )
    if contains(kind, "Correct"):
        return Optional[Finding](
            Finding(_PCIE, subject, _INFO, "pcie_corrected", "Corrected PCIe error on " + subject + " (AER)")
        )
    return Optional[Finding]()


def _io_error(text: String) -> Optional[Finding]:
    var cut = split_once(text, "I/O error, dev ")
    if not cut:
        return Optional[Finding]()
    var after = cut.value().after.copy()
    var bytes = after.as_bytes()
    var end = 0
    while end < len(bytes) and not is_blank(bytes[end]) and bytes[end] != UInt8(ord(",")):
        end += 1
    var disk = part(after, 0, end)
    if not is_physical(disk):
        return Optional[Finding]()
    return Optional[Finding](Finding(_DISK, disk, _WARNING, "io_error", "I/O error on disk " + disk))


def _apei_line(text: String) -> Optional[Pair]:
    """An APEI line's source key (the `<n>` of `{<n>}`, empty for BERT's) as `before` and its body after `[Hardware Error]: `
    as `after`; none for any other line, and for the machine check's own `mce: [Hardware Error]:` lines."""
    var at = find_from(text, _APEI_MARK, 0)
    if at < 0:
        return Optional[Pair]()
    var prefix = part(text, 0, at)
    if contains(prefix, "mce:"):
        return Optional[Pair]()
    var key = String()
    var brace = rfind_byte(prefix, UInt8(ord("{")))
    if brace >= 0 and prefix.endswith("}"):
        key = part(prefix, brace + 1, prefix.byte_length() - 1)
    return Optional[Pair](Pair(key^, trim(tail_from(text, at + String(_APEI_MARK).byte_length()))))


struct Group(Copyable, Movable):
    """One APEI error being read."""

    var key: String
    """Its source key."""
    var first: Int
    var severity: Optional[String]
    var section: Optional[String]
    var location: Optional[String]
    var device: Optional[String]
    var raws: List[String]
    var live: Bool
    """Whether it is still being read (not yet given as a finding)."""

    def __init__(out self, key: String, first: Int):
        self.key = key.copy()
        self.first = first
        self.severity = Optional[String]()
        self.section = Optional[String]()
        self.location = Optional[String]()
        self.device = Optional[String]()
        self.raws = List[String]()
        self.live = True


struct Groups(Movable):
    """The APEI errors open, one per source key."""

    var groups: List[Group]
    var place: Dict[String, Int]
    """Where the group of each source key is in `groups`."""

    def __init__(out self):
        self.groups = List[Group]()
        self.place = Dict[String, Int]()

    def _slot(self, key: String) -> Int:
        """Where the open group of `key` is, or -1."""
        var found = self.place.get(key)
        if found and self.groups[found.value()].live:
            return found.value()
        return -1

    def _is_open(self, key: String) -> Bool:
        return self._slot(key) >= 0

    def line(mut self, key: String, body: String, text: String, index: Int) -> Optional[Finding]:
        """Adds the line `text` (body `body`, of source `key`, at `index`) to its error; the error before of the same source
        when this line begins another."""
        var begins = body.startswith("Hardware error from APEI")
        if body.startswith("event severity:") and self._is_open(key):
            begins = begins or Bool(self.groups[self._slot(key)].severity)
        var done = Optional[Finding]()
        if begins and self._is_open(key):
            var old = self._slot(key)
            self.groups[old].live = False
            done = _apei_finding(self.groups[old])
        if not self._is_open(key):
            self.place[key] = len(self.groups)
            self.groups.append(Group(key, index))
        var slot = self._slot(key)
        var severity = strip_prefix(body, "event severity:")
        var section = strip_prefix(body, "section_type:")
        var location = strip_prefix(body, "DIMM location:")
        var device = strip_prefix(body, "device_id:")
        if severity:
            self.groups[slot].severity = Optional[String](lower_ascii(trim(severity.value())))
            self.groups[slot].raws.append(text.copy())
        elif section:
            if not self.groups[slot].section:
                self.groups[slot].section = Optional[String](trim(section.value()))
            self.groups[slot].raws.append(text.copy())
        elif location:
            if not self.groups[slot].location:
                self.groups[slot].location = Optional[String](trim(location.value()))
            self.groups[slot].raws.append(text.copy())
        elif device and is_pci_address(trim(device.value())):
            if not self.groups[slot].device:
                self.groups[slot].device = Optional[String](trim(device.value()))
            self.groups[slot].raws.append(text.copy())
        return done^

    def finish(self) -> List[Finding]:
        """The errors still open, at the end of the lines."""
        var out = List[Finding]()
        for i in range(len(self.groups)):
            if self.groups[i].live:
                var finding = _apei_finding(self.groups[i])
                if finding:
                    out.append(finding.take())
        return out^


def _apei_finding(group: Group) -> Optional[Finding]:
    """The record of one APEI error; none when it has no `event severity:` line, which every error of the firmware's error
    format has."""
    if not group.severity:
        return Optional[Finding]()
    var severity = group.severity.value().copy()
    var critical = severity == "fatal" or severity == "recoverable"
    var section = String()
    if group.section:
        section = group.section.value().copy()
    var lower = lower_ascii(section)
    var via = String("APEI")
    if group.key.byte_length() == 0:
        via = String("BERT")
    var component = _BOARD
    var subject = String("board")
    if contains(lower, "memory"):
        component = _MEMORY
        subject = String("memory")
        if group.location:
            subject = group.location.value().copy()
    elif contains(lower, "pcie"):
        component = _PCIE
        subject = String("pcie")
        if group.device:
            subject = group.device.value().copy()
    elif contains(lower, "processor"):
        component = _CPU
        subject = String("CPU")
    var code: String
    var what: String
    if component == _MEMORY:
        if critical:
            code = "memory_uncorrectable"
            what = "Uncorrectable memory error"
        else:
            code = "memory_corrected"
            what = "Corrected memory error"
    elif component == _PCIE:
        if critical and severity == "fatal":
            code = "pcie_fatal"
            what = "Fatal PCIe error"
        elif critical:
            code = "pcie_uncorrected"
            what = "Uncorrected PCIe error"
        else:
            code = "pcie_corrected"
            what = "Corrected PCIe error"
    elif component == _CPU:
        if critical:
            code = "cpu_machine_check"
            what = "Uncorrected processor error"
        else:
            code = "cpu_corrected"
            what = "Corrected processor error"
    else:
        if critical:
            code = "hardware_error"
            what = "Uncorrected hardware error"
        else:
            code = "hardware_corrected"
            what = "Corrected hardware error"
    var message: String
    if component == _BOARD and section.byte_length() != 0:
        message = what + " (" + section + ") (" + via + ")"
    elif component == _BOARD:
        message = what + " (" + via + ")"
    else:
        message = what + " on " + subject + " (" + via + ")"
    var level = _INFO
    if critical:
        level = _CRITICAL
    var finding = Finding(component, subject, level, code, message)
    finding.first = group.first
    finding.of_previous_boot = group.key.byte_length() == 0
    var raw = String()
    for i in range(len(group.raws)):
        if i > 0:
            raw += " | "
        raw += group.raws[i]
    finding.raw = raw^
    return Optional[Finding](finding^)


def _amd_decoded(key: String, body: String) -> Optional[Finding]:
    """What a line of AMD's machine check decoder says (`[Hardware Error]: Corrected error, no action required.`,
    `[Hardware Error]: Uncorrected, ...`), which has no `{<n>}` and is not the firmware's error format; none for any other
    line."""
    if key.byte_length() != 0:
        return Optional[Finding]()
    if body.startswith("Corrected error"):
        return Optional[Finding](
            Finding(_CPU, "CPU", _INFO, "cpu_corrected", "Corrected machine check error (MCE decoder)")
        )
    if body.startswith("Uncorrected"):
        return Optional[Finding](
            Finding(_CPU, "CPU", _CRITICAL, "cpu_machine_check", "Uncorrected machine check error (MCE decoder)")
        )
    return Optional[Finding]()
