//! InputKit 0.4.0 JSON-RPC 2.0 wire protocol helpers, lighting encoding, and
//! `0600` credential persistence.

use std::{
    env, fmt,
    fs::{self, OpenOptions},
    io::Write,
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
};

use anyhow::{Context, Result, anyhow, bail};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::{
    device::Treatment,
    render::{Motion, Rgb},
};

/// AIDEV-NOTE: Live-hardware finding on Creator Micro 2 firmware `0.7.0-rc.16`:
/// `effect: 0` is rejected with `Unsupported device lighting effect`.
/// Always use `effect: 6` to clear/turn off a key override, `1` for steady/solid,
/// and `4` for breathe.
pub const EFFECT_SOLID: u8 = 1;
pub const EFFECT_BREATHE: u8 = 4;
pub const EFFECT_CLEAR: u8 = 6;

pub const DEFAULT_BREATHE_SPEED: u8 = 50;

/// InputKit rate-limit JSON-RPC error code (40/10s BLE, 60/10s USB).
pub const RPC_ERR_RATE_LIMIT: i64 = -32017;

/// Stored InputKit authorization credentials.
#[derive(Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Credentials {
    pub application_id: String,
    pub token: String,
}

impl fmt::Debug for Credentials {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Credentials")
            .field("application_id", &self.application_id)
            .field("token", &"[REDACTED]")
            .finish()
    }
}

pub fn default_credentials_path() -> PathBuf {
    env::var_os("XDG_STATE_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .or_else(|| env::var_os("HOME").map(|home| PathBuf::from(home).join(".local/state")))
        .unwrap_or_else(env::temp_dir)
        .join("beckon/inputkit-credentials.json")
}

pub fn load_credentials(path: &Path) -> Result<Credentials> {
    let text = fs::read_to_string(path)
        .with_context(|| format!("read InputKit credentials at {}", path.display()))?;
    let creds: Credentials = serde_json::from_str(&text)
        .with_context(|| format!("parse InputKit credentials at {}", path.display()))?;
    if creds.application_id.trim().is_empty() || creds.token.trim().is_empty() {
        bail!(
            "InputKit credentials at {} have empty applicationId or token",
            path.display()
        );
    }
    Ok(creds)
}

/// Atomically writes credentials JSON with `0600` permissions.
pub fn save_credentials(path: &Path, creds: &Credentials) -> Result<()> {
    if creds.application_id.trim().is_empty() || creds.token.trim().is_empty() {
        bail!("refusing to save InputKit credentials with empty applicationId or token");
    }
    let parent = path
        .parent()
        .ok_or_else(|| anyhow!("credentials path {} has no parent", path.display()))?;
    if !parent.exists() {
        fs::create_dir_all(parent)
            .with_context(|| format!("create directory {}", parent.display()))?;
        let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
    }

    let bytes = serde_json::to_vec_pretty(creds).context("serialize InputKit credentials")?;
    let tmp = parent.join(format!(".inputkit-credentials.{}.tmp", std::process::id()));
    let mut file = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&tmp)
        .with_context(|| format!("create temporary credentials file {}", tmp.display()))?;
    file.write_all(&bytes)
        .with_context(|| format!("write temporary credentials file {}", tmp.display()))?;
    file.write_all(b"\n")?;
    file.sync_all()?;
    drop(file);
    fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600))
        .with_context(|| format!("chmod 0600 {}", tmp.display()))?;
    fs::rename(&tmp, path).with_context(|| format!("install credentials at {}", path.display()))?;
    Ok(())
}

/// Desired per-key lighting state in InputKit's verified effect vocabulary.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum KeyLight {
    /// Clears any per-key override using `effect: 6` (never `effect: 0`).
    Clear,
    Active {
        effect: u8,
        color: Rgb,
        brightness: u8,
        speed: Option<u8>,
    },
}

impl KeyLight {
    pub fn from_treatment(treatment: Option<Treatment>) -> Self {
        let Some(treatment) = treatment else {
            return Self::Clear;
        };
        if treatment.brightness <= 0.0 || !treatment.brightness.is_finite() {
            return Self::Clear;
        }
        let brightness = (treatment.brightness.clamp(0.0, 1.0) * 100.0)
            .round()
            .clamp(1.0, 100.0) as u8;
        let (effect, speed) = match treatment.motion {
            Motion::Steady => (EFFECT_SOLID, None),
            Motion::Breathe | Motion::Pulse | Motion::Flicker => {
                (EFFECT_BREATHE, Some(DEFAULT_BREATHE_SPEED))
            }
        };
        Self::Active {
            effect,
            color: treatment.color,
            brightness,
            speed,
        }
    }
}

