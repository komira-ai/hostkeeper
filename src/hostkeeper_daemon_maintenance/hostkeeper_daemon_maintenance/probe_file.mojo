# =============================================================================
# probe_file.mojo -- the file a Mac probe leaves for the next report.
# =============================================================================
#
# Ports `PROBE_FILE`, `MAX_PROBE_FILE_BYTES`, `read_probe` and `write_probe` of crates/hostkeeper-daemon/src/maintenance_hook/probe.rs
# (lines 52 to 54 and 294 to 316); the rest of probe.rs is `probe_kind`, the Mac's probe, which writes the file. On a Linux host no process writes it, so the report's probe is always absent there; the tests write it with `write_probe`.
#
# Deviations from the Rust:
#   * The decode error text is komira's decoder's, not prost's.
#   * `write_probe` writes through `hostkeeper_steps._sys.write_atomic` (the staging file is `<name>.tmp`, which is the Rust's
#     `with_extension("pb.tmp")` for this file's name), so the file and its directory are also flushed to disk.
# =============================================================================

from proto_codec import decode_proto, encode_proto

from hostkeeper_proto.agent_maintenance import MaintenanceProbe
from hostkeeper_steps._sys import IoError, read_file, write_atomic

comptime PROBE_FILE: String = "maintenance-probe.pb"
"""The file of the last probe, beside the run record: a `MaintenanceProbe`, encoded."""
comptime MAX_PROBE_FILE_BYTES: Int = 8 * 1024
"""The most bytes the probe file may hold: a probe at every bound is far less."""


def _split(path: String) -> Tuple[String, String]:
    """The directory of `path` (`.` when it names none) and its last part."""
    var cut = path.rfind("/").or_else(-1)
    if cut < 0:
        return (String("."), path)
    if cut == 0:
        return (String("/"), String(path[byte=1:]))
    return (String(path[byte=:cut]), String(path[byte = cut + 1 :]))


def write_probe(path: String, probe: MaintenanceProbe) raises IoError:
    """Writes `probe` to `path` whole: to a file beside it, then renamed over it."""
    var bytes: List[UInt8]
    try:
        bytes = encode_proto(probe)
    except e:
        raise IoError.other(String(e))
    var parts = _split(path)
    write_atomic(parts[0], parts[1], Span(bytes))


def read_probe(path: String) raises IoError -> MaintenanceProbe:
    """The probe `path` holds: at most `MAX_PROBE_FILE_BYTES`, a `MaintenanceProbe`."""
    var bytes = read_file(path)
    if len(bytes) > MAX_PROBE_FILE_BYTES:
        raise IoError.other(String(len(bytes)) + " bytes, more than " + String(MAX_PROBE_FILE_BYTES))
    try:
        return decode_proto[MaintenanceProbe](bytes^)
    except e:
        raise IoError.other(String(e))
