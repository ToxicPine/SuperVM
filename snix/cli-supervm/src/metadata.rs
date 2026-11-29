//! The Nix daemon protocol endpoint guests query for store path metadata.
//!
//! One listener serves any number of guests. It is read-only and treats every
//! client as untrusted, so what a guest can learn is decided by the view chosen
//! here, not by who connects: a vsock peer CID names a transport endpoint the
//! operator assigned, and is not checked.

use clap::Parser;
use nix_compat::nix_daemon::{handler::NixDaemon, worker_protocol::Trust};
use nix_daemon::ReadOnlyDaemon;
use snix_cli::make_listener;
use snix_store::{
    pathinfoservice::{ClosureSnapshot, PathInfoService},
    utils::{ServiceUrlsGrpc, construct_services},
};
use std::{error::Error, io, path::PathBuf, sync::Arc, time::Duration};
use tokio::{sync::watch, task::JoinSet, time::timeout};
use tokio_listener::{Listener, ListenerAddress, ListenerAddressLFlag};
use tracing::error;

#[derive(Parser)]
pub(crate) struct Args {
    #[clap(flatten)]
    service_addrs: ServiceUrlsGrpc,

    /// A Unix socket path, or `vsock:2:PORT` to listen for guests on the host.
    #[clap(flatten)]
    listen_args: ListenerAddressLFlag,

    #[clap(flatten)]
    tracing_args: snix_tracing::TracingArgs,

    /// Answer for every path in the store, including paths added later.
    #[arg(long, required_unless_present = "closure_roots")]
    whole_store: bool,

    /// Answer only for the reference closure of these store paths, resolved
    /// once at startup. Repeat for several roots.
    #[arg(
        long = "closure-root",
        value_name = "STORE_PATH",
        conflicts_with = "whole_store"
    )]
    closure_roots: Vec<String>,

    /// Publish listener readiness to a new file in a private directory.
    #[arg(long, value_name = "PATH")]
    ready_file: Option<PathBuf>,
}

pub(crate) async fn execute(args: Args) -> Result<(), Box<dyn Error + Send + Sync>> {
    let mut tracing_handle = snix_tracing::TracingBuilder::default()
        .handle_tracing_args(&args.tracing_args)
        .build()?;

    let result = {
        let (shutdown, stopping) = watch::channel(());
        let run = run(args, stopping);
        tokio::pin!(run);
        tokio::select! {
            _ = snix_cli::shutdown_signal() => {
                let _ = shutdown.send(());
                match timeout(Duration::from_secs(2), &mut run).await {
                    Ok(result) => result,
                    Err(_) => {
                        error!("Nix listener shutdown timed out");
                        Err(io::Error::new(io::ErrorKind::TimedOut, "Nix listener shutdown deadline").into())
                    }
                }
            }
            result = &mut run => result,
        }
    };
    if let Err(err) = tracing_handle.shutdown().await {
        eprintln!("failed to shutdown tracing: {err}");
    }
    result
}

async fn run(cli: Args, stopping: watch::Receiver<()>) -> Result<(), Box<dyn Error + Send + Sync>> {
    let (
        _blob_store,
        _chunk_store,
        blob_engine,
        directory_service,
        path_info_service,
        _nar_calculation_service,
    ) = construct_services(cli.service_addrs).await?;

    let paths: Arc<dyn PathInfoService> = if cli.whole_store {
        path_info_service
    } else {
        ClosureSnapshot::from_guest_roots(path_info_service.as_ref(), &cli.closure_roots).await?
    };
    let store = ReadOnlyDaemon::new(paths, blob_engine, directory_service);

    // Nothing listens until the view is resolved, and readiness follows the bind.
    let listener = bind(cli.listen_args).await?;
    if let Some(path) = cli.ready_file {
        snix_cli::publish_readiness(&path, b"ready\n")?;
    }
    Ok(serve(listener, store, stopping).await?)
}

/// Guests reach the host over vsock, and local clients over a Unix socket.
/// There is no default address and no TCP.
async fn bind(args: ListenerAddressLFlag) -> io::Result<Listener> {
    let invalid = |message| io::Error::new(io::ErrorKind::InvalidInput, message);
    let address = args
        .listen_address
        .ok_or_else(|| invalid("an explicit guest listener address is required"))?;
    let supported = match address {
        ListenerAddress::Path(_) => true,
        #[cfg(target_os = "linux")]
        ListenerAddress::Vsock { .. } => true,
        _ => false,
    };
    if !supported {
        return Err(invalid(
            "guest metadata requires a Unix socket path or native vsock",
        ));
    }
    make_listener(&address, &args.listener_options).await
}

/// Serve until told to stop, then abort the sessions still open.
async fn serve(
    mut listener: Listener,
    store: ReadOnlyDaemon,
    mut stopping: watch::Receiver<()>,
) -> io::Result<()> {
    const MAX_CLIENTS: usize = 64;
    let io = Arc::new(store);
    let mut clients = JoinSet::new();
    let result = loop {
        let (connection, _peer) = tokio::select! {
            biased;
            _ = stopping.changed() => break Ok(()),
            finished = clients.join_next(), if !clients.is_empty() => {
                if let Some(Err(err)) = finished {
                    error!(%err, "Nix client task failed");
                }
                continue;
            }
            accepted = listener.accept(), if clients.len() < MAX_CLIENTS => match accepted {
                Ok(accepted) => accepted,
                Err(err) => break Err(err),
            },
        };
        let io = io.clone();
        clients.spawn(async move {
            let handshake = NixDaemon::initialize_with_trust(io, connection, Trust::NotTrusted);
            match timeout(Duration::from_secs(5), handshake).await {
                Ok(Ok(mut daemon)) => {
                    if let Err(error) = daemon.handle_client().await
                        // A client that hangs up has simply finished.
                        && error.kind() != io::ErrorKind::UnexpectedEof
                    {
                        error!(?error, "client error");
                    }
                }
                Ok(Err(err)) => error!(%err, "nix-daemon handshake failed"),
                Err(_) => error!("nix-daemon handshake timed out"),
            }
        });
    };
    drop(listener);
    clients.shutdown().await;
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    const ROOT: &str = "/nix/store/00000000000000000000000000000000-fixture";

    fn parse(args: &[&str]) -> Result<Args, clap::Error> {
        Args::try_parse_from([&["metadata"], args].concat())
    }

    #[test]
    fn the_view_is_chosen_explicitly_and_only_once() {
        assert!(parse(&["-l", "/tmp/m.sock", "--whole-store"]).is_ok());
        assert!(parse(&["-l", "/tmp/m.sock", "--closure-root", ROOT]).is_ok());
        assert!(parse(&["-l", "/tmp/m.sock"]).is_err());
        assert!(parse(&["-l", "/tmp/m.sock", "--whole-store", "--closure-root", ROOT]).is_err());
    }

    #[tokio::test]
    async fn only_unix_and_vsock_listeners_are_accepted() {
        // Both cases fail before binding, so neither needs a device.
        for listener in [&[][..], &["-l", "127.0.0.1:0"]] {
            let args = parse(&[listener, &["--whole-store"]].concat()).unwrap();
            let error = bind(args.listen_args).await.err().unwrap();
            assert_eq!(error.kind(), io::ErrorKind::InvalidInput);
        }
    }
}
