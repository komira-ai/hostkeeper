//! The `--params <file>` table.
//!
//! The manifest's `[params]` table is opaque to the updater: it checks that every value
//! is a scalar, writes the table to a file and passes the file's path. The file is TOML, a flat
//! table of scalars. The updater adds one reserved key, [`PROMOTION_CEILING_KEY`], the one
//! ceiling on a pending promotion, which the hook must not itself fail for.
//!
//! The updater writes more reserved keys, all in the namespace `updater.`, which a hook only
//! reads: [`STAGED_RELEASE_KEY`], [`PREVIOUS_RELEASE_KEY`] (absent on a first install),
//! [`TARGET_VERSION_KEY`], [`PREVIOUS_VERSION_KEY`] (absent on a first install) and
//! [`ARTIFACT_DIGEST_KEY`], the `sha256:<64 lowercase hex>` identity of the verified artifact: a
//! hook keys its record on it and does not use it to verify the artifact again. The staged
//! release equals the argument of `prepare`. The params file of a `drain` or a `resume` holds,
//! besides the manifest's own table, [`SERVICE_KEY`], [`RUN_ID_KEY`] (the maintenance run the
//! step is part of) and, for a `drain` with a deadline, [`DRAIN_DEADLINE_KEY`]. The params file of
//! the boot step a force runs after its switch holds [`AFTER_FORCE_KEY`] (`true`), and so does
//! that of an update when a force of the service ran since the hook last ran a step to its exit: any other update the hook's record holds is over, and the
//! hook sets its record at rest rather than refusing the params. The manifest's own `[params]` may not set any
//! `updater.*` key: [`Params::parse_declared`] refuses it. **A hook still validates every one of
//! these values against its own record directory and the manifest it
//! shipped with**: they come from a file, and a value read from a file is untrusted input.
//!
//! The reserved key contains a dot, so in the file it is a quoted key:
//! `"updater.promotion_ceiling_secs" = 3600`. Written bare, TOML makes it a table `updater`, which
//! is not a scalar and is refused.

use std::collections::BTreeMap;
use std::io;
use std::path::{Path, PathBuf};

use serde::Serialize;

/// The reserved key the updater sets from `promotion_ceiling_secs` in the manifest's `[hook]`
/// table.
pub const PROMOTION_CEILING_KEY: &str = "updater.promotion_ceiling_secs";

/// The absolute path of the verified staged release tree.
pub const STAGED_RELEASE_KEY: &str = "updater.staged_release";
/// The absolute path of the previous release; absent on a first install.
pub const PREVIOUS_RELEASE_KEY: &str = "updater.previous_release";
/// The version being installed.
pub const TARGET_VERSION_KEY: &str = "updater.target_version";
/// The version it replaces; absent on a first install.
pub const PREVIOUS_VERSION_KEY: &str = "updater.previous_version";
/// The digest of the artifact the updater verified, `sha256:<64 lowercase hex>`.
pub const ARTIFACT_DIGEST_KEY: &str = "updater.artifact_digest";
/// The service a `drain` or a `resume` is run for.
pub const SERVICE_KEY: &str = "updater.service";
/// The maintenance run a `drain` or a `resume` is part of: the same for the `drain` and the
/// `resume` of one host's turn.
pub const RUN_ID_KEY: &str = "updater.run_id";
/// The deadline of a `drain`: a whole number of seconds since the Unix epoch, not negative. Once
/// the host's clock reads it or later and work is left, the hook resumes the service, cuts no
/// work, and exits `75`. Absent: no deadline, and the `drain` waits for the work to end.
pub const DRAIN_DEADLINE_KEY: &str = "updater.drain_deadline_unix";
/// `true` in the params file of the boot step a force runs once it has switched the service, and
/// in that of an update when a force of the service ran since the hook last ran a step of an
/// update to its exit; absent otherwise. The force stopped any update
/// the hook's record holds, and no step of it runs again: a hook that finds another update in
/// flight or committed in its record sets the record at rest, from what the host runs now,
/// instead of refusing the params. Any value but a boolean is refused.
pub const AFTER_FORCE_KEY: &str = "updater.after_force";
/// The reserved keys whose value is text.
const TEXT_KEYS: [&str; 7] = [
    ARTIFACT_DIGEST_KEY,
    STAGED_RELEASE_KEY,
    PREVIOUS_RELEASE_KEY,
    TARGET_VERSION_KEY,
    PREVIOUS_VERSION_KEY,
    SERVICE_KEY,
    RUN_ID_KEY,
];
/// The namespace of the keys only the updater writes.
const RESERVED_PREFIX: &str = "updater.";