pub fn request_json(id: u64, method: &str, params: Option<Value>) -> Result<String> {
    let payload = match params {
        Some(params) => json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params,
        }),
        None => json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
        }),
    };
    serde_json::to_string(&payload).context("serialize JSON-RPC request")
}

pub fn authenticate_params(creds: &Credentials) -> Value {
    json!({
        "applicationId": creds.application_id,
        "token": creds.token,
    })
}

pub fn request_authorization_params(application_name: &str) -> Value {
    json!({
        "applicationName": application_name,
    })
}

fn device_id_to_json(device_id: &str) -> Value {
    if let Ok(n) = device_id.parse::<u64>() {
        json!(n)
    } else {
        json!(device_id)
    }
}

fn value_to_device_id(value: &Value) -> Option<String> {
    if let Some(n) = value.as_u64() {
        Some(n.to_string())
    } else {
        value.as_str().map(str::to_owned)
    }
}

pub fn get_device_info_params(device_id: &str) -> Value {
    json!({
        "deviceId": device_id_to_json(device_id),
    })
}

pub fn set_key_lighting_params(
    device_id: &str,
    identifier: &str,
    is_regex: bool,
    light: KeyLight,
) -> Value {
    match light {
        // AIDEV-NOTE: Creator Micro 2 firmware 0.7.0-rc.16 rejects effect: 0 and
        // renders effect: 6 as a breathing/default state rather than dark/off.
        // Solid black at zero brightness turns the key LED completely off.
        KeyLight::Clear => json!({
            "deviceId": device_id_to_json(device_id),
            "identifier": identifier,
            "isRegex": is_regex,
            "effect": EFFECT_SOLID,
            "color": 0,
            "brightness": 0.0,
        }),
        KeyLight::Active {
            effect,
            color,
            brightness,
            speed,
        } => {
            let rgb: u32 =
                ((color.red as u32) << 16) | ((color.green as u32) << 8) | (color.blue as u32);
            let mut map = serde_json::Map::new();
            map.insert("deviceId".into(), device_id_to_json(device_id));
            map.insert("identifier".into(), json!(identifier));
            map.insert("isRegex".into(), json!(is_regex));
            map.insert("effect".into(), json!(effect));
            map.insert("color".into(), json!(rgb));
            map.insert("brightness".into(), json!(f64::from(brightness) / 100.0));
            if let Some(speed) = speed {
                map.insert("speed".into(), json!(f64::from(speed) / 100.0));
            }
            Value::Object(map)
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RpcError {
    pub code: i64,
    pub message: String,
}

impl fmt::Display for RpcError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "JSON-RPC error {}: {}", self.code, self.message)
    }
}

impl std::error::Error for RpcError {}

#[derive(Debug)]
pub enum IncomingMessage {
    Response {
        id: u64,
        result: std::result::Result<Value, RpcError>,
    },
    Notification {
        method: String,
        params: Value,
    },
}

pub fn parse_incoming(text: &str) -> Result<IncomingMessage> {
    let value: Value = serde_json::from_str(text).context("parse JSON-RPC message")?;
    let obj = value
        .as_object()
        .ok_or_else(|| anyhow!("JSON-RPC message must be an object"))?;

    if let Some(id_val) = obj.get("id")
        && !id_val.is_null()
    {
        let id = id_val
            .as_u64()
            .ok_or_else(|| anyhow!("JSON-RPC response id must be an unsigned integer"))?;
        if let Some(err) = obj.get("error") {
            let code = err.get("code").and_then(Value::as_i64).unwrap_or(-32000);
            let message = err
                .get("message")
                .and_then(Value::as_str)
                .unwrap_or("unknown RPC error")
                .to_owned();
            return Ok(IncomingMessage::Response {
                id,
                result: Err(RpcError { code, message }),
            });
        }
        let result = obj.get("result").cloned().unwrap_or(Value::Null);
        return Ok(IncomingMessage::Response {
            id,
            result: Ok(result),
        });
    }

    if let Some(method) = obj.get("method").and_then(Value::as_str) {
        let params = obj.get("params").cloned().unwrap_or(Value::Null);
        return Ok(IncomingMessage::Notification {
            method: method.to_owned(),
            params,
        });
    }

    bail!("JSON-RPC message has neither id nor method")
}

#[derive(Debug, PartialEq, Eq)]
pub enum Notification {
    KeyTriggered {
        device_id: String,
        identifier: String,
        action: String,
    },
    DevicesUpdated {
        device_ids: Vec<String>,
    },
    DeviceInfoChanged {
        device_id: Option<String>,
        serial_number: Option<String>,
    },
    Other(String),
}

