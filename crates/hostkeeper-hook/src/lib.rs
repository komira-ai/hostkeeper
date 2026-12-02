//! The contract between a host updater and the update hook a service ships, and the harness that
//! proves a hook keeps it. See the README of this crate, and docs/design/hostkeeper-design.md
//! (sections 4.7, 5.2, 5.3) for why.
//!
//! The hook is **any executable**: a binary or a script. The updater runs
//! `<executable> <hook_args> <step> [args]`; `update-hook`, the default of `hook_args`, is the
//! convention our own services follow (`tierstore update-hook cutover`). Nothing here requires
//! Rust of a hook; a Rust hook uses [`Invocation`], [`Outcome`] and [`Report`] to speak the
//! contract, and every hook is tested by the harness in `conformance`.
//!
//! The params file also carries the updater's reserved `updater.*` keys (the staged and previous
//! release, the target and previous version, and for `drain` and `resume` the service, the run and
//! the drain deadline); a hook validates what it reads from it against its
//! own record directory and the manifest it shipped with.
//!
//! The harness is behind the feature `conformance`.
//!
//! The crate depends on no other crate of this workspace, so a service outside it can depend on
//! the contract; a layering test (`crates/xtask/tests/layering`) keeps it so.

#[cfg(feature = "conformance")]
pub mod conformance;
mod exit;
mod line;
mod next;
mod params;
mod step;

pub use exit::{EXIT_DEFERRED, EXIT_FAILURE, EXIT_HALT, EXIT_OK, Outcome};
pub use line::{
    Class, LineError, MAX_REASON_LEN, REASON_LEASES_LIVE, REASON_PACKAGE_MANAGER_BUSY, Report,
    is_reason_token,
};
pub use next::{Context, Next, Phase, Verdict, next};
pub use params::{
    AFTER_FORCE_KEY, ARTIFACT_DIGEST_KEY, DRAIN_DEADLINE_KEY, PREVIOUS_RELEASE_KEY,
    PREVIOUS_VERSION_KEY, PROMOTION_CEILING_KEY, Params, ParamsError, RUN_ID_KEY, SERVICE_KEY,
    STAGED_RELEASE_KEY, Scalar, TARGET_VERSION_KEY,
};
pub use step::{ArgsError, Invocation, Step};
