# The CI client: setting a service's desired version from its release job

A service ships through hostkeeper by one step at the end of its own release job: it tells the
coordinator the new version and its targets (the list, for each platform, of the artifacts a host
may install), then waits for the fleet to reach it.
That step is the reusable workflow `.github/workflows/set-desired.yml` of this repository. A
service calls it; it does not write the step itself.

The workflow does these steps, in this order (docs/design/two-programs.md, section 5). Steps 2, 3
and 6 run the checks of [Verify a release](verify-a-release.md) (steps 2, 3 and 6 there) on
`hk`, the command line of the coordinator ([docs/operator-cli.md](../operator-cli.md)), with `--format json`
added to the attestation check so that step 4 can read it; step 1 downloads with `curl` instead of
`gh release download`, and step 4 is a further check of the attested commit. The workflow lint
keeps steps 2 and 3 equal to the commands of that page, word for word, step 6 equal to its
`./hk --version` check and expected output, and the downloaded asset and tag equal to its
tables: a change to either file alone is refused.

First of all, before it downloads anything, the job checks `tailnet_tag`, the tag the join would
give the runner ([The tag and the ACL](#the-tag-and-the-acl)), and stops when it is not `tag:`
followed by a Tailscale tag name. The value is checked whether or not the job joins; the join is
the one step that reads it.

1. Download `hk-<hostkeeper_version>-linux-x86_64.tar.gz` of the pinned hostkeeper release, the
   tarball of `hk`, and its `SHA256SUMS`.
2. Check the downloaded files against `SHA256SUMS`.
3. Verify the attestation of the tarball: signed by `.github/workflows/artifacts.yml` of
   `komira-ai/hostkeeper` on a GitHub-hosted runner, for a build of `refs/heads/main` at the pinned
   `hostkeeper_commit`.
4. Compare the commit every verified attestation names as the build's source with the pinned
   `hostkeeper_commit`.
5. Unpack `hk` from the verified tarball.
6. Check that `hk --version` prints `hk <hostkeeper_version>+<the first 12 hex digits of hostkeeper_commit>`, exactly.
7. Only when `join_tailnet` is true: join the tailnet, so that the runner can reach the
   coordinator's private listener ([Reaching the coordinator](#reaching-the-coordinator)). This is
   the first step that uses an action, and it runs after every check above.
8. Write the coordinator's CA to a file, the one root hk trusts for the call.
9. Write the request of the set: the version and the targets ([Targets](#targets)). A caller
   whose targets are empty or are not one JSON object stops here, before any token exists.
10. Set the desired version: `hk releases set-desired`, as one command
    ([The calls](#the-calls)). hk asks the runner for a fresh OIDC token for `audience` and
    sends it to the coordinator in the request's header: no file holds it, no argument list and no
    other step's environment.
11. Only when the set failed: read the desired version the coordinator holds, `hk releases converge`
    (`Releases.Converge`, which takes the same token as the set), as one command
    ([The calls](#the-calls)). A set whose answer was lost (a coordinator replaced while the call
    was held, a connection cut after the write) can have been stored; step 13 compares what this
    step read with the version asked for.
12. Only when `wait` is true and the set succeeded, or the set failed and step 11 answered: wait for the fleet, `hk releases wait`,
    until the fleet has converged on the version, the service is halted, another version is set,
    or `max_polls` times 10 seconds have passed, in held calls of `Releases.WaitConverged` of at
    most 60 seconds each, each with a token of its own ([The calls](#the-calls)). The step's log
    shows what the wait waits on each time it changes. It also runs after a set refused with a
    token, or a read of another version, when step 11 answered; the coordinator then answers its
    first call at once with `superseded` (the desired version is not the one waited for), unless
    the version asked for is already desired, and the job still ends with the refusal or
    `not_stored`.
13. Whatever happened before it: write the job's outputs from what the calls left
    ([Outputs](#outputs)), and fail the job unless the reason is `converged` or `not_waited`.

**A failed verification means the version is not set.** Steps 1 to 4 run nothing of hostkeeper's,
no step before step 7 uses an action, and no step before step 10 can request a token: the workflow
lint (`cargo test -p xtask --test workflows`) refuses the file otherwise. A version is set only by a
program the job has proven was built from the commit you pinned.

The coordinator must answer `Releases.WaitConverged` for step 12: a coordinator of a release
before that method refuses the wait (`unimplemented`, read as `no_answer`) after the version is
set. Pin a `hostkeeper_version` your coordinator is at least as new as.

## Before it runs: the release must be installable

A host installs the version from the package repository its entry names, not from GitHub. The
order is:

1. the service's release workflow publishes the signed GitHub release and its packages;
2. the packages reach the repository the entries name
   ([package-repositories.md](package-repositories.md));
3. then this workflow sets the desired version.

A version set before the repository holds its package is not refused by the coordinator: the hosts
ordered to it fail to install it and retry until the repository has it. Call this workflow once
the packages are in the repository, not straight after the release is published.

## Calling it

A service calls it from a workflow of its own, once the repository holds the release's packages.
The whole workflow, for a service that sets each release with its targets, is the
template of [A service's caller](service-caller.md), with the checklist of what must be set up
before its first run. The workflow lint of this repository holds that template to the rules of
`hello-desired.yml`, so it always pins the CI client's current revision. Its calling job:

- grants `contents: read` and `id-token: write`, and nothing else;
- calls `komira-ai/hostkeeper/.github/workflows/set-desired.yml` pinned to a full commit, with
  its release as the comment, and passes that release and commit as `hostkeeper_version` and
  `hostkeeper_commit` ([Pinning hostkeeper](#pinning-hostkeeper));
- passes `service`, `version` and `targets`, optionally `host_group` ([Host groups](#host-groups)), the coordinator's address, CA and audience, `tailnet_tag`, and the join inputs `join_tailnet`
  (true when `HOSTKEEPER_TAILNET_CLIENT_ID` is set), `tailnet_client_id`, `tailnet_audience` and
  `tailnet_coordinator`, from the job that read the release and from repository variables.

`targets` is what the service's own command wrote from the release's files ([Targets](#targets)).
A host is ordered the entry of its own platform; a host of a platform the targets do not list is
ordered nothing, and shows the hold `no_package_for_platform`
([Holds and force](../operations/holds-and-force.md)): that is not a failed update. The package
digest and the release index are no longer inputs; a caller pinned to an older revision of the
client may still pass them ([Pinning hostkeeper](#pinning-hostkeeper)).

The calling job grants `id-token: write` and `contents: read`, and nothing else. The workflow
takes no secrets: the OIDC token is its only credential, and GitHub issues it to the job.

The coordinator must trust the calling repository, workflow file and branch as a publisher of the
service ([Trusted publishers](#trusted-publishers)), and its allow-list must accept the audience you
pass (design, section 5.1: a CI token sets the desired version only of the services whose trusted
publishers it matches).

## Trusted publishers

Which GitHub Actions runs may set a package's desired version is set per package, on the package's
page in the console (Packages, then the package, section Trusted publishers), or with
`hk services list-trusted-publishers`, `put-trusted-publisher` and `remove-trusted-publisher`.
An entry is:

| field | example | meaning |
|---|---|---|
| repository | `komira-ai/tierstore` | The token's `repository` claim. |
| workflow file | `.github/workflows/hostkeeper-desired.yml` | The workflow that started the run: the path of the token's `workflow_ref` claim. It is the calling workflow, not `set-desired.yml` (that one is the token's `job_workflow_ref`). |
| branch | `main` | The token's `ref` claim, `refs/heads/main`. Empty is `main`; a full ref such as `refs/tags/v1` is taken as it is. |
| environment | `production` | Optional. When the entry names one, the job must run in it. |

The coordinator authorises a call to set a package only when the token's claims match one entry of
that package: a token that matches no entry of any package is refused `unauthorized` (`publisher`),
before its id is spent; one that matches only the entries of other packages is refused `forbidden`
for this package. A put or a remove takes effect at once and writes the audit entry
`trusted_publisher_put` or `trusted_publisher_remove`. A package with no entry is set by no CI call.

The allow-list file still decides which tokens are checked at all: its `issuer`, `audience`,
`event_names`, `runner_environment` and `max_token_lifetime_secs` apply to every token, from the
first entry whose rules the token meets, so a repository added in the console passes an audience
the file already names. What the file says of the run itself (`repository_id`, `repository`,
`job_workflow_ref`, `refs`, `environments`, `services`, `host_groups`) is imported:

- A package that has no entries of its own in the coordinator's state is trusted as the file says:
  each entry of the file stands for one publisher of each service it names (the legacy service when
  it names none), for each of its `refs` and `environments`. An imported entry keeps what the file
  pinned: the repository's id, the `job_workflow_ref`s (the reusable workflow and its commit) the run
  must call, and the `host_groups` it may deploy to. It names no workflow file, so it trusts any
  workflow of the repository within those pins. Two file entries of one package that differ only in
  audience or pin are one publisher listing both pins.
- The first put or remove on a package writes the package's own list, starting from the entries
  the file stands for, and from then on the state's list wins: the file's entries for that package
  are no longer read, and a package whose list was emptied by removes stays empty, whatever the
  file says. Nothing is written at start, so an older release reads the state as it did.
- To tighten an imported entry, put the entry with the workflow file and remove the imported one.
  An entry made in the console has no `repository_id` pin (a renamed repository is matched by its
  new name), and no pin of the reusable workflow's commit.
- The file keeps working unchanged: a coordinator that never has a put or a remove on a package
  admits what it admitted before, entry for entry.

## The allow-list entry

The coordinator reads its allow-list at start from the file of `--oidc-config`, one
`[[remote_operator]]` table per entry (`crates/hostkeeper-oidc`, `config.rs`). The first entry
whose issuer, audience, event and runner rules admit a token checks it; which packages the token
may set is then decided by the packages' [trusted publishers](#trusted-publishers), which start as
the entries of this file (the services an entry names, the repository, the `job_workflow_ref`s, the
refs and environments it lists) until an operator changes a package's list.

**`job_workflow_ref` names `set-desired.yml`, not your workflow.** GitHub sets a job's
`job_workflow_ref` to the reusable workflow the job runs, so every caller's token names
`komira-ai/hostkeeper/.github/workflows/set-desired.yml@<the commit of your uses: line>`. The
entry cannot tell two workflows of one repository apart that call the same pin: it admits any
workflow of the repository that calls that pin from a ref in `refs`. In this repository the workflow
lint (`cargo test -p xtask --test workflows`, `callers.rs`) holds the callers to a fixed list, so a
new caller needs a reviewed change to the lint. Add the new commit to `job_workflow_ref`, and
restart the coordinator, before the change that moves the `uses:` pin runs, or the coordinator
refuses the token (`unauthorized`); keep the old commit listed while a run of the old pin may still
call (a re-run of an older run uses its old pin).

The entry for this repository's first caller, `hello-desired.yml`, the hello proof run
([docs/hello.md](../hello.md)):

```toml
[[remote_operator]]
issuer = "https://token.actions.githubusercontent.com"
audience = "hostkeeper-ci"
repository_id = "123456789"            # gh api repos/komira-ai/hostkeeper --jq .id
repository = "komira-ai/hostkeeper"
job_workflow_ref = [
  "komira-ai/hostkeeper/.github/workflows/set-desired.yml@2c767d1842a88edb7120073d2dff3b4bfccc834c",
]
refs = ["refs/heads/main"]
event_names = ["workflow_dispatch"]
runner_environment = "github-hosted"
services = ["hello"]
```

| key | value here | why |
|---|---|---|
| `audience` | `hostkeeper-ci` | The caller's `audience` input; the repository variable `HOSTKEEPER_CI_AUDIENCE` holds it for `hello-desired.yml`. |
| `repository_id` | the repository's number | It does not change when the repository is renamed or moved; `repository` is checked too when given. |
| `job_workflow_ref` | `set-desired.yml` at the pinned commit | The ref of the `uses:` line, as above. |
| `refs` | `refs/heads/main` | `hello-desired.yml` sets nothing from another branch: its jobs run only on main, and a token from another ref is refused here as well. |
| `event_names` | `workflow_dispatch` | `hello-desired.yml` runs by hand only. The default is `push` and `workflow_dispatch`; a `pull_request` event is refused in any entry. |
| `services` | `hello` | What a token of the entry may set. |
| `host_groups` | absent | Optional. The host groups a token of the entry may deploy to ([Host groups](#host-groups)). Absent: any group that lists the service. |

`release.yml` sets hostkeeper's own desired version through the client too, while the
repository variable `RELEASE_SETS_DESIRED` is `true` ([Deploying hostkeeper from GitHub
Actions](github-actions.md)). It pins the same revision of `set-desired.yml` as
`hello-desired.yml` (the workflow lint holds both callers to it), so the same entry covers it with
two changes: `event_names` adds `workflow_run` and `schedule`, the events `release.yml` runs on,
and `services` adds `hostkeeper`:

```toml
event_names = ["workflow_dispatch", "workflow_run", "schedule"]
services = ["hello", "hostkeeper"]
```

Adding or changing the entry is a change to the coordinator's configuration, made by its operator;
the coordinator reads the file when it starts, so restart it afterwards. Nothing in CI writes it.

## Host groups

A coordinator that holds host groups ([docs/operations/hostgroups.md](../operations/hostgroups.md))
keeps one desired version of a service for each group that lists it. The workflow's input
`host_group` names the group the version is set in and waited on. With it empty, as before the
input existed, the workflow names no group and the coordinator reads the call as one deployment to
each group that lists the service, each rolled by its own group's policy. A coordinator that holds
no host group takes the call as it always did. The coordinator has no built-in group, so no
`host_group` reaches every host: a name it does not hold (`all`, unless an operator made a group of that name) is refused
`unknown_host_group`, and a host in no group is ordered nothing by any call. Every group must list `hostkeeper`.

A non-empty `host_group` needs a coordinator that holds host groups and the `hk` of a hostkeeper
release that has `--host-group`: with `host_group` empty the workflow passes no `--host-group`
flag at all, since hk writes every flag it is given into the request and a coordinator older
than its client refuses a field it does not know ([the gateway](../gateway.md)), so an empty input
sends the bytes it sent before. Only a non-empty one sends the field, and an older coordinator
then refuses it.

### Limiting a token to host groups

An allow-list entry may name `host_groups`, the groups its token may deploy to. Each name is a host
group name (1 to 32 bytes of `a-z`, `0-9` and `-`, starting with a letter, not ending with `-`
and holding no `--`); the coordinator
refuses to start on a name that is not one, or is empty or only whitespace.

```toml
services = ["hello"]
host_groups = ["canary", "prod"]
```

- With `host_groups` absent, a token may deploy its `services` to any group that lists them.
- With it present, a token may deploy only to those groups. `host_groups = []` names no group, so
  the token deploys nowhere.
- A set that names a group outside the list is refused `forbidden`, before the coordinator looks
  at whether the group exists or lists the service, and nothing is written.
- A set that names no group is one deployment to each group the token may deploy to that lists the
  service, in name order, one audit entry for each. When no group lists the service it is refused
  `not_in_host_group`; when some group lists it but none is the token's, `forbidden`.
  `if_generation` with no group is refused `ambiguous_host_group` when more than one of those
  groups lists the service (the count is over the groups the token may deploy to).
- A token with `host_groups` that sets on a coordinator that holds no host group is refused
  `forbidden`: its deployments are limited to groups, and there are none. The frozen route
  `POST /v1/desired` follows the same rules, as the call that names no group.
- The wait and the reads are not limited: `Releases.Converge`, `Releases.WaitConverged` and
  `Releases.GetRelease` answer any admitted token, as before. The list limits deployments only.

### Promotion across groups

The coordinator has no promotion rule; the order of groups is the caller's. A caller that wants a
canary group first calls the workflow in one job with `host_group` set to the canary group and
`wait` true, so the job ends green only when that group converged, and calls it again in a second
job that `needs` the first, with the next group. Each call is its own deployment with its own
audit entry, and a version marked bad is bad in every group, so a build that fails its canary
group is held back from the next. A call with `wait` false, or a first job that failed, promotes
nothing.

This repository's own callers, `release.yml` and `hello-desired.yml`, and the template of
[A service's caller](service-caller.md) stay pinned to the revision of `set-desired.yml` they
call now, which declares no `host_group` input, so they pass none: their set is one deployment to
each group that lists the service. `hostkeeper` is listed in every group, so a release of
hostkeeper is one deployment per group, each rolled by its own group's policy. Chaining the groups
in order lands when that pin moves to a revision that has the input, and the callers pass
`hostkeeper_version` and `hostkeeper_commit` of a release whose hk has `--host-group`.

## Inputs

| input | type | required | default | meaning |
|---|---|---|---|---|
| `service` | string | yes |  | The service whose desired version is set, as the coordinator names it. |
| `version` | string | yes |  | The version of the service to set. |
| `targets` | string | no |  | The targets of the version: one JSON object keyed by platform (`linux-x86_64`, `linux-arm64`, `macos-arm64`), each value `{"entries": [...]}` in the order the service prefers, under 128 KiB, the most the runner passes in one environment value or argument ([Targets](#targets)). Needs a coordinator that takes `SetDesired` with targets. |
| `host_group` | string | no |  | The host group the version is set in and waited on, as the coordinator names it ([Host groups](#host-groups)). Empty: each group that lists the service (for a token whose allow-list entry names `host_groups`, each of those that lists it), the call sending no group, as before this input. A non-empty value needs a coordinator that holds host groups and the `hk` of a hostkeeper release that has `--host-group`. The coordinator has no built-in group: a name it does not hold, `all` included, is refused `unknown_host_group`. |
| `hostkeeper_version` | string | yes |  | The hostkeeper release whose command line, `hk`, makes the calls. With `join_tailnet`, its hk must have `hk tailnet-wait`: pin the release built from the commit of `set-desired.yml` you pin, as [Pinning hostkeeper](#pinning-hostkeeper) says. |
| `hostkeeper_commit` | string | yes |  | The commit of `komira-ai/hostkeeper` that release was built from, 40 lower-case hex digits. |
| `coordinator_url` | string | yes |  | The coordinator's private listener, as `https://<host>[:<port>]`. |
| `coordinator_ca` | string | yes |  | The PEM certificates of the CA the coordinator's certificate must chain to. No other root is trusted. |
| `audience` | string | yes |  | The audience of the OIDC token, as the coordinator's allow-list entry for the calling repository names it. |
| `wait` | boolean | no | `true` | Whether to wait for the fleet to converge on the version. |
| `max_polls` | number | no | `180` | How long to wait for the fleet, in tens of seconds, from 1 to 180: `hk releases wait` waits for at most this many times 10 seconds, in held calls of at most 60 seconds, so the default waits half an hour. A value above 180 (more than the coordinator's 1800 seconds of one held call) ends the job with the reason `invalid_wait`, after the version is set: hk refuses it with the coordinator's token. |
| `join_tailnet` | boolean | no | `false` | Whether to join the tailnet after the verification, so that a GitHub-hosted runner can reach a `coordinator_url` on it ([Reaching the coordinator](#reaching-the-coordinator)). |
| `tailnet_client_id` | string | no |  | The client ID of the tailnet's federated identity for the calling repository. Not a secret. Needed when `join_tailnet` is true. |
| `tailnet_audience` | string | no |  | The audience of that federated identity. Not a secret. Needed when `join_tailnet` is true. |
| `tailnet_coordinator` | string | no |  | Not read. The join used to `tailscale ping` it and failed the job when one ping went unanswered; the job now waits for the coordinator at `coordinator_url` instead ([Reaching the coordinator](#reaching-the-coordinator)). Kept so that a caller that passes it is not refused. |
| `tailnet_tag` | string | no | `tag:hk-ci` | The tag the join gives the runner's node: the tag the federated identity's trust credential issues ([The tag and the ACL](#the-tag-and-the-acl)). `tag:` followed by a lower-case letter, then lower-case letters, digits and `-`; one tag, not a list. Any other value, the empty one included, ends the job at its first step, whether or not it joins. |

## Outputs

| output | meaning |
|---|---|
| `desired_version` | The desired version the coordinator stored; empty when it stored none. |
| `converged` | `true` when the fleet converged on the version, `false` otherwise. |
| `reason` | Why the job ended where it did, one token: `converged`, `not_waited`, `halted`, `superseded`, `not_converged`, `not_stored` (the coordinator answered another version than the one asked for, or, after a set with no answer, holds another version or none), `no_answer`, `coordinator_older` (the coordinator is older than the hk that made the call), or the refusal token the coordinator gave (for example `held_bad`, `target_invalid`, `invalid_wait` or `too_many_waits`). Empty when a step before the set failed (a verification, the unpack, the CA or the request), so the set never ran. |

The last step writes them with one jq program, held in the workflow beside the step that runs it,
from the outcome of each call, the answer each wrote (`--response-file`) and the diagnostics the
set and the wait wrote to their own files, where hk prints a refusal as `refused: <token>`. A token is taken only
when it is 1 to 64 characters of `[a-z0-9_]`, and a version is written only when it is a version
(1 to 255 of `A-Za-z0-9._+-`, not starting with `-` or `.`): nothing else of a caller's input or of
an answer reaches the outputs. The first row that holds, in order:

| What the calls left | `reason` | `converged` | `desired_version` |
|---|---|---|---|
| the set did not run: a step before it failed | empty | `false` | empty |
| the set failed with `refused: <token>` | the token | `false` | empty: the version is not set |
| the set failed with `refused: coordinator_older`: hk got `invalid_request` and its call to the coordinator's `GET /v1/version` showed the coordinator older than hk | `coordinator_older` | `false` | empty: the version is not set |
| the set failed otherwise (no answer, an answer that is not the gateway's, a reason outside the grammar, cancelled) and the read of step 11 did not answer either | `no_answer` | `false` | empty: whether it is set is not known |
| the set failed otherwise and the read answered another version, or none | `not_stored` | `false` | the version the coordinator holds, when it is a version; else empty: the requested version is not set |
| the stored version differs from the requested one | `not_stored` | `false` | the stored one, when it is a version; else empty |
| `wait` is false | `not_waited` | `false` | the requested version |
| the wait failed with `refused: <token>` (`invalid_wait`, `too_many_waits`, ...) | the token | `false` | the requested version |
| the wait failed otherwise or was cancelled, or its outcome is absent, `WAIT_OUTCOME_UNSPECIFIED` or one this table does not name | `no_answer` | `false` | the requested version |
| outcome `WAIT_OUTCOME_CONVERGED`, `WAIT_OUTCOME_HALTED`, `WAIT_OUTCOME_SUPERSEDED` | `converged`, `halted`, `superseded` | `true` only for `converged` | the requested version |
| outcome `WAIT_OUTCOME_DEADLINE` | `not_converged` | `false` | the requested version |

A set that failed otherwise, whose read (step 11) answered the requested version as the desired
one, is not a failure: the coordinator holds the version, so the job goes on at the row `wait` is
false, as for a set the coordinator stored, and a wait that fails then says in its `::error::` line
that the set was not answered. The version is asked for in the host group `host_group` names; with
no `host_group`, `Releases.Converge` answers for every group that lists the service, and a read
that does not name the requested version is `not_stored`. A set refused with a token stays that
refusal whatever the read says.

The job succeeds only with `converged` or `not_waited`; otherwise the step prints one `::error::`
line that says whether the version is set, followed by the failed call's diagnostics, or, for a
wait that ran, the wait's: each table of what it waited on as it changed, and last what it still
waited on when it ended. A wait that ended `not_converged` after half an hour of a Mac stuck in
its update ends, for example:

```text
::error::the version 0.3.212 of tierstore is set; the wait ended with not_converged
hk: releases wait: tierstore 0.3.212 in mac-build: not converged after 1m00s of 30m00s:
  state: in progress
  mac-2 (mac-build): updating to 0.3.212, step verify (try 1), on 0.3.211, seen so since 2026-11-28T04:53:14Z
  the plan of mac-build waits: updating
hk: releases wait: tierstore 0.3.212 in mac-build: did not converge within 30m00s; it still waits on:
  state: in progress
  mac-2 (mac-build): updating to 0.3.212, step verify (try 1), on 0.3.211, seen so since 2026-11-28T04:53:14Z
  the plan of mac-build waits: updating
```

A host's line says its state: `updating to <version>` (with the step and its try), `failed (<reason>)` (with when the update started, by the host's clock), `excluded (<the operator's reason>)`, `silent since <its last heartbeat>`, `not ordered yet (<the rollout gate's reason>)`, or
`settling (<promotion_pending or baking>)`; and since when, the coordinator's time when it keeps
one, else `seen so since` the first answer of this wait that showed the host in that state. From a
coordinator before the listing, the table is each role's counts.

A host cordoned for repair (docs/design/host-health-alerts.md, section 6) is told no version until
an operator puts it back, so the convergence counts it nowhere and the wait does not wait on it: a
release whose other hosts reach the version ends `converged`. The convergence names it
(`convergence.inRepair` in the answer), and hk prints it under the state of each table, and on
stderr under a converged answer, so a green job still shows the host that has not got the version:

```text
hk: releases wait: tierstore 0.3.212 in mac-build: converged after 2m00s, but not on every host:
  in repair, not counted: mac-3
```

## Pinning hostkeeper

Pin three things, and change them together, in a reviewed pull request of the service:

- the `uses:` line, to the full commit of this repository whose `set-desired.yml` you call, with
  the release as its comment;
- `hostkeeper_version`, the release whose hk the job downloads: one that has the asset
  `hk-<version>-linux-x86_64.tar.gz` (a caller that pins an older revision of the workflow pins an
  older release, which has no such asset);
- `hostkeeper_commit`, the commit of `komira-ai/hostkeeper` that release was built from.

Why: the downloaded hk holds your OIDC token. A pin means a new hostkeeper release,
or a moved tag, cannot change what runs with that token until you change the pin. The commit is
what the attestation proves: the job refuses a release whose attestation names any other source
commit, so a release replaced after you pinned it is refused, not run.

A pin of an older revision of `set-desired.yml` keeps working as it did: it downloads its own
release's tarball and runs that release's `hostkeeper ci set-desired`, which polls
`Releases.Converge`. Keep such a pin's `hostkeeper_version` at a release that has that verb:
newer releases of the `hostkeeper` binary have no `ci` verb (`hostkeeper ci` is a usage error,
exit status 2), so an older revision given a newer `hostkeeper_version` fails without setting
anything; move to the current revision instead. The two ways differ for the coordinator's
allow-list only in the commit of `job_workflow_ref`; move the pin and that entry together, as
above.

## Reaching the coordinator

`coordinator_url` is the coordinator's private listener, the one CI's OIDC tokens are presented to.
It is bound to the private network, off the public one (design, section 4.3). The workflow runs on
a GitHub-hosted runner (`ubuntu-24.04`), which is not on that network, and no other kind of runner
is used. So without a way in, every call gets no answer and the job ends with `reason` set to
`no_answer`.

The way in is the tailnet. With `join_tailnet: true` the job joins the runner to it, after every
verification step and before the client runs:

- the step uses `tailscale/github-action`, pinned in `set-desired.yml` to a full commit, and the
  Tailscale tarball it installs is pinned by version and SHA-256;
- it authenticates with workload identity federation: the action asks GitHub for an OIDC token
  for the federated identity's audience and exchanges it with Tailscale. No auth key or OAuth
  secret exists, in this repository or in the caller's secrets;
- the node is ephemeral and pre-approved, tagged `tailnet_tag` (`tag:hk-ci` unless the caller
  passes another), and logged out when the job ends; Tailscale removes it soon after;
- the join does not ping anything. Once the CA is written, the step "Wait for the coordinator on
  the tailnet" runs the verified hk's `tailnet-wait`: it asks `GET /v1/version` at
  `coordinator_url`, the address the calls talk to, with no token, up to 6 times 10 seconds
  apart, until any HTTP answer comes. With none, it leaves the tailnet and joins it again
  (`tailscale down`, then `tailscale up`, each stopped after 2 minutes) and asks up to 6 times
  more. The job fails there only when neither round had an answer, or the rejoin failed; the step's
  log has one line per attempt with no answer and a last line that says how both rounds ended.
  The join passes `--operator=runner` to `tailscale up`, so that the runner's user may run those
  two commands without root.

Leave `join_tailnet` false when the coordinator's private listener is reachable from the runner
some other way; then the step is skipped and no action runs in the job.

### Calling it with the join

```yaml
    with:
      # ... the inputs of the template (service-caller.md), with coordinator_url naming the coordinator
      # by the name it has on the tailnet and in its certificate.
      join_tailnet: true
      tailnet_client_id: ${{ vars.HOSTKEEPER_TAILNET_CLIENT_ID }}
      tailnet_audience: ${{ vars.HOSTKEEPER_TAILNET_AUDIENCE }}
      # The tag the trust credential issues; tag:hk-ci when the variable is empty.
      tailnet_tag: ${{ vars.HOSTKEEPER_TAILNET_TAG || 'tag:hk-ci' }}
```

The client ID and the audience are not secrets (Tailscale shows both in its admin console), so
they are repository variables, not secrets. The coordinator's certificate must name the host
`coordinator_url` names, and its `--private-listen` must be the address the runner reaches on the
tailnet.

### The tag and the ACL

The runner's node carries one tag, `tailnet_tag`: whatever tag the trust credential of the
caller's federated identity issues ([The federation](#the-federation-set-up-once-by-a-tailnet-admin)).
Tailscale refuses the join when the job asks for a tag the credential does not issue. By default
it is `tag:hk-ci`, a tag of its own for the CI client. A tailnet whose CI already joins with a
credential of another tag, such as an organisation's credential whose nodes are `tag:ci`, passes
that tag instead (`tailnet_tag: tag:ci`) and needs no second credential. hostkeeper's own callers,
`release.yml` and `hello-desired.yml`, do that: each passes `tag:ci` from the repository variable
`HOSTKEEPER_TAILNET_TAG`, with no fallback, so the variable must be set
([The repository variables](github-actions.md#the-repository-variables)).

Whichever tag it is, the ACL must let it reach the coordinator's private listener. Tag the
coordinator's machine `tag:hk-coordinator`, and give the tailnet policy file this stanza, with the
port of `coordinator_url` (443 when the URL names none) and the job's tag in place of `tag:hk-ci`
(a tag already in the policy keeps its own `tagOwners` entry):

```jsonc
{
  "tagOwners": {
    "tag:hk-ci": ["autogroup:admin"],
    "tag:hk-coordinator": ["autogroup:admin"],
  },
  "grants": [
    // CI runners reach the coordinator's private listener, and nothing else.
    {"src": ["tag:hk-ci"], "dst": ["tag:hk-coordinator"], "ip": ["tcp:443"]},
  ],
  "tests": [
    {"src": "tag:hk-ci", "accept": ["tag:hk-coordinator:443"], "deny": ["tag:hk-coordinator:22"]},
  ],
}
```

The policy is default-deny only once the default allow-all grant (`{"src": ["*"], "dst": ["*"], "ip": ["*"]}`) is
removed: while it is there, the tag reaches every node. The `tests` entry makes Tailscale
refuse a policy edit under which the tag can reach the coordinator's SSH port or cannot reach the
listener. The heartbeat listener needs no grant for CI.

With `tag:hk-ci` the node reaches the coordinator's private listener and nothing else. A tag
shared with other CI jobs, such as `tag:ci` (the tag of hostkeeper's own callers), keeps the
grants those jobs need, and the join runs with all of them: the stanza, with `tag:ci` in place of
`tag:hk-ci`, adds the coordinator's listener to them and takes nothing away.

This repository's own deploy ([Deploying hostkeeper from GitHub Actions](github-actions.md))
joins the tailnet in the CI client alone.

### The federation, set up once by a tailnet admin

This is a manual step in the Tailscale admin console, done once per service repository that
calls the workflow. Nothing in this repository runs it.

1. Add the stanza above to the tailnet policy file, and tag the coordinator's machine
   `tag:hk-coordinator`.
2. Under **Settings**, **Trust credentials**, add a credential of kind **OpenID Connect**:
   - issuer: **GitHub** (`https://token.actions.githubusercontent.com`);
   - subject: the `sub` claim of the service's release job, for example
     `repo:<owner>/<service-repo>:ref:refs/heads/main`, or
     `repo:<owner>/<service-repo>:environment:<name>` when the job uses an environment. Name one
     repository, never a wildcard over owners or repositories;
   - optionally a custom claim `job_workflow_ref` that names
     `komira-ai/hostkeeper/.github/workflows/set-desired.yml` at the commit the service pins, so
     only this workflow can join;
   - scope: **Auth Keys**, write, with the one tag the job passes as `tailnet_tag` (`tag:hk-ci`
     unless it passes another). A credential the tailnet already has for its CI, with its own
     tag, serves as well: give its subject this repository's job, and pass its tag.
3. Copy the credential's client ID and audience into the service repository's variables
   `HOSTKEEPER_TAILNET_CLIENT_ID` and `HOSTKEEPER_TAILNET_AUDIENCE`.

To revoke CI's access, delete the credential; nodes it made are ephemeral and go away on their
own.

### What the join is trusted with

The job holds `id-token: write`, so the join action can ask GitHub for an OIDC token for any
audience, the coordinator's included, and can write the runner's files, the verified hostkeeper
program included. That is why it runs only after every verification step (it cannot change what
was verified, only what runs after), only when `join_tailnet` is true, and only at the commit
`set-desired.yml` pins: moving that pin is a reviewed change to this repository, and a service
picks it up only when it moves its own pin of `set-desired.yml`. The tailnet token the action gets
can add only ephemeral nodes of the credential's tag, which reach what the ACL grants that tag:
with `tag:hk-ci` and the stanza above, only the coordinator's private listener. Making the
runner's user the node's operator lets every later step of the job, not only the wait, change the
node's settings or take it down; any step can already do that with `sudo` on a GitHub-hosted
runner, so it gives no step a right it did not have.

### Not chosen: a reverse proxy

A reverse proxy on the public network that forwards CI's calls to the private listener would let
a hosted runner call the coordinator without joining anything, and no action would run in the
job. It is not done here: it puts the private listener's CI path on the public network, against
the design's private listener, and needs a new deployed component. It is the alternative a later
change can take up.

## The calls

Each call is one `hk` command. Its globals name the coordinator, its CA and the token's
audience; `--github-oidc-audience` makes hk ask the runner for a fresh GitHub Actions ID token
for that audience, print `::add-mask::<token>` so the log never shows it, and send it to the
coordinator in the request's header. The coordinator accepts each token once, so each call asks for its
own. The answer goes to the file of `--response-file`, so that stdout carries only the mask line,
and the workflow sends each call's diagnostics to a file of its own (`2>`), which the outputs step
reads (the read of step 11 writes its own file, which no step reads). The set's and the read's diagnostics also go to their steps' own logs, through `tee` (`2> >(tee <file> >&2)`),
and the step ends with hk's exit code, so a red set step names the cause: the coordinator's code
(`hk: the coordinator answered FAILED_PRECONDITION`) and the `refused: <token>` line, or `no
answer`. The set:

```text
hk --endpoint https://<coordinator> --ca-file "$RUNNER_TEMP/hk-coordinator-ca.pem" \
  --github-oidc-audience "$AUDIENCE" --response-file "$RUNNER_TEMP/hk-set.json" \
  releases set-desired --service "$SERVICE" --request "$RUNNER_TEMP/hk-request.json" \
  --host-group web
```

where the request file is `{"desired":{"version":"<version>"},"targets":{...}}`: the canonical
JSON names of the request, the targets the object of the input as an object, not a string
([Targets](#targets)). The request step builds it with `jq --arg` from the step's environment.

When the set failed, the read of the desired version, which the outputs step compares with the
version asked for (the answer's JSON is `{"convergence":{"desired":"<version>", ...}}`, and
`desired` is absent when the coordinator holds none):

```text
hk --endpoint https://<coordinator> --ca-file "$RUNNER_TEMP/hk-coordinator-ca.pem" \
  --github-oidc-audience "$AUDIENCE" --response-file "$RUNNER_TEMP/hk-confirm.json" \
  releases converge --service "$SERVICE" --host-group web
```

Then the wait, with `--wait-secs` ten times `max_polls`:

```text
hk --endpoint https://<coordinator> --ca-file "$RUNNER_TEMP/hk-coordinator-ca.pem" \
  --github-oidc-audience "$AUDIENCE" --response-file "$RUNNER_TEMP/hk-wait.json" \
  releases wait --service "$SERVICE" --version "$VERSION" --wait-secs 1800 \
  --host-group web
```

`--host-group web` is what all three calls pass when `host_group` is `web`. The workflow writes it as
the one word `${HOST_GROUP:+"--host-group=$HOST_GROUP"}` after the method's other flags, which bash
expands to nothing when `host_group` is empty and to the one argument `--host-group=web` otherwise:
an empty `host_group` sends no flag, so the request has no host group field and an older
coordinator takes it as it always did.

`hk releases wait` makes held calls of `Releases.WaitConverged` of at most 60 seconds each, each
with a token of its own, until `--wait-secs` have passed. The coordinator answers each at once
when the wait is over already, and otherwise after the change that ends it or after the call's
seconds (`WAIT_OUTCOME_DEADLINE`, which is not yet: hk makes the next call); hk gives each call a
time limit of its seconds plus its own timeout. No call rides on one connection for longer than
60 seconds, well under the four minutes after which a path from a hosted runner may drop a
connection it has seen no byte on: a held call sends none until it ends, and a half-hour call was
cut so. A call cut by a restart of the coordinator or by the network is said in the step's log and
asked again 10 seconds later, inside the same `--wait-secs`; only when no call at all was
answered does the wait end with no answer (`no_answer`). When `--wait-secs` have passed, the last
answer is the answer (`not_converged`) and what it still waits on is printed. The version is set
either way and the roll goes on, and the job can be run again.

## Targets

`targets` names, for each platform, the artifacts of the version a host may install, one entry
per installer in the order the service prefers (docs/design/packages.md, sections 3 and 7). Each
host is ordered the entry of the installer it runs, else the first whose installer its daemon
announces; a platform left out is ordered nothing. An entry, in the request's canonical JSON:

```text
{"installer": "apt", "digest": "<64 hex>",
 "repository": "komira-testing", "packageVersion": "0.1.5",
 "manifest": {"package": "hello", "run": ["hello@a.service", "hello@b.service"],
              "hook": {...}, "minHostkeeper": "0.1.0", "installerBounds": {...}}}
```

An `apt` entry names the repository the host installs from (an entry of the host's own
repository configuration), the version of the package there, and the SHA-256 of the `.deb` the
host must find ([package-repositories.md](package-repositories.md), "The native packages and
their entries"). The manifest holds what the host needs to run the release: the units, the hook's
bounds, the readiness URL, the params and the oldest hostkeeper that takes it.

**Every list needs an entry its hosts can install.** No host is picked a `hostkeeper-archive`
entry: the archive installer is withdrawn ([packages-native.md](../design/packages-native.md),
section 10.1), and a host that runs the service from `apt` is picked its list's `apt` entry and no
other ([packages.md](../design/packages.md), section 3.3). A list of `hostkeeper-archive` entries
alone orders no host, but the coordinator still stores the set, and with `wait` false the job
still ends `not_waited`: each host shows `installer_dropped` (it runs the service from an
installer the list has no entry of) or `no_build_for_host` in `hk releases status --service <service>`, and the version does not converge. A service whose hosts install it from a package
repository lists, for each Linux platform, the `apt` entry of its `.deb` as that repository
publishes it: `repository` the hosts' entry (the stem of the file
`/etc/hostkeeper/repositories/<entry>.sources`, such as `komira-testing`), `packageVersion` the
version the repository lists the package at (what `apt-get install <package>=<version>` takes, and
the `.deb`'s control `Version`, which the daemon checks), and `digest` the `.deb`'s SHA-256. A
version keeps the targets it was first set with (`release_exists`), so a set whose lists left
hosts out is put right by setting a new version with the right targets, or a version that was set
with no targets, no package digest and no release index.

This repository builds the targets of its own releases with `cargo xtask release targets --service <hostkeeper|hello> [--fail-ready] --version <X.Y.Z> --dir <assets> --repo komira-ai/hostkeeper`,
from the release's assets: its releases list native entries alone
([packages-native.md](../design/packages-native.md), section 10.5). For each Linux platform, the
one native entry of the package's `.deb`, an `apt` entry of the repository entry `komira-testing`
pinned by the `.deb`'s SHA-256, its manifest compiled into xtask; for macOS (hostkeeper and
hello) the one `macos-pkg` entry of the signed `.pkg`, in the store `komira-testing` at
`hostkeeper/<version>/<file>`, pinned by its SHA-256 and size. There are two forms of a Mac's
entry, and a coordinator takes both: the **explicit** one above (a location in a store of the Mac's
`stores.toml`, which each release sent before and which is unchanged), and the **named-version**
one, `{"installer": "macos-pkg", "repository": "komira-testing", "packageVersion": "<X.Y.Z>", "digest": "<SHA-256>", "bytes": "<size>", "manifest": {...}}`, which names the channel, the version
and the file's size and leaves the location to the coordinator: it finds the `.pkg` in the repository
that serves the channel ([package-repositories.md](package-repositories.md#hostkeeper-repository-format-version-1)),
serves it to the Mac from the implicit `coordinator` store, and a Mac needs no `komira-testing` store.
`bytes` is required in the named-version form and refused on any other repository entry; a
coordinator before this form refuses it `target_invalid`, so a release writes it only for a
coordinator that has it. A host whose daemon announces
neither `apt` nor, on a Mac, `macos-pkg` (its signers file loaded, `/usr/sbin/installer` and
`/usr/sbin/pkgutil` present) is ordered nothing (`installer_dropped`, or `no_build_for_host`). `--repo` is read and not used. It refuses a release whose `.deb`s or their
bundles do not check out, and entries the coordinator or the daemon would refuse, and prints
`targets=<JSON>` (appended to `--output`). `--fail-ready` (hello only, explicit only) writes
hello's failing build instead: per Linux platform one `apt` entry of the repository entry
`komira-testing-fail` (the suite `testing-fail`) at the Debian version `<X.Y.Z>~fail.ready`,
pinned by the SHA-256 of the release's `hello_<X.Y.Z>-fail-ready_<arch>.deb`, its manifest
hello's; it refuses a `.deb` whose control is not hello at that version for the architecture, or
whose bundle does not list it. `hello-desired.yml` passes it for its `fail-ready` variant.

**What the coordinator checks.** It refuses targets that break the rules of a release
(`target_invalid`: an unknown platform, a list of no entry or more than 8, an installer twice, a
digest, size, location or manifest out of its bounds, or for the service `hostkeeper` a list that
is not one native entry), and the same version set before with other targets
(`release_exists`, do not retry: a release never changes; set a new version). A set with targets
is at most 256 KiB. `hk releases get-release --service <service> --version <version>` reads back what was set. A coordinator before targets refuses the set for
its size or the unknown field, and nothing is set: send targets only once your coordinator takes
them.

## When it fails

| step that failed | what it means | what to do |
|---|---|---|
| Check the tailnet tag | `tailnet_tag` is not `tag:` followed by a lower-case letter, then lower-case letters, digits and `-` (jq's error says so), with or without `join_tailnet`. Nothing is downloaded and the version is not set. | Pass one tag, such as `tag:ci`, or leave the input out for `tag:hk-ci`. |
| Download hk of the hostkeeper release | No release `v<hostkeeper_version>`, or it has no `hk-<hostkeeper_version>-linux-x86_64.tar.gz` (a release before hk) or no `SHA256SUMS`. The version is not set. | Check the pin against the releases of `komira-ai/hostkeeper`. |
| Check hk against SHA256SUMS | A downloaded file does not have the bytes `SHA256SUMS` lists. The version is not set. | Do not retry with another file. Report it to the hostkeeper maintainers. |
| Verify the attestation of hk | The tarball has no attestation from `artifacts.yml` of `komira-ai/hostkeeper` on `refs/heads/main`, built on a GitHub-hosted runner from `hostkeeper_commit`. The version is not set. | Check that `hostkeeper_commit` is the commit of `hostkeeper_version`. If it is, the release is not the one that was built: report it. |
| Compare the attested source commit | An attestation names another source commit than `hostkeeper_commit` (`jq` prints `false`). The version is not set. | As above. |
| Unpack the verified hk | The runner could not write the file. The version is not set. | Run the job again. |
| Check the version of the verified hk | hk does not say `hk <hostkeeper_version>+<first 12 hex digits of hostkeeper_commit>`. The version is not set. | Check the two pins belong together. |
| Join the tailnet | Only with `join_tailnet`. Tailscale refused the federated identity (no credential for this client ID and audience, a subject that does not match the job, or a `tailnet_tag` the credential does not issue). The version is not set. | Check the [federation](#the-federation-set-up-once-by-a-tailnet-admin) and the [ACL](#the-tag-and-the-acl). |
| Wait for the coordinator on the tailnet | Only with `join_tailnet`. The coordinator gave no HTTP answer at `coordinator_url` in either round, before and after the rejoin, or the rejoin itself failed (`tailscale down` or `tailscale up` exited non-zero or did not end within 2 minutes); the last line of the step says how each ended, and a line per attempt says why it had no answer (no route, a refused connection, a TLS error against `coordinator_ca`). `hk: no service tailnet-wait` is an hk older than the command: `hostkeeper_version` is not the release of the pinned commit. `reason` is empty. The version is not set. | A TLS error: check `coordinator_ca` and the name in `coordinator_url`. No route or no connection: check the [ACL](#the-tag-and-the-acl) and that the coordinator is up, then run the job again. |
| Write the request of the set | `targets` is empty or is not one JSON object (jq's error names the rule). `reason` is empty. The version is not set. | Give the targets of the release as one JSON object. |
| Set the desired version | The coordinator refused the call, and `reason` is its token: `unauthorized` or `forbidden` (no trusted publisher of the service admits this repository, workflow file, branch or environment, or the allow-list does not accept the audience), `unknown_service`, `invalid_request` (a service or version the coordinator does not take), `not_in_host_group` (the group does not exist or does not list the service, or, with no `host_group`, no group lists it), `invalid_request` also when `host_group` is not a host group name, `ambiguous_host_group` (no `host_group`, and the set carries a generation while more than one group lists the service), `limits_in_host_group` (the request carries `max_updating` or `min_up`, which belong to the group's policy), `forbidden` also when the entry's `host_groups` do not include the group, or, with no `host_group`, include none that lists the service ([Host groups](#host-groups)), `held_bad` (the version is marked bad; only an operator can lift the mark, design 8.1), `keys_unavailable` (retry later), `coordinator_older` (the coordinator is older than the hostkeeper release whose hk made the call: it refused a field it does not know, and hk's one more call to the coordinator's `GET /v1/version` showed it older; do not retry, update the coordinator, [coordinator-update.md](coordinator-update.md), then run the job again), `target_invalid` (the targets break a rule of a release, [Targets](#targets)), `release_exists` (the version was set before with other targets; do not retry), `store_failed` (the coordinator's store did not take the write: nothing changed; run the job again, and if it is refused again, the coordinator's log names the write and the store's error), `state_changed` (a set in host groups found, each of the three times the coordinator decided it, that another coordinator had changed the desired state before the set could commit: nothing changed; run the job again). `no_answer`: the coordinator could not be reached (with `join_tailnet` false this is what a GitHub-hosted runner gets, because the private listener is not reachable from it, [Reaching the coordinator](#reaching-the-coordinator)), GitHub issued no token (the calling job does not grant `id-token: write`), or hk refused a flag, and the next step, which reads the version the coordinator holds, got no answer either. `not_stored`: it answered with another version, or the set had no answer and the read answered another version or none. A set that had no answer but whose read answered the version asked for is not a failure. The version is not set, except for `not_stored` and possibly `no_answer`: read `hk releases status --service <service>` before you retry. | Fix what the token names, then run the job again. |
| Read the desired version after a set that failed | Runs only when the set failed. It has no failure of its own that the job reports: when it got no answer, `reason` is the set's (`no_answer` for a set with no answer). | Read the set step's `reason` and, for `no_answer`, `hk releases status --service <service>`. |
| Wait for the fleet to converge | The version is set. `halted`: a halt of the service stands until an operator clears it (or it clears itself, below), so the fleet does not converge: the hosts that reported it are ordered nothing, and no host is ordered a version a host halted at (an operator's halt orders no host at all) (a halt whose host reports the service absent clears itself once, and the host is ordered the install again; a halt at a version older than a newer one set is retried once, by a force of the newer version when the host can take one, and a halt clears itself when its host serves the desired version: `docs/design/host-updates.md`, section 3.9). `superseded`: the desired version changed while the job waited (an automatic rollback, or a newer release). `not_converged`: `max_polls` times 10 seconds passed and the fleet had not converged; the roll goes on. `invalid_wait`: `max_polls` is above 180 (or below 1). `too_many_waits`: the coordinator already holds 16 waits on its listener; run the job again. `no_answer`: no call of the wait was answered within `max_polls` times 10 seconds (the coordinator down, the network) or got no token. The job's message is what the wait still waited on: each host not at the version, its state and since when, and why the plan waited. | Look at the service in the coordinator's UI or with `hk releases status`. |

## What it does not do

- It does not change the coordinator's allow-list, the service's definition, holds or marks.
- It does not build, sign or publish the service's package or its targets; they and their digests
  come from the service's own release job. It does not check the targets beyond their being one
  JSON object.
- It does not retry a refused call: fix what the token names and run the job again. It does not
  call again after a cut wait.
