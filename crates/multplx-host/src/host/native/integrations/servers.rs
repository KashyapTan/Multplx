//! Materialize only the requested page. Stable, source-bound handles keep
//! aliases, project registrations and different accounts independently editable.
use super::*;
use observations::IntegrationUse;

const PAGE_BYTES: usize = MAX_FRAME_BYTES - 320 * 1024;
const PAGE_ROWS: usize = 512;
const MAX_TOOLS: usize = 2048;
type Names<'a> = BTreeMap<&'a str, BTreeSet<&'a str>>;

fn index_tool<'a>(tools: &mut Names<'a>, provider: &str, item: &'a NativeCapability) {
    let name = item
        .name
        .split_once(": ")
        .filter(|_| provider == "claude")
        .map_or(item.name.as_str(), |(_, name)| name);
    if item.blocked().is_none() && public(name) {
        for parent in &item.parents {
            tools.entry(parent).or_default().insert(name);
        }
    }
}

fn public(name: &str) -> bool {
    !name.trim().is_empty()
        && name.len() <= 256
        && !name.contains(['/', '\\', '=', '?', '#'])
        && !name.contains(char::is_control)
        && !private(name)
        && !settings::sensitive(name)
}

fn detail(status: &str) -> &'static str {
    match status {
        "connected" => "Verified in a live session.",
        "available" => {
            "Available through the original provider. Agent assignments and provider rules still apply."
        }
        "configured" => "Configuration found. No current connection confirmed.",
        "auth_required" => "Sign in through the original source.",
        "disabled" => "Disabled at this source.",
        "restricted" => "Access restricted by policy.",
        "failed" => "Check access and configuration at the original source.",
        "previously_used" => "A prior successful call was observed. Current access is unverified.",
        "discovering" => "Waiting for the provider to finish discovery.",
        _ => "The provider has not confirmed current access.",
    }
}

fn harness(provider: &str, status: &str) -> Value {
    json!({"harness":provider,"status":status,"detail":detail(status)})
}

fn registration(mut row: Value, agents: &Agents) -> Value {
    let providers = row["harnesses"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|h| h["harness"].clone())
        .collect::<Vec<_>>();
    row["providers"] = json!(providers);
    row["kind"] = json!("mcp");
    row["origin"] = json!("settings");
    row["id"] = json!(digest(&(
        "settings",
        &row["managed"],
        &row["name"],
        &providers
    )));
    row["effective"] = json!(agents.assigned(&row, true));
    row
}

fn library(row: &Value, agents: &Agents) -> Value {
    let origin = file_origin(row);
    let status = match (file_status(row), row["startup_status"].as_str()) {
        // The lifecycle owner reports Running only after the MCP handshake.
        ("configured", Some("Running")) => "connected",
        ("configured", Some("Starting…")) => "discovering",
        (status, _) => status,
    };
    let source = match origin {
        "local" => "Local command",
        "library" => "Tool Library",
        "plugin" => "Provider plugin",
        "project" => "Project configuration",
        _ => "Provider configuration",
    };
    let mut harnesses = row["providers"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .map(|provider| {
            harness(
                provider,
                if row["incompatible"].get(provider).is_some() {
                    "failed"
                } else {
                    status
                },
            )
        })
        .collect::<Vec<_>>();
    if harnesses.is_empty() && status == "disabled" {
        harnesses.push(harness("multplx", status));
    }
    let imported = row["imported"] == true;
    let transport = if row["local_stdio"] == true {
        "stdio"
    } else if imported && !row["blocked"].is_string() {
        "http"
    } else {
        "unknown"
    };
    let auth = match row["service_auth"].as_str() {
        Some("connected") => Some(true),
        _ if status == "auth_required" => Some(false),
        _ => None,
    };
    json!({"id":row["id"],"library_id":imported.then_some(&row["id"]),
        "name":row["name"],"origin":origin,"source":source,"source_provider":row["source"],
        "project_id":row["project_id"],"conversation_id":row["conversation_id"],
        "plugin":row["plugin"].as_str().filter(|s|public(s)),
        "kind":"mcp","providers":row["providers"],"roles":row["roles"],"managed":false,
        "revision":row["revision"],"transport":transport,"harnesses":harnesses,
        "configuration":row["configuration"],"enabled":row["enabled"],"autostart":row["autostart"],
        "authenticated":auth,"effective":agents.assigned(row,false),"tools":[]})
}

struct Native<'a> {
    provider: &'a str,
    id: &'a str,
    item: &'a NativeCapability,
    scan: Option<&'a Scan>,
    preview: bool,
}

