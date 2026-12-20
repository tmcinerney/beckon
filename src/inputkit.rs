//! Work Louder InputKit 0.4.0 localhost WebSocket adapter.
//!
//! Connects exclusively to localhost (`127.0.0.1`, `::1`, or `localhost`),
//! authenticates with pre-paired credentials (never auto-pairing in the daemon),
//! verifies exact hardware `serialNumber` via `getDevices` -> `getDeviceInfo`
//! before accepting key events or sending lighting, and paces per-key RGB
//! updates (`setKeyLighting`) asynchronously so lighting errors or rate limits
//! never block or cancel key input.

pub mod protocol;
pub mod ws;

use std::{
    collections::{BTreeMap, BTreeSet, VecDeque},
    env,
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

use anyhow::{Context, Result, anyhow, bail};
use serde::Deserialize;
use tracing::{debug, warn};

use crate::{
    device::{Address, DeviceConfig, Treatment},
    display::{
        Connectivity, DeviceEvent, DeviceObservation, DiagnosticCode, DisplaySink, InputBatch,
        InputContinuity, InputPollBudget, InputPollMode, MemberDescriptor, PublishOutcome,
        Recovery, TransportEpoch, TransportStart, TypedFailure,
    },
    render::RenderPlan,
};

use protocol::{
    Credentials, IncomingMessage, KeyLight, Notification, RPC_ERR_RATE_LIMIT, authenticate_params,
    default_credentials_path, get_device_info_params, load_credentials, parse_auth_result,
    parse_device_ids, parse_incoming, parse_notification, parse_serial_number,
    request_authorization_params, request_json, save_credentials, set_key_lighting_params,
};
use ws::{WsClient, WsRead, validate_localhost};

pub const DEFAULT_HOST: &str = "127.0.0.1";
pub const DEFAULT_PORT: u16 = 19147;
pub const DEFAULT_APPLICATION_NAME: &str = "Beckon";
const WS_PATH: &str = "/input";
const MAX_IDENTIFIER_CHARS: usize = 128;
const EVENT_QUEUE_CAP: usize = 512;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(2);
const RPC_TIMEOUT: Duration = Duration::from_secs(3);
const PAIR_TIMEOUT: Duration = Duration::from_secs(60);
const READ_POLL_INTERVAL: Duration = Duration::from_millis(20);
const LIGHTING_PACE: Duration = Duration::from_millis(250);
const LIGHTING_STALE_TIMEOUT: Duration = Duration::from_secs(5);
const LIGHTING_RATE_LIMIT_BACKOFF: Duration = Duration::from_secs(1);
const LIGHTING_ERROR_BACKOFF: Duration = Duration::from_millis(500);
const INITIAL_RECONNECT_BACKOFF: Duration = Duration::from_millis(250);
const MAX_RECONNECT_BACKOFF: Duration = Duration::from_secs(5);

fn default_host() -> String {
    DEFAULT_HOST.into()
}

fn default_port() -> u16 {
    DEFAULT_PORT
}

fn default_application_name() -> String {
    DEFAULT_APPLICATION_NAME.into()
}

#[derive(Clone, Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct InputKitOptions {
    pub serial: String,
    #[serde(default = "default_host")]
    pub host: String,
    #[serde(default = "default_port")]
    pub port: u16,
    #[serde(default)]
    pub credentials: Option<PathBuf>,
    #[serde(default = "default_application_name")]
    pub application_name: String,
}

impl InputKitOptions {
    pub fn credentials_path(&self) -> Result<PathBuf> {
        match &self.credentials {
            Some(path) => expand_home_path(path),
            None => Ok(default_credentials_path()),
        }
    }
}

fn expand_home_path(path: &Path) -> Result<PathBuf> {
    let text = path.to_string_lossy();
    if !(text.starts_with("~/")
        || text.contains("${HOME}")
        || text == "$HOME"
        || text.starts_with("$HOME/"))
    {
        return Ok(path.to_path_buf());
    }
    let home = env::var("HOME").context("HOME is required by configured credentials path")?;
    let expanded = text
        .strip_prefix("~/")
        .map(|suffix| format!("{home}/{suffix}"))
        .unwrap_or_else(|| text.into_owned());
    let expanded = expanded.replace("${HOME}", &home);
    let expanded = expanded
        .strip_prefix("$HOME")
        .map(|suffix| format!("{home}{suffix}"))
        .unwrap_or(expanded);
    Ok(PathBuf::from(expanded))
}

pub fn options(device: &DeviceConfig) -> Result<InputKitOptions> {
    let opts: InputKitOptions = toml::Value::Table(device.definition.options.clone())
        .try_into()
        .with_context(|| format!("{}: invalid inputkit options", device.path.display()))?;
    Ok(opts)
}

/// Validates an InputKit smart-action literal identifier: 1..=128 chars, no control chars.
pub fn validate_identifier(id: &str) -> Result<()> {
    let count = id.chars().count();
    if count == 0 || count > MAX_IDENTIFIER_CHARS {
        bail!("inputkit identifier {id:?} must be 1..={MAX_IDENTIFIER_CHARS} characters");
    }
    if id.chars().any(char::is_control) {
        bail!("inputkit identifier {id:?} must not contain control characters");
    }
    Ok(())
}

pub fn validate_device(device: &DeviceConfig) -> Result<()> {
    let opts = options(device)?;
    if opts.serial.trim().is_empty() || opts.serial.chars().any(char::is_control) {
        bail!(
            "{}: inputkit options.serial must be a non-empty string without control characters",
            device.path.display()
        );
    }
    validate_localhost(&opts.host)?;
    if opts.port == 0 {
        bail!(
            "{}: inputkit options.port must be > 0",
            device.path.display()
        );
    }
    if opts.application_name.trim().is_empty() {
        bail!(
            "{}: inputkit options.application_name must not be empty",
            device.path.display()
        );
    }
    for (name, key) in &device.definition.keys {
        for member in &key.members {
            validate_identifier(&member.address).with_context(|| {
                format!(
                    "{}: keys.{name}: invalid inputkit member",
                    device.path.display()
                )
            })?;
        }
    }
    Ok(())
}

/// Explicit CLI pairing workflow (`beckon inputkit pair`).
/// Connects to localhost InputKit, calls `requestAuthorization`, and atomically
/// saves `0600` credentials JSON without ever returning or printing the token.
pub fn pair(
    host: &str,
    port: u16,
    application_name: &str,
    credentials_path: &Path,
) -> Result<String> {
    validate_localhost(host)?;
    if port == 0 {
        bail!("inputkit port must be > 0");
    }
    if application_name.trim().is_empty() {
        bail!("application_name must not be empty");
    }
    let mut ws = WsClient::connect_localhost(host, port, WS_PATH, CONNECT_TIMEOUT)
        .with_context(|| format!("connect to InputKit at ws://{host}:{port}{WS_PATH}"))?;
    let req = request_json(
        1,
        "requestAuthorization",
        Some(request_authorization_params(application_name)),
    )?;
    ws.send_text(&req)
        .context("send InputKit requestAuthorization")?;

    let deadline = Instant::now() + PAIR_TIMEOUT;
    let result = loop {
        let now = Instant::now();
        if now >= deadline {
            ws.send_close();
            bail!(
                "timed out waiting for InputKit authorization approval ({}s)",
                PAIR_TIMEOUT.as_secs()
            );
        }
        let step = (deadline - now).min(Duration::from_millis(200));
        match ws.read_text(step)? {
            WsRead::Timeout => continue,
            WsRead::Closed => bail!("InputKit closed connection during requestAuthorization"),
            WsRead::Text(text) => match parse_incoming(&text) {
                Ok(IncomingMessage::Response { id: 1, result }) => break result,
                Ok(_) => continue,
                Err(err) => {
                    debug!("ignoring non-RPC frame during pair: {err:#}");
                    continue;
                }
            },
        }
    };
    ws.send_close();

    let value = result.map_err(|e| anyhow!("InputKit requestAuthorization rejected: {e}"))?;
    let creds = parse_auth_result(&value)?;
    save_credentials(credentials_path, &creds)?;
    Ok(creds.application_id)
}

struct Shared {
    events: VecDeque<DeviceEvent>,
    connected: bool,
    /// Monotonic connection generation: bumped on every reconnect so the
    /// daemon sees a fresh TransportEpoch and re-validates trust cleanly.
    connection_generation: u64,
    observation: DeviceObservation,
    desired: BTreeMap<String, KeyLight>,
    desired_version: u64,
}

impl Shared {
    fn new(configured_ids: &BTreeSet<String>, member_descriptors: Vec<MemberDescriptor>) -> Self {
        let desired = configured_ids
            .iter()
            .map(|id| (id.clone(), KeyLight::Clear))
            .collect();
        Self {
            events: VecDeque::new(),
            connected: false,
            connection_generation: 0,
            observation: DeviceObservation {
                observation_supported: true,
                connectivity: Connectivity::Unknown,
                member_descriptors,
                ..Default::default()
            },
            desired,
            desired_version: 0,
        }
    }

    fn push_event(&mut self, device: &str, event: DeviceEvent) {
        if self.events.len() >= EVENT_QUEUE_CAP {
            self.events.clear();
            self.events.push_back(DeviceEvent::Reset {
                device: device.to_owned(),
            });
            return;
        }
        self.events.push_back(event);
    }

    fn mark_disconnected(&mut self, failure: Option<TypedFailure>) {
        self.connected = false;
        self.observation.connectivity = Connectivity::Disconnected;
        self.observation.observed_at = Some(Instant::now());
        if let Some(failure) = failure {
            self.observation.last_failure = Some(failure);
        }
    }

    fn mark_connected(&mut self) {
        self.connected = true;
        self.connection_generation = self.connection_generation.saturating_add(1);
        self.observation.connectivity = Connectivity::Connected;
        self.observation.observed_at = Some(Instant::now());
        if let Some(failure) = &mut self.observation.last_failure
            && failure.code == DiagnosticCode::DeviceUnavailable
        {
            failure.active = false;
        }
    }
}

pub struct InputKitDisplay {
    device: DeviceConfig,
    options: InputKitOptions,
    configured_ids: BTreeSet<String>,
    shared: Arc<Mutex<Shared>>,
    stop: Arc<AtomicBool>,
    worker: Option<JoinHandle<()>>,
    lighting_pace: Duration,
}

impl InputKitDisplay {
    pub fn new(device: DeviceConfig) -> Result<Self> {
        validate_device(&device)?;
        let opts = options(&device)?;
        let configured_ids: BTreeSet<String> = device
            .definition
            .keys
            .values()
            .flat_map(|key| key.members.iter().map(|m| m.address.clone()))
            .collect();
        let member_descriptors = member_descriptors(&device);
        let shared = Arc::new(Mutex::new(Shared::new(&configured_ids, member_descriptors)));
        Ok(Self {
            device,
            options: opts,
            configured_ids,
            shared,
            stop: Arc::new(AtomicBool::new(false)),
            worker: None,
            lighting_pace: LIGHTING_PACE,
        })
    }

