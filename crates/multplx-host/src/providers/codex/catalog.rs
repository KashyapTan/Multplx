//! The vendor can send an entire marketplace (including plugin assets) in
//! one JSON line. Leave those assets in the input buffer. Only catalog
//! notifications and replies to matching catalog RPCs get this exception.
use super::*;
mod managed;
mod registration;
use crate::protocol::MAX_FRAME_BYTES;
use crate::providers::common::projection::{Rows, small};
use serde::{Deserialize, Deserializer, de::IgnoredAny};
use serde_json::value::RawValue;

const DECODE: usize = 8 * MAX_FRAME_BYTES;
const NOTIFICATION: usize = 32 * MAX_FRAME_BYTES;
const CATALOG: usize = 96 * MAX_FRAME_BYTES;

#[derive(Deserialize)]
// Ignore additive metadata. Serde still rejects duplicate routing fields.
struct Envelope<'a> {
    #[serde(default, deserialize_with = "present")]
    id: Option<u64>,
    #[serde(default, deserialize_with = "present", borrow)]
    method: Option<&'a str>,
    #[serde(borrow, default, deserialize_with = "present")]
    error: Option<&'a RawValue>,
    #[serde(borrow, default, deserialize_with = "present")]
    result: Option<&'a RawValue>,
    #[serde(borrow, default, deserialize_with = "present")]
    params: Option<&'a RawValue>,
    #[serde(rename = "emittedAtMs")]
    _emitted_at_ms: Option<u64>,
    #[serde(rename = "jsonrpc")]
    _version: Option<IgnoredAny>,
}

fn present<'de, T: Deserialize<'de>, D: Deserializer<'de>>(
    d: D,
) -> std::result::Result<Option<T>, D::Error> {
    T::deserialize(d).map(Some)
}

impl Adapter {
    pub(super) fn catalog_limit(&self) -> usize {
        if self
            .waiting
            .values()
            .chain(self.discovery.expired.values())
            .any(|r| {
                matches!(
                    r,
                    Rpc::Plugins
                        | Rpc::InstalledPlugins
                        | Rpc::Servers
                        | Rpc::Mcp
                        | Rpc::NativeServer
                )
            })
        {
            CATALOG
        } else if self.config.existing_codex.is_none() {
            MAX_FRAME_BYTES
        } else {
            // Full app/list/updated notifications can arrive even in a turn.
            NOTIFICATION
        }
    }

    fn catalog_rpc(&self, id: u64) -> Option<Rpc> {
        self.waiting.get(&id).copied().filter(|rpc| {
            matches!(
                rpc,
                Rpc::Apps
                    | Rpc::Installed
                    | Rpc::Plugins
                    | Rpc::InstalledPlugins
                    | Rpc::Servers
                    | Rpc::NativeSkills
                    | Rpc::Skills
                    | Rpc::Mcp
                    | Rpc::NativeServer
                    | Rpc::NativeApps
            )
        })
    }

    pub fn accepts_large_catalog(&self, frame: &Value) -> bool {
        self.config.existing_codex.is_some()
            && frame.get("error").is_none()
            && (frame.get("method").is_none()
                && frame.get("params").is_none()
                && frame["result"].is_object()
                && frame["id"]
                    .as_u64()
                    .and_then(|id| self.catalog_rpc(id))
                    .is_some()
                || frame["method"] == "app/list/updated"
                    && frame.get("id").is_none()
                    && frame.get("result").is_none()
                    && frame["params"]["data"].is_array())
    }