impl Native<'_> {
    fn render(
        &self,
        inventory: &Inventory,
        tools: Option<&BTreeSet<&str>>,
        saved_rules: &[&Assignment],
    ) -> Value {
        let Self {
            provider,
            id,
            item,
            scan,
            preview,
        } = *self;
        let stale = scan.is_none_or(|scan| scan.unconfirmed)
            || (!preview && inventory.failures.contains_key(provider));
        let status = if stale {
            "unknown"
        } else if preview {
            "discovering"
        } else {
            native_status(item)
        };
        let origin = native_origin(item, scan);
        let plugin = item
            .parents
            .iter()
            .filter_map(|id| scan?.items.get(id))
            .find(|i| i.kind == "plugin" && public(&i.name))
            .map(|i| &i.name);
        let saved = if saved_rules.len() == 1 {
            Some(saved_rules[0])
        } else {
            saved_rules.iter().find(|s| s.project_id.is_none()).copied()
        };
        let assignments=saved_rules.iter().map(|s|json!({"project_id":s.project_id,"roles":s.roles,
            "conversation_id":s.conversation_id,"enabled":s.enabled,"excluded":!s.enabled && s.item.excludable,"suspended":s.suspended})).collect::<Vec<_>>();
        let effective = match scan {
            Some(scan) if !preview => inventory.effective_native(id, provider, scan, item, None),
            _ => Effective::new(),
        };
        let mut access = harness(provider, status);
        if scan.is_none() {
            access["detail"] = json!(
                "Access rules are saved. Refresh discovery to check whether this integration is still available."
            );
        }
        let names = tools
            .into_iter()
            .flat_map(|s| s.iter())
            .take(MAX_TOOLS)
            .collect::<Vec<_>>();
        let source = match origin {
            "organization" => "Organization managed",
            "project" => "Project configuration",
            "application" => "Provider application",
            "plugin" => "Provider plugin",
            _ => "Provider CLI",
        };
        json!({"id":id,"library_id":(!preview).then_some(id),"kind":item.kind,"name":item.name,
            "saved_only":scan.is_none(),
            "transport":"native","source":source,"origin":origin,"managed":false,
            "providers":[provider],"source_provider":provider,"plugin":plugin,"roles":saved.map(|s|&s.roles),
            "assignments":assignments, "project_id":saved.and_then(|s|s.project_id.as_ref()),
            "conversation_id":saved.and_then(|s|s.conversation_id.as_ref()),
            "harnesses":[access],"effective":effective,
            "authenticated":if stale {None} else {item.authenticated},
            "enabled":if stale || preview {None} else {item.enabled},
            "excludable":item.excludable,"observed_at":scan.filter(|_| !preview).map(|s|s.observed),
            "tool_count":tools.map(BTreeSet::len),"tools":names})
    }
}

fn runtime(use_: &IntegrationUse) -> Value {
    let connector = use_.connector.as_deref().filter(|name| public(name));
    let kind = if connector.is_some() {
        "connector"
    } else {
        "mcp"
    };
    let origin = if use_.organization {
        "organization"
    } else {
        "runtime"
    };
    json!({"id":use_.id,"name":connector.unwrap_or(&use_.server),"kind":kind,
        "transport":"native","source":"Session observation","origin":origin,"managed":false,
        "project_id":use_.project,"conversation_id":use_.conversation_id,
        "providers":[use_.provider],"harnesses":[harness(&use_.provider,"previously_used")],
        "effective":{},"tools":[]})
}

