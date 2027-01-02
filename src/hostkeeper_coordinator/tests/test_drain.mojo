# =============================================================================
# test_drain.mojo -- the stop's order and its failures, over a stand-in for what the stop drives.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/config_stop_tests.rs. The stand-in (`_Fake`) records each call the stop makes and answers from values the
# test sets; the stop is stepped on explicit seconds, so nothing here reads a clock or waits.
#
#   the_stop_drains_stops_accepting_and_waits_for_the_last_connection                 -> same name, with `test_`
#   a_failed_stop_signal_ends_the_start_with_its_error_at_once                        -> test_a_listener_that_failed_before_the_signal_ends_the_start_at_once_whatever_the_delay
#   the_delay_follows_the_drain_with_the_listeners_serving                            -> same name, with `test_`
#   listeners_that_fail_before_or_during_the_stop_end_it_with_their_error             -> same name, with `test_`
#
# and, of this port: the console drain gives up after `DRAIN_GRACE_SECS`, the ssh drain begins once and is not asked again when it is over, the order of
# every phase, the delay counting from the signal.
#
# Differences from the Rust, stated:
#
# - The Rust test of a failed stop signal (an `io::Error` from the signal handler, ended at once with an hour's delay, the listeners not told to
#   stop) has no counterpart: the Mojo stop source cannot fail. Its other assertions (an error ends the stop at once, the delay is not waited, the
#   listeners are not told to stop) are asserted for the error the stop has, a listener's, given before the signal with an hour's delay.
# - The Rust tests poll futures on a paused tokio clock; these call `step` with the seconds a test names.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator.drain import DRAIN_GRACE_SECS, Drain, Stopping


struct _Fake(Stopping):
    """Records the calls of the stop in order, and answers from the fields a test sets."""

    var calls: List[String]
    var open: Int
    var console_done: Bool
    var ssh_done: Bool
    var ssh_began: Int
    var draining: Bool
    var failure: Optional[String]
    var fail_once_draining: Optional[String]

    def __init__(out self):
        self.calls = List[String]()
        self.open = 0
        self.console_done = True
        self.ssh_done = True
        self.ssh_began = 0
        self.draining = False
        self.failure = Optional[String]()
        self.fail_once_draining = Optional[String]()

    def drain(mut self):
        self.calls.append("drain")
        self.draining = True

    def stop_accepting(mut self):
        self.calls.append("stop_accepting")

    def stop_waits(mut self):
        self.calls.append("stop_waits")

    def console_drained(mut self) -> Bool:
        self.calls.append("console_drained")
        return self.console_done

    def ssh_drained(mut self) -> Bool:
        self.calls.append("ssh_drained")
        if self.ssh_began == 0:
            self.ssh_began = 1
        return self.ssh_done

    def open_connections(self) -> Int:
        return self.open

    def serving_failed(self) -> Optional[String]:
        if self.failure:
            return self.failure.copy()
        if self.draining and self.fail_once_draining:
            return self.fail_once_draining.copy()
        return Optional[String]()


def _calls(drain: Drain[_Fake]) -> String:
    """The calls the stop has made, `,` between them."""
    var out = String()
    for i in range(len(drain.stopping.calls)):
        if i > 0:
            out += ","
        out += drain.stopping.calls[i]
    return out^


def _count(drain: Drain[_Fake], call: String) -> Int:
    var count = 0
    for i in range(len(drain.stopping.calls)):
        if drain.stopping.calls[i] == call:
            count += 1
    return count


def _why(mut drain: Drain[_Fake], now: UInt64) raises -> String:
    """The text of the error `step` raises at `now`; an error when it raises none."""
    try:
        _ = drain.step(now)
    except e:
        return e.text.copy()
    raise Error("the step raised nothing")


