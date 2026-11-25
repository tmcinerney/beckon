use std::{
    collections::{BTreeMap, BTreeSet},
    env,
    fs::{self, OpenOptions},
    io::{BufRead, BufReader, ErrorKind, Write},
    os::unix::net::{UnixListener, UnixStream},
    path::PathBuf,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, bail};
use beckon::{
    config::{self},
    core::{
        AgentPresentation, AgentRef, AgentSource, BindingService, BindingStore,
        PresentationTokenWrite,
    },
    display::{DeviceEvent, DisplaySet},
    herdr::{HerdrCli, discover_sessions},
    hid::{self, Status, StatusSnapshot},
    input::ConfiguredInput,
    session::SessionRouter,
    state::JsonBindingStore,
    switches::{Switches, SystemEmitter},
    terminal::{self, SurfaceHandle, SurfaceRecord, TerminalLink},
};
use clap::{Args, Parser, Subcommand};
use global_hotkey::{GlobalHotKeyEvent, GlobalHotKeyManager};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tao::event_loop::{ControlFlow, EventLoop, EventLoopBuilder};
use tracing::{debug, info};
use tracing_subscriber::EnvFilter;

mod daemon_backend;

#[derive(Parser)]
#[command(
    name = "beckon",
    version,
    about = "Bind agents to navigation keys and render their state to device lights",
    long_about = "Beckon is a local, display-and-navigation-first companion for agent\n\
terminals. Sources are pluggable and declared in configuration (Rex blocks and\n\
Herdr panes today). It binds an explicitly selected agent to a configured key,\n\
shows bindings, focuses a bound agent, and renders state to device lights. It\n\
never sends keystrokes unless a chord action is explicitly configured or the\n\
repeat-press confirmation action is explicitly enabled.",
    after_help = "AGENT WORKFLOW:\n\
  1. Run `beckon status` to inspect currently occupied keys.\n\
  2. Verify the intended pane ID, then run `beckon bind --pane <id> --key key3`;\n\
     omit --key only when first-free assignment is intended.\n\
  3. From any context, run `beckon release --key key3` to clear that key.\n\
\n\
The `beckond` command is an installed PATH wrapper for `beckon daemon`. Normally\n\
Home Manager starts it. Start it manually only for local development or recovery.\n\
Use `beckon hid` only for wired firmware diagnostics; its write commands affect\n\
LED status display, never ordinary keyboard input."
)]
struct Cli {
    #[command(subcommand)]
    command: CommandLine,
}

#[derive(Subcommand)]
enum CommandLine {
    /// Clear inferred feedback state and release any held output for a device.
    Reset {
        #[arg(long)]
        device: String,
    },
    /// Print configured physical controls, binding targets and action references.
    Keys,
    /// Create a commented configuration template without overwriting an existing file.
    #[command(
        long_about = "Create the optional machine-local configuration template.\n\
This is safe to run repeatedly: it refuses to overwrite an existing file."
    )]
    Init,
    /// Validate the Beckon configuration file.
    Config {
        #[command(subcommand)]
        command: ConfigCommand,
    },
    /// Run the local single-writer binding daemon (normally invoked as beckond).
    #[command(
        long_about = "Run Beckon's local daemon. It serializes binding changes, follows Herdr\n\
pane state, renders LEDs, and handles global key navigation.\n\
\n\
Normally Home Manager runs this as `beckond`; do not start a second copy unless\n\
you are deliberately recovering or developing the service."
    )]
    Daemon,
    /// Bind an explicitly selected pane or block to a Beckon key.
    #[command(
        long_about = "Explicitly register one agent with one logical Beckon key.\n\
\n\
Provide a nonblank `--pane <id>` (a Herdr pane ID or Rex block ID). Beckon\n\
searches across configured sources; add `--session` to narrow the search.\n\
Inherited identity environment variables do not select the target.\n\
\n\
Specify a configured id, e.g. `--key key1`, to choose a key. Omitting --key uses the\n\
first available key, except that an already-bound agent keeps its existing key.\n\
Beckon never auto-registers agents. A requested key that is already occupied\n\
is not replaced: release it first with `beckon release --key key1`.\n\
\n\
Run `beckon keys` to inspect physical mappings and their binding ids."
    )]
    Bind(BindArgs),
    /// Clear a Beckon binding by explicit pane or key, or clear all bindings.
    #[command(
        long_about = "Remove a Beckon registration. Provide a nonblank `--pane <id>` and\n\
optionally `--session` to narrow the search across configured sources. Inherited\n\
identity environment variables do not select the target. Alternatively, use\n\
a configured key (e.g. `--key key1`) or `--all` from anywhere.\n\
This changes only the local Beckon binding and the pane's visible fkey token; it\n\
does not close a pane or control an agent."
    )]
    Release(ReleaseArgs),
    /// Print every live Herdr pane with its resolved title and Beckon binding.
    Status,
    /// Force the daemon to refresh its agent snapshots and republish the display.
    Refresh,
    /// List the terminal surfaces the configured backend can see.
    #[command(
        long_about = "List the terminal surfaces the configured [terminal] backend can see, marking
\
adopted ones. This is read-only: Beckon never infers which surface displays
\
which session."
    )]
    Terminals(TerminalsArgs),
    /// Record which terminal surface displays a Herdr session.
    #[command(
        long_about = "Explicitly record that one terminal surface (from `beckon terminals`)\n\
displays one Herdr session. Beckon raises that surface before focusing a bound\n\
pane in the session. The record lives in the state directory, not in\n\
configuration, and is only ever changed by this command or `beckon forget`."
    )]
    Adopt(AdoptArgs),
    /// Remove an adopted terminal surface for a session.
    #[command(
        long_about = "Remove the adopted surface record for one session. This works without\n\
a configured backend so it can clean up stale records even after the terminal\n\
setup changed."
    )]
    Forget(ForgetArgs),
    /// Print the hardware-neutral LED plan. This does not write to a keyboard.
    Preview(PreviewArgs),
    /// Inspect or explicitly test the USB-only Beckon status endpoint.
    #[command(
        long_about = "Inspect or test the wired, vendor-specific Glove80 status endpoint.\n\
`list` and `probe` are read-only. `send` changes only status LEDs.\n\
`send-malformed --confirm` intentionally sends a rejected test frame. None of\n\
these commands write ordinary keyboard input or control Herdr agents."
    )]
    Hid {
        #[command(subcommand)]
        command: HidCommand,
    },
    /// Log configured global-shortcut events until interrupted.
    ListenKeys,
    /// Focus the agent bound to a logical key, as a pad press would.
    Focus(FocusArgs),
    /// Drive the Creator Micro 2 indicator keys and ring.
    CreatorMicro {
        #[command(subcommand)]
        command: CreatorMicroCommand,
    },
    /// Manage Work Louder InputKit pairing and credentials.
    Inputkit {
        #[command(subcommand)]
        command: InputkitCommand,
    },
}

#[derive(Subcommand)]
enum InputkitCommand {
    /// Pair Beckon with the local Work Louder Input app and save 0600 credentials.
    Pair(InputkitPairArgs),
}

#[derive(Args)]
struct InputkitPairArgs {
    /// Optional configured inputkit device id to read host/port/credentials from.
    #[arg(long)]
    device: Option<String>,
    /// Localhost address of InputKit (default: configured device or 127.0.0.1).
    #[arg(long)]
    host: Option<String>,
    /// InputKit WebSocket port (default: configured device or 19147).
    #[arg(long)]
    port: Option<u16>,
    /// Path to save 0600 credentials JSON (default: configured device or XDG state dir).
    #[arg(long)]
    credentials: Option<PathBuf>,
    /// Application name shown in Input's authorization prompt (default: Beckon).
    #[arg(long)]
    application_name: Option<String>,
}

#[derive(Args)]
struct FocusArgs {
    /// Configured binding id, for example key4.
    #[arg(long)]
    key: String,
}