/// One value of the table.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(untagged)]
pub enum Scalar {
    Bool(bool),
    Integer(i64),
    Float(f64),
    Text(String),
}

/// Why a params file was refused.
#[derive(Debug, thiserror::Error)]
pub enum ParamsError {
    #[error("cannot read the params file: {0}")]
    Read(#[from] io::Error),
    #[error("the params file is not a TOML table: {0}")]
    Syntax(String),
    #[error("params key {0:?} is not a scalar (a dotted key must be quoted)")]
    NotScalar(String),
    #[error("{PROMOTION_CEILING_KEY} must be a whole number of seconds, not negative")]
    BadCeiling,
    #[error(
        "{DRAIN_DEADLINE_KEY} must be a whole number of seconds since the Unix epoch, not negative"
    )]
    BadDrainDeadline,
    #[error("reserved key {0:?} must be text")]
    BadReserved(String),
    #[error("{AFTER_FORCE_KEY} must be a boolean")]
    BadAfterForce,
    #[error(
        "updater.previous_release and updater.previous_version go together: a first install has neither, an update both"
    )]
    PreviousPair,
    #[error("updater.artifact_digest must be sha256: and 64 lowercase hex digits, not {0:?}")]
    BadDigest(String),
    #[error("params key {0:?} must be an absolute path")]
    NotAbsolute(String),
    #[error("params key {0:?} is in the namespace `updater.`, which only the updater writes")]
    ReservedKey(String),
}

/// A flat table of scalars.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Params(BTreeMap<String, Scalar>);

impl Params {
    /// Reads a params file.
    pub fn read(path: &Path) -> Result<Params, ParamsError> {
        Params::parse(&std::fs::read_to_string(path)?)
    }

    /// Reads the manifest's own `[params]` table, which may not set any `updater.*` key.
    pub fn parse_declared(text: &str) -> Result<Params, ParamsError> {
        let params = Params::parse(text)?;
        match params.0.keys().find(|key| key.starts_with(RESERVED_PREFIX)) {
            Some(key) => Err(ParamsError::ReservedKey(key.clone())),
            None => Ok(params),
        }
    }

    /// Reads the text of a params file, as the updater wrote it.
    pub fn parse(text: &str) -> Result<Params, ParamsError> {
        let table: toml::Table = text
            .parse()
            .map_err(|e: toml::de::Error| ParamsError::Syntax(e.message().to_owned()))?;
        let mut values = BTreeMap::new();
        for (key, value) in table {
            let scalar = match value {
                toml::Value::Boolean(b) => Scalar::Bool(b),
                toml::Value::Integer(n) => Scalar::Integer(n),
                toml::Value::Float(f) => Scalar::Float(f),
                toml::Value::String(s) => Scalar::Text(s),
                _ => return Err(ParamsError::NotScalar(key)),
            };
            values.insert(key, scalar);
        }
        let params = Params(values);
        if params.0.contains_key(PROMOTION_CEILING_KEY) && params.promotion_ceiling_secs().is_none()
        {
            return Err(ParamsError::BadCeiling);
        }
        if params.0.contains_key(DRAIN_DEADLINE_KEY) && params.drain_deadline_unix().is_none() {
            return Err(ParamsError::BadDrainDeadline);
        }
        if params
            .0
            .get(AFTER_FORCE_KEY)
            .is_some_and(|v| !matches!(v, Scalar::Bool(_)))
        {
            return Err(ParamsError::BadAfterForce);
        }
        if let Some(key) = TEXT_KEYS.into_iter().find(|key| {
            params
                .0
                .get(*key)
                .is_some_and(|v| !matches!(v, Scalar::Text(_)))
        }) {
            return Err(ParamsError::BadReserved(key.to_owned()));
        }
        params.validate()?;
        Ok(params)
    }

