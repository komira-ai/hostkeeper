# =============================================================================
# hook.mojo -- the update hook of the `pxe` .deb (docs/design/two-programs.md, section 6.1): the steps hostkeeper's daemon runs
# as `pxe update-hook <step> [<staged release>] --params <file>`. The port of crates/hostkeeper-pxe/src/hook.rs.
# =============================================================================
#
# The manifest's hook command is `["/usr/lib/pxe/pxe", "update-hook"]`, and the daemon runs the sealed copy of that file,
# `/var/lib/hostkeeper/packages/pxe/<version>/tree/usr/lib/pxe/pxe`; nothing here derives a path from the running program.
#
# The package's version directory is sealed read-only by the daemon, so the boot sets live beside it, in the package param
# `boot_dir` (`/var/lib/pxe`): `<boot_dir>/<version>/` is what hostkeeper_pxe's `fetch` writes and `serve` serves, and
# `<boot_dir>/current` is a symlink to the version served, which the unit's `serve --dir` names. Each step except `verify`
# holds an exclusive, non-blocking `flock` on `boot_dir` for its whole run; a held lock fails the step with the reason
# `locked`. Every step can be run again.
#
#   * `prepare` (hook_prepare.mojo): checks the settings file, the daemon config and the whole `serve` command line they make,
#     then fetches and seals `<boot_dir>/<version>`. A sealed directory of that version with a boot set for every platform
#     asked for is left as it is. It never changes `current` or the unit, so the server a client reaches is untouched.
#   * `cutover` (hook_steps.mojo): points `current` at the version (a new symlink renamed over the old) and restarts the unit,
#     which is how the unit is first started: dpkg installed it and hostkeeper's apt activate enabled it through `[Install]`,
#     and nothing starts it before. The unit is `Type=notify` and `serve` says it is ready only after its whole start, so the
#     restart returns once `serve` is serving or has refused.
#   * `verify`: the unit is active, or the step is deferred (exit 75, `retry_after_secs` 2).
#   * `rollback`: with a previous version whose directory is there, points `current` back at it and restarts the unit (neither
#     when `current` already points at it, as after a failed `prepare`); otherwise (a first install) stops the unit
#     (`systemctl stop` exits 5 for a unit that is not loaded, which a first install's rollback meets, and 5 is accepted) and
#     removes `current`. The target's directory is then removed unless it is the previous.
#   * `cleanup`: removes every entry of `boot_dir` but `current` and the target.
#   * `uninstall`: removes `boot_dir` whole. The daemon has stopped the `run` units, and `apt` removes the unit file and its
#     links with the package; the settings file is the operator's and stays.
#   * `reconcile`, the boot step (the manifest's `hook.boot`, `RECONCILE_STEP`), which the daemon runs at each of its starts and
#     after a force has switched the package, before it starts the unit: when `current` already points at the target's
#     directory it does nothing; otherwise it does what `prepare` does (fetch and seal the target's boot sets, or keep them
#     when they are sealed already), then points `current` at the target and runs `systemctl try-restart` of the unit, which
#     restarts a running server on the new boot sets and starts none (the force starts it). So the unit never serves the boot
#     sets of another version than the package's after a force, and a target whose boot sets cannot be fetched is refused (the
#     force fails `boot_step_failed` and the unit is not started). It runs with no step before it and can be run again;
#     `updater.after_force` changes nothing, since the hook keeps no record.
#
# `prepare` is also given the staged release directory, which must be byte for byte the params' `updater.staged_release` (a
# step given another is refused as `bad_params`); it is not otherwise used, since the boot sets are not part of the package.
#
# The package params are `release`, `settings`, `boot_dir` and `unit` (hook_params.mojo); the updater's
# `updater.target_version` and `updater.previous_version` name the versions.
#
# A step that fails or is deferred prints `pxe <step>: <text>` on standard error and one JSON report as the last line of
# standard output (komira's `StepReport`, whose line is the Rust `Report`'s: the keys in byte order, `reversible` only when it
# was stated or is false); one that succeeds prints nothing on standard output. Exit 0 is success, 1 failure, 75 deferred.
#
# `systemctl` is run as `/usr/bin/systemctl` with an empty environment, through the `Systemctl` port.
#
# Deviations from the Rust: the output goes to two writers the caller gives (`Some[Writer]`); the step's exit status is an
# `Int`; a step raises its `Failure` where the Rust returns it in a `Result`; komira's `Step.parse` knows five of the eight
# steps, so the words are mapped in hook_args.mojo.
# =============================================================================

