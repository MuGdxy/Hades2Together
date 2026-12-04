use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::{Cursor, Read};
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use unicode_normalization::UnicodeNormalization;

use crate::error::{H2tError, H2tResult};

pub const VOICE_SCHEMA_VERSION: &str = "h2t-voice-prompt-v1";
pub const VOICE_PACK_SUFFIX: &str = ".voice.json";
pub const VOICE_HASH_LEN: usize = 12;

pub const MAX_PROMPT_CHARS: usize = 240;
pub const MAX_NAME_CHARS: usize = 64;
pub const MAX_AUTHOR_CHARS: usize = 64;
pub const MAX_DESCRIPTION_CHARS: usize = 500;
pub const MAX_TAGS: usize = 12;
pub const MAX_TAG_CHARS: usize = 32;
pub const MAX_URL_CHARS: usize = 512;

pub const MAX_PACK_BYTES: usize = 16 * 1024;
pub const MAX_ZIP_BYTES: usize = 2 * 1024 * 1024;
pub const MAX_ZIP_ENTRIES: usize = 64;
pub const MAX_ZIP_UNCOMPRESSED_BYTES: u64 = 2 * 1024 * 1024;

const REQUIRED_FIELDS: &[&str] = &[
    "schemaVersion",
    "id",
    "name",
    "author",
    "language",
    "description",
    "voicePrompt",
    "fallback",
];

const ALLOWED_FIELDS: &[&str] = &[
    "schemaVersion",
    "id",
    "name",
    "author",
    "language",
    "description",
    "voicePrompt",
    "fallback",
    "tags",
    "sampleUrl",
    "voiceHash",
];

const WINDOWS_RESERVED: &[&str] = &[
    "con", "prn", "aux", "nul", "com1", "com2", "com3", "com4", "com5", "com6", "com7", "com8",
    "com9", "lpt1", "lpt2", "lpt3", "lpt4", "lpt5", "lpt6", "lpt7", "lpt8", "lpt9",
];

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum PlaybackMode {
    AgentsOnly,
    Everyone,
    Off,
}