#[derive(Subcommand)]
enum CreatorMicroCommand {
    /// Check configured addresses against the device's current keymap (read-only).
    Check,
    /// Paint every agent state, then highlight a key when it is pressed.
    Demo,
    /// Turn every indicator and the ring off.
    Off,
    /// Log every HID key notification, including non-AG macro keys.
    Listen,
    /// Read a device file to stdout or a local path.
    Get(CreatorMicroFileArgs),
    /// Write a local file to the device filesystem in one transaction.
    Put(CreatorMicroFileArgs),
    /// Compare a local file against the device copy; exit non-zero on drift.
    Verify(CreatorMicroFileArgs),
}

#[derive(Args)]
struct CreatorMicroFileArgs {
    /// Remote filename on the device filesystem.
    remote: String,
    /// Local file path (read for get, written for put, compared for verify).
    local: std::path::PathBuf,
}

#[derive(Subcommand)]
enum ConfigCommand {
    /// Parse the configuration without starting the daemon or changing state.
    Check,
    /// Ask the daemon for its typed, effective configuration model.
    Show,
    /// Change the selected theme through the daemon; writes only settings.toml.
    Theme { name: String },
}

#[derive(Args)]
struct BindArgs {
    #[arg(long)]
    key: Option<String>,
    #[command(flatten)]
    pane: PaneArgs,
}

#[derive(Args)]
struct PaneArgs {
    /// Explicit pane or block ID. Required when targeting a pane.
    #[arg(long)]
    pane: Option<String>,
    /// Session or source scope to search for the pane ID.
    #[arg(long)]
    session: Option<String>,
}

impl PaneArgs {
    fn explicit_target(self) -> Result<(String, Option<String>)> {
        let pane_id = self
            .pane
            .filter(|id| !id.trim().is_empty())
            .context("an explicit nonblank --pane <id> is required")?;
        Ok((pane_id, self.session))
    }
}

#[derive(Args)]
struct ReleaseArgs {
    /// Clear every Beckon binding. This does not close panes or control agents.
    #[arg(long, conflicts_with_all = ["key", "pane"])]
    all: bool,
    /// Clear the binding assigned to this physical key from any pane.
    #[arg(long)]
    key: Option<String>,
    #[command(flatten)]
    pane: PaneArgs,
}

#[derive(Args)]
struct PreviewArgs {
    /// Show one example for every agent state without querying Herdr.
    #[arg(long)]
    all_states: bool,
    /// Emit the render plan as JSON.
    #[arg(long)]
    json: bool,
}

#[derive(Args)]
struct TerminalsArgs {
    /// Emit surfaces as JSON for scripts.
    #[arg(long)]
    json: bool,
}

#[derive(Args)]
struct AdoptArgs {
    /// Herdr session whose surface this is.
    #[arg(long)]
    session: String,
    /// Surface handle exactly as printed by `beckon terminals`.
    #[arg(long)]
    terminal: String,
}

#[derive(Args)]
struct ForgetArgs {
    /// Herdr session whose surface record should be removed.
    #[arg(long)]
    session: String,
}

#[derive(Subcommand)]
enum HidCommand {
    /// List matching USB vendor HID interfaces without opening or writing them.
    List,
    /// Open the one matching USB vendor interface without writing keyboard state.
    Probe,
    /// Send one caller-supplied, valid 32-byte status snapshot.
    Send(HidSendArgs),
    /// Send a malformed short report to verify firmware rejection.
    SendMalformed(HidMalformedArgs),
}

#[derive(Args)]
struct HidSendArgs {
    /// Snapshot sequence number (0 through 255).
    #[arg(long)]
    sequence: u8,
    /// Exactly ten comma-separated states, F1 through F10.
    #[arg(long, value_delimiter = ',', num_args = 1..)]
    states: Vec<Status>,
}

