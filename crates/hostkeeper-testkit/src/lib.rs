//! The test helpers the crates of this workspace share. A dev-dependency only.
//!
//! - [`Scratch`]: a new directory a test owns, under a base the test names (its
//!   `CARGO_TARGET_TMPDIR`), never one already there, removed when it is dropped.
//!
//! - [`HookMode`]: the exit code and last line a fixture hook ends with, for each behaviour a
//!   test can pick.
//!
//! - [`fifo`]: a named pipe at a path, on Linux and on macOS alike: the file that is neither a
//!   regular file, a directory nor a link, which the tests of what refuses such a file make.
//!
//! - [`postgres_url`]: the URL of the Postgres server the coordinator's store tests run against,
//!   from the one variable CI's job sets: the one read of the environment in the tests, and none
//!   in any product code.
//!
//! - [`operator`]: the operator's side of the coordinator's API, the generated tonic clients
//!   over gRPC with TLS and the operator's bearer token, called from a test that is not async,
//!   and the canonical JSON of a reply.
//!
//! - [`programs`]: the path of each program a gate suite judges, its default the program cargo
//!   built, another build's named by a programs file, and a missing one refused by name.
//!
//! No helper opens a port, so there is no port helper.

pub mod operator;
pub mod programs;

use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

static NEXT: AtomicU64 = AtomicU64::new(0);

/// How many numbers one scratch directory tries before it gives up: far more than the stale
/// directories of one name a reused target directory holds, and few enough that a fault which
/// makes every try look taken fails the test at once instead of hanging it.
const ATTEMPTS: u64 = 1024;

/// The variable that names the tests' Postgres server, as `postgres://<user>@<host>:<port>/<db>`.
pub const POSTGRES_URL_VAR: &str = "HOSTKEEPER_TEST_POSTGRES_URL";

/// The URL of the tests' Postgres server ([`POSTGRES_URL_VAR`]).
///
/// # Panics
/// When the variable is not set or empty: a test that needs the server fails, saying how to
/// start one; it never skips.
#[must_use]
pub fn postgres_url() -> String {
    postgres_url_of(postgres_url_var())
}

#[expect(
    clippy::disallowed_methods,
    reason = "the tests' Postgres server is named by CI's job in one variable, read here and \
              nowhere else; no product code reads the environment (AGENTS.md S2), and a test \
              binary takes no flags of its own to name it by"
)]
fn postgres_url_var() -> Option<String> {
    std::env::var(POSTGRES_URL_VAR).ok()
}

/// The URL `value` names: what [`postgres_url`] answers for the variable's value.
///
/// # Panics
/// When `value` is none or blank.
#[must_use]
pub fn postgres_url_of(value: Option<String>) -> String {
    match value {
        Some(url) if !url.trim().is_empty() => url,
        _ => panic!(
            "{POSTGRES_URL_VAR} names no Postgres server: start one (for example `docker run \
             --rm -p 5432:5432 -e POSTGRES_HOST_AUTH_METHOD=trust postgres:16`) and set it to its \
             URL, as `postgres://postgres@127.0.0.1:5432/postgres`"
        ),
    }
}

/// Makes a named pipe at `path` with the permission bits `mode` (as the umask leaves them). An
/// error when `path` exists or its directory does not. rustix's `mknodat` and `mkfifoat` are not
/// built for macOS; this is the one way the workspace's tests make a FIFO on both.
pub fn fifo(path: &Path, mode: u16) -> io::Result<()> {
    let mode = nix::sys::stat::Mode::from_bits_truncate(nix::sys::stat::mode_t::from(mode));
    nix::unistd::mkfifo(path, mode).map_err(io::Error::from)
}

/// The fixture hook's behaviours a test can pick.
pub enum HookMode {
    /// `prepare` defers because the host holds live leases it will not cut: exit `75`, class
    /// `environment`, reason `leases_live`, a retry in a minute.
    DeferLeasesLive,
}