    fn compute_desired(
        &self,
        plan: &RenderPlan,
        feedback: &BTreeMap<Address, Treatment>,
    ) -> BTreeMap<String, KeyLight> {
        let mut desired = BTreeMap::new();
        for key in self.device.definition.keys.values() {
            let render = key
                .binding
                .as_ref()
                .and_then(|binding| plan.keys.iter().find(|render| &render.key == binding));
            for member in &key.members {
                let treatment = feedback.get(member).copied().or_else(|| {
                    render.filter(|r| r.state.is_some()).map(|r| Treatment {
                        color: r.color,
                        brightness: r.brightness,
                        motion: r.motion,
                    })
                });
                desired.insert(member.address.clone(), KeyLight::from_treatment(treatment));
            }
        }
        desired
    }
}

impl Drop for InputKitDisplay {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(handle) = self.worker.take() {
            let _ = handle.join();
        }
    }
}

fn member_descriptors(device: &DeviceConfig) -> Vec<MemberDescriptor> {
    device
        .definition
        .keys
        .iter()
        .flat_map(|(name, key)| {
            key.members.iter().map(move |member| MemberDescriptor {
                address: member.clone(),
                name: Some(name.clone()),
                layer: None,
            })
        })
        .collect()
}

impl DisplaySink for InputKitDisplay {
    fn start_transport(&mut self) -> Result<TransportStart> {
        if self.worker.is_some() {
            return Ok(TransportStart::Running);
        }
        self.stop.store(false, Ordering::Release);
        let device_id = self.device.id.clone();
        let options = self.options.clone();
        let configured_ids = self.configured_ids.clone();
        let lighting_groups = self
            .device
            .definition
            .keys
            .values()
            .filter(|key| key.action.is_some() && key.members.len() > 1)
            .filter_map(|key| {
                LightingGroup::new(
                    key.members
                        .iter()
                        .map(|member| member.address.clone())
                        .collect(),
                )
            })
            .collect::<Vec<_>>();
        let shared = self.shared.clone();
        let stop = self.stop.clone();
        let lighting_pace = self.lighting_pace;
        let handle = thread::Builder::new()
            .name(format!("beckon-inputkit-{}", self.device.id))
            .spawn(move || {
                actor_main(
                    device_id,
                    options,
                    configured_ids,
                    shared,
                    stop,
                    lighting_pace,
                    lighting_groups,
                );
            })
            .context("spawn inputkit transport thread")?;
        self.worker = Some(handle);
        Ok(TransportStart::Started)
    }

    fn stop_transport(&mut self) {
        self.stop.store(true, Ordering::Release);
    }

    fn transport_epoch(&self) -> Option<TransportEpoch> {
        // AIDEV-NOTE: deliberately None. The turn controller treats any epoch-carrying
        // device as an "actor" requiring owner-liveness snapshots in every batch,
        // which this message-based adapter does not produce; that would silently
        // distrust every press. InputKit is loss-free and ordered per connection;
        // non-actor trust (clean batches, no down+up pairs, no navigation active)
        // plus explicit Reset events on disconnect/identity change cover it.
        None
    }

    fn diagnostics(&self) -> DeviceObservation {
        self.shared
            .lock()
            .map(|s| s.observation.clone())
            .unwrap_or_default()
    }

    fn refresh_presentation(&mut self, device: &DeviceConfig) -> Result<()> {
        validate_device(device)?;
        self.device = device.clone();
        if let Ok(mut shared) = self.shared.lock() {
            shared.observation.member_descriptors = member_descriptors(device);
        }
        Ok(())
    }

    fn id(&self) -> &str {
        &self.device.id
    }

    fn publish(&mut self, plan: &RenderPlan) -> Result<PublishOutcome> {
        self.publish_feedback(plan, &BTreeMap::new())
    }

    fn publish_feedback(
        &mut self,
        plan: &RenderPlan,
        feedback: &BTreeMap<Address, Treatment>,
    ) -> Result<PublishOutcome> {
        let desired = self.compute_desired(plan, feedback);
        let mut shared = self
            .shared
            .lock()
            .map_err(|_| anyhow!("inputkit shared state poisoned"))?;
        let changed = shared.desired != desired;
        if changed {
            shared.desired = desired;
            shared.desired_version = shared.desired_version.wrapping_add(1);
        }
        if !shared.connected {
            return Ok(PublishOutcome::Unavailable);
        }
        Ok(if changed {
            PublishOutcome::Updated
        } else {
            PublishOutcome::Unchanged
        })
    }

    fn poll_input(&mut self) -> Result<Vec<DeviceEvent>> {
        let mut shared = self
            .shared
            .lock()
            .map_err(|_| anyhow!("inputkit shared state poisoned"))?;
        Ok(shared.events.drain(..).collect())
    }

    fn poll_input_batch(
        &mut self,
        _mode: InputPollMode,
        budget: InputPollBudget,
    ) -> Result<InputBatch> {
        if budget.max_raw_frames == 0 || Instant::now() >= budget.deadline {
            return Ok(InputBatch::default());
        }
        let mut shared = self
            .shared
            .lock()
            .map_err(|_| anyhow!("inputkit shared state poisoned"))?;
        let max_take = shared.events.len().min(budget.max_raw_frames);
        let mut events = Vec::with_capacity(max_take);
        let mut seen_keys = BTreeSet::new();
        for _ in 0..max_take {
            if let Some(DeviceEvent::Key { address, .. }) = shared.events.front()
                && seen_keys.contains(address)
            {
                break;
            }
            if let Some(ev) = shared.events.pop_front() {
                if let DeviceEvent::Key { ref address, .. } = ev {
                    seen_keys.insert(address.clone());
                }
                events.push(ev);
            }
        }
        let raw_frames = events.len();
        let has_boundary = events.iter().any(DeviceEvent::is_boundary);
        let drained = shared.connected;
        let continuity = if !shared.connected {
            InputContinuity::Lost
        } else if has_boundary {
            InputContinuity::Reset
        } else {
            InputContinuity::Continuous
        };
        Ok(InputBatch {
            events,
            raw_frames,
            drained,
            partial_frame: false,
            continuity,
            ..Default::default()
        })
    }
}

struct InFlightLighting {
    id: u64,
    identifier: String,
    group: Option<usize>,
    target: KeyLight,
    sent_at: Instant,
}

struct LightingGroup {
    members: Vec<String>,
    pattern: String,
}

impl LightingGroup {
    fn new(members: Vec<String>) -> Option<Self> {
        let mut pattern = String::from("^(");
        for (i, id) in members.iter().enumerate() {
            if i != 0 {
                pattern.push('|');
            }
            for ch in id.chars() {
                if "\\.^$|?*+()[]{}".contains(ch) {
                    pattern.push('\\');
                }
                pattern.push(ch);
            }
        }
        pattern.push_str(")$");
        (pattern.encode_utf16().count() <= 256).then_some(Self { members, pattern })
    }
}

fn sleep_interruptible(duration: Duration, stop: &AtomicBool) {
    let deadline = Instant::now() + duration;
    while !stop.load(Ordering::Acquire) {
        let now = Instant::now();
        if now >= deadline {
            break;
        }
        thread::sleep((deadline - now).min(READ_POLL_INTERVAL));
    }
}

