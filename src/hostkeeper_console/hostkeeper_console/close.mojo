# =============================================================================
# close.mojo -- why a console stream closed after its upgrade (section 12 of the console broker's design): the close code and the
# reason token of the WebSocket's close frame.
# =============================================================================
#
# The port of crates/hostkeeper-console/src/close.rs. A browser's WebSocket cannot read an HTTP status once the upgrade is
# answered, so every failure after it is one of these, and the same token is the cause of the session's `console_close` audit
# line. The codes are in the range RFC 6455 leaves to applications (4000 to 4999): 4001 to 4012 are the design's, 4013 is a BMC
# tool that could not be run or whose answer could not be read. A code is never renumbered or re-meant; a new cause takes a new
# code (the pages and the audit read them: the stored format).
# =============================================================================

from hostkeeper_console.bmc_types import BmcError


struct Close(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a console stream closed."""

    comptime DEVICE_UNREACHABLE = Close(0)
    """4001: the device did not answer at the host's address, or its stream ended."""
    comptime BMC_SOL_BUSY = Close(1)
    """4002: another holder has the BMC's Serial over LAN payload, or took it from this session."""
    comptime BMC_BUSY = Close(2)
    """4003: the BMC has no free session."""
    comptime BMC_AUTH_FAILED = Close(3)
    """4004: the BMC refused the coordinator's BMC credential."""
    comptime IDLE = Close(4)
    """4005: no byte crossed the stream either way for `--console-idle-s`."""
    comptime TOTAL_LIMIT = Close(5)
    """4006: the stream was open for `--console-total-s`."""
    comptime CLOSED_BY_OPERATOR = Close(6)
    """4007: an operator closed the session (`Console/Close`)."""
    comptime TOKEN_REVOKED = Close(7)
    """4008: the token of the operator who opened the session is gone, or the console operators file no longer names it; for a
    stream attached with a browser's session, also when that session ended (sign-out, expiry)."""
    comptime ADDRESS_MISMATCH = Close(8)
    """4009: the BMC at the host's address reports another MAC than the host's record."""
    comptime COORDINATOR_STOPPING = Close(9)
    """4010: the coordinator is stopping."""
    comptime MAC_SCREEN_SHARING_OFF = Close(10)
    """4011: the Mac refused the connection: Screen Sharing is off."""
    comptime MAC_UNREACHABLE_OR_ASLEEP = Close(11)
    """4012: the Mac did not answer: asleep, off, or not at its address."""
    comptime BMC_FAILED = Close(12)
    """4013: the BMC tool could not be run, or its answer could not be read."""

    var index: Int

    def __init__(out self, index: Int):
        self.index = index

    @staticmethod
    def all() -> List[Close]:
        """Every cause, in the order of its code."""
        var out = List[Close]()
        for i in range(13):
            out.append(Close(i))
        return out^

    @staticmethod
    def of_bmc(why: BmcError) -> Close:
        """The cause a BMC error closes a stream with."""
        if why.kind == BmcError.UNREACHABLE:
            return Close.DEVICE_UNREACHABLE
        if why.kind == BmcError.SOL_BUSY:
            return Close.BMC_SOL_BUSY
        if why.kind == BmcError.BUSY:
            return Close.BMC_BUSY
        if why.kind == BmcError.AUTH_FAILED:
            return Close.BMC_AUTH_FAILED
        if why.kind == BmcError.ADDRESS_MISMATCH:
            return Close.ADDRESS_MISMATCH
        return Close.BMC_FAILED

    def code(self) -> Int:
        """The close code of the WebSocket's close frame."""
        return 4001 + self.index

    def token(self) -> String:
        """The reason token of the close frame and the cause of the audit line."""
        if self.index == 0:
            return String("device_unreachable")
        if self.index == 1:
            return String("bmc_sol_busy")
        if self.index == 2:
            return String("bmc_busy")
        if self.index == 3:
            return String("bmc_auth_failed")
        if self.index == 4:
            return String("idle")
        if self.index == 5:
            return String("total_limit")
        if self.index == 6:
            return String("closed_by_operator")
        if self.index == 7:
            return String("token_revoked")
        if self.index == 8:
            return String("address_mismatch")
        if self.index == 9:
            return String("coordinator_stopping")
        if self.index == 10:
            return String("mac_screen_sharing_off")
        if self.index == 11:
            return String("mac_unreachable_or_asleep")
        return String("bmc_failed")

    def __eq__(self, other: Self) -> Bool:
        return self.index == other.index

    def __ne__(self, other: Self) -> Bool:
        return self.index != other.index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.token())