impl PlaybackMode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::AgentsOnly => "agents_only",
            Self::Everyone => "everyone",
            Self::Off => "off",
        }
    }

    pub fn parse_str(raw: &str) -> H2tResult<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "agents_only" | "agents-only" => Ok(Self::AgentsOnly),
            "everyone" | "all" => Ok(Self::Everyone),
            "off" | "none" | "disabled" => Ok(Self::Off),
            _ => Err(H2tError::validation_field(
                "invalid_playback_mode",
                "playbackMode",
                format!("invalid playbackMode {raw:?}; expected agents_only | everyone | off"),
            )),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct VoiceFallback {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kokoro: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub edge: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct VoicePack {
    pub schema_version: String,
    pub id: String,
    pub name: String,
    pub author: String,
    pub language: String,
    pub description: String,
    pub voice_prompt: String,
    pub fallback: VoiceFallback,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sample_url: Option<String>,
    pub voice_hash: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub source: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct VoiceImportReport {
    pub source: String,
    pub dry_run: bool,
    pub installed: Vec<VoicePack>,
    pub written_paths: Vec<PathBuf>,
    pub ignored_entries: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct VoiceFetchReport {
    pub original_url: String,
    pub resolved_url: String,
    pub dry_run: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expected_hash: Option<String>,
    pub installed: Vec<VoicePack>,
    pub written_paths: Vec<PathBuf>,
}

/// Computes the deterministic D114 `voiceHash`: first 12 lowercase hex chars of SHA-256 over
/// canonical JSON of `{fallback, language, schemaVersion, voicePrompt}` (keys sorted, compact
/// separators, unescaped UTF-8).
pub fn compute_voice_hash(language: &str, voice_prompt: &str, fallback: &VoiceFallback) -> String {
    let mut fb = BTreeMap::<&str, &str>::new();
    if let Some(edge) = fallback.edge.as_deref().filter(|s| !s.is_empty()) {
        fb.insert("edge", edge);
    }
    if let Some(kokoro) = fallback.kokoro.as_deref().filter(|s| !s.is_empty()) {
        fb.insert("kokoro", kokoro);
    }

    let mut material = BTreeMap::<&str, serde_json::Value>::new();
    material.insert("fallback", serde_json::to_value(fb).unwrap());
    material.insert("language", serde_json::Value::String(language.to_string()));
    material.insert(
        "schemaVersion",
        serde_json::Value::String(VOICE_SCHEMA_VERSION.to_string()),
    );
    material.insert(
        "voicePrompt",
        serde_json::Value::String(voice_prompt.to_string()),
    );

    let canonical = serde_json::to_string(&material).expect("canonical JSON serialization");
    let digest = Sha256::digest(canonical.as_bytes());
    let full_hex = hex::encode(digest);
    full_hex[..VOICE_HASH_LEN].to_string()
}

fn is_forbidden_format_char(ch: char) -> bool {
    matches!(
        ch as u32,
        0x202A..=0x202E | 0x2066..=0x2069 | 0x200B | 0xFEFF | 0x2028 | 0x2029
    )
}

fn check_text(
    value: &str,
    field: &str,
    max_chars: usize,
    allow_newline: bool,
    allow_empty: bool,
) -> H2tResult<String> {
    let normalized: String = value.nfc().collect();
    let trimmed = normalized.trim().to_string();
    for ch in trimmed.chars() {
        if ch == '\n' && allow_newline {
            continue;
        }
        if ch.is_control() || is_forbidden_format_char(ch) {
            return Err(H2tError::validation_field(
                "control_char",
                field,
                format!("{field} contains forbidden character U+{:04X}", ch as u32),
            ));
        }
    }
    if trimmed.is_empty() && !allow_empty {
        return Err(H2tError::validation_field(
            "empty",
            field,
            format!("{field} must not be empty"),
        ));
    }
    let char_count = trimmed.chars().count();
    if char_count > max_chars {
        return Err(H2tError::validation_field(
            "too_long",
            field,
            format!("{field} has {char_count} chars, limit is {max_chars}"),
        ));
    }
    Ok(trimmed)
}

/// Validates a path-safe voice pack id (`^[a-z0-9](?:[a-z0-9_-]{0,62}[a-z0-9])?$`, no Windows reserved names).
pub fn validate_pack_id(id: &str) -> H2tResult<String> {
    let bytes = id.as_bytes();
    if bytes.is_empty() || bytes.len() > 64 {
        return Err(H2tError::validation_field(
            "bad_format",
            "id",
            format!("id {id:?} must be 1..=64 ASCII chars"),
        ));
    }
    let valid_edge = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit();
    let valid_mid = |b: u8| valid_edge(b) || b == b'_' || b == b'-';
    if !valid_edge(bytes[0]) || !valid_edge(bytes[bytes.len() - 1]) || !bytes.iter().all(|&b| valid_mid(b)) {
        return Err(H2tError::validation_field(
            "bad_format",
            "id",
            format!("id {id:?} must match ^[a-z0-9](?:[a-z0-9_-]{{0,62}}[a-z0-9])?$"),
        ));
    }
    if WINDOWS_RESERVED.contains(&id) {
        return Err(H2tError::validation_field(
            "reserved_name",
            "id",
            format!("id {id:?} is a reserved Windows device name"),
        ));
    }
    Ok(id.to_string())
}

fn is_valid_language_tag(tag: &str) -> bool {
    let parts: Vec<&str> = tag.split('-').collect();
    if parts.is_empty() || parts.len() > 4 {
        return false;
    }
    let first = parts[0];
    if !(2..=3).contains(&first.len()) || !first.bytes().all(|b| b.is_ascii_alphabetic()) {
        return false;
    }
    parts[1..]
        .iter()
        .all(|p| (2..=8).contains(&p.len()) && p.bytes().all(|b| b.is_ascii_alphanumeric()))
}

fn is_valid_kokoro_voice(s: &str) -> bool {
    if let Some(rest) = s.strip_prefix("sid:") {
        return (1..=3).contains(&rest.len()) && rest.bytes().all(|b| b.is_ascii_digit());
    }
    let bytes = s.as_bytes();
    if bytes.len() < 4 || bytes.len() > 19 {
        return false;
    }
    bytes[0].is_ascii_lowercase()
        && bytes[1].is_ascii_lowercase()
        && bytes[2] == b'_'
        && bytes[3..]
            .iter()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
}

fn is_valid_edge_voice(s: &str) -> bool {
    if !s.ends_with("Neural") {
        return false;
    }
    let parts: Vec<&str> = s.split('-').collect();
    if parts.len() != 3 && parts.len() != 4 {
        return false;
    }
    let lang = parts[0];
    let region = parts[1];
    let voice = parts[parts.len() - 1];
    let lang_ok = (2..=3).contains(&lang.len()) && lang.bytes().all(|b| b.is_ascii_lowercase());
    let region_ok = region.len() == 2 && region.bytes().all(|b| b.is_ascii_uppercase());
    let middle_ok = if parts.len() == 4 {
        !parts[2].is_empty() && parts[2].bytes().all(|b| b.is_ascii_alphabetic())
    } else {
        true
    };
    let voice_stem = &voice[..voice.len() - "Neural".len()];
    let voice_ok = !voice_stem.is_empty() && voice_stem.bytes().all(|b| b.is_ascii_alphabetic());
    lang_ok && region_ok && middle_ok && voice_ok
}

fn is_valid_hash(h: &str) -> bool {
    h.len() == VOICE_HASH_LEN
        && h.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// Validates an HTTPS URL with no whitespace or embedded credentials.
pub fn validate_https_url(raw: &str, field: &str) -> H2tResult<String> {
    let url = check_text(raw, field, MAX_URL_CHARS, false, false)?;
    if url.chars().any(|c| c.is_whitespace()) {
        return Err(H2tError::validation_field(
            "bad_url",
            field,
            format!("{field} must not contain whitespace"),
        ));
    }
    let rest = url.strip_prefix("https://").ok_or_else(|| {
        H2tError::validation_field("bad_url", field, format!("{field} must start with https://"))
    })?;
    let authority = rest.split('/').next().unwrap_or("");
    if authority.is_empty() || authority.starts_with('.') {
        return Err(H2tError::validation_field(
            "bad_url",
            field,
            format!("{field} missing hostname"),
        ));
    }
    if authority.contains('@') {
        return Err(H2tError::security(
            "url_credentials_forbidden",
            format!("{field} must not carry userinfo credentials"),
        ));
    }
    Ok(url)
}

/// Rewrites `https://github.com/<owner>/<repo>/blob/<ref>/<path>` to `https://raw.githubusercontent.com/...`.
pub fn normalize_github_url(raw: &str) -> H2tResult<String> {
    let url = validate_https_url(raw, "url")?;
    if let Some(rest) = url.strip_prefix("https://github.com/") {
        let parts: Vec<&str> = rest.split('/').collect();
        if parts.len() >= 5 && parts[2] == "blob" {
            let owner = parts[0];
            let repo = parts[1];
            let tail = parts[3..].join("/");
            return Ok(format!("https://raw.githubusercontent.com/{owner}/{repo}/{tail}"));
        }
    }
    Ok(url)
}

/// Detects duplicate keys anywhere in a JSON string using a strict custom deserializer.
#[derive(Debug)]
struct StrictJsonValue(serde_json::Value);

impl<'de> serde::Deserialize<'de> for StrictJsonValue {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        struct StrictVisitor;

        impl<'de> serde::de::Visitor<'de> for StrictVisitor {
            type Value = StrictJsonValue;

            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("strict JSON without duplicate object keys")
            }

            fn visit_bool<E>(self, v: bool) -> Result<Self::Value, E> {
                Ok(StrictJsonValue(serde_json::Value::Bool(v)))
            }

            fn visit_i64<E>(self, v: i64) -> Result<Self::Value, E> {
                Ok(StrictJsonValue(serde_json::Value::Number(v.into())))
            }

            fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
                Ok(StrictJsonValue(serde_json::Value::Number(v.into())))
            }

            fn visit_f64<E>(self, v: f64) -> Result<Self::Value, E>
            where
                E: serde::de::Error,
            {
                serde_json::Number::from_f64(v)
                    .map(|n| StrictJsonValue(serde_json::Value::Number(n)))
                    .ok_or_else(|| E::custom("non-finite JSON number"))
            }

            fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
                Ok(StrictJsonValue(serde_json::Value::String(v.to_string())))
            }

            fn visit_string<E>(self, v: String) -> Result<Self::Value, E> {
                Ok(StrictJsonValue(serde_json::Value::String(v)))
            }

            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(StrictJsonValue(serde_json::Value::Null))
            }

            fn visit_seq<A>(self, mut seq: A) -> Result<Self::Value, A::Error>
            where
                A: serde::de::SeqAccess<'de>,
            {
                let mut out = Vec::new();
                while let Some(elem) = seq.next_element::<StrictJsonValue>()? {
                    out.push(elem.0);
                }
                Ok(StrictJsonValue(serde_json::Value::Array(out)))
            }

            fn visit_map<A>(self, mut map: A) -> Result<Self::Value, A::Error>
            where
                A: serde::de::MapAccess<'de>,
            {
                let mut out = serde_json::Map::new();
                while let Some((k, v)) = map.next_entry::<String, StrictJsonValue>()? {
                    if out.contains_key(&k) {
                        return Err(serde::de::Error::custom(format!("duplicate key {k:?}")));
                    }
                    out.insert(k, v.0);
                }
                Ok(StrictJsonValue(serde_json::Value::Object(out)))
            }
        }

        deserializer.deserialize_any(StrictVisitor)
    }
}

