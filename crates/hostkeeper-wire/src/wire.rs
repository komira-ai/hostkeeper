//! What an updater and the coordinator say to each other (`docs/design/host-updates.md`): the
//! heartbeat a host's updater sends, and the reply.
//!
//! The heartbeat holds only what the host knows about itself: its platform, the version it
//! runs, its health, the result of its last update, and the target of the update that is
//! running now. Who the host is (its host id and its role) is not in it: the coordinator
//! reads that from the host's certificate, so a heartbeat cannot speak for another host.
//! A reader ignores a field it does not know, so an updater newer than the coordinator can
//! add one.
//!
//! The reply is [`Reply::Nothing`] or [`Reply::Update`] with a [`Version`]. A version is a
//! validated string, never a URL or a path: the updater resolves the release itself and
//! checks its attestation.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use crate::names::Platform;
use crate::version::Version;
pub use crate::wire_report::{
    Answer, Class, CommitState, DeferredReport, LocalHalt, MAX_ACKS, MAX_FEATURES,
    MAX_FEATURES_BEFORE_SSH, MAX_LOG_TAIL_LINE, MAX_LOG_TAIL_LINES, MAX_ORDER_ID, MAX_STEP_NAME,
    MAX_STEP_SECS, MAX_TOKEN, ORDER_FEATURE, OrderId, PackageDigest, Phase, StepDeferrals,
    StepName, StepRun, Token, VERDICT_ACKS_FEATURE, VerdictAck,
};
use crate::wire_report::{
    features_text, is_false, lenient, log_tail_lines, or_default, step_secs_text,
};

/// The path an updater posts its heartbeat to.
pub const HEARTBEAT_PATH: &str = "/v1/heartbeat";

/// The most bytes of a heartbeat the coordinator reads.
///
/// A beat with every optional fact at its bounds, for the legacy service and sixteen services, can exceed
/// it (`wire_size_tests`); the agent trims optional facts first to keep a beat under it.
pub const MAX_HEARTBEAT_BYTES: usize = 16 * 1024;

/// Whether the host serves what it should.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Health {
    /// The host's node passes its health check.
    Healthy,
    /// It does not, or the updater cannot tell.
    Unhealthy,
    /// The service is declared on the host and has never registered. An agent sends it only
    /// to a coordinator that advertised `heartbeat-v2`: an older coordinator refuses the
    /// heartbeat.
    Absent,
}

/// How an update ended on the host.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Outcome {
    /// The host runs the target and confirmed it healthy.
    Succeeded,
    /// The host is back on the version it ran before (or could not leave it).
    Failed,
}

/// The last update the host ran.
///
/// Two results are equal when every field but [`UpdateResult::detail`] and
/// [`UpdateResult::log_tail`] is: they are prose for people, and the halts, acknowledgements and
/// set-aside reports that compare results keep their identity whether or not the copy they hold
/// has them (one stored before the field existed has none).
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct UpdateResult {
    /// The version it was told to run.
    pub target: Version,
    /// How it ended.
    pub outcome: Outcome,
    /// Where a failure happened. A value this reader does not know reads as `None`.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "lenient"
    )]
    pub phase: Option<Phase>,
    /// Whom a failure is blamed on. A value this reader does not know reads as `None`.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "lenient"
    )]
    pub class: Option<Class>,
    /// The check or cause of a failure, as a token. A value that is no token reads as `None`.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "lenient"
    )]
    pub reason: Option<Token>,
    /// The order this verdict ends ([`OrderId`]). Absent from an updater that predates it; a
    /// value that is no order id reads as `None`.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "lenient"
    )]
    pub order_id: Option<OrderId>,
    /// Which try of the order this verdict ends, from 1: a resend of the verdict keeps it and a
    /// new try of the same order raises it. Absent from an updater that predates it; a value
    /// that is no whole number reads as `None`.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "lenient"
    )]
    pub order_try: Option<u64>,
    /// What the hook or the updater said of the outcome, in prose (the hook's `detail`), cut to
    /// [`MAX_DETAIL_BYTES`] at a character boundary, ending in [`CUT_MARK`], when it is read
    /// longer. Absent from an updater that
    /// predates it, on the frozen JSON route (whose agents send none) and when nothing was said;
    /// a value that is not a string reads as `None`. The coordinator fills it from the gRPC
    /// heartbeat's `UpdateResult.detail`.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "detail_text"
    )]
    pub detail: Option<String>,
    /// The end of the standard error of the step that decided the outcome: its last
    /// [`MAX_LOG_TAIL_LINES`] lines, each cut to [`MAX_LOG_TAIL_LINE`] bytes with [`CUT_MARK`].
    /// Absent as `detail` is; not a list of strings reads as empty. From `UpdateResult.log_tail`.
    #[serde(
        default,
        skip_serializing_if = "Vec::is_empty",
        deserialize_with = "log_tail_lines"
    )]
    pub log_tail: Vec<String>,
}

