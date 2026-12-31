# =============================================================================
# health_bounds.mojo -- the bounds of a host's hardware health, and the cut of a text to one of them.
# =============================================================================
#
# The bounds of crates/hostkeeper-proto/src/health.rs that the daemon's health code keeps its records within (the bounds
# of `hostkeeper/agent/v1/host_health.proto`, field by field), and `cut` of crates/hostkeeper-daemon/src/health_state.rs.
#
# Deviations from the Rust:
#   * The constants are here, not in `hostkeeper_proto`: that package is generated from the `.proto` files alone. The
#     checks that refuse a message past a bound (`check_health`, `check_service`) are the heartbeat's and come with the
#     link (step H18).
#   * `cut` is here, beside the bounds it cuts to, so every reader of the package takes it from one module that holds no
#     state; Rust has it in `health_state`.
# =============================================================================

comptime MAX_HEALTH_BYTES: Int = 4096
"""The most bytes a `HostHealth` encodes to."""
comptime MAX_EVENTS: Int = 6
"""The most records of `events`."""
comptime MAX_SOURCES: Int = 12
"""The most entries of `sources`."""
comptime MAX_MEMORY_DEVICES: Int = 32
"""The most devices of `baseline.memory_devices`."""
comptime MAX_DISKS: Int = 16
"""The most disks of `baseline.disks`."""
comptime MAX_NICS: Int = 8
"""The most interfaces of `baseline.nics`."""
comptime MAX_FILESYSTEMS: Int = 8
"""The most entries of `filesystems`."""
comptime MAX_EVENT_ID: Int = 64
"""The most bytes of a record's `event_id` and of its `about`; a record's `event_id` is at least one byte."""
comptime MAX_SUBJECT: Int = 32
"""The most bytes of a record's `subject`."""
comptime MAX_SOURCE: Int = 16
"""The most bytes of a record's `source`, and of a source state's `source`."""
comptime MAX_CODE: Int = 32
"""The most bytes of a record's `code`."""
comptime MAX_MESSAGE: Int = 120
"""The most bytes of a record's `message`."""
comptime MAX_RAW: Int = 256
"""The most bytes of a record's `raw`."""
comptime MAX_BOOT_ID: Int = 64
"""The most bytes of `boot_id`."""
comptime MAX_LOCATOR: Int = 32
"""The most bytes of a memory device's `locator`."""
comptime MAX_SMT: Int = 16
"""The most bytes of `baseline.smt`."""
comptime MAX_DISK_NAME: Int = 32
"""The most bytes of a disk's `name`."""
comptime MAX_NIC_NAME: Int = 16
"""The most bytes of an interface's `name`."""
comptime MAX_SOURCE_REASON: Int = 64
"""The most bytes of a source state's `reason`."""
comptime MAX_MOUNT: Int = 32
"""The most bytes of a filesystem's `mount`."""


def cut(text: String, max: Int) -> String:
    """`text` cut to at most `max` bytes, at a character boundary (a cut that would split a character keeps less)."""
    var bytes = text.as_bytes()
    var end = min(len(bytes), max)
    # A byte 0b10xxxxxx continues a character: the cut moves back to the start of the character it is in.
    while end > 0 and end < len(bytes) and (bytes[end] & 0xC0) == 0x80:
        end -= 1
    return String(unsafe_from_utf8=bytes[:end])