#[derive(Args)]
struct HidMalformedArgs {
    /// Required acknowledgement because this deliberately sends an invalid report.
    #[arg(long)]
    confirm: bool,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
enum Request {
    RuntimeSnapshot {
        version: u32,
    },
    ConfigModel {},
    SetPresentation {
        expected_revision: String,
        change: beckon::settings::PresentationChange,
    },
    ReleaseBinding {
        key: String,
        reference: BindingTarget,
    },
    SetTheme {
        name: String,
    },
    ResetControls {
        device: String,
    },
    Bind {
        pane_id: String,
        #[serde(default)]
        session: Option<String>,
        key: Option<String>,
        /// Integration that owns the agent. Omitted by older CLI clients.
        #[serde(default)]
        source: Option<String>,
    },
    ReleasePane {
        pane_id: String,
        #[serde(default)]
        session: Option<String>,
        #[serde(default)]
        source: Option<String>,
    },
    ReleaseKey {
        key: String,
    },
    ReleaseAll {},
    Status {},
    Refresh {},
    FocusKey {
        key: String,
    },
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct BindingTarget {
    source: String,
    session: String,
    pane_id: String,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum Response {
    Ok { data: Value },
    Error { message: String },
}

fn main() -> Result<()> {
    initialize_tracing();
    match Cli::parse().command {
        CommandLine::Init => config::initialize(),
        CommandLine::Reset { device } => client(Request::ResetControls { device }),
        CommandLine::Config {
            command: ConfigCommand::Show,
        } => client(Request::ConfigModel {}),
        CommandLine::Config {
            command: ConfigCommand::Theme { name },
        } => client(Request::SetTheme { name }),
        CommandLine::Config {
            command: ConfigCommand::Check,
        } => {
            config::load()?;
            println!("{} is valid", config::path().display());
            Ok(())
        }
        CommandLine::Daemon => daemon(),
        CommandLine::Bind(args) => {
            let (pane_id, session) = args.pane.explicit_target()?;
            client(Request::Bind {
                pane_id,
                session,
                key: args.key,
                source: None,
            })
        }
        CommandLine::Release(args) if args.all => client(Request::ReleaseAll {}),
        CommandLine::Release(args) => match args.key {
            Some(key) => {
                if args.pane.pane.is_some() {
                    bail!("--key and --pane cannot be used together");
                }
                client(Request::ReleaseKey { key })
            }
            None => {
                let (pane_id, session) = args.pane.explicit_target()?;
                client(Request::ReleasePane {
                    pane_id,
                    session,
                    source: None,
                })
            }
        },
        CommandLine::Status => client(Request::Status {}),
        CommandLine::Keys => {
            let config = config::load()?;
            println!("{}", serde_json::to_string_pretty(&config.devices)?);
            Ok(())
        }
        CommandLine::Refresh => client(Request::Refresh {}),
        CommandLine::Terminals(args) => terminals_command(args),
        CommandLine::Adopt(args) => adopt_command(args),
        CommandLine::Forget(args) => forget_command(args),
        CommandLine::Preview(args) => preview(args),
        CommandLine::Hid { command } => hid_command(command),
        CommandLine::ListenKeys => listen_keys(),
        CommandLine::CreatorMicro { command } => creator_micro_command(command),
        CommandLine::Inputkit { command } => inputkit_command(command),
        CommandLine::Focus(args) => client(Request::FocusKey { key: args.key }),
    }
}

/// Beckon needs Tao's main-thread event loop for global hotkeys, but it has no
/// windows or user-facing app surface. Accessory policy keeps a launchd-managed
/// daemon out of the Dock and application switcher.
fn background_event_loop() -> EventLoop<()> {
    let mut event_loop = EventLoopBuilder::new().build();
    #[cfg(target_os = "macos")]
    {
        use tao::platform::macos::{ActivationPolicy, EventLoopExtMacOS};

        event_loop.set_activation_policy(ActivationPolicy::Accessory);
        event_loop.set_activate_ignoring_other_apps(false);
    }
    event_loop
}

/// Beckond writes structured diagnostics to stderr, which Home Manager's
/// launchd service persists in its configured `beckond.error.log`. `BECKON_LOG`
/// accepts normal EnvFilter values, e.g. `BECKON_LOG=debug` while diagnosing an
/// input issue. Keeping diagnostics opt-in avoids noisy per-key logs normally.
fn initialize_tracing() {
    let filter =
        EnvFilter::try_from_env("BECKON_LOG").unwrap_or_else(|_| EnvFilter::new("beckon=info"));
    tracing_subscriber::fmt()
        .with_env_filter(filter)
        .with_ansi(false)
        .with_target(false)
        .compact()
        .init();
}

fn inputkit_command(command: InputkitCommand) -> Result<()> {
    match command {
        InputkitCommand::Pair(args) => {
            let configured_opts = if let Some(ref wanted) = args.device {
                let cfg = config::load().context("load Beckon configuration for --device")?;
                let dev = cfg
                    .devices
                    .into_iter()
                    .find(|d| d.definition.adapter == "inputkit" && d.id == *wanted)
                    .ok_or_else(|| {
                        anyhow::anyhow!("no configured inputkit device named {wanted:?}")
                    })?;
                Some(beckon::inputkit::options(&dev)?)
            } else {
                config::load().ok().and_then(|cfg| {
                    cfg.devices
                        .into_iter()
                        .find(|d| d.definition.adapter == "inputkit")
                        .and_then(|d| beckon::inputkit::options(&d).ok())
                })
            };

            let host = args
                .host
                .or_else(|| configured_opts.as_ref().map(|o| o.host.clone()))
                .unwrap_or_else(|| beckon::inputkit::DEFAULT_HOST.into());
            let port = args
                .port
                .or_else(|| configured_opts.as_ref().map(|o| o.port))
                .unwrap_or(beckon::inputkit::DEFAULT_PORT);
            let application_name = args
                .application_name
                .or_else(|| configured_opts.as_ref().map(|o| o.application_name.clone()))
                .unwrap_or_else(|| beckon::inputkit::DEFAULT_APPLICATION_NAME.into());
            let credentials_path = match args.credentials {
                Some(path) => path,
                None => match configured_opts {
                    Some(ref opts) => opts.credentials_path()?,
                    None => beckon::inputkit::protocol::default_credentials_path(),
                },
            };

            let app_id = beckon::inputkit::pair(&host, port, &application_name, &credentials_path)?;
            println!(
                "Paired InputKit applicationId={app_id} and saved 0600 credentials to {}",
                credentials_path.display()
            );
            Ok(())
        }
    }
}

fn hid_command(command: HidCommand) -> Result<()> {
    match command {
        HidCommand::List => {
            let endpoints = hid::list()?;
            if endpoints.is_empty() {
                println!(
                    "No Beckon USB status endpoints found (expected {:04X}:{:04X}, usage page 0x{:04X}, usage 0x{:04X}).",
                    hid::GLOVE80_VENDOR_ID,
                    hid::GLOVE80_PRODUCT_ID,
                    hid::VENDOR_USAGE_PAGE,
                    hid::STATUS_USAGE
                );
            } else {
                for endpoint in endpoints {
                    println!(
                        "{:04X}:{:04X}\tinterface={}\t{}",
                        endpoint.vendor_id,
                        endpoint.product_id,
                        endpoint.interface_number,
                        endpoint.path
                    );
                }
            }
            Ok(())
        }
        HidCommand::Probe => {
            let endpoint = hid::probe()?;
            println!(
                "Opened Beckon USB status endpoint {:04X}:{:04X} interface {} at {}",
                endpoint.vendor_id, endpoint.product_id, endpoint.interface_number, endpoint.path
            );
            Ok(())
        }
        HidCommand::Send(args) => {
            let slots: [Status; hid::SLOT_COUNT] =
                args.states.try_into().map_err(|states: Vec<_>| {
                    anyhow::anyhow!(
                        "expected {} states for F1 through F10, received {}",
                        hid::SLOT_COUNT,
                        states.len()
                    )
                })?;
            hid::send(StatusSnapshot::for_manual_send(args.sequence, slots))?;
            println!(
                "Sent valid Beckon status snapshot sequence {}.",
                args.sequence
            );
            Ok(())
        }
        HidCommand::SendMalformed(args) => {
            if !args.confirm {
                bail!("refusing to send a malformed report without --confirm");
            }
            hid::send_malformed()?;
            println!("Sent deliberate malformed Beckon status report.");
            Ok(())
        }
    }
}

/// Interactive Creator Micro check. Beckon stays the only writer: this paints
/// a deterministic render plan and then highlights whichever AG key was
/// pressed, so the transport, slot mapping and HID notifications are all
/// exercised without needing a live Herdr or Rex source.
fn creator_micro_command(command: CreatorMicroCommand) -> Result<()> {
    use beckon::creator_micro::Pad;
    use beckon::display::DisplaySink;

    if UnixStream::connect(socket_path()).is_ok() {
        bail!(
            "stop beckond before running direct device diagnostics; it owns the HID reader/writer"
        );
    }

    // Filesystem commands do not need the mutable config and must work even
    // when only the device is attached.
    match command {
        CreatorMicroCommand::Get(args) => {
            let mut pad = Pad::open()?;
            let bytes = beckon::creator_micro_fs::get(&mut pad, &args.remote)?;
            std::fs::write(&args.local, &bytes)
                .with_context(|| format!("write {}", args.local.display()))?;
            println!(
                "read {} bytes from {} -> {}",
                bytes.len(),
                args.remote,
                args.local.display()
            );
            return Ok(());
        }
        CreatorMicroCommand::Put(args) => {
            let bytes = std::fs::read(&args.local)
                .with_context(|| format!("read {}", args.local.display()))?;
            let mut pad = Pad::open()?;
            let changed = beckon::creator_micro_fs::ensure(&mut pad, &args.remote, &bytes)?;
            println!(
                "{} {} ({} bytes)",
                if changed { "wrote" } else { "already in sync:" },
                args.remote,
                bytes.len()
            );
            return Ok(());
        }
        CreatorMicroCommand::Verify(args) => {
            let bytes = std::fs::read(&args.local)
                .with_context(|| format!("read {}", args.local.display()))?;
            let mut pad = Pad::open()?;
            let on_device = beckon::creator_micro_fs::get(&mut pad, &args.remote)?;
            if on_device == bytes {
                println!("in sync: {} ({} bytes)", args.remote, bytes.len());
                return Ok(());
            }
            bail!(
                "drift: {} is {} bytes on device but {} bytes locally",
                args.remote,
                on_device.len(),
                bytes.len()
            );
        }
        _ => {}
    }

    let config = config::load()?;
    if matches!(command, CreatorMicroCommand::Check) {
        let device = config
            .devices
            .iter()
            .find(|device| device.definition.adapter == "creator-micro")
            .context("no Creator Micro configured")?;
        let mut pad = Pad::open()?;
        let keymap = beckon::creator_micro_fs::get(&mut pad, "keymap.json")?;
        beckon::creator_micro::validate_keymap(device, &serde_json::from_slice(&keymap)?)?;
        println!("configured Creator Micro addresses exist in the current keymap");
        return Ok(());
    }
    if matches!(command, CreatorMicroCommand::Listen) {
        let mut pad = Pad::open()?;
        loop {
            if let Some(frame) = pad.poll_frame_timeout(200)? {
                println!("{frame}");
            }
        }
    }
    if matches!(command, CreatorMicroCommand::Off) {
        let mut pad = Pad::open()?;
        pad.send_only(
            "v.oai.thstatus",
            json!(
                (6..=18)
                    .map(|id| json!({"id":id,"c":0,"b":0.0,"e":0,"s":0.5}))
                    .collect::<Vec<_>>()
            ),
        )?;
        return Ok(());
    }
    let device = config
        .devices
        .iter()
        .find(|device| device.definition.adapter == "creator-micro")
        .context("no Creator Micro device configured")?;
    let mut display = beckon::creator_micro::CreatorMicroDisplay::new(device.clone())?;
    let plan = beckon::render::demo_plan(&config.display)?;
    println!("Demo uses the configured keys and active layer; Ctrl-C to stop.");
    loop {
        for event in display.poll_input()? {
            println!("{event:?}");
        }
        display.publish(&plan)?;
        std::thread::sleep(Duration::from_millis(50));
    }
}

fn preview(args: PreviewArgs) -> Result<()> {
    let config = config::load()?;
    let plan = if args.all_states {
        beckon::render::all_state_examples(&config.display)?
    } else {
        let store = JsonBindingStore::from_environment();
        let sources = cli_sources(&config)?;
        let bindings = BindingService::new(&store, &sources).with_keys(&config.bindings);
        beckon::render::render(&config.display, &bindings.status()?)?
    };
    if args.json {
        println!("{}", serde_json::to_string_pretty(&plan)?);
    } else {
        println!("Preview only: no keyboard HID frames are written.");
        for key in plan.keys {
            let state = key.state.map_or("unbound".to_string(), |state| {
                format!("{state:?}").to_lowercase()
            });
            println!(
                "{}\t{state}\t{}\t{:.1}\t{:?}",
                key.key, key.color, key.brightness, key.motion
            );
        }
    }
    Ok(())
}

/// List the terminal surfaces the configured backend can see, marking adopted
/// ones. Read-only: adoption is always an explicit `beckon adopt`.
fn terminals_command(args: TerminalsArgs) -> Result<()> {
    let config = config::load()?;
    let link = terminal_link(&config)?;
    let surfaces = link.backend().list_surfaces()?;
    let adopted = link
        .store()
        .load()?
        .surfaces
        .into_iter()
        .map(|record| (record.handle, record.session))
        .collect::<BTreeMap<_, _>>();
    if args.json {
        let entries = surfaces
            .iter()
            .map(|surface| {
                json!({
                    "handle": surface.handle.as_str(),
                    "title": surface.title,
                    "window": surface.window,
                    "tab": surface.tab,
                    "adopted_session": adopted.get(&surface.handle),
                })
            })
            .collect::<Vec<_>>();
        println!(
            "{}",
            serde_json::to_string_pretty(&json!({
                "backend": link.backend().id(),
                "surfaces": entries,
            }))?
        );
        return Ok(());
    }
    if surfaces.is_empty() {
        println!("backend {} lists no terminal surfaces", link.backend().id());
        return Ok(());
    }
    for surface in surfaces {
        let adopted = adopted
            .get(&surface.handle)
            .map(|session| format!(" (session {session})"))
            .unwrap_or_default();
        println!(
            "{}\t{}{}\t{}/{}",
            surface.handle, surface.title, adopted, surface.window, surface.tab
        );
    }
    Ok(())
}

/// Record an explicit session-to-surface association. The handle must be
/// currently listed, so typos and stale handles cannot be adopted silently.
fn adopt_command(args: AdoptArgs) -> Result<()> {
    let config = config::load()?;
    let link = terminal_link(&config)?;
    let handle = SurfaceHandle::new(&args.terminal);
    let surfaces = link.backend().list_surfaces()?;
    if !surfaces.iter().any(|surface| surface.handle == handle) {
        let known = surfaces
            .iter()
            .map(|surface| surface.handle.as_str())
            .collect::<Vec<_>>();
        let known = if known.is_empty() {
            "none currently listed".to_string()
        } else {
            known.join(", ")
        };
        bail!(
            "backend {} does not list surface {}; `beckon terminals` shows: {known}",
            link.backend().id(),
            handle
        );
    }
    link.store().record(SurfaceRecord {
        backend: link.backend().id().to_string(),
        session: args.session.clone(),
        handle: handle.clone(),
    })?;
    println!("adopted {handle} for session {}", args.session);
    Ok(())
}

/// Remove an adopted record. Deliberately independent of the configured
/// backend: cleanup must work even after the terminal setup changed.
fn forget_command(args: ForgetArgs) -> Result<()> {
    let store = terminal::SurfaceStore::from_environment();
    if store.forget(&args.session)? {
        println!("forgot the adopted surface for session {}", args.session);
    } else {
        println!("no adopted surface for session {}", args.session);
    }
    Ok(())
}

fn terminal_link(config: &config::Config) -> Result<TerminalLink> {
    match terminal::from_config(&config.terminal)? {
        Some(link) => Ok(link),
        None => bail!(
            "no terminal backend is configured; set [terminal] backend in {}",
            config::path().display()
        ),
    }
}

fn listen_keys() -> Result<()> {
    let config = config::load()?;
    let event_loop = background_event_loop();
    let manager = GlobalHotKeyManager::new().context("initialize macOS global hotkeys")?;
    let input = ConfiguredInput::register(&config.devices, &manager)?;
    eprintln!("Listening for configured shortcuts. Press Control-C to stop.");
    eprintln!("Logging presses to {}", key_event_log_path().display());
    let receiver = GlobalHotKeyEvent::receiver();
    event_loop.run(move |_event, _, control_flow| {
        *control_flow = ControlFlow::Wait;
        while let Ok(event) = receiver.try_recv() {
            debug!(hotkey_id = event.id, state = ?event.state, "received global hotkey event");
            let Some((address, pressed)) = input.event(&event) else {
                debug!(hotkey_id = event.id, "ignored unowned global hotkey event");
                continue;
            };
            let line = key_event_line(
                &address.device,
                &address.address,
                if pressed { "press" } else { "release" },
            );
            print!("{line}");
            let _ = std::io::stdout().flush();
            if let Err(error) = append_key_event(&line) {
                eprintln!("record key event: {error:#}");
            }
        }
        let _keep_manager_registered = &manager;
    })
}

fn key_event_log_path() -> PathBuf {
    JsonBindingStore::from_environment()
        .directory()
        .join("key-events.log")
}

fn key_event_line(key: &str, description: &str, source: &str) -> String {
    let timestamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("system clock is before Unix epoch")
        .as_millis();
    format!("{timestamp}\t{key}\t{}\t{source}\n", description)
}

fn append_key_event(line: &str) -> Result<()> {
    let path = key_event_log_path();
    let directory = path.parent().expect("key event log has a parent");
    fs::create_dir_all(directory).with_context(|| format!("create {}", directory.display()))?;
    let mut log = OpenOptions::new()
        .create(true)
        .append(true)
        .open(&path)
        .with_context(|| format!("open {}", path.display()))?;
    log.write_all(line.as_bytes())
        .and_then(|_| log.flush())
        .with_context(|| format!("write {}", path.display()))
}

fn socket_path() -> PathBuf {
    env::var_os("XDG_RUNTIME_DIR")
        .map(PathBuf::from)
        .map(|directory| directory.join("beckon.sock"))
        // A launchd service and an interactive shell can have distinct TMPDIRs.
        // State is the stable local fallback for this single-user daemon.
        .unwrap_or_else(|| {
            JsonBindingStore::from_environment()
                .directory()
                .join("beckon.sock")
        })
}

fn daemon() -> Result<()> {
    beckon::input_diagnostics::startup();
    let config = config::load()?;
    let path = socket_path();
    if let Some(directory) = path.parent()
        && directory == JsonBindingStore::from_environment().directory()
    {
        JsonBindingStore::from_environment().ensure_directory()?;
    }
    if path.exists() {
        match UnixStream::connect(&path) {
            Ok(_) => bail!("beckond is already listening on {}", path.display()),
            Err(error) if error.kind() == ErrorKind::ConnectionRefused => {
                fs::remove_file(&path)
                    .with_context(|| format!("remove stale socket {}", path.display()))?;
            }
            Err(error) => {
                return Err(error).with_context(|| format!("connect to {}", path.display()));
            }
        }
    }
    let listener = UnixListener::bind(&path).with_context(|| format!("bind {}", path.display()))?;
    listener
        .set_nonblocking(true)
        .with_context(|| format!("make {} nonblocking", path.display()))?;
    eprintln!("beckond listening on {}", path.display());

    // AIDEV-NOTE: macOS requires global-hotkey and Tao's event loop on the main
    // thread. Socket polling keeps binding mutation serialized in this daemon.
    let displays = DisplaySet::from_config(&config)?;
    let switches: Switches<SystemEmitter> =
        Switches::new(&config.devices, SystemEmitter::default())?;
    let event_loop = background_event_loop();
    let manager = GlobalHotKeyManager::new().context("initialize macOS global hotkeys")?;
    let input = ConfiguredInput::register(&config.devices, &manager)?;
    info!(devices = %config.devices.iter().map(|d| d.id.as_str()).collect::<Vec<_>>().join(", "), "configured devices");
    let receiver = GlobalHotKeyEvent::receiver();
    let jobs = beckon::slow_job::SourceJobs::spawn(|| {
        let mut executor = beckon::source_jobs::SourceExecutor::default();
        move |work, deadline| {
            executor
                .execute(work, deadline)
                .map_err(|error| format!("{error:#}"))
        }
    })?;
    let mut backend = daemon_backend::State::new(
        config,
        switches,
        displays,
        jobs,
        JsonBindingStore::from_environment(),
    )?;
    // Listener/config/input ownership is established before explicit startup.
    backend.start()?;
    let stopping = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let flag = stopping.clone();
    ctrlc::set_handler(move || flag.store(true, std::sync::atomic::Ordering::SeqCst))?;
    event_loop.run(move |event, _, control_flow| {
        if stopping.load(std::sync::atomic::Ordering::SeqCst) {
            backend.stop();
            let _ = fs::remove_file(&path);
            *control_flow = ControlFlow::Exit;
            return;
        }
        if !matches!(event, tao::event::Event::MainEventsCleared) {
            return;
        }
        let now = Instant::now();
        let mut host: BTreeMap<_, Vec<_>> = backend
            .config
            .devices
            .iter()
            .filter(|device| matches!(device.definition.adapter.as_str(), "hotkeys" | "glove80"))
            .map(|device| (device.id.clone(), Vec::new()))
            .collect();
        let mut raw = 0;
        for _ in 0..128 {
            let Ok(event) = receiver.try_recv() else {
                break;
            };
            raw += 1;
            if let Some((address, pressed)) = input.event(&event)
                && let Some(events) = host.get_mut(&address.device)
            {
                events.push(DeviceEvent::Key { address, pressed });
            }
        }
        let host = host
            .into_iter()
            .map(|(device, events)| beckon::display::DeviceInputBatch {
                device,
                completed_at: now,
                failure: None,
                batch: beckon::display::InputBatch {
                    events,
                    raw_frames: raw,
                    drained: raw < 128,
                    continuity: beckon::display::InputContinuity::Continuous,
                    ..Default::default()
                },
            })
            .collect();
        *control_flow = ControlFlow::WaitUntil(backend.step(&listener, host));
        let _keep_manager_registered = &manager;
    })
}

/// Publishes Beckon-owned sidebar tokens only when a pane appears or its
/// binding changes. Agent references are immutable, so including them in the
/// one update keeps the sidebar independent of missing-token fallbacks.
#[derive(Default)]
struct PresentationPublisher {
    published_bindings: BTreeMap<String, String>,
}

impl PresentationPublisher {
    fn publish<D: AgentSource>(
        &mut self,
        panes: &D,
        presentation: Vec<AgentPresentation>,
    ) -> Result<bool> {
        let mut changed = false;
        let live = presentation
            .iter()
            .map(|pane| pane_reference(pane).to_string())
            .collect::<std::collections::BTreeSet<_>>();
        self.published_bindings
            .retain(|reference, _| live.contains(reference.as_str()));
        for pane in presentation {
            let reference = pane_reference(&pane);
            let key = reference.to_string();
            if self.published_bindings.get(&key) == Some(&pane.binding) {
                continue;
            }
            match panes.write_presentation_tokens(&reference, &pane.binding)? {
                PresentationTokenWrite::Written => {
                    self.published_bindings.insert(key, pane.binding);
                    changed = true;
                }
                PresentationTokenWrite::PaneGone => {
                    // A cache snapshot may briefly outlive a pane. Remember the
                    // definitive server response to avoid retrying on every
                    // event-loop tick; `retain` removes it after reconciliation.
                    self.published_bindings.insert(key, pane.binding);
                }
            }
        }
        Ok(changed)
    }
}

fn pane_reference(pane: &AgentPresentation) -> AgentRef {
    AgentRef::for_source(
        pane.source.clone(),
        pane.session.clone(),
        pane.pane_id.clone(),
    )
}

#[cfg(test)]
fn handle_connection<D: AgentSource>(
    mut stream: UnixStream,
    panes: &D,
    config: &mut config::Config,
    switches: &mut Switches<SystemEmitter>,
    displays: &mut DisplaySet,
) -> Result<()> {
    configure_client_stream(&stream)?;
    let mut line = String::new();
    BufReader::new(stream.try_clone()?).read_line(&mut line)?;
    let response = match serde_json::from_str::<Request>(&line) {
        Ok(request) => match match request {
            Request::ResetControls { device } => {
                if config.devices.iter().any(|d| d.id == device) {
                    switches
                        .reset_device(&device)
                        .map(|()| json!({"reset":device}))
                } else {
                    Err(anyhow::anyhow!("unknown device {device:?}"))
                }
            }
            request => {
                let presentation_changed = matches!(
                    request,
                    Request::SetPresentation { .. } | Request::SetTheme { .. }
                );
                dispatch_config(request, panes, config).and_then(|data| {
                    if presentation_changed {
                        switches.refresh_presentation(&config.devices);
                        displays.refresh_presentation(&config.devices).context(
                            "settings saved, but display refresh failed; refresh the model before retrying",
                        )?;
                    }
                    Ok(data)
                })
            }
        } {
            Ok(data) => Response::Ok { data },
            Err(error) => Response::Error {
                message: format!("{error:#}"),
            },
        },
        Err(error) => Response::Error {
            message: format!("invalid request: {error}"),
        },
    };
    writeln!(stream, "{}", serde_json::to_string(&response)?)?;
    Ok(())
}

#[cfg(test)]
fn configure_client_stream(stream: &UnixStream) -> Result<()> {
    // AIDEV-NOTE: The nonblocking listener yields nonblocking accepted streams
    // on macOS. Large status responses otherwise stop at the socket buffer
    // boundary with EAGAIN. Bound blocking I/O keeps responses atomic without
    // allowing a stalled local client to freeze the main-thread event loop.
    stream
        .set_nonblocking(false)
        .context("make accepted Beckon client socket blocking")?;
    let timeout = Some(Duration::from_secs(1));
    stream
        .set_read_timeout(timeout)
        .context("set Beckon client socket read timeout")?;
    stream
        .set_write_timeout(timeout)
        .context("set Beckon client socket write timeout")?;
    Ok(())
}

fn client(request: Request) -> Result<()> {
    let path = socket_path();
    let mut stream = UnixStream::connect(&path).with_context(|| {
        format!(
            "connect to {} (start `beckon daemon` first)",
            path.display()
        )
    })?;
    writeln!(stream, "{}", serde_json::to_string(&request)?)?;
    let mut line = String::new();
    BufReader::new(stream).read_line(&mut line)?;
    match serde_json::from_str::<Response>(&line)? {
        Response::Ok { data } => {
            println!("{}", serde_json::to_string_pretty(&data)?);
            Ok(())
        }
        Response::Error { message } => bail!(message),
    }
}

#[cfg(test)]
fn dispatch_config<D: AgentSource>(
    request: Request,
    panes: &D,
    config: &mut config::Config,
) -> Result<Value> {
    let store = JsonBindingStore::from_environment();
    dispatch_config_with_store(request, panes, config, &store)
}
fn dispatch_config_with_store<D: AgentSource>(
    request: Request,
    panes: &D,
    config: &mut config::Config,
    store: &dyn BindingStore,
) -> Result<Value> {
    let bindings = BindingService::new(store, panes).with_keys(&config.bindings);
    match request {
        Request::RuntimeSnapshot { .. } => {
            bail!("runtime snapshot must use the cached daemon projection")
        }
        Request::ConfigModel {} => Ok(serde_json::to_value(config.model()?)?),
        Request::SetPresentation {
            expected_revision,
            change,
        } => Ok(serde_json::to_value(
            config.set_presentation(&expected_revision, change)?,
        )?),
        Request::ReleaseBinding { key, reference } => {
            panes.refresh();
            let reference =
                AgentRef::for_source(reference.source, reference.session, reference.pane_id);
            let released = bindings.release_binding(&key, &reference)?;
            Ok(json!({"key":key,"changed":released.is_some()}))
        }
        Request::SetTheme { name } => {
            config.set_theme(&name)?;
            Ok(json!({"theme":name}))
        }
        Request::ResetControls { .. } => bail!("reset must be handled by the device owner"),
        Request::Bind {
            pane_id,
            session,
            key,
            source,
        } => {
            // A brand-new session or block may be missing from a source's TTL
            // snapshot. Clear caches before validating the resolved pane.
            panes.refresh();
            let pane = resolve_pane(panes, session, &pane_id, source.as_deref())?;
            Ok(serde_json::to_value(bindings.bind(&pane, key.as_deref())?)?)
        }
        Request::ReleasePane {
            pane_id,
            session,
            source,
        } => {
            panes.refresh();
            let pane = resolve_pane(panes, session, &pane_id, source.as_deref())?;
            Ok(json!({
                "session": pane.session,
                "pane_id": pane.pane_id,
                "changed": bindings.release(&pane)?,
            }))
        }
        Request::ReleaseKey { key } => {
            let released = bindings.release_key(&key)?;
            Ok(json!({
                "key": key,
                "session": released.as_ref().map(|binding| binding.session.clone()),
                "pane_id": released.as_ref().map(|binding| binding.pane_id.clone()),
                "changed": released.is_some(),
            }))
        }
        Request::ReleaseAll {} => {
            let released = bindings.release_all()?;
            Ok(json!({"released": released.len(), "bindings": released}))
        }
        Request::Refresh {} => {
            // Clearing the caches makes the daemon's render tick (which runs
            // again in this same event-loop iteration) re-list every source and
            // republish the display from current state instead of a stale
            // snapshot.
            panes.refresh();
            Ok(json!({ "refreshed": true }))
        }
        Request::FocusKey { .. } => bail!("navigation must use the command-only daemon job"),
        Request::Status {} => bail!("status must use the read-only cached daemon projection"),
    }
}

/// Resolve a pane across live sources, optionally narrowed by session/scope.
/// Older clients can still send a source-qualified reference.
fn resolve_pane<D: AgentSource>(
    panes: &D,
    session: Option<String>,
    pane_id: &str,
    source: Option<&str>,
) -> Result<AgentRef> {
    if let (Some(source), Some(session)) = (source, session.as_deref()) {
        return Ok(AgentRef::for_source(source, session, pane_id));
    }
    // A partial source listing cannot establish that an unqualified target is unique.
    let matches = panes
        .panes()?
        .into_iter()
        .filter(|pane| {
            pane.pane_id == pane_id
                && source.is_none_or(|source| pane.source == source)
                && session
                    .as_ref()
                    .is_none_or(|session| pane.session == *session)
        })
        .collect::<Vec<_>>();
    match (matches.as_slice(), session.as_deref()) {
        ([], Some(session)) => bail!("pane {pane_id} no longer exists in session {session}"),
        ([], None) => bail!("pane {pane_id} no longer exists in any managed session"),
        ([pane], _) => Ok(pane.reference()),
        (many, session) => {
            let mut sources_by_session = BTreeMap::<_, BTreeSet<_>>::new();
            for pane in many {
                sources_by_session
                    .entry(pane.session.as_str())
                    .or_default()
                    .insert(pane.source.as_str());
            }
            let collisions = sources_by_session
                .into_iter()
                .filter(|(_, sources)| sources.len() > 1)
                .map(|(session, sources)| {
                    let names = sources.into_iter().collect::<Vec<_>>().join(", ");
                    format!("session {session} (sources: {names})")
                })
                .collect::<Vec<_>>();
            if !collisions.is_empty() {
                let collisions = collisions.join("; ");
                bail!(
                    "pane {pane_id} is ambiguous across sources in {collisions}; --session cannot distinguish those matches"
                );
            }
            if let Some(session) = session {
                bail!("pane {pane_id} matches multiple agents in session {session}");
            }
            let sessions = many
                .iter()
                .map(|pane| pane.session.as_str())
                .collect::<Vec<_>>()
                .join(", ");
            bail!("pane {pane_id} exists in multiple sessions ({sessions}); retry with --session")
        }
    }
}

/// One-shot equivalent for read-only CLI commands such as `beckon preview`.
fn cli_sources(config: &config::Config) -> Result<beckon::source_set::SourceSet> {
    let mut sources: Vec<Box<dyn AgentSource>> = Vec::new();
    if config.herdr.enabled {
        sources.push(Box::new(cli_directories(config)?));
    }
    for source in &config.sources {
        sources.push(Box::new(beckon::command_source::CommandSource::new(
            source.clone(),
        )));
    }
    Ok(beckon::source_set::SourceSet::new(sources))
}

/// Build the one-shot CLI session router used by read-only commands.
fn cli_directories(config: &config::Config) -> Result<SessionRouter<HerdrCli>> {
    let sessions = discover_sessions(
        config.herdr.socket.as_deref(),
        config.herdr.allowed_sessions(),
    );
    if sessions.is_empty() {
        bail!("no reachable Herdr sessions; start Herdr or check the [herdr] configuration");
    }
    let directories = sessions
        .into_iter()
        .map(|session| {
            let name = session.name.clone();
            (name, HerdrCli::for_session(&config.herdr.cli, &session))
        })
        .collect();
    Ok(SessionRouter::new(directories))
}

/// Resolve a physical AG id to the logical key declared for that slot. Returns
/// `None` for ids the configuration does not claim (ChatGPT's 0-5, the seven
/// other physical keys, the mic key), so those presses never focus anything.
#[cfg(test)]
fn pad_key_for_slot(map: &[(u8, String)], slot: u8) -> Option<&str> {
    map.iter()
        .find(|(id, _)| *id == slot)
        .map(|(_, key)| key.as_str())
}

#[cfg(test)]
mod tests {
    use std::{
        cell::{Cell, RefCell},
        ffi::OsString,
        sync::{Mutex, MutexGuard},
        thread,
    };

    use super::*;
    use clap::CommandFactory;

    fn dispatch<D: AgentSource>(request: Request, panes: &D) -> Result<Value> {
        let mut config: config::Config = toml::from_str(include_str!("../templates/config.toml"))?;
        config.bindings = (1..=10).map(|n| format!("f{n}")).collect();
        dispatch_config(request, panes, &mut config)
    }

    fn help_for(args: &[&str]) -> String {
        let mut command = Cli::command();
        let command = args.iter().fold(&mut command, |command, name| {
            command.find_subcommand_mut(name).unwrap()
        });
        let mut output = Vec::new();
        command.write_long_help(&mut output).unwrap();
        String::from_utf8(output).unwrap()
    }

    #[test]
    fn root_help_explains_agent_workflow_and_safety_boundary() {
        let help = help_for(&[]);
        assert!(help.contains("AGENT WORKFLOW:"));
        assert!(help.contains("repeat-press confirmation action"));
        assert!(help.contains("Sources are pluggable"));
        assert!(help.contains("beckond"));
    }

    #[test]
    fn binding_and_release_help_explain_explicit_registration() {
        let bind_help = help_for(&["bind"]);
        assert!(bind_help.contains("Beckon never auto-registers agents"));
        assert!(bind_help.contains("nonblank `--pane <id>`"));
        assert!(bind_help.contains("Inherited identity environment variables"));
        assert!(bind_help.contains("--key key1"));
        assert!(bind_help.contains("release it first"));

        let release_help = help_for(&["release"]);
        assert!(release_help.contains("does not close a pane or control an agent"));
        assert!(release_help.contains("--session"));
        assert!(release_help.contains("nonblank `--pane <id>`"));
        assert!(release_help.contains("--all"));
    }

    #[test]
    fn pad_key_for_slot_resolves_only_declared_ag_ids() {
        let map = vec![
            (6, "f1".to_string()),
            (7, "f2".to_string()),
            (8, "f3".to_string()),
            (9, "f4".to_string()),
            (10, "f5".to_string()),
            (11, "f6".to_string()),
        ];
        assert_eq!(pad_key_for_slot(&map, 6), Some("f1"));
        assert_eq!(pad_key_for_slot(&map, 9), Some("f4"));
        assert_eq!(pad_key_for_slot(&map, 11), Some("f6"));
        // ChatGPT's 0-5, the seven other keys and the mic key are unclaimed.
        for slot in [0, 5, 12, 13, 18, 255] {
            assert_eq!(pad_key_for_slot(&map, slot), None, "slot {slot}");
        }
        assert_eq!(pad_key_for_slot(&[], 6), None);
    }

    #[test]
    fn hid_help_explains_its_narrow_hardware_boundary() {
        let help = help_for(&["hid"]);
        assert!(help.contains("read-only"));
        assert!(help.contains("ordinary keyboard"));
        assert!(help.contains("control Herdr agents"));
    }

    #[derive(Default)]
    struct RecordingDirectory {
        writes: RefCell<Vec<(String, String)>>,
        pane_gone: bool,
        panes: Vec<beckon::core::Agent>,
        refreshes: Cell<usize>,
        unavailable_source: Option<&'static str>,
    }

    impl AgentSource for RecordingDirectory {
        fn id(&self) -> &str {
            self.unavailable_source
                .unwrap_or(beckon::core::DEFAULT_SOURCE)
        }

        fn refresh(&self) {
            self.refreshes.set(self.refreshes.get() + 1);
        }

        fn panes(&self) -> Result<Vec<beckon::core::Agent>> {
            if let Some(source) = self.unavailable_source {
                bail!("source {source} unavailable");
            }
            Ok(self.panes.clone())
        }

        fn observed_sessions(&self) -> Result<std::collections::BTreeSet<String>> {
            Ok(self.panes.iter().map(|pane| pane.session.clone()).collect())
        }

        fn write_fkey(&self, _pane: &AgentRef, _key: Option<&str>) -> Result<()> {
            Ok(())
        }

        fn write_presentation_tokens(
            &self,
            pane: &AgentRef,
            binding: &str,
        ) -> Result<PresentationTokenWrite> {
            self.writes
                .borrow_mut()
                .push((pane.to_string(), binding.into()));
            Ok(if self.pane_gone {
                PresentationTokenWrite::PaneGone
            } else {
                PresentationTokenWrite::Written
            })
        }

        fn focus_pane(&self, _pane: &AgentRef) -> Result<()> {
            Ok(())
        }

        fn send_keys(&self, _pane: &AgentRef, _keys: &[&str]) -> Result<()> {
            Ok(())
        }
    }

    fn pane(session: &str, id: &str, focused: bool) -> beckon::core::Agent {
        beckon::core::Agent {
            source: beckon::core::DEFAULT_SOURCE.into(),
            pane_id: id.into(),
            session: session.into(),
            revision: 0,
            agent_status: "idle".into(),
            agent: None,
            label: None,
            cwd: None,
            terminal_title: None,
            terminal_title_stripped: None,
            focused,
            tokens: std::collections::BTreeMap::new(),
        }
    }

    #[test]
    fn resolves_an_unambiguous_pane_across_sessions() {
        let directory = RecordingDirectory {
            panes: vec![pane("agent-workspace", "w6:p1", false)],
            ..Default::default()
        };
        assert_eq!(
            resolve_pane(&directory, None, "w6:p1", None).unwrap(),
            AgentRef::new("agent-workspace", "w6:p1")
        );
    }

    #[test]
    fn rejects_missing_or_ambiguous_panes_with_actionable_messages() {
        let directory = RecordingDirectory {
            panes: vec![
                pane("default", "w1:p1", false),
                pane("agent-workspace", "w1:p1", false),
            ],
            ..Default::default()
        };

        let ambiguous = resolve_pane(&directory, None, "w1:p1", None)
            .unwrap_err()
            .to_string();
        assert!(ambiguous.contains("multiple sessions"), "{ambiguous}");
        assert!(ambiguous.contains("--session"), "{ambiguous}");

        let missing = resolve_pane(&directory, None, "gone", None)
            .unwrap_err()
            .to_string();
        assert!(
            missing.contains("no longer exists in any managed session"),
            "{missing}"
        );

        // An explicit session narrows the search.
        assert_eq!(
            resolve_pane(&directory, Some("agent-workspace".into()), "w1:p1", None).unwrap(),
            AgentRef::new("agent-workspace", "w1:p1")
        );
    }

    #[test]
    fn presentation_tokens_publish_once_and_on_binding_change() {
        let directory = RecordingDirectory::default();
        let mut publisher = PresentationPublisher::default();
        let pane = |binding: &str| AgentPresentation {
            source: beckon::core::DEFAULT_SOURCE.into(),
            session: "default".into(),
            pane_id: "w:p1".into(),
            title: "task".into(),
            binding: binding.into(),
            agent_status: "idle".into(),
            focused: false,
        };

        assert!(
            publisher
                .publish(&directory, vec![pane("unbound")])
                .unwrap()
        );
        assert!(
            !publisher
                .publish(&directory, vec![pane("unbound")])
                .unwrap()
        );
        assert!(publisher.publish(&directory, vec![pane("F4")]).unwrap());
        assert_eq!(
            *directory.writes.borrow(),
            vec![
                ("herdr:default:w:p1".into(), "unbound".into()),
                ("herdr:default:w:p1".into(), "F4".into()),
            ]
        );
    }

    #[test]
    fn presentation_token_pane_gone_is_an_expected_close_race() {
        let directory = RecordingDirectory {
            pane_gone: true,
            ..Default::default()
        };
        let mut publisher = PresentationPublisher::default();
        let pane = AgentPresentation {
            source: beckon::core::DEFAULT_SOURCE.into(),
            session: "default".into(),
            pane_id: "w:p1".into(),
            title: "closing task".into(),
            binding: "F2".into(),
            agent_status: "working".into(),
            focused: false,
        };

        assert!(!publisher.publish(&directory, vec![pane.clone()]).unwrap());
        assert!(!publisher.publish(&directory, vec![pane]).unwrap());
        assert_eq!(
            *directory.writes.borrow(),
            vec![("herdr:default:w:p1".into(), "F2".into())]
        );
    }

    #[test]
    fn parses_comma_separated_hid_states() {
        let cli = Cli::try_parse_from([
            "beckon",
            "hid",
            "send",
            "--sequence",
            "2",
            "--states",
            "working,unknown,unbound,unbound,unbound,unbound,unbound,unbound,unbound,unbound",
        ])
        .unwrap();
        let CommandLine::Hid {
            command: HidCommand::Send(args),
        } = cli.command
        else {
            panic!("expected HID send command");
        };
        assert_eq!(args.sequence, 2);
        assert_eq!(args.states.len(), hid::SLOT_COUNT);
    }

    #[test]
    fn parses_release_by_key_without_a_pane() {
        let cli = Cli::try_parse_from(["beckon", "release", "--key", "f2"]).unwrap();
        let CommandLine::Release(args) = cli.command else {
            panic!("expected release command");
        };
        assert_eq!(args.key.as_deref(), Some("f2"));
        assert!(args.pane.pane.is_none());
    }

    #[test]
    fn parses_explicit_release_all_without_a_pane() {
        let cli = Cli::try_parse_from(["beckon", "release", "--all"]).unwrap();
        let CommandLine::Release(args) = cli.command else {
            panic!("expected release command");
        };
        assert!(args.all);
        assert!(args.key.is_none());
        assert!(args.pane.pane.is_none());
    }

    #[test]
    fn rejects_release_all_with_a_target() {
        assert!(Cli::try_parse_from(["beckon", "release", "--all", "--key", "f2"]).is_err());
        assert!(Cli::try_parse_from(["beckon", "release", "--all", "--pane", "w8:p1"]).is_err());
    }

    #[test]
    fn configured_key_inspection_is_a_cli_command() {
        assert!(matches!(
            Cli::try_parse_from(["beckon", "keys"]).unwrap().command,
            CommandLine::Keys
        ));
    }

    #[test]
    fn configuration_socket_round_trip_validates_and_fences_colour_updates() {
        struct Temporary(PathBuf);
        impl Drop for Temporary {
            fn drop(&mut self) {
                let _ = fs::remove_dir_all(&self.0);
            }
        }
        let directory = Temporary(env::temp_dir().join(format!(
                "beckon-ui-rpc-{}-{}",
                std::process::id(),
                SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .unwrap()
                    .as_nanos()
            )));
        fs::create_dir(&directory.0).unwrap();
        let path = directory.0.join("config.toml");
        fs::write(&path, include_str!("../templates/config.toml")).unwrap();
        let mut config = config::load_at(&path).unwrap();
        let exchange = |request: Value, config: &mut config::Config| -> Value {
            let (server, mut client) = UnixStream::pair().unwrap();
            writeln!(client, "{request}").unwrap();
            let mut switches = Switches::new(&[], SystemEmitter::default()).unwrap();
            handle_connection(
                server,
                &RecordingDirectory::default(),
                config,
                &mut switches,
                &mut DisplaySet::default(),
            )
            .unwrap();
            let mut reply = String::new();
            BufReader::new(client).read_line(&mut reply).unwrap();
            serde_json::from_str(&reply).unwrap()
        };
        let model = exchange(json!({"op":"config_model"}), &mut config);
        let revision = model["data"]["revision"].clone();
        assert_eq!(model["data"]["capabilities"]["binding_release_guard"], true);
        let request = json!({"op":"set_presentation","expected_revision":revision,"change":{"kind":"theme_state","theme":"status","state":"working","treatment":{"color":"#123456","brightness":0.6,"motion":"breathe"}}});
        let success = exchange(request.clone(), &mut config);
        assert_eq!(success["type"], "ok");
        assert_eq!(
            success["data"]["display"]["themes"]["status"]["working"]["color"],
            "#123456"
        );
        assert_eq!(exchange(request, &mut config)["type"], "error");
        let invalid = exchange(json!({"op":"config_model","typo":true}), &mut config);
        assert_eq!(invalid["type"], "error");
        assert!(
            serde_json::from_value::<Request>(
                json!({"op":"release_binding","key":"key1","reference":{"pane_id":"p1"}})
            )
            .is_err()
        );
    }

    #[test]
    fn writes_status_responses_larger_than_the_nonblocking_socket_buffer() {
        let (mut server, client) = UnixStream::pair().unwrap();
        server.set_nonblocking(true).unwrap();
        let response = Response::Ok {
            data: json!({"panes": "x".repeat(32 * 1024)}),
        };

        let writer = thread::spawn(move || -> Result<()> {
            configure_client_stream(&server)?;
            writeln!(server, "{}", serde_json::to_string(&response)?)?;
            Ok(())
        });
        let mut line = String::new();
        BufReader::new(client).read_line(&mut line).unwrap();

        writer.join().unwrap().unwrap();
        assert!(line.len() > 8192);
        assert!(matches!(
            serde_json::from_str::<Response>(&line).unwrap(),
            Response::Ok { .. }
        ));
    }

    #[test]
    fn parses_the_refresh_subcommand() {
        assert!(matches!(
            Cli::try_parse_from(["beckon", "refresh"]).unwrap().command,
            CommandLine::Refresh
        ));
    }

    #[test]
    fn refresh_request_clears_source_caches() {
        let directory = RecordingDirectory {
            panes: vec![pane("default", "p1", false)],
            ..Default::default()
        };
        let data = dispatch(Request::Refresh {}, &directory).unwrap();
        assert_eq!(directory.refreshes.get(), 1);
        assert_eq!(data, json!({ "refreshed": true }));
    }

    static DISPATCH_STATE_LOCK: Mutex<()> = Mutex::new(());

    /// `dispatch` resolves its binding store from `XDG_STATE_HOME`. Redirect it
    /// to a private temp dir and serialize these tests so a full-path bind
    /// never reads or overwrites the user's real bindings file.
    struct IsolatedState {
        _lock: MutexGuard<'static, ()>,
        path: std::path::PathBuf,
        previous: Option<OsString>,
    }

    impl IsolatedState {
        fn new() -> Self {
            let _lock = DISPATCH_STATE_LOCK
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            let path = std::env::temp_dir().join(format!(
                "beckon-bind-test-state-{}-{}",
                std::process::id(),
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap()
                    .as_nanos()
            ));
            let previous = std::env::var_os("XDG_STATE_HOME");
            // SAFETY: the lock serializes the only tests that touch this
            // variable; it is restored before the lock is released on drop.
            unsafe { std::env::set_var("XDG_STATE_HOME", &path) };
            Self {
                _lock,
                path,
                previous,
            }
        }
    }

    impl Drop for IsolatedState {
        fn drop(&mut self) {
            // SAFETY: see `new`; the lock is still held during the restore.
            unsafe {
                match &self.previous {
                    Some(value) => std::env::set_var("XDG_STATE_HOME", value),
                    None => std::env::remove_var("XDG_STATE_HOME"),
                }
            }
            let _ = std::fs::remove_dir_all(&self.path);
        }
    }

    fn rex_pane(session: &str, id: &str) -> beckon::core::Agent {
        let mut agent = pane(session, id, false);
        agent.source = "rex".into();
        agent
    }

    #[test]
    fn bind_and_release_resolve_non_default_source_with_or_without_session() {
        let _state = IsolatedState::new();
        for (session, panes) in [
            (None, vec![rex_pane("session:1", "block:x")]),
            (
                Some("session:1".to_owned()),
                vec![
                    pane("default", "block:x", false),
                    rex_pane("session:1", "block:x"),
                ],
            ),
        ] {
            let directory = RecordingDirectory {
                panes,
                ..Default::default()
            };
            let bound = dispatch(
                Request::Bind {
                    pane_id: "block:x".into(),
                    session: session.clone(),
                    key: None,
                    source: None,
                },
                &directory,
            )
            .unwrap();
            assert_eq!(bound["changed"], json!(true));
            assert_eq!(bound["key"], json!("f1"));
            let state = JsonBindingStore::from_environment()
                .load()
                .unwrap()
                .unwrap();
            assert_eq!(state.bindings[0].source, "rex");

            let released = dispatch(
                Request::ReleasePane {
                    pane_id: "block:x".into(),
                    session,
                    source: None,
                },
                &directory,
            )
            .unwrap();
            assert_eq!(released["changed"], json!(true));
            assert_eq!(released["session"], json!("session:1"));
        }
    }

    #[test]
    fn same_session_target_in_multiple_sources_names_sources_without_session_retry() {
        let mut directory = RecordingDirectory {
            panes: vec![pane("shared", "x", false), rex_pane("shared", "x")],
            ..Default::default()
        };
        for session in [None, Some("shared".into())] {
            let error = resolve_pane(&directory, session, "x", None)
                .unwrap_err()
                .to_string();
            assert!(error.contains("shared"), "{error}");
            assert!(error.contains("herdr, rex"), "{error}");
            assert!(!error.contains("retry with --session"), "{error}");
        }

        // Another session with a unique match does not make the shared pair unique.
        directory.panes.push(pane("unique", "x", false));
        let error = resolve_pane(&directory, None, "x", None)
            .unwrap_err()
            .to_string();
        assert!(error.contains("herdr, rex"), "{error}");
        assert!(!error.contains("retry with --session"), "{error}");
        assert_eq!(
            resolve_pane(&directory, Some("unique".into()), "x", None).unwrap(),
            AgentRef::new("unique", "x")
        );
    }

    #[test]
    fn resolver_fails_closed_when_another_source_cannot_list_panes() {
        let sources = beckon::source_set::SourceSet::new(vec![
            Box::new(RecordingDirectory {
                panes: vec![pane("shared", "x", false)],
                ..Default::default()
            }),
            Box::new(RecordingDirectory {
                unavailable_source: Some("rex"),
                ..Default::default()
            }),
        ]);
        for session in [None, Some("shared".into())] {
            let error = resolve_pane(&sources, session, "x", None).unwrap_err();
            assert_eq!(error.to_string(), "source rex unavailable");
        }
    }
}