impl HookMode {
    /// The exit code the hook ends with.
    pub fn exit_code(&self) -> i32 {
        match self {
            HookMode::DeferLeasesLive => 75,
        }
    }

    /// The last line the hook writes to standard output.
    pub fn last_line(&self) -> &'static str {
        match self {
            HookMode::DeferLeasesLive => {
                r#"{"class":"environment","reason":"leases_live","retry_after_secs":60}"#
            }
        }
    }
}

/// A new, empty directory that one test owns, removed when it is dropped.
///
/// Its name is `<name>-<pid>-<n>`, with the process id and a number this process gives each
/// directory, both in base 36 to keep paths short (a unix socket's path must fit in 108 bytes).
/// The directory is created exclusively: when one of that name is already there (a run before
/// this one, with the same process id, left it in a target directory the next run reuses), the
/// next number is tried, so two tests, or two runs sharing one target directory, never get the
/// same directory and never remove one another's.
#[derive(Debug)]
pub struct Scratch(PathBuf);

impl Scratch {
    /// Creates `base/<name>-<pid>-<n>`, and `base` when it is missing, with the first number
    /// `n` whose directory is not there yet: a directory that already exists is passed over,
    /// never shared or emptied. `name` must stay one plain component of a path inside `base`:
    /// an empty name, or one holding a `/` (an absolute path, `..` above it, or a deeper path),
    /// is refused with `InvalidInput` before anything is made. Any other error than an existing
    /// directory (a base that is a file, a name too long for a path component) is returned.
    pub fn under(base: &Path, name: &str) -> io::Result<Scratch> {
        if name.is_empty() || name.contains('/') {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                format!("a scratch name is one plain path component, not {name:?}"),
            ));
        }
        let pid = base36(u64::from(std::process::id()));
        unique(base, &format!("{name}-{pid}"), &NEXT, ATTEMPTS)
    }

    /// The directory.
    pub fn path(&self) -> &Path {
        &self.0
    }
}

/// Creates `base`, when it is missing, and the new directory `base/<stem>-<n>`, `n` in base 36
/// taken from `next`: the first number whose directory `make` creates, a fresh number for each
/// try. After `attempts` numbers that were all taken, it fails with `AlreadyExists`, saying so:
/// the search never runs without end. `base` is made before the search, never in it: a base
/// that is a file fails `create_dir_all` with `AlreadyExists` too, which no number can get past.
fn unique(base: &Path, stem: &str, next: &AtomicU64, attempts: u64) -> io::Result<Scratch> {
    std::fs::create_dir_all(base)?;
    for _ in 0..attempts {
        let n = next.fetch_add(1, Ordering::Relaxed);
        match make(base, &format!("{stem}-{}", base36(n))) {
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
            made => return made,
        }
    }
    Err(io::Error::new(
        io::ErrorKind::AlreadyExists,
        format!(
            "no free scratch directory {}-<n> in {attempts} numbers",
            base.join(stem).display()
        ),
    ))
}

/// Creates the new directory `base/<leaf>` in the directory `base`.
fn make(base: &Path, leaf: &str) -> io::Result<Scratch> {
    let path = base.join(leaf);
    // `create_dir`, not `create_dir_all`: a directory that already exists is an error.
    std::fs::create_dir(&path)?;
    Ok(Scratch(path))
}

/// `n` in base 36, lower-case digits and letters, most significant first.
fn base36(mut n: u64) -> String {
    const DIGITS: &[u8; 36] = b"0123456789abcdefghijklmnopqrstuvwxyz";
    let mut out = Vec::new();
    loop {
        out.push(DIGITS[(n % 36) as usize]);
        n /= 36;
        if n == 0 {
            break;
        }
    }
    out.reverse();
    String::from_utf8_lossy(&out).into_owned()
}

