//! The operator API's descriptor set: the part of [`crate::FILE_DESCRIPTOR_SET`] the reference
//! pages of `hostkeeper.operator.v1` are written from (buildrules' `protodoc pages`, the target
//! `:operator_api` of this package).
//!
//! `protodoc pages` writes a page for every service of the set it reads. The whole set also holds
//! the host API's `Coordinator` (`hostkeeper.agent.v1`) and the frozen `Admin`
//! (`hostkeeper.local.v1`), which are not the operator's, so [`operator_api`] keeps:
//!
//! - every file of the package [`OPERATOR_PACKAGE`], byte for byte;
//! - every file those import, directly or not, so every type name still resolves in the set,
//!   with its services and their comments taken out and every other byte kept;
//! - no other file.
//!
//! The files keep their order. Nothing is decoded and encoded again: a file is copied field by
//! field, as the bytes it was read from, so a custom option (`(buildrules.mcp.access)`,
//! `(hostkeeper.secret)`) and anything else a decoder might not know stays as it was.

use std::collections::BTreeSet;

/// The package whose services the reference pages are of.
pub const OPERATOR_PACKAGE: &str = "hostkeeper.operator.v1";

/// `FileDescriptorSet.file`.
const SET_FILE: u32 = 1;
/// The `name` of a `FileDescriptorProto`.
const FILE_NAME: u32 = 1;
/// `FileDescriptorProto.package`.
const FILE_PACKAGE: u32 = 2;
/// `FileDescriptorProto.dependency`.
const FILE_DEPENDENCY: u32 = 3;
/// `FileDescriptorProto.service`.
const FILE_SERVICE: u32 = 6;
/// `FileDescriptorProto.source_code_info`.
const FILE_SOURCE_CODE_INFO: u32 = 9;
/// `SourceCodeInfo.location`.
const INFO_LOCATION: u32 = 1;
/// `SourceCodeInfo.Location.path`.
const LOCATION_PATH: u32 = 1;

/// The wire types this reader takes; a group (3, 4) is refused, as `descriptor.proto` has none.
const VARINT: u8 = 0;
const FIXED64: u8 = 1;
const LEN: u8 = 2;
const FIXED32: u8 = 5;

/// Why the set could not be read.
#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub enum ApiSetError {
    /// A varint ran past the end of its message, or past ten bytes.
    #[error("a varint at byte {at} of a message is cut off or longer than ten bytes")]
    Varint {
        /// Its offset in the message being read.
        at: usize,
    },
    /// A field's value runs past the end of its message.
    #[error("field {field} at byte {at} of a message runs past its end")]
    Truncated {
        /// The field number.
        field: u32,
        /// The offset of its key in the message being read.
        at: usize,
    },
    /// A field number of 0, or one too large for protobuf.
    #[error("a field number of 0 or above 2^29 - 1 at byte {at} of a message")]
    FieldNumber {
        /// The offset of its key in the message being read.
        at: usize,
    },
    /// A wire type this reader does not take: a group, or one protobuf does not define.
    #[error(
        "field {field} at byte {at} of a message has wire type {wire}, which a descriptor never has"
    )]
    WireType {
        /// The field number.
        field: u32,
        /// The wire type.
        wire: u8,
        /// The offset of its key in the message being read.
        at: usize,
    },
    /// A field the reader needs as bytes (a file, a name, a source location) is not length
    /// delimited.
    #[error("field {field} at byte {at} of a message is not length-delimited")]
    NotLen {
        /// The field number.
        field: u32,
        /// The offset of its key in the message being read.
        at: usize,
    },
    /// A file's name, package or dependency is not UTF-8.
    #[error("a file's name, package or dependency is not UTF-8")]
    NotUtf8,
    /// A file imports a file the set does not hold.
    #[error("{file} imports {dependency}, which the set does not hold")]
    MissingDependency {
        /// The file that imports it.
        file: String,
        /// The name it imports.
        dependency: String,
    },
    /// The set holds no file of [`OPERATOR_PACKAGE`].
    #[error("the set holds no file of the package {OPERATOR_PACKAGE}")]
    NoOperatorFile,
}

