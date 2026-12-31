//! The seed volume `pxe seed-image` writes ([`crate::seed_image`]): an ISO 9660 image (ECMA-119)
//! whose volume identifier is [`VOLUME_LABEL`], `CIDATA`, the label a NoCloud datasource looks
//! for, holding at its root exactly `user-data`, `meta-data` and the platform's deb as
//! [`VOLUME_DEB`]. Each file is found by its Rock Ridge name (an `SP` entry in the root's first
//! record, an `NM` entry in each file's), as Linux mounts the volume; its ISO 9660 name is an
//! 8.3 name of the same file, for a reader without Rock Ridge.
//!
//! The image, in 2048-byte sectors:
//!
//! - 0 to 15: the system area, zeros;
//! - 16: the primary volume descriptor; 17: the set terminator;
//! - 18 and 19: the path table, little-endian then big-endian, which holds the root alone;
//! - 20: the root directory: `.` (with Rock Ridge's `SP`, `PX` and `ER` entries), `..` (with
//!   `PX`), then the three files in the order of their ISO 9660 names, each with `PX` (a regular
//!   file, mode 0444, owned by root) and `NM`; each record of an even length;
//! - then the deb, `meta-data` and `user-data`, each from a sector of its own and padded with
//!   zeros to a whole sector. The image ends with the last file's last sector.
//!
//! No date and no identifier but the volume's is written, so the same files make the same
//! image byte for byte. The deb is read from the descriptor the seal check opened, by offset, a
//! chunk at a time, and its SHA-256 is taken from the bytes as they are written; the caller
//! compares it with the seal's.

use std::io::{self, Write};

use hostkeeper_pxe_seed::layout::{VOLUME_DEB, VOLUME_LABEL};
use sha2::{Digest as _, Sha256};

use crate::serve::sealed::{CHUNK, OpenFile};

/// The size of a sector, and the logical block size of the image.
pub(crate) const SECTOR: u64 = 2048;
/// The sector of the primary volume descriptor; the terminator is the next.
const DESCRIPTOR_SECTOR: u64 = 16;
/// The sectors of the little-endian and the big-endian path table.
const L_PATH_SECTOR: u32 = 18;
const M_PATH_SECTOR: u32 = 19;
/// The sector of the root directory, which fits in one.
const ROOT_SECTOR: u32 = 20;
/// The first sector of the files.
const FIRST_FILE_SECTOR: u32 = 21;
/// The bytes of a path table that holds the root alone.
const PATH_TABLE_BYTES: u32 = 10;
/// The directory flag of a record.
const DIRECTORY: u8 = 0x02;
/// The POSIX modes of `PX`: a directory, 0555, and a regular file, 0444.
const DIRECTORY_MODE: u32 = 0o040_555;
const FILE_MODE: u32 = 0o100_444;
/// The `ER` entry's identifier and description of Rock Ridge (IEEE P1282, RRIP 1.10).
const RRIP_ID: &[u8] = b"RRIP_1991A";
const RRIP_DESCRIPTION: &[u8] =
    b"THE ROCK RIDGE INTERCHANGE PROTOCOL PROVIDES SUPPORT FOR POSIX FILE SYSTEM SEMANTICS";

/// The file names of the seed at the root of the volume.
pub(crate) const USER_DATA: &str = "user-data";
pub(crate) const META_DATA: &str = "meta-data";

/// What a seed volume holds.
pub(crate) struct Volume<'a> {
    /// `user-data`.
    pub(crate) user_data: &'a str,
    /// `meta-data`.
    pub(crate) meta_data: &'a str,
    /// The platform's deb, open, as the seal check measured it.
    pub(crate) deb: &'a OpenFile,
}

/// One file of the root directory: its ISO 9660 name, its Rock Ridge name, its first sector and
/// its size.
struct Entry {
    iso_name: &'static [u8],
    name: &'static str,
    sector: u32,
    bytes: u32,
}

/// The sectors `bytes` take.
fn sectors(bytes: u32) -> u32 {
    bytes.div_ceil(2048)
}

/// `bytes` as the 32-bit size of a record, refused from 4 GiB on (a file of that size would
/// need more than one extent).
fn size_of(name: &str, bytes: u64) -> io::Result<u32> {
    u32::try_from(bytes).map_err(|_| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("{name} is {bytes} bytes: a seed volume holds files under 4 GiB"),
        )
    })
}

