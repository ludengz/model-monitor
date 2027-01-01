use std::process::ExitCode;

fn main() -> ExitCode {
    model_monitor_bridge::run(std::env::args_os().skip(1), model_monitor_bridge::Host::production())
}
