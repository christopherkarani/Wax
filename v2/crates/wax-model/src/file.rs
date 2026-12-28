//! The model file: a marker, a checksum of the rest, then named arrays, each starting on a 64-byte
//! boundary so it can be used in place.

use std::{collections::HashMap, fmt, ops::Range, path::Path, sync::Arc};
use wax_core::checksum;

pub const MAGIC: &[u8; 8] = b"WAXMODL1";
const ALIGN: usize = 64;

#[derive(Debug)]
pub enum ModelError {
    Io(std::io::Error),
    /// The file is not a model, is cut short, or lacks something the encoder needs.
    Invalid(String),
}

impl fmt::Display for ModelError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(e) => write!(f, "cannot read the model file: {e}"),
            Self::Invalid(why) => write!(f, "the model file is damaged or from another version: {why}"),
        }
    }
}
impl std::error::Error for ModelError {}
impl From<std::io::Error> for ModelError {
    fn from(e: std::io::Error) -> Self {
        Self::Io(e)
    }
}

/// Where the bytes live: mapped from disk, so processes share one copy, or owned.
enum Bytes {
    Mapped(memmap2::Mmap),
    Owned(Vec<Aligned>),
    Static(&'static [u8]),
}
#[repr(C, align(64))]
#[derive(Clone, Copy)]
struct Aligned([u8; ALIGN]);

impl Bytes {
    fn get(&self) -> &[u8] {
        match self {
            Self::Mapped(m) => m,
            Self::Static(b) => b,
            // SAFETY: `Aligned` is plain bytes with no padding, so the whole vector is initialised.
            Self::Owned(v) => unsafe { std::slice::from_raw_parts(v.as_ptr().cast(), v.len() * ALIGN) },
        }
    }
}

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Kind {
    I8 = 0,
    F32 = 1,
    Bytes = 2,
}

/// An array inside the file. Holds the file open.
#[derive(Clone)]
pub struct Array<T> {
    bytes: Arc<Bytes>,
    range: Range<usize>,
    _of: std::marker::PhantomData<T>,
}
impl<T: Plain> std::ops::Deref for Array<T> {
    type Target = [T];
    #[inline(always)]
    fn deref(&self) -> &[T] {
        let b = &self.bytes.get()[self.range.clone()];
        // SAFETY: `ModelFile::array` checked the length and alignment, and `Plain` types accept any bits.
        unsafe { std::slice::from_raw_parts(b.as_ptr().cast(), b.len() / size_of::<T>()) }
    }
}
/// Types stored in a model file.
///
/// # Safety
/// Any bits must be a valid value of the type, and it must need at most 64-byte alignment.
pub unsafe trait Plain: Copy {
    const KIND: Kind;
}
// SAFETY: a plain number.
unsafe impl Plain for i8 {
    const KIND: Kind = Kind::I8;
}
// SAFETY: a plain number.
unsafe impl Plain for f32 {
    const KIND: Kind = Kind::F32;
}
// SAFETY: a plain number.
unsafe impl Plain for u8 {
    const KIND: Kind = Kind::Bytes;
}

pub struct ModelFile {
    id: u64,
    bytes: Arc<Bytes>,
    index: HashMap<String, (u8, Range<usize>)>,
}

impl ModelFile {
    pub fn open(path: &Path) -> Result<Self, ModelError> {
        let file = std::fs::File::open(path)?;
        // SAFETY: the model is installed once and never edited in place. If someone does replace
        // it by writing over it, results are wrong until restart, but every read stays in bounds
        // unless the file is also cut short.
        let map = unsafe { memmap2::Mmap::map(&file)? };
        Self::parse(Bytes::Mapped(map))
    }

    pub fn from_bytes(data: &[u8]) -> Result<Self, ModelError> {
        let mut v = vec![Aligned([0; ALIGN]); data.len().div_ceil(ALIGN)];
        for (a, c) in v.iter_mut().zip(data.chunks(ALIGN)) {
            a.0[..c.len()].copy_from_slice(c);
        }
        Self::parse(Bytes::Owned(v))
    }

    /// Uses bytes that are part of the program in place, if they start on a 64-byte boundary.
    pub fn from_static(data: &'static [u8]) -> Result<Self, ModelError> {
        if data.as_ptr().cast::<Aligned>().is_aligned() {
            Self::parse(Bytes::Static(data))
        } else {
            Self::from_bytes(data)
        }
    }

