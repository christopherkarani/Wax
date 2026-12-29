//! Files that come and go, maybe slowly. Only a small part of each is in memory, and nobody has to wait for others.

use crate::shelf::{No, PART, Shelf};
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
    io::AsyncWriteExt,
    sync::{OwnedSemaphorePermit, Semaphore},
    task::JoinHandle,
    time::{Instant, Sleep, sleep, timeout, timeout_at},
};

/// How much of a file has to come in how much time, or all that is left of it. That is slow: 17 KB in a second.
const SLOW: u64 = 2 << 20;
const MOMENT: Duration = Duration::from_secs(120);
/// How long to go on with what is refused.
const PATIENCE: Duration = Duration::from_secs(20);
/// What is refused is still received up to this size. Otherwise, most clients would not get to read why.
const POLITE: u64 = 1 << 20;
/// Files that are not larger than this do not have to share the room with others. Nearly all of those that devices
/// make are not.
const SMALL: u64 = 2 << 20;

/// Those that come wait on the disk until they are whole.
pub struct Loads {
    folder: PathBuf,
    /// How many KB there may be more, of small files and of others.
    small: Arc<Semaphore>,
    large: Arc<Semaphore>,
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

/// A file that is here. What it takes of the room is free again once this is dropped.
pub struct Arrived {
    pub file: File,
    _taken: Option<OwnedSemaphorePermit>,
}

impl Loads {
    /// The files are in `folder`, without names, so that they are gone if the server is. They take up to `most` bytes,
    /// and small ones as much again.
    pub fn new(folder: PathBuf, most: u64) -> Self {
        let kb = usize::try_from(most / 1024).unwrap_or(usize::MAX).min(Semaphore::MAX_PERMITS);
        Self { folder, small: Arc::new(Semaphore::new(kb)), large: Arc::new(Semaphore::new(kb)) }
    }

    /// Receives a file of a size that is known. Only what has come of it counts, so nobody gets in the way of others
    /// who says that a large one is coming and never sends it. And as it has some of the room already, it does not
    /// wait for more: all could wait for each other.
    pub async fn receive(&self, mut from: Body, size: u64) -> Result<Arrived, Lost> {
        const STEP: u64 = 256 << 10;
        let mut file = tokio::fs::File::from_std(tempfile::tempfile_in(&self.folder)?);
        file.set_max_buf_size(PART);
        let room = if size <= SMALL { &self.small } else { &self.large };
        let mut taken: Option<OwnedSemaphorePermit> = None;
        let (mut got, mut has) = (0, 0);
        let (mut next_goal, mut end) = (SLOW, Instant::now() + MOMENT);
        while let Some(part) = timeout_at(end, next(&mut from)).await.map_err(|_| Lost::Late)? {
            let part = part.ok_or(Lost::Late)?;
            got += part.len() as u64;
            if got > size {
                return Err(Lost::Late);
            }
            if got >= next_goal {
                (next_goal, end) = (got + SLOW, Instant::now() + MOMENT);
            }
            if got > has {
                let more = (got - has).max(STEP).min(size - has);
                let kb = more.div_ceil(1024) as u32;
                let step = room.clone().try_acquire_many_owned(kb).map_err(|_| Lost::Busy)?;
                match &mut taken {
                    Some(t) => t.merge(step),
                    None => taken = Some(step),
                }
                has += more;
            }
            file.write_all(&part).await?;
        }
        if got != size {
            return Err(Lost::Late);
        }
        file.flush().await?;
        let mut file = file.into_std().await;
        file.rewind()?;
        Ok(Arrived { file, _taken: taken })
    }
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

/// A file on its way out. If it is replaced meanwhile, it ends too early, and whoever wanted it asks again.
pub struct Leaving {
    shelf: Arc<Shelf>,
    file: i64,
    /// Which part comes next, and how much there is left.
    n: u64,
    left: u64,
    part: Option<JoinHandle<Result<Vec<u8>, No>>>,
    end: Pin<Box<Sleep>>,
}
impl Leaving {
    pub fn new(shelf: Arc<Shelf>, file: i64, size: u64) -> Self {
        let most = MOMENT * u32::try_from(size / SLOW + 1).unwrap_or(u32::MAX);
        Self { shelf, file, n: 0, left: size, part: None, end: Box::pin(sleep(most)) }
    }
}
impl HttpBody for Leaving {
    type Data = Bytes;
    type Error = io::Error;

    fn poll_frame(mut self: Pin<&mut Self>, cx: &mut Context) -> Poll<Option<io::Result<Frame<Bytes>>>> {
        if self.left == 0 {
            return Poll::Ready(None);
        }
        if self.end.as_mut().poll(cx).is_ready() {
            return Poll::Ready(Some(Err(io::ErrorKind::TimedOut.into())));
        }
        let (file, n) = (self.file, self.n);
        let shelf = self.shelf.clone();
        let next = self.part.get_or_insert_with(|| tokio::task::spawn_blocking(move || shelf.part(file, n)));
        let part = ready!(Pin::new(next).poll(cx))?;
        let part = part.map_err(|_| io::Error::from(io::ErrorKind::UnexpectedEof))?;
        self.part = None;
        self.n += 1;
        self.left = self.left.saturating_sub(part.len() as u64);
        Poll::Ready(Some(Ok(Frame::data(part.into()))))
    }
    fn is_end_stream(&self) -> bool {
        self.left == 0
    }
    fn size_hint(&self) -> SizeHint {
        SizeHint::with_exact(self.left)
    }
}