fn actor_main(
    device_id: String,
    options: InputKitOptions,
    configured_ids: BTreeSet<String>,
    shared: Arc<Mutex<Shared>>,
    stop: Arc<AtomicBool>,
    lighting_pace: Duration,
    lighting_groups: Vec<LightingGroup>,
) {
    let mut backoff = INITIAL_RECONNECT_BACKOFF;
    while !stop.load(Ordering::Acquire) {
        let creds_path = match options.credentials_path() {
            Ok(path) => path,
            Err(err) => {
                warn!("inputkit {device_id}: credentials path error: {err:#}");
                mark_unavailable(&shared);
                sleep_interruptible(backoff, &stop);
                backoff = (backoff * 2).min(MAX_RECONNECT_BACKOFF);
                continue;
            }
        };

        // AIDEV-NOTE: The daemon NEVER calls requestAuthorization automatically.
        // Missing/invalid credentials stay disconnected until the user explicitly
        // runs `beckon inputkit pair`.
        let creds = match load_credentials(&creds_path) {
            Ok(creds) => creds,
            Err(err) => {
                debug!("inputkit {device_id}: credentials unavailable: {err:#}");
                mark_unavailable(&shared);
                sleep_interruptible(backoff, &stop);
                backoff = (backoff * 2).min(MAX_RECONNECT_BACKOFF);
                continue;
            }
        };

        let mut ws = match WsClient::connect_localhost(
            &options.host,
            options.port,
            WS_PATH,
            CONNECT_TIMEOUT,
        ) {
            Ok(ws) => ws,
            Err(err) => {
                debug!("inputkit {device_id}: connect failed: {err:#}");
                mark_unavailable(&shared);
                sleep_interruptible(backoff, &stop);
                backoff = (backoff * 2).min(MAX_RECONNECT_BACKOFF);
                continue;
            }
        };

        let mut next_rpc_id: u64 = 1;
        let mut pending_messages: VecDeque<IncomingMessage> = VecDeque::new();
        if let Err(err) = authenticate_session(
            &mut ws,
            &mut next_rpc_id,
            &creds,
            &stop,
            &mut pending_messages,
        ) {
            warn!("inputkit {device_id}: authenticate failed: {err:#}");
            ws.send_close();
            mark_unavailable(&shared);
            sleep_interruptible(backoff, &stop);
            backoff = (backoff * 2).min(MAX_RECONNECT_BACKOFF);
            continue;
        }

        // Authentication succeeded; reset reconnect backoff.
        backoff = INITIAL_RECONNECT_BACKOFF;

        let mut verified_device_id: Option<String> = None;
        let mut applied: BTreeMap<String, KeyLight> = BTreeMap::new();
        let mut in_flight_lighting: Option<InFlightLighting> = None;
        let mut last_lighting_sent: Option<Instant> = None;
        let mut lighting_backoff_until: Option<Instant> = None;
        let mut last_lit_key: Option<String> = None;

        // Initial device discovery & exact serial verification.
        match discover_verified_device(
            &mut ws,
            &mut next_rpc_id,
            &options.serial,
            &stop,
            &mut pending_messages,
        ) {
            Ok(Some(dev_id)) => {
                verified_device_id = Some(dev_id);
                if let Ok(mut s) = shared.lock() {
                    s.mark_connected();
                }
            }
            Ok(None) => {
                mark_unavailable(&shared);
            }
            Err(err) => {
                debug!("inputkit {device_id}: initial device discovery failed: {err:#}");
                ws.send_close();
                mark_unavailable(&shared);
                sleep_interruptible(backoff, &stop);
                backoff = (backoff * 2).min(MAX_RECONNECT_BACKOFF);
                continue;
            }
        }

        // Main session loop.
        while !stop.load(Ordering::Acquire) {
            // Drop stale in-flight lighting RPC without disconnecting or resetting keys.
            if let Some(ref inflight) = in_flight_lighting
                && inflight.sent_at.elapsed() >= LIGHTING_STALE_TIMEOUT
            {
                warn!(
                    "inputkit {device_id}: setKeyLighting for {:?} timed out; continuing",
                    inflight.identifier
                );
                in_flight_lighting = None;
                lighting_backoff_until = Some(Instant::now() + LIGHTING_ERROR_BACKOFF);
            }

            // Send at most one paced, changed setKeyLighting RPC when verified.
            if let Some(ref vid) = verified_device_id
                && in_flight_lighting.is_none()
                && last_lighting_sent.is_none_or(|t| t.elapsed() >= lighting_pace)
                && lighting_backoff_until.is_none_or(|t| Instant::now() >= t)
                && let Some((identifier, target, group)) = next_lighting_update(
                    &shared,
                    &applied,
                    last_lit_key.as_deref(),
                    &lighting_groups,
                )
            {
                let rpc_id = next_rpc_id;
                next_rpc_id = next_rpc_id.wrapping_add(1);
                let selector =
                    group.map_or(identifier.as_str(), |i| lighting_groups[i].pattern.as_str());
                let params = set_key_lighting_params(vid, selector, group.is_some(), target);
                match request_json(rpc_id, "setKeyLighting", Some(params))
                    .and_then(|msg| ws.send_text(&msg))
                {
                    Ok(()) => {
                        let now = Instant::now();
                        last_lighting_sent = Some(now);
                        last_lit_key = Some(identifier.clone());
                        in_flight_lighting = Some(InFlightLighting {
                            id: rpc_id,
                            identifier,
                            group,
                            target,
                            sent_at: now,
                        });
                    }
                    Err(err) => {
                        debug!("inputkit {device_id}: lighting send failed: {err:#}");
                        break;
                    }
                }
            }

            let msg = if let Some(queued) = pending_messages.pop_front() {
                queued
            } else {
                match ws.read_text(READ_POLL_INTERVAL) {
                    Ok(WsRead::Timeout) => continue,
                    Ok(WsRead::Closed) => {
                        debug!("inputkit {device_id}: WebSocket closed");
                        break;
                    }
                    Err(err) => {
                        debug!("inputkit {device_id}: WebSocket read error: {err:#}");
                        break;
                    }
                    Ok(WsRead::Text(text)) => match parse_incoming(&text) {
                        Ok(msg) => msg,
                        Err(err) => {
                            debug!("inputkit {device_id}: ignoring malformed message: {err:#}");
                            continue;
                        }
                    },
                }
            };
            match msg {
                IncomingMessage::Notification { method, params } => {
                    match parse_notification(&method, &params) {
                        Notification::KeyTriggered {
                            device_id: ev_dev,
                            identifier,
                            action,
                        } => {
                            if verified_device_id.as_deref() != Some(ev_dev.as_str()) {
                                continue;
                            }
                            if !configured_ids.contains(&identifier) {
                                continue;
                            }
                            let pressed = match action.as_str() {
                                "press" => true,
                                "release" => false,
                                _ => continue,
                            };
                            if let Ok(mut s) = shared.lock() {
                                s.observation.last_input_success = Some(Instant::now());
                                s.push_event(
                                    &device_id,
                                    DeviceEvent::Key {
                                        address: Address {
                                            device: device_id.clone(),
                                            address: identifier,
                                        },
                                        pressed,
                                    },
                                );
                            }
                        }
                        Notification::DevicesUpdated { device_ids } => {
                            let disappeared = verified_device_id
                                .as_ref()
                                .is_some_and(|vid| !device_ids.contains(vid));
                            if disappeared {
                                verified_device_id = None;
                                applied.clear();
                                in_flight_lighting = None;
                                if let Ok(mut s) = shared.lock() {
                                    s.push_event(
                                        &device_id,
                                        DeviceEvent::Reset {
                                            device: device_id.clone(),
                                        },
                                    );
                                    s.mark_disconnected(Some(TypedFailure {
                                        code: DiagnosticCode::DeviceUnavailable,
                                        at: Instant::now(),
                                        active: true,
                                        recovery: Recovery::ReconnectDevice,
                                    }));
                                }
                            }
                            if verified_device_id.is_none() && !device_ids.is_empty() {
                                match verify_candidates(
                                    &mut ws,
                                    &mut next_rpc_id,
                                    &device_ids,
                                    &options.serial,
                                    &stop,
                                    &mut pending_messages,
                                ) {
                                    Ok(Some(dev_id)) => {
                                        verified_device_id = Some(dev_id);
                                        applied.clear();
                                        in_flight_lighting = None;
                                        if let Ok(mut s) = shared.lock() {
                                            s.mark_connected();
                                        }
                                    }
                                    Ok(None) => {}
                                    Err(err) => {
                                        debug!(
                                            "inputkit {device_id}: re-verification failed: {err:#}"
                                        );
                                        break;
                                    }
                                }
                            }
                        }
                        Notification::DeviceInfoChanged {
                            device_id: ev_dev,
                            serial_number,
                        } => {
                            let targets_verified = verified_device_id.is_some()
                                && (ev_dev.is_none() || ev_dev == verified_device_id);
                            if targets_verified
                                && serial_number.as_deref() != Some(options.serial.as_str())
                            {
                                warn!(
                                    "inputkit {device_id}: missing or mismatched serial on deviceInfoChanged; resetting"
                                );
                                verified_device_id = None;
                                applied.clear();
                                in_flight_lighting = None;
                                if let Ok(mut s) = shared.lock() {
                                    s.push_event(
                                        &device_id,
                                        DeviceEvent::Reset {
                                            device: device_id.clone(),
                                        },
                                    );
                                    s.mark_disconnected(Some(TypedFailure {
                                        code: DiagnosticCode::DeviceUnavailable,
                                        at: Instant::now(),
                                        active: true,
                                        recovery: Recovery::CheckDeviceConfiguration,
                                    }));
                                }
                            }
                        }
                        Notification::Other(_) => {}
                    }
                }
                IncomingMessage::Response { id, result } => {
                    if in_flight_lighting.as_ref().is_some_and(|f| f.id == id) {
                        let inflight = in_flight_lighting.take().unwrap();
                        match result {
                            Ok(_) => {
                                if let Some(i) = inflight.group {
                                    for member in &lighting_groups[i].members {
                                        applied.insert(member.clone(), inflight.target);
                                    }
                                } else {
                                    applied.insert(inflight.identifier, inflight.target);
                                }
                                if let Ok(mut s) = shared.lock() {
                                    s.observation.last_output_success = Some(Instant::now());
                                    if let Some(failure) = &mut s.observation.last_failure
                                        && failure.code == DiagnosticCode::OutputFailed
                                    {
                                        failure.active = false;
                                    }
                                }
                            }
                            Err(rpc_err) => {
                                // AIDEV-NOTE: Never emit Reset or drop key events on
                                // lighting RPC errors or -32017 rate limits.
                                warn!(
                                    "inputkit {device_id}: setKeyLighting({}) failed: {rpc_err}",
                                    inflight.identifier
                                );
                                let wait = if rpc_err.code == RPC_ERR_RATE_LIMIT {
                                    LIGHTING_RATE_LIMIT_BACKOFF
                                } else {
                                    LIGHTING_ERROR_BACKOFF
                                };
                                lighting_backoff_until = Some(Instant::now() + wait);
                                if let Ok(mut s) = shared.lock() {
                                    s.observation.last_failure = Some(TypedFailure {
                                        code: DiagnosticCode::OutputFailed,
                                        at: Instant::now(),
                                        active: true,
                                        recovery: Recovery::None,
                                    });
                                }
                            }
                        }
                    }
                }
            }
        }

        // Socket closed or errored: immediately emit Reset if a verified device was active.
        ws.send_close();
        if let Ok(mut s) = shared.lock() {
            if verified_device_id.is_some() {
                s.push_event(
                    &device_id,
                    DeviceEvent::Reset {
                        device: device_id.clone(),
                    },
                );
            }
            s.mark_disconnected(Some(TypedFailure {
                code: DiagnosticCode::DeviceUnavailable,
                at: Instant::now(),
                active: true,
                recovery: Recovery::ReconnectDevice,
            }));
        }

        if !stop.load(Ordering::Acquire) {
            sleep_interruptible(backoff, &stop);
            backoff = (backoff * 2).min(MAX_RECONNECT_BACKOFF);
        }
    }
}

fn mark_unavailable(shared: &Arc<Mutex<Shared>>) {
    if let Ok(mut s) = shared.lock() {
        s.mark_disconnected(Some(TypedFailure {
            code: DiagnosticCode::DeviceUnavailable,
            at: Instant::now(),
            active: true,
            recovery: Recovery::ReconnectDevice,
        }));
    }
}

fn next_lighting_update(
    shared: &Arc<Mutex<Shared>>,
    applied: &BTreeMap<String, KeyLight>,
    last_lit_key: Option<&str>,
    groups: &[LightingGroup],
) -> Option<(String, KeyLight, Option<usize>)> {
    let shared = shared.lock().ok()?;
    let desired = &shared.desired;
    let update = |id: &String, target| {
        let group = groups.iter().position(|group| {
            group.members.contains(id)
                && group
                    .members
                    .iter()
                    .all(|member| desired.get(member) == Some(&target))
        });
        (id.clone(), target, group)
    };
    if desired.is_empty() {
        return None;
    }
    // Round-robin past last_lit_key so no key starves when multiple keys change.
    let mut keys: Vec<(&String, &KeyLight)> = desired.iter().collect();
    if let Some(last) = last_lit_key
        && let Some(pos) = keys.iter().position(|(k, _)| k.as_str() > last)
    {
        keys.rotate_left(pos);
    }
    // Priority 1: active transitions (turning on, changing active color/effect, or clearing a known active key).
    for &(id, &target) in &keys {
        let current = applied.get(id).copied();
        if current != Some(target)
            && (matches!(target, KeyLight::Active { .. })
                || matches!(current, Some(KeyLight::Active { .. })))
        {
            return Some(update(id, target));
        }
    }
    // Priority 2: initial/post-reconnect unknown -> Clear sweep so stale hardware overrides are cleared.
    for (id, &target) in keys {
        if applied.get(id).copied() != Some(target) {
            return Some(update(id, target));
        }
    }
    None
}