/// Writes the seed volume of `volume` to `out`, from its first byte to its last, and returns the
/// SHA-256 of the deb's bytes as written, as 64 lowercase hex digits.
///
/// # Errors
/// A file of 4 GiB or more, the deb's read error (a deb cut short since its check included), or
/// the write's error.
pub(crate) fn write(volume: &Volume<'_>, out: &mut dyn Write) -> io::Result<String> {
    let deb_bytes = size_of(VOLUME_DEB, volume.deb.bytes())?;
    let meta_bytes = size_of(META_DATA, volume.meta_data.len() as u64)?;
    let user_bytes = size_of(USER_DATA, volume.user_data.len() as u64)?;
    let deb_sector = FIRST_FILE_SECTOR;
    let meta_sector = deb_sector + sectors(deb_bytes);
    let user_sector = meta_sector + sectors(meta_bytes);
    let end = user_sector + sectors(user_bytes);
    // In the order of their ISO 9660 names, which is the order a directory's records are in.
    let entries = [
        Entry {
            iso_name: b"HOSTKEEP.DEB;1",
            name: VOLUME_DEB,
            sector: deb_sector,
            bytes: deb_bytes,
        },
        Entry {
            iso_name: b"META_DAT.;1",
            name: META_DATA,
            sector: meta_sector,
            bytes: meta_bytes,
        },
        Entry {
            iso_name: b"USER_DAT.;1",
            name: USER_DATA,
            sector: user_sector,
            bytes: user_bytes,
        },
    ];
    out.write_all(&[0; (DESCRIPTOR_SECTOR * SECTOR) as usize])?;
    out.write_all(&primary_descriptor(end))?;
    out.write_all(&terminator())?;
    out.write_all(&path_table(Order::Little))?;
    out.write_all(&path_table(Order::Big))?;
    out.write_all(&root_directory(&entries))?;
    let digest = copy_deb(volume.deb, out)?;
    padded(out, volume.meta_data.as_bytes())?;
    padded(out, volume.user_data.as_bytes())?;
    Ok(digest)
}

/// Writes the deb from its descriptor, a chunk at a time, then the zeros to the end of its last
/// sector; returns the SHA-256 of what was written.
fn copy_deb(deb: &OpenFile, out: &mut dyn Write) -> io::Result<String> {
    let mut hasher = Sha256::new();
    let mut at = 0_u64;
    while at < deb.bytes() {
        let len = usize::try_from(deb.bytes() - at).map_or(CHUNK, |rest| rest.min(CHUNK));
        let chunk = deb.read(at, len)?;
        hasher.update(&chunk);
        out.write_all(&chunk)?;
        at += chunk.len() as u64;
    }
    out.write_all(&vec![0; padding(deb.bytes())])?;
    Ok(hex::encode(hasher.finalize()))
}

/// The zeros after `bytes` bytes to the end of their last sector.
fn padding(bytes: u64) -> usize {
    ((SECTOR - bytes % SECTOR) % SECTOR) as usize
}

/// Writes `bytes`, then the zeros to the end of their last sector.
fn padded(out: &mut dyn Write, bytes: &[u8]) -> io::Result<()> {
    out.write_all(bytes)?;
    out.write_all(&vec![0; padding(bytes.len() as u64)])
}

/// A both-endian 16-bit field.
fn both16(value: u16) -> [u8; 4] {
    let [lo, hi] = value.to_le_bytes();
    [lo, hi, hi, lo]
}

/// A both-endian 32-bit field.
fn both32(value: u32) -> [u8; 8] {
    let mut out = [0_u8; 8];
    out[..4].copy_from_slice(&value.to_le_bytes());
    out[4..].copy_from_slice(&value.to_be_bytes());
    out
}

/// `text`, then spaces to `len` bytes.
fn spaces(text: &[u8], len: usize) -> Vec<u8> {
    let mut out = text.to_vec();
    out.resize(len, b' ');
    out
}

/// A date and time of a volume descriptor that is not specified: sixteen `0` digits and a zero
/// offset.
const NO_DATE: [u8; 17] = *b"0000000000000000\0";

/// The primary volume descriptor of an image of `sectors` sectors.
fn primary_descriptor(sectors: u32) -> Vec<u8> {
    let mut d = vec![1];
    d.extend_from_slice(b"CD001");
    d.extend([1, 0]);
    d.extend(spaces(b"", 32)); // the system identifier
    d.extend(spaces(VOLUME_LABEL.as_bytes(), 32)); // the volume identifier
    d.extend([0; 8]);
    d.extend(both32(sectors));
    d.extend([0; 32]);
    d.extend(both16(1)); // the volume set size
    d.extend(both16(1)); // the volume sequence number
    d.extend(both16(2048)); // the logical block size
    d.extend(both32(PATH_TABLE_BYTES));
    d.extend(L_PATH_SECTOR.to_le_bytes());
    d.extend([0; 4]);
    d.extend(M_PATH_SECTOR.to_be_bytes());
    d.extend([0; 4]);
    d.extend(record(ROOT_SECTOR, 2048, DIRECTORY, &[0], &[]));
    // The volume set, publisher, data preparer and application identifiers; the copyright,
    // abstract and bibliographic file identifiers.
    d.extend(spaces(b"", 4 * 128 + 3 * 37));
    for _ in 0..4 {
        d.extend(NO_DATE); // creation, modification, expiration, effective
    }
    d.push(1); // the file structure version
    d.resize(SECTOR as usize, 0);
    d
}