impl Drop for Scratch {
    fn drop(&mut self) {
        // A directory that cannot be removed is left behind; no later test uses its name.
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Proves: the URL of the tests' server is the variable's value, and a value that is none or
    /// blank fails the test that needs the server, saying how to start one.
    ///
    /// Catches: a test that runs against no server, or skips, when the variable is not set.
    #[test]
    fn the_postgres_url_is_the_variables_and_none_fails_saying_how_to_start_one() {
        assert_eq!(
            postgres_url_of(Some("postgres://u@127.0.0.1:1/d".to_owned())),
            "postgres://u@127.0.0.1:1/d"
        );
        for value in [None, Some("  ".to_owned())] {
            let failed = std::panic::catch_unwind(|| postgres_url_of(value)).expect_err("fails");
            let said = failed.downcast_ref::<String>().cloned().unwrap_or_default();
            assert!(
                said.starts_with(
                    "HOSTKEEPER_TEST_POSTGRES_URL names no Postgres server: start one"
                ),
                "{said}"
            );
        }
    }

    /// The base of these tests: a directory beside the test binary, inside the target directory.
    fn base(name: &str) -> PathBuf {
        let exe = std::env::current_exe().expect("the test binary");
        exe.parent().expect("its directory").join(name)
    }

    /// Catches a fixture hook mode that exits or reports otherwise than a deferral for live
    /// leases: exit `75` and the exact last line, class, reason and retry time.
    #[test]
    fn the_leases_live_mode_defers_with_its_exit_code_and_last_line() {
        let mode = HookMode::DeferLeasesLive;
        assert_eq!(mode.exit_code(), 75);
        assert_eq!(
            mode.last_line(),
            r#"{"class":"environment","reason":"leases_live","retry_after_secs":60}"#
        );
    }

    /// Catches a `fifo` that makes another kind of file, or that passes over a path that already
    /// exists or whose directory is missing.
    #[test]
    fn fifo_makes_a_named_pipe_and_refuses_a_path_that_exists_or_has_no_directory() {
        use std::os::unix::fs::FileTypeExt;
        let dir = Scratch::under(&base("testkit-unit"), "fifo").expect("scratch");
        let pipe = dir.path().join("pipe");
        fifo(&pipe, 0o600).expect("a fifo");
        let meta = std::fs::symlink_metadata(&pipe).expect("its metadata");
        assert!(meta.file_type().is_fifo());
        assert_eq!(
            fifo(&pipe, 0o600).expect_err("it exists").kind(),
            io::ErrorKind::AlreadyExists
        );
        assert_eq!(
            fifo(&dir.path().join("missing/pipe"), 0o600)
                .expect_err("no directory")
                .kind(),
            io::ErrorKind::NotFound
        );
    }

    /// Catches two scratch directories of one name sharing a directory, so that one dropping
    /// (or one run starting) removes the other's files.
    #[test]
    fn two_scratch_directories_of_one_name_are_separate_and_drop_alone() {
        let base = base("testkit-unit");
        let a = Scratch::under(&base, "same").expect("first");
        let b = Scratch::under(&base, "same").expect("second");
        assert_ne!(a.path(), b.path());
        assert!(a.path().starts_with(&base));
        assert!(a.path().is_dir());
        std::fs::write(b.path().join("kept"), b"x").expect("write");
        let gone = a.path().to_path_buf();
        drop(a);
        assert!(!gone.exists());
        assert_eq!(std::fs::read(b.path().join("kept")).expect("read"), b"x");
    }

    /// Catches a name that leaves the base: an absolute name would replace it when joined, and
    /// `..` would climb out of it. Nothing is created for a refused name.
    #[test]
    fn a_name_that_is_not_one_plain_component_is_refused() {
        let parent = Scratch::under(&base("testkit-unit"), "names").expect("parent");
        for name in ["", "/abs", "../up", "a/b", "a/"] {
            let refused = Scratch::under(parent.path(), name).expect_err(name);
            assert_eq!(refused.kind(), io::ErrorKind::InvalidInput, "{name:?}");
            assert_eq!(
                refused.to_string(),
                format!("a scratch name is one plain path component, not {name:?}")
            );
        }
        let made: Vec<_> = std::fs::read_dir(parent.path()).expect("list").collect();
        assert!(made.is_empty(), "{made:?}");
        // A name that only starts with dots is one component and stays inside the base.
        let dots = Scratch::under(parent.path(), "..").expect("a plain name");
        assert_eq!(dots.path().parent(), Some(parent.path()));
    }

    /// Catches a scratch directory that already exists being shared or emptied: making it
    /// again is an error and leaves its contents as they were.
    #[test]
    fn an_existing_directory_is_refused_and_left_alone() {
        let parent = Scratch::under(&base("testkit-unit"), "existing").expect("parent");
        let first = make(parent.path(), "taken").expect("first");
        std::fs::write(first.path().join("kept"), b"x").expect("write");
        let refused = make(parent.path(), "taken").expect_err("taken");
        assert_eq!(refused.kind(), io::ErrorKind::AlreadyExists);
        assert_eq!(
            std::fs::read(first.path().join("kept")).expect("read"),
            b"x"
        );
    }

    /// Catches a stale directory of the same name (one a run before this one, with the same
    /// process id, left in a target directory the next run reuses) failing the new scratch
    /// directory, or being shared or emptied: the numbers it holds are passed over, the next
    /// free one is taken, and the stale directories keep their contents.
    #[test]
    fn a_stale_directory_of_the_same_name_is_passed_over_and_left_alone() {
        let parent = Scratch::under(&base("testkit-unit"), "stale").expect("parent");
        for stale in ["left-0", "left-1"] {
            std::fs::create_dir(parent.path().join(stale)).expect("a stale directory");
            std::fs::write(parent.path().join(stale).join("kept"), stale).expect("write");
        }
        let next = AtomicU64::new(0);
        let fresh = unique(parent.path(), "left", &next, ATTEMPTS).expect("a fresh directory");
        assert_eq!(fresh.path(), parent.path().join("left-2"));
        assert_eq!(next.load(Ordering::Relaxed), 3);
        let entries: Vec<_> = std::fs::read_dir(fresh.path()).expect("list").collect();
        assert!(entries.is_empty(), "{entries:?}");
        for stale in ["left-0", "left-1"] {
            let kept = std::fs::read(parent.path().join(stale).join("kept")).expect("read");
            assert_eq!(kept, stale.as_bytes());
        }
        drop(fresh);
        assert!(!parent.path().join("left-2").exists());
        assert!(parent.path().join("left-0").is_dir());
    }

    /// Catches parallel callers of one name sharing a directory, or one of them failing because
    /// another made its directory first: each of them gets a new directory of its own, through
    /// `under` (the process's own numbers) and through one shared number source whose first
    /// numbers stale directories hold, so that the callers race for the free ones.
    #[test]
    fn parallel_callers_of_one_name_each_get_their_own_directory() {
        const CALLERS: usize = 16;
        let parent = Scratch::under(&base("testkit-unit"), "parallel").expect("parent");
        for stale in 0..4 {
            std::fs::create_dir(parent.path().join(format!("raced-{stale}"))).expect("stale");
        }
        let next = AtomicU64::new(0);
        let made: Vec<Scratch> = std::thread::scope(|scope| {
            let callers: Vec<_> = (0..2 * CALLERS)
                .map(|i| {
                    let (parent, next) = (parent.path(), &next);
                    scope.spawn(move || {
                        if i % 2 == 0 {
                            Scratch::under(parent, "raced")
                        } else {
                            unique(parent, "raced", next, ATTEMPTS)
                        }
                    })
                })
                .collect();
            callers
                .into_iter()
                .map(|c| c.join().expect("the caller").expect("its directory"))
                .collect()
        });
        let paths: std::collections::BTreeSet<_> = made.iter().map(|s| s.path()).collect();
        assert_eq!(paths.len(), 2 * CALLERS, "{paths:?}");
        for path in &paths {
            assert_eq!(path.parent(), Some(parent.path()));
            assert!(path.is_dir(), "{path:?}");
            for stale in 0..4 {
                assert_ne!(*path, parent.path().join(format!("raced-{stale}")));
            }
        }
    }

    /// Catches a search that runs without end when every number it tries is taken: after its
    /// attempts it fails with `AlreadyExists`, naming the directory, having taken exactly that
    /// many numbers and made nothing.
    #[test]
    fn a_search_whose_every_number_is_taken_fails_after_its_attempts() {
        let parent = Scratch::under(&base("testkit-unit"), "full").expect("parent");
        for taken in ["full-0", "full-1", "full-2"] {
            std::fs::create_dir(parent.path().join(taken)).expect("a taken directory");
        }
        let next = AtomicU64::new(0);
        let refused = unique(parent.path(), "full", &next, 3).expect_err("all taken");
        assert_eq!(refused.kind(), io::ErrorKind::AlreadyExists);
        assert_eq!(
            refused.to_string(),
            format!(
                "no free scratch directory {}-<n> in 3 numbers",
                parent.path().join("full").display()
            )
        );
        assert_eq!(next.load(Ordering::Relaxed), 3);
        let made = std::fs::read_dir(parent.path()).expect("list").count();
        assert_eq!(made, 3);
    }

    /// Catches an error other than an existing directory being retried with the next number
    /// (a search that never ends) or reported as made: a name too long for one path component
    /// fails at the first number.
    #[test]
    fn an_error_other_than_an_existing_directory_ends_the_search() {
        let parent = Scratch::under(&base("testkit-unit"), "too-long").expect("parent");
        let next = AtomicU64::new(0);
        let refused =
            unique(parent.path(), &"n".repeat(300), &next, ATTEMPTS).expect_err("too long");
        assert_ne!(refused.kind(), io::ErrorKind::AlreadyExists, "{refused}");
        assert_eq!(next.load(Ordering::Relaxed), 1);
        let made: Vec<_> = std::fs::read_dir(parent.path()).expect("list").collect();
        assert!(made.is_empty(), "{made:?}");
    }

    /// Catches a name that grows a unix socket's path past its limit, or that two numbers
    /// share: each number has one short spelling.
    #[test]
    fn numbers_are_spelled_in_base_36() {
        let cases = [
            (0, "0"),
            (35, "z"),
            (36, "10"),
            (1295, "zz"),
            (4_194_304, "2hwcg"),
        ];
        for (n, spelled) in cases {
            assert_eq!(base36(n), spelled, "{n}");
        }
        assert_eq!(base36(u64::MAX), "3w5e11264sgsf");
    }

    /// Catches a scratch directory made inside something that is not a directory being
    /// reported as made.
    #[test]
    fn a_base_that_is_a_file_is_an_error() {
        let parent = Scratch::under(&base("testkit-unit"), "file-base").expect("parent");
        let file = parent.path().join("a-file");
        std::fs::write(&file, b"x").expect("write");
        let refused = Scratch::under(&file, "inside").expect_err("a file is no base");
        assert_ne!(refused.kind(), io::ErrorKind::NotFound, "{refused}");
        // `create_dir_all` reports a file in the way as `AlreadyExists`: that error ends the
        // call at once, taking no number, rather than sending it on to the next one for good.
        let next = AtomicU64::new(0);
        let refused = unique(&file, "inside", &next, ATTEMPTS).expect_err("a file is no base");
        assert_ne!(refused.kind(), io::ErrorKind::NotFound, "{refused}");
        assert_eq!(next.load(Ordering::Relaxed), 0);
    }
}
