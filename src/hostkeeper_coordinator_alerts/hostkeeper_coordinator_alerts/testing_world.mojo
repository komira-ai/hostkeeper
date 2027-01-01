# =============================================================================
# testing_world.mojo -- a coordinator's parts that the alerts read, over the fake backend: the tests of the facts, the list of host
# health and the journal are written with it.
# =============================================================================
#
# The helpers of crates/hostkeeper-coordinator/src/log_records_tests.rs (`coordinator`, `Faulty`, `NOW`, `host`) and the parts of the
# `Coordinator` the alerts of host health read: the time (`Core`), the hardware event log (`Faulty`: a log in memory whose reads and
# writes fail while a test says so), the last health of each host (`HealthReports`), what each host said of its services
# (`ServiceReports`, `MemoryUnhealthy`) and the fleet whose nodes say when each host was last heard. No production module imports
# this one.
#
# Differences from the Rust: the alerts of host health are derived here as the whole `derive` derives them (the log's and the
# services', by subject, with the likely causes joined): the observation that also derives the halts, the silent hosts and the rest,
# and the book that says when each alert was first observed, are observe.mojo's; `listed` takes the second the observation is made at for
# the first-observed time of each alert.
# =============================================================================

from hostkeeper_coordinator_store.ops_state import OpsState

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node
from hostkeeper_proto.operator import Alert as ProtoAlert
from hostkeeper_wire import HostId, Platform

from hostkeeper_coordinator_groups.service_health import MemoryUnhealthy, ServiceReports
from hostkeeper_coordinator_groups.testing import FakeEnrolled, GroupsRig

from hostkeeper_coordinator_alerts.alerts import Alert, At, Observed, alert_proto, sorted_alerts
from hostkeeper_coordinator_alerts.cause import link
from hostkeeper_coordinator_alerts.hardware_log import LogFailure
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.host_health import HealthReports
from hostkeeper_coordinator_alerts.log_alerts import HealthFacts, derive as derive_log, health_facts, stamp_last_seen
from hostkeeper_coordinator_alerts.log_records import write_own_records
from hostkeeper_coordinator_alerts.service_alerts import derive as derive_services
from hostkeeper_coordinator_alerts.testing_hardware import Faulty
from hostkeeper_coordinator_alerts.thresholds import Thresholds

comptime NOW: UInt64 = 1_800_000_000
"""The time the coordinators of these tests read to start with."""


struct World(Movable):
    """A coordinator's time, hardware event log, last healths, services and fleet."""

    var rig: GroupsRig
    var log: Faulty
    var reports: HealthReports
    var services: ServiceReports
    var unhealthy: MemoryUnhealthy
    var fleet: Fleet

    def __init__(out self) raises:
        """A coordinator whose Unix time reads `NOW`, over a log that fails when a test says so, that has heard nobody."""
        self.rig = GroupsRig()
        self.rig.unix.set(NOW)
        self.log = Faulty()
        self.reports = HealthReports()
        self.services = ServiceReports()
        self.unhealthy = MemoryUnhealthy()
        self.fleet = Fleet(0, QUIET_START)

    def unix(self, at: UInt64):
        """Moves the wall clock to `at`."""
        self.rig.unix.set(at)

    def hear(mut self, name: String, seen: Int) raises:
        """The fleet has heard the daemon `name`, as a Linux host, at `seen` seconds on the coordinator's clock."""
        self.fleet.note_node(HostId.parse(name), Node("daemon", Platform.LINUX_X86_64, seen))

    def write(self, name: String, var records: List[Record]) raises:
        """Writes `records` to the log of `name` as the coordinator's own records, stamped with the host and the time now."""
        write_own_records(self.rig.c.core, FakeEnrolled(), self.log, HostId.parse(name), records)

    def facts(self, heard: List[String]) raises -> HealthFacts:
        """The facts of host health for the hosts `heard`."""
        var ids = List[HostId]()
        for i in range(len(heard)):
            ids.append(HostId.parse(heard[i]))
        return health_facts(self.reports, self.services, self.unhealthy, FakeEnrolled(), self.log, False, ids)

    def heard(self) -> List[String]:
        """The hosts the fleet has heard."""
        var out = List[String]()
        var ids = self.fleet.node_ids()
        for i in range(len(ids)):
            out.append(ids[i].as_str())
        return out^

    def alerts(self, now: Int, unix: UInt64) raises -> List[Alert]:
        """The alerts of host health at `now` seconds on the coordinator's clock and `unix` on the wall clock, by subject, each
        stamped with when its host was last heard."""
        var at = At(now, unix)
        var facts = self.facts(self.heard())
        var ops = self.rig.c.core.ops.state()
        var thresholds = Thresholds()
        var found = derive_log(ops, facts, at)
        found.extend(derive_services(ops, facts, at, thresholds))
        var sorted = sorted_alerts(found^)
        link(sorted, facts, thresholds.cause_window_secs)
        stamp_last_seen(sorted, self.fleet, at)
        return sorted^

    def listed(self, now: Int, unix: UInt64) raises -> List[ProtoAlert]:
        """What `Alerts.List` would answer of host health: `alerts`, first observed at `unix`."""
        var found = self.alerts(now, unix)
        var out = List[ProtoAlert]()
        for i in range(len(found)):
            out.append(alert_proto(Observed(found[i].copy(), unix)))
        return out^