    pub(super) fn catalog_frame(&mut self, bytes: &[u8]) -> Result<Value> {
        if bytes.len() > self.catalog_limit() {
            return Err(Error::Oversize);
        }
        let envelope: Envelope = serde_json::from_slice(bytes).map_err(|_| Error::Oversize)?;
        if let Some(id) = envelope.id
            && envelope.method.is_none()
            && envelope.params.is_none()
            && envelope.error.is_some() != envelope.result.is_some()
        {
            if matches!(
                self.discovery.expired.get(&id),
                Some(Rpc::Mcp | Rpc::NativeServer | Rpc::NativeApps)
            ) {
                return Ok(json!({"id":id,"result":null}));
            }
            if let Some(rpc @ (Rpc::Mcp | Rpc::NativeServer | Rpc::NativeApps)) =
                self.waiting.get(&id)
            {
                if let Some(error) = envelope.error {
                    return Ok(json!({"id":id,"error":managed::error(error)}));
                }
                let result = match rpc {
                    Rpc::NativeServer => envelope.result.and_then(registration::server),
                    Rpc::NativeApps => envelope.result.and_then(registration::apps),
                    _ => envelope.result.and_then(managed::project),
                };
                return Ok(json!({"id":id,"result":result}));
            }
        }
        if self.config.existing_codex.is_none() {
            return Err(Error::Oversize);
        }
        if let Some(id) = envelope.id
            && let Some(rpc) = self.discovery.expired.get(&id)
            && envelope.method.is_none()
            && envelope.params.is_none()
            && envelope.error.is_some() != envelope.result.is_some()
            && (bytes.len() <= NOTIFICATION
                || matches!(rpc, Rpc::Plugins | Rpc::InstalledPlugins | Rpc::Servers))
        {
            // Route only the expired ID. Projection would otherwise mutate
            // the staged inventory before the adapter discards a late reply.
            return Ok(json!({"id":id,"result":null}));
        }
        if envelope.error.is_some()
            || bytes.len() > NOTIFICATION
                && !matches!(
                    envelope.id.and_then(|id| self.catalog_rpc(id)),
                    Some(Rpc::Plugins | Rpc::InstalledPlugins | Rpc::Servers)
                )
        {
            return Err(Error::Oversize);
        }
        let (id, rpc, result) = match (
            envelope.id,
            envelope.method,
            envelope.result,
            envelope.params,
        ) {
            (None, Some("app/list/updated"), None, Some(params)) => {
                if !self.config.discovery || bytes.len() > DECODE {
                    // An optional push is not an answer to any outstanding
                    // request. Continue requesting the paginated app list.
                    if !params.get().starts_with('{') {
                        return Err(Error::Oversize);
                    }
                    let data = if self.config.discovery {
                        self.discovery.partial = true;
                        Some(vec![])
                    } else {
                        registration::revocations(params)
                    };
                    return Ok(json!({"method":"app/list/updated","params":{"data":data}}));
                }
                let frame = serde_json::from_slice(bytes).map_err(|_| Error::Protocol)?;
                return self
                    .accepts_large_catalog(&frame)
                    .then_some(frame)
                    .ok_or(Error::Oversize);
            }
            (Some(id), None, Some(result), None) => {
                (id, self.catalog_rpc(id).ok_or(Error::Oversize)?, result)
            }
            _ => return Err(Error::Oversize),
        };
        if matches!(rpc, Rpc::Plugins | Rpc::InstalledPlugins) {
            let result = if self.project_plugins(result).is_some() {
                json!({"marketplaces":[{"plugins":[]}]})
            } else {
                Value::Null
            };
            return Ok(json!({"id":id,"result":result}));
        }
        if rpc == Rpc::Servers {
            let result = self.project_servers(result);
            return Ok(json!({"id":id,"result":result}));
        }
        if bytes.len() > DECODE {
            if matches!(rpc, Rpc::Apps | Rpc::Installed) {
                let result = self.project_apps(result, rpc == Rpc::Installed);
                return Ok(json!({"id":id,"result":result}));
            }
            if rpc == Rpc::NativeSkills {
                let result = self.project_skills(result);
                return Ok(json!({"id":id,"result":result}));
            }
            return Err(Error::Oversize);
        }
        let frame = serde_json::from_slice(bytes).map_err(|_| Error::Protocol)?;
        self.accepts_large_catalog(&frame)
            .then_some(frame)
            .ok_or(Error::Oversize)
    }

