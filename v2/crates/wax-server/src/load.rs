//! Files that come and go wait on the disk meanwhile, because some lines are slow. So nobody has to wait for others,
//! and no number of them takes much memory.

use axum::body::{Body, Bytes, HttpBody};
use http_body::{Frame, SizeHint};
use std::{
    fs::File,
    future::poll_fn,
    io::{self, Seek},
    path::PathBuf,
    pin::Pin,
    sync::Arc,
    task::{Context, Poll, ready},
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncWriteExt, ReadBuf},
    sync::{OwnedSemaphorePermit, Semaphore},
    time::{Instant, timeout, timeout_at},
};

/// How long somebody waits until there is room.
const PATIENCE: Duration = Duration::from_secs(20);
/// How much time each file has, and how much more for each byte: 32 KB in a second is slow.
const LEAST: Duration = Duration::from_secs(60);
const SLOW: u64 = 32 << 10;
/// What is refused is still received up to this size. Otherwise, most clients would not get to read why.
const POLITE: u64 = 1 << 20;
/// How much of a file is in memory at one moment.
const PART: usize = 64 << 10;

/// Room on the disk for the files that come and go.
pub struct Loads {
    folder: PathBuf,
    /// How many KB there may be more.
    room: Arc<Semaphore>,
}

/// Why a file did not get here.
pub enum Lost {
    Late,
    /// There is no room for it now.
    Busy,
    Broken(io::Error),
}
impl From<io::Error> for Lost {
    fn from(e: io::Error) -> Self {
        Self::Broken(e)
    }
}

/// A part of the room, which others get once this is dropped.
pub type Taken = OwnedSemaphorePermit;

impl Loads {
    /// The files are in `folder`, without names, so that they are gone if the server is. They take up to `most` bytes.
    pub fn new(folder: PathBuf, most: u64) -> Self {
        let kb = usize::try_from(most / 1024).unwrap_or(usize::MAX).min(Semaphore::MAX_PERMITS);
        Self { folder, room: Arc::new(Semaphore::new(kb)) }
    }

    pub fn file(&self) -> io::Result<File> {
        tempfile::tempfile_in(&self.folder)
    }

    /// Waits until there is room for a file. `None` if that takes too long.
    pub async fn take(&self, size: u64) -> Option<Taken> {
        timeout(PATIENCE, self.room.clone().acquire_many_owned(kb(size))).await.ok()?.ok()
    }

    /// Receives a file of a size that is known. Only what has come of it counts, so nobody gets in the way of others
    /// who says that a large one is coming and never sends it. And as it has some of the room already, it does not
    /// wait for more: all could wait for each other.
    pub async fn receive(&self, mut from: Body, size: u64) -> Result<(File, Option<Taken>), Lost> {
        const STEP: u64 = 256 << 10;
        let mut file = tokio::fs::File::from_std(self.file()?);
        file.set_max_buf_size(PART);
        let mut taken: Option<Taken> = None;
        let (mut got, mut room) = (0, 0);
        let end = Instant::now() + LEAST + Duration::from_secs(size / SLOW);
        while let Some(part) = timeout_at(end, next(&mut from)).await.map_err(|_| Lost::Late)? {
            let part = part.ok_or(Lost::Late)?;
            got += part.len() as u64;
            if got > size {
                return Err(Lost::Late);
            }
            if got > room {
                let more = (got - room).max(STEP).min(size - room);
                let step = self.room.clone().try_acquire_many_owned(kb(more)).map_err(|_| Lost::Busy)?;
                match &mut taken {
                    Some(t) => t.merge(step),
                    None => taken = Some(step),
                }
                room += more;
            }
            file.write_all(&part).await?;
        }
        if got != size {
            return Err(Lost::Late);
        }
        file.flush().await?;
        let mut file = file.into_std().await;
        file.rewind()?;
        Ok((file, taken))
    }
}

fn kb(size: u64) -> u32 {
    u32::try_from(size.div_ceil(1024)).unwrap_or(u32::MAX)
}

/// Receives what nobody wants.
pub async fn ignore(mut from: Body) {
    let mut left = POLITE;
    let all = async {
        while let Some(Some(part)) = next(&mut from).await {
            left = left.saturating_sub(part.len() as u64);
            if left == 0 {
                return;
            }
        }
    };
    let _ = timeout(PATIENCE, all).await;
}

/// The next part, if there is one, or `None` in it if something went wrong.
async fn next(from: &mut Body) -> Option<Option<Bytes>> {
    let frame = poll_fn(|cx| Pin::new(&mut *from).poll_frame(cx)).await?;
    Some(frame.ok().map(|f| f.into_data().unwrap_or_default()))
}

/// A file on its way out.
pub struct Leaving {
    file: tokio::fs::File,
    left: u64,
    _taken: Taken,
}
impl Leaving {
    pub fn new(file: File, size: u64, taken: Taken) -> Self {
        let mut file = tokio::fs::File::from_std(file);
        file.set_max_buf_size(PART);
        Self { file, left: size, _taken: taken }
    }
}
impl HttpBody for Leaving {
    type Data = Bytes;
    type Error = io::Error;

    fn poll_frame(mut self: Pin<&mut Self>, cx: &mut Context) -> Poll<Option<io::Result<Frame<Bytes>>>> {
        if self.left == 0 {
            return Poll::Ready(None);
        }
        let mut part = vec![0; PART.min(self.left as usize)];
        let mut read = ReadBuf::new(&mut part);
        ready!(Pin::new(&mut self.file).poll_read(cx, &mut read))?;
        let n = read.filled().len();
        if n == 0 {
            return Poll::Ready(Some(Err(io::ErrorKind::UnexpectedEof.into())));
        }
        part.truncate(n);
        self.left -= n as u64;
        Poll::Ready(Some(Ok(Frame::data(part.into()))))
    }
    fn is_end_stream(&self) -> bool {
        self.left == 0
    }
    fn size_hint(&self) -> SizeHint {
        SizeHint::with_exact(self.left)
    }
}
