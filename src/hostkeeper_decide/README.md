# hostkeeper_decide

The decision of the update coordinator and its update plans, in Mojo: the port of the decision of
`crates/hostkeeper-coordinator`, in the order of the steps of
[the design page](../../docs/design/mojo-hostkeeper.md) (section 6.2, step H6). It is a pure package: it reads no
clock (a time is always an argument, a count of seconds since the coordinator started), opens no socket and reads
no file.

This part of the package holds the plain-data model the decision and the update plans read, one module for each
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
  `decide_marked`. The bodies of the decision's rules are placeholders (marked `# placeholder until the port`) until
  the port; the data types are whole.
- `testing.mojo`: the builders the tests share, with `decide`, `decide_in`, `decide_why` and `decide_marked` over
  `native`; `_text.mojo`: Rust's `{:?}` of a name and the grammar of the short names, for this package alone.

## Build files

`BUCK` builds the package with komira's `mojo_library` (komira is the git external cell `komira`, `.buckconfig`).
`buck2 build //src/hostkeeper_decide:hostkeeper_decide` runs every test of `tests/`, and makes the package only once
they all pass; the farm lane builds it as part of `//:mojo` (`docs/farm.md`). The package holds no `coverage_held` yet:
the tests of this part cover a few of its modules, and the file is added with the tests that bring the package to
komira's 99% of its lines.