    // A single app page can carry many megabytes of branding. Borrow the
    // rows, project only fields used by discovery and let its pagination
    // checks consume the original cursor, including repeat detection.
    fn project_apps(&mut self, result: &RawValue, installed: bool) -> Option<Value> {
        let page: AppPage = serde_json::from_str(result.get()).ok()?;
        let rows = if installed { page.apps } else { page.data }?;
        for chunk in rows.0.chunks(128) {
            let mut projected = Vec::with_capacity(chunk.len());
            for row in chunk {
                let Ok(app) = serde_json::from_str::<App>(row.get()) else {
                    self.discovery.partial = true;
                    continue;
                };
                projected.push(json!({
                    "id": small(app.id), "name": small(app.name),
                    "runtimeName": small(app.runtime_name),
                    "enabled":app.enabled, "callable":app.callable,
                    "isEnabled":app.is_enabled, "isInstalled":app.is_installed,
                    "isAccessible":app.is_accessible, "isAuthenticated":app.is_authenticated
                }));
            }
            self.discovery.apps(&Value::Array(projected), installed);
        }
        let mut result = if installed {
            json!({"apps":[]})
        } else {
            json!({"data":[]})
        };
        self.copy_cursor(&mut result, page.next_cursor);
        Some(result)
    }

    fn copy_cursor(&mut self, result: &mut Value, cursor: Option<&RawValue>) {
        if let Some(cursor) = cursor {
            // Allow JSON escapes but never allocate an oversized opaque token.
            let token = (cursor.get().len() <= 6 * 4096 + 2)
                .then(|| serde_json::from_str::<String>(cursor.get()).ok())
                .flatten()
                .filter(|token| token.len() <= 4096);
            self.discovery.partial |= token.is_none();
            result["nextCursor"] = json!(token);
        }
    }

    // Tool schemas, help, assets and provider configuration never enter the
    // JSON tree. Keep valid neighbors and the cursor even on a malformed row.
    fn project_servers(&mut self, result: &RawValue) -> Option<Value> {
        let page: AppPage = serde_json::from_str(result.get()).ok()?;
        for raw in page.data?.0 {
            let Ok(server) = serde_json::from_str::<Server>(raw.get()) else {
                self.discovery.partial = true;
                continue;
            };
            let mut tools = serde_json::Map::new();
            let mut failed = server.tools_error.is_some();
            if let Some(raw) = server.tools {
                if let Ok(entries) = serde_json::from_str::<Tools>(raw.get()) {
                    self.discovery.partial |= entries.omitted;
                    for (key, raw) in entries.rows {
                        let Ok(tool) = serde_json::from_str::<Tool>(raw.get()) else {
                            self.discovery.partial = true;
                            continue;
                        };
                        let meta = tool.meta.unwrap_or_default();
                        let connector =
                            [tool.connector_id, meta.camel, meta.snake, meta.namespaced]
                                .into_iter()
                                .find_map(small);
                        tools.insert(
                            key,
                            json!({"name":small(tool.name),"connectorId":connector}),
                        );
                    }
                } else {
                    failed = true;
                }
            }
            let projected = json!({"data":[{
                "name":small(server.name), "environmentId":server.environment_id,
                "pluginId":server.plugin_id,"connectorId":small(server.connector_id),
                "source":small(server.source),"runtimeStatus":small(server.runtime_status),
                "authStatus":small(server.auth_status),"toolsError":failed.then_some(true),
                "tools":tools
            }]});
            self.discovery.servers(&projected).ok()?;
        }
        let mut result = json!({"data":[]});
        self.copy_cursor(&mut result, page.next_cursor);
        Some(result)
    }

    fn project_skills(&mut self, result: &RawValue) -> Option<Value> {
        let page: AppPage = serde_json::from_str(result.get()).ok()?;
        for raw in page.data?.0 {
            let Ok(group) = serde_json::from_str::<SkillGroup>(raw.get()) else {
                self.discovery.partial = true;
                continue;
            };
            if group.cwd != self.config.cwd {
                self.discovery.partial = true;
                continue;
            }
            self.discovery.partial |= group.errors.is_some_and(|errors| errors.get() != "[]");
            for chunk in group.skills.0.chunks(128) {
                let mut skills = Vec::with_capacity(chunk.len());
                for row in chunk {
                    let Ok(skill) = serde_json::from_str::<Skill>(row.get()) else {
                        self.discovery.partial = true;
                        continue;
                    };
                    skills.push(json!({
                        "name":small(skill.name),"scope":small(skill.scope),
                        "enabled":skill.enabled,"path":skill.path,"pluginId":skill.plugin_id
                    }));
                }
                let data = json!({"data":[{"cwd":group.cwd,"skills":skills}]});
                self.discovery.skills(&data, &self.config.cwd).ok()?;
            }
        }
        self.discovery.partial |= page.next_cursor.is_some();
        Some(json!({"data":[]}))
    }