/// The most bytes of an [`UpdateResult::detail`] a reader keeps.
pub const MAX_DETAIL_BYTES: usize = 256;

/// `text` cut to at most `max` bytes, at a character boundary.
pub(crate) fn cut_text(text: &str, max: usize) -> &str {
    let mut end = text.len().min(max);
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    &text[..end]
}

/// The mark a text cut to its bound ends with ([`cut_marked`]): one character, three bytes.
pub const CUT_MARK: &str = "…";

/// `text` as it is when it is at most `max` bytes; else cut at a character boundary to leave room
/// for [`CUT_MARK`], which it then ends with, at most `max` bytes in all, so that a reader can
/// tell a cut text from a whole one. A `max` smaller than the mark keeps nothing of a longer text.
pub fn cut_marked(text: &str, max: usize) -> String {
    if text.len() <= max {
        return text.to_owned();
    }
    match max.checked_sub(CUT_MARK.len()) {
        Some(room) => format!("{}{CUT_MARK}", cut_text(text, room)),
        None => String::new(),
    }
}

/// A detail as [`UpdateResult::detail`] reads it: a string cut to [`MAX_DETAIL_BYTES`] with the
/// mark ([`cut_marked`]), and `None` for anything else.
pub(crate) fn detail_text<'de, D>(d: D) -> Result<Option<String>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let text: Option<String> = lenient(d)?;
    Ok(text.map(|text| cut_marked(&text, MAX_DETAIL_BYTES)))
}

impl PartialEq for UpdateResult {
    fn eq(&self, other: &Self) -> bool {
        // Every field but `detail` and `log_tail` (see the type's doc).
        let Self {
            target,
            outcome,
            phase,
            class,
            reason,
            order_id,
            order_try,
            detail: _,
            log_tail: _,
        } = self;
        (target, outcome, phase, class, reason, order_id, order_try)
            == (
                &other.target,
                &other.outcome,
                &other.phase,
                &other.class,
                &other.reason,
                &other.order_id,
                &other.order_try,
            )
    }
}

impl Eq for UpdateResult {}

/// The reasons of the refusals a daemon gives an order for its try alone (design 8.3): the same
/// try as its step record's for another package (`try_conflict`), or a lower one (`stale_try`).
pub const TRY_REFUSALS: [&str; 2] = ["try_conflict", "stale_try"];

/// The reason of the refusal a daemon gives every order of a service it holds a halt of
/// ([`ServiceBeat::local_halt`]) until a greater halt generation lifts it.
pub const HALTED_REFUSAL: &str = "halted";

impl UpdateResult {
    /// Whether this is a refusal of [`TRY_REFUSALS`]: failed, with no phase and no class, for
    /// one of their reasons. The host ran nothing; the two sides disagree on the try, and the
    /// release is not at fault, so the coordinator orders again past the host's try and never
    /// counts it as the host failing the version.
    #[must_use]
    pub fn is_try_refusal(&self) -> bool {
        let refused =
            self.outcome == Outcome::Failed && self.phase.is_none() && self.class.is_none();
        refused
            && self
                .reason
                .as_ref()
                .is_some_and(|reason| TRY_REFUSALS.contains(&reason.as_str()))
    }

    /// Whether this is the refusal a daemon gives every order of a service it holds a halt of
    /// ([`HALTED_REFUSAL`]): failed, with no phase and no class. The host ran nothing; the halt
    /// it holds, not the version, refused it.
    #[must_use]
    pub fn is_halted_refusal(&self) -> bool {
        self.outcome == Outcome::Failed
            && self.phase.is_none()
            && self.class.is_none()
            && self
                .reason
                .as_ref()
                .is_some_and(|reason| reason.as_str() == HALTED_REFUSAL)
    }

