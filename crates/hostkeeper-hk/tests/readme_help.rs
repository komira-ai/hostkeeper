//! README.md's block that runs `hk --help`, against the `hk` of this commit.
//!
//! The docs site's build (`//:docs_blocks_README`, buildrules' docblocks) runs that block on the
//! farm and compares what it prints with the `output` fence after it, byte for byte; a block
//! passes only when it exits 0. This test holds the same two things in cargo's tests, the gate
//! of every pull request: `hk --help` exits 0 and prints exactly the fence. It also holds the
//! wrong-flag fixture `docs/tests/wrong_flag/index.md` (`//docs/tests:wrong_flag`, red by
//! design) to README.md's block with `--help` misspelt `--hlep`, and shows why that fixture's
//! block check is red: `hk --hlep` exits 2, so docblocks reports `exit 2, expected 0`.
//!
//! `hk` runs as docblocks runs a block: with no argument but the block's, in a fresh directory
//! that is also its HOME, and an environment of exactly `PATH`, `HOME`, `LC_ALL=C` and
//! `NO_COLOR=1`.

use std::path::Path;
use std::process::{Command, Output};

use hostkeeper_testkit::Scratch;

/// The README, read when the test is built.
const README: &str = include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "/../../README.md"));

/// The wrong-flag fixture's one page, read when the test is built.
const WRONG_FLAG: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../docs/tests/wrong_flag/index.md"
));

/// A block that runs `hk` and the output fence after it.
#[derive(Debug, PartialEq, Eq)]
struct HkBlock {
    /// The one line of the ```` ```sh ```` fence, which starts `hk `.
    command: String,
    /// What the ```` ```output ```` fence holds: each of its lines and one `\n` after it, as
    /// docblocks compares it.
    output: String,
}

/// The first ```` ```sh ```` block of `page` whose one line starts `hk `, and the
/// ```` ```output ```` fence after it (blank lines may come between); `None` when the page has
/// no such block or the block has no output fence.
fn hk_block(page: &str) -> Option<HkBlock> {
    let lines: Vec<&str> = page.lines().collect();
    let mut at = 0;
    while at + 2 < lines.len() {
        let is_block =
            lines[at] == "```sh" && lines[at + 1].starts_with("hk ") && lines[at + 2] == "```";
        if !is_block {
            at += 1;
            continue;
        }
        let command = lines[at + 1].to_owned();
        let mut next = at + 3;
        while next < lines.len() && lines[next].is_empty() {
            next += 1;
        }
        if lines.get(next) != Some(&"```output") {
            return None;
        }
        let mut output = String::new();
        for line in &lines[next + 1..] {
            if *line == "```" {
                return Some(HkBlock { command, output });
            }
            output.push_str(line);
            output.push('\n');
        }
        return None;
    }
    None
}

/// `command` (`hk` and its arguments) run as docblocks runs a block, in a fresh directory of its
/// own that is also its HOME.
fn run_as_a_block(command: &str) -> Output {
    let scratch = Scratch::under(Path::new(env!("CARGO_TARGET_TMPDIR")), "readme-help")
        .expect("a scratch directory");
    let mut words = command.split(' ');
    assert_eq!(words.next(), Some("hk"), "the block runs hk: {command}");
    Command::new(env!("CARGO_BIN_EXE_hk"))
        .args(words)
        .current_dir(scratch.path())
        .env_clear()
        .env("PATH", "/nonexistent")
        .env("HOME", scratch.path())
        .env("LC_ALL", "C")
        .env("NO_COLOR", "1")
        .output()
        .expect("hk runs")
}

#[test]
fn readme_block_runs_hk_help() {
    let block = hk_block(README)
        .expect("README.md has a ```sh block of one hk line and an ```output fence after it");
    assert_eq!(block.command, "hk --help");
}

#[test]
fn hk_help_exits_0_and_prints_exactly_the_readme_output_fence() {
    let block = hk_block(README).expect("README.md's hk block");
    let out = run_as_a_block(&block.command);
    assert_eq!(
        out.status.code(),
        Some(0),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert_eq!(String::from_utf8_lossy(&out.stdout), block.output);
}

#[test]
fn wrong_flag_fixture_is_the_readme_block_with_its_flag_misspelt() {
    let readme = hk_block(README).expect("README.md's hk block");
    let fixture = hk_block(WRONG_FLAG).expect("the fixture's hk block");
    assert_eq!(
        fixture,
        HkBlock {
            command: readme.command.replace("--help", "--hlep"),
            output: readme.output,
        }
    );
}

#[test]
fn misspelt_flag_exits_2_so_the_fixture_block_is_red() {
    let fixture = hk_block(WRONG_FLAG).expect("the fixture's hk block");
    let out = run_as_a_block(&fixture.command);
    assert_eq!(
        out.status.code(),
        Some(2),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert_ne!(String::from_utf8_lossy(&out.stdout), fixture.output);
}

#[test]
fn page_without_an_hk_block_has_none() {
    assert_eq!(
        hk_block("# A page\n\n```sh\nls\n```\n\n```output\nx\n```\n"),
        None
    );
}

#[test]
fn hk_block_without_an_output_fence_is_none() {
    assert_eq!(
        hk_block("# A page\n\n```sh\nhk --help\n```\n\nText.\n"),
        None
    );
}

#[test]
fn unclosed_output_fence_is_none() {
    assert_eq!(hk_block("```sh\nhk --help\n```\n```output\nusage\n"), None);
}

#[test]
fn output_fence_after_blank_lines_is_read_line_by_line() {
    assert_eq!(
        hk_block("```sh\nhk --version\n```\n\n\n```output\nhk 1\n\nx\n```\n"),
        Some(HkBlock {
            command: "hk --version".to_owned(),
            output: "hk 1\n\nx\n".to_owned(),
        })
    );
}