/// Strictly parses and validates raw UTF-8 bytes of a `h2t-voice-prompt-v1` pack.
pub fn parse_and_validate_pack_bytes(data: &[u8], source: &str) -> H2tResult<VoicePack> {
    if data.len() > MAX_PACK_BYTES {
        return Err(H2tError::validation(
            "too_large",
            format!("{} bytes exceeds limit {MAX_PACK_BYTES}", data.len()),
        ));
    }
    let text = std::str::from_utf8(data)
        .map_err(|e| H2tError::validation("not_utf8", format!("invalid UTF-8: {e}")))?;
    let trimmed = text.strip_prefix('\u{feff}').unwrap_or(text);
    let parsed: StrictJsonValue = serde_json::from_str(trimmed)
        .map_err(|e| H2tError::validation("bad_json", format!("invalid JSON: {e}")))?;
    validate_pack_value(&parsed.0, source)
}

pub fn validate_pack_value(val: &serde_json::Value, source: &str) -> H2tResult<VoicePack> {
    let obj = val
        .as_object()
        .ok_or_else(|| H2tError::validation("not_object", "voice pack must be a JSON object"))?;

    let allowed: BTreeSet<&str> = ALLOWED_FIELDS.iter().copied().collect();
    for key in obj.keys() {
        if !allowed.contains(key.as_str()) {
            return Err(H2tError::validation_field(
                "unknown_field",
                key.as_str(),
                format!("unknown field {key:?}"),
            ));
        }
    }
    for &req in REQUIRED_FIELDS {
        if !obj.contains_key(req) {
            return Err(H2tError::validation_field(
                "missing_field",
                req,
                format!("missing required field {req}"),
            ));
        }
    }

    let get_str = |k: &str| -> H2tResult<&str> {
        obj.get(k)
            .and_then(|v| v.as_str())
            .ok_or_else(|| H2tError::validation_field("bad_type", k, format!("{k} must be a string")))
    };

    let schema_version = get_str("schemaVersion")?;
    if schema_version != VOICE_SCHEMA_VERSION {
        return Err(H2tError::validation_field(
            "bad_schema_version",
            "schemaVersion",
            format!("schemaVersion must be {VOICE_SCHEMA_VERSION:?}, got {schema_version:?}"),
        ));
    }

    let id = validate_pack_id(get_str("id")?)?;
    let name = check_text(get_str("name")?, "name", MAX_NAME_CHARS, false, false)?;
    let author = check_text(get_str("author")?, "author", MAX_AUTHOR_CHARS, false, false)?;
    let language = check_text(get_str("language")?, "language", 35, false, false)?;
    if !is_valid_language_tag(&language) {
        return Err(H2tError::validation_field(
            "bad_format",
            "language",
            format!("language {language:?} must be a valid BCP-47 tag like zh-CN"),
        ));
    }
    let description = check_text(
        get_str("description")?,
        "description",
        MAX_DESCRIPTION_CHARS,
        true,
        true,
    )?;
    let voice_prompt = check_text(
        get_str("voicePrompt")?,
        "voicePrompt",
        MAX_PROMPT_CHARS,
        false,
        false,
    )?;

    // Validate fallback object
    let fb_obj = obj
        .get("fallback")
        .and_then(|v| v.as_object())
        .ok_or_else(|| {
            H2tError::validation_field("bad_type", "fallback", "fallback must be an object")
        })?;
    for key in fb_obj.keys() {
        if key != "kokoro" && key != "edge" {
            return Err(H2tError::validation_field(
                "unknown_field",
                "fallback",
                format!("fallback has unknown key {key:?}"),
            ));
        }
    }
    let mut kokoro: Option<String> = None;
    if let Some(v) = fb_obj.get("kokoro") {
        if !v.is_null() {
            let s = v.as_str().ok_or_else(|| {
                H2tError::validation_field("bad_type", "fallback.kokoro", "fallback.kokoro must be a string")
            })?;
            if !s.is_empty() {
                if !is_valid_kokoro_voice(s) {
                    return Err(H2tError::validation_field(
                        "bad_format",
                        "fallback.kokoro",
                        format!("fallback.kokoro {s:?} must match zf_001 or sid:N"),
                    ));
                }
                kokoro = Some(s.to_string());
            }
        }
    }
    let mut edge: Option<String> = None;
    if let Some(v) = fb_obj.get("edge") {
        if !v.is_null() {
            let s = v.as_str().ok_or_else(|| {
                H2tError::validation_field("bad_type", "fallback.edge", "fallback.edge must be a string")
            })?;
            if !s.is_empty() {
                if !is_valid_edge_voice(s) {
                    return Err(H2tError::validation_field(
                        "bad_format",
                        "fallback.edge",
                        format!("fallback.edge {s:?} must be an Edge Neural voice like zh-CN-XiaoxiaoNeural"),
                    ));
                }
                edge = Some(s.to_string());
            }
        }
    }
    if kokoro.is_none() && edge.is_none() {
        return Err(H2tError::validation_field(
            "missing_field",
            "fallback",
            "fallback requires at least one of kokoro or edge",
        ));
    }
    let fallback = VoiceFallback { kokoro, edge };

    // Optional tags
    let mut tags = Vec::new();
    if let Some(tags_val) = obj.get("tags") {
        let arr = tags_val.as_array().ok_or_else(|| {
            H2tError::validation_field("bad_type", "tags", "tags must be an array of strings")
        })?;
        if arr.len() > MAX_TAGS {
            return Err(H2tError::validation_field(
                "too_long",
                "tags",
                format!("at most {MAX_TAGS} tags allowed"),
            ));
        }
        for item in arr {
            let raw_tag = item.as_str().ok_or_else(|| {
                H2tError::validation_field("bad_type", "tags[]", "each tag must be a string")
            })?;
            let clean = check_text(raw_tag, "tags[]", MAX_TAG_CHARS, false, false)?;
            if !tags.contains(&clean) {
                tags.push(clean);
            }
        }
    }

    // Optional sampleUrl
    let sample_url = match obj.get("sampleUrl") {
        None | Some(serde_json::Value::Null) => None,
        Some(serde_json::Value::String(s)) if s.is_empty() => None,
        Some(serde_json::Value::String(s)) => Some(validate_https_url(s, "sampleUrl")?),
        Some(_) => {
            return Err(H2tError::validation_field(
                "bad_type",
                "sampleUrl",
                "sampleUrl must be a string",
            ))
        }
    };

    let computed_hash = compute_voice_hash(&language, &voice_prompt, &fallback);
    if let Some(declared_val) = obj.get("voiceHash") {
        if !declared_val.is_null() {
            let declared = declared_val.as_str().ok_or_else(|| {
                H2tError::validation_field("bad_format", "voiceHash", "voiceHash must be 12 lowercase hex chars")
            })?;
            if !is_valid_hash(declared) {
                return Err(H2tError::validation_field(
                    "bad_format",
                    "voiceHash",
                    "voiceHash must be 12 lowercase hex chars",
                ));
            }
            if declared != computed_hash {
                return Err(H2tError::validation_field(
                    "hash_mismatch",
                    "voiceHash",
                    format!("declared voiceHash {declared} != computed {computed_hash}"),
                ));
            }
        }
    }

    Ok(VoicePack {
        schema_version: VOICE_SCHEMA_VERSION.to_string(),
        id,
        name,
        author,
        language,
        description,
        voice_prompt,
        fallback,
        tags,
        sample_url,
        voice_hash: computed_hash,
        source: source.to_string(),
    })
}

