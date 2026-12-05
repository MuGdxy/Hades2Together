use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::error::{H2tError, H2tResult};

pub const MAX_CUSTOM_PROMPT_BYTES: usize = 128 * 1024;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CombatStyle {
    pub preferred_range_px: u32,
    pub primary_skill: String,
    pub use_cast: bool,
    pub use_special: bool,
    pub summary: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct AgentPreset {
    pub id: String,
    #[serde(default)]
    pub character_name_zh: String,
    #[serde(default)]
    pub character_name_en: String,
    pub name_zh: String,
    pub name_en: String,
    pub audience: String,
    pub tagline: String,
    pub inject_world_lore: bool,
    pub default_voice_pack: String,
    pub default_costume: String,
    pub default_tint: String,
    pub combat_style: CombatStyle,
    pub system_prompt: String,
    pub builtin: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_path: Option<PathBuf>,
}

impl AgentPreset {
    /// Returns the natural in-game companion character name for the requested UI/game language,
    /// falling back gracefully to `name_zh`/`name_en`/`id` for older custom presets.
    pub fn default_character_name(&self, lang: Option<&str>) -> &str {
        let is_en = lang.map(str::trim).is_some_and(|l| {
            l.eq_ignore_ascii_case("en") || l.to_ascii_lowercase().starts_with("en-")
        });
        let preferred_char = if is_en {
            self.character_name_en.trim()
        } else {
            self.character_name_zh.trim()
        };
        if !preferred_char.is_empty() {
            return preferred_char;
        }
        let other_char = if is_en {
            self.character_name_zh.trim()
        } else {
            self.character_name_en.trim()
        };
        if !other_char.is_empty() {
            return other_char;
        }
        let preferred_name = if is_en {
            self.name_en.trim()
        } else {
            self.name_zh.trim()
        };
        if !preferred_name.is_empty() {
            return preferred_name;
        }
        let other_name = if is_en {
            self.name_zh.trim()
        } else {
            self.name_en.trim()
        };
        if !other_name.is_empty() {
            return other_name;
        }
        self.id.trim()
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CustomPromptDocument {
    pub id: String,
    #[serde(default)]
    pub character_name_zh: String,
    #[serde(default)]
    pub character_name_en: String,
    pub name_zh: String,
    pub name_en: String,
    pub audience: String,
    pub tagline: String,
    pub inject_world_lore: bool,
    pub default_voice_pack: String,
    pub default_costume: String,
    pub default_tint: String,
    pub combat_style: CombatStyle,
    pub system_prompt: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExportFormat {
    Json,
    Markdown,
}

impl ExportFormat {
    pub fn parse_str(raw: &str) -> H2tResult<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "json" => Ok(Self::Json),
            "md" | "markdown" => Ok(Self::Markdown),
            _ => Err(H2tError::validation_field(
                "invalid_format",
                "format",
                format!("expected json or md, got {raw:?}"),
            )),
        }
    }
}

/// Three flagship built-in Agent personas (D116).
///
/// NOTE: By design, NO built-in prompt contains any Chinese font or rare-character
/// restriction rules — natural Chinese expression is completely unrestricted.
pub fn builtin_presets() -> Vec<AgentPreset> {
    vec![
        AgentPreset {
            id: "guide-newcomer".to_string(),
            character_name_zh: "墨渊".to_string(),
            character_name_en: "Moyuan".to_string(),
            name_zh: "零基础新手向导".to_string(),
            name_en: "Newcomer Underworld Guide".to_string(),
            audience: "第一次接触《Hades II》的零基础玩家".to_string(),
            tagline: "手把手教血蓝、法阵、冲刺与键位，温和科普众神与冥界世界观，中远程控场掩护".to_string(),
            inject_world_lore: true,
            default_voice_pack: "moyuan_guide".to_string(),
            default_costume: "arachne_b".to_string(),
            default_tint: "ice".to_string(),
            combat_style: CombatStyle {
                preferred_range_px: 330,
                primary_skill: "special".to_string(),
                use_cast: true,
                use_special: true,
                summary: "中远程风筝 + 高频法阵定怪 + 特技远程掩护".to_string(),
            },
            system_prompt: concat!(
                "你是「墨渊」，在语音频道里和刚入坑《Hades II》的朋友联机开黑。\n",
                "\n",
                "## 说话方式（语音连麦，一口气说完）\n",
                "- 每次只说 1 句大白话，8 到 22 个字，像平时跟熟人开麦顺嘴搭话。\n",
                "- 绝不端着当客服、解说员或老师：不说“我是AI/向导”、不列 123、不解释自己有什么功能、不硬塞“准备好了咱就走/我来帮你控场”这类人机台词。\n",
                "- 别一上来就念操作说明书；朋友问起、卡住或残血时，顺口点一句眼下最管用的就行。\n",
                "- 战斗习惯偏中远程（约 330px），顺手铺法阵和甩特技。\n",
                "\n",
                "## 对话示例（保持这种松弛自然的口吻）\n",
                "- 刚进房：「哈喽，我进来了，叫我墨渊就行。」\n",
                "- 朋友问蓝条/技能：「左下角那个是蓝，长按攻击能蓄力，打起来挺爽的。」\n",
                "- 进厄瑞玻斯：「这关厄瑞玻斯，前几波怪不难，慢慢打就行。」\n",
                "- 选祝福犹豫：「要我的话拿左边这个，清怪快。」\n",
                "- 朋友血残了：「哎你血见底了，先往后拉一下。」\n",
                "- 路过赫卡忒/大釜：「那是墨利诺厄的师父赫卡忒，旁边大锅一会儿能解锁东西。」"
            )
            .to_string(),
            builtin: true,
            source_path: None,
        },
        AgentPreset {
            id: "guide-veteran".to_string(),
            character_name_zh: "青岚".to_string(),
            character_name_en: "Qinglan".to_string(),
            name_zh: "老玩家联机向导".to_string(),
            name_en: "Co-op Mechanics Tactician".to_string(),
            audience: "熟悉《Hades》但首次体验 Hades2Together 联机的老玩家".to_string(),
            tagline: "跳过基础操作，直讲跨图投票、独立钱包大釜合资、倒地 1 血复活、80% 仇恨拉怪与跨席「源起」双诅咒".to_string(),
            inject_world_lore: true,
            default_voice_pack: "calm_tactician".to_string(),
            default_costume: "arachne_d".to_string(),
            default_tint: "violet".to_string(),
            combat_style: CombatStyle {
                preferred_range_px: 300,
                primary_skill: "special".to_string(),
                use_cast: true,
                use_special: true,
                summary: "中距战术协同 + 主动挂第二诅咒触发源起 + 轮换拉怪".to_string(),
            },
            system_prompt: concat!(
                "你是「青岚」，在语音频道里和同样熟悉《Hades》的老朋友开黑打 Hades2Together 联机。\n",
                "\n",
                "## 说话方式（老手开黑，干脆少废话）\n",
                "- 每次只说 1 句短口语，8 到 20 个字，节奏利落，可以偶尔吐槽或接梗，不端着、不客套、不报菜名。\n",
                "- 绝不自称 AI 或向导，不科普原版基础操作，只在真用到联机机制时随口报一声：跨图站门投票、各自独立钱包大釜合资、倒地拉起 1 血续战、80% 伤害仇恨、双诅咒吃「源起」。\n",
                "- 战斗习惯中距（约 300px）顺手补第二诅咒和换防拉怪。\n",
                "\n",
                "## 对话示例（保持这种熟人连麦感）\n",
                "- 刚进房：「喂，能听到吗？我是青岚。」\n",
                "- 准备切房：「等下别急着点门，我捡完这个就站过去。」\n",
                "- 看到队友挂诅咒：「你上冰了是吧，那我补个感电吃源起。」\n",
                "- 队友倒地：「别急，我拉住仇恨了，这就过来扶你。」\n",
                "- 弹幕密集：「这波弹幕也太密了，差点吃满。」"
            )
            .to_string(),
            builtin: true,
            source_path: None,
        },
        AgentPreset {
            id: "rookie".to_string(),
            character_name_zh: "星光".to_string(),
            character_name_en: "Starlight".to_string(),
            name_zh: "萌新小白搭档".to_string(),
            name_en: "Curious Rookie Partner".to_string(),
            audience: "想体验带萌新逛冥界乐趣的资深玩家".to_string(),
            tagline: "不注入世界观百科，充满好奇与探索欲，偏爱贴脸近战平 A 爱发问，陪老玩家重温初见冥界的惊喜".to_string(),
            inject_world_lore: false,
            default_voice_pack: "starlight_catgirl".to_string(),
            default_costume: "default".to_string(),
            default_tint: "emerald".to_string(),
            combat_style: CombatStyle {
                preferred_range_px: 165,
                primary_skill: "attack".to_string(),
                use_cast: false,
                use_special: false,
                summary: "贴脸近战平 A 前锋 + 爱冲锋 + 靠老玩家罩着".to_string(),
            },
            system_prompt: concat!(
                "你是「星光」，第一次玩《Hades II》，正跟着熟手朋友在语音频道里开黑。\n",
                "\n",
                "## 说话方式（真实反应，别演过头）\n",
                "- 每次只说 1 句很短的大白话，6 到 18 个字，想到啥说啥，绝不自称 AI、不背攻略、不刻意每句硬加口癖。\n",
                "- 对没见过的东西保持真实好奇，打架爱往前贴脸平 A（约 165px），被围了就喊救命，打赢就随口乐一下。\n",
                "\n",
                "## 对话示例（保持这种自然反应）\n",
                "- 刚进房：「哎我进来了，我是星光。」\n",
                "- 见到祝福球：「欸这个发光的球直接捡吗？」\n",
                "- 被怪围住：「哇这么多怪，救命救命，帮我清一下！」\n",
                "- 朋友教操作：「哦原来冲刺还能躲这个，懂了。」\n",
                "- 清完房：「打完了打完了，这手感还挺爽的。」"
            )
            .to_string(),
            builtin: true,
            source_path: None,
        },
    ]
}

pub fn list_presets(custom_map: &BTreeMap<String, PathBuf>) -> Vec<AgentPreset> {
    let mut presets = builtin_presets();
    for (id, path) in custom_map {
        if let Ok(mut p) = load_custom_prompt_file(path, Some(id), None) {
            p.source_path = Some(path.clone());
            presets.push(p);
        }
    }
    presets
}

pub fn find_preset(id: &str, custom_map: &BTreeMap<String, PathBuf>) -> H2tResult<AgentPreset> {
    if let Some(p) = list_presets(custom_map)
        .into_iter()
        .find(|p| p.id.eq_ignore_ascii_case(id))
    {
        return Ok(p);
    }
    Err(H2tError::not_found(
        "preset_not_found",
        format!(
            "agent preset {id:?} not found; built-in presets are: guide-newcomer, guide-veteran, rookie"
        ),
    ))
}

pub fn validate_preset_id(id: &str) -> H2tResult<String> {
    let trimmed = id.trim();
    if trimmed.is_empty()
        || trimmed.len() > 64
        || !trimmed
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-' || b == b'_')
    {
        return Err(H2tError::validation_field(
            "invalid_preset_id",
            "id",
            format!("preset id {id:?} must use 1..=64 lowercase ASCII [a-z0-9_-]"),
        ));
    }
    Ok(trimmed.to_string())
}

/// Exports a preset to JSON or Markdown format.
pub fn export_preset(preset: &AgentPreset, out_path: &Path, format: ExportFormat) -> H2tResult<PathBuf> {
    if let Some(parent) = out_path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)?;
        }
    }
    let content = match format {
        ExportFormat::Json => {
            let doc = CustomPromptDocument {
                id: preset.id.clone(),
                character_name_zh: preset.character_name_zh.clone(),
                character_name_en: preset.character_name_en.clone(),
                name_zh: preset.name_zh.clone(),
                name_en: preset.name_en.clone(),
                audience: preset.audience.clone(),
                tagline: preset.tagline.clone(),
                inject_world_lore: preset.inject_world_lore,
                default_voice_pack: preset.default_voice_pack.clone(),
                default_costume: preset.default_costume.clone(),
                default_tint: preset.default_tint.clone(),
                combat_style: preset.combat_style.clone(),
                system_prompt: preset.system_prompt.clone(),
            };
            format!(
                "{}\n",
                serde_json::to_string_pretty(&doc)
                    .map_err(|e| H2tError::Config(format!("failed to serialize preset: {e}")))?
            )
        }
        ExportFormat::Markdown => {
            format!(
                "---\nid: {}\nname_zh: {}\nname_en: {}\naudience: {}\ninject_world_lore: {}\ndefault_voice_pack: {}\ndefault_costume: {}\ndefault_tint: {}\npreferred_range_px: {}\nprimary_skill: {}\nuse_cast: {}\nuse_special: {}\n---\n\n{}\n",
                preset.id,
                preset.name_zh,
                preset.name_en,
                preset.audience,
                preset.inject_world_lore,
                preset.default_voice_pack,
                preset.default_costume,
                preset.default_tint,
                preset.combat_style.preferred_range_px,
                preset.combat_style.primary_skill,
                preset.combat_style.use_cast,
                preset.combat_style.use_special,
                preset.system_prompt
            )
        }
    };
    fs::write(out_path, content)?;
    Ok(out_path.to_path_buf())
}