from hostkeeper_hook import Step, STAGED_RELEASE_KEY, Params

from hostkeeper_pxe.hook_host import BootFetch, Failure, Host
from hostkeeper_pxe.hook_paramsfile import read_params
from hostkeeper_pxe.hook_params import HookParams
from hostkeeper_pxe.hook_prepare import prepare
from hostkeeper_pxe.hook_steps import cleanup, cutover, reconcile, rollback, uninstall, verify
from hostkeeper_pxe.hook_systemctl import Systemctl

comptime RECONCILE_STEP = "reconcile"
"""The name of the hook's boot step, the manifest's `hook.boot`."""


def _ended(name: String, failure: Failure, mut out: Some[Writer], mut err: Some[Writer]) -> Int:
    """The exit status of the step `name` that ended as `failure`: the failure said on `err` and reported on `out`."""
    err.write("pxe ", name, ": ", failure.text, "\n")
    failure.report.write_line(out)
    return failure.outcome.code()


def _read_params(params_file: String) raises Failure -> Params:
    """The params file `params_file`, read: `bad_params` when it does not read."""
    try:
        return read_params(params_file)
    except e:
        raise Failure.environment("bad_params", params_file + ": " + String(e))


def _execute[S: Systemctl, F: BootFetch](
    host: Host[S, F], step: Step, params_file: String, staged: Optional[String], mut err: Some[Writer]
) raises Failure:
    """Reads the params, then runs the step."""
    var read = _read_params(params_file)
    if staged:
        var known = read.get(STAGED_RELEASE_KEY)
        var same = False
        if known:
            var text = known.value().as_text()
            same = Bool(text) and text.value() == staged.value()
        if not same:
            raise Failure.environment(
                "bad_params",
                "prepare was given "
                + staged.value()
                + ", which is not the params' "
                + String(STAGED_RELEASE_KEY),
            )
    var params = HookParams.of(read, not (step == Step.VERIFY or step == Step.UNINSTALL))
    if step == Step.PREPARE:
        prepare(host, params, err)
    elif step == Step.CUTOVER:
        cutover(host, params)
    elif step == Step.VERIFY:
        verify(host, params)
    elif step == Step.ROLLBACK:
        rollback(host, params)
    elif step == Step.CLEANUP:
        cleanup(params)
    elif step == Step.UNINSTALL:
        uninstall(params)
    else:
        raise Failure.environment("unsupported_step", "the pxe hook has no such step")


def run[S: Systemctl, F: BootFetch](
    host: Host[S, F],
    step: Step,
    params: String,
    staged: Optional[String],
    mut out: Some[Writer],
    mut err: Some[Writer],
) -> Int:
    """Runs `step` as the params file `params` says; `staged` is the staged release directory `prepare` was given. Returns the
    exit status. Human text goes to `err`, the JSON report of a failed or deferred step to `out`."""
    try:
        _execute(host, step, params, staged, err)
    except failure:
        return _ended(String(step.name()), failure, out, err)
    return 0


def _reconcile_params[S: Systemctl, F: BootFetch](
    host: Host[S, F], params_file: String, mut err: Some[Writer]
) raises Failure:
    var read = _read_params(params_file)
    var params = HookParams.of(read, True)
    reconcile(host, params, err)


def run_reconcile[S: Systemctl, F: BootFetch](
    host: Host[S, F], params: String, mut out: Some[Writer], mut err: Some[Writer]
) -> Int:
    """Runs the boot step `RECONCILE_STEP` as the params file `params` says, and reports it as `run` reports a step."""
    try:
        _reconcile_params(host, params, err)
    except failure:
        return _ended(String(RECONCILE_STEP), failure, out, err)
    return 0
