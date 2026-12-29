//! How a request gets to a server and its reply back. A program sends it itself, on the side. In a browser only the
//! page can do that, so whatever needs a server is a future there: it stops until the page brings the reply.

#[cfg(target_family = "wasm")]
pub(crate) use page::send;
#[cfg(target_family = "wasm")]
pub use page::{Task, begin};
#[cfg(not(target_family = "wasm"))]
pub(crate) use program::{now, send};

/// A request to a server.
#[derive(Debug)]
pub struct Letter {
    pub method: &'static str,
    pub url: String,
    pub headers: Vec<(&'static str, String)>,
    pub body: Option<Vec<u8>>,
}

/// What came back.
#[derive(Debug)]
pub struct Reply {
    pub status: u16,
    /// Which version of the list this is.
    pub version: Option<String>,
    /// How much more the server takes.
    pub room: Option<String>,
    pub body: Vec<u8>,
}

pub(crate) enum Trouble {
    /// There is something else to do by now.
    Stopped,
    Because(String),
}

#[cfg(not(target_family = "wasm"))]
mod program {
    use super::{Letter, Reply, Trouble};
    use rustls::{CertificateError, crypto::ring};
    use std::{
        pin::pin,
        sync::{Arc, LazyLock, mpsc},
        task::{Context, Poll, Waker},
        time::Duration,
    };
    use ureq::{
        Agent, AsSendBody, Body, SendBody,
        http::{Request, Response},
        tls::{RootCerts, TlsConfig},
    };

    #[cfg(target_env = "musl")]
    use ureq::unversioned::transport::DefaultConnector;

    /// No file that Wax writes is larger, and a list of all of them is much smaller.
    const LARGEST: u64 = 256 << 20;
    /// How often to look whether there is still time for this.
    const NAP: Duration = Duration::from_millis(50);

    /// All that ask servers in this program share the connections.
    #[expect(
        deprecated,
        reason = "what goes through this is sealed already, and the other choice is hard to build"
    )]
    static AGENT: LazyLock<Agent> = LazyLock::new(|| {
        let android = cfg!(target_os = "android");
        let roots = if android { RootCerts::WebPki } else { RootCerts::PlatformVerifier };
        let tls = TlsConfig::builder()
            .unversioned_rustls_crypto_provider(Arc::new(ring::default_provider()))
            .root_certs(roots)
            .build();
        let config = Agent::config_builder()
            .tls_config(tls)
            .http_status_as_error(false)
            // The token is not for anybody else.
            .max_redirects(0)
            .user_agent(concat!("wax/", env!("CARGO_PKG_VERSION")))
            .timeout_connect(Some(Duration::from_secs(10)))
            .timeout_recv_response(Some(Duration::from_secs(60)))
            // A large file on a slow line.
            .timeout_global(Some(Duration::from_secs(600)));
        #[cfg(target_env = "musl")]
        return Agent::with_parts(config.build(), DefaultConnector::default(), names::Names::default());
        #[cfg(not(target_env = "musl"))]
        config.build().into()
    });

    /// A program that contains its C library asks only the servers for names. `getent`, which comes with the C
    /// library of most Linux systems, also asks what else this one is set up with, such as for the computers
    /// nearby, whose names end in `.local`.
    #[cfg(target_env = "musl")]
    mod names {
        use std::{net::IpAddr, process::Command};
        use ureq::{
            Error,
            config::Config,
            http::Uri,
            unversioned::{
                resolver::{DefaultResolver, ResolvedSocketAddrs, Resolver},
                transport::NextTimeout,
            },
        };

        #[derive(Debug, Default)]
        pub struct Names(DefaultResolver);

        impl Resolver for Names {
            fn resolve(
                &self,
                to: &Uri,
                how: &Config,
                time: NextTimeout,
            ) -> Result<ResolvedSocketAddrs, Error> {
                let name = to.host().filter(|n| n.to_ascii_lowercase().ends_with(".local"));
                let port = to.port_u16().unwrap_or(if to.scheme_str() == Some("http") { 80 } else { 443 });
                let mut all = self.empty();
                // It says each address once for every kind of connection.
                for ip in name.map(ask).unwrap_or_default().into_iter().take(16) {
                    all.push((ip, port).into());
                }
                if all.is_empty() { self.0.resolve(to, how, time) } else { Ok(all) }
            }
        }

        fn ask(name: &str) -> Vec<IpAddr> {
            let said = Command::new("getent").args(["ahosts", "--", name]).output();
            let said = said.map(|s| String::from_utf8_lossy(&s.stdout).into_owned()).unwrap_or_default();
            let streams = said.lines().filter(|l| l.contains("STREAM"));
            streams.filter_map(|l| l.split_whitespace().next()?.parse().ok()).collect()
        }
    }

    /// Sends it on the side, so that nobody waits for a slow server who has something else to do by now. It may
    /// arrive all the same then.
    pub async fn send(letter: Letter, go: &dyn Fn() -> bool) -> Result<Reply, Trouble> {
        let because = |e: &dyn ToString| Trouble::Because(e.to_string());
        let (tell, told) = mpsc::channel();
        let side = std::thread::Builder::new().name("wax server".into());
        side.spawn(move || {
            let _ = tell.send(ask(letter));
        })
        .map_err(|e| because(&e))?;
        loop {
            match told.recv_timeout(NAP) {
                Ok(done) => return done.map_err(|e| Trouble::Because(why(&e))),
                Err(mpsc::RecvTimeoutError::Timeout) if go() => {}
                Err(mpsc::RecvTimeoutError::Timeout) => return Err(Trouble::Stopped),
                Err(mpsc::RecvTimeoutError::Disconnected) => return Err(because(&"something went wrong")),
            }
        }
    }

    /// What went wrong, for a person to read.
    fn why(e: &ureq::Error) -> String {
        let tls = match e {
            ureq::Error::Rustls(tls) => Some(tls),
            ureq::Error::Io(io) => match io.get_ref().and_then(|e| e.downcast_ref()) {
                None => return io.to_string(),
                tls => tls,
            },
            _ => None,
        };
        let Some(rustls::Error::InvalidCertificate(wrong)) = tls else {
            return e.to_string();
        };
        let wrong = match wrong {
            CertificateError::Expired | CertificateError::ExpiredContext { .. } => "it has expired".into(),
            CertificateError::NotValidForName | CertificateError::NotValidForNameContext { .. } => {
                "it is for another address".into()
            }
            CertificateError::UnknownIssuer => "this computer does not trust who made it".into(),
            // What the system said.
            CertificateError::Other(other) => other.0.to_string(),
            other => other.to_string(),
        };
        format!("its certificate is not valid: {wrong}")
    }

    /// What is not encrypted on its way is for a server nearby, so it must not go through a proxy, which may be anywhere.
    fn send_near(asked: Request<impl AsSendBody>) -> Result<Response<Body>, ureq::Error> {
        if asked.uri().scheme_str() == Some("https") {
            return AGENT.run(asked);
        }
        AGENT.run(AGENT.configure_request(asked).proxy(None).build())
    }

    fn ask(letter: Letter) -> Result<Reply, ureq::Error> {
        let mut asked = Request::builder().method(letter.method).uri(letter.url);
        for (name, value) in letter.headers {
            asked = asked.header(name, value);
        }
        let mut reply = match letter.body {
            Some(body) => send_near(asked.body(&body[..])?)?,
            None => send_near(asked.body(SendBody::none())?)?,
        };
        let of = |name: &str| reply.headers().get(name).and_then(|v| v.to_str().ok()).map(Into::into);
        let (version, room) = (of("etag"), of("wax-room"));
        let status = reply.status().as_u16();
        let body = reply.body_mut().with_config().limit(LARGEST).read_to_vec()?;
        Ok(Reply { status, version, room, body })
    }

    /// Does what never has to wait for a page.
    pub fn now<T>(what: impl Future<Output = T>) -> T {
        match pin!(what).poll(&mut Context::from_waker(Waker::noop())) {
            Poll::Ready(done) => done,
            Poll::Pending => unreachable!("only a page lets others go on meanwhile"),
        }
    }

    #[cfg(test)]
    #[test]
    fn a_wrong_certificate_is_told_in_words() {
        let told = |wrong| why(&std::io::Error::other(rustls::Error::InvalidCertificate(wrong)).into());
        let by_the_system =
            CertificateError::Other(rustls::OtherError(Arc::from(Box::from("not trusted: -67843"))));
        assert_eq!(told(by_the_system), "its certificate is not valid: not trusted: -67843");
        assert_eq!(
            told(CertificateError::NotValidForName),
            "its certificate is not valid: it is for another address"
        );
        assert_eq!(why(&std::io::Error::other("Connection refused").into()), "Connection refused");
    }
}