pub fn load_pack_file(path: &Path) -> H2tResult<VoicePack> {
    let fname = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or_default();
    if !fname.to_ascii_lowercase().ends_with(VOICE_PACK_SUFFIX) {
        return Err(H2tError::validation(
            "bad_extension",
            format!("voice pack must end with {VOICE_PACK_SUFFIX}, got {fname:?}"),
        ));
    }
    let meta = fs::symlink_metadata(path).map_err(|_| {
        H2tError::not_found(
            "voice_pack_not_found",
            format!("voice pack file not found: {}", path.display()),
        )
    })?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return Err(H2tError::security(
            "symlink_forbidden",
            format!("voice pack must be a regular file (no symlinks): {}", path.display()),
        ));
    }
    if meta.len() > MAX_PACK_BYTES as u64 {
        return Err(H2tError::validation(
            "too_large",
            format!("{} bytes exceeds limit {MAX_PACK_BYTES}", meta.len()),
        ));
    }
    let bytes = fs::read(path)?;
    parse_and_validate_pack_bytes(&bytes, &path.to_string_lossy())
}

/// Built-in 4 official D114 voice packs (matching `tools/player/voice_packs/*.voice.json`).
pub fn builtin_voice_packs() -> Vec<VoicePack> {
    let specs = [
        (
            "bright_companion",
            "阳光伙伴",
            "Hades2Together",
            "zh-CN",
            "官方默认声线：开朗爽快的少年搭档，适合轻松闲聊与庆祝。",
            "明亮开朗、充满朝气的中文少年声线，音色干净清爽，语速轻快，语气热情真诚、爱笑，像一起开黑的好朋友在旁边兴奋地加油打气。",
            Some("sid:5"),
            Some("zh-CN-YunxiNeural"),
            vec!["official", "bright", "friendly", "male"],
        ),
        (
            "calm_tactician",
            "冷静战术官",
            "Hades2Together",
            "zh-CN",
            "官方默认声线：沉稳低缓的男性战术指挥，适合Boss战报点与撤退提醒。",
            "沉稳低缓、吐字清晰的成年男性中文声线，音色温厚略带磁性，语速平稳偏慢，语气冷静克制、条理分明，像经验丰富的战术指挥在耳机里报点。",
            Some("sid:58"),
            Some("zh-CN-YunyangNeural"),
            vec!["official", "calm", "tactical", "male"],
        ),
        (
            "moyuan_guide",
            "墨渊 · 慵懒向导",
            "Hades2Together",
            "zh-CN",
            "官方默认声线：清甜略慵懒、带点傲娇吐槽的轻御猫娘向导。",
            "音色清甜柔亮、略带慵懒和傲娇感的中文二次元猫娘少女声线，语气灵动温柔又带点小吐槽，说话从容自然、尾音软糯。",
            Some("zf_002"),
            Some("zh-CN-XiaoxiaoNeural"),
            vec!["official", "catgirl", "tsundere", "female"],
        ),
        (
            "starlight_catgirl",
            "星光 · 元气猫娘",
            "Hades2Together",
            "zh-CN",
            "官方默认声线：元气俏皮的甜美猫娘搭档，适合动作游戏实时报点与鼓劲。",
            "清亮甜美、元气满满的中文二次元猫娘少女声线，语速略快，语气俏皮活泼，尾音带一点撒娇上扬感，适合动作游戏直播搭档。",
            Some("zf_001"),
            Some("zh-CN-XiaoyiNeural"),
            vec!["official", "catgirl", "energetic", "female"],
        ),
    ];

    specs
        .into_iter()
        .map(
            |(id, name, author, language, description, voice_prompt, kokoro, edge, tags)| {
                let fallback = VoiceFallback {
                    kokoro: kokoro.map(ToString::to_string),
                    edge: edge.map(ToString::to_string),
                };
                let voice_hash = compute_voice_hash(language, voice_prompt, &fallback);
                VoicePack {
                    schema_version: VOICE_SCHEMA_VERSION.to_string(),
                    id: id.to_string(),
                    name: name.to_string(),
                    author: author.to_string(),
                    language: language.to_string(),
                    description: description.to_string(),
                    voice_prompt: voice_prompt.to_string(),
                    fallback,
                    tags: tags.into_iter().map(ToString::to_string).collect(),
                    sample_url: None,
                    voice_hash,
                    source: "builtin".to_string(),
                }
            },
        )
        .collect()
}

