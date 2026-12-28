//! Only project the provider-defined response shape for a live registration.
//! A future restriction must not disappear when a large schema is omitted.
use super::*;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Status<'a> {
    #[serde(borrow)]
    name: &'a RawValue,
    environment_id: Option<&'a RawValue>,
    plugin_id: &'a RawValue,
    runtime_status: &'a RawValue,
    auth_status: &'a RawValue,
    tools_error: &'a RawValue,
    tools: &'a RawValue,
    #[serde(default, deserialize_with = "present")]
    enabled: Option<bool>,
    #[serde(default, deserialize_with = "present")]
    restricted: Option<bool>,
    #[serde(default, deserialize_with = "present")]
    required_human_approval: Option<bool>,
    #[serde(rename = "serverCapabilities")]
    _capabilities: Option<IgnoredAny>,
    #[serde(rename = "toolListMeta")]
    _meta: Option<IgnoredAny>,
    #[serde(rename = "serverInfo")]
    _info: Option<IgnoredAny>,
    #[serde(rename = "resources")]
    _resources: Option<IgnoredAny>,
    #[serde(rename = "resourceTemplates")]
    _templates: Option<IgnoredAny>,
    #[serde(rename = "httpOrigin")]
    _origin: Option<IgnoredAny>,
    #[serde(rename = "httpUrl")]
    _url: Option<IgnoredAny>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Descriptor<'a> {
    #[serde(borrow)]
    name: &'a RawValue,
    annotations: Option<Annotations>,
    #[serde(default, deserialize_with = "present")]
    enabled: Option<bool>,
    #[serde(default, deserialize_with = "present")]
    restricted: Option<bool>,
    #[serde(default, deserialize_with = "present")]
    required_human_approval: Option<bool>,
    #[serde(default, deserialize_with = "present")]
    approval_mode: Option<IgnoredAny>,
    #[serde(rename = "inputSchema")]
    _input: Option<IgnoredAny>,
    #[serde(rename = "outputSchema")]
    _output: Option<IgnoredAny>,
    #[serde(rename = "title")]
    _title: Option<IgnoredAny>,
    #[serde(rename = "icons")]
    _icons: Option<IgnoredAny>,
    #[serde(rename = "description")]
    _description: Option<IgnoredAny>,
    #[serde(rename = "_meta")]
    _meta: Option<IgnoredAny>,
}

#[derive(Deserialize, serde::Serialize)]
#[serde(rename_all = "camelCase")]
struct Annotations {
    destructive_hint: Option<bool>,
    read_only_hint: Option<bool>,
    open_world_hint: Option<bool>,
}

pub(super) fn server(raw: &RawValue) -> Option<Value> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase", deny_unknown_fields)]
    struct Page<'a> {
        #[serde(borrow)]
        data: Rows<'a, 1>,
        next_cursor: &'a RawValue,
    }
    let page: Page = serde_json::from_str(raw.get()).ok()?;
    let row: Status = serde_json::from_str(page.data.0.first()?.get()).ok()?;
    let entries: Tools = serde_json::from_str(row.tools.get()).ok()?;
    if page.next_cursor.get() != "null" || entries.omitted || entries.rows.len() > mcp::MAX_TOOLS {
        return None;
    }
    let mut tools = serde_json::Map::new();
    for (key, value) in entries.rows {
        let descriptor: Descriptor = serde_json::from_str(value.get()).ok()?;
        if small(Some(descriptor.name))? != key || tools.contains_key(&key) {
            return None;
        }
        let mut entry = json!({"name": key});
        if descriptor.enabled == Some(false) || descriptor.restricted == Some(true) {
            entry["enabled"] = json!(false);
        }
        if let Some(annotations) = descriptor.annotations {
            entry["annotations"] = json!(annotations);
        }
        if descriptor.required_human_approval == Some(true) {
            entry["requiredHumanApproval"] = json!(true);
        }
        if descriptor.approval_mode.is_some() {
            entry["approvalMode"] = json!(true);
        }
        tools.insert(key, entry);
    }
    let environment = match row.environment_id {
        Some(v) => Some(small(Some(v))?),
        None => None,
    };
    Some(json!({"data":[{
        "name":small(Some(row.name))?, "environmentId":environment,
        "pluginId":small(Some(row.plugin_id))?,
        "requiredHumanApproval":row.required_human_approval == Some(true),
        "enabled":row.enabled != Some(false) && row.restricted != Some(true),
        "runtimeStatus":small(Some(row.runtime_status)),
        "authStatus":small(Some(row.auth_status)),
        "toolsError":(row.tools_error.get() != "null").then_some(true), "tools":tools
    }],"nextCursor":null}))
}

// A large live push may contain artwork. Only retain explicit revocations.
// Invalid results cannot establish continuing access to any connector.
pub(super) fn revocations(raw: &RawValue) -> Option<Vec<Value>> {
    let page: AppPage = serde_json::from_str(raw.get()).ok()?;
    let mut revoked = vec![];
    for entry in page.data?.0 {
        let app: App = serde_json::from_str(entry.get()).ok()?;
        if app.is_enabled == Some(false) || app.is_accessible == Some(false) {
            let id = small(app.id)?;
            if id.len() > 256 {
                return None;
            }
            revoked.push(json!({"id":id,"isEnabled":false}));
        }
    }
    Some(revoked)
}

pub(super) fn apps(raw: &RawValue) -> Option<Value> {
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Installed<'a> {
        #[serde(borrow)]
        apps: Rows<'a, 32768>,
    }
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Entry<'a> {
        #[serde(borrow)]
        id: &'a RawValue,
        enabled: bool,
        callable: bool,
        #[serde(rename = "runtimeName")]
        _name: Option<IgnoredAny>,
    }
    let page: Installed = serde_json::from_str(raw.get()).ok()?;
    let mut apps = vec![];
    for item in page.apps.0 {
        let app: Entry = serde_json::from_str(item.get()).ok()?;
        let id = small(Some(app.id))?;
        if id.len() > 256 {
            return None;
        }
        apps.push(json!({"id":id,"enabled":app.enabled,"callable":app.callable}));
    }
    Some(json!({"apps":apps}))
}