    /// A result with no phase, class, reason or order: what an updater without them reports.
    #[must_use]
    pub fn new(target: Version, outcome: Outcome) -> Self {
        Self {
            target,
            outcome,
            phase: None,
            class: None,
            reason: None,
            order_id: None,
            order_try: None,
            detail: None,
            log_tail: Vec::new(),
        }
    }
}

/// One heartbeat.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Heartbeat {
    /// The platform the host's release is built for.
    #[serde(with = "platform_text")]
    pub platform: Platform,
    /// The version the host runs now.
    pub version: Version,
    /// Its health now.
    pub health: Health,
    /// The last update it ran, if it has run one since it started.
    #[serde(default)]
    pub last_update: Option<UpdateResult>,
    /// The target of the update running now: set from the start of the A/B to its end.
    #[serde(default)]
    pub updating: Option<Version>,
    /// What the host runs besides the legacy service, one entry per service. Absent from an
    /// updater that does not know services: the host is a legacy-service-only host, and the
    /// coordinator never names a service in its reply. Present (even empty) from one that
    /// does. The legacy service (the coordinator's `--legacy-service`) is never among them:
    /// its state is the fields above, and [`read_heartbeat`] drops a list that names it,
    /// unless the heartbeat announces [`ORDER_FEATURE`]: its fields above are then the agent
    /// itself, and the legacy service is an entry like any other. A
    /// heartbeat that lists a name twice, names a service that is no service name, or lists
    /// more than [`MAX_SERVICES`] is not read as a [`Heartbeat`]; the coordinator reads such
    /// a heartbeat with [`read_heartbeat`], which drops the list and keeps the rest.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "services_text"
    )]
    pub services: Option<Vec<ServiceBeat>>,
    /// What this updater can use of the coordinator's side, by feature name: at most
    /// [`MAX_FEATURES`], each a lowercase name of letters, digits and `-`, none twice. Absent
    /// from an updater that announces nothing; the coordinator then sends no `features`.
    #[serde(
        default,
        skip_serializing_if = "Vec::is_empty",
        deserialize_with = "features_text"
    )]
    pub agent_features: Vec<String>,
    /// The step the update running now is in, and the try.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub step: Option<StepRun>,
    /// Whether the update running now is past the hook's commit point.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub commit: Option<CommitState>,
    /// How many seconds each step of the last update took, by step name; at most
    /// [`MAX_STEP_SECS`] steps.
    #[serde(
        default,
        skip_serializing_if = "BTreeMap::is_empty",
        deserialize_with = "step_secs_text"
    )]
    pub step_secs: BTreeMap<StepName, u64>,
    /// Serving, but not yet fully its own: the coordinator holds the host's slot.
    #[serde(
        default,
        skip_serializing_if = "is_false",
        deserialize_with = "or_default"
    )]
    pub promotion_pending: bool,
    /// An update the host declined for a reason about its moment, not the release.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deferred: Option<DeferredReport>,
    /// The agent that sent the heartbeat. Absent from an agent that predates the field, which is
    /// counted as [`LEGACY_AGENT_NAME`].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<Agent>,
    /// The host's clock when it made the heartbeat, in seconds since the epoch: what the
    /// coordinator holds against its own clock to count the heartbeats of a host whose clock is
    /// off. Absent from an agent that predates it; a value that is no whole number reads as
    /// `None`.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "lenient"
    )]
    pub sent_unix: Option<u64>,
    /// The last second the host's current certificate is valid, in seconds since the epoch.
    /// Absent from an agent that predates it and from a host that holds no certificate; a value
    /// that is no whole number reads as `None`.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "lenient"
    )]
    pub cert_not_after_unix: Option<u64>,
    /// Why the host's last step of enrollment or renewal failed, as the host words it; absent
    /// once a step succeeds, and from an agent that predates it. A reader keeps at most
    /// [`MAX_RENEW_ERROR`] bytes of it ([`clip_renew_error`]); an empty text, or a value that is
    /// no text, reads as `None`.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "renew_error_text"
    )]
    pub last_renew_error: Option<String>,
    /// The try the service's step record holds ([`ServiceBeat::record_try`]), for the service
    /// this heartbeat is about; absent at the top level of a heartbeat that announces
    /// [`ORDER_FEATURE`], which is the agent itself. A value that is no whole number reads as
    /// `None`.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "lenient"
    )]
    pub record_try: Option<u64>,
    /// A halt the host holds of the service of its own ([`LocalHalt`]); absent while it holds
    /// none, and from an agent that predates it. A value that is no [`LocalHalt`] reads as `None`.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "lenient"
    )]
    pub local_halt: Option<LocalHalt>,
    /// The host's maintenance report: the protobuf encoding of `hostkeeper.agent.v1.MaintenanceReport`
    /// as standard padded base64. This crate keeps the text and does not decode it; the
    /// coordinator does. Absent from an agent that predates it; a value that is no text reads
    /// as `None`.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "lenient"
    )]
    pub maintenance: Option<String>,
}

