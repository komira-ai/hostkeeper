# =============================================================================
# boot_id.mojo -- the boot id of the last start pass: whether the host booted since, and the durable write of the new one.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/boot.rs `boot_changed`, `commit_boot` and `commit_boot_stopping` (lines 114-170).
#
# Deviations from the Rust:
#   * `commit_boot_stopping` takes a `WriteGate` (`files`) where Rust takes the closure `&dyn Fn(WriteStep) -> bool`.
#   * The clock is the generic `StepClock` parameter, where Rust has `&dyn Clock`.
#   * Komira has no `fsync` of a file: the data is flushed with `fdatasync` (`_sys.sync_fd`), then the file is renamed and
#     the directory synced as Rust does.
#   * `BOOT_ID_FILE` is defined by `boot_types` (the Rust `boot::BOOT_ID_FILE`), and imported here.
# =============================================================================

from hostkeeper_steps._sys import IoError, fsync_dir, join, read_text, rename, unlink_if_there
from hostkeeper_steps._text import trim
from hostkeeper_steps.clock import StepClock

from hostkeeper_daemon._sys import create_new_private, sync_fd, write_all_fd
from hostkeeper_daemon.boot_types import BOOT_ID_FILE
from hostkeeper_daemon.files import WriteGate, WriteStep, crossed


def boot_changed[C: StepClock](state_dir: String, clock: C) -> Bool:
    """Whether the host may have booted since the last start pass wrote the boot id: the id in `BOOT_ID_FILE` is not the clock's.
    A missing or unreadable file counts as a boot, and so does a clock whose boot id cannot be read: an unknown boot is never
    the same boot."""
    var before: String
    try:
        before = read_text(join(state_dir, BOOT_ID_FILE))
    except:
        return True
    var now: String
    try:
        now = clock.boot_id().as_str()
    except:
        return True
    return trim(before) != now


def commit_boot[C: StepClock](state_dir: String, clock: C) raises IoError:
    """Writes the clock's boot id, once the start pass has read every record under it: a temporary file made new (never through a
    link left at its name), its data synced, a rename, a directory sync. A boot id that cannot be read is an error and nothing is
    written: the old id stays, so the next start too reads the records as after a boot."""
    commit_boot_stopping(state_dir, clock, WriteGate.never())


def commit_boot_stopping[C: StepClock](state_dir: String, clock: C, gate: WriteGate) raises IoError:
    """`commit_boot`, stopped where `gate` says, as a crash would: the seam of the tests of a daemon killed while it writes the
    boot id."""
    var id: String
    try:
        id = clock.boot_id().as_str()
    except e:
        raise IoError.other(String(e))
    var tmp = join(state_dir, String(BOOT_ID_FILE) + ".tmp")
    # A stale one goes; one that cannot go makes the create below fail.
    try:
        _ = unlink_if_there(tmp)
    except:
        pass
    var fd = create_new_private(tmp)
    write_all_fd(fd, id.as_bytes())
    sync_fd(fd)
    _ = fd^
    crossed(gate, WriteStep.BEFORE_RENAME)
    rename(tmp, join(state_dir, BOOT_ID_FILE))
    fsync_dir(state_dir)
    crossed(gate, WriteStep.AFTER_RENAME)