fn observed(row: &mut Value, samples: &[&IntegrationUse]) {
    if samples.is_empty() {
        return;
    }
    if row["managed"] == true {
        for sample in samples.iter().filter(|event| event.live) {
            mark_live(row, &sample.conversation_id);
        }
        // Live Codex connection status is applied by the owner when this read
        // completes. A past call must not obscure a newer provider failure.
        row["last_used_at"] = json!(samples.iter().map(|sample| sample.last_used_ms).max());
        return;
    }
    let mut tools: BTreeSet<String> = row["tools"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|v| v.as_str().map(str::to_owned))
        .collect();
    for sample in samples {
        let eligible = row["harnesses"].as_array_mut().and_then(|rows| {
            rows.iter_mut().find(|h| {
                h["harness"] == sample.provider
                    && matches!(
                        h["status"].as_str(),
                        Some(
                            "configured"
                                | "available"
                                | "connected"
                                | "unknown"
                                | "previously_used"
                                | "discovering"
                        )
                    )
            })
        });
        let Some(h) = eligible else {
            continue;
        };
        if sample.live {
            *h = harness(&sample.provider, "connected");
        } else if matches!(h["status"].as_str(), Some("unknown" | "configured")) {
            *h = harness(&sample.provider, "previously_used");
        }
        if sample.live {
            mark_live(row, &sample.conversation_id);
        }
        if sample.live
            || row["observed_at"]
                .as_u64()
                .is_none_or(|at| at < sample.last_used_ms)
        {
            tools.extend(sample.tools.iter().filter(|name| public(name)).cloned());
        }
    }
    row["last_used_at"] = json!(samples.iter().map(|sample| sample.last_used_ms).max());
    if !tools.is_empty() {
        row["tool_count"] = json!(
            tools
                .len()
                .max(row["tool_count"].as_u64().unwrap_or_default() as usize)
        );
        row["tools"] = json!(tools.into_iter().take(MAX_TOOLS).collect::<Vec<_>>());
    }
}

impl Inventory {
    pub(in crate::host) fn integrations(
        &self,
        home: &Path,
        scopes: &[crate::library::Scope],
        cursor: Option<&str>,
    ) -> Result<Value, String> {
        let Some(cursor) = cursor else {
            return self.integration_page(home, scopes, None);
        };
        let (cursor, prefix) = cursor.rsplit_once('.').ok_or(STALE)?;
        if prefix == self.preview_prefix() {
            self.integration_page(home, scopes, Some(cursor))
        } else {
            self.pin_previews(prefix)?
                .integration_page(home, scopes, Some(cursor))
        }
    }