const PENDING_MSG_CAP: usize = 256;

enum CallRpcOutcome {
    Ok(serde_json::Value),
    RpcError(protocol::RpcError),
}

fn call_rpc(
    ws: &mut WsClient,
    next_rpc_id: &mut u64,
    method: &str,
    params: Option<serde_json::Value>,
    stop: &AtomicBool,
    pending_messages: &mut VecDeque<IncomingMessage>,
) -> Result<CallRpcOutcome> {
    let id = *next_rpc_id;
    *next_rpc_id = next_rpc_id.wrapping_add(1);
    let msg = request_json(id, method, params)?;
    ws.send_text(&msg)?;
    let deadline = Instant::now() + RPC_TIMEOUT;
    loop {
        if stop.load(Ordering::Acquire) {
            bail!("inputkit transport stopped");
        }
        let now = Instant::now();
        if now >= deadline {
            bail!("timed out waiting for InputKit {method} response");
        }
        let step = (deadline - now).min(READ_POLL_INTERVAL);
        match ws.read_text(step)? {
            WsRead::Timeout => continue,
            WsRead::Closed => bail!("InputKit closed connection while awaiting {method}"),
            WsRead::Text(text) => match parse_incoming(&text) {
                Ok(IncomingMessage::Response {
                    id: resp_id,
                    result,
                }) if resp_id == id => {
                    return Ok(match result {
                        Ok(val) => CallRpcOutcome::Ok(val),
                        Err(err) => CallRpcOutcome::RpcError(err),
                    });
                }
                Ok(other) => {
                    if pending_messages.len() < PENDING_MSG_CAP {
                        pending_messages.push_back(other);
                    }
                    continue;
                }
                Err(_) => continue,
            },
        }
    }
}

fn authenticate_session(
    ws: &mut WsClient,
    next_rpc_id: &mut u64,
    creds: &Credentials,
    stop: &AtomicBool,
    pending_messages: &mut VecDeque<IncomingMessage>,
) -> Result<()> {
    match call_rpc(
        ws,
        next_rpc_id,
        "authenticate",
        Some(authenticate_params(creds)),
        stop,
        pending_messages,
    )? {
        CallRpcOutcome::Ok(_) => Ok(()),
        CallRpcOutcome::RpcError(err) => bail!("authenticate: {err}"),
    }
}

fn discover_verified_device(
    ws: &mut WsClient,
    next_rpc_id: &mut u64,
    expected_serial: &str,
    stop: &AtomicBool,
    pending_messages: &mut VecDeque<IncomingMessage>,
) -> Result<Option<String>> {
    let devices_val = match call_rpc(ws, next_rpc_id, "getDevices", None, stop, pending_messages)? {
        CallRpcOutcome::Ok(val) => val,
        CallRpcOutcome::RpcError(err) => {
            debug!("inputkit getDevices returned RPC error: {err}");
            return Ok(None);
        }
    };
    let candidates = parse_device_ids(&devices_val);
    verify_candidates(
        ws,
        next_rpc_id,
        &candidates,
        expected_serial,
        stop,
        pending_messages,
    )
}

