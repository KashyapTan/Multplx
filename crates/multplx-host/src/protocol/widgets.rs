use super::*;
use crate::widgets::{private_feed, store::private_name};
use zeroize::Zeroize;

fn lower_hex(value: &str, bytes: usize) -> bool {
    value.len() == bytes
        && value
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

/// A single-mount cleanup can never degrade into a whole-viewer release.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(try_from = "String")]
pub struct WidgetMountToken(pub(crate) String);

impl TryFrom<String> for WidgetMountToken {
    type Error = &'static str;

    fn try_from(value: String) -> Result<Self, Self::Error> {
        if !lower_hex(&value, 32) {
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

// Protect the bearer independently so a failed decode of a later field
// also erases it. Neither this input nor its enclosing request is serializable.
#[derive(Clone, PartialEq, Eq, Deserialize)]
#[serde(transparent)]
pub(crate) struct WidgetBearer(pub(crate) String);

impl Drop for WidgetBearer {
    fn drop(&mut self) {
        self.0.zeroize();
    }
}

impl std::fmt::Debug for WidgetBearer {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("[private widget credential]")
    }
}

#[derive(Clone, PartialEq, Eq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WidgetPrivateRead {
    pub(crate) token: WidgetMountToken,
    pub(crate) id: String,
    pub(crate) version: u64,
    pub(crate) generation: u64,
    pub(crate) release_digest: String,
    pub(crate) name: String,
    pub(crate) fields: Vec<String>,
    pub(crate) url: String,
    pub(crate) credential_revision: String,
    pub(crate) bearer: WidgetBearer,
}

impl std::fmt::Debug for WidgetPrivateRead {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("[private widget read]")
    }
}

impl WidgetPrivateRead {
    pub(crate) fn valid(&self) -> bool {
        (1..=48).contains(&self.id.len())
            && self.version > 0
            && self.generation > 0
            && lower_hex(&self.release_digest, 64)
            && private_name(&self.name)
            && uuid(&self.credential_revision)
            && private_feed::valid_bearer(&self.bearer.0)
            && private_feed::validate(&self.url, &self.fields)
            && !self.url.contains(&self.bearer.0)
            && !self.fields.iter().any(|name| name.contains(&self.bearer.0))
    }
}

/// Only native code can supply a mount token or a one-operation grant.
/// Frame arguments never carry a credential, a receipt or a destination.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub enum WidgetRequest {
    Catalog {},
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
    #[serde(skip_serializing)]
    PrivateRead(Box<WidgetPrivateRead>),
    #[serde(skip_serializing)]
    PrivatePoll {
        token: WidgetMountToken,
        receipt: String,
        credential_revision: String,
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

fn uuid(id: &str) -> bool {
    id.len() == 36
        && id.bytes().enumerate().all(|(i, b)| {
            if matches!(i, 8 | 13 | 18 | 23) {
                b == b'-'
            } else {
                b.is_ascii_hexdigit()
            }
        })
}

// None is the single foreground owner. The XPC listener assigns one UUID
// per authenticated connection and rejects application-supplied scopes.
pub(super) fn validate_viewer(viewer: Option<&str>) -> Result<(), String> {
    if !viewer.is_none_or(uuid) {
        return Err("Invalid widget viewer.".into());
    }
    Ok(())
}

impl WidgetRequest {
    pub(crate) fn token(&self) -> Option<&str> {
        match self {
            Self::PrivateRead(read) => Some(&read.token.0),
            Self::PrivatePoll { token, .. } => Some(&token.0),
            Self::LiveReady { token }
            | Self::RuntimeError { token }
            | Self::Unmount { token }
            | Self::PreviewResult { token, .. }
            | Self::Call { token, .. } => Some(token),
            Self::Catalog {} | Self::Manage { .. } | Self::Mount { .. } => None,
        }
    }

    pub(super) fn validate(&self) -> Result<(), String> {
        let valid = match self {
            Self::Catalog {} => true,
            Self::Manage { request } => request.is_object() && request.to_string().len() <= 4096,
            Self::Mount { id, surface, .. } => id.len() <= 48 && surface.len() <= 32,
            Self::LiveReady { token }
            | Self::PreviewResult { token, .. }
            | Self::RuntimeError { token }
            | Self::Unmount { token } => token.len() <= 64,
            Self::PrivateRead(read) => read.valid(),
            Self::PrivatePoll {
                receipt,
                credential_revision,
                ..
            } => lower_hex(receipt, 32) && uuid(credential_revision),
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