/// Lists built-in voice packs merged with any valid `*.voice.json` packs in extra directories.
pub fn list_voice_packs(extra_dirs: &[PathBuf]) -> Vec<VoicePack> {
    let mut by_id = BTreeMap::<String, VoicePack>::new();
    for p in builtin_voice_packs() {
        by_id.insert(p.id.clone(), p);
    }
    for dir in extra_dirs {
        if let Ok(entries) = fs::read_dir(dir) {
            let mut paths: Vec<PathBuf> = entries
                .filter_map(|e| e.ok().map(|e| e.path()))
                .collect();
            paths.sort();
            for p in paths {
                if let Ok(pack) = load_pack_file(&p) {
                    by_id.insert(pack.id.clone(), pack);
                }
            }
        }
    }
    by_id.into_values().collect()
}

fn check_safe_zip_entry_name(name: &str) -> H2tResult<()> {
    if name.is_empty() || name.contains('\0') {
        return Err(H2tError::security("zip_slip", "empty or NUL zip entry path"));
    }
    if name.starts_with('/') || name.starts_with('\\') || name.contains('\\') {
        return Err(H2tError::security(
            "zip_slip",
            format!("unsafe zip entry path {name:?}"),
        ));
    }
    let bytes = name.as_bytes();
    if bytes.len() >= 2 && bytes[1] == b':' {
        return Err(H2tError::security(
            "zip_slip",
            format!("Windows drive path forbidden in zip entry {name:?}"),
        ));
    }
    for seg in name.split('/') {
        if seg == ".." {
            return Err(H2tError::security(
                "zip_slip",
                format!("path traversal '..' forbidden in zip entry {name:?}"),
            ));
        }
    }
    Ok(())
}

