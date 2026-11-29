//! Snix with the guest storage commands SuperVM composes on the command line.

mod metadata;

use clap::{Parser, Subcommand};
use snix_cli::SnixCliResult;

#[global_allocator]
static GLOBAL: mimalloc::MiMalloc = mimalloc::MiMalloc;

#[derive(Parser)]
#[command(name = "snix", about = "Prepare and serve Snix stores", version)]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Prepare, index, or serve a store.
    Store(snix_cli_store::command::Args),
    /// Serve SuperVM guest endpoints.
    #[command(name = "supervm", subcommand)]
    SuperVm(SuperVmCommand),
}

#[derive(Subcommand)]
enum SuperVmCommand {
    /// Answer guest Nix store queries from a read-only view of the store.
    Metadata(metadata::Args),
}

fn main() -> SnixCliResult<()> {
    let command = Cli::parse().command;
    let mut runtime = tokio::runtime::Builder::new_multi_thread();
    runtime.enable_all();
    // A metadata listener answers short queries from a few guests, and one may
    // run per closure. It does not need a worker thread for every host CPU.
    if matches!(command, Command::SuperVm(SuperVmCommand::Metadata(_))) {
        runtime.worker_threads(2);
    }
    runtime.build()?.block_on(async {
        match command {
            Command::Store(args) => snix_cli_store::command::execute(args).await,
            Command::SuperVm(SuperVmCommand::Metadata(args)) => metadata::execute(args).await,
        }
    })
}
