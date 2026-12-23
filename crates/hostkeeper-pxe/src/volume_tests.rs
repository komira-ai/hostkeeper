//! The seed volume read back by the crate's own ISO 9660 reader (`crate::iso`, which takes the
//! boot files out of Ubuntu's ISOs by their Rock Ridge names), and its descriptors read byte by
//! byte: the label, the sizes, the extents and the padding.

use std::fs::File;
use std::io::{self, Read as _};
use std::path::Path;
use std::sync::Arc;

use hostkeeper_pxe_seed::inputs::LinuxPlatform;
use hostkeeper_pxe_seed::layout::deb_path;

use super::*;
use crate::iso::Iso;
use crate::seal::Seal;
use crate::serve::Sealed;
use crate::serve::tests::kit::seal_dir;
use crate::testing::{Failing, scratch, sha256_hex};

/// The name the amd64 deb is sealed as.
fn deb_name() -> &'static str {
    deb_path(LinuxPlatform::X86_64).trim_start_matches('/')
}

/// The sealed directory of one platform at `dir`, its deb replaced by `deb` and the seal by one
/// that names it, checked; and the open deb.
fn sealed_with_deb(dir: &Path, deb: &[u8]) -> (Sealed, Arc<OpenFile>) {
    let mut seal: Seal = seal_dir(dir, &[LinuxPlatform::X86_64]);
    std::fs::write(dir.join(deb_name()), deb).expect("the deb");
    let set = seal.platforms.get_mut("linux-x86_64").expect("the set");
    set.deb.bytes = deb.len() as u64;
    set.deb.sha256 = sha256_hex(deb);
    std::fs::write(dir.join("seal.json"), seal.to_json()).expect("the seal");
    let sealed = Sealed::open(dir).expect("the sealed directory");
    let file = sealed.file(deb_name()).expect("the deb is sealed");
    (sealed, file)
}

/// The bytes of a deb of `len` bytes.
fn deb_bytes(len: usize) -> Vec<u8> {
    (0..len).map(|i| (i % 251) as u8 + 1).collect()
}

/// The image of `volume`, written to memory, and its deb's digest.
fn image(volume: &Volume<'_>) -> (Vec<u8>, String) {
    let mut out = Vec::new();
    let digest = write(volume, &mut out).expect("the image");
    (out, digest)
}

/// The image `bytes`, written to `path` and opened by the ISO reader.
fn opened(path: &Path, bytes: &[u8]) -> Iso {
    std::fs::write(path, bytes).expect("the image file");
    Iso::open(File::open(path).expect("open")).expect("an ISO 9660 image with Rock Ridge names")
}

/// The file `name` of `iso`: its offset in the image and its bytes.
fn read(iso: &Iso, name: &str) -> (u64, Vec<u8>) {
    let extent = iso.find(name).expect(name);
    let mut bytes = Vec::new();
    iso.reader(extent)
        .expect("a reader")
        .read_to_end(&mut bytes)
        .expect("read");
    (extent.offset, bytes)
}

/// The image holds `user-data`, `meta-data` and the deb at its root, each found by its Rock
/// Ridge name and each the bytes given; the digest returned is the deb's, which is the seal's.
///
/// Catches a file under another name than the one a NoCloud datasource or the volume seed's
/// late-command opens, a file's bytes cut or mixed with another's, and a digest that is not of
/// the bytes written.
#[test]
fn the_volume_holds_the_seed_and_the_deb_under_their_names() {
    let scratch = scratch("volume-holds");
    let deb = deb_bytes(5000);
    let (_sealed, file) = sealed_with_deb(&scratch.path().join("boot"), &deb);
    let volume = Volume {
        user_data: "#cloud-config\nautoinstall:\n  version: 1\n",
        meta_data: "instance-id: hostkeeper-new-1\n",
        deb: &file,
    };
    let (bytes, digest) = image(&volume);
    let iso = opened(&scratch.path().join("seed.iso"), &bytes);
    assert_eq!(read(&iso, "user-data").1, volume.user_data.as_bytes());
    assert_eq!(read(&iso, "meta-data").1, volume.meta_data.as_bytes());
    assert_eq!(read(&iso, "hostkeeper.deb").1, deb);
    assert_eq!(digest, sha256_hex(&deb));
    assert_eq!(digest, file.sha256());
    assert!(matches!(
        iso.find("user_dat"),
        Err(crate::iso::IsoError::NotFound)
    ));
}