/// The most bytes of a heartbeat's `last_renew_error` that are sent and read.
pub const MAX_RENEW_ERROR: usize = 256;

/// `text` cut to at most [`MAX_RENEW_ERROR`] bytes, at a character boundary.
#[must_use]
pub fn clip_renew_error(text: &str) -> &str {
    let mut end = text.len().min(MAX_RENEW_ERROR);
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    &text[..end]
}

/// A `last_renew_error` as it is read: a text cut by [`clip_renew_error`], `None` when it is
/// empty or no text.
fn renew_error_text<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<String>, D::Error> {
    let read: Option<String> = lenient(d)?;
    Ok(read
        .map(|text| clip_renew_error(&text).to_owned())
        .filter(|text| !text.is_empty()))
}

/// The agent that sent a heartbeat: its name and the version it runs.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Agent {
    /// The agent's name.
    pub name: AgentName,
    /// The version of the agent.
    pub version: Version,
}

/// The name of an agent: lowercase letters, digits and `-`, 1 to [`MAX_SERVICE_NAME`] bytes
/// (the rule of [`is_service_name`]).
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(try_from = "String", into = "String")]
pub struct AgentName(String);

impl AgentName {
    /// `text` as an agent name, if it is one.
    #[must_use]
    pub fn parse(text: &str) -> Option<Self> {
        is_service_name(text).then(|| Self(text.to_owned()))
    }

    /// The text.
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl TryFrom<String> for AgentName {
    type Error = &'static str;

    fn try_from(text: String) -> Result<Self, Self::Error> {
        if is_service_name(&text) {
            Ok(Self(text))
        } else {
            Err("not an agent name: 1 to 64 bytes of a-z, 0-9 and -")
        }
    }
}

impl From<AgentName> for String {
    fn from(name: AgentName) -> Self {
        name.0
    }
}

/// The name an agent that sends no `agent` is counted under.
pub const LEGACY_AGENT_NAME: &str = "kbf-updater";

impl Heartbeat {
    /// The name of the agent that sent this heartbeat: the `agent`'s, or
    /// [`LEGACY_AGENT_NAME`] when the heartbeat names none.
    #[must_use]
    pub fn agent_name(&self) -> &str {
        self.agent
            .as_ref()
            .map_or(LEGACY_AGENT_NAME, |agent| agent.name.as_str())
    }

