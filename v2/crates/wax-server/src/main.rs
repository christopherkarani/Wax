use clap::Parser;
use std::{net::SocketAddr, path::PathBuf};
use wax_server::{Settings, serve};

/// Keeps the sealed files through which devices share a Wax store.
///
/// It speaks plain HTTP. For other devices to reach it, put a server in front of it that speaks HTTPS, such as Caddy.
#[derive(Parser)]
#[command(version)]
struct Args {
    /// Where to listen
    #[arg(long, env = "WAX_SERVER_LISTEN", default_value = "127.0.0.1:8787")]
    listen: SocketAddr,
    /// The database, a single file. It is all there is to back up
    #[arg(long, env = "WAX_SERVER_DATABASE", default_value = "wax-server.db")]
    database: PathBuf,
    /// Only who has this key can begin to share through this server. Without one, everybody can who reaches it
    #[arg(long, env = "WAX_SERVER_KEY", hide_env_values = true)]
    key: Option<String>,
    /// How many MB each store may take
    #[arg(long, env = "WAX_SERVER_MOST_EACH", default_value_t = 1_000)]
    most_each: u64,
    /// How many MB all of them may take together
    #[arg(long, env = "WAX_SERVER_MOST", default_value_t = 20_000)]
    most: u64,
}

#[tokio::main]
async fn main() -> std::process::ExitCode {
    if let Err(e) = run().await {
        eprintln!("wax-server: {e}");
        return 1.into();
    }
    0.into()
}

async fn run() -> Result<(), Box<dyn std::error::Error>> {
    let args = Args::parse();
    let settings = Settings {
        database: args.database,
        key: args.key.filter(|k| !k.is_empty()),
        most_each: args.most_each.saturating_mul(1_000_000),
        most: args.most.saturating_mul(1_000_000),
    };
    let listener = tokio::net::TcpListener::bind(args.listen).await?;
    println!("Listening on http://{}", listener.local_addr()?);
    serve(listener, settings, end()).await?;
    Ok(())
}

/// Waits until somebody ends the program.
async fn end() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        if let Ok(mut told) = signal(SignalKind::terminate()) {
            tokio::select! { _ = told.recv() => {}, _ = tokio::signal::ctrl_c() => {} }
            return;
        }
    }
    let _ = tokio::signal::ctrl_c().await;
}
