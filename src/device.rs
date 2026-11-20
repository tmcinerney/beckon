//! Device files contain their controls, actions and feedback together. References
//! are resolved after parsing; filename order has no semantic meaning.
use std::{
    collections::BTreeMap,
    fs,
    path::{Path, PathBuf},
};

use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};

use crate::render::{Motion, Rgb};

/// Core only understands the device prefix. The adapter owns the address grammar.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Deserialize, Serialize)]
#[serde(try_from = "String", into = "String")]
pub struct Address {
    pub device: String,
    pub address: String,
}

impl TryFrom<String> for Address {
    type Error = String;
    fn try_from(text: String) -> std::result::Result<Self, Self::Error> {
        let (device, address) = text.split_once(':').ok_or("expected device:address")?;
        if !valid_id(device) || address.is_empty() || address.chars().any(char::is_whitespace) {
            return Err(format!("invalid device:address {text:?}"));
        }
        Ok(Self {
            device: device.into(),
            address: address.into(),
        })
    }
}

impl From<Address> for String {
    fn from(address: Address) -> Self {
        format!("{}:{}", address.device, address.address)
    }
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "kebab-case")]
pub enum Mode {
    Hold,
    Toggle,
    TapHold,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "kebab-case", deny_unknown_fields)]
pub enum Action {
    Chord {
        keys: Vec<String>,
        mode: Mode,
        /// Required for tap-hold, forbidden for the other modes. No hidden threshold.
        tap_ms: Option<u64>,
        /// Optional, Hold-only: bounded preservation of already-owned output across a
        /// soft transport-timing gap, measured from the last pre-gap observation.
        /// Absent = existing 50 ms cleanup. Applies to every key using this action.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        hold_grace_ms: Option<u64>,
    },
    TapHoldChords {
        tap_keys: Vec<String>,
        hold_keys: Vec<String>,
        hold_ms: u64,
    },
}

impl Action {
    pub fn validate(&self) -> Result<()> {
        for keys in self.output_chords() {
            crate::chord::Chord::parse(keys)?;
        }
        match self {
            Self::TapHoldChords { hold_ms, .. } => validate_duration(*hold_ms, "hold_ms"),
            Self::Chord {
                mode,
                tap_ms,
                hold_grace_ms,
                ..
            } => {
                match (mode, tap_ms) {
                    (Mode::TapHold, Some(ms)) if *ms > 0 => {}
                    (Mode::TapHold, _) => bail!("tap-hold requires an explicit positive tap_ms"),
                    (_, None) => {}
                    _ => bail!("tap_ms is only valid for tap-hold"),
                }
                match (mode, hold_grace_ms) {
                    (_, None) => Ok(()),
                    (Mode::Hold, Some(ms)) if HOLD_GRACE_MS.contains(ms) => Ok(()),
                    (Mode::Hold, Some(_)) => bail!(
                        "hold_grace_ms must be between {} and {} (omit it to disable)",
                        HOLD_GRACE_MS.start(),
                        HOLD_GRACE_MS.end()
                    ),
                    _ => bail!("hold_grace_ms is only valid for mode = \"hold\""),
                }
            }
        }
    }

    pub fn output_chords(&self) -> impl Iterator<Item = &[String]> {
        let (first, second): (&[String], Option<&[String]>) = match self {
            Self::Chord { keys, .. } => (keys, None),
            Self::TapHoldChords {
                tap_keys,
                hold_keys,
                ..
            } => (tap_keys, Some(hold_keys)),
        };
        [Some(first), second].into_iter().flatten()
    }
}

/// AIDEV-NOTE: reviewed bound. <=50 equals the existing loss policy (no effect); 250 caps
/// the extra observable-uncertainty window (sustained-mic-configurable-grace-plan-review).
/// Raising the ceiling needs a new review: it lengthens a stuck chord after a dropped up.
pub const HOLD_GRACE_MS: std::ops::RangeInclusive<u64> = 51..=250;