    /// The version of the agent, if the heartbeat names one.
    #[must_use]
    pub fn agent_version(&self) -> Option<&Version> {
        self.agent.as_ref().map(|agent| &agent.version)
    }
}

/// What a host says of one service besides the legacy service: the same four facts as the top level.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ServiceBeat {
    /// The service's name.
    pub name: String,
    /// The version of it the host runs now.
    pub version: Version,
    /// Its health now.
    pub health: Health,
    /// The last update of it the host ran, if it has run one since it started.
    #[serde(default)]
    pub last_update: Option<UpdateResult>,
    /// The target of the update of it running now.
    #[serde(default)]
    pub updating: Option<Version>,
    /// The step the update running now is in, and the try.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub step: Option<StepRun>,
    /// Whether the update running now is past the hook's commit point.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub commit: Option<CommitState>,
    /// How many seconds each step of the last update took, by step name; at most
    /// [`MAX_STEP_SECS`] steps.
    #[serde(
        default,
        skip_serializing_if = "BTreeMap::is_empty",
        deserialize_with = "step_secs_text"
    )]
    pub step_secs: BTreeMap<StepName, u64>,
    /// Serving, but not yet fully its own: the coordinator holds the host's slot.
    #[serde(
        default,
        skip_serializing_if = "is_false",
        deserialize_with = "or_default"
    )]
    pub promotion_pending: bool,
    /// An update the host declined for a reason about its moment, not the release.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deferred: Option<DeferredReport>,
    /// The try the service's step record holds: the try of the last order the host took for
    /// the service, whatever its verb, whether or not its verdict is sent. The coordinator
    /// numbers its next order of the service past it (design 8.3). Absent when the service has
    /// no step record or its record names no try, and from an agent that predates it; a value
    /// that is no whole number reads as `None`.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "lenient"
    )]
    pub record_try: Option<u64>,
    /// A halt the host holds of the service of its own ([`LocalHalt`]); absent while it holds
    /// none, and from an agent that predates it. A value that is no [`LocalHalt`] reads as `None`.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "lenient"
    )]
    pub local_halt: Option<LocalHalt>,
    /// Why the health is what it is: the observer's reason token (`status_non_2xx`,
    /// `unreachable`, ...), as the daemon sent it over gRPC; absent when it gave none and from an
    /// agent that predates it. A value that is no text reads as `None`.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "lenient"
    )]
    pub health_reason: Option<String>,
}

impl ServiceBeat {
    /// This service's state as a heartbeat of a host on `platform`.
    #[must_use]
    pub fn as_heartbeat(&self, platform: Platform) -> Heartbeat {
        Heartbeat {
            platform,
            version: self.version.clone(),
            health: self.health,
            last_update: self.last_update.clone(),
            updating: self.updating.clone(),
            services: None,
            agent_features: Vec::new(),
            step: self.step.clone(),
            commit: self.commit,
            step_secs: self.step_secs.clone(),
            promotion_pending: self.promotion_pending,
            deferred: self.deferred.clone(),
            agent: None,
            sent_unix: None,
            cert_not_after_unix: None,
            last_renew_error: None,
            record_try: self.record_try,
            local_halt: self.local_halt.clone(),
            maintenance: None,
        }
    }
}

/// Whether `name` is a service name: lowercase letters, digits and `-`, not empty, and at
/// most [`MAX_SERVICE_NAME`] bytes.
#[must_use]
pub fn is_service_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= MAX_SERVICE_NAME
        && name
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}

/// The most bytes of a service name.
pub const MAX_SERVICE_NAME: usize = 64;

/// Whether `text` may be a version in a drift report (`DriftReport` of `agent.proto`): 1 to
/// [`MAX_DRIFT_VERSION`] bytes of `[A-Za-z0-9.+~:_-]`, the characters of a package version.
#[must_use]
pub fn is_drift_version(text: &str) -> bool {
    (1..=MAX_DRIFT_VERSION).contains(&text.len())
        && text
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b".+~:_-".contains(&b))
}

/// The most bytes of a version in a drift report.
pub const MAX_DRIFT_VERSION: usize = 128;

/// The most services a heartbeat lists, and a services file defines. A host runs its legacy service and a
/// handful of daemons beside it; sixteen leaves room for all of them, and a list longer than
/// that is a mistake or an attack, not a farm.
pub const MAX_SERVICES: usize = 16;

fn services_text<'de, D: serde::Deserializer<'de>>(
    d: D,
) -> Result<Option<Vec<ServiceBeat>>, D::Error> {
    use serde::de::Error;
    let Some(beats) = Option::<Vec<ServiceBeat>>::deserialize(d)? else {
        return Ok(None);
    };
    if beats.len() > MAX_SERVICES {
        return Err(D::Error::custom("too many services"));
    }
    for (i, beat) in beats.iter().enumerate() {
        if !is_service_name(&beat.name) {
            return Err(D::Error::custom("not a service name"));
        }
        if beats[..i].iter().any(|b| b.name == beat.name) {
            return Err(D::Error::custom("a service is listed twice"));
        }
    }
    Ok(Some(beats))
}