    fn parse(bytes: Bytes) -> Result<Self, ModelError> {
        let bad = |why: &str| ModelError::Invalid(why.into());
        let b = bytes.get();
        let mut at = 0usize;
        let mut take = |n: usize| -> Result<&[u8], ModelError> {
            let s = b.get(at..at + n).ok_or_else(|| bad("the list of contents is cut short"))?;
            at += n;
            Ok(s)
        };
        if take(8)? != MAGIC {
            return Err(bad("it does not start with the model marker"));
        }
        let id = u64::from_le_bytes(take(8)?.try_into().unwrap());
        if checksum(&b[16..]) != id {
            return Err(bad("its contents have changed"));
        }
        let count = u32::from_le_bytes(take(4)?.try_into().unwrap());
        let mut index = HashMap::new();
        for _ in 0..count {
            let n = take(1)?[0] as usize;
            let name = std::str::from_utf8(take(n)?).map_err(|_| bad("a name is not text"))?.to_owned();
            let kind = take(1)?[0];
            let start = u64::from_le_bytes(take(8)?.try_into().unwrap()) as usize;
            let len = u64::from_le_bytes(take(8)?.try_into().unwrap()) as usize;
            let end = start.checked_add(len).filter(|&e| e <= b.len());
            let end = end.ok_or_else(|| bad(&format!("{name} runs past the end of the file")))?;
            if !start.is_multiple_of(ALIGN) {
                return Err(bad(&format!("{name} is misplaced")));
            }
            index.insert(name, (kind, start..end));
        }
        Ok(Self { id, bytes: Arc::new(bytes), index })
    }

    /// The checksum of the contents, which tells different files apart.
    pub fn id(&self) -> u64 {
        self.id
    }

    /// The array called `name`, which must hold exactly `len` values.
    pub fn array<T: Plain>(&self, name: &str, len: usize) -> Result<Array<T>, ModelError> {
        let a = self.any::<T>(name)?;
        if a.len() != len {
            return Err(ModelError::Invalid(format!("{name} holds {} values, not {len}", a.len())));
        }
        Ok(a)
    }

    pub fn any<T: Plain>(&self, name: &str) -> Result<Array<T>, ModelError> {
        let (kind, range) =
            self.index.get(name).ok_or_else(|| ModelError::Invalid(format!("{name} is missing")))?;
        if *kind != T::KIND as u8 || range.len() % size_of::<T>() != 0 {
            return Err(ModelError::Invalid(format!("{name} has the wrong type")));
        }
        Ok(Array { bytes: self.bytes.clone(), range: range.clone(), _of: std::marker::PhantomData })
    }
}

/// Collects arrays and lays them out as a model file.
#[derive(Default)]
pub struct Builder(Vec<(String, Kind, Vec<u8>)>);

impl Builder {
    pub fn i8s(&mut self, name: &str, v: &[i8]) {
        self.0.push((name.into(), Kind::I8, v.iter().map(|&x| x as u8).collect()));
    }
    pub fn f32s(&mut self, name: &str, v: &[f32]) {
        self.0.push((name.into(), Kind::F32, v.iter().flat_map(|x| x.to_le_bytes()).collect()));
    }
    pub fn bytes(&mut self, name: &str, v: &[u8]) {
        self.0.push((name.into(), Kind::Bytes, v.to_vec()));
    }
    pub fn finish(self) -> Vec<u8> {
        let head = 20 + self.0.iter().map(|(n, ..)| 1 + n.len() + 1 + 16).sum::<usize>();
        let mut at = head.next_multiple_of(ALIGN);
        let mut out = Vec::from(MAGIC);
        out.extend([0; 8]);
        out.extend((self.0.len() as u32).to_le_bytes());
        for (name, kind, data) in &self.0 {
            out.push(name.len() as u8);
            out.extend(name.as_bytes());
            out.push(*kind as u8);
            out.extend((at as u64).to_le_bytes());
            out.extend((data.len() as u64).to_le_bytes());
            at = (at + data.len()).next_multiple_of(ALIGN);
        }
        for (.., data) in &self.0 {
            out.resize(out.len().next_multiple_of(ALIGN), 0);
            out.extend(data);
        }
        out.resize(out.len().next_multiple_of(ALIGN), 0);
        let id = checksum(&out[16..]);
        out[8..16].copy_from_slice(&id.to_le_bytes());
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn arrays_come_back_as_written_and_damage_is_reported() {
        let mut b = Builder::default();
        b.f32s("a", &[1.5, -2.0]);
        b.bytes("words", b"one\ntwo");
        b.i8s("c", &[-127, 3, 9]);
        let data = b.finish();
        let f = ModelFile::from_bytes(&data).unwrap();
        assert_eq!(&*f.array::<f32>("a", 2).unwrap(), &[1.5, -2.0]);
        assert_eq!(&*f.any::<u8>("words").unwrap(), b"one\ntwo");
        assert_eq!(&*f.array::<i8>("c", 3).unwrap(), &[-127, 3, 9]);
        assert!(f.array::<f32>("a", 3).is_err());
        assert!(f.any::<i8>("a").is_err());
        assert!(f.any::<i8>("nope").is_err());
        assert_ne!(f.id(), ModelFile::from_bytes(&Builder::default().finish()).unwrap().id());
        for i in 0..data.len() {
            let mut bad = data.clone();
            bad[i] ^= 1;
            assert!(ModelFile::from_bytes(&bad).is_err(), "byte {i}");
        }
        for cut in [0, 7, 11, 20, 40, data.len() - 65] {
            assert!(ModelFile::from_bytes(&data[..cut]).is_err(), "cut at {cut}");
        }
    }
}