    fn project_plugins(&mut self, result: &RawValue) -> Option<()> {
        let list: List = serde_json::from_str(result.get()).ok()?;
        self.discovery.partial |= list
            .marketplace_load_errors
            .is_some_and(|v| v.get() != "[]");
        let mut remaining = 32768;
        for market in list.marketplaces.0 {
            let Ok(market) = serde_json::from_str::<Market>(market.get()) else {
                self.discovery.partial = true;
                continue;
            };
            for chunk in market.plugins.0.chunks(128) {
                remaining = usize::checked_sub(remaining, chunk.len())?;
                let mut rows = Vec::with_capacity(chunk.len());
                for plugin in chunk {
                    let Ok(item) = serde_json::from_str::<Plugin>(plugin.get()) else {
                        self.discovery.partial = true;
                        continue;
                    };
                    rows.push(json!({
                        "id":small(item.id),"name":small(item.name),
                        "interface":{"displayName":small(item.interface.and_then(|v|v.display_name))},
                        "enabled":item.enabled,"installed":item.installed,
                        "availability":small(item.availability),
                        "disabledReason":item.disabled_reason.map(|s|small(Some(s)).unwrap_or_else(||"unknown".into()))
                    }));
                }
                self.discovery
                    .plugins(&json!({"marketplaces":[{"plugins":rows}]}))
                    .ok()?;
            }
        }
        Some(())
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AppPage<'a> {
    #[serde(borrow)]
    data: Option<Rows<'a, 32768>>,
    #[serde(borrow)]
    apps: Option<Rows<'a, 32768>>,
    #[serde(borrow)]
    next_cursor: Option<&'a RawValue>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct App<'a> {
    #[serde(borrow)]
    id: Option<&'a RawValue>,
    #[serde(borrow)]
    name: Option<&'a RawValue>,
    #[serde(borrow)]
    runtime_name: Option<&'a RawValue>,
    enabled: Option<bool>,
    callable: Option<bool>,
    is_enabled: Option<bool>,
    is_installed: Option<bool>,
    is_accessible: Option<bool>,
    is_authenticated: Option<bool>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Plugin<'a> {
    #[serde(borrow)]
    id: Option<&'a RawValue>,
    #[serde(borrow)]
    name: Option<&'a RawValue>,
    enabled: Option<bool>,
    installed: Option<bool>,
    #[serde(borrow)]
    availability: Option<&'a RawValue>,
    #[serde(borrow)]
    disabled_reason: Option<&'a RawValue>,
    #[serde(borrow)]
    interface: Option<Interface<'a>>,
}
#[derive(Deserialize)]
struct Interface<'a> {
    #[serde(rename = "displayName", borrow)]
    display_name: Option<&'a RawValue>,
}
#[derive(Deserialize)]
struct List<'a> {
    #[serde(borrow)]
    marketplaces: Rows<'a, 256>,
    #[serde(rename = "marketplaceLoadErrors", borrow)]
    marketplace_load_errors: Option<&'a RawValue>,
}
#[derive(Deserialize)]
struct Market<'a> {
    #[serde(borrow)]
    plugins: Rows<'a, 32768>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Server<'a> {
    #[serde(borrow)]
    name: Option<&'a RawValue>,
    environment_id: Option<String>,
    plugin_id: Option<String>,
    #[serde(borrow)]
    connector_id: Option<&'a RawValue>,
    #[serde(borrow)]
    source: Option<&'a RawValue>,
    #[serde(borrow)]
    auth_status: Option<&'a RawValue>,
    #[serde(borrow)]
    runtime_status: Option<&'a RawValue>,
    #[serde(borrow)]
    tools: Option<&'a RawValue>,
    tools_error: Option<IgnoredAny>,
}

#[derive(Deserialize)]
struct Tool<'a> {
    #[serde(borrow)]
    name: Option<&'a RawValue>,
    #[serde(borrow, rename = "connectorId")]
    connector_id: Option<&'a RawValue>,
    #[serde(borrow, rename = "_meta")]
    meta: Option<Meta<'a>>,
}