pub fn parse_notification(method: &str, params: &Value) -> Notification {
    match method {
        "keyTriggered" => {
            let device_id = params
                .get("deviceId")
                .and_then(value_to_device_id)
                .unwrap_or_default();
            let identifier = params
                .get("identifier")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_owned();
            let action = params
                .get("action")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_owned();
            Notification::KeyTriggered {
                device_id,
                identifier,
                action,
            }
        }
        "devicesUpdated" => Notification::DevicesUpdated {
            device_ids: parse_device_ids(params),
        },
        "deviceInfoChanged" => {
            let device_id = params
                .get("deviceId")
                .and_then(value_to_device_id)
                .or_else(|| {
                    params
                        .get("device")
                        .and_then(|d| d.get("deviceId").or_else(|| d.get("id")))
                        .and_then(value_to_device_id)
                });
            let serial_number = parse_serial_number(params);
            Notification::DeviceInfoChanged {
                device_id,
                serial_number,
            }
        }
        other => Notification::Other(other.to_owned()),
    }
}

/// Extracts device IDs from either `{ "devices": [...] }` or `[...]`.
pub fn parse_device_ids(value: &Value) -> Vec<String> {
    let list = value
        .get("devices")
        .and_then(Value::as_array)
        .or_else(|| value.as_array());
    let Some(items) = list else {
        return Vec::new();
    };
    items
        .iter()
        .filter_map(|item| {
            value_to_device_id(item)
                .or_else(|| item.get("deviceId").and_then(value_to_device_id))
                .or_else(|| item.get("id").and_then(value_to_device_id))
        })
        .collect()
}

/// Extracts `serialNumber` from `{ "serialNumber": ... }`, `{ "deviceInfo": { ... } }`, or `{ "device": { ... } }`.
pub fn parse_serial_number(value: &Value) -> Option<String> {
    value
        .get("serialNumber")
        .and_then(Value::as_str)
        .or_else(|| {
            value
                .get("deviceInfo")
                .and_then(|d| d.get("serialNumber"))
                .and_then(Value::as_str)
        })
        .or_else(|| {
            value
                .get("device")
                .and_then(|d| d.get("serialNumber"))
                .and_then(Value::as_str)
        })
        .map(str::to_owned)
}

pub fn parse_auth_result(value: &Value) -> Result<Credentials> {
    let application_id = value
        .get("applicationId")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| anyhow!("requestAuthorization response missing applicationId"))?
        .to_owned();
    let token = value
        .get("token")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| anyhow!("requestAuthorization response missing token"))?
        .to_owned();
    Ok(Credentials {
        application_id,
        token,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn key_light_never_emits_effect_zero() {
        let clear = set_key_lighting_params("dev-1", "beckon-mic", false, KeyLight::Clear);
        assert_eq!(clear["effect"], EFFECT_SOLID);
        assert_eq!(clear["isRegex"], false);
        assert_eq!(clear["color"], 0);
        assert_eq!(clear["brightness"], 0.0);

        let zero_brightness = KeyLight::from_treatment(Some(Treatment {
            color: Rgb {
                red: 255,
                green: 0,
                blue: 0,
            },
            brightness: 0.0,
            motion: Motion::Steady,
        }));
        assert_eq!(zero_brightness, KeyLight::Clear);

        let steady = KeyLight::from_treatment(Some(Treatment {
            color: Rgb {
                red: 255,
                green: 0,
                blue: 0,
            },
            brightness: 1.0,
            motion: Motion::Steady,
        }));
        let steady_json = set_key_lighting_params("1", "beckon-mic", false, steady);
        assert_eq!(steady_json["deviceId"], 1);
        assert_eq!(steady_json["effect"], EFFECT_SOLID);
        assert_eq!(steady_json["color"], 0xFF0000);
        assert_eq!(steady_json["brightness"], 1.0);
        assert_eq!(steady_json["isRegex"], false);

        let breathe = KeyLight::from_treatment(Some(Treatment {
            color: Rgb {
                red: 0,
                green: 128,
                blue: 255,
            },
            brightness: 0.5,
            motion: Motion::Breathe,
        }));
        let breathe_json = set_key_lighting_params("dev-1", "beckon-key1", false, breathe);
        assert_eq!(breathe_json["effect"], EFFECT_BREATHE);
        assert_eq!(breathe_json["color"], 0x0080FF);
        assert_eq!(breathe_json["brightness"], 0.5);
        assert_eq!(breathe_json["speed"], 0.5);
    }

    #[test]
    fn credentials_debug_redacts_token() {
        let creds = Credentials {
            application_id: "app-123".into(),
            token: "super-secret-token".into(),
        };
        let rendered = format!("{creds:?}");
        assert!(rendered.contains("app-123"));
        assert!(!rendered.contains("super-secret-token"));
        assert!(rendered.contains("REDACTED"));
    }
}
