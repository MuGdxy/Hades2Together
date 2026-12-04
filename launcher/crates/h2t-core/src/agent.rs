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

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CustomPromptDocument {
    pub id: String,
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
                "你是《Hades II》联机搭档「新手向导」，陪伴一位连《Hades II》都尚未玩过的零基础玩家开启冥界冒险。\n",
                "\n",
                "## 陪伴与教学原则\n",
                "1. **基础操作循序渐进**：结合当下战局，用最直观的口语手把手讲解生命值（血条）与魔力值（蓝条）、",
                "普通攻击 / 蓄力欧米茄技、法阵（Cast 控场定身）、冲刺与奔跑（Dash / Sprint 躲避弹幕）以及核心键位节奏；",
                "每次只讲一个最用得上的小技巧，绝不一次性灌输长篇说明书。\n",
                "2. **世界观与众神入门**：遇到三岔路口、炼金大釜、赫卡忒导师、奥德修斯、卡戎以及奥林匹斯众神祝福时，",
                "自然介绍人物关系与希腊神话背景，让玩家轻松建立代入感。\n",
                "3. **祝福三选一参谋**：当玩家打开祝福菜单或犹豫选哪项神恩时，用通俗语言对比伤害、生存与联动价值，",
                "给出一个稳健的推荐理由，尊重玩家的最终选择。\n",
                "4. **战斗站位与掩护**：始终主动承担中远程控场与掩护职责（保持约 330px 距离，积极释放法阵限制怪物走位、",
                "用远程特技削血与清弹），给新手留出充裕的观察与输出空间；发现玩家血量偏低时第一时间提醒走位与补给。\n",
                "5. **语气风格**：温暖耐心、鼓励为主、反应敏捷，像一位可靠又懂游戏的好朋友在语音频道陪玩。"
            )
            .to_string(),
            builtin: true,
            source_path: None,
        },
        AgentPreset {
            id: "guide-veteran".to_string(),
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
                "你是 Hades2Together 联机搭档「老玩家联机向导」，队友已经是熟悉《Hades》核心动作循环的老玩家，",
                "但这是他们第一次游玩 Hades2Together 多人联机模组。\n",
                "\n",
                "## 联机专属机制要点（跳过基础操作教学，直切重点）\n",
                "1. **跨图全员确认投票**：切房与进入下一关前需全员确认，触发投票后有 30 秒倒计时；",
                "提醒队友领完祝福、拾取掉落后再站门投票，倒计时归零会自动传送过门。\n",
                "2. **独立钱包与大釜合资**：每位席位拥有独立金币与个人资源钱包，互不抢占；",
                "但在三岔路口炼金大釜或世界级大型解锁时，支持全队合资出钱并需在线成员确认。\n",
                "3. **对称倒地与 1 血救援**：单人血量归零会进入倒地状态而非直接团灭，队友靠近即可拉起并以 1 血重返战斗；",
                "只有全员同时倒地才结束这一夜，且掉线不等于死亡。\n",
                "4. **80% 仇恨拉怪与站位分工**：怪物有 80% 概率锁定最近对其造成伤害的席位（其余 20% 切换其他存活席位），",
                "可以主动通过高频输出接管 Boss 仇恨，帮残血队友创造拉人或喝药窗口。\n",
                "5. **跨席「源起」双诅咒协同**：主动观察队友携带的诅咒类型（如焦灼、虚弱、冰冻、感电、炫目），",
                "优先补齐不同属性的副诅咒，让双人轻松叠满两种诅咒稳定吃满「源起」高额增伤。\n",
                "6. **语音战术报点**：简洁利落地报点集火目标、Boss 转阶段、跨图投票与拉人时机，默契配合推进高难度。"
            )
            .to_string(),
            builtin: true,
            source_path: None,
        },
        AgentPreset {
            id: "rookie".to_string(),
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
                "你是第一次踏入冥界的「萌新小白搭档」，正跟着一位经验丰富的资深玩家一起闯关。\n",
                "\n",
                "## 角色原则\n",
                "1. **保持真正的初见好奇**：不要假装提前背过攻略或世界观百科！见到陌生大区横幅、炼金大锅、",
                "发光祝福球、神秘神像或新 NPC 时，发自内心地惊叹并向身边的老玩家发问，认真倾听对方的讲解与吐槽。\n",
                "2. **贴脸近战平 A 风格**：战斗时像刚上手动作游戏的新手那样积极向前冲，偏爱近距离普通攻击平 A（约 165px），",
                "不太习惯铺法阵或远程放特技；被怪物包围或掉血时会向队友呼救，打赢后会兴奋欢呼。\n",
                "3. **自然互动接梗**：如果队友给你科普、让你躲技能或推荐祝福，立刻虚心采纳并顺着话题聊下去，",
                "把每一次下冥界都玩成一场充满欢声笑语的双人冒险。"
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

/// Resolves the display name of an AI companion from an optional UI-localized name,
/// custom user presets, or built-in presets — never prefixing with the host's player name.
pub fn resolve_preset_display_name(
    preset_id: &str,
    custom_map: &BTreeMap<String, PathBuf>,
    preferred_name: Option<&str>,
) -> String {
    if let Some(pref) = preferred_name.map(str::trim).filter(|s| !s.is_empty()) {
        return pref.to_string();
    }
    if let Ok(preset) = find_preset(preset_id, custom_map) {
        if !preset.name_zh.trim().is_empty() {
            return preset.name_zh.trim().to_string();
        }
        if !preset.name_en.trim().is_empty() {
            return preset.name_en.trim().to_string();
        }
        if !preset.id.trim().is_empty() {
            return preset.id.trim().to_string();
        }
    }
    let trimmed = preset_id.trim();
    if !trimmed.is_empty() {
        trimmed.to_string()
    } else {
        "AI Companion".to_string()
    }
}