/// The volume descriptor set terminator.
fn terminator() -> Vec<u8> {
    let mut d = vec![255];
    d.extend_from_slice(b"CD001");
    d.push(1);
    d.resize(SECTOR as usize, 0);
    d
}

/// The byte order of a path table.
#[derive(Clone, Copy)]
enum Order {
    Little,
    Big,
}

/// The path table of `order`, holding the root alone (its sector, and itself as its parent,
/// directory number 1), in a sector of its own.
fn path_table(order: Order) -> Vec<u8> {
    let (root, parent) = match order {
        Order::Little => (ROOT_SECTOR.to_le_bytes(), 1_u16.to_le_bytes()),
        Order::Big => (ROOT_SECTOR.to_be_bytes(), 1_u16.to_be_bytes()),
    };
    let mut t = vec![1, 0];
    t.extend(root);
    t.extend(parent);
    t.extend([0, 0]); // the root's identifier, a zero byte, and the padding after it
    t.resize(SECTOR as usize, 0);
    t
}

/// A directory record: its extent, its size, its flags, its ISO 9660 name and its system use
/// area, then a zero byte when that would leave the record's length odd (ECMA-119 gives every
/// record an even length). Every record of this image is under 256 bytes.
fn record(sector: u32, bytes: u32, flags: u8, iso_name: &[u8], system_use: &[u8]) -> Vec<u8> {
    let pad = usize::from(iso_name.len().is_multiple_of(2));
    let unpadded = 33 + iso_name.len() + pad + system_use.len();
    let length = unpadded + unpadded % 2;
    let mut r = vec![length as u8, 0];
    r.extend(both32(sector));
    r.extend(both32(bytes));
    r.extend([0; 7]); // the recording date and time: not specified
    r.extend([flags, 0, 0]);
    r.extend(both16(1)); // the volume sequence number
    r.push(iso_name.len() as u8);
    r.extend_from_slice(iso_name);
    r.extend(std::iter::repeat_n(0, pad));
    r.extend_from_slice(system_use);
    r.resize(length, 0);
    r
}

/// A system use entry, of version 1.
fn su_entry(signature: &[u8; 2], data: &[u8]) -> Vec<u8> {
    let mut e = signature.to_vec();
    e.push((4 + data.len()) as u8);
    e.push(1);
    e.extend_from_slice(data);
    e
}

/// The `PX` entry of `mode`, owned by root, with `links` links.
fn px(mode: u32, links: u32) -> Vec<u8> {
    let mut data = both32(mode).to_vec();
    data.extend(both32(links));
    data.extend(both32(0)); // the owner
    data.extend(both32(0)); // the group
    su_entry(b"PX", &data)
}

/// The root directory of `entries`, in one sector.
fn root_directory(entries: &[Entry]) -> Vec<u8> {
    let mut er = vec![RRIP_ID.len() as u8, RRIP_DESCRIPTION.len() as u8, 0, 1];
    er.extend_from_slice(RRIP_ID);
    er.extend_from_slice(RRIP_DESCRIPTION);
    let dot = [
        su_entry(b"SP", &[0xBE, 0xEF, 0]),
        px(DIRECTORY_MODE, 2),
        su_entry(b"ER", &er),
    ]
    .concat();
    let mut dir = record(ROOT_SECTOR, 2048, DIRECTORY, &[0], &dot);
    dir.extend(record(
        ROOT_SECTOR,
        2048,
        DIRECTORY,
        &[1],
        &px(DIRECTORY_MODE, 2),
    ));
    for entry in entries {
        let mut nm = vec![0];
        nm.extend_from_slice(entry.name.as_bytes());
        let system_use = [px(FILE_MODE, 1), su_entry(b"NM", &nm)].concat();
        dir.extend(record(
            entry.sector,
            entry.bytes,
            0,
            entry.iso_name,
            &system_use,
        ));
    }
    dir.resize(SECTOR as usize, 0);
    dir
}

#[cfg(test)]
#[path = "volume_tests.rs"]
mod tests;
