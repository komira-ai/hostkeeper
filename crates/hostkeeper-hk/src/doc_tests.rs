//! `docs/operator-cli.md`, the hand-written page of `hk`, against the code: its table of the
//! global flags and its table of the exit codes say what `hk` does. The page is not generated;
//! these tests only check what it claims.

use crate::table::{DEFAULT_TIMEOUT_SECS, EXIT_CODES, GLOBALS, MEANINGS};

/// The page as it is checked in.
const PAGE: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../docs/operator-cli.md"
));

/// The rows of the table between `<!-- name -->` and `<!-- /name -->` in `page`, its header and
/// its rule left out, each row as its cells; `None` when a marker is missing.
fn rows(page: &str, name: &str) -> Option<Vec<Vec<String>>> {
    let (_, after) = page.split_once(&format!("<!-- {name} -->"))?;
    let (table, _) = after.split_once(&format!("<!-- /{name} -->"))?;
    Some(
        table
            .lines()
            .filter(|line| line.starts_with('|'))
            .skip(2)
            .map(|line| {
                let inner = line.trim_end().trim_start_matches('|');
                let inner = inner.strip_suffix('|').unwrap_or(inner);
                inner.split('|').map(|c| c.trim().to_owned()).collect()
            })
            .collect(),
    )
}

/// What the table `name` of the page holds and `want` does not: each row that differs, by its
/// number from 1, and a count of rows that differs.
fn compare(name: &str, found: Option<Vec<Vec<String>>>, want: &[Vec<String>]) -> Vec<String> {
    let Some(found) = found else {
        return vec![format!("no table {name}")];
    };
    let mut out = Vec::new();
    for (i, (found, want)) in found.iter().zip(want).enumerate() {
        if found != want {
            out.push(format!(
                "{name} row {}: {} is not {}",
                i + 1,
                found.join(" | "),
                want.join(" | ")
            ));
        }
    }
    if found.len() != want.len() {
        out.push(format!(
            "{name}: {} rows, the code has {}",
            found.len(),
            want.len()
        ));
    }
    out
}

/// Every way `page`'s two tables differ from the code: the global flags (`--help`'s order, the
/// value's name, and the default of `--timeout-secs`) and the exit codes (what each means, and the
/// gateway codes that end in it, `OK` left out as no error body names it).
fn differences(page: &str) -> Vec<String> {
    let globals: Vec<Vec<String>> = GLOBALS
        .iter()
        .map(|g| {
            let default = if g.flag == "timeout-secs" {
                DEFAULT_TIMEOUT_SECS.to_string()
            } else {
                String::new()
            };
            vec![format!("`--{}`", g.flag), g.value.to_owned(), default]
        })
        .collect();
    let exits: Vec<Vec<String>> = MEANINGS
        .iter()
        .map(|(code, meaning)| {
            let names: Vec<&str> = EXIT_CODES
                .iter()
                .filter(|(name, exit)| exit == code && *name != "OK")
                .map(|(name, _)| *name)
                .collect();
            vec![code.to_string(), (*meaning).to_owned(), names.join(", ")]
        })
        .collect();
    let mut out = compare("global-flags", rows(page, "global-flags"), &globals);
    out.extend(compare("exit-codes", rows(page, "exit-codes"), &exits));
    out
}

/// Proves: the page's tables of the global flags and of the exit codes are the code's. Catches a
/// default of `--timeout-secs`, a gateway code moved to another exit code, a flag added to `hk`
/// with no row, and a table whose marker is gone, each named.
#[test]
fn the_operator_cli_page_tables_equal_the_code() {
    assert_eq!(differences(PAGE), Vec::<String>::new());

    let timeout = PAGE.replace(
        "| `--timeout-secs` | SECONDS | 30 |",
        "| `--timeout-secs` | SECONDS | 60 |",
    );
    assert_eq!(
        differences(&timeout),
        [
            "global-flags row 7: `--timeout-secs` | SECONDS | 60 is not `--timeout-secs` | SECONDS | 30"
        ]
    );

    let moved = PAGE.replace(
        "| PERMISSION_DENIED, UNAUTHENTICATED |",
        "| UNAUTHENTICATED |",
    );
    assert_eq!(
        differences(&moved),
        [
            "exit-codes row 4: 3 | the coordinator refused the caller: UNAUTHENTICATED or \
             PERMISSION_DENIED | UNAUTHENTICATED is not 3 | the coordinator refused the caller: \
             UNAUTHENTICATED or PERMISSION_DENIED | PERMISSION_DENIED, UNAUTHENTICATED"
        ]
    );

    let short = PAGE.replace("| `--version` | | |\n", "");
    assert_eq!(
        differences(&short),
        ["global-flags: 8 rows, the code has 9"]
    );

    let unmarked = PAGE.replace("<!-- /exit-codes -->", "");
    assert_eq!(differences(&unmarked), ["no table exit-codes"]);
    assert_eq!(
        differences(""),
        ["no table global-flags", "no table exit-codes"]
    );
}
