# =============================================================================
# bmc_parse.mojo -- reading what `ipmitool` prints: the MAC, the power state and the boot flags, and what its standard error names.
# =============================================================================
#
# The functions of crates/hostkeeper-console/src/bmc.rs that read text: pure, and tested on the text the tool prints.
#
# Differences from the Rust: `lines`, `trim` and `split_whitespace` are those of ASCII text (`\n` or `\r\n` ends a line; a space,
# `\t`, `\v`, `\f` and `\r` are white space): what `ipmitool` prints is ASCII, and a byte above 127 is never white space here.
# =============================================================================

from hostkeeper_console.bmc_types import BmcError, BootDevice, BootFlags, BootRequest, PowerState
from hostkeeper_console.ipmi import ToolText


def _is_space(c: UInt8) -> Bool:
    return c == 32 or (c >= 9 and c <= 13)


def lines_of(text: String) -> List[String]:
    """The lines of `text`, as Rust's `str::lines`: split at `\\n`, one `\\r` before it dropped, no empty line after the last
    `\\n`."""
    var out = List[String]()
    var b = text.as_bytes()
    var start = 0
    for i in range(len(b)):
        if b[i] == 10:
            var end = i
            if end > start and b[end - 1] == 13:
                end -= 1
            out.append(String(text[byte=start:end]))
            start = i + 1
    if start < len(b):
        var end = len(b)
        if b[end - 1] == 13:
            end -= 1
        out.append(String(text[byte=start:end]))
    return out^


def trim(text: String) -> String:
    """`text` without the white space at either end."""
    var b = text.as_bytes()
    var start = 0
    var end = len(b)
    while start < end and _is_space(b[start]):
        start += 1
    while end > start and _is_space(b[end - 1]):
        end -= 1
    return String(text[byte=start:end])


def words_of(text: String) -> List[String]:
    """The words of `text`: the runs between white space."""
    var out = List[String]()
    var b = text.as_bytes()
    var start = -1
    for i in range(len(b) + 1):
        var space = i == len(b) or _is_space(b[i])
        if space and start >= 0:
            out.append(String(text[byte=start:i]))
            start = -1
        elif not space and start < 0:
            start = i
    return out^


def _hex_value(c: UInt8) -> Int:
    if c >= 48 and c <= 57:
        return Int(c) - 48
    if c >= 65 and c <= 70:
        return Int(c) - 55
    if c >= 97 and c <= 102:
        return Int(c) - 87
    return -1


def is_hex_byte(word: String) -> Bool:
    """Whether `word` is two hex digits."""
    var b = word.as_bytes()
    return len(b) == 2 and _hex_value(b[0]) >= 0 and _hex_value(b[1]) >= 0


def hex_byte(word: String) -> Int:
    """The value of the two hex digits `word`; a word that is not two hex digits is -1."""
    if not is_hex_byte(word):
        return -1
    var b = word.as_bytes()
    return _hex_value(b[0]) * 16 + _hex_value(b[1])


def hex_bytes_of_answer(answer: String) -> List[UInt8]:
    """The bytes of the lines of `answer` that are made only of two-digit hex words (and are not empty), in order."""
    var out = List[UInt8]()
    var lines = lines_of(answer)
    for i in range(len(lines)):
        var words = words_of(lines[i])
        if len(words) == 0:
            continue
        var all_hex = True
        for k in range(len(words)):
            if not is_hex_byte(words[k]):
                all_hex = False
        if all_hex:
            for k in range(len(words)):
                out.append(UInt8(hex_byte(words[k])))
    return out^


def parse_mac(answer: String) -> Optional[List[UInt8]]:
    """The six octets of a `MAC_READ` answer: the lines of two-digit hex bytes the tool prints, which are exactly the parameter's
    revision and six octets."""
    var bytes = hex_bytes_of_answer(answer)
    if len(bytes) != 7:
        return Optional[List[UInt8]]()
    var octets = List[UInt8]()
    for i in range(1, 7):
        octets.append(bytes[i])
    return Optional[List[UInt8]](octets^)


def parse_power_state(answer: String) -> Optional[PowerState]:
    """The state of a `POWER_STATUS` answer: `Chassis Power is on` or `off`, the first line that says one."""
    var lines = lines_of(answer)
    for i in range(len(lines)):
        var line = trim(lines[i])
        if line == "Chassis Power is on":
            return Optional[PowerState](PowerState.ON)
        if line == "Chassis Power is off":
            return Optional[PowerState](PowerState.OFF)
    return Optional[PowerState]()


def has_line(answer: String, wanted: String) -> Bool:
    """Whether a line of `answer`, trimmed, is `wanted`."""
    var lines = lines_of(answer)
    for i in range(len(lines)):
        if trim(lines[i]) == wanted:
            return True
    return False


def parse_boot_flags(answer: String) -> Optional[BootFlags]:
    """The flags of a `BOOT_FLAGS_READ` answer, from its `Boot parameter data:` line: the first byte's bit 7 says the flags are
    valid, bit 6 for every boot, bit 5 UEFI; bits 5 to 2 of the second are the device."""
    var prefix = String("Boot parameter data:")
    var found = Optional[String]()
    var lines = lines_of(answer)
    for i in range(len(lines)):
        var line = trim(lines[i])
        if line.startswith(prefix):
            found = Optional[String](trim(String(line[byte = len(prefix.as_bytes()) :])))
            break
    if not found:
        return Optional[BootFlags]()
    var data = found.take()
    var b = data.as_bytes()
    if len(b) < 4 or len(b) % 2 != 0:
        return Optional[BootFlags]()
    for i in range(len(b)):
        # Hex digits are ASCII: a multi-byte character is unread, and is never cut in two by the slices below.
        if b[i] >= 128:
            return Optional[BootFlags]()
    var first = hex_byte(String(data[byte=0:2]))
    var second = hex_byte(String(data[byte=2:4]))
    if first < 0 or second < 0:
        return Optional[BootFlags]()
    if (first & 0x80) == 0:
        return Optional[BootFlags](BootFlags())
    return Optional[BootFlags](
        BootFlags(BootDevice.of_selector((second >> 2) & 0x0F), (first & 0x40) != 0, (first & 0x20) != 0)
    )


def boot_device_command(request: BootRequest) -> String:
    """The `chassis bootdev` command of `request`: the options `persistent` and `efiboot` as asked, joined by `,`."""
    var options = String()
    if request.persistent:
        options += "persistent"
    if request.efi:
        if len(options.as_bytes()) > 0:
            options += ","
        options += "efiboot"
    var device = request.device.as_str()
    if len(options.as_bytes()) == 0:
        return String("chassis bootdev ", device)
    return String("chassis bootdev ", device, " options=", options)


def _lower(text: String) -> String:
    var out = List[UInt8]()
    var b = text.as_bytes()
    for i in range(len(b)):
        var c = b[i]
        if c >= 65 and c <= 90:
            c += 32
        out.append(c)
    return String(unsafe_from_utf8=Span(out))


def named(text: ToolText) -> Optional[BmcError]:
    """The error the tool's standard error names, if it names one: no free session (measured, section 17.3 of the console
    broker's design), or a credential the BMC refused (the texts of the RMCP+ handshake's refusals, which the tool prints with
    `-v`)."""
    var lower = _lower(text.as_str())
    if "insufficient resources for session" in lower:
        return Optional[BmcError](BmcError(BmcError.BUSY))
    if "unauthorized name" in lower or "hmac is invalid" in lower or "invalid integrity check value" in lower:
        return Optional[BmcError](BmcError(BmcError.AUTH_FAILED))
    return Optional[BmcError]()