/// One field of a message: its number, wire type, the bytes it was read from (key and value) and,
/// when it is length-delimited, its value.
struct Field<'a> {
    number: u32,
    wire: u8,
    at: usize,
    raw: &'a [u8],
    value: &'a [u8],
}

impl<'a> Field<'a> {
    /// The value of a length-delimited field; refused for any other wire type.
    fn bytes(&self) -> Result<&'a [u8], ApiSetError> {
        if self.wire == LEN {
            Ok(self.value)
        } else {
            Err(ApiSetError::NotLen {
                field: self.number,
                at: self.at,
            })
        }
    }

    /// The value of a length-delimited field as text.
    fn text(&self) -> Result<&'a str, ApiSetError> {
        std::str::from_utf8(self.bytes()?).map_err(|_| ApiSetError::NotUtf8)
    }
}

/// The varint at `bytes[at..]` and the offset after it.
fn varint(bytes: &[u8], at: usize) -> Result<(u64, usize), ApiSetError> {
    let mut value = 0_u64;
    for (i, byte) in bytes.iter().skip(at).take(10).enumerate() {
        value |= u64::from(byte & 0x7f) << (7 * i);
        if byte & 0x80 == 0 {
            return Ok((value, at + i + 1));
        }
    }
    Err(ApiSetError::Varint { at })
}

/// Every field of the message `bytes`, in order.
fn fields(bytes: &[u8]) -> Result<Vec<Field<'_>>, ApiSetError> {
    let mut out = Vec::new();
    let mut at = 0;
    while at < bytes.len() {
        let (key, after_key) = varint(bytes, at)?;
        let number = u32::try_from(key >> 3)
            .ok()
            .filter(|n| (1..=0x1fff_ffff).contains(n))
            .ok_or(ApiSetError::FieldNumber { at })?;
        // The low three bits, so the cast keeps every bit.
        let wire = (key & 7) as u8;
        let truncated = ApiSetError::Truncated { field: number, at };
        let (value, end) = match wire {
            VARINT => {
                let (_, end) = varint(bytes, after_key)?;
                (&bytes[after_key..end], end)
            }
            FIXED64 | FIXED32 => {
                let width = if wire == FIXED64 { 8 } else { 4 };
                let end = after_key + width;
                let value = bytes.get(after_key..end).ok_or(truncated)?;
                (value, end)
            }
            LEN => {
                let (length, start) = varint(bytes, after_key)?;
                let end = usize::try_from(length)
                    .ok()
                    .and_then(|length| start.checked_add(length))
                    .filter(|end| *end <= bytes.len())
                    .ok_or(truncated)?;
                (&bytes[start..end], end)
            }
            _ => {
                return Err(ApiSetError::WireType {
                    field: number,
                    wire,
                    at,
                });
            }
        };
        out.push(Field {
            number,
            wire,
            at,
            raw: &bytes[at..end],
            value,
        });
        at = end;
    }
    Ok(out)
}

/// What the closure needs of one file: its bytes, name, package and imports.
struct File<'a> {
    bytes: &'a [u8],
    name: &'a str,
    package: &'a str,
    dependencies: Vec<&'a str>,
}

/// The name, package and imports of the file `bytes`.
fn file(bytes: &[u8]) -> Result<File<'_>, ApiSetError> {
    let mut out = File {
        bytes,
        name: "",
        package: "",
        dependencies: Vec::new(),
    };
    for field in fields(bytes)? {
        match field.number {
            FILE_NAME => out.name = field.text()?,
            FILE_PACKAGE => out.package = field.text()?,
            FILE_DEPENDENCY => out.dependencies.push(field.text()?),
            _ => {}
        }
    }
    Ok(out)
}

