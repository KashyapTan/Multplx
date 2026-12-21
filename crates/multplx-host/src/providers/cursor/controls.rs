//! ACP config IDs own values. A category can contain many unrelated IDs.
use super::*;
use crate::protocol::ModelControl;
use std::collections::{BTreeMap, BTreeSet};

pub(super) struct Selector {
    pub id: String,
    pub current: String,
    pub values: Vec<String>,
    boolean: bool,
}

impl Selector {
    pub fn value(&self, expected: &str) -> Value {
        if self.boolean {
            json!(expected == "true")
        } else {
            json!(expected)
        }
    }
}

fn text(value: &Value) -> Option<&str> {
    value
        .as_str()
        .filter(|s| !s.trim().is_empty() && s.len() <= 256 && !s.chars().any(char::is_control))
}

fn choices(
    options: &Value,
    path: &mut Vec<String>,
    groups: &mut BTreeMap<String, Vec<String>>,
    values: &mut Vec<String>,
    seen: &mut BTreeSet<String>,
) -> Option<()> {
    if path.len() > 8 {
        return None;
    }
    for item in options.as_array()? {
        if item.get("options").is_some() {
            let label = text(&item["name"]).or_else(|| text(&item["group"]))?;
            path.push(label.into());
            choices(&item["options"], path, groups, values, seen)?;
            path.pop();
        } else {
            let Some(value) = item
                .as_str()
                .or_else(|| item["value"].as_str())
                .filter(|s| identifier(s))
            else {
                continue;
            };
            if !seen.insert(value.into()) {
                continue;
            }
            if values.len() >= 4096 {
                return None;
            }
            values.push(value.into());
            if !path.is_empty() {
                groups.insert(value.into(), path.clone());
            }
        }
    }
    Some(())
}

fn parse(option: &Value) -> Option<ModelControl> {
    let id = field(option, "id").ok().or_else(|| {
        option["category"]
            .as_str()
            .filter(|s| *s == "model" && option.get("id").is_none())
    })?;
    let mut control = ModelControl {
        id: id.into(),
        name: text(&option["name"]).unwrap_or(id).into(),
        category: text(&option["category"]).map(str::to_owned),
        current: None,
        values: vec![],
        groups: BTreeMap::new(),
    };
    match option["type"].as_str() {
        Some("select") => {
            let current = field(option, "currentValue").ok()?;
            let mut values = BTreeSet::new();
            choices(
                &option["options"],
                &mut vec![],
                &mut control.groups,
                &mut control.values,
                &mut values,
            )?;
            if !values.contains(current) {
                return None;
            }
            control.current = Some(current.into());
        }
        Some("boolean") => {
            control.current = Some(option["currentValue"].as_bool()?.to_string());
            control.values = vec!["false".into(), "true".into()];
        }
        _ => {} // No value is sent for unknown optional types.
    }
    Some(control)
}

fn options(source: &Value) -> &[Value] {
    source["configOptions"]
        .as_array()
        .map_or(&[], Vec::as_slice)
}

fn by_id<'a>(source: &'a Value, id: &str) -> Result<Option<&'a Value>, Error> {
    let mut choices = options(source).iter().filter(|option| option["id"] == id);
    let selected = choices.next();
    if choices.next().is_some() {
        return Err(Error::Model);
    }
    Ok(selected)
}

pub(super) fn selector(source: &Value, key: &str) -> Result<Option<Selector>, Error> {
    let mut option = by_id(source, key)?;
    if option.is_none() {
        if key == "effort" {
            for id in ["reasoning_effort", "thought_level"] {
                option = by_id(source, id)?;
                if option.is_some() {
                    break;
                }
            }
        } else if matches!(key, "mode" | "model") {
            // Legacy agents can give mode/model a vendor-prefixed ID.
            let mut candidates = options(source).iter().filter(|o| o["category"] == key);
            option = candidates.next();
            if candidates.next().is_some() {
                return Err(Error::Model);
            }
        }
    }
    let Some(option) = option else {
        return Ok(None);
    };
    // A session snapshot replaces the catalog. A previously harmless ID
    // may now refer to a privileged control. Reject before issuing any set.
    if let Some(category @ ("mode" | "model" | "auth")) = option["category"].as_str()
        && (category == "auth" || category != key)
    {
        return Err(Error::Model);
    }
    let c = parse(option).ok_or(Error::Model)?;
    Ok(Some(Selector {
        id: c.id,
        current: c.current.ok_or(Error::Model)?,
        values: c.values,
        boolean: option["type"] == "boolean",
    }))
}

pub(super) fn extra(source: &Value) -> Vec<ModelControl> {
    let mut seen = BTreeSet::new();
    let mut result = vec![];
    let effort = selector(source, "effort").ok().flatten();

    for option in options(source) {
        let Ok(id) = field(option, "id") else {
            continue;
        };
        if !seen.insert(id)
            || id == "effort"
            || effort.as_ref().is_some_and(|c| c.id == id)
            || matches!(id, "model" | "mode" | "auth")
            || matches!(option["category"].as_str(), Some("model" | "mode" | "auth"))
        {
            continue;
        }
        let mut control = parse(option).unwrap_or_else(|| ModelControl {
            id: id.into(),
            name: id.into(),
            category: None,
            current: None,
            values: vec![],
            groups: BTreeMap::new(),
        });
        if control.values.len() > 128 || by_id(source, id).is_err() {
            control.values.clear();
            control.groups.clear();
            control.current = None;
        }
        result.push(control);
        if result.len() >= 128 {
            break;
        }
    }
    result
}

pub(super) fn validate_options(source: &Value, config: &Config) -> Result<(), Error> {
    if config.options.is_empty() {
        return Ok(());
    }
    let controls = extra(source);
    for (id, value) in &config.options {
        if !controls
            .iter()
            .any(|option| &option.id == id && option.values.contains(value))
        {
            return Err(Error::Model);
        }
    }
    Ok(())
}