    fn integration_page(
        &self,
        home: &Path,
        scopes: &[crate::library::Scope],
        cursor: Option<&str>,
    ) -> Result<Value, String> {
        let file_epoch = self.files.epoch();
        let mut response = self.progress();
        response["native_observed_at"] = json!(
            self.scans
                .iter()
                .map(|(p, s)| (p, s.observed))
                .collect::<BTreeMap<_, _>>()
        );
        let mut warnings = Vec::<String>::new();
        let mut local = Vec::new();
        match settings::mcp_inventory(home) {
            Ok(mut value) => {
                warnings.extend(
                    value["warnings"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(Value::as_str)
                        .map(str::to_owned),
                );
                if let Some(rows) = value["servers"].as_array_mut() {
                    for row in rows.drain(..) {
                        if row["name"].as_str().is_some_and(public) {
                            local.push(registration(row, &self.agents));
                        } else {
                            warnings.push("A profile entry has an unsafe display name.".into());
                        }
                    }
                }
            }
            Err(_) => warnings.push(
                "Workspace server settings are unavailable. Check access to the workspace.".into(),
            ),
        }
        match self.files.servers(home, scopes) {
            Ok((rows, partial)) => {
                if partial {
                    warnings.push(
                        "Some file sources are unavailable. Refresh the Tool Library to retry."
                            .into(),
                    );
                }
                for row in rows {
                    if row["name"].as_str().is_some_and(public) {
                        local.push(library(&row, &self.agents));
                    }
                }
            }
            Err(_) => warnings
                .push("The saved Tool Library is unavailable. Check workspace access.".into()),
        }
        let mut native = Vec::new();
        let mut seen = BTreeSet::new();
        let mut tools = BTreeMap::<&str, BTreeSet<&str>>::new();
        let live = self
            .agents
            .uses
            .iter()
            .filter(|event| event.live)
            .filter_map(|event| self.native_server(event))
            .collect::<BTreeSet<_>>();
        for (provider, scan) in &self.scans {
            let attached = scan
                .items
                .values()
                .filter(|item| matches!(item.kind.as_str(), "mcp" | "tool") && item.registered())
                .flat_map(|item| item.parents.iter().map(String::as_str))
                .collect::<BTreeSet<_>>();
            if scan.partial || scan.omitted > 0 {
                warnings.push(scan.partial_warning(provider));
            }
            for (id, item) in &scan.items {
                if item.kind == "tool" {
                    index_tool(&mut tools, provider, item);
                    continue;
                }
                // Claude emits explicit configuration entries from
                // effective.enabledPlugins, including disabled ones.
                let configured_plugin = provider == "claude"
                    && item.kind == "plugin"
                    && item.enabled.is_some()
                    && item.installed.is_none();
                if !matches!(item.kind.as_str(), "mcp" | "connector" | "app" | "plugin")
                    || matches!(item.kind.as_str(), "app" | "plugin")
                        && !item.registered()
                        && !configured_plugin
                        && !attached.contains(id.as_str())
                        && !live.contains(id)
                    || !public(&item.name)
                {
                    continue;
                }
                if seen.insert(id.as_str()) {
                    native.push(Native {
                        provider,
                        id,
                        item,
                        scan: Some(scan),
                        preview: false,
                    });
                }
            }
        }
        // Only the saved rules survive restart. Show them for the same
        // verified owner, even if the current binding needs a refresh.
        // A preview never hides a reviewable exclusion or confers a grant.
        let mut rules = BTreeMap::<&str, Vec<&Assignment>>::new();
        let mut saved_only = BTreeSet::new();
        for rule in self.assignments.values() {
            let provider = &rule.provider;
            let owner = self
                .connections
                .get(provider)
                .map(|(owner, _)| owner)
                .or_else(|| self.scans.get(provider).map(|scan| &scan.owner));
            if owner != Some(&rule.owner)
                || !matches!(
                    rule.item.kind.as_str(),
                    "mcp" | "connector" | "app" | "plugin"
                )
                || !public(&rule.item.name)
            {
                continue;
            }
            let id = rule.id.as_str();
            rules.entry(id).or_default().push(rule);
            if seen.insert(id) {
                saved_only.insert(id);
                native.push(Native {
                    provider,
                    id,
                    item: &rule.item,
                    scan: None,
                    preview: false,
                });
            }
        }
        let mut pending = Names::new();
        for (provider, pages) in &self.previews {
            for scan in pages {
                for (id, item) in &scan.items {
                    if item.kind == "tool" {
                        index_tool(&mut pending, provider, item);
                        continue;
                    }
                    if (matches!(item.kind.as_str(), "mcp" | "connector")
                        || matches!(item.kind.as_str(), "app" | "plugin") && item.registered())
                        && public(&item.name)
                        && seen.insert(id.as_str())
                    {
                        native.push(Native {
                            provider,
                            id,
                            item,
                            scan: Some(scan),
                            preview: true,
                        });
                    }
                }
            }
        }

        // Host events are already account and session scoped. Require an
        // exact registration and revision, never a display-name join.
        let mut samples = BTreeMap::<String, Vec<&IntegrationUse>>::new();
        let mut unknown = BTreeSet::new();
        for event in &self.agents.uses {
            let id = if let Some((id, revision)) = &event.library {
                if !local
                    .iter()
                    .any(|row| row["library_id"] == *id && row["revision"] == *revision)
                {
                    continue;
                }
                id.clone()
            } else if let Some(revision) = &event.approved_revision {
                let Some(id) = local
                    .iter()
                    .find(|row| {
                        row["managed"] == true
                            && row["codexEnabled"] == true
                            && row["name"] == event.server
                            && row["revision"] == *revision
                    })
                    .and_then(|row| row["id"].as_str())
                else {
                    continue;
                };
                id.to_owned()
            } else if let Some(id) = self
                .native_server(event)
                .filter(|id| seen.contains(id.as_str()))
                .or_else(|| {
                    event
                        .native_id
                        .as_ref()
                        .filter(|id| saved_only.contains(id.as_str()))
                        .cloned()
                })
            {
                id
            } else {
                if !public(&event.server) {
                    continue;
                }
                if unknown.insert(&event.id) {
                    local.push(runtime(event));
                }
                event.id.clone()
            };
            samples.entry(id).or_default().push(event);
        }
        // A new explicit refresh must not join two snapshots, even when
        // an external edit retained the same display names and labels.
        let token = digest(&(&response["native_revision"], file_epoch, scopes, &local));
        let start = if let Some(cursor) = cursor {
            let (stamp, offset) = cursor.split_once('.').ok_or(STALE)?;
            let index = offset.parse::<usize>().map_err(|_| STALE)?;
            if stamp != token || index >= local.len() + native.len() {
                return Err(STALE.into());
            }
            index
        } else {
            0
        };
        let mut result = Vec::new();
        let mut remaining = PAGE_BYTES;
        let native_start = start.saturating_sub(local.len());
        let rows = local
            .into_iter()
            .skip(start)
            .chain(native.into_iter().skip(native_start).map(|item| {
                let fresh = tools.get(item.id);
                let interim = pending.get(item.id);
                if item.preview {
                    return item.render(self, interim, &[]);
                }
                let saved = rules.get(item.id).map_or(&[][..], Vec::as_slice);
                if item.scan.is_none() {
                    return item.render(self, None, saved);
                }
                let mut row = item.render(self, fresh, saved);
                if let Some(interim) = interim {
                    let extra = interim
                        .iter()
                        .filter(|name| fresh.is_none_or(|known| !known.contains(**name)))
                        .collect::<Vec<_>>();
                    if !extra.is_empty() {
                        row["pending_tool_count"] = json!(extra.len());
                        row["pending_tools"] =
                            json!(extra.into_iter().take(256).collect::<Vec<_>>());
                    }
                }
                row
            }));
        for (index, mut row) in (start..).zip(rows) {
            if let Some(id) = row["id"].as_str()
                && let Some(uses) = samples.get(id)
            {
                if saved_only.contains(id) {
                    row["last_used_at"] =
                        json!(uses.iter().map(|sample| sample.last_used_ms).max());
                } else {
                    observed(&mut row, uses);
                }
            }
            let bytes = page_bytes(&mut row)?;
            if result.len() >= PAGE_ROWS || bytes > remaining {
                response["cursor"] = json!(format!("{token}.{index}.{}", self.preview_prefix()));
                break;
            }
            remaining -= bytes;
            result.push(row);
        }
        warnings.sort();
        warnings.dedup();
        response["warnings"] = json!(warnings);
        response["servers"] = Value::Array(result);
        Ok(response)
    }

    pub(super) fn native_server(&self, event: &IntegrationUse) -> Option<String> {
        let scan = self.scans.get(&event.provider)?;
        let parent = |kinds: &[&str]| {
            let tool = scan.items.get(event.native_tool_id.as_ref()?)?;
            if tool.kind != "tool" {
                return None;
            }
            let mut parents = tool.parents.iter().filter(|id| {
                scan.items
                    .get(*id)
                    .is_some_and(|item| kinds.contains(&item.kind.as_str()))
            });
            let id = parents.next()?;
            parents.next().is_none().then(|| id.clone())
        };
        let exact = event
            .native_id
            .as_ref()
            .filter(|id| scan.items.contains_key(*id));
        if let Some(id) = exact
            && matches!(scan.items[id].kind.as_str(), "app" | "connector")
        {
            return Some(id.clone());
        }
        // A provider can multiplex many authorized applications through
        // one server. Attribute a use to the unique connector of that tool.
        parent(&["app", "connector"])
            .or_else(|| exact.cloned())
            .or_else(|| parent(&["mcp"]))
    }
}

// Escaping tool labels can make a single integration exceed the page budget.
// Keep the full counts and trim only display names, starting with previews.
fn page_bytes(row: &mut Value) -> Result<usize, String> {
    let mut bytes = row.to_string().len() + 1;
    for key in ["pending_tools", "tools"] {
        if bytes <= PAGE_BYTES {
            return Ok(bytes);
        }
        if let Some(names) = row.get_mut(key).and_then(Value::as_array_mut) {
            while bytes > PAGE_BYTES
                && let Some(name) = names.pop()
            {
                bytes -= name.to_string().len() + usize::from(!names.is_empty());
            }
        }
    }
    if bytes > PAGE_BYTES {
        return Err("This integration exceeds the display size limit.".into());
    }
    Ok(bytes)
}

#[test]
fn escaped_names_fit_a_page_without_losing_counts_or_identity() {
    let labels = (0..MAX_TOOLS)
        .map(|i| format!("{}-{i}", r#"""#.repeat(240)))
        .collect::<Vec<_>>();
    let mut row = json!({"id":"service", "tools":labels, "tool_count":MAX_TOOLS,
        "pending_tools":["preview"],"pending_tool_count":1});
    assert!(row.to_string().len() > PAGE_BYTES);
    let used = page_bytes(&mut row).unwrap();
    assert_eq!(used, row.to_string().len() + 1);
    assert!(used <= PAGE_BYTES);
    assert_eq!(row["id"], "service");
    assert_eq!(row["tool_count"], MAX_TOOLS);
    assert_eq!(row["pending_tool_count"], 1);
    assert_eq!(row["pending_tools"], json!([]));
    assert!(!row["tools"].as_array().unwrap().is_empty());
}
