//! Cross-platform core business logic for the Hades2Together v0.1.0 launcher (D116).
//!
//! Zero GUI dependencies: shared cleanly by the Unix-style `h2t` CLI (`h2t-cli`)
//! and the thin Tauri 2 desktop presenter (`src-tauri`).

pub mod agent;
pub mod appearance;
pub mod bridge;
pub mod config;
pub mod env;
pub mod error;
pub mod lobby;
pub mod obs;
pub mod ring_log;
pub mod room;
pub mod runtime;
pub mod save;
pub mod session_log;
pub mod steam;
pub mod update;
pub mod voice;
pub mod voice_models;

pub use error::{ExitCode, H2tError, H2tResult};

/// Semantic version of the Hades2Together launcher workspace.
pub const LAUNCHER_VERSION: &str = env!("CARGO_PKG_VERSION");

/// Steam AppID for Hades II.
pub const HADES2_STEAM_APP_ID: u32 = 1145350;
