//! Standalone `mumbo-mixer` worker binary (`--features livekit`).
//!
//! Reads configuration strictly from environment variables, routes all logs to
//! `stderr`, never logs secrets or join JWTs, and shuts down cleanly on
//! `SIGTERM` / `SIGINT` with exit code `0`.

use std::process::ExitCode;

use mumbo_mixer::worker::{run_worker, WorkerConfig};
use tokio::sync::watch;

#[tokio::main]
async fn main() -> ExitCode {
    let config = match WorkerConfig::from_env() {
        Ok(cfg) => cfg,
        Err(err) => {
            eprintln!("mumbo-mixer: configuration error: {err}");
            return ExitCode::FAILURE;
        }
    };

    eprintln!(
        "mumbo-mixer: starting worker_id={} version={} max_rooms={} node_ids={:?}",
        config.worker_id, config.version, config.max_rooms, config.node_ids
    );

    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    tokio::spawn(async move {
        wait_for_shutdown_signal().await;
        eprintln!("mumbo-mixer: received shutdown signal");
        let _ = shutdown_tx.send(true);
    });

    match run_worker(config, shutdown_rx).await {
        Ok(()) => {
            eprintln!("mumbo-mixer: exited cleanly");
            ExitCode::SUCCESS
        }
        Err(err) => {
            eprintln!("mumbo-mixer: fatal error: {err}");
            ExitCode::FAILURE
        }
    }
}

async fn wait_for_shutdown_signal() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{signal, SignalKind};
        let mut sigterm = match signal(SignalKind::terminate()) {
            Ok(s) => s,
            Err(_) => {
                let _ = tokio::signal::ctrl_c().await;
                return;
            }
        };
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {}
            _ = sigterm.recv() => {}
        }
    }

    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}
