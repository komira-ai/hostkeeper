//! `deb-gzip --deb <file> --out <file>`: a Debian package written again with each of its zstd
//! members (`control.tar.zst`, `data.tar.zst`, as Ubuntu builds its packages) as gzip
//! (`control.tar.gz`, `data.tar.gz`), for buildrules' black-box runner, which unpacks a data
//! member that is plain, gzip or xz and refuses zstd. The service-manager contract's guest
//! packages are Ubuntu's, so its VM tests put them onto the guest through this verb
//! (`crates/hostkeeper-privileged/BUCK`).
//!
//! The package is an `ar` archive. Every member keeps its place, its time, its owner, its group and
//! its mode; a member whose name ends in `.zst` gets the name with `.gz` in its place and the same
//! tar, decompressed and compressed again as gzip, with no file name and no time in its header, so
//! one package always gives the same bytes. Any other member is copied as it is. A package with no
//! zstd member is written unchanged.

use std::io;
use std::path::{Path, PathBuf};

use flate2::Compression;
use flate2::write::GzEncoder;
use ruzstd::decoding::StreamingDecoder;

/// The magic of an `ar` archive.
const MAGIC: &[u8] = b"!<arch>\n";
/// The length of the header of an `ar` member.
const HEADER: usize = 60;
/// Where the name, the size and the end mark of a member's header are.
const NAME: std::ops::Range<usize> = 0..16;
const SIZE: std::ops::Range<usize> = 48..58;
const END: &[u8] = b"`\n";

/// Why `deb-gzip` failed.
#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub(crate) enum Error {
    /// The package could not be read.
    #[error("deb-gzip: {path:?}: {why}")]
    Read {
        /// The package.
        path: PathBuf,
        /// The system's reason.
        why: String,
    },
    /// The package is not an `ar` archive this verb can rewrite.
    #[error("deb-gzip: {path:?} is not a Debian package it can rewrite: {why}")]
    NotDeb {
        /// The package.
        path: PathBuf,
        /// What is wrong in it.
        why: String,
    },
    /// The package written again could not be written.
    #[error("deb-gzip: {path:?}: {why}")]
    Write {
        /// The file it was to be written to.
        path: PathBuf,
        /// The system's reason.
        why: String,
    },
}

/// Writes the package `deb` to `out` with each zstd member as gzip; the line that says what it
/// changed.
///
/// # Errors
/// `deb` cannot be read, is not a package [`repack`] can rewrite, or `out` cannot be written.
pub(crate) fn run(deb: &Path, out: &Path) -> Result<String, Error> {
    let bytes = std::fs::read(deb).map_err(|e| Error::Read {
        path: deb.to_owned(),
        why: e.to_string(),
    })?;
    let (repacked, renamed) = repack(&bytes).map_err(|why| Error::NotDeb {
        path: deb.to_owned(),
        why,
    })?;
    std::fs::write(out, repacked).map_err(|e| Error::Write {
        path: out.to_owned(),
        why: e.to_string(),
    })?;
    let what = if renamed.is_empty() {
        "no zstd member, copied as it is".to_owned()
    } else {
        renamed.join(", ")
    };
    Ok(format!("deb-gzip: {}: {what}", out.display()))
}

/// The `ar` archive `bytes` with each member named `*.zst` written again as `*.gz`, and what was
/// renamed (`data.tar.zst -> data.tar.gz`), in the archive's order.
///
/// # Errors
/// No `ar` magic, a member header cut short or without its end mark, a size that is not a
/// number, a member cut short, or a `.zst` member that is not zstd.
pub(crate) fn repack(bytes: &[u8]) -> Result<(Vec<u8>, Vec<String>), String> {
    let mut rest = bytes
        .strip_prefix(MAGIC)
        .ok_or("it does not start with the ar magic `!<arch>`")?;
    let mut out = MAGIC.to_vec();
    let mut renamed = Vec::new();
    while !rest.is_empty() {
        let header = rest.get(..HEADER).ok_or("a member's header is cut short")?;
        if &header[HEADER - END.len()..] != END {
            return Err("a member's header has no end mark".to_owned());
        }
        let field = |range: std::ops::Range<usize>| String::from_utf8_lossy(&header[range]);
        let name = field(NAME).trim_end().trim_end_matches('/').to_owned();
        let size: usize = field(SIZE)
            .trim()
            .parse()
            .map_err(|_| format!("the member {name}'s size {:?} is not a number", field(SIZE)))?;
        let body = rest
            .get(HEADER..HEADER + size)
            .ok_or_else(|| format!("the member {name} is cut short"))?;
        // A member of odd size is followed by one byte of padding, which the last may lack.
        rest = rest.get(HEADER + size + size % 2..).unwrap_or_default();
        match name.strip_suffix(".zst") {
            Some(stem) => {
                let gz = gzip_of_zstd(body).map_err(|why| format!("the member {name}: {why}"))?;
                let gz_name = format!("{stem}.gz");
                let mut new_header = format!("{gz_name:<16}").into_bytes();
                new_header.extend_from_slice(&header[NAME.end..SIZE.start]);
                new_header.extend(format!("{:<10}", gz.len()).into_bytes());
                new_header.extend_from_slice(END);
                push_member(&mut out, &new_header, &gz);
                renamed.push(format!("{name} -> {gz_name}"));
            }
            None => push_member(&mut out, header, body),
        }
    }
    Ok((out, renamed))
}

/// Appends the member `header` and `body` to `out`, with its padding byte when `body` is odd.
fn push_member(out: &mut Vec<u8>, header: &[u8], body: &[u8]) {
    out.extend_from_slice(header);
    out.extend_from_slice(body);
    if body.len() % 2 == 1 {
        out.push(b'\n');
    }
}

/// The gzip of what the zstd stream `zst` holds, with no file name and no time in its header.
fn gzip_of_zstd(zst: &[u8]) -> Result<Vec<u8>, String> {
    let mut decoder = StreamingDecoder::new(zst).map_err(|e| format!("not zstd: {e}"))?;
    let mut gz = GzEncoder::new(Vec::new(), Compression::default());
    io::copy(&mut decoder, &mut gz)
        .and_then(|_| gz.finish())
        .map_err(|e| format!("its zstd cannot be read: {e}"))
}

#[cfg(test)]
mod tests;
