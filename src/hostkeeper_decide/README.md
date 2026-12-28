# hostkeeper_decide

The decision of the update coordinator and its update plans, in Mojo: the port of the decision of
`crates/hostkeeper-coordinator`, in the order of the steps of
[the design page](../../docs/design/mojo-hostkeeper.md) (section 6.2, step H6). It is a pure package: it reads no
clock (a time is always an argument, a count of seconds since the coordinator started), opens no socket and reads
no file.

The package holds the plain-data model the decision and the update plans read, one module for each
part of the Rust coordinator, each module's header naming its Rust file:

- `ordered.mojo`: the ordered maps and sets (`SMap`, `SSet`) the model keeps its state in, which iterate as Rust's
  `BTreeMap` and `BTreeSet` do; `consts.mojo`: the spans of time, the feature names and the limits.
- `settings.mojo`, `plan.mojo`, `selector.mojo`, `services.mojo`: a service of the rollout file (`ServiceDef`,
  `Services`), its settings, its update plan (`Plan`, with the collapse of its stages over the eligible hosts) and the
  rollout file's TOML, read with komira's `toml` and refused as the Rust parser refuses it.
- `desired.mojo`, `assignment.mojo`, `marks.mojo`, `rollouts.mojo`: the desired state and its limits per role, the
  operator's assignments, holds, halts, exclusions, forces and versions marked bad, and where each plan stands
  (`Rollout`, with its `Pause`).
- `host.mojo`, `bake.mojo`, `defer.mojo`, `book.mojo`, `moves.mojo`, `picks_state.mojo`, `cluster.mojo`,
  `fleet.mojo`, `picks.mojo`: the fleet (`Fleet`), what it keeps of every host and service, with the effects of a
  heartbeat on the orders, the bakes and the deferrals, and the build picked for a host.
- `decide_types.mojo`, `consider.mojo`, `install_order.mojo`, `stage_types.mojo`, `failed_hosts.mojo`, `stages.mojo`,
  `orderable.mojo`, `live.mojo`, `queue.mojo`, `plan_memo.mojo`, `stage_gate.mojo`, `group_scope.mojo`,
  `halt_decide.mojo`, `decide.mojo`: the decision itself, in the order they import each other. What it says
  (`Gate`, `Skip`, `Why`, `Decision`), the rules before the plan (`consider`), the order of installs in a host
  group, the update plan over the eligible hosts (`View`), which rollouts are live and how services queue, the gate
  the plan puts on an order, the definitions of a host group's packages, the halt and `decide_in`, `decide_why` and
  `decide_marked`.
- `testing.mojo`: the builders the tests share, with `decide`, `decide_in`, `decide_why` and `decide_marked` over
  `native`; `_text.mojo`: Rust's `{:?}` of a name and the grammar of the short names, for this package alone.

## An example

The decision for a daemon of the recorded kbf service behind the desired version, and for one at it, asked 1000
seconds after the coordinator started (the builders are `hostkeeper_decide.testing`'s, which give every host a build
to install):

```mojo
from std.testing import assert_equal

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.testing import HostSpec, LEGACY, beat, desired, decide_why, fleet, id, kbf_services

var wants = SMap[Desired]()
wants.put(String(LEGACY), desired("2.0", 0, 0))

var behind = List[HostSpec]()
behind.append(HostSpec("d1", "daemon", beat("1.0")))
var why = decide_why(kbf_services(), wants, String(LEGACY), fleet(1000, behind), id("d1"), 1000)
assert_equal(String(why), "update 2.0")

var current = List[HostSpec]()
current.append(HostSpec("d2", "daemon", beat("2.0")))
why = decide_why(kbf_services(), wants, String(LEGACY), fleet(1000, current), id("d2"), 1000)
assert_equal(String(why), "skip up_to_date")
```

Reading the inputs the decision takes: a rollout file, whose `stages` key is the plan `Plan`'s `read` makes of the same
stages; a desired state from its JSON body, which names its `min_up` and takes the default `max_updating` it leaves out;
and the services of a host group, its listed packages first with the group's role and then a package leaving it, on no
role and offered last:

```mojo
from std.testing import assert_equal, assert_true

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.group_scope import GroupPolicy, GroupState, HostGroup, Leaving, group_services
from hostkeeper_decide.plan import Plan, RawStage
from hostkeeper_decide.services import Services
from hostkeeper_decide.settings import Canary, GroupName

var file = Services.parse('[[service]]\nname = "web"\nroles = ["daemon"]\nstages = [50, 100]\n')
var web = file.get("web").value().copy()
var stages = List[RawStage]()
stages.append(RawStage.of_percent(50))
stages.append(RawStage.of_percent(100))
assert_true(web.plan == Plan.read(Optional[List[RawStage]](stages^), Optional[Canary]()))

var want = Desired.parse('{"version": "2.0", "min_up": {"storage": 1, "frontend": 0}}')
assert_equal(String(want.version.as_str()), "2.0")
assert_equal(want.min_up.get("storage").value(), 1)

var packages = List[String]()
packages.append("web")
var leaving = List[Leaving]()
leaving.append(Leaving("old", UInt64(4)))
var group = group_services(GroupName.parse("rack-a"), HostGroup(packages^, GroupPolicy()), file, GroupState(), leaving)
assert_equal(len(group), 2)
assert_true(group.get("web").value().roles.contains("rack-a"))
assert_equal(group.get("web").value().priority, 1)
assert_equal(len(group.get("old").value().roles), 0)
assert_equal(group.get("old").value().priority, -4)
```

## Build files

`BUCK` builds the package with komira's `mojo_library` (komira is the git external cell `komira`, `.buckconfig`).
`buck2 build //src/hostkeeper_decide:hostkeeper_decide` runs every test of `tests/`, and makes the package only once
they all pass; the farm lane builds it as part of `//:mojo` (`docs/farm.md`). `coverage_held` holds the package's line
coverage at komira's 99%; branch coverage is not measured for this repository's packages.