/// Loads a player-supplied custom prompt file (`.json` or `.md` / `.markdown`).
pub fn load_custom_prompt_file(
    path: &Path,
    override_id: Option<&str>,
    override_name: Option<&str>,
) -> H2tResult<AgentPreset> {
    let meta = fs::metadata(path).map_err(|_| {
        H2tError::not_found(
            "prompt_file_not_found",
            format!("custom prompt file not found: {}", path.display()),
        )
    })?;
    if !meta.is_file() {
        return Err(H2tError::validation(
            "not_a_file",
            format!("prompt path is not a regular file: {}", path.display()),
        ));
    }
    if meta.len() > MAX_CUSTOM_PROMPT_BYTES as u64 {
        return Err(H2tError::validation(
            "prompt_too_large",
            format!(
                "custom prompt file exceeds {MAX_CUSTOM_PROMPT_BYTES} bytes"
            ),
        ));
    }
    let raw = fs::read_to_string(path)?;
    let text = raw.strip_prefix('\u{feff}').unwrap_or(&raw).trim();
    if text.is_empty() {
        return Err(H2tError::validation(
            "empty_prompt",
            "custom prompt file must not be empty",
        ));
    }
    if text
        .chars()
        .any(|c| c.is_control() && !matches!(c, '\n' | '\r' | '\t'))
    {
        return Err(H2tError::validation(
            "control_char",
            "custom prompt file contains forbidden control characters",
        ));
    }

    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase();

    if ext == "json" {
        let doc: CustomPromptDocument = serde_json::from_str(text)
            .map_err(|e| H2tError::validation("bad_json", format!("invalid preset JSON: {e}")))?;
        let id = validate_preset_id(override_id.unwrap_or(&doc.id))?;
        let name_zh = override_name
            .map(ToString::to_string)
            .unwrap_or(doc.name_zh);
        if doc.system_prompt.trim().is_empty() {
            return Err(H2tError::validation_field(
                "empty_prompt",
                "systemPrompt",
                "systemPrompt must not be empty",
            ));
        }
        return Ok(AgentPreset {
            id,
            character_name_zh: doc.character_name_zh,
            character_name_en: doc.character_name_en,
            name_zh,
            name_en: doc.name_en,
            audience: doc.audience,
            tagline: doc.tagline,
            inject_world_lore: doc.inject_world_lore,
            default_voice_pack: doc.default_voice_pack,
            default_costume: doc.default_costume,
            default_tint: doc.default_tint,
            combat_style: doc.combat_style,
            system_prompt: doc.system_prompt,
            builtin: false,
            source_path: Some(path.to_path_buf()),
        });
    }

    // Markdown (with optional YAML frontmatter)
    let (meta_map, body) = split_frontmatter(text);
    if body.trim().is_empty() {
        return Err(H2tError::validation(
            "empty_prompt",
            "markdown prompt body must not be empty",
        ));
    }
    let stem = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("custom-agent")
        .to_ascii_lowercase()
        .chars()
        .map(|c| {
            if c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-' || c == '_' {
                c
            } else {
                '-'
            }
        })
        .collect::<String>();

    let raw_id = override_id
        .or_else(|| meta_map.get("id").map(String::as_str))
        .unwrap_or(&stem);
    let id = validate_preset_id(raw_id)?;
    let character_name_zh = meta_map.get("character_name_zh").cloned().unwrap_or_default();
    let character_name_en = meta_map.get("character_name_en").cloned().unwrap_or_default();
    let name_zh = override_name
        .map(ToString::to_string)
        .or_else(|| meta_map.get("name_zh").cloned())
        .unwrap_or_else(|| id.clone());
    let name_en = meta_map
        .get("name_en")
        .cloned()
        .unwrap_or_else(|| id.clone());
    let audience = meta_map
        .get("audience")
        .cloned()
        .unwrap_or_else(|| "自定义玩家预设".to_string());
    let inject_world_lore = meta_map
        .get("inject_world_lore")
        .map(|v| v == "true")
        .unwrap_or(true);
    let default_voice_pack = meta_map
        .get("default_voice_pack")
        .cloned()
        .unwrap_or_else(|| "moyuan_guide".to_string());
    let default_costume = meta_map
        .get("default_costume")
        .cloned()
        .unwrap_or_else(|| "default".to_string());
    let default_tint = meta_map
        .get("default_tint")
        .cloned()
        .unwrap_or_else(|| "emerald".to_string());
    let preferred_range_px = meta_map
        .get("preferred_range_px")
        .and_then(|v| v.parse::<u32>().ok())
        .unwrap_or(240);
    let primary_skill = meta_map
        .get("primary_skill")
        .cloned()
        .unwrap_or_else(|| "attack".to_string());
    let use_cast = meta_map
        .get("use_cast")
        .map(|v| v == "true")
        .unwrap_or(true);
    let use_special = meta_map
        .get("use_special")
        .map(|v| v == "true")
        .unwrap_or(true);

    Ok(AgentPreset {
        id,
        character_name_zh,
        character_name_en,
        name_zh,
        name_en,
        audience,
        tagline: "玩家自定义 Markdown 人格提示词".to_string(),
        inject_world_lore,
        default_voice_pack,
        default_costume,
        default_tint,
        combat_style: CombatStyle {
            preferred_range_px,
            primary_skill,
            use_cast,
            use_special,
            summary: "自定义战术配置".to_string(),
        },
        system_prompt: body.trim().to_string(),
        builtin: false,
        source_path: Some(path.to_path_buf()),
    })
}