    /// What the updater checks before it writes the file: a first install has neither previous
    /// release nor previous version, an update has both.
    pub fn validate(&self) -> Result<(), ParamsError> {
        if self.get(PREVIOUS_RELEASE_KEY).is_some() != self.get(PREVIOUS_VERSION_KEY).is_some() {
            return Err(ParamsError::PreviousPair);
        }
        self.artifact_digest()?;
        for key in [STAGED_RELEASE_KEY, PREVIOUS_RELEASE_KEY] {
            if self
                .text(key)
                .is_some_and(|path| !Path::new(path).is_absolute())
            {
                return Err(ParamsError::NotAbsolute(key.to_owned()));
            }
        }
        Ok(())
    }

    /// The table as the file the updater writes.
    pub fn to_toml(&self) -> String {
        // A flat map of scalars always serializes; an empty table is the empty file.
        toml::to_string(&self.0).unwrap_or_default()
    }

    /// Sets a value.
    pub fn insert(&mut self, key: &str, value: Scalar) {
        self.0.insert(key.to_owned(), value);
    }

    /// Sets the reserved ceiling.
    pub fn with_promotion_ceiling_secs(mut self, secs: u64) -> Params {
        self.insert(
            PROMOTION_CEILING_KEY,
            Scalar::Integer(i64::try_from(secs).unwrap_or(i64::MAX)),
        );
        self
    }

    pub fn get(&self, key: &str) -> Option<&Scalar> {
        self.0.get(key)
    }

    /// A whole, non-negative number.
    pub fn get_u64(&self, key: &str) -> Option<u64> {
        match self.get(key) {
            Some(Scalar::Integer(n)) => u64::try_from(*n).ok(),
            _ => None,
        }
    }

    pub fn get_bool(&self, key: &str) -> Option<bool> {
        match self.get(key) {
            Some(Scalar::Bool(b)) => Some(*b),
            _ => None,
        }
    }

    /// The reserved ceiling, when the updater set it.
    pub fn promotion_ceiling_secs(&self) -> Option<u64> {
        self.get_u64(PROMOTION_CEILING_KEY)
    }

    fn text(&self, key: &str) -> Option<&str> {
        match self.get(key) {
            Some(Scalar::Text(text)) => Some(text),
            _ => None,
        }
    }

    /// The verified staged release tree: the argument of `prepare`.
    pub fn staged_release(&self) -> Option<PathBuf> {
        self.text(STAGED_RELEASE_KEY).map(PathBuf::from)
    }

    /// The previous release; `None` on a first install.
    pub fn previous_release(&self) -> Option<PathBuf> {
        self.text(PREVIOUS_RELEASE_KEY).map(PathBuf::from)
    }

    /// The version being installed.
    pub fn target_version(&self) -> Option<&str> {
        self.text(TARGET_VERSION_KEY)
    }

    /// The version it replaces; `None` on a first install.
    pub fn previous_version(&self) -> Option<&str> {
        self.text(PREVIOUS_VERSION_KEY)
    }

    /// The service of a `drain` or a `resume`.
    pub fn service(&self) -> Option<&str> {
        self.text(SERVICE_KEY)
    }

    /// The maintenance run of a `drain` or a `resume`.
    pub fn run_id(&self) -> Option<&str> {
        self.text(RUN_ID_KEY)
    }

    /// Whether a hookless force of the service ran since the hook last ran a step of an update to
    /// its exit ([`AFTER_FORCE_KEY`]): `false` when the key is absent.
    pub fn after_force(&self) -> bool {
        self.get_bool(AFTER_FORCE_KEY) == Some(true)
    }

    /// The deadline of a `drain`, in seconds since the Unix epoch; `None` for no deadline.
    pub fn drain_deadline_unix(&self) -> Option<u64> {
        self.get_u64(DRAIN_DEADLINE_KEY)
    }

    /// The identity of the verified artifact, `sha256:<64 lowercase hex>`, which a hook keys its
    /// record on (it is not for verifying the artifact again). `Ok(None)` when absent; any
    /// other shape is refused.
    pub fn artifact_digest(&self) -> Result<Option<&str>, ParamsError> {
        let Some(digest) = self.text(ARTIFACT_DIGEST_KEY) else {
            return Ok(None);
        };
        let hex = digest.strip_prefix("sha256:").unwrap_or("");
        let shaped = hex.len() == 64 && hex.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'));
        if shaped {
            Ok(Some(digest))
        } else {
            Err(ParamsError::BadDigest(digest.to_owned()))
        }
    }
}

#[cfg(test)]
#[path = "params_tests.rs"]
mod tests;