/// A heartbeat as the coordinator reads it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HeartbeatRead {
    /// The heartbeat. A field that was dropped is `None` (or empty, for a list).
    pub beat: Heartbeat,
    /// Why the `services` list was dropped, if it was.
    pub services_dropped: Option<String>,
    /// Why one of the optional facts (`agent_features`, `step`, `commit`, `step_secs`,
    /// `promotion_pending`, `deferred`, `agent`) was dropped, if one was.
    pub extras_dropped: Option<String>,
    /// The names of the facts `extras_dropped` is about, sorted, each once: `step`, `commit`,
    /// `step_secs`, `promotion_pending`, `deferred`, `agent` or `agent_features`, whether the bad one
    /// was at the top level or in a service entry.
    pub extras_dropped_facts: Vec<&'static str>,
}

/// Reads a heartbeat, keeping a host whose `services` list, or one of its optional facts, is
/// bad.
///
/// A bad list (see [`Heartbeat::services`]) is dropped and the rest is read, so the host is
/// answered as a legacy-service-only host and its legacy updates go on. A bad optional fact is
/// dropped the same way, on its own: a host never loses its legacy updates to a field the
/// coordinator could do without. Anything else that is wrong with the heartbeat is an error, as
/// for [`Heartbeat`].
///
/// `legacy` is the legacy service (the coordinator's `--legacy-service`), whose state is the
/// top level of a heartbeat and so is no entry of its list: a list that names it is dropped
/// like a bad one, with the reason `<name> is the top level of a heartbeat, not a service`.
/// With `None` no name is reserved. The name is not applied to a heartbeat that announces
/// [`ORDER_FEATURE`] in `agent_features`: its top level is the agent itself, so a list that
/// names the legacy service is kept.
///
/// # Errors
/// The strict read's error: the bytes are no heartbeat, with or without the dropped fields.
pub fn read_heartbeat(
    bytes: &[u8],
    legacy: Option<&str>,
) -> Result<HeartbeatRead, serde_json::Error> {
    let mut read = match serde_json::from_slice::<Heartbeat>(bytes) {
        Ok(beat) => HeartbeatRead {
            beat,
            services_dropped: None,
            extras_dropped: None,
            extras_dropped_facts: Vec::new(),
        },
        Err(why) => {
            let Some(read) = without_droppable(bytes) else {
                return Err(why);
            };
            if read.services_dropped.is_none() && read.extras_dropped.is_none() {
                // Nothing the loose read dropped explains the refusal.
                return Err(why);
            }
            read
        }
    };
    if let Some(name) = legacy
        && !read.beat.agent_features.iter().any(|f| f == ORDER_FEATURE)
    {
        drop_legacy_entry(&mut read, name);
    }
    Ok(read)
}

/// Drops the `services` list of `read` if it names `legacy`. A list that is still there has
/// not been dropped for another reason, so its reason is the only one.
fn drop_legacy_entry(read: &mut HeartbeatRead, legacy: &str) {
    let names_it = read
        .beat
        .services
        .as_ref()
        .is_some_and(|list| list.iter().any(|beat| beat.name == legacy));
    if names_it {
        read.beat.services = None;
        read.services_dropped = Some(format!(
            "{legacy} is the top level of a heartbeat, not a service"
        ));
    }
}

/// A [`Heartbeat`] whose droppable values are not read yet: it reads every other field as
/// [`Heartbeat`] does, duplicate keys included.
#[derive(Deserialize)]
struct HeartbeatLoose {
    #[serde(with = "platform_text")]
    platform: Platform,
    version: Version,
    health: Health,
    #[serde(default)]
    last_update: Option<UpdateResult>,
    #[serde(default)]
    updating: Option<Version>,
    #[serde(default)]
    services: Option<serde_json::Value>,
    #[serde(default)]
    agent_features: Option<serde_json::Value>,
    #[serde(default)]
    step: Option<serde_json::Value>,
    #[serde(default)]
    commit: Option<serde_json::Value>,
    #[serde(default)]
    step_secs: Option<serde_json::Value>,
    #[serde(default)]
    promotion_pending: Option<serde_json::Value>,
    #[serde(default)]
    deferred: Option<serde_json::Value>,
    #[serde(default)]
    agent: Option<serde_json::Value>,
    // Read as the strict read reads them: a bad value is `None` there too, never a refusal.
    #[serde(default, deserialize_with = "lenient")]
    sent_unix: Option<u64>,
    #[serde(default, deserialize_with = "lenient")]
    cert_not_after_unix: Option<u64>,
    #[serde(default, deserialize_with = "renew_error_text")]
    last_renew_error: Option<String>,
    #[serde(default, deserialize_with = "lenient")]
    record_try: Option<u64>,
    #[serde(default, deserialize_with = "lenient")]
    local_halt: Option<LocalHalt>,
    #[serde(default, deserialize_with = "lenient")]
    maintenance: Option<String>,
}