# Catches: a stop that returns before the connections it waits for have ended, one that never tells the listeners to stop, and one that forgets to drain
# the health listener first.
def test_the_stop_drains_stops_accepting_and_waits_for_the_last_connection() raises:
    """Proves: with no connection open, after the signal the stop drains the health listener, stops accepting, answers the waits, drains the console and
    the tunnels, looks at the connections and is over, in that order; with one connection open it is still not over after all of that, and is over
    on the step after that connection ended."""
    var drain = Drain(_Fake(), 0)
    drain.signalled(10)
    assert_true(drain.step(10))
    assert_equal(
        _calls(drain), "drain,stop_accepting,stop_waits,console_drained,ssh_drained"
    )
    assert_true(drain.step(11))
    assert_equal(_count(drain, "stop_accepting"), 1)

    var held = Drain(_Fake(), 0)
    held.stopping.open = 1
    held.signalled(10)
    assert_false(held.step(10))
    assert_true(held.stopping.draining)
    assert_equal(
        _calls(held), "drain,stop_accepting,stop_waits,console_drained,ssh_drained"
    )
    assert_false(held.step(11), "returned with a connection open")
    assert_false(held.step(500), "returned with a connection open")
    held.stopping.open = 0
    assert_true(held.step(501))
    assert_equal(_count(held, "stop_accepting"), 1)
    assert_equal(_count(held, "stop_waits"), 1)


# Catches: a stop that starts before the signal, or one that drains twice when the signal is given again.
def test_nothing_is_driven_before_the_signal_and_a_second_signal_changes_nothing() raises:
    """Proves: stepping before the signal calls nothing and is not over; the signal drains once at the second it came; a second `signalled` does not
    drain again nor move the time the delay counts from."""
    var drain = Drain(_Fake(), 5)
    assert_false(drain.is_signalled())
    assert_false(drain.step(1000))
    assert_equal(_calls(drain), "")
    drain.signalled(2000)
    assert_true(drain.is_signalled())
    drain.signalled(3000)
    assert_equal(_calls(drain), "drain")
    assert_false(drain.step(2004))
    assert_true(drain.step(2005))


# Catches: a stop that hears a broken listener but goes on to wait out the delay, drain and stop accepting, or one that holds the process for the delay
# before it says so.
def test_a_listener_that_failed_before_the_signal_ends_the_start_at_once_whatever_the_delay() raises:
    """Proves: a listener that failed before any signal ends the start with its reason as the error at the first step, with an hour's delay: the
    health listener is not drained and the listeners are not told to stop; the error is an io `StartError`, whose text is the reason."""
    var drain = Drain(_Fake(), 3600)
    drain.stopping.failure = Optional[String]("no listener left")
    assert_equal(_why(drain, 0), "no listener left")
    assert_equal(_calls(drain), "")
    assert_false(drain.stopping.draining)

    var signalled = Drain(_Fake(), 3600)
    signalled.signalled(0)
    signalled.stopping.failure = Optional[String]("bound twice")
    assert_equal(_why(signalled, 0), "bound twice")
    assert_equal(_calls(signalled), "drain")


# Catches: a delay that stops accepting at the signal, one that comes before the drain, a delay that is counted from the start and not from the signal,
# and a listener failure in the delay that the stop sleeps through.
def test_the_delay_follows_the_drain_with_the_listeners_serving() raises:
    """Proves: after a good signal with an hour's delay the coordinator drains at once, the listeners are not told to stop until an hour after the
    signal (not an hour after the start), and the stop is pending; a listener that fails during the delay ends the stop with its error."""
    var failing = Drain(_Fake(), 3600)
    failing.stopping.fail_once_draining = Optional[String]("failed in the delay")
    failing.signalled(100)
    assert_true(failing.stopping.draining)
    assert_equal(_why(failing, 100), "failed in the delay")
    assert_equal(_calls(failing), "drain")

    var waiting = Drain(_Fake(), 3600)
    assert_false(waiting.step(5000))
    waiting.signalled(6000)
    assert_false(waiting.step(6000))
    assert_true(waiting.stopping.draining, "drained at the signal")
    assert_equal(_calls(waiting), "drain")
    assert_false(waiting.step(6000 + 3599))
    assert_equal(_calls(waiting), "drain", "the listeners accept through the delay")
    assert_true(waiting.step(6000 + 3600))
    assert_equal(_count(waiting, "stop_accepting"), 1)


# Catches: a listener's failure swallowed by the stop, so the process keeps running with no listener, or exits 0.
def test_listeners_that_fail_before_or_during_the_stop_end_it_with_their_error() raises:
    """Proves: a listener that fails before the signal ends the start with its error and the health listener is not drained; one that fails while the
    stop waits for a connection ends it with its error too, rather than the wait going on for ever."""
    var before = Drain(_Fake(), 0)
    before.stopping.failure = Optional[String]("bound twice")
    assert_equal(_why(before, 0), "bound twice")
    assert_false(before.stopping.draining)

    var during = Drain(_Fake(), 0)
    during.stopping.open = 1
    during.signalled(0)
    assert_false(during.step(0))
    assert_equal(_count(during, "stop_accepting"), 1)
    during.stopping.failure = Optional[String]("failed while stopping")
    assert_equal(_why(during, 1), "failed while stopping")


