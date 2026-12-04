use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use crate::error::{H2tError, H2tResult};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CostumeEntry {
    pub id: String,
    pub name_zh: String,
    pub name_en: String,
    pub texture_path: String,
    pub description: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TintEntry {
    pub id: String,
    pub name_zh: String,
    pub rgba: [u8; 4],
    pub hex: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SeatDefaultAppearance {
    pub seat: u8,
    pub costume: String,
    pub tint: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SeatAppearanceOverride {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub costume: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tint: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct AppearanceConfig {
    pub costume: String,
    pub tint: String,
    pub seat_ring: bool,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub seat_overrides: BTreeMap<u8, SeatAppearanceOverride>,
}

impl Default for AppearanceConfig {
    fn default() -> Self {
        Self {
            costume: "default".to_string(),
            tint: "emerald".to_string(),
            seat_ring: true,
            seat_overrides: BTreeMap::new(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct AppearanceCatalog {
    pub costumes: Vec<CostumeEntry>,
    pub tints: Vec<TintEntry>,
    pub seat_defaults: Vec<SeatDefaultAppearance>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ResolvedSeatAppearance {
    pub seat: u8,
    pub costume: String,
    pub texture_path: String,
    pub tint: String,
    pub rgba: [u8; 4],
    pub seat_ring: bool,
}

/// D120 exact 9 retail Melinoe textures (1 default + 8 Arachne dresses).
pub fn costume_catalog() -> Vec<CostumeEntry> {
    vec![
        CostumeEntry {
            id: "default".into(),
            name_zh: "冥界原装礼服".into(),
            name_en: "Default Melinoe".into(),
            texture_path: "".into(),
            description: "原版墨利诺厄默认外观 (CostumeData.Costume_Default)".into(),
        },
        CostumeEntry {
            id: "arachne_a".into(),
            name_zh: "绯红蛛丝礼服 A".into(),
            name_en: "Arachne Armor A (Scarlet)".into(),
            texture_path: "Models/Melinoe/Melinoe_ArachneArmorA".into(),
            description: "阿剌克涅编织礼服 A — 绯红暗金纹饰".into(),
        },
        CostumeEntry {
            id: "arachne_b".into(),
            name_zh: "天青蛛丝礼服 B".into(),
            name_en: "Arachne Armor B (Azure)".into(),
            texture_path: "Models/Melinoe/Melinoe_ArachneArmorB".into(),
            description: "阿剌克涅编织礼服 B — 冰蓝银丝纹饰".into(),
        },
        CostumeEntry {
            id: "arachne_c".into(),
            name_zh: "曜金蛛丝礼服 C".into(),
            name_en: "Arachne Armor C (Gilded)".into(),
            texture_path: "Models/Melinoe/Melinoe_ArachneArmorC".into(),
            description: "阿剌克涅编织礼服 C — 鎏金暮光纹饰".into(),
        },
        CostumeEntry {
            id: "arachne_d".into(),
            name_zh: "暮紫蛛丝礼服 D".into(),
            name_en: "Arachne Armor D (Violet)".into(),
            texture_path: "Models/Melinoe/Melinoe_ArachneArmorD".into(),
            description: "阿剌克涅编织礼服 D — 幽紫星纱纹饰".into(),
        },
        CostumeEntry {
            id: "arachne_e".into(),
            name_zh: "琥珀蛛丝礼服 E".into(),
            name_en: "Arachne Armor E (Amber)".into(),
            texture_path: "Models/Melinoe/Melinoe_ArachneArmorE".into(),
            description: "阿剌克涅编织礼服 E — 暖橙火焰纹饰".into(),
        },
        CostumeEntry {
            id: "arachne_f".into(),
            name_zh: "蔷薇蛛丝礼服 F".into(),
            name_en: "Arachne Armor F (Rose)".into(),
            texture_path: "Models/Melinoe/Melinoe_ArachneArmorF".into(),
            description: "阿剌克涅编织礼服 F — 玫红织锦纹饰".into(),
        },
        CostumeEntry {
            id: "arachne_g".into(),
            name_zh: "翠影蛛丝礼服 G".into(),
            name_en: "Arachne Armor G (Verdant)".into(),
            texture_path: "Models/Melinoe/Melinoe_ArachneArmorG".into(),
            description: "阿剌克涅编织礼服 G — 荧绿林影纹饰".into(),
        },
        CostumeEntry {
            id: "arachne_h".into(),
            name_zh: "幽月蛛丝礼服 H".into(),
            name_en: "Arachne Armor H (Moonlit)".into(),
            texture_path: "Models/Melinoe/Melinoe_ArachneArmorH".into(),
            description: "阿剌克涅编织礼服 H — 月白幽光纹饰".into(),
        },
    ]
}

/// D120 exact 8 named outline/ring tints matching `src/client/appearance.lua`.
pub fn tint_catalog() -> Vec<TintEntry> {
    vec![
        TintEntry {
            id: "emerald".into(),
            name_zh: "翡翠绿".into(),
            rgba: [0, 255, 175, 255],
            hex: "#00FFAF".into(),
        },
        TintEntry {
            id: "ice".into(),
            name_zh: "冰晶蓝".into(),
            rgba: [120, 200, 255, 255],
            hex: "#78C8FF".into(),
        },
        TintEntry {
            id: "violet".into(),
            name_zh: "星影紫".into(),
            rgba: [170, 110, 255, 255],
            hex: "#AA6EFF".into(),
        },
        TintEntry {
            id: "crimson".into(),
            name_zh: "绯焰红".into(),
            rgba: [255, 60, 80, 255],
            hex: "#FF3C50".into(),
        },
        TintEntry {
            id: "gold".into(),
            name_zh: "曜月金".into(),
            rgba: [255, 205, 52, 255],
            hex: "#FFCD34".into(),
        },
        TintEntry {
            id: "orange".into(),
            name_zh: "琥珀橙".into(),
            rgba: [255, 140, 30, 255],
            hex: "#FF8C1E".into(),
        },
        TintEntry {
            id: "rose".into(),
            name_zh: "蔷薇粉".into(),
            rgba: [255, 105, 200, 255],
            hex: "#FF69C8".into(),
        },
        TintEntry {
            id: "lime".into(),
            name_zh: "青柠绿".into(),
            rgba: [170, 255, 60, 255],
            hex: "#AAFF3C".into(),
        },
    ]
}

/// D120 exact 8-seat modulo defaults matching `Appearance.SEAT_DEFAULTS`.
pub fn seat_defaults() -> Vec<SeatDefaultAppearance> {
    vec![
        SeatDefaultAppearance {
            seat: 1,
            costume: "default".into(),
            tint: "emerald".into(),
        },
        SeatDefaultAppearance {
            seat: 2,
            costume: "arachne_b".into(),
            tint: "ice".into(),
        },
        SeatDefaultAppearance {
            seat: 3,
            costume: "arachne_d".into(),
            tint: "violet".into(),
        },
        SeatDefaultAppearance {
            seat: 4,
            costume: "arachne_a".into(),
            tint: "crimson".into(),
        },
        SeatDefaultAppearance {
            seat: 5,
            costume: "arachne_c".into(),
            tint: "gold".into(),
        },
        SeatDefaultAppearance {
            seat: 6,
            costume: "arachne_e".into(),
            tint: "orange".into(),
        },
        SeatDefaultAppearance {
            seat: 7,
            costume: "arachne_f".into(),
            tint: "rose".into(),
        },
        SeatDefaultAppearance {
            seat: 8,
            costume: "arachne_g".into(),
            tint: "lime".into(),
        },
    ]
}

pub fn full_catalog() -> AppearanceCatalog {
    AppearanceCatalog {
        costumes: costume_catalog(),
        tints: tint_catalog(),
        seat_defaults: seat_defaults(),
    }
}

pub fn validate_costume_id(id: &str) -> H2tResult<()> {
    if costume_catalog().iter().any(|c| c.id == id) {
        Ok(())
    } else {
        Err(H2tError::validation_field(
            "unknown_costume",
            "costume",
            format!(
                "unknown costume {id:?}; expected one of default, arachne_a..arachne_h"
            ),
        ))
    }
}

/// Parses a named D120 tint or `#RRGGBB` / `RRGGBB` hex string into RGBA.
pub fn parse_color(value: &str) -> H2tResult<[u8; 4]> {
    let trimmed = value.trim();
    if let Some(entry) = tint_catalog()
        .into_iter()
        .find(|t| t.id.eq_ignore_ascii_case(trimmed))
    {
        return Ok(entry.rgba);
    }
    let hex_str = trimmed.strip_prefix('#').unwrap_or(trimmed);
    if hex_str.len() == 6 && hex_str.chars().all(|c| c.is_ascii_hexdigit()) {
        let r = u8::from_str_radix(&hex_str[0..2], 16).unwrap_or(0);
        let g = u8::from_str_radix(&hex_str[2..4], 16).unwrap_or(0);
        let b = u8::from_str_radix(&hex_str[4..6], 16).unwrap_or(0);
        return Ok([r, g, b, 255]);
    }
    Err(H2tError::validation_field(
        "invalid_color",
        "tint",
        format!(
            "invalid tint/color {value:?}; expected a named tint (emerald|ice|violet|crimson|gold|orange|rose|lime) or #RRGGBB"
        ),
    ))
}

pub fn texture_for_costume(id: &str) -> H2tResult<String> {
    costume_catalog()
        .into_iter()
        .find(|c| c.id == id)
        .map(|c| c.texture_path)
        .ok_or_else(|| {
            H2tError::validation_field("unknown_costume", "costume", format!("unknown costume {id:?}"))
        })
}

/// Resolves effective appearance for a 1-based seat number following D120 precedence.
pub fn resolve_seat_appearance(seat: u8, cfg: &AppearanceConfig) -> H2tResult<ResolvedSeatAppearance> {
    if seat == 0 {
        return Err(H2tError::validation_field(
            "invalid_seat",
            "seat",
            "seat number must be >= 1",
        ));
    }
    let defaults = seat_defaults();
    let idx = ((seat - 1) as usize) % defaults.len();
    let mut costume = defaults[idx].costume.clone();
    let mut tint = defaults[idx].tint.clone();

    if seat == 1 {
        if validate_costume_id(&cfg.costume).is_ok() {
            costume = cfg.costume.clone();
        }
        if parse_color(&cfg.tint).is_ok() {
            tint = cfg.tint.clone();
        }
    }
    if let Some(ov) = cfg.seat_overrides.get(&seat) {
        if let Some(c) = &ov.costume {
            validate_costume_id(c)?;
            costume = c.clone();
        }
        if let Some(t) = &ov.tint {
            parse_color(t)?;
            tint = t.clone();
        }
    }

    let rgba = parse_color(&tint)?;
    let texture_path = texture_for_costume(&costume)?;
    Ok(ResolvedSeatAppearance {
        seat,
        costume,
        texture_path,
        tint,
        rgba,
        seat_ring: cfg.seat_ring,
    })
}
