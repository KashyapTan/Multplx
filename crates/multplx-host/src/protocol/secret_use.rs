//! The native review queue carries only opaque IDs, a generated alias and
//! the acting conversation. The executor has its own private command.
use super::*;

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum SecretUse {
    Claim {
        id: String,
        actor: Target,
        route: SecretRoute,
    },
    BeginLocal {
        id: String,
        actor: Target,
        claim_id: String,
    },
    Decline {
        id: String,
        actor: Target,
    },
    Unavailable {
        id: String,
        actor: Target,
    },
    Finish {
        id: String,
        actor: Target,
        claim_id: String,
        status: SecretStatus,
    },
}

impl std::fmt::Debug for SecretUse {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("[private action review]")
    }
}

impl SecretUse {
    pub(crate) fn binding(&self) -> (&str, &Target) {
        match self {
            Self::Claim { id, actor, .. }
            | Self::BeginLocal { id, actor, .. }
            | Self::Decline { id, actor }
            | Self::Unavailable { id, actor }
            | Self::Finish { id, actor, .. } => (id, actor),
        }
    }

    pub(super) fn validate(&self) -> Result<(), String> {
        let valid_id = |s: &str| {
            s.len() == 32
                && s.bytes()
                    .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
        };
        let (id, actor) = self.binding();
        actor.validate()?;
        if !valid_id(id)
            || actor.turn_id.is_none()
            || actor.session_id.is_none()
            || actor.is_side_chat()
            || matches!(self, Self::Finish { claim_id, .. } | Self::BeginLocal { claim_id, .. } if !valid_id(claim_id))
        {
            return Err("Invalid private action review.".into());
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SecretRoute {
    Https,
    Local,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SecretStatus {
    Succeeded,
    Failed,
    Unavailable,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SecretPhase {
    Pending,
    Claimed,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SecretReview {
    pub id: String,
    pub target: Target,
    pub alias: String,
    pub deadline_ms: u64,
    pub phase: SecretPhase,
    pub permission: FileAccess,
    pub principal: String,
}