fn is_ignored_doc_entry(name: &str) -> bool {
    let base = name.rsplit('/').next().unwrap_or(name).to_ascii_lowercase();
    base.ends_with(".md")
        || base.ends_with(".txt")
        || base.ends_with(".license")
        || matches!(base.as_str(), "license" | "readme" | "notice" | "authors")
}

/// Validates and optionally installs a `.voice.json` file or `.zip` voice pack bundle safely.
/// Refuses Zip-Slip, symlinks, zip bombs, and foreign/executable file types as a whole.
pub fn import_voice_source(
    source_path: &Path,
    dest_dir: Option<&Path>,
    overwrite: bool,
    dry_run: bool,
) -> H2tResult<VoiceImportReport> {
    if !source_path.exists() {
        return Err(H2tError::not_found(
            "source_not_found",
            format!("voice source not found: {}", source_path.display()),
        ));
    }
    let lower = source_path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase();

    if lower.ends_with(".zip") {
        let raw = fs::read(source_path)?;
        return import_voice_zip_bytes(
            &raw,
            &source_path.to_string_lossy(),
            dest_dir,
            overwrite,
            dry_run,
        );
    }

    let pack = load_pack_file(source_path)?;
    let written_paths = if dry_run {
        Vec::new()
    } else {
        let dir = dest_dir.ok_or_else(|| {
            H2tError::validation("missing_dest", "dest_dir is required unless --dry-run is set")
        })?;
        vec![write_pack_to_dir(&pack, dir, overwrite)?]
    };

    Ok(VoiceImportReport {
        source: source_path.to_string_lossy().to_string(),
        dry_run,
        installed: vec![pack],
        written_paths,
        ignored_entries: Vec::new(),
    })
}