/// The first element of a source location's path, the field of the file it is under: `None` for
/// a location with no path (the whole file).
fn location_head(location: &[u8]) -> Result<Option<u64>, ApiSetError> {
    let Some(path) = fields(location)?
        .into_iter()
        .find(|f| f.number == LOCATION_PATH)
    else {
        return Ok(None);
    };
    // `path` is packed (one length-delimited field of varints) as a compiler writes it; a reader
    // takes it unpacked too (one varint field per element), whose value is the varint itself.
    if path.wire != LEN && path.wire != VARINT {
        return Err(ApiSetError::NotLen {
            field: path.number,
            at: path.at,
        });
    }
    if path.value.is_empty() {
        return Ok(None);
    }
    Ok(Some(varint(path.value, 0)?.0))
}

/// `source_code_info` without the locations of the file's services.
fn info_without_services(info: &[u8]) -> Result<Vec<u8>, ApiSetError> {
    let mut out = Vec::with_capacity(info.len());
    for field in fields(info)? {
        if field.number == INFO_LOCATION
            && location_head(field.bytes()?)? == Some(u64::from(FILE_SERVICE))
        {
            continue;
        }
        out.extend_from_slice(field.raw);
    }
    Ok(out)
}

/// The key of a length-delimited field `number`, then the varint of `length`.
fn len_prefix(out: &mut Vec<u8>, number: u32, length: usize) {
    let mut put = |mut value: u64| {
        while value >= 0x80 {
            // The low seven bits, with the continuation bit.
            out.push((value as u8 & 0x7f) | 0x80);
            value >>= 7;
        }
        out.push(value as u8);
    };
    put((u64::from(number) << 3) | u64::from(LEN));
    put(length as u64);
}

/// The file `bytes` without its services and their source locations; every other field as it
/// was read.
fn without_services(bytes: &[u8]) -> Result<Vec<u8>, ApiSetError> {
    let mut out = Vec::with_capacity(bytes.len());
    for field in fields(bytes)? {
        match field.number {
            FILE_SERVICE => {}
            FILE_SOURCE_CODE_INFO => {
                let info = info_without_services(field.bytes()?)?;
                len_prefix(&mut out, FILE_SOURCE_CODE_INFO, info.len());
                out.extend_from_slice(&info);
            }
            _ => out.extend_from_slice(field.raw),
        }
    }
    Ok(out)
}

/// The operator API's set from the encoded `FileDescriptorSet` `set` (module doc).
pub fn operator_api(set: &[u8]) -> Result<Vec<u8>, ApiSetError> {
    let mut files = Vec::new();
    for field in fields(set)? {
        if field.number == SET_FILE {
            files.push(file(field.bytes()?)?);
        }
    }
    let index = |name: &str| files.iter().position(|f| f.name == name);
    let mut kept: BTreeSet<usize> = BTreeSet::new();
    let mut work: Vec<usize> = (0..files.len())
        .filter(|i| files[*i].package == OPERATOR_PACKAGE)
        .collect();
    if work.is_empty() {
        return Err(ApiSetError::NoOperatorFile);
    }
    while let Some(i) = work.pop() {
        if !kept.insert(i) {
            continue;
        }
        let file = &files[i];
        for dependency in &file.dependencies {
            let Some(j) = index(dependency) else {
                return Err(ApiSetError::MissingDependency {
                    file: file.name.to_owned(),
                    dependency: (*dependency).to_owned(),
                });
            };
            work.push(j);
        }
    }
    let mut out = Vec::with_capacity(set.len());
    for file in kept.iter().map(|i| &files[*i]) {
        let bytes = if file.package == OPERATOR_PACKAGE {
            file.bytes.to_vec()
        } else {
            without_services(file.bytes)?
        };
        len_prefix(&mut out, SET_FILE, bytes.len());
        out.extend_from_slice(&bytes);
    }
    Ok(out)
}