fn validate_duration(ms: u64, field: &str) -> Result<()> {
    if ms == 0
        || std::time::Instant::now()
            .checked_add(std::time::Duration::from_millis(ms))
            .is_none()
    {
        bail!("{field} requires an explicit positive representable duration");
    }
    Ok(())
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Treatment {
    pub color: Rgb,
    pub brightness: f32,
    pub motion: Motion,
}

impl Treatment {
    pub fn validate(&self) -> Result<()> {
        if !(0.0..=1.0).contains(&self.brightness) {
            bail!("brightness must be between 0 and 1");
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Default, Deserialize, Serialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Effects {
    pub idle: Option<Treatment>,
    pub held: Option<Treatment>,
    pub latched: Option<Treatment>,
    pub pending: Option<Treatment>,
    pub hold_fired: Option<Treatment>,
    pub error: Option<TimedTreatment>,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct TimedTreatment {
    pub treatment: Treatment,
    pub duration_ms: u64,
}

impl Effects {
    pub fn has_extended_states(&self) -> bool {
        self.pending.is_some() || self.hold_fired.is_some() || self.error.is_some()
    }

    pub fn validate(&self) -> Result<()> {
        let treatments = [
            self.idle,
            self.held,
            self.latched,
            self.pending,
            self.hold_fired,
        ];
        if treatments.iter().all(Option::is_none) && self.error.is_none() {
            bail!("define at least one feedback state");
        }
        for treatment in treatments.into_iter().flatten() {
            treatment.validate()?;
        }
        if let Some(error) = self.error {
            error.treatment.validate()?;
            validate_duration(error.duration_ms, "duration_ms")?;
        }
        Ok(())
    }
    /// No treatment means return control to the normal binding/base rendering.
    pub fn for_press(&self, held: bool, latched: bool) -> Option<Treatment> {
        if held {
            self.held
        } else if latched {
            self.latched
        } else {
            self.idle
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Key {
    /// Explicit grouping. Sharing an action reference does NOT join controls.
    pub members: Vec<Address>,
    /// Optional device-independent binding id (declared in the root config).
    pub binding: Option<String>,
    pub action: Option<String>,
    pub effects: Option<String>,
}

/// Adapter-specific options are deserialized and checked by that adapter, never
/// inspected by the switch engine. This also supports third-party adapters.
#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct DeviceFile {
    pub adapter: String,
    #[serde(default)]
    pub options: toml::Table,
    #[serde(default)]
    pub keys: BTreeMap<String, Key>,
    #[serde(default)]
    pub actions: BTreeMap<String, Action>,
    #[serde(default)]
    pub effects: BTreeMap<String, Effects>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct DeviceConfig {
    pub id: String,
    pub path: PathBuf,
    pub definition: DeviceFile,
}

impl DeviceConfig {
    pub fn validate(&self, bindings: &[String]) -> Result<()> {
        let file = &self.definition;
        let mut claimed = BTreeMap::new();
        for (name, key) in &file.keys {
            if !valid_id(name) {
                bail!("keys.{name}: invalid name");
            }
            if key.members.is_empty() {
                bail!("keys.{name}: members must not be empty");
            }
            if key.binding.is_some() && key.action.is_some() {
                bail!("keys.{name}: choose a binding or an action, not both");
            }
            if let Some(binding) = &key.binding {
                require("binding", binding, bindings.iter().map(String::as_str))?;
            }
            if let Some(action) = &key.action {
                require("action", action, file.actions.keys().map(String::as_str))?;
            }
            if let Some(effects) = &key.effects {
                require("effects", effects, file.effects.keys().map(String::as_str))?;
            }
            for member in &key.members {
                if member.device != self.id {
                    bail!(
                        "keys.{name}: member belongs to {:?}, not {:?}",
                        member.device,
                        self.id
                    );
                }
                if let Some(previous) = claimed.insert(member, name) {
                    bail!(
                        "address {:?} is claimed by keys.{previous} and keys.{name}",
                        member.address
                    );
                }
            }
        }
        for (name, action) in &file.actions {
            if !valid_id(name) {
                bail!("actions.{name}: invalid name");
            }
            action
                .validate()
                .with_context(|| format!("actions.{name}"))?;
        }
        for (name, effects) in &file.effects {
            if !valid_id(name) {
                bail!("effects.{name}: invalid name");
            }
            effects
                .validate()
                .with_context(|| format!("effects.{name}"))?;
        }
        Ok(())
    }
}

pub fn load(dir: &Path, bindings: &[String]) -> Result<Vec<DeviceConfig>> {
    if !dir.exists() {
        return Ok(Vec::new());
    }
    let mut paths = Vec::new();
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let path = entry.path();
        // Follow symlinks: declarative installations project files this way.
        if path.extension().and_then(|v| v.to_str()) == Some("toml") && path.is_file() {
            paths.push(path);
        }
    }
    paths.sort();
    paths
        .into_iter()
        .map(|path| {
            let id = path
                .file_stem()
                .and_then(|v| v.to_str())
                .context("invalid device filename")?
                .to_string();
            if !valid_id(&id) {
                bail!(
                    "{}: device filename must be lowercase kebab-case",
                    path.display()
                );
            }
            let text = fs::read_to_string(&path)?;
            let definition =
                toml::from_str(&text).with_context(|| format!("parse {}", path.display()))?;
            let device = DeviceConfig {
                id,
                path,
                definition,
            };
            device
                .validate(bindings)
                .with_context(|| format!("validate {}", device.path.display()))?;
            Ok(device)
        })
        .collect()
}

pub fn valid_id(id: &str) -> bool {
    let mut chars = id.chars();
    matches!(chars.next(), Some('a'..='z'))
        && chars.all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')
}

pub fn require<'a>(
    kind: &str,
    name: &str,
    candidates: impl Iterator<Item = &'a str>,
) -> Result<()> {
    let candidates: Vec<_> = candidates.collect();
    if candidates.contains(&name) {
        return Ok(());
    }
    let nearest = candidates
        .iter()
        .min_by_key(|candidate| distance(name, candidate));
    let hint = nearest
        .filter(|candidate| distance(name, candidate) <= 2)
        .map(|candidate| format!("; did you mean {candidate:?}?"))
        .unwrap_or_default();
    bail!(
        "unknown {kind} {name:?}{hint}; available: {}",
        candidates.join(", ")
    )
}

fn distance(a: &str, b: &str) -> usize {
    let mut row: Vec<_> = (0..=b.len()).collect();
    for (i, x) in a.bytes().enumerate() {
        let mut previous = row[0];
        row[0] = i + 1;
        for (j, y) in b.bytes().enumerate() {
            let old = row[j + 1];
            row[j + 1] = (previous + usize::from(x != y))
                .min(row[j] + 1)
                .min(old + 1);
            previous = old;
        }
    }
    row[b.len()]
}

#[cfg(test)]
mod tests {
    use super::*;
    fn parse(text: &str) -> Result<DeviceConfig> {
        let config = DeviceConfig {
            id: "pad".into(),
            path: "pad.toml".into(),
            definition: toml::from_str(text)?,
        };
        config.validate(&["key1".into()])?;
        Ok(config)
    }
    const ACTION: &str =
        "[actions.dictate]\nkind='chord'\nkeys=['ctrl','opt','d']\nmode='tap-hold'\ntap_ms=300\n";
    // AIDEV-NOTE: sustained-mic configurable grace (plan, intentional RED until the
    // reviewed implementation). Per-action, Hold-only, opt-in; absent = current policy.
    #[test]
    fn hold_grace_ms_round_trips_and_absent_serialization_is_unchanged() {
        let hold =
            "adapter='test'\n[actions.mic]\nkind='chord'\nkeys=['ctrl','opt','d']\nmode='hold'\n";
        let absent = parse(hold).unwrap().definition.actions["mic"].clone();
        assert_eq!(
            serde_json::to_string(&absent).unwrap(),
            r#"{"kind":"chord","keys":["ctrl","opt","d"],"mode":"hold","tap_ms":null}"#,
            "absent field: byte-identical legacy JSON"
        );
        let present = parse(&format!("{hold}hold_grace_ms=250\n"))
            .unwrap()
            .definition
            .actions["mic"]
            .clone();
        let json = serde_json::to_string(&present).unwrap();
        assert_eq!(
            json,
            r#"{"kind":"chord","keys":["ctrl","opt","d"],"mode":"hold","tap_ms":null,"hold_grace_ms":250}"#
        );
        assert_eq!(serde_json::from_str::<Action>(&json).unwrap(), present);
        let toml_text = toml::to_string(&present).unwrap();
        assert!(toml_text.contains("hold_grace_ms = 250"), "{toml_text}");
        assert_eq!(toml::from_str::<Action>(&toml_text).unwrap(), present);
        for bad in [
            r#"{"kind":"chord","keys":["d"],"mode":"hold","hold_grace_ms":null}"#,
            r#"{"kind":"chord","keys":["d"],"mode":"hold","hold_grace_ms":"250"}"#,
            r#"{"kind":"chord","keys":["d"],"mode":"hold","hold_grace_ms":250.5}"#,
            r#"{"kind":"chord","keys":["d"],"mode":"hold","hold_grace_ms":-1}"#,
            r#"{"kind":"chord","keys":["d"],"mode":"hold","hold_grace_ms":18446744073709551616}"#,
            r#"{"kind":"tap-hold-chords","tap_keys":["enter"],"hold_keys":["shift","enter"],"hold_ms":300,"hold_grace_ms":250}"#,
        ] {
            let parsed = serde_json::from_str::<Action>(bad);
            assert!(
                parsed.is_err()
                    || parsed.as_ref().unwrap().validate().is_err()
                    || bad.contains("null"),
                "accepted {bad}"
            );
        }
    }
    #[test]
    fn hold_grace_ms_is_optional_hold_only_and_bounded() {
        let hold =
            "adapter='test'\n[actions.mic]\nkind='chord'\nkeys=['ctrl','opt','d']\nmode='hold'\n";
        assert!(
            parse(hold).is_ok(),
            "existing configs without the field stay valid"
        );
        for ms in [51, 136, 250] {
            let text = format!("{hold}hold_grace_ms={ms}\n");
            assert!(
                parse(&text).is_ok(),
                "hold_grace_ms={ms} must be accepted: {:?}",
                parse(&text).err()
            );
        }
        for invalid in [
            format!("{hold}hold_grace_ms=0\n"),
            format!("{hold}hold_grace_ms=50\n"),
            format!("{hold}hold_grace_ms=251\n"),
            format!("{hold}hold_grace_ms=-1\n"),
            hold.replace("mode='hold'", "mode='toggle'\nhold_grace_ms=250"),
            hold.replace("mode='hold'", "mode='tap-hold'\ntap_ms=300\nhold_grace_ms=250"),
            "adapter='test'\n[actions.send]\nkind='tap-hold-chords'\ntap_keys=['enter']\nhold_keys=['shift','enter']\nhold_ms=300\nhold_grace_ms=250\n".into(),
        ] {
            assert!(parse(&invalid).is_err(), "accepted {invalid}");
        }
    }
    #[test]
    fn two_chord_action_requires_explicit_positive_timing_and_distinct_fields() {
        let valid = "adapter='test'\n[actions.send]\nkind='tap-hold-chords'\ntap_keys=['enter']\nhold_keys=['shift','enter']\nhold_ms=300\n";
        let file = parse(valid).unwrap();
        let json = serde_json::to_value(&file.definition.actions["send"]).unwrap();
        assert_eq!(
            json,
            serde_json::json!({"kind":"tap-hold-chords","tap_keys":["enter"],"hold_keys":["shift","enter"],"hold_ms":300})
        );
        for invalid in [
            valid.replace("hold_ms=300", ""),
            valid.replace("hold_ms=300", "hold_ms=0"),
            valid.replace("hold_ms=300", "hold_ms=-1"),
            valid.replace("hold_ms=300", "hold_ms=18446744073709551616"),
            valid.replace("hold_ms=300", "hold_ms=300\nmode='tap-hold'"),
            valid.replace("['shift','enter']", "['shift','typo']"),
            valid.replace("['enter']", "[]"),
        ] {
            assert!(parse(&invalid).is_err(), "accepted {invalid}");
        }
    }
    #[test]
    fn forward_references_and_explicit_grouping() {
        let text = format!(
            "adapter='test'\n[keys.key11]\nmembers=['pad:16','pad:17']\naction='dictate'\n{ACTION}"
        );
        assert_eq!(
            parse(&text).unwrap().definition.keys["key11"].members.len(),
            2
        );
    }
    #[test]
    fn table_order_is_irrelevant() {
        let key = "[keys.key11]\nmembers=['pad:16']\naction='dictate'\n";
        let a = parse(&format!("adapter='test'\n{key}{ACTION}")).unwrap();
        let b = parse(&format!("adapter='test'\n{ACTION}{key}")).unwrap();
        assert_eq!(a.definition, b.definition);
    }
    #[test]
    fn missing_references_suggest_typos() {
        let err = parse(&format!(
            "adapter='test'\n[keys.key11]\nmembers=['pad:16']\naction='dictat'\n{ACTION}"
        ))
        .unwrap_err();
        assert!(err.to_string().contains("did you mean"));
    }
    #[test]
    fn duplicate_members_and_unknown_fields_fail() {
        assert!(parse("adapter='test'\n[keys.key1]\nmembers=['pad:6','pad:6']").is_err());
        assert!(parse("adapter='test'\n[keys.key1]\nmembers=['pad:6']\nacton='x'").is_err());
    }
    #[test]
    fn no_implicit_timing_or_treatments() {
        assert!(
            parse("adapter='test'\n[actions.a]\nkind='chord'\nkeys=['d']\nmode='tap-hold'")
                .is_err()
        );
        assert!(parse("adapter='test'\n[effects.a]\nheld={color='#FF0000'}").is_err());
        assert!(
            parse("adapter='test'\n[actions.a]\nkind='chord'\nkeys=['not-a-key']\nmode='hold'")
                .is_err()
        );
    }
    #[test]
    fn shared_actions_do_not_imply_grouping() {
        let file = parse(&format!("adapter='test'\n[keys.a]\nmembers=['pad:16']\naction='dictate'\n[keys.b]\nmembers=['pad:17']\naction='dictate'\n{ACTION}")).unwrap();
        assert_eq!(file.definition.keys.len(), 2);
    }
}