fn verify_candidates(
    ws: &mut WsClient,
    next_rpc_id: &mut u64,
    candidates: &[String],
    expected_serial: &str,
    stop: &AtomicBool,
    pending_messages: &mut VecDeque<IncomingMessage>,
) -> Result<Option<String>> {
    for candidate in candidates {
        let info = match call_rpc(
            ws,
            next_rpc_id,
            "getDeviceInfo",
            Some(get_device_info_params(candidate)),
            stop,
            pending_messages,
        )? {
            CallRpcOutcome::Ok(val) => val,
            CallRpcOutcome::RpcError(err) => {
                debug!("inputkit getDeviceInfo({candidate:?}) returned RPC error: {err}; skipping");
                continue;
            }
        };
        if parse_serial_number(&info).as_deref() == Some(expected_serial) {
            return Ok(Some(candidate.clone()));
        }
    }
    Ok(None)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        chord::Chord,
        daemon_turn::TurnController,
        device::DeviceFile,
        display::{DeviceInputBatch, DisplaySet},
        render::{DisplayConfig, Rgb},
        switches::{Emitter, Switches},
    };
    use serde_json::{Value, json};
    use std::{
        io::{Read, Write},
        net::{TcpListener, TcpStream},
        os::unix::fs::PermissionsExt,
        sync::mpsc,
    };

    // ---- Minimal fake localhost RFC 6455 server for offline end-to-end tests ----

    struct FakeWsServer {
        port: u16,
        handle: Option<JoinHandle<()>>,
        commands: mpsc::Sender<ServerCmd>,
        recorded: Arc<Mutex<Vec<RecordedRpc>>>,
        request_headers: Arc<Mutex<Vec<String>>>,
    }

    #[derive(Clone, Debug)]
    struct RecordedRpc {
        method: String,
        params: Value,
        at: Instant,
    }

    enum ServerCmd {
        SendNotification(Value),
        SetLightingError(Option<(i64, String)>),
        CloseConnection,
        Shutdown,
    }

    struct FakeServerBehavior {
        devices: Vec<(String, String)>, // (deviceId, serialNumber)
        auth_ok: bool,
        pair_response: Option<(String, String)>, // (applicationId, token)
        device_info_errors: BTreeMap<String, (i64, String)>,
        on_get_device_info_notify: Option<Value>,
    }

    impl FakeServerBehavior {
        fn simple(devices: Vec<(String, String)>) -> Self {
            Self {
                devices,
                auth_ok: true,
                pair_response: None,
                device_info_errors: BTreeMap::new(),
                on_get_device_info_notify: None,
            }
        }
    }

    impl FakeWsServer {
        fn start(mut behavior: FakeServerBehavior) -> Self {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let port = listener.local_addr().unwrap().port();
            listener.set_nonblocking(true).unwrap();

            let (tx, rx) = mpsc::channel::<ServerCmd>();
            let recorded = Arc::new(Mutex::new(Vec::new()));
            let recorded_bg = recorded.clone();
            let request_headers = Arc::new(Mutex::new(Vec::new()));
            let headers_bg = request_headers.clone();

            let handle = thread::spawn(move || {
                let mut lighting_error: Option<(i64, String)> = None;
                let mut stream: Option<TcpStream> = None;
                let mut read_buf: Vec<u8> = Vec::new();
                loop {
                    while let Ok(cmd) = rx.try_recv() {
                        match cmd {
                            ServerCmd::Shutdown => return,
                            ServerCmd::SetLightingError(err) => lighting_error = err,
                            ServerCmd::CloseConnection => {
                                stream = None;
                                read_buf.clear();
                            }
                            ServerCmd::SendNotification(val) => {
                                if let Some(ref mut s) = stream {
                                    let _ = write_server_text(s, &val.to_string());
                                }
                            }
                        }
                    }

                    if stream.is_none() {
                        match listener.accept() {
                            Ok((mut s, _)) => {
                                s.set_nonblocking(false).unwrap();
                                s.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
                                if let Ok(headers) = perform_server_handshake(&mut s) {
                                    headers_bg.lock().unwrap().push(headers);
                                    s.set_read_timeout(Some(Duration::from_millis(10))).unwrap();
                                    read_buf.clear();
                                    stream = Some(s);
                                }
                            }
                            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                                thread::sleep(Duration::from_millis(5));
                                continue;
                            }
                            Err(_) => return,
                        }
                    }

                    if let Some(ref mut s) = stream {
                        match read_client_text(s, &mut read_buf) {
                            Ok(Some(text)) => {
                                let req: Value = serde_json::from_str(&text).unwrap();
                                let id = req["id"].as_u64().unwrap();
                                let method = req["method"].as_str().unwrap().to_owned();
                                let params = req.get("params").cloned().unwrap_or(Value::Null);
                                recorded_bg.lock().unwrap().push(RecordedRpc {
                                    method: method.clone(),
                                    params: params.clone(),
                                    at: Instant::now(),
                                });

                                let response = match method.as_str() {
                                    "requestAuthorization" => {
                                        if let Some((ref app_id, ref token)) =
                                            behavior.pair_response
                                        {
                                            json!({
                                                "jsonrpc": "2.0",
                                                "id": id,
                                                "result": {
                                                    "applicationId": app_id,
                                                    "token": token,
                                                }
                                            })
                                        } else {
                                            json!({
                                                "jsonrpc": "2.0",
                                                "id": id,
                                                "error": { "code": -32001, "message": "denied" }
                                            })
                                        }
                                    }
                                    "authenticate" => {
                                        if behavior.auth_ok {
                                            json!({ "jsonrpc": "2.0", "id": id, "result": { "authenticated": true } })
                                        } else {
                                            json!({ "jsonrpc": "2.0", "id": id, "error": { "code": -32001, "message": "invalid token" } })
                                        }
                                    }
                                    "getDevices" => {
                                        let list: Vec<Value> = behavior
                                            .devices
                                            .iter()
                                            .map(|(dev_id, _)| json!({ "deviceId": dev_id }))
                                            .collect();
                                        json!({ "jsonrpc": "2.0", "id": id, "result": { "devices": list } })
                                    }
                                    "getDeviceInfo" => {
                                        if let Some(notif) =
                                            behavior.on_get_device_info_notify.take()
                                        {
                                            let _ = write_server_text(s, &notif.to_string());
                                        }
                                        let req_dev =
                                            params["deviceId"].as_str().unwrap_or_default();
                                        if let Some((code, msg)) =
                                            behavior.device_info_errors.get(req_dev)
                                        {
                                            json!({
                                                "jsonrpc": "2.0",
                                                "id": id,
                                                "error": { "code": code, "message": msg }
                                            })
                                        } else if let Some((_, serial)) =
                                            behavior.devices.iter().find(|(d, _)| d == req_dev)
                                        {
                                            json!({
                                                "jsonrpc": "2.0",
                                                "id": id,
                                                "result": {
                                                    "deviceId": req_dev,
                                                    "serialNumber": serial,
                                                }
                                            })
                                        } else {
                                            json!({
                                                "jsonrpc": "2.0",
                                                "id": id,
                                                "error": { "code": -32004, "message": "not found" }
                                            })
                                        }
                                    }
                                    "setKeyLighting" => {
                                        if let Some((code, ref msg)) = lighting_error {
                                            json!({
                                                "jsonrpc": "2.0",
                                                "id": id,
                                                "error": { "code": code, "message": msg }
                                            })
                                        } else {
                                            json!({ "jsonrpc": "2.0", "id": id, "result": { "ok": true } })
                                        }
                                    }
                                    _ => {
                                        json!({ "jsonrpc": "2.0", "id": id, "result": null })
                                    }
                                };
                                if write_server_text(s, &response.to_string()).is_err() {
                                    stream = None;
                                }
                            }
                            Ok(None) => {}
                            Err(_) => {
                                stream = None;
                            }
                        }
                    }
                }
            });

            Self {
                port,
                handle: Some(handle),
                commands: tx,
                recorded,
                request_headers,
            }
        }

        fn send_notification(&self, method: &str, params: Value) {
            self.commands
                .send(ServerCmd::SendNotification(json!({
                    "jsonrpc": "2.0",
                    "method": method,
                    "params": params,
                })))
                .unwrap();
        }

        fn set_lighting_error(&self, err: Option<(i64, String)>) {
            self.commands
                .send(ServerCmd::SetLightingError(err))
                .unwrap();
        }

        fn close_connection(&self) {
            self.commands.send(ServerCmd::CloseConnection).unwrap();
        }

        fn lighting_rpcs(&self) -> Vec<RecordedRpc> {
            self.recorded
                .lock()
                .unwrap()
                .iter()
                .filter(|r| r.method == "setKeyLighting")
                .cloned()
                .collect()
        }
    }

    impl Drop for FakeWsServer {
        fn drop(&mut self) {
            let _ = self.commands.send(ServerCmd::Shutdown);
            if let Some(h) = self.handle.take() {
                let _ = h.join();
            }
        }
    }

    fn perform_server_handshake(stream: &mut TcpStream) -> Result<String> {
        let mut buf = Vec::new();
        let mut tmp = [0u8; 1024];
        loop {
            if buf.windows(4).any(|w| w == b"\r\n\r\n") {
                break;
            }
            let n = stream.read(&mut tmp)?;
            if n == 0 {
                bail!("EOF in handshake");
            }
            buf.extend_from_slice(&tmp[..n]);
        }
        let text = String::from_utf8(buf)?;
        let key = text
            .lines()
            .find_map(|line| {
                let (k, v) = line.split_once(':')?;
                if k.trim().eq_ignore_ascii_case("sec-websocket-key") {
                    Some(v.trim().to_owned())
                } else {
                    None
                }
            })
            .ok_or_else(|| anyhow!("missing Sec-WebSocket-Key"))?;
        let accept = ws::compute_accept_key(&key);
        let resp = format!(
            "HTTP/1.1 101 Switching Protocols\r\n\
             Upgrade: websocket\r\n\
             Connection: Upgrade\r\n\
             Sec-WebSocket-Accept: {accept}\r\n\
             \r\n"
        );
        stream.write_all(resp.as_bytes())?;
        stream.flush()?;
        Ok(text)
    }

    fn write_server_text(stream: &mut TcpStream, text: &str) -> Result<()> {
        let payload = text.as_bytes();
        let mut frame = Vec::with_capacity(10 + payload.len());
        frame.push(0x81); // FIN + text
        if payload.len() < 126 {
            frame.push(payload.len() as u8);
        } else {
            frame.push(126);
            frame.extend_from_slice(&(payload.len() as u16).to_be_bytes());
        }
        frame.extend_from_slice(payload);
        stream.write_all(&frame)?;
        stream.flush()?;
        Ok(())
    }

    fn read_client_text(stream: &mut TcpStream, buf: &mut Vec<u8>) -> Result<Option<String>> {
        loop {
            if buf.len() >= 2 {
                let b0 = buf[0];
                let b1 = buf[1];
                let opcode = b0 & 0x0f;
                let masked = (b1 & 0x80) != 0;
                assert!(masked, "client frame must be masked per RFC 6455");
                let len_code = b1 & 0x7f;
                let (mut pos, len) = match len_code {
                    0..=125 => (2, usize::from(len_code)),
                    126 => {
                        if buf.len() < 4 {
                            (0, 0)
                        } else {
                            (4, usize::from(u16::from_be_bytes([buf[2], buf[3]])))
                        }
                    }
                    _ => bail!("unexpected 64-bit length in test"),
                };
                if pos > 0 && buf.len() >= pos + 4 + len {
                    let mask = [buf[pos], buf[pos + 1], buf[pos + 2], buf[pos + 3]];
                    pos += 4;
                    let mut payload = buf[pos..pos + len].to_vec();
                    for (i, b) in payload.iter_mut().enumerate() {
                        *b ^= mask[i & 3];
                    }
                    buf.drain(..pos + len);
                    if opcode == 0x8 {
                        bail!("client closed");
                    }
                    if opcode == 0x1 {
                        return Ok(Some(String::from_utf8(payload)?));
                    }
                    continue;
                }
            }
            let mut tmp = [0u8; 4096];
            match stream.read(&mut tmp) {
                Ok(0) => bail!("EOF"),
                Ok(n) => buf.extend_from_slice(&tmp[..n]),
                Err(e)
                    if matches!(
                        e.kind(),
                        std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                    ) =>
                {
                    return Ok(None);
                }
                Err(e) => return Err(e.into()),
            }
        }
    }

    #[derive(Clone, Default)]
    struct RecordingEmitter {
        events: Arc<Mutex<Vec<(Chord, bool)>>>,
    }

    impl RecordingEmitter {
        fn snapshot(&self) -> Vec<(Chord, bool)> {
            self.events.lock().unwrap().clone()
        }
    }

    impl Emitter for RecordingEmitter {
        fn emit(&mut self, chord: &Chord, down: bool) -> Result<()> {
            self.events.lock().unwrap().push((chord.clone(), down));
            Ok(())
        }
    }

    fn temp_dir(name: &str) -> PathBuf {
        let dir = env::temp_dir().join(format!(
            "beckon-inputkit-test-{}-{}-{}",
            name,
            std::process::id(),
            Instant::now().elapsed().as_nanos()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn make_device_config(port: u16, serial: &str, creds_path: &Path) -> DeviceConfig {
        let toml_text = format!(
            r##"
adapter = "inputkit"

[options]
serial = "{serial}"
host = "127.0.0.1"
port = {port}
credentials = "{}"

[actions.dictate]
kind = "chord"
keys = ["ctrl", "opt", "d"]
mode = "hold"

[effects.mic]
held = {{ color = "#FF0000", brightness = 1.0, motion = "steady" }}

[keys.mic]
members = ["creator-micro:beckon-mic"]
action = "dictate"
effects = "mic"

[keys.nav1]
members = ["creator-micro:beckon-key1"]
binding = "key1"
"##,
            creds_path.display()
        );
        let definition: DeviceFile = toml::from_str(&toml_text).unwrap();
        let device = DeviceConfig {
            id: "creator-micro".into(),
            path: PathBuf::from("creator-micro.toml"),
            definition,
        };
        device.validate(&["key1".into()]).unwrap();
        validate_device(&device).unwrap();
        device
    }

    fn wait_connected(display: &InputKitDisplay) {
        let limit = Instant::now() + Duration::from_secs(5);
        while display.diagnostics().connectivity != Connectivity::Connected {
            assert!(Instant::now() < limit, "timed out waiting for Connected");
            thread::sleep(Duration::from_millis(10));
        }
    }

    fn poll_batch_now(display: &mut InputKitDisplay) -> DeviceInputBatch {
        let now = Instant::now();
        let batch = display
            .poll_input_batch(
                InputPollMode::DrainOnly,
                InputPollBudget {
                    deadline: now + Duration::from_millis(50),
                    max_raw_frames: 128,
                },
            )
            .unwrap();
        DeviceInputBatch {
            device: display.id().to_owned(),
            batch,
            completed_at: Instant::now(),
            failure: None,
        }
    }

    #[test]
    fn e2e_handshake_auth_serial_press_release_and_navigation() {
        let dir = temp_dir("e2e-basic");
        let creds_path = dir.join("creds.json");
        save_credentials(
            &creds_path,
            &Credentials {
                application_id: "app-1".into(),
                token: "tok-secret".into(),
            },
        )
        .unwrap();

        let server = FakeWsServer::start(FakeServerBehavior::simple(vec![(
            "dev-42".into(),
            "CM2-SERIAL-001".into(),
        )]));

        let device = make_device_config(server.port, "CM2-SERIAL-001", &creds_path);
        let mut display = InputKitDisplay::new(device.clone()).unwrap();
        assert_eq!(display.start_transport().unwrap(), TransportStart::Started);
        wait_connected(&display);

        // Verify handshake had /input and NO Origin header.
        let headers = server.request_headers.lock().unwrap().clone();
        assert!(!headers.is_empty());
        assert!(headers[0].starts_with("GET /input HTTP/1.1\r\n"));
        assert!(
            !headers[0].to_ascii_lowercase().contains("origin:"),
            "handshake must not send Origin header: {}",
            headers[0]
        );

        let emitter = RecordingEmitter::default();
        let mut switches = Switches::new(&[device.clone()], emitter.clone()).unwrap();
        let mut turns = TurnController::new(&[device]);

        // Initial clean turn so TurnController establishes continuity.
        let now = Instant::now();
        let b0 = poll_batch_now(&mut display);
        let _ = turns.service(
            &mut switches,
            vec![b0],
            InputPollBudget {
                deadline: now + Duration::from_millis(50),
                max_raw_frames: 128,
            },
            Instant::now(),
            false,
        );

        // Send mic press & release, plus nav1 press.
        server.send_notification(
            "keyTriggered",
            json!({ "deviceId": "dev-42", "identifier": "beckon-mic", "action": "press" }),
        );
        let limit = Instant::now() + Duration::from_secs(2);
        let mut pressed_seen = false;
        while Instant::now() < limit && !pressed_seen {
            let b = poll_batch_now(&mut display);
            if !b.batch.events.is_empty() {
                let now = Instant::now();
                let _ = turns.service(
                    &mut switches,
                    vec![b],
                    InputPollBudget {
                        deadline: now + Duration::from_millis(50),
                        max_raw_frames: 128,
                    },
                    now,
                    false,
                );
                pressed_seen = true;
            } else {
                thread::sleep(Duration::from_millis(5));
            }
        }
        assert!(pressed_seen);
        assert_eq!(emitter.snapshot().len(), 1);
        assert!(emitter.snapshot()[0].1);

        server.send_notification(
            "keyTriggered",
            json!({ "deviceId": "dev-42", "identifier": "beckon-mic", "action": "release" }),
        );
        let limit = Instant::now() + Duration::from_secs(2);
        let mut released_seen = false;
        while Instant::now() < limit && !released_seen {
            let b = poll_batch_now(&mut display);
            if !b.batch.events.is_empty() {
                let now = Instant::now();
                let _ = turns.service(
                    &mut switches,
                    vec![b],
                    InputPollBudget {
                        deadline: now + Duration::from_millis(50),
                        max_raw_frames: 128,
                    },
                    now,
                    false,
                );
                released_seen = true;
            } else {
                thread::sleep(Duration::from_millis(5));
            }
        }
        assert!(released_seen);
        assert_eq!(emitter.snapshot().len(), 2);
        assert!(!emitter.snapshot()[1].1);

        // Navigation key press emits BindingActivation.
        server.send_notification(
            "keyTriggered",
            json!({ "deviceId": "dev-42", "identifier": "beckon-key1", "action": "press" }),
        );
        let limit = Instant::now() + Duration::from_secs(2);
        let mut nav_activated = false;
        while Instant::now() < limit && !nav_activated {
            let b = poll_batch_now(&mut display);
            if !b.batch.events.is_empty() {
                let now = Instant::now();
                let outcome = turns.service(
                    &mut switches,
                    vec![b],
                    InputPollBudget {
                        deadline: now + Duration::from_millis(50),
                        max_raw_frames: 128,
                    },
                    now,
                    false,
                );
                if outcome.activations.len() == 1 && outcome.activations[0].binding() == "key1" {
                    nav_activated = true;
                }
            } else {
                thread::sleep(Duration::from_millis(5));
            }
        }
        assert!(nav_activated, "expected navigation activation for key1");

        display.stop_transport();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn disconnect_and_devices_updated_removal_release_held_chord_once() {
        let dir = temp_dir("reset-on-removal");
        let creds_path = dir.join("creds.json");
        save_credentials(
            &creds_path,
            &Credentials {
                application_id: "app-1".into(),
                token: "tok-secret".into(),
            },
        )
        .unwrap();

        let server = FakeWsServer::start(FakeServerBehavior::simple(vec![(
            "dev-42".into(),
            "CM2-SERIAL-001".into(),
        )]));

        let device = make_device_config(server.port, "CM2-SERIAL-001", &creds_path);
        let mut display = InputKitDisplay::new(device.clone()).unwrap();
        display.start_transport().unwrap();
        wait_connected(&display);

        let emitter = RecordingEmitter::default();
        let mut switches = Switches::new(&[device.clone()], emitter.clone()).unwrap();
        let mut turns = TurnController::new(&[device]);

        // Hold mic down.
        server.send_notification(
            "keyTriggered",
            json!({ "deviceId": "dev-42", "identifier": "beckon-mic", "action": "press" }),
        );
        let limit = Instant::now() + Duration::from_secs(2);
        while emitter.snapshot().is_empty() {
            assert!(Instant::now() < limit);
            let b = poll_batch_now(&mut display);
            if !b.batch.events.is_empty() {
                let now = Instant::now();
                let _ = turns.service(
                    &mut switches,
                    vec![b],
                    InputPollBudget {
                        deadline: now + Duration::from_millis(50),
                        max_raw_frames: 128,
                    },
                    now,
                    false,
                );
            } else {
                thread::sleep(Duration::from_millis(5));
            }
        }
        assert_eq!(emitter.snapshot().len(), 1);
        assert!(emitter.snapshot()[0].1);

        // Remove verified device via devicesUpdated while mic is held.
        server.send_notification("devicesUpdated", json!({ "devices": [] }));
        let limit = Instant::now() + Duration::from_secs(2);
        while emitter.snapshot().len() < 2 {
            assert!(
                Instant::now() < limit,
                "expected Reset to release held chord"
            );
            let b = poll_batch_now(&mut display);
            if !b.batch.events.is_empty() {
                assert!(b.batch.events.contains(&DeviceEvent::Reset {
                    device: "creator-micro".into()
                }));
                let now = Instant::now();
                let _ = turns.service(
                    &mut switches,
                    vec![b],
                    InputPollBudget {
                        deadline: now + Duration::from_millis(50),
                        max_raw_frames: 128,
                    },
                    now,
                    false,
                );
            } else {
                thread::sleep(Duration::from_millis(5));
            }
        }
        assert_eq!(emitter.snapshot().len(), 2);
        assert!(!emitter.snapshot()[1].1);

        // Re-appear device -> re-verifies serial -> press mic again -> close socket -> Reset releases chord.
        server.send_notification(
            "devicesUpdated",
            json!({ "devices": [{ "deviceId": "dev-42" }] }),
        );
        wait_connected(&display);

        server.send_notification(
            "keyTriggered",
            json!({ "deviceId": "dev-42", "identifier": "beckon-mic", "action": "press" }),
        );
        let limit = Instant::now() + Duration::from_secs(2);
        while emitter.snapshot().len() < 3 {
            assert!(Instant::now() < limit);
            let b = poll_batch_now(&mut display);
            if !b.batch.events.is_empty() {
                let now = Instant::now();
                let _ = turns.service(
                    &mut switches,
                    vec![b],
                    InputPollBudget {
                        deadline: now + Duration::from_millis(50),
                        max_raw_frames: 128,
                    },
                    now,
                    false,
                );
            } else {
                thread::sleep(Duration::from_millis(5));
            }
        }
        assert!(emitter.snapshot()[2].1);

        server.close_connection();
        let limit = Instant::now() + Duration::from_secs(2);
        while emitter.snapshot().len() < 4 {
            assert!(
                Instant::now() < limit,
                "expected socket close to emit Reset and release held chord"
            );
            let b = poll_batch_now(&mut display);
            if !b.batch.events.is_empty() {
                let now = Instant::now();
                let _ = turns.service(
                    &mut switches,
                    vec![b],
                    InputPollBudget {
                        deadline: now + Duration::from_millis(50),
                        max_raw_frames: 128,
                    },
                    now,
                    false,
                );
            } else {
                thread::sleep(Duration::from_millis(5));
            }
        }
        assert_eq!(emitter.snapshot().len(), 4);
        assert!(!emitter.snapshot()[3].1);

        display.stop_transport();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn lighting_uses_effect_1_and_6_paces_at_250ms_and_survives_rate_limit() {
        let dir = temp_dir("lighting");
        let creds_path = dir.join("creds.json");
        save_credentials(
            &creds_path,
            &Credentials {
                application_id: "app-1".into(),
                token: "tok-secret".into(),
            },
        )
        .unwrap();

        let server = FakeWsServer::start(FakeServerBehavior::simple(vec![(
            "dev-42".into(),
            "CM2-SERIAL-001".into(),
        )]));

        let device = make_device_config(server.port, "CM2-SERIAL-001", &creds_path);
        let mut display = InputKitDisplay::new(device.clone()).unwrap();
        display.start_transport().unwrap();
        wait_connected(&display);

        let plan = crate::render::render(&DisplayConfig::default(), &[]).unwrap();
        let mic_addr: Address = "creator-micro:beckon-mic".to_string().try_into().unwrap();
        let mut feedback = BTreeMap::new();
        feedback.insert(
            mic_addr.clone(),
            Treatment {
                color: Rgb {
                    red: 255,
                    green: 0,
                    blue: 0,
                },
                brightness: 1.0,
                motion: crate::render::Motion::Steady,
            },
        );

        // Press/active -> effect: 1 (solid red).
        assert_eq!(
            display.publish_feedback(&plan, &feedback).unwrap(),
            PublishOutcome::Updated
        );
        let limit = Instant::now() + Duration::from_secs(2);
        while !server
            .lighting_rpcs()
            .iter()
            .any(|r| r.params["identifier"] == "beckon-mic" && r.params["effect"] == 1)
        {
            assert!(Instant::now() < limit);
            thread::sleep(Duration::from_millis(10));
        }

        // Release/off -> solid black (effect: 1, color: 0, brightness: 0.0; NEVER effect: 0), paced >= 250ms.
        feedback.clear();
        assert_eq!(
            display.publish_feedback(&plan, &feedback).unwrap(),
            PublishOutcome::Updated
        );
        let limit = Instant::now() + Duration::from_secs(2);
        while !server.lighting_rpcs().windows(2).any(|w| {
            w[0].params["identifier"] == "beckon-mic"
                && w[0].params["effect"] == 1
                && w[0].params["color"] == 0xFF0000
                && w[1].params["identifier"] == "beckon-mic"
                && w[1].params["effect"] == 1
                && w[1].params["color"] == 0
                && w[1].params["brightness"] == 0.0
        }) {
            assert!(Instant::now() < limit);
            thread::sleep(Duration::from_millis(10));
        }

        let rpcs = server.lighting_rpcs();
        let active_idx = rpcs
            .iter()
            .position(|r| {
                r.params["identifier"] == "beckon-mic"
                    && r.params["effect"] == 1
                    && r.params["color"] == 0xFF0000
            })
            .unwrap();
        assert_eq!(rpcs[active_idx].params["isRegex"], false);
        assert_eq!(rpcs[active_idx].params["color"], 0xFF0000);
        assert_eq!(rpcs[active_idx].params["brightness"], 1.0);

        let clear_rpc = &rpcs[active_idx + 1];
        assert_eq!(clear_rpc.params["identifier"], "beckon-mic");
        assert_eq!(clear_rpc.params["isRegex"], false);
        assert_eq!(clear_rpc.params["effect"], 1);
        assert_eq!(clear_rpc.params["color"], 0);
        assert_eq!(clear_rpc.params["brightness"], 0.0);

        for pair in rpcs.windows(2) {
            let gap = pair[1].at.duration_since(pair[0].at);
            assert!(
                gap >= Duration::from_millis(230),
                "expected >=250ms lighting pace, got {gap:?}"
            );
        }
        assert!(
            rpcs.iter().all(|r| r.params["effect"] != 0),
            "effect: 0 must NEVER be sent"
        );

        let rpcs_before_rate_limit = rpcs.len();

        // Now hold mic down while server returns -32017 rate limit on setKeyLighting:
        // must NOT emit Reset or release the held key!
        server.set_lighting_error(Some((-32017, "rate limit exceeded".into())));
        let emitter = RecordingEmitter::default();
        let mut switches = Switches::new(&[device.clone()], emitter.clone()).unwrap();
        let mut turns = TurnController::new(&[device]);

        server.send_notification(
            "keyTriggered",
            json!({ "deviceId": "dev-42", "identifier": "beckon-mic", "action": "press" }),
        );
        let limit = Instant::now() + Duration::from_secs(2);
        while emitter.snapshot().is_empty() {
            assert!(Instant::now() < limit);
            let b = poll_batch_now(&mut display);
            if !b.batch.events.is_empty() {
                let now = Instant::now();
                let _ = turns.service(
                    &mut switches,
                    vec![b],
                    InputPollBudget {
                        deadline: now + Duration::from_millis(50),
                        max_raw_frames: 128,
                    },
                    now,
                    false,
                );
            } else {
                thread::sleep(Duration::from_millis(5));
            }
        }
        // Trigger a lighting update that hits -32017.
        feedback.insert(
            mic_addr,
            Treatment {
                color: Rgb {
                    red: 255,
                    green: 0,
                    blue: 0,
                },
                brightness: 1.0,
                motion: crate::render::Motion::Steady,
            },
        );
        let _ = display.publish_feedback(&plan, &feedback);
        let limit = Instant::now() + Duration::from_secs(2);
        while server.lighting_rpcs().len() <= rpcs_before_rate_limit {
            assert!(Instant::now() < limit);
            thread::sleep(Duration::from_millis(10));
        }
        // Give actor time to process the -32017 response.
        thread::sleep(Duration::from_millis(50));
        let b = poll_batch_now(&mut display);
        assert!(
            b.batch.events.is_empty(),
            "rate-limit error must not emit Reset or drop key events: {:?}",
            b.batch.events
        );
        assert_eq!(
            emitter.snapshot().len(),
            1,
            "held chord must remain held after lighting rate-limit error"
        );
        assert_eq!(display.diagnostics().connectivity, Connectivity::Connected);

        display.stop_transport();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn ignores_wrong_device_wrong_serial_click_and_unknown_identifier() {
        let dir = temp_dir("filtering");
        let creds_path = dir.join("creds.json");
        save_credentials(
            &creds_path,
            &Credentials {
                application_id: "app-1".into(),
                token: "tok-secret".into(),
            },
        )
        .unwrap();

        // 1. Wrong serialNumber -> stays Disconnected and ignores all keyTriggered events.
        let wrong_server = FakeWsServer::start(FakeServerBehavior::simple(vec![(
            "dev-99".into(),
            "WRONG-SERIAL".into(),
        )]));
        let wrong_dev = make_device_config(wrong_server.port, "EXPECTED-SERIAL", &creds_path);
        let mut wrong_display = InputKitDisplay::new(wrong_dev).unwrap();
        wrong_display.start_transport().unwrap();
        thread::sleep(Duration::from_millis(100));
        wrong_server.send_notification(
            "keyTriggered",
            json!({ "deviceId": "dev-99", "identifier": "beckon-mic", "action": "press" }),
        );
        thread::sleep(Duration::from_millis(80));
        assert_ne!(
            wrong_display.diagnostics().connectivity,
            Connectivity::Connected
        );
        assert!(wrong_display.poll_input().unwrap().is_empty());
        wrong_display.stop_transport();
        drop(wrong_display);
        drop(wrong_server);

        // 2. Verified device ignores wrong deviceId, "click" action, and unconfigured identifier.
        let server = FakeWsServer::start(FakeServerBehavior::simple(vec![(
            "dev-42".into(),
            "CM2-SERIAL-001".into(),
        )]));
        let device = make_device_config(server.port, "CM2-SERIAL-001", &creds_path);
        let mut display = InputKitDisplay::new(device).unwrap();
        display.start_transport().unwrap();
        wait_connected(&display);

        server.send_notification(
            "keyTriggered",
            json!({ "deviceId": "other-dev", "identifier": "beckon-mic", "action": "press" }),
        );
        server.send_notification(
            "keyTriggered",
            json!({ "deviceId": "dev-42", "identifier": "beckon-mic", "action": "click" }),
        );
        server.send_notification(
            "keyTriggered",
            json!({ "deviceId": "dev-42", "identifier": "unconfigured-key", "action": "press" }),
        );
        // Followed by one valid event as a fence.
        server.send_notification(
            "keyTriggered",
            json!({ "deviceId": "dev-42", "identifier": "beckon-mic", "action": "press" }),
        );

        let limit = Instant::now() + Duration::from_secs(2);
        let mut events = Vec::new();
        while events.is_empty() && Instant::now() < limit {
            events = display.poll_input().unwrap();
            if events.is_empty() {
                thread::sleep(Duration::from_millis(10));
            }
        }
        assert_eq!(
            events,
            vec![DeviceEvent::Key {
                address: "creator-micro:beckon-mic".to_string().try_into().unwrap(),
                pressed: true,
            }]
        );

        // deviceInfoChanged with mismatched serial emits Reset and disconnects.
        server.send_notification(
            "deviceInfoChanged",
            json!({ "deviceId": "dev-42", "serialNumber": "SPOOFED-SERIAL" }),
        );
        let limit = Instant::now() + Duration::from_secs(2);
        let mut reset_seen = false;
        while !reset_seen && Instant::now() < limit {
            let evs = display.poll_input().unwrap();
            if evs.contains(&DeviceEvent::Reset {
                device: "creator-micro".into(),
            }) {
                reset_seen = true;
            } else {
                thread::sleep(Duration::from_millis(10));
            }
        }
        assert!(reset_seen);
        assert_eq!(
            display.diagnostics().connectivity,
            Connectivity::Disconnected
        );

        display.stop_transport();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn pair_saves_0600_credentials_without_leaking_token() {
        let dir = temp_dir("pair");
        let creds_path = dir.join("nested/inputkit-credentials.json");
        let server = FakeWsServer::start(FakeServerBehavior {
            devices: vec![],
            auth_ok: true,
            pair_response: Some(("beckon-app-id".into(), "very-secret-token".into())),
            device_info_errors: BTreeMap::new(),
            on_get_device_info_notify: None,
        });

        let app_id = pair("127.0.0.1", server.port, "Beckon", &creds_path).unwrap();
        assert_eq!(app_id, "beckon-app-id");

        let meta = std::fs::metadata(&creds_path).unwrap();
        assert_eq!(meta.permissions().mode() & 0o777, 0o600);

        let loaded = load_credentials(&creds_path).unwrap();
        assert_eq!(loaded.application_id, "beckon-app-id");
        assert_eq!(loaded.token, "very-secret-token");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn daemon_never_calls_request_authorization_when_credentials_missing() {
        let dir = temp_dir("no-auto-pair");
        let missing_creds = dir.join("does-not-exist.json");
        let server = FakeWsServer::start(FakeServerBehavior {
            devices: vec![("dev-42".into(), "CM2-SERIAL-001".into())],
            auth_ok: true,
            pair_response: Some(("app-id".into(), "tok".into())),
            device_info_errors: BTreeMap::new(),
            on_get_device_info_notify: None,
        });

        let device = make_device_config(server.port, "CM2-SERIAL-001", &missing_creds);
        let mut display = InputKitDisplay::new(device).unwrap();
        display.start_transport().unwrap();
        thread::sleep(Duration::from_millis(120));

        assert_eq!(
            display.diagnostics().connectivity,
            Connectivity::Disconnected
        );
        assert!(
            server.recorded.lock().unwrap().is_empty(),
            "daemon must never connect or call requestAuthorization without credentials"
        );
        assert!(!missing_creds.exists());

        display.stop_transport();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn config_validation_rejects_bad_host_missing_serial_and_invalid_identifier() {
        let base = |opts: &str, member: &str| {
            let toml_text = format!(
                r#"
adapter = "inputkit"
[options]
{opts}
[keys.k1]
members = ["pad:{member}"]
binding = "key1"
"#
            );
            let def: DeviceFile = toml::from_str(&toml_text).unwrap();
            let dev = DeviceConfig {
                id: "pad".into(),
                path: PathBuf::from("pad.toml"),
                definition: def,
            };
            dev.validate(&["key1".into()]).unwrap();
            validate_device(&dev)
        };

        // Valid baseline
        assert!(base("serial = \"ABC123\"", "beckon-key1").is_ok());
        assert!(base("serial = \"ABC123\"\nhost = \"localhost\"", "beckon-key1").is_ok());
        assert!(base("serial = \"ABC123\"\nhost = \"::1\"", "beckon-key1").is_ok());

        // Missing or empty serial
        assert!(base("", "beckon-key1").is_err());
        assert!(base("serial = \"\"", "beckon-key1").is_err());
        assert!(base("serial = \"   \"", "beckon-key1").is_err());

        // Non-localhost host
        assert!(base("serial = \"ABC123\"\nhost = \"192.168.1.5\"", "beckon-key1").is_err());
        assert!(base("serial = \"ABC123\"\nhost = \"0.0.0.0\"", "beckon-key1").is_err());
        assert!(base("serial = \"ABC123\"\nhost = \"example.com\"", "beckon-key1").is_err());

        // Port 0
        assert!(base("serial = \"ABC123\"\nport = 0", "beckon-key1").is_err());

        // Identifier > 128 chars or containing control char
        let too_long = "a".repeat(129);
        assert!(base("serial = \"ABC123\"", &too_long).is_err());
        assert!(validate_identifier("").is_err());
        assert!(validate_identifier("bad\x07bell").is_err());
        assert!(validate_identifier(&"a".repeat(128)).is_ok());

        // DisplaySet::from_config registers inputkit
        let mut config: crate::config::Config =
            toml::from_str(include_str!("../templates/config.toml")).unwrap();
        config.bindings = vec!["key1".into()];
        let dir = temp_dir("from-config");
        let device = make_device_config(19147, "CM2-001", &dir.join("creds.json"));
        config.devices.push(device);
        config.validate().unwrap();
        let set = DisplaySet::from_config(&config).unwrap();
        assert!(set.diagnostics().contains_key("creator-micro"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn verify_candidates_skips_rpc_error_on_unrelated_device() {
        let dir = temp_dir("m1-skip-rpc-err");
        let creds_path = dir.join("creds.json");
        save_credentials(
            &creds_path,
            &Credentials {
                application_id: "app-1".into(),
                token: "tok-secret".into(),
            },
        )
        .unwrap();

        let mut errors = BTreeMap::new();
        errors.insert("dev-bad".into(), (-32004, "device not found".into()));
        let server = FakeWsServer::start(FakeServerBehavior {
            devices: vec![
                ("dev-bad".into(), "OTHER".into()),
                ("dev-good".into(), "CM2-SERIAL-002".into()),
            ],
            auth_ok: true,
            pair_response: None,
            device_info_errors: errors,
            on_get_device_info_notify: None,
        });

        let device = make_device_config(server.port, "CM2-SERIAL-002", &creds_path);
        let mut display = InputKitDisplay::new(device).unwrap();
        display.start_transport().unwrap();
        wait_connected(&display);

        // Events from dev-good are accepted.
        server.send_notification(
            "keyTriggered",
            json!({ "deviceId": "dev-good", "identifier": "beckon-mic", "action": "press" }),
        );
        let limit = Instant::now() + Duration::from_secs(2);
        let mut events = Vec::new();
        while events.is_empty() && Instant::now() < limit {
            events = display.poll_input().unwrap();
            if events.is_empty() {
                thread::sleep(Duration::from_millis(10));
            }
        }
        assert_eq!(
            events,
            vec![DeviceEvent::Key {
                address: "creator-micro:beckon-mic".to_string().try_into().unwrap(),
                pressed: true,
            }]
        );

        display.stop_transport();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn call_rpc_buffers_notifications_arriving_during_get_device_info() {
        let dir = temp_dir("m2-buffer-notif");
        let creds_path = dir.join("creds.json");
        save_credentials(
            &creds_path,
            &Credentials {
                application_id: "app-1".into(),
                token: "tok-secret".into(),
            },
        )
        .unwrap();

        // While getDeviceInfo for dev-42 is in flight, server sends devicesUpdated omitting dev-42.
        // Without buffering, that notification would be dropped and the actor would stay Connected.
        let server = FakeWsServer::start(FakeServerBehavior {
            devices: vec![("dev-42".into(), "CM2-SERIAL-001".into())],
            auth_ok: true,
            pair_response: None,
            device_info_errors: BTreeMap::new(),
            on_get_device_info_notify: Some(json!({
                "jsonrpc": "2.0",
                "method": "devicesUpdated",
                "params": { "devices": [] }
            })),
        });

        let device = make_device_config(server.port, "CM2-SERIAL-001", &creds_path);
        let mut display = InputKitDisplay::new(device).unwrap();
        display.start_transport().unwrap();

        let limit = Instant::now() + Duration::from_secs(2);
        let mut reset_seen = false;
        while !reset_seen && Instant::now() < limit {
            let evs = display.poll_input().unwrap();
            if evs.contains(&DeviceEvent::Reset {
                device: "creator-micro".into(),
            }) {
                reset_seen = true;
            } else {
                thread::sleep(Duration::from_millis(10));
            }
        }
        assert!(
            reset_seen,
            "buffered devicesUpdated notification during getDeviceInfo must emit Reset"
        );
        assert_eq!(
            display.diagnostics().connectivity,
            Connectivity::Disconnected
        );

        display.stop_transport();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn reconnect_clears_stale_hardware_override_with_effect_6() {
        let dir = temp_dir("m3-reconnect-clear");
        let creds_path = dir.join("creds.json");
        save_credentials(
            &creds_path,
            &Credentials {
                application_id: "app-1".into(),
                token: "tok-secret".into(),
            },
        )
        .unwrap();

        let server = FakeWsServer::start(FakeServerBehavior::simple(vec![(
            "dev-42".into(),
            "CM2-SERIAL-001".into(),
        )]));

        let device = make_device_config(server.port, "CM2-SERIAL-001", &creds_path);
        let mut display = InputKitDisplay::new(device).unwrap();
        display.start_transport().unwrap();
        wait_connected(&display);

        // Wait for at least one initial dark/off clear (effect: 1, color: 0, brightness: 0.0) on connect.
        let is_clear =
            |r: &serde_json::Value| r["effect"] == 1 && r["color"] == 0 && r["brightness"] == 0.0;
        let limit = Instant::now() + Duration::from_secs(2);
        while !server.lighting_rpcs().iter().any(|r| is_clear(&r.params)) {
            assert!(Instant::now() < limit);
            thread::sleep(Duration::from_millis(10));
        }

        // Disconnect and reconnect while desired remains Clear; must send dark/off clear again.
        let before = server.lighting_rpcs().len();
        server.close_connection();
        let limit = Instant::now() + Duration::from_secs(3);
        while server.lighting_rpcs().len() <= before {
            assert!(
                Instant::now() < limit,
                "expected clear sweep after reconnect"
            );
            thread::sleep(Duration::from_millis(15));
        }
        let after = server.lighting_rpcs();
        assert!(
            after[before..].iter().any(|r| is_clear(&r.params)),
            "post-reconnect lighting must clear stale hardware overrides to dark/off"
        );
        assert!(
            after.iter().all(|r| r.params["effect"] != 0),
            "effect: 0 must never be sent"
        );

        display.stop_transport();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn device_info_changed_with_missing_serial_resets_and_disconnects() {
        let dir = temp_dir("l1-missing-serial");
        let creds_path = dir.join("creds.json");
        save_credentials(
            &creds_path,
            &Credentials {
                application_id: "app-1".into(),
                token: "tok-secret".into(),
            },
        )
        .unwrap();

        let server = FakeWsServer::start(FakeServerBehavior::simple(vec![(
            "dev-42".into(),
            "CM2-SERIAL-001".into(),
        )]));

        let device = make_device_config(server.port, "CM2-SERIAL-001", &creds_path);
        let mut display = InputKitDisplay::new(device).unwrap();
        display.start_transport().unwrap();
        wait_connected(&display);

        // Missing serialNumber for verified device must fail closed with Reset + Disconnected.
        server.send_notification("deviceInfoChanged", json!({ "deviceId": "dev-42" }));
        let limit = Instant::now() + Duration::from_secs(2);
        let mut reset_seen = false;
        while !reset_seen && Instant::now() < limit {
            let evs = display.poll_input().unwrap();
            if evs.contains(&DeviceEvent::Reset {
                device: "creator-micro".into(),
            }) {
                reset_seen = true;
            } else {
                thread::sleep(Duration::from_millis(10));
            }
        }
        assert!(reset_seen);
        assert_eq!(
            display.diagnostics().connectivity,
            Connectivity::Disconnected
        );

        display.stop_transport();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn wide_cap_two_switch_hold_and_disconnect_reset() {
        let dir = temp_dir("wide-cap");
        let creds_path = dir.join("creds.json");
        save_credentials(
            &creds_path,
            &Credentials {
                application_id: "app-1".into(),
                token: "tok-secret".into(),
            },
        )
        .unwrap();

        let server = FakeWsServer::start(FakeServerBehavior::simple(vec![(
            "dev-42".into(),
            "CM2-SERIAL-001".into(),
        )]));

        let toml_text = format!(
            r##"
adapter = "inputkit"

[options]
serial = "CM2-SERIAL-001"
host = "127.0.0.1"
port = {}
credentials = "{}"

[actions.dictate]
kind = "chord"
keys = ["ctrl", "opt", "d"]
mode = "hold"

[keys.mic]
members = ["creator-micro:mic-l", "creator-micro:mic-r"]
action = "dictate"
effects = "recording"

[effects.recording.held]
color = "#FF0000"
brightness = 1.0
motion = "steady"
"##,
            server.port,
            creds_path.display()
        );
        let definition: DeviceFile = toml::from_str(&toml_text).unwrap();
        let device = DeviceConfig {
            id: "creator-micro".into(),
            path: PathBuf::from("creator-micro.toml"),
            definition,
        };
        device.validate(&[]).unwrap();
        validate_device(&device).unwrap();

        let mut display = InputKitDisplay::new(device.clone()).unwrap();
        display.start_transport().unwrap();
        wait_connected(&display);

        let emitter = RecordingEmitter::default();
        let mut switches = Switches::new(&[device.clone()], emitter.clone()).unwrap();
        let mut turns = TurnController::new(&[device]);
        let plan = crate::render::render(&DisplayConfig::default(), &[]).unwrap();
        let expect_light = |display: &mut InputKitDisplay,
                            switches: &Switches<RecordingEmitter>,
                            from: usize,
                            color: u32| {
            display
                .publish_feedback(&plan, &switches.treatments())
                .unwrap();
            let deadline = Instant::now() + Duration::from_secs(2);
            loop {
                let calls = server.lighting_rpcs();
                if let Some(call) = calls.iter().skip(from).find(|r| r.params["color"] == color) {
                    assert_eq!(call.params["identifier"], "^(mic-l|mic-r)$");
                    assert_eq!(call.params["isRegex"], true);
                    assert_eq!(
                        call.params["brightness"],
                        if color == 0 { 0.0 } else { 1.0 }
                    );
                    return calls.len();
                }
                assert!(
                    Instant::now() < deadline,
                    "timed out waiting for grouped lighting"
                );
                thread::sleep(Duration::from_millis(5));
            }
        };

        let drain_into_turns = |display: &mut InputKitDisplay,
                                switches: &mut Switches<RecordingEmitter>,
                                turns: &mut TurnController,
                                expect_event: bool| {
            let limit = Instant::now() + Duration::from_secs(2);
            loop {
                let b = poll_batch_now(display);
                if !b.batch.events.is_empty() {
                    let now = Instant::now();
                    let _ = turns.service(
                        switches,
                        vec![b],
                        InputPollBudget {
                            deadline: now + Duration::from_millis(50),
                            max_raw_frames: 128,
                        },
                        now,
                        false,
                    );
                    return;
                }
                if !expect_event {
                    return;
                }
                assert!(Instant::now() < limit, "timed out waiting for event");
                thread::sleep(Duration::from_millis(5));
            }
        };

        // Press L -> down (1 event).
        server.send_notification(
            "keyTriggered",
            json!({ "deviceId": "dev-42", "identifier": "mic-l", "action": "press" }),
        );
        drain_into_turns(&mut display, &mut switches, &mut turns, true);
        assert_eq!(emitter.snapshot().len(), 1);
        assert!(emitter.snapshot()[0].1);
        let red_seen = expect_light(&mut display, &switches, 0, 0xFF0000);

        // Press R -> still down (still 1 event).
        server.send_notification(
            "keyTriggered",
            json!({ "deviceId": "dev-42", "identifier": "mic-r", "action": "press" }),
        );
        drain_into_turns(&mut display, &mut switches, &mut turns, true);
        assert_eq!(emitter.snapshot().len(), 1);

        // Release L -> stays down because R is still held (still 1 event).
        server.send_notification(
            "keyTriggered",
            json!({ "deviceId": "dev-42", "identifier": "mic-l", "action": "release" }),
        );
        drain_into_turns(&mut display, &mut switches, &mut turns, true);
        assert_eq!(emitter.snapshot().len(), 1);

        // Release R -> single up (2 events: down, up).
        server.send_notification(
            "keyTriggered",
            json!({ "deviceId": "dev-42", "identifier": "mic-r", "action": "release" }),
        );
        drain_into_turns(&mut display, &mut switches, &mut turns, true);
        assert_eq!(emitter.snapshot().len(), 2);
        assert!(!emitter.snapshot()[1].1);
        expect_light(&mut display, &switches, red_seen, 0);

        // Press L -> down (3 events), then disconnect -> Reset -> single up (4 events).
        server.send_notification(
            "keyTriggered",
            json!({ "deviceId": "dev-42", "identifier": "mic-l", "action": "press" }),
        );
        drain_into_turns(&mut display, &mut switches, &mut turns, true);
        assert_eq!(emitter.snapshot().len(), 3);
        assert!(emitter.snapshot()[2].1);

        server.close_connection();
        drain_into_turns(&mut display, &mut switches, &mut turns, true);
        assert_eq!(emitter.snapshot().len(), 4);
        assert!(!emitter.snapshot()[3].1);

        display.stop_transport();
        let _ = std::fs::remove_dir_all(&dir);
    }
}