/// The volume identifier of the primary volume descriptor (sector 16) is `CIDATA` padded with
/// spaces to its 32 bytes; the terminator follows; the volume's size in sectors is the image's;
/// both path tables name the root's sector; the root's first record carries Rock Ridge's `SP`
/// and its `ER` entry, `RRIP_1991A`; and the root's five records each have an even length, the
/// odd ones padded with a zero byte.
///
/// Catches a label in another case or with other padding (the installer finds the volume by
/// `/dev/disk/by-label/CIDATA`), a volume size a reader would cut the files at, a volume that
/// Linux would mount with ISO 9660 names in place of the Rock Ridge ones, and a record of odd
/// length, which a strict ECMA-119 reader refuses.
#[test]
fn the_volume_label_is_cidata() {
    let scratch = scratch("volume-label");
    let (_sealed, file) = sealed_with_deb(&scratch.path().join("boot"), &deb_bytes(300));
    let (bytes, _) = image(&Volume {
        user_data: "u\n",
        meta_data: "m\n",
        deb: &file,
    });
    let at = |sector: usize| &bytes[sector * 2048..(sector + 1) * 2048];
    let pvd = at(16);
    assert_eq!(&pvd[..7], b"\x01CD001\x01");
    assert_eq!(&pvd[40..72], b"CIDATA                          ");
    assert_eq!(&pvd[40..72], format!("{VOLUME_LABEL:<32}").as_bytes());
    let sectors = u32::from_le_bytes(pvd[80..84].try_into().expect("four bytes"));
    assert_eq!(
        u32::from_be_bytes(pvd[84..88].try_into().expect("four bytes")),
        sectors
    );
    assert_eq!(sectors as usize * 2048, bytes.len());
    assert_eq!(&pvd[128..132], &[0, 8, 8, 0], "a block of 2048 both ways");
    assert_eq!(&at(17)[..7], b"\xffCD001\x01");
    assert_eq!(&at(18)[..10], &[1, 0, 20, 0, 0, 0, 1, 0, 0, 0]);
    assert_eq!(&at(19)[..10], &[1, 0, 0, 0, 0, 20, 0, 1, 0, 0]);
    let root = at(20);
    let dot = &root[..usize::from(root[0])];
    assert_eq!(&dot[34..41], &[b'S', b'P', 7, 1, 0xBE, 0xEF, 0]);
    let er = dot
        .windows(2)
        .position(|w| w == b"ER")
        .expect("an ER entry");
    assert_eq!(&dot[er + 8..er + 18], b"RRIP_1991A");
    let mut lengths = Vec::new();
    let mut next = 0;
    while root[next] != 0 {
        lengths.push(root[next]);
        next += usize::from(root[next]);
    }
    assert_eq!(
        lengths,
        [180, 70, 104, 94, 94],
        "., .., the deb, meta-data, user-data"
    );
    assert!(
        bytes[..16 * 2048].iter().all(|&b| b == 0),
        "the system area"
    );
    let _ = opened(&scratch.path().join("seed.iso"), &bytes);
}

/// For a deb of 1, 2047, 2048 and 2049 bytes and an empty `user-data`: each file starts a
/// sector of its own, in the order deb, `meta-data`, `user-data`, after the root's sector; the
/// bytes after each file to the end of its sector are zeros; and the image ends at the end of
/// the last file's last sector.
///
/// Catches a file that overlaps the next at a sector boundary (a size that is a whole number of
/// sectors, or one byte over), padding that is not zeros, and an image cut before its last file
/// ends.
#[test]
fn each_file_starts_a_sector_of_its_own_and_ends_in_zeros() {
    let scratch = scratch("volume-sectors");
    for len in [1, 2047, 2048, 2049] {
        let dir = scratch.path().join(format!("boot-{len}"));
        let deb = deb_bytes(len);
        let (_sealed, file) = sealed_with_deb(&dir, &deb);
        let meta = "instance-id: hostkeeper-new-1\n";
        let (bytes, _) = image(&Volume {
            user_data: "",
            meta_data: meta,
            deb: &file,
        });
        let iso = opened(&scratch.path().join(format!("seed-{len}.iso")), &bytes);
        let (deb_at, read_deb) = read(&iso, "hostkeeper.deb");
        let (meta_at, read_meta) = read(&iso, "meta-data");
        let (user_at, read_user) = read(&iso, "user-data");
        assert_eq!(
            (read_deb, read_meta.as_slice(), read_user.len()),
            (deb, meta.as_bytes(), 0)
        );
        let deb_sectors = (len as u64).div_ceil(2048);
        assert_eq!(deb_at, 21 * 2048, "{len}");
        assert_eq!(meta_at, (21 + deb_sectors) * 2048, "{len}");
        assert_eq!(user_at, (22 + deb_sectors) * 2048, "{len}");
        assert_eq!(
            bytes.len() as u64,
            user_at,
            "{len}: the empty user-data takes no sector"
        );
        let tail = |from: u64, to: u64| bytes[from as usize..to as usize].iter().all(|&b| b == 0);
        assert!(
            tail(deb_at + len as u64, meta_at),
            "{len}: the deb's padding"
        );
        assert!(
            tail(meta_at + meta.len() as u64, user_at),
            "{len}: meta-data's padding"
        );
    }
}