/// One droppable value read as `T`: its default, and the reason, when it is bad.
fn loose<T: Default + serde::de::DeserializeOwned>(
    name: &'static str,
    value: Option<serde_json::Value>,
    why: &mut Vec<(&'static str, String)>,
) -> T {
    let Some(value) = value else {
        return T::default();
    };
    serde_json::from_value(value).unwrap_or_else(|e| {
        why.push((name, format!("{name}: {e}")));
        T::default()
    })
}

/// Removes from each entry of the `services` list in `value` every new fact that does not
/// read, and records it in `why` as `services[<name>].<fact>: <error>`. The structural rules
/// of the list (names, duplicates, the count) are left to [`services_text`], so a bad
/// fact costs that fact and never the host's services.
fn scrub_service_facts(value: &mut serde_json::Value, why: &mut Vec<(&'static str, String)>) {
    let Some(entries) = value.as_array_mut() else {
        return;
    };
    for entry in entries {
        let name = entry
            .get("name")
            .and_then(serde_json::Value::as_str)
            .unwrap_or_default()
            .to_owned();
        let Some(object) = entry.as_object_mut() else {
            continue;
        };
        for fact in [
            "step",
            "commit",
            "step_secs",
            "promotion_pending",
            "deferred",
        ] {
            let Some(fact_value) = object.get(fact).cloned() else {
                continue;
            };
            let read = match fact {
                "step" => serde_json::from_value::<Option<StepRun>>(fact_value).err(),
                "commit" => serde_json::from_value::<Option<CommitState>>(fact_value).err(),
                "step_secs" => step_secs_text(fact_value).err(),
                "promotion_pending" => or_default::<_, bool>(fact_value).err(),
                _ => serde_json::from_value::<Option<DeferredReport>>(fact_value).err(),
            };
            if let Some(error) = read {
                object.remove(fact);
                why.push((fact, format!("services[{name}].{fact}: {error}")));
            }
        }
    }
}

/// The heartbeat in `bytes` with each bad droppable value dropped, if what is left is a
/// heartbeat.
fn without_droppable(bytes: &[u8]) -> Option<HeartbeatRead> {
    let rest: HeartbeatLoose = serde_json::from_slice(bytes).ok()?;
    let mut extras = Vec::new();
    let mut services_why = Vec::new();
    let services = rest.services.and_then(|mut value| {
        scrub_service_facts(&mut value, &mut extras);
        services_text(value)
            .map_err(|e| services_why.push(e.to_string()))
            .ok()
            .flatten()
    });
    let beat = Heartbeat {
        platform: rest.platform,
        version: rest.version,
        health: rest.health,
        last_update: rest.last_update,
        updating: rest.updating,
        services,
        agent_features: features_text(rest.agent_features.unwrap_or_default())
            .map_err(|e| extras.push(("agent_features", format!("agent_features: {e}"))))
            .unwrap_or_default(),
        step: loose("step", rest.step, &mut extras),
        commit: loose("commit", rest.commit, &mut extras),
        step_secs: step_secs_text(rest.step_secs.unwrap_or_default())
            .map_err(|e| extras.push(("step_secs", format!("step_secs: {e}"))))
            .unwrap_or_default(),
        promotion_pending: loose("promotion_pending", rest.promotion_pending, &mut extras),
        deferred: loose("deferred", rest.deferred, &mut extras),
        agent: loose("agent", rest.agent, &mut extras),
        sent_unix: rest.sent_unix,
        cert_not_after_unix: rest.cert_not_after_unix,
        last_renew_error: rest.last_renew_error,
        record_try: rest.record_try,
        local_halt: rest.local_halt,
        maintenance: rest.maintenance,
    };
    let mut facts: Vec<&'static str> = extras.iter().map(|(fact, _)| *fact).collect();
    facts.sort_unstable();
    facts.dedup();
    let why: Vec<&str> = extras.iter().map(|(_, why)| why.as_str()).collect();
    Some(HeartbeatRead {
        beat,
        services_dropped: (!services_why.is_empty()).then(|| services_why.join("; ")),
        extras_dropped: (!why.is_empty()).then(|| why.join("; ")),
        extras_dropped_facts: facts,
    })
}

/// The coordinator's answer to a heartbeat.
///
/// Read strictly: a field other than `reply` and `version`, a `version` on `nothing`, or an
/// `update` with none is refused.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "reply", rename_all = "snake_case", try_from = "RawReply")]
pub enum Reply {
    /// Nothing to do.
    Nothing,
    /// Update to this version now.
    Update {
        /// The version, and nothing else of the release.
        version: Version,
    },
}

/// The reply to an updater that sent `services` in its heartbeat: [`Reply`], or an update
/// that names a service.
///
/// `Update` without a service is written and read exactly as [`Reply::Update`], and
/// `Nothing` as [`Reply::Nothing`]. An update with a `service` is a shape [`Reply`] refuses
/// (an updater that reads only [`Reply`] fails on the extra field), so the coordinator sends
/// it only to an updater that has sent `services`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "reply", rename_all = "snake_case", try_from = "RawServiceReply")]
pub enum ServiceReply {
    /// Nothing to do.
    Nothing,
    /// Update to this version now.
    Update {
        /// The service to update. `None` is the legacy service.
        #[serde(skip_serializing_if = "Option::is_none")]
        service: Option<String>,
        /// The version, and nothing else of the release.
        version: Version,
    },
}

impl From<Reply> for ServiceReply {
    fn from(reply: Reply) -> Self {
        match reply {
            Reply::Nothing => Self::Nothing,
            Reply::Update { version } => Self::Update {
                service: None,
                version,
            },
        }
    }
}

impl PartialEq<Reply> for ServiceReply {
    /// Whether this is that reply: the same answer about the legacy service.
    fn eq(&self, other: &Reply) -> bool {
        match (self, other) {
            (Self::Nothing, Reply::Nothing) => true,
            (
                Self::Update {
                    service: None,
                    version,
                },
                Reply::Update { version: other },
            ) => version == other,
            _ => false,
        }
    }
}

/// A service reply as it is read.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RawServiceReply {
    reply: String,
    service: Option<String>,
    version: Option<Version>,
}

impl ServiceReply {
    /// The reply the three fields of a service reply say, if they say one.
    pub(crate) fn from_parts(
        reply: String,
        service: Option<String>,
        version: Option<Version>,
    ) -> Result<Self, &'static str> {
        if service.as_deref().is_some_and(|s| !is_service_name(s)) {
            return Err("not a service name");
        }
        match (reply.as_str(), service, version) {
            ("nothing", None, None) => Ok(Self::Nothing),
            ("update", service, Some(version)) => Ok(Self::Update { service, version }),
            ("nothing", _, _) => Err("a reply of nothing carries no service or version"),
            ("update", _, None) => Err("an update reply carries a version"),
            _ => Err("not a reply: nothing or update"),
        }
    }
}

