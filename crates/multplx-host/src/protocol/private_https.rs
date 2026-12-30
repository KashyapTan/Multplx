//! Inbound only, on the authenticated app command channel. The agent's
//! separate permission request cannot supply a destination or a credential.
use super::Target;
use crate::widgets::private_feed;
use serde::{Deserialize, Deserializer};
use std::{fmt, sync::Arc};
use zeroize::Zeroizing;

#[derive(Clone, PartialEq, Eq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PrivateHttpsExecute {
    pub(crate) id: String,
    pub(crate) actor: Target,
    pub(crate) claim_id: String,
    credential_revision: String,
    url: String,
    #[serde(deserialize_with = "authorization")]
    bearer: Arc<Zeroizing<String>>,
}

// The host and its short-lived worker share one allocation.
// This is also wiped if decoding a later field fails.
fn authorization<'de, D: Deserializer<'de>>(input: D) -> Result<Arc<Zeroizing<String>>, D::Error> {
    String::deserialize(input).map(|value| Arc::new(Zeroizing::new(value)))
}

impl fmt::Debug for PrivateHttpsExecute {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str("[private HTTPS action]")
    }
}

fn lower_hex(b: u8) -> bool {
    b.is_ascii_hexdigit() && !b.is_ascii_uppercase()
}

impl PrivateHttpsExecute {
    pub(crate) fn validate(&self) -> Result<(), String> {
        let revision = &self.credential_revision;
        let valid = [&self.id, &self.claim_id]
            .iter()
            .all(|id| id.len() == 32 && id.bytes().all(lower_hex))
            && revision.len() == 36
            && revision.bytes().enumerate().all(|(i, b)| {
                if matches!(i, 8 | 13 | 18 | 23) {
                    b == b'-'
                } else {
                    lower_hex(b)
                }
            })
            && self.actor.validate().is_ok()
            && !self.actor.is_side_chat()
            && private_feed::valid_recipient(&self.url, &self.bearer);
        valid
            .then_some(())
            .ok_or_else(|| "Invalid private action.".into())
    }

    // No raw value accessor. The only use is the fixed, status-only GET.
    pub(crate) fn execute(&self, cancelled: &dyn Fn() -> bool) -> private_feed::Status {
        private_feed::status(&self.url, &self.bearer, cancelled)
    }
}

#[cfg(test)]
mod tests;