/// The same files make the same image, byte for byte: no date or random identifier is written.
///
/// Catches a clock or a counter reaching the image, which would make two images of one seed
/// differ.
#[test]
fn the_same_files_make_the_same_image() {
    let scratch = scratch("volume-same");
    let (_sealed, file) = sealed_with_deb(&scratch.path().join("boot"), &deb_bytes(4097));
    let volume = Volume {
        user_data: "u\n",
        meta_data: "m\n",
        deb: &file,
    };
    assert_eq!(image(&volume), image(&volume));
}

/// A writer that takes `room` bytes and then fails every write: a disk that fills up part way.
struct FillsUp {
    room: usize,
}

impl io::Write for FillsUp {
    fn write(&mut self, chunk: &[u8]) -> io::Result<usize> {
        if self.room == 0 {
            return Err(io::ErrorKind::StorageFull.into());
        }
        let taken = chunk.len().min(self.room);
        self.room -= taken;
        Ok(taken)
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// A write that fails is the write's error, wherever in the image it fails: at the first byte,
/// and at every sector's start of an image whose deb spans two sectors (the descriptor, the
/// terminator, each path table, the root directory, each of the deb's sectors, its padding,
/// `meta-data` and `user-data`). A deb cut short after its check is the read's error. No image
/// is said to be written in any case.
///
/// Catches a failed write or a short read taken for a whole image, at any step of the writer.
#[test]
fn a_failed_write_or_a_deb_cut_short_is_an_error() {
    let scratch = scratch("volume-errors");
    let dir = scratch.path().join("boot");
    let (_sealed, file) = sealed_with_deb(&dir, &deb_bytes(3000));
    let volume = Volume {
        user_data: "u\n",
        meta_data: "m\n",
        deb: &file,
    };
    let error = write(&volume, &mut Failing::writes(io::ErrorKind::StorageFull))
        .expect_err("the write fails");
    assert_eq!(error.kind(), io::ErrorKind::StorageFull);
    let mut whole = Vec::new();
    write(&volume, &mut whole).expect("the whole image");
    assert_eq!(whole.len() % 2048, 0);
    for room in (0..whole.len()).step_by(2048) {
        let error = write(&volume, &mut FillsUp { room }).expect_err("the disk fills up");
        assert_eq!(
            error.kind(),
            io::ErrorKind::StorageFull,
            "after {room} bytes"
        );
    }
    write(&volume, &mut FillsUp { room: whole.len() }).expect("room for the whole image");
    std::fs::write(dir.join(deb_name()), b"short").expect("cut the deb");
    let error = write(&volume, &mut Vec::new()).expect_err("the read fails");
    assert_eq!(error.kind(), io::ErrorKind::UnexpectedEof);
}

/// A file of 4 GiB or more is refused by name, before anything is written; one byte less is a
/// size a record holds.
///
/// Catches a deb whose size would wrap in the record's 32-bit field and make a volume whose deb
/// is cut short.
#[test]
fn a_file_of_4_gib_or_more_is_refused() {
    let error = size_of(VOLUME_DEB, 1 << 32).expect_err("too big");
    assert_eq!(
        (error.kind(), error.to_string()),
        (
            io::ErrorKind::InvalidInput,
            "hostkeeper.deb is 4294967296 bytes: a seed volume holds files under 4 GiB".to_owned()
        )
    );
    assert_eq!(
        size_of(VOLUME_DEB, u64::from(u32::MAX)).ok(),
        Some(u32::MAX)
    );
}
