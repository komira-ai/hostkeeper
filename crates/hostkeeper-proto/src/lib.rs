//! hostkeeper's protobuf services: the messages, service traits and clients `build.rs` generates
//! from the files under `proto/hostkeeper`, and the descriptor set they were generated from.
//!
//! Every hostkeeper API is one of these services, and the command line is generated from them.
//! Each `.proto` file opens with a header that says who serves it, how a caller is
//! authenticated, how refusals are expressed, its units and how it may be extended:
//!
//! - `hostkeeper.agent.v1`: `Coordinator`, the heartbeat an agent sends the coordinator, and
//!   how a host gets and keeps its certificate (`Enroll`, `Poll`, `Renew`).
//! - `hostkeeper.operator.v1`: `Hosts` and `Releases`, what an operator and CI ask of the
//!   coordinator.
//! - `hostkeeper.operator.v1` also holds `Services`: which hosts run each service, and the
//!   operator's holds; `Enrollment`, the hosts waiting for an operator's approval; `Audit`,
//!   the log of every change; `Alerts`, the conditions that need a person, which an operator
//!   acknowledges, and the capacity baselines an operator rebaselines (alert_notes.proto);
//!   `Rollouts`, the update plans; `Mdm`, the devices the MDM policy gate knows; `Console`, a
//!   host's serial console, power and boot device through its BMC, or a Mac's screen
//!   (console.proto); `Maintenance`, the maintenance runs an operator schedules
//!   (maintenance.proto); `Xcode`, the archives of the coordinator's Xcode store (xcode.proto);
//!   and `Hardware`, each host's hardware event log (hardware.proto).
//! - `hostkeeper.release.v1`: no service; the messages of a release, a list of artifacts per
//!   platform, one per installer, each with its manifest, which the operator API's
//!   `SetDesired` and `GetRelease` carry, and an agent's order the one entry picked for its host
//!   (docs/design/packages.md sections 3.1 and 3.3).
//! - `hostkeeper.local.v1`: `Admin`, the admin socket's service, which no program serves any
//!   more. Its file stays, frozen, in [`FILE_DESCRIPTOR_SET`], so the compatibility test holds
//!   it to the last release; no code is generated from it (`build.rs`).
//!
//! Modules mirror the proto packages, because generated code names other packages by relative
//! paths (`super::super::...`).
//!
//! The agent package's files are `agent.proto`, `maintenance.proto` (the maintenance report and
//! the `maintain` order) and `host_health.proto` (the host's hardware health); one package.
//!
//! The program `dump_descriptors` ([`dump`]) writes [`FILE_DESCRIPTOR_SET`] to a file, byte for
//! byte; the Buck2 target `:proto_descriptors` of this package runs it, and the set it writes is a
//! build output, never a file of the tree. `dump_operator_api` writes the operator API's set
//! ([`api_set`]): the files of `hostkeeper.operator.v1`, and the files they import without their
//! services, which the target `:operator_api` keeps for the docs site's reference pages.
//!
//! The protos change additively only. `proto/compat/baseline.binpb` is the descriptor set of
//! the last release, and a test of this crate fails when the current descriptors remove,
//! renumber, rename or retype anything in it (`compat`).

/// `hostkeeper.*`: hostkeeper's own packages.
#[allow(
    clippy::all,
    reason = "generated code follows the protos' shapes and comments, not clippy's style"
)]
pub mod hostkeeper {
    pub mod agent {
        /// The heartbeat a host's agent sends the coordinator, and the reply; enrollment and
        /// renewal.
        pub mod v1 {
            tonic::include_proto!("hostkeeper.agent.v1");
        }
    }
    pub mod operator {
        /// What an operator and CI ask of the coordinator: `Hosts`, `Releases`, `Services`,
        /// `Enrollment`, `Audit`, `Alerts`, `Rollouts`, `Mdm`, `Console`, `Maintenance`, `Xcode`
        /// and `Hardware`.
        pub mod v1 {
            tonic::include_proto!("hostkeeper.operator.v1");
        }
    }
    pub mod release {
        /// A release: per platform, the artifacts of each installer and their manifests.
        pub mod v1 {
            tonic::include_proto!("hostkeeper.release.v1");
        }
    }
}

/// The most services one heartbeat lists, as the header of `hostkeeper/agent/v1/agent.proto`
/// says ("A heartbeat lists at most 16 services.").
pub const MAX_SERVICES_PER_HEARTBEAT: usize = 16;

/// The most steps of a `RemoteLoginProbe`, as `hostkeeper/agent/v1/agent.proto` says.
pub const MAX_PROBE_STEPS: usize = 24;

/// The most arguments of a `ProbeStep`, as `hostkeeper/agent/v1/agent.proto` says.
pub const MAX_PROBE_ARGS: usize = 8;

/// The most bytes of each text of a `ProbeStep` (an argument, its output, its error), as
/// `hostkeeper/agent/v1/agent.proto` says.
pub const MAX_PROBE_TEXT: usize = 4096;

/// The `FileDescriptorSet` every file under `proto/hostkeeper` compiles to, with the files they
/// import and their comments, encoded. Custom options (`(hostkeeper.secret)`, and
/// `(buildrules.mcp.access)` from `proto/buildrules/mcp/options.proto`, a copy of buildrules'
/// file) are kept in it.
pub const FILE_DESCRIPTOR_SET: &[u8] =
    include_bytes!(concat!(env!("OUT_DIR"), "/hostkeeper.binpb"));

/// The command table `hk` and the UI client are generated from, itself generated from the descriptors.
pub mod ctl;

/// The command table written as the Mojo module of the Mojo `hk`, from a table of commands.
pub mod ctl_mojo;

/// The operator API's descriptor set, made from [`FILE_DESCRIPTOR_SET`]: what the reference pages
/// of `hostkeeper.operator.v1` are written from.
pub mod api_set;

/// `dump_descriptors --out FILE`, the program that writes [`FILE_DESCRIPTOR_SET`] to a file, and
/// `dump_operator_api --out FILE`, which writes the operator API's set.
pub mod dump;

/// The bounds of a heartbeat's maintenance report, and the check of them.
pub mod maintenance;

/// The bounds of a heartbeat's host health and of a service's health facts, and the checks of
/// them.
pub mod health;

#[cfg(test)]
mod compat;
#[cfg(test)]
mod ctl_gen;