pub fn import_voice_zip_bytes(
    raw: &[u8],
    source_label: &str,
    dest_dir: Option<&Path>,
    overwrite: bool,
    dry_run: bool,
) -> H2tResult<VoiceImportReport> {
    if raw.len() > MAX_ZIP_BYTES {
        return Err(H2tError::security(
            "zip_too_large",
            format!("zip size {} exceeds limit {MAX_ZIP_BYTES}", raw.len()),
        ));
    }

    let cursor = Cursor::new(raw);
    let mut archive = zip::ZipArchive::new(cursor)
        .map_err(|e| H2tError::validation("bad_zip", format!("invalid zip archive: {e}")))?;

    if archive.len() > MAX_ZIP_ENTRIES {
        return Err(H2tError::security(
            "zip_too_many_entries",
            format!("zip has {} entries, limit is {MAX_ZIP_ENTRIES}", archive.len()),
        ));
    }

    let mut packs = Vec::new();
    let mut seen_ids = BTreeSet::new();
    let mut ignored = Vec::new();
    let mut total_uncompressed: u64 = 0;

    for idx in 0..archive.len() {
        let mut entry = archive
            .by_index(idx)
            .map_err(|e| H2tError::validation("bad_zip", format!("zip entry error: {e}")))?;
        let name = entry.name().to_string();
        check_safe_zip_entry_name(&name)?;

        if let Some(mode) = entry.unix_mode() {
            if (mode & 0o170000) == 0o120000 {
                return Err(H2tError::security(
                    "zip_symlink_forbidden",
                    format!("symlink entry forbidden in zip: {name}"),
                ));
            }
        }
        if entry.is_dir() {
            continue;
        }
        total_uncompressed = total_uncompressed.saturating_add(entry.size());
        if total_uncompressed > MAX_ZIP_UNCOMPRESSED_BYTES {
            return Err(H2tError::security(
                "zip_bomb",
                format!(
                    "uncompressed total exceeds limit {MAX_ZIP_UNCOMPRESSED_BYTES} bytes"
                ),
            ));
        }

        let lower = name.to_ascii_lowercase();
        if lower.ends_with(VOICE_PACK_SUFFIX) {
            if entry.size() > MAX_PACK_BYTES as u64 {
                return Err(H2tError::validation(
                    "too_large",
                    format!("zip entry {name} exceeds {MAX_PACK_BYTES} bytes"),
                ));
            }
            let mut buf = Vec::with_capacity(entry.size() as usize);
            entry
                .by_ref()
                .take((MAX_PACK_BYTES + 1) as u64)
                .read_to_end(&mut buf)?;
            let pack = parse_and_validate_pack_bytes(&buf, &format!("{source_label}!{name}"))?;
            if !seen_ids.insert(pack.id.clone()) {
                return Err(H2tError::validation(
                    "duplicate_id",
                    format!("duplicate voice pack id {:?} in zip", pack.id),
                ));
            }
            packs.push(pack);
        } else if is_ignored_doc_entry(&name) {
            ignored.push(name);
        } else {
            return Err(H2tError::security(
                "foreign_file_in_zip",
                format!(
                    "refusing foreign/executable file in voice pack zip: {name} (only *{VOICE_PACK_SUFFIX} and README/LICENSE allowed)"
                ),
            ));
        }
    }

    if packs.is_empty() {
        return Err(H2tError::validation(
            "empty_zip",
            format!("zip archive contains no *{VOICE_PACK_SUFFIX} files"),
        ));
    }

    let mut written_paths = Vec::new();
    if !dry_run {
        let dir = dest_dir.ok_or_else(|| {
            H2tError::validation("missing_dest", "dest_dir is required unless --dry-run is set")
        })?;
        for pack in &packs {
            written_paths.push(write_pack_to_dir(pack, dir, overwrite)?);
        }
    }

    Ok(VoiceImportReport {
        source: source_label.to_string(),
        dry_run,
        installed: packs,
        written_paths,
        ignored_entries: ignored,
    })
}

