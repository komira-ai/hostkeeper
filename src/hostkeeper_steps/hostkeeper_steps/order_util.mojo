# =============================================================================
# order_util.mojo -- small helpers of the runner that read an order or a record and hold no state.
# =============================================================================
#
# The port of crates/hostkeeper-steps/src/order_util.rs (`PreviousHook` is in `order`, with the order it belongs to).
#
# Deviations from the Rust: `hook_of` gives the program and the arguments as a `PreviousHook` (a program and arguments, which
# is what they are), where Rust gives a pair of borrows; `path_str` checks a `String` is well-formed UTF-8 (a Mojo `String`
# may hold bytes that are not, when it was made from a path), where Rust turns a `Path`; `longest_step_unit` is an `Int`.
# =============================================================================

from hostkeeper_hook import Step

from hostkeeper_steps._text import is_utf8
from hostkeeper_steps.order import MAX_RETRY_SECS, PreviousHook, RunError, UpdateOrder
from hostkeeper_steps.record import HookSel, Record, unit_name


def wait_secs(asked: Optional[UInt64], default: UInt64) -> UInt64:
    """How long to wait: what the hook asked for, or `default`, never more than `MAX_RETRY_SECS`."""
    var secs = default
    if asked:
        secs = asked.value()
    if secs > MAX_RETRY_SECS:
        return MAX_RETRY_SECS
    return secs


def same_update(rec: Record, order: UpdateOrder) -> Bool:
    """Whether `rec` is the update `order` asks for: the same service, target, staged tree, tarball and previous tree."""
    if (
        rec.service != order.service
        or rec.target_version != order.target_version
        or rec.artifact_digest != order.staged.digest()
        or rec.tarball_digest != order.artifact_digest
    ):
        return False
    if order.previous:
        if not rec.previous_digest:
            return False
        return rec.previous_digest.value() == order.previous.value().digest()
    return not rec.previous_digest


def hook_of(order: UpdateOrder, sel: HookSel) -> PreviousHook:
    """The program and the leading arguments a step run from the release `sel` names: the order's own, or for the previous
    release its `PreviousHook` when the order has one."""
    if sel == HookSel.PREVIOUS and order.previous_hook:
        return order.previous_hook.value().copy()
    return PreviousHook(order.hook_binary, order.hook_args)


def path_str(path: String) raises RunError -> String:
    """`path` when it is text, a bad order when it is not."""
    if not is_utf8(path.as_bytes()):
        raise RunError.bad_order("a release path that is not UTF-8")
    return path.copy()


def longest_step_unit(service: String) -> Int:
    """The bytes of the longest unit a step of `service` can run in: the longest step name, the largest generation and the
    `.service` systemd adds."""
    var longest = 0
    for step in Step.all():
        var length = unit_name(service, step, ~UInt64(0)).byte_length()
        if length > longest:
            longest = length
    return longest + ".service".byte_length()