#[derive(Default, Deserialize)]
struct Meta<'a> {
    #[serde(borrow, rename = "connectorId")]
    camel: Option<&'a RawValue>,
    #[serde(borrow, rename = "connector_id")]
    snake: Option<&'a RawValue>,
    #[serde(borrow, rename = "openai/connectorId")]
    namespaced: Option<&'a RawValue>,
}

#[derive(Deserialize)]
struct SkillGroup<'a> {
    cwd: std::path::PathBuf,
    #[serde(borrow)]
    errors: Option<&'a RawValue>,
    #[serde(borrow)]
    skills: Rows<'a, 32768>,
}

#[derive(Deserialize)]
struct Skill<'a> {
    #[serde(borrow)]
    name: Option<&'a RawValue>,
    #[serde(borrow)]
    scope: Option<&'a RawValue>,
    path: Option<String>,
    #[serde(rename = "pluginId")]
    plugin_id: Option<String>,
    enabled: Option<bool>,
}

struct Tools<'a> {
    rows: Vec<(String, &'a RawValue)>,
    omitted: bool,
}

impl<'de> Deserialize<'de> for Tools<'de> {
    fn deserialize<D: Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        struct Bounded;
        impl<'de> serde::de::Visitor<'de> for Bounded {
            type Value = Tools<'de>;
            fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                f.write_str("a tool map")
            }
            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> std::result::Result<Self::Value, A::Error> {
                let mut rows = Vec::new();
                let mut omitted = false;
                while let Some((key, raw)) = map.next_entry::<String, &RawValue>()? {
                    if key.len() <= 160 && rows.len() < crate::protocol::NativeCapability::MAX_ITEMS
                    {
                        rows.push((key, raw));
                    } else {
                        omitted = true;
                    }
                }
                Ok(Tools { rows, omitted })
            }
        }
        d.deserialize_map(Bounded)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn adapter() -> Adapter {
        new(&Config {
            provider: "codex".into(),
            version: "0.174.0".into(),
            home: "/provider".into(),
            cwd: "/test".into(),
            existing_codex: Some("a".repeat(64)),
            codex_home: Some("/cli".into()),
            codex_store: Some("file".into()),
            account: Some(format!("cli:{}", "a".repeat(64))),
            probe: true,
            usage_only: true,
            discovery: true,
            ..Default::default()
        })
        .unwrap()
    }

    #[test]
    fn large_catalog_accepts_timed_app_updates_between_replies() {
        let mut a = adapter();
        a.request(Rpc::Apps, json!({}));
        let push = format!(
            r#"{{"method":"app/list/updated","params":{{"data":[{{"id":"guide","name":"Docs","icon":"{}"}}]}},"emittedAtMs":1797851123456,"newTraceMetadata":{{"sequence":1}}}}"#,
            "x".repeat(MAX_FRAME_BYTES)
        );
        let frame = a.large_frame(push.as_bytes()).unwrap();
        assert!(a.frame(frame).unwrap().is_empty());
        assert!(matches!(a.waiting.get(&1), Some(Rpc::Apps)));
        let events = a.frame(json!({"id":1,"result":{"data":[]}})).unwrap();
        assert!(
            matches!(&events[0], Output::Event(Event::NativeInventory(rows)) if rows.iter().any(|r|r.id=="app:guide"))
        );
    }

    #[test]
    fn large_catalog_ignores_extra_reply_metadata_but_rejects_conflicts() {
        let mut a = adapter();
        a.request(Rpc::Servers, json!({}));
        let raw = br#"{"id":1,"future":{"sample":true},"result":{"data":[]}}"#;
        assert!(a.large_frame(raw).is_ok());
        for raw in [
            r#"{"id":1,"id":2,"result":{"data":[]}}"#,
            r#"{"id":1,"result":null,"result":{"data":[]}}"#,
            r#"{"id":1,"result":{},"error":null}"#,
            r#"{"id":null,"method":"app/list/updated","params":{"data":[]}}"#,
        ] {
            assert_eq!(a.large_frame(raw.as_bytes()), Err(Error::Oversize));
        }
    }

    #[test]
    fn large_catalog_excludes_assets_and_preserves_matches() {
        let mut a = adapter();
        a.request(Rpc::Plugins, json!({}));
        assert_eq!(a.frame_limit(), CATALOG);
        let raw = format!(
            r#"{{"id":1,"result":{{"marketplaces":[{{"plugins":[{{"name":"Guide","id":"guide@local","enabled":true,"installed":true,"assets":"{}"}}]}}]}}}}"#,
            "x".repeat(DECODE)
        );
        let frame = a.large_frame(raw.as_bytes()).unwrap();
        assert!(frame.to_string().len() < 128);
        let events = a.frame(frame).unwrap();
        assert_eq!(a.frame_limit(), NOTIFICATION);
        assert!(
            matches!(&events[0], Output::Event(Event::NativeInventory(rows)) if rows.iter().any(|r|r.id=="plugin:guide@local" && r.installed==Some(true)))
        );
    }
    #[test]
    fn oversized_app_and_installed_catalogs_keep_cursor_and_account_status() {
        let mut a = adapter();
        a.request(Rpc::Apps, json!({}));
        let asset = "x".repeat(9 * MAX_FRAME_BYTES);
        let page = format!(
            r#"{{"id":1,"result":{{"data":[{{"name":"Authorized","id":"work","isEnabled":true,"isInstalled":false,"isAccessible":true,"isAuthenticated":true,"description":"{asset}"}}],"nextCursor":"second"}}}}"#
        );
        let compact = a.large_frame(page.as_bytes()).unwrap();
        assert!(compact.to_string().len() < 128);
        let next = a.frame(compact).unwrap();
        assert!(
            matches!(&next[..], [Output::Send(v),Output::Event(Event::NativePreview(rows))] if v["method"]=="app/list" && v["params"]["cursor"]=="second" && rows[0].id=="app:work")
        );
        drop(page);
        for rpc in [
            Rpc::Installed,
            Rpc::InstalledPlugins,
            Rpc::Servers,
            Rpc::NativeSkills,
        ] {
            a.discover(rpc, None);
        }
        a.frame(json!({"id":2,"result":{"data":[{"id":"late","name":"Late"}],"nextCursor":null}}))
            .unwrap();
        assert!(matches!(a.waiting.get(&3), Some(Rpc::Installed)));
        let installed = format!(
            r#"{{"id":3,"result":{{"apps":[{{"id":"docs","runtimeName":"Guide","enabled":true,"callable":false,"future":"{asset}"}}]}}}}"#
        );
        let compact = a.large_frame(installed.as_bytes()).unwrap();
        assert!(compact.to_string().len() < 128);
        a.frame(compact).unwrap();
        drop(installed);
        assert!(matches!(a.waiting.get(&4), Some(Rpc::InstalledPlugins)));
        assert_eq!(a.frame_limit(), CATALOG);
        let plugins = format!(
            r#"{{"id":4,"result":{{"marketplaces":[{{"plugins":[{{"id":"tool@org","name":"Example","installed":true,"enabled":true,"description":"{asset}"}}]}}]}}}}"#
        );
        let compact = a.large_frame(plugins.as_bytes()).unwrap();
        assert!(compact.to_string().len() < 128);
        a.frame(compact).unwrap();
        assert_eq!(a.frame_limit(), CATALOG);
        assert!(matches!(a.waiting.get(&5), Some(Rpc::Servers)));
        a.frame(json!({"id":5,"result":{"data":[]}})).unwrap();
        assert_eq!(a.frame_limit(), NOTIFICATION);
        let out = a.frame(json!({"id":6,"result":{"data":[]}})).unwrap();
        let Output::Event(Event::NativeInventory(rows)) = &out[0] else {
            panic!()
        };
        assert_eq!(rows.len(), 4);
        assert!(!rows.iter().any(|row| row.partial));
        assert!(rows.iter().any(|row| row.id == "app:work"
            && row.installed == Some(false)
            && row.enabled == Some(true)
            && row.authenticated == Some(true)
            && row.accessible == Some(true)));
        assert!(rows.iter().any(|row| row.id == "app:late"));
        assert!(rows.iter().any(|row| row.id == "app:docs"
            && row.name == "Guide"
            && row.installed == Some(true)
            && row.accessible == Some(false)));
        assert!(rows.iter().any(|row| row.id == "plugin:tool@org"
            && row.installed == Some(true)
            && row.enabled == Some(true)));
    }

    #[test]
    fn oversized_app_page_marks_incomplete_rows_and_preserves_valid_entries() {
        let mut a = adapter();
        a.request(Rpc::Apps, json!({}));
        let page = format!(
            r#"{{"id":1,"result":{{"data":[{{"id":"good","name":"Valid"}},{{"id":"ignored","isAccessible":"bad"}}],"nextCursor":"{}"}}}}"#,
            "x".repeat(DECODE)
        );
        let compact = a.large_frame(page.as_bytes()).unwrap();
        assert!(compact.to_string().len() < 128);
        a.discover(Rpc::Installed, None);
        a.frame(compact).unwrap();
        assert!(a.discovery.partial);
        assert!(matches!(a.waiting.get(&2), Some(Rpc::Installed)));
        let out = a.frame(json!({"id":2,"result":{"apps":[]}})).unwrap();
        assert!(
            matches!(&out[0],Output::Event(Event::NativeInventory(rows)) if rows.len()==2 && rows[0].id=="app:good" && !rows[0].partial && rows[1].partial)
        );
    }

    #[test]
    fn large_skill_descriptions_do_not_hide_valid_neighbors() {
        let mut a = adapter();
        a.request(Rpc::NativeSkills, json!({}));
        let raw = format!(
            r#"{{"id":1,"result":{{"data":[{{"cwd":"/other","skills":[]}},{{"cwd":"/test","skills":[0,{{"name":"valid","scope":"repo","enabled":true,"description":"{}"}}]}}]}}}}"#,
            "x".repeat(DECODE)
        );
        let frame = a.large_frame(raw.as_bytes()).unwrap();
        assert!(frame.to_string().len() < 128);
        let events = a.frame(frame).unwrap();
        assert!(
            matches!(&events[0], Output::Event(Event::NativeInventory(rows)) if rows.len()==2 && rows[0].name=="valid" && rows[0].project_scoped && rows[1].partial)
        );
    }

    #[test]
    fn installed_marketplace_size_exception_is_bound_to_its_request() {
        let mut a = adapter();
        a.request(Rpc::InstalledPlugins, json!({}));
        a.request(Rpc::Apps, json!({}));
        let mut bytes = Vec::with_capacity(NOTIFICATION + 1);
        for (id, accepted) in [(1, true), (2, false), (99, false)] {
            bytes.clear();
            bytes.extend_from_slice(
                format!(r#"{{"id":{id},"result":{{"marketplaces":[]}}}}"#).as_bytes(),
            );
            bytes.resize(NOTIFICATION + 1, b' ');
            assert_eq!(a.large_frame(&bytes).is_ok(), accepted);
        }
    }

    #[test]
    fn large_catalog_cannot_swallow_a_turn_or_answer_a_different_request() {
        let mut a = adapter();
        a.request(Rpc::Models, json!({}));
        a.request(Rpc::Servers, json!({}));
        let text = "x".repeat(DECODE);
        for header in [
            r#""id":1,"result""#,
            r#""id":999,"result""#,
            r#""id":2,"method":"app/list/updated","params""#,
            r#""method":"item/started","params""#,
        ] {
            let line = format!(r#"{{{header}:{{"data":["{text}"]}}}}"#);
            assert_eq!(a.large_frame(line.as_bytes()), Err(Error::Oversize));
        }
        let push = format!(r#"{{"params":{{"data":["{text}"]}},"method":"app/list/updated"}}"#);
        let skipped = a.large_frame(push.as_bytes()).unwrap();
        a.frame(skipped).unwrap();
        assert!(a.discovery.partial);
        assert_eq!(a.waiting.len(), 2);
        let reply = format!(r#"{{"id":2,"result":{{"data":["{text}"]}}}}"#);
        let skipped = a.large_frame(reply.as_bytes()).unwrap();
        assert_eq!(skipped["result"], json!({"data":[]}));
        assert!(a.frame(skipped).unwrap().is_empty());
        assert!(matches!(a.waiting.get(&1), Some(Rpc::Models)));
        assert_eq!(a.waiting.len(), 1);
    }
}