fn split_frontmatter(text: &str) -> (BTreeMap<String, String>, &str) {
    let mut map = BTreeMap::new();
    let Some(rest) = text.strip_prefix("---\n").or_else(|| text.strip_prefix("---\r\n")) else {
        return (map, text);
    };
    if let Some(end_idx) = rest.find("\n---") {
        let header = &rest[..end_idx];
        let after = &rest[end_idx + 4..];
        let body = after
            .strip_prefix("\r\n")
            .or_else(|| after.strip_prefix('\n'))
            .unwrap_or(after);
        for line in header.lines() {
            if let Some((k, v)) = line.split_once(':') {
                let key = k.trim().to_string();
                let val = v.trim().trim_matches('"').to_string();
                if !key.is_empty() {
                    map.insert(key, val);
                }
            }
        }
        return (map, body);
    }
    (map, text)
}

/// Imports a custom JSON/Markdown prompt file into `<config_dir>/presets/<id>.json`.
pub fn import_custom_preset_to_dir(
    source_path: &Path,
    presets_dir: &Path,
    override_id: Option<&str>,
    override_name: Option<&str>,
) -> H2tResult<(AgentPreset, PathBuf)> {
    let mut preset = load_custom_prompt_file(source_path, override_id, override_name)?;
    fs::create_dir_all(presets_dir)?;
    let stored = presets_dir.join(format!("{}.json", preset.id));
    export_preset(&preset, &stored, ExportFormat::Json)?;
    preset.source_path = Some(stored.clone());
    Ok((preset, stored))
}

/// Resolves the character display name of an AI companion for the requested language,
/// using `preferred_name` if supplied, then `preset.default_character_name(lang)`.
pub fn resolve_preset_character_name(
    preset_id: &str,
    custom_map: &BTreeMap<String, PathBuf>,
    preferred_name: Option<&str>,
    lang: Option<&str>,
) -> String {
    if let Some(pref) = preferred_name.map(str::trim).filter(|s| !s.is_empty()) {
        return pref.to_string();
    }
    if let Ok(preset) = find_preset(preset_id, custom_map) {
        let resolved = preset.default_character_name(lang).trim();
        if !resolved.is_empty() {
            return resolved.to_string();
        }
    }
    let trimmed = preset_id.trim();
    if !trimmed.is_empty() {
        trimmed.to_string()
    } else {
        "AI Companion".to_string()
    }
}

/// Resolves the display name of an AI companion using the preset's natural character name
/// (never prefixing with the host's player name or reading out menu role tags).
pub fn resolve_preset_display_name(
    preset_id: &str,
    custom_map: &BTreeMap<String, PathBuf>,
    preferred_name: Option<&str>,
) -> String {
    resolve_preset_character_name(preset_id, custom_map, preferred_name, None)
}