# Catches: a console drain that holds the stop for ever with a stream that will not end, or one that gives up before the grace has passed.
def test_the_console_drain_gives_up_after_the_grace_and_the_stop_goes_on() raises:
    """Proves: while the console says streams are left the stop asks again on every step and goes no further until `DRAIN_GRACE_SECS` after it began
    accepting no more; then it goes on to the tunnels and to the connections without the console's answer."""
    assert_equal(DRAIN_GRACE_SECS, UInt64(40))
    var drain = Drain(_Fake(), 10)
    drain.stopping.console_done = False
    drain.signalled(100)
    assert_false(drain.step(109))
    assert_equal(_count(drain, "console_drained"), 0)
    assert_false(drain.step(110))
    assert_equal(_count(drain, "stop_accepting"), 1)
    assert_equal(_count(drain, "console_drained"), 1)
    assert_equal(_count(drain, "ssh_drained"), 0)
    assert_false(drain.step(120))
    assert_false(drain.step(149))
    assert_equal(_count(drain, "console_drained"), 3)
    assert_equal(_count(drain, "ssh_drained"), 0)
    assert_true(drain.step(150))
    assert_equal(_count(drain, "console_drained"), 4)
    assert_equal(_count(drain, "ssh_drained"), 1)
    assert_equal(_count(drain, "stop_accepting"), 1)


# Catches: a stop that waits out the grace when the console has already drained.
def test_a_console_that_drains_in_time_is_not_waited_for_after_it_is_done() raises:
    """Proves: the console's streams ending before the grace is over lets the stop go on at that step, and it is not asked again."""
    var drain = Drain(_Fake(), 0)
    drain.stopping.console_done = False
    drain.signalled(0)
    assert_false(drain.step(0))
    assert_false(drain.step(5))
    drain.stopping.console_done = True
    assert_true(drain.step(6))
    assert_equal(_count(drain, "console_drained"), 3)
    assert_equal(_count(drain, "ssh_drained"), 1)


# Catches: a tunnel drain begun again at every look, which restarts its clock, or asked after it is over.
def test_the_ssh_drain_begins_once_and_is_asked_until_it_is_over() raises:
    """Proves: the tunnels are asked only after the console is done, on every step until they say they are over (the stand-in begins its drain on the
    first ask and counts it once); once they are over they are not asked again while the connections end, and nothing is asked when the stop is over."""
    var drain = Drain(_Fake(), 0)
    drain.stopping.ssh_done = False
    drain.stopping.open = 2
    drain.signalled(0)
    assert_false(drain.step(0))
    assert_false(drain.step(100))
    assert_false(drain.step(1000))
    assert_equal(_count(drain, "ssh_drained"), 3)
    assert_equal(drain.stopping.ssh_began, 1)
    assert_equal(_count(drain, "console_drained"), 1)
    drain.stopping.ssh_done = True
    assert_false(drain.step(1001), "the connections are still open")
    assert_equal(_count(drain, "ssh_drained"), 4)
    drain.stopping.open = 0
    assert_true(drain.step(1002))
    assert_equal(_count(drain, "ssh_drained"), 4)
    assert_true(drain.step(1003))
    assert_equal(_count(drain, "ssh_drained"), 4)
    assert_equal(drain.stopping.ssh_began, 1)
    assert_equal(_count(drain, "drain"), 1)


# Catches: a stop whose waits are answered after the console, so a held call keeps a connection open through the grace.
def test_the_order_of_the_stop_is_drain_accept_waits_console_ssh() raises:
    """Proves: the calls of a whole stop are, in order, the drain, stop accepting, the waits, the console, the tunnels."""
    var drain = Drain(_Fake(), 2)
    drain.signalled(0)
    assert_false(drain.step(1))
    assert_true(drain.step(2))
    assert_equal(_calls(drain), "drain,stop_accepting,stop_waits,console_drained,ssh_drained")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