impl TryFrom<RawServiceReply> for ServiceReply {
    type Error = &'static str;

    fn try_from(raw: RawServiceReply) -> Result<Self, Self::Error> {
        Self::from_parts(raw.reply, raw.service, raw.version)
    }
}

/// A reply as it is read, before it is checked to be one of the two.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RawReply {
    reply: String,
    version: Option<Version>,
}

impl TryFrom<RawReply> for Reply {
    type Error = &'static str;

    fn try_from(raw: RawReply) -> Result<Self, Self::Error> {
        match (raw.reply.as_str(), raw.version) {
            ("nothing", None) => Ok(Self::Nothing),
            ("update", Some(version)) => Ok(Self::Update { version }),
            ("nothing", Some(_)) => Err("a reply of nothing carries no version"),
            ("update", None) => Err("an update reply carries a version"),
            _ => Err("not a reply: nothing or update"),
        }
    }
}

mod platform_text {
    use serde::{Deserialize, Deserializer, Serializer};

    use crate::names::Platform;

    pub fn serialize<S: Serializer>(platform: &Platform, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(platform.as_str())
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Platform, D::Error> {
        let text = String::deserialize(d)?;
        Platform::parse(&text).ok_or_else(|| {
            serde::de::Error::custom("not a platform: linux-x86_64, linux-arm64 or darwin-arm64")
        })
    }
}
