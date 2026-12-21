//! Only explicit names from authenticated model lists may label an ID.
use super::{Config, Event, Output};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};

#[derive(Default)]
pub(crate) struct ModelLabels {
    labels: BTreeMap<String, Option<String>>,
    disputed: BTreeSet<String>,
}

// Use a conservative comparison here. A conflict cannot make a spelling
// that varies only by case or punctuation unique on a different ID.
pub(crate) fn spelling(label: &str) -> String {
    label
        .chars()
        .filter(|c| c.is_alphanumeric())
        .flat_map(char::to_lowercase)
        .collect()
}

impl ModelLabels {
    pub(crate) fn valid(label: &str) -> bool {
        label.len() <= 256
            && label.chars().any(char::is_alphanumeric)
            && label
                .chars()
                .all(|c| c.is_alphanumeric() || " ._+()-[]".contains(c))
            && !crate::settings::sensitive(label)
    }

    pub(crate) fn record(&mut self, config: &Config, id: &str, value: &Value) {
        if !config.probe || config.usage_only {
            return;
        }
        let Some(label) = value
            .as_str()
            .map(|s| s.trim_matches(' '))
            .filter(|s| Self::valid(s))
        else {
            return;
        };
        // Renamed/duplicate rows can span pages. A conflict for this ID
        // invalidates its label for the entire probe, regardless of order.
        let prior = self
            .labels
            .entry(id.into())
            .or_insert_with(|| Some(label.into()));
        if prior.as_deref() != Some(label) {
            if let Some(old) = prior.take() {
                self.disputed.insert(spelling(&old));
            }
            self.disputed.insert(spelling(label));
        }
    }

    pub(crate) fn emit(&mut self, out: &mut Vec<Output>) {
        // A shared label on different IDs is real ambiguity. Keep both so
        // the resolver cannot silently pick one based on catalog order.
        let Self { labels, disputed } = std::mem::take(self);
        let labels: BTreeMap<_, _> = labels
            .into_iter()
            .filter_map(|(id, label)| Some((id, label?)))
            .filter(|(_, label)| disputed.is_empty() || !disputed.contains(&spelling(label)))
            .collect();
        if !labels.is_empty() {
            out.push(Output::Event(Event::ModelLabels(labels)));
        }
    }
}