#[cfg(target_family = "wasm")]
mod page {
    use super::{Letter, Reply, Trouble};
    use std::{
        cell::RefCell,
        future::poll_fn,
        pin::Pin,
        task::{Context, Poll, Waker},
    };

    enum Post {
        Nothing,
        Out(Letter),
        In(Result<Reply, String>),
    }
    thread_local! {
        /// Only between here and whoever goes on with the task, so there is never more than one.
        static POST: RefCell<Post> = const { RefCell::new(Post::Nothing) };
    }

    pub async fn send(letter: Letter, go: &dyn Fn() -> bool) -> Result<Reply, Trouble> {
        POST.set(Post::Out(letter));
        let reply = poll_fn(|_| match POST.replace(Post::Nothing) {
            Post::In(reply) => Poll::Ready(reply),
            other => {
                POST.set(other);
                Poll::Pending
            }
        });
        reply.await.map_err(|why| if go() { Trouble::Because(why) } else { Trouble::Stopped })
    }

    /// Something that needs a server, and waits for the reply to a letter.
    pub struct Task(Pin<Box<dyn Future<Output = String>>>);

    /// Does it, until the first letter is to be sent.
    pub fn begin(what: impl Future<Output = String> + 'static) -> Result<String, (Task, Letter)> {
        Task(Box::pin(what)).go_on()
    }

    impl Task {
        /// Goes on with the reply, or with why there is none.
        pub fn hear(self, reply: Result<Reply, String>) -> Result<String, (Task, Letter)> {
            POST.set(Post::In(reply));
            self.go_on()
        }

        fn go_on(mut self) -> Result<String, (Task, Letter)> {
            let done = self.0.as_mut().poll(&mut Context::from_waker(Waker::noop()));
            match (done, POST.replace(Post::Nothing)) {
                (Poll::Ready(done), _) => Ok(done),
                (Poll::Pending, Post::Out(letter)) => Err((self, letter)),
                (Poll::Pending, _) => unreachable!("it waits only for replies"),
            }
        }
    }
}
