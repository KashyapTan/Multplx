use super::*;

/// A single-mount cleanup can never degrade into a whole-viewer release.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(try_from = "String")]
pub struct WidgetMountToken(pub(crate) String);

impl TryFrom<String> for WidgetMountToken {
    type Error = &'static str;

    fn try_from(value: String) -> Result<Self, Self::Error> {
        if value.len() != 32
            || !value
                .bytes()
                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
        {
            return Err("invalid widget mount token");
        }
        Ok(Self(value))
    }
}

impl std::fmt::Debug for WidgetMountToken {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("[widget mount]")
    }
}

/// Private app operations. The bridge forwards only Call, supplying a token
/// from its own frame table. No public operation accepts authoring input.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub enum WidgetRequest {
    Catalog {},
    JiraReview {},
    LiveReady {
        token: String,
    },
    Manage {
        request: serde_json::Value,
    },
    Mount {
        id: String,
        revision: u64,
        surface: String,
        preview: bool,
    },
    PreviewResult {
        token: String,
        ok: bool,
    },
    RuntimeError {
        token: String,
    },
    Unmount {
        token: String,
    },
    Call {
        token: String,
        method: String,
        // Preserve document keys through the native client's case conversion.
        args_json: String,
    },
}

impl std::fmt::Debug for WidgetRequest {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("[widget request]")
    }
}

// None is the single foreground owner. The XPC listener assigns one UUID
// per authenticated connection and rejects application-supplied scopes.
pub(super) fn validate_viewer(viewer: Option<&str>) -> Result<(), String> {
    if let Some(id) = viewer
        && (id.len() != 36
            || !id.bytes().enumerate().all(|(i, b)| {
                if matches!(i, 8 | 13 | 18 | 23) {
                    b == b'-'
                } else {
                    b.is_ascii_hexdigit()
                }
            }))
    {
        return Err("Invalid widget viewer.".into());
    }
    Ok(())
}

impl WidgetRequest {
    pub(crate) fn token(&self) -> Option<&str> {
        match self {
            Self::LiveReady { token }
            | Self::RuntimeError { token }
            | Self::Unmount { token }
            | Self::PreviewResult { token, .. }
            | Self::Call { token, .. } => Some(token),
            Self::Catalog {} | Self::JiraReview {} | Self::Manage { .. } | Self::Mount { .. } => {
                None
            }
        }
    }

    pub(super) fn validate(&self) -> Result<(), String> {
        let valid = match self {
            Self::Catalog {} | Self::JiraReview {} => true,
            Self::Manage { request } => request.is_object() && request.to_string().len() <= 4096,
            Self::Mount { id, surface, .. } => id.len() <= 48 && surface.len() <= 32,
            Self::LiveReady { token }
            | Self::PreviewResult { token, .. }
            | Self::RuntimeError { token }
            | Self::Unmount { token } => token.len() <= 64,
            Self::Call {
                token,
                method,
                args_json,
            } => token.len() <= 64 && method.len() <= 64 && args_json.len() <= 128 * 1024,
        };
        valid
            .then_some(())
            .ok_or_else(|| "Invalid widget request.".into())
    }
}
