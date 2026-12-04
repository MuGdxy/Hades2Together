use serde::Serialize;
use thiserror::Error;

/// Deterministic CLI exit codes shared by `h2t-core` and `h2t-cli`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[repr(i32)]
pub enum ExitCode {
    /// Operation succeeded.
    Ok = 0,
    /// General runtime or I/O failure.
    RuntimeError = 1,
    /// Invalid CLI usage or arguments (aligned with clap).
    UsageError = 2,
    /// Schema, URI, config, or domain validation failed.
    ValidationError = 3,
    /// Security policy refusal (Zip-Slip, Saved Games guard, unsafe path/URL).
    SecurityRefusal = 4,
    /// Action requires explicit user confirmation (e.g. missing `--yes` on runtime install).
    AwaitingConfirmation = 5,
    /// Requested resource (preset, voice pack, game install, file) not found.
    NotFound = 6,
    /// External bridge tool (Python memory/debug/HTTP) failed.
    BridgeError = 7,
}

impl ExitCode {
    pub fn as_i32(self) -> i32 {
        self as i32
    }
}

#[derive(Debug, Error)]
pub enum H2tError {
    #[error("validation error [{code}]: {message}")]
    Validation {
        code: String,
        message: String,
        field: Option<String>,
    },

    #[error("security refusal [{code}]: {message}")]
    Security { code: String, message: String },

    #[error("not found [{code}]: {message}")]
    NotFound { code: String, message: String },

    #[error("parse error: {0}")]
    Parse(String),

    #[error("config error: {0}")]
    Config(String),

    #[error("bridge error: {0}")]
    Bridge(String),

    #[error("network error: {0}")]
    Network(String),

    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
}

pub type H2tResult<T> = Result<T, H2tError>;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ErrorPayload {
    pub ok: bool,
    pub code: String,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub field: Option<String>,
    pub exit_code: i32,
}

impl H2tError {
    pub fn validation(code: impl Into<String>, message: impl Into<String>) -> Self {
        Self::Validation {
            code: code.into(),
            message: message.into(),
            field: None,
        }
    }

    pub fn validation_field(
        code: impl Into<String>,
        field: impl Into<String>,
        message: impl Into<String>,
    ) -> Self {
        Self::Validation {
            code: code.into(),
            message: message.into(),
            field: Some(field.into()),
        }
    }

    pub fn security(code: impl Into<String>, message: impl Into<String>) -> Self {
        Self::Security {
            code: code.into(),
            message: message.into(),
        }
    }

    pub fn not_found(code: impl Into<String>, message: impl Into<String>) -> Self {
        Self::NotFound {
            code: code.into(),
            message: message.into(),
        }
    }

    pub fn exit_code(&self) -> ExitCode {
        match self {
            Self::Validation { .. } | Self::Parse(_) => ExitCode::ValidationError,
            Self::Security { .. } => ExitCode::SecurityRefusal,
            Self::NotFound { .. } => ExitCode::NotFound,
            Self::Bridge(_) | Self::Network(_) => ExitCode::BridgeError,
            Self::Config(_) | Self::Io(_) => ExitCode::RuntimeError,
        }
    }

    pub fn code_str(&self) -> &str {
        match self {
            Self::Validation { code, .. } => code,
            Self::Security { code, .. } => code,
            Self::NotFound { code, .. } => code,
            Self::Parse(_) => "parse_error",
            Self::Config(_) => "config_error",
            Self::Bridge(_) => "bridge_error",
            Self::Network(_) => "network_error",
            Self::Io(_) => "io_error",
        }
    }

    pub fn field_str(&self) -> Option<&str> {
        match self {
            Self::Validation { field, .. } => field.as_deref(),
            _ => None,
        }
    }

    pub fn to_payload(&self) -> ErrorPayload {
        ErrorPayload {
            ok: false,
            code: self.code_str().to_string(),
            message: self.to_string(),
            field: self.field_str().map(ToString::to_string),
            exit_code: self.exit_code().as_i32(),
        }
    }
}