pub fn write_pack_to_dir(pack: &VoicePack, dest_dir: &Path, overwrite: bool) -> H2tResult<PathBuf> {
    validate_pack_id(&pack.id)?;
    fs::create_dir_all(dest_dir)?;
    let out_path = dest_dir.join(format!("{}{VOICE_PACK_SUFFIX}", pack.id));
    if out_path.exists() && !overwrite {
        return Err(H2tError::validation(
            "already_exists",
            format!(
                "voice pack already exists at {} (pass --overwrite to replace)",
                out_path.display()
            ),
        ));
    }
    let mut serializable = pack.clone();
    serializable.source.clear();
    let json = serde_json::to_string_pretty(&serializable)
        .map_err(|e| H2tError::Config(format!("failed to serialize voice pack: {e}")))?;
    fs::write(&out_path, format!("{json}\n"))?;
    Ok(out_path)
}

/// Fetches a voice pack (`.voice.json` or `.zip`) from an HTTPS URL (rewriting GitHub `blob` URLs).
/// With `dry_run = true`, performs URL normalization & validation without making any network request.
pub fn fetch_voice_pack(
    url: &str,
    dest_dir: Option<&Path>,
    expect_hash: Option<&str>,
    overwrite: bool,
    dry_run: bool,
) -> H2tResult<VoiceFetchReport> {
    let resolved_url = normalize_github_url(url)?;
    if let Some(h) = expect_hash {
        if !is_valid_hash(h) {
            return Err(H2tError::validation_field(
                "bad_format",
                "expectHash",
                format!("expected 12 lowercase hex chars for --expect-hash, got {h:?}"),
            ));
        }
    }

    if dry_run {
        return Ok(VoiceFetchReport {
            original_url: url.to_string(),
            resolved_url,
            dry_run: true,
            expected_hash: expect_hash.map(ToString::to_string),
            installed: Vec::new(),
            written_paths: Vec::new(),
        });
    }

    let resp = ureq::get(&resolved_url)
        .timeout(std::time::Duration::from_secs(20))
        .call()
        .map_err(|e| H2tError::Network(format!("failed to fetch {resolved_url}: {e}")))?;

    let mut raw = Vec::new();
    resp.into_reader()
        .take((MAX_ZIP_BYTES + 1) as u64)
        .read_to_end(&mut raw)?;

    let report = if resolved_url.to_ascii_lowercase().ends_with(".zip")
        || raw.starts_with(b"PK\x03\x04")
    {
        import_voice_zip_bytes(&raw, &resolved_url, dest_dir, overwrite, false)?
    } else {
        let pack = parse_and_validate_pack_bytes(&raw, &resolved_url)?;
        if let Some(h) = expect_hash {
            if pack.voice_hash != h {
                return Err(H2tError::validation_field(
                    "hash_mismatch",
                    "expectHash",
                    format!("downloaded voiceHash {} != expected {h}", pack.voice_hash),
                ));
            }
        }
        let dir = dest_dir.ok_or_else(|| {
            H2tError::validation("missing_dest", "dest_dir is required unless --dry-run is set")
        })?;
        let written = write_pack_to_dir(&pack, dir, overwrite)?;
        VoiceImportReport {
            source: resolved_url.clone(),
            dry_run: false,
            installed: vec![pack],
            written_paths: vec![written],
            ignored_entries: Vec::new(),
        }
    };

    if let Some(h) = expect_hash {
        if !report.installed.iter().any(|p| p.voice_hash == h) {
            return Err(H2tError::validation_field(
                "hash_mismatch",
                "expectHash",
                format!("none of the fetched packs matched expected voiceHash {h}"),
            ));
        }
    }

    Ok(VoiceFetchReport {
        original_url: url.to_string(),
        resolved_url,
        dry_run: false,
        expected_hash: expect_hash.map(ToString::to_string),
        installed: report.installed,
        written_paths: report.written_paths,
    })
}
