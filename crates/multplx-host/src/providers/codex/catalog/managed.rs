//! Preserve the transport checks of a thread-bound managed server. Do not
//! reuse native discovery projection, which may omit malformed tools.
use super::*;

#[derive(Deserialize)]
struct Page<'a> {
    #[serde(borrow)]
    data: Rows<'a, 1>,
    #[serde(rename = "nextCursor", borrow)]
    next_cursor: &'a RawValue,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Managed<'a> {
    #[serde(borrow)]
    name: &'a RawValue,
    plugin_id: Option<IgnoredAny>,
    environment_id: Option<IgnoredAny>,
    http_origin: Option<&'a RawValue>,
    #[serde(default, deserialize_with = "present", borrow)]
    http_url: Option<&'a RawValue>,
    runtime_status: Option<&'a RawValue>,
    auth_status: Option<&'a RawValue>,
    #[serde(default, deserialize_with = "present", borrow)]
    tools_error: Option<&'a RawValue>,
    tools: Option<&'a RawValue>,
}

fn field(raw: &RawValue) -> Value {
    // Null is meaningful for transport and cursor checks. Preserve invalid
    // or oversized values as a non-string, non-null rejection marker.
    if raw.get() == "null" {
        return Value::Null;
    }
    if raw.get().len() <= 6 * 4096 + 2
        && let Ok(value) = serde_json::from_str::<String>(raw.get())
    {
        return Value::String(value);
    }
    Value::Bool(false)
}

fn names(raw: &RawValue) -> Option<Value> {
    #[derive(Deserialize)]
    struct Name<'a> {
        #[serde(borrow)]
        name: &'a RawValue,
    }
    let entries: Tools = serde_json::from_str(raw.get()).ok()?;
    if entries.omitted || entries.rows.len() > mcp::MAX_TOOLS {
        return None;
    }
    let mut tools = serde_json::Map::new();
    for (key, value) in entries.rows {
        let item: Name = serde_json::from_str(value.get()).ok()?;
        if small(Some(item.name))? != key || tools.contains_key(&key) {
            return None;
        }
        let name = json!({"name":key});
        tools.insert(key, name);
    }
    Some(Value::Object(tools))
}

pub(super) fn project(raw: &RawValue) -> Option<Value> {
    let page: Page = serde_json::from_str(raw.get()).ok()?;
    let server: Managed = serde_json::from_str(page.data.0.first()?.get()).ok()?;
    let mut projected = json!({
        "name":field(server.name),
        "httpOrigin":server.http_origin.map(field),
        "pluginId":server.plugin_id.map(|_| true),
        "environmentId":server.environment_id.map(|_| true),
        "runtimeStatus":server.runtime_status.map(field),
        "authStatus":server.auth_status.map(field),
        "toolsError":server.tools_error.is_none_or(|v| v.get() != "null").then_some(true),
        "tools":server.tools.and_then(names)
    });
    if let Some(url) = server.http_url {
        projected["httpUrl"] = field(url);
    }
    Some(json!({"data":[projected],"nextCursor":field(page.next_cursor)}))
}

// Preserve explicit account and organization denials even if an error
// includes an oversized diagnostic. Never retain the raw diagnostic.
pub(super) fn error(raw: &RawValue) -> Value {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Failure<'a> {
        #[serde(borrow)]
        codex_error_info: Option<&'a RawValue>,
        data: Option<&'a RawValue>,
        code: Option<&'a RawValue>,
    }
    let Ok(failure) = serde_json::from_str::<Failure>(raw.get()) else {
        return Value::Null;
    };
    let info = failure.codex_error_info.or_else(|| {
        serde_json::from_str::<Failure>(failure.data?.get())
            .ok()?
            .codex_error_info
    });
    json!({"codexErrorInfo":small(info),"code":failure.code.filter(|code| code.get()=="401").map(|_|401)})
}
