//! Lets connections in, but not more than there is room for, and ends those on which nothing happens.

use axum::serve::Listener;
use std::{
    io,
    net::SocketAddr,
    pin::Pin,
    sync::Arc,
    task::{Context, Poll, ready},
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncWrite, ReadBuf},
    net::{TcpListener, TcpStream},
    sync::{OwnedSemaphorePermit, Semaphore},
    time::{Instant, Sleep, sleep_until},
};

/// So many at the same time. Others wait.
const MOST: usize = 1_000;
/// Longer than anybody who means well is silent.
const IDLE: Duration = Duration::from_secs(120);

pub struct Door {
    listener: TcpListener,
    room: Arc<Semaphore>,
}
impl Door {
    pub fn new(listener: TcpListener) -> Self {
        Self { listener, room: Arc::new(Semaphore::new(MOST)) }
    }
}
impl Listener for Door {
    type Io = Guest;
    type Addr = SocketAddr;

    async fn accept(&mut self) -> (Guest, SocketAddr) {
        let place = self.room.clone().acquire_owned().await.expect("it is never closed");
        // This one goes on if there are too many open files.
        let (stream, from) = Listener::accept(&mut self.listener).await;
        let last = Instant::now();
        let guest = Guest { stream, last, alarm: Box::pin(sleep_until(last + IDLE)), _place: place };
        (guest, from)
    }
    fn local_addr(&self) -> io::Result<SocketAddr> {
        self.listener.local_addr()
    }
}

/// A connection.
pub struct Guest {
    stream: TcpStream,
    /// When something was last said, on either side.
    last: Instant,
    alarm: Pin<Box<Sleep>>,
    _place: OwnedSemaphorePermit,
}
impl Guest {
    fn heard<T>(&mut self, cx: &mut Context, said: Poll<io::Result<T>>) -> Poll<io::Result<T>> {
        if said.is_ready() {
            self.last = Instant::now();
            return said;
        }
        loop {
            ready!(self.alarm.as_mut().poll(cx));
            let end = self.last + IDLE;
            if end <= Instant::now() {
                return Poll::Ready(Err(io::ErrorKind::TimedOut.into()));
            }
            self.alarm.as_mut().reset(end);
        }
    }
}
impl AsyncRead for Guest {
    fn poll_read(mut self: Pin<&mut Self>, cx: &mut Context, to: &mut ReadBuf) -> Poll<io::Result<()>> {
        let said = Pin::new(&mut self.stream).poll_read(cx, to);
        self.heard(cx, said)
    }
}
impl AsyncWrite for Guest {
    fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context, what: &[u8]) -> Poll<io::Result<usize>> {
        let said = Pin::new(&mut self.stream).poll_write(cx, what);
        self.heard(cx, said)
    }
    fn poll_write_vectored(
        mut self: Pin<&mut Self>,
        cx: &mut Context,
        what: &[io::IoSlice],
    ) -> Poll<io::Result<usize>> {
        let said = Pin::new(&mut self.stream).poll_write_vectored(cx, what);
        self.heard(cx, said)
    }
    fn is_write_vectored(&self) -> bool {
        self.stream.is_write_vectored()
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_shutdown(cx)
    }
}
