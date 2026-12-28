//! A provider turn can only lose access. New grants, edited copies, changes
//! of project or privilege and replacement executions require a new launch.
use super::*;
use crate::library::{self, Approved, Payload, Server};
use crate::providers::policy::{McpPolicy, SourceApprovals};

#[derive(Clone, PartialEq)]
pub(in crate::host) struct Scope {
    execution: String,
    project: Option<String>,
    provider: String,
    role: String,
    permission: FileAccess,
}

#[derive(Clone)]
pub(in crate::host) struct Access {
    pub(in crate::host) bundles: std::sync::Arc<library::skills::Bundles>,
    pub(in crate::host) registered: Option<PathBuf>,
    scope: Scope,
    // Keep display information for the human decision only. Never retain
    // the payload or substitute the launch copy for current approval.
    entries: BTreeMap<String, Entry>,
}

#[derive(Clone)]
struct Entry {
    revision: String,
    id: String,
    name: String,
    endpoint: Option<String>,
    approvals: SourceApprovals,
}

fn root(projects: &Projects, id: Option<&str>) -> Result<Option<PathBuf>, String> {
    let Some(id) = id else { return Ok(None) };
    projects.select(id)?;
    let project = projects
        .list()
        .into_iter()
        .find(|p| p.id == id)
        .ok_or(CHANGED)?;
    Ok(Some(PathBuf::from(project.path)))
}

impl State {
    pub(in crate::host) fn library_project(
        &self,
        target: &Target,
    ) -> Result<Option<PathBuf>, String> {
        let agent = &self.chats[&target.conversation_id].agent;
        root(&self.projects, agent.project_id.as_deref())
    }
}

impl Scope {
    pub(in crate::host) fn new(chat: &Chat) -> Self {
        let a = &chat.agent;
        Self {
            execution: a.target.execution_id.clone(),
            project: a.project_id.clone(),
            provider: a.provider.clone(),
            role: a.role.clone(),
            permission: chat.permission(),
        }
    }

    fn handle(&self, item: &Approved) -> String {
        tools::digest(&(
            "library/v1",
            &self.execution,
            &self.provider,
            &self.role,
            &self.project,
            self.permission,
            &item.id,
            &item.revision,
        ))
    }

    fn eligible(&self, item: &Approved) -> bool {
        !item.manual
            && match &item.payload {
                Payload::Skill(_) => true,
                Payload::Mcp(server) => McpPolicy::new(self.permission)
                    .shared_allowed(matches!(server, Server::Stdio { .. })),
            }
    }

    fn checkout(&self, projects: &Projects, target: &Target) -> Result<Option<PathBuf>, String> {
        if target.is_main() {
            return Ok(None);
        }
        let checkout = projects.checkout(target)?;
        if checkout.as_ref().map(|c| &c.project_id) != self.project.as_ref() {
            return Err(CHANGED.into());
        }
        Ok(checkout.map(|c| c.path))
    }

    pub(in crate::host) fn capture(
        self,
        home: &Path,
        projects: &Projects,
        target: &Target,
    ) -> Result<Access, String> {
        let mut entries = BTreeMap::new();
        let registered = root(projects, self.project.as_deref())?;
        let checkout = self.checkout(projects, target)?;
        for item in library::approved_for_conversation(
            home,
            registered.as_deref(),
            checkout.as_deref(),
            &self.provider,
            &self.role,
            Some(&target.conversation_id),
            None,
        )? {
            if !self.eligible(&item) {
                continue;
            }
            let id = self.handle(&item);
            let approvals = match &item.payload {
                Payload::Mcp(Server::Stdio { options, .. } | Server::Http { options, .. }) => {
                    options.approvals.clone()
                }
                Payload::Skill(_) => SourceApprovals::default(),
            };
            let endpoint = match &item.payload {
                Payload::Mcp(Server::Stdio {
                    command, args, cwd, ..
                }) => {
                    let directory = cwd
                        .as_ref()
                        .map(|path| format!(" in {}", json!(path)))
                        .unwrap_or_default();
                    Some(format!(
                        "Run {} with arguments {}{directory}",
                        json!(command),
                        json!(args)
                    ))
                }
                Payload::Mcp(Server::Http { url, .. }) => {
                    Some(format!("Connect to {}", json!(url)))
                }
                Payload::Skill(_) => None,
            };
            if entries
                .insert(
                    id,
                    Entry {
                        revision: item.revision,
                        id: item.id,
                        name: item.name,
                        endpoint,
                        approvals,
                    },
                )
                .is_some()
            {
                return Err(CHANGED.into());
            }
        }
        Ok(Access {
            bundles: Default::default(),
            registered,
            scope: self,
            entries,
        })
    }
}

impl Access {
    pub(in crate::host) fn has_mcp(&self) -> bool {
        self.entries.values().any(|e| e.endpoint.is_some())
    }

    pub(super) fn matches(&self, chat: &Chat) -> bool {
        self.scope == Scope::new(chat)
    }

    pub(super) fn grant(&self, home: &Path, handle: &str) -> Result<Grant, String> {
        let entry = self.entries.get(handle).ok_or(CHANGED)?;
        Ok(Grant::capture(home, &entry.id, &entry.revision))
    }

    pub(super) fn original(&self, action: &LibraryAction) -> Result<Option<&str>, String> {
        let id = match action {
            LibraryAction::Inventory => return Ok(None),
            LibraryAction::Read { id, .. }
            | LibraryAction::List { id, .. }
            | LibraryAction::Call { id, .. } => id,
        };
        let entry = self.entries.get(id).ok_or(CHANGED)?;
        Ok(Some(&entry.id))
    }

    pub(super) fn integration(
        &self,
        action: &LibraryAction,
    ) -> Option<crate::providers::common::Integration> {
        let LibraryAction::Call { id, tool, .. } = action else {
            return None;
        };
        let entry = self.entries.get(id)?;
        crate::providers::common::Integration::new(
            &entry.name,
            tool,
            tools::digest(&(&entry.id, &entry.revision)),
        )
    }

    pub(super) fn review(
        &self,
        agent: &str,
        id: &str,
        tool: &str,
        args: &Value,
    ) -> Result<Option<(ReviewReason, String)>, String> {
        let entry = self.entries.get(id).ok_or(CHANGED)?;
        let endpoint = entry.endpoint.as_deref().ok_or(CHANGED)?;
        if library::skills::sensitive_arguments(args) {
            return Err(
                "Keep credentials out of MCP arguments. Use the service sign-in in Settings."
                    .into(),
            );
        }
        let policy = McpPolicy::new(self.scope.permission);
        let reason = policy.shared_review(&entry.approvals, tool)?;
        let prompt = format!(
            "{} ({} via {}) requested a tool call.\n{endpoint}\nCall {} on {} once with these arguments?\n{args}",
            json!(agent),
            self.scope.role,
            self.scope.provider,
            json!(tool),
            json!(entry.name)
        );
        let prompt = match reason {
            Some(reason) => format!("{} · {}\n{prompt}", policy.label(), reason.summary("MCP")),
            None => prompt,
        };
        let misleading = |c| matches!(c, '\u{061c}'|'\u{200e}'|'\u{200f}'|'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}');
        if prompt.len() > 8192 || prompt.chars().any(misleading) {
            return Err("Cannot display this MCP request safely.".into());
        }
        Ok(reason.map(|reason| (reason, prompt)))
    }

    fn inventory(&self, items: &BTreeMap<String, Approved>) -> Value {
        let mut skills = vec![];
        let mut servers = vec![];
        for (id, item) in items {
            match &item.payload {
                Payload::Skill(_) => {
                    let mut summary = item.summary.clone();
                    if summary.len() > 320 {
                        summary.truncate(summary.floor_char_boundary(317));
                        summary.push('…');
                    }
                    skills.push(json!({"id":id,"name":item.name,"summary":summary}))
                }
                Payload::Mcp(_) => servers.push(json!({"id":id,"name":item.name})),
            }
        }
        let mut inventory = json!({"skills":skills,"servers":servers,"permission":McpPolicy::new(self.scope.permission).label()});
        match self.scope.permission {
            FileAccess::ReadOnly => {
                inventory["restriction"] = json!(
                    "Shared MCP calls are unavailable in Read Only because the bridge cannot verify that a service prevents changes."
                )
            }
            FileAccess::WorkspaceEdit => {
                inventory["restriction"] = json!(
                    "Local MCP programs need Full Access. Web services can act outside the checkout and require one-time approval."
                )
            }
            FileAccess::FullAccess => {}
        }
        inventory
    }

    pub(in crate::host) fn verify_project(
        &self,
        projects: &Projects,
        target: &Target,
    ) -> Result<Option<PathBuf>, String> {
        if root(projects, self.scope.project.as_deref())? != self.registered {
            return Err(CHANGED.into());
        }
        self.scope.checkout(projects, target)
    }

    pub(super) fn execute(
        &self,
        home: &Path,
        projects: &Projects,
        target: &Target,
        action: LibraryAction,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<library::mcp::Output, String> {
        let resolve = || -> Result<BTreeMap<String, Approved>, String> {
            let mut items = BTreeMap::new();
            if cancelled() {
                return Err(CHANGED.into());
            }
            let checkout = self.verify_project(projects, target)?;
            // A single read or call checks its specific entry only. The direct
            // lookup still checks source, approval, provider, role and project.
            let approved = library::approved_for_conversation(
                home,
                self.registered.as_deref(),
                checkout.as_deref(),
                &self.scope.provider,
                &self.scope.role,
                Some(&target.conversation_id),
                self.original(&action)?,
            )?;
            for item in approved {
                let id = self.scope.handle(&item);
                if self.entries.contains_key(&id) && self.scope.eligible(&item) {
                    items.insert(id, item);
                }
            }
            if cancelled() {
                return Err(CHANGED.into());
            }
            Ok(items)
        };
        let items = resolve()?;
        let (id, call) = match &action {
            LibraryAction::Inventory => return Ok(self.inventory(&items).into()),
            LibraryAction::Read { id, reference } => {
                return library::skills::read(
                    &self.bundles,
                    items.get(id).ok_or(CHANGED)?,
                    reference.as_deref(),
                )
                .map(Into::into);
            }
            LibraryAction::List { id, query, cursor } => (
                id,
                library::mcp::Request::List {
                    query: query.as_deref(),
                    cursor: cursor.as_deref(),
                },
            ),
            LibraryAction::Call {
                id,
                tool,
                arguments,
                schema_digest,
            } => (
                id,
                library::mcp::Request::Call(tool, arguments, schema_digest),
            ),
        };
        let item = items.get(id).ok_or(CHANGED)?;
        let Payload::Mcp(server) = &item.payload else {
            return Err(CHANGED.into());
        };
        // A slow handshake may race a source opt-out or checkout policy
        // change. Recheck before releasing a page or sending tools/call.
        let revalidate = || {
            if resolve()?.contains_key(id) {
                Ok(())
            } else {
                Err(CHANGED.into())
            }
        };
        library::mcp::invoke(
            home,
            (
                &item.id,
                &item.revision,
                item.autostart.then_some(id.as_str()),
            ),
            server,
            call,
            cancelled,
            &revalidate,
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn access() -> Access {
        Access {
            bundles: Default::default(),
            scope: Scope {
                execution: "run".into(),
                project: None,
                provider: "claude".into(),
                role: "researcher".into(),
                permission: FileAccess::FullAccess,
            },
            registered: None,
            entries: BTreeMap::from([(
                "handle".into(),
                Entry {
                    revision: "fixture".into(),
                    approvals: SourceApprovals::default(),
                    id: "server-id".into(),
                    name: "directory".into(),
                    endpoint: Some("Connect to https://example.invalid/mcp".into()),
                },
            )]),
        }
    }
    #[test]
    fn exact_review_blocks_secret_and_misleading_arguments() {
        let mut access = access();
        assert_eq!(
            access.review("Reader", "handle", "lookup", &json!({})),
            Ok(None)
        );
        assert!(
            access
                .review(
                    "Reader",
                    "handle",
                    "lookup",
                    &json!({"query":"Bearer sample"})
                )
                .is_err()
        );
        assert!(
            access
                .review(
                    "Reader",
                    "handle",
                    "lookup",
                    &json!({"query":"misleading\u{202e}text"})
                )
                .is_err()
        );
        access.scope.permission = FileAccess::WorkspaceEdit;
        let review = |args: &Value| access.review("Reader", "handle", "lookup", args);
        let arguments = json!({"employee":"Pat","active":true});
        let (reason, text) = review(&arguments).unwrap().unwrap();
        assert_eq!(reason, ReviewReason::Multplx);
        assert!(text.contains("Workspace Edit") && text.contains("outside"));
        for expected in [
            "Reader",
            "researcher",
            "claude",
            "lookup",
            "directory",
            "https://example.invalid/mcp",
            &arguments.to_string(),
        ] {
            assert!(text.contains(expected));
        }
        assert!(review(&json!({"credentials":[{"accessToken":"not-for-logs"}]})).is_err());
        assert!(review(&json!({"query":"Bearer sample"})).is_err());
        assert!(review(&json!({"query":"misleading\u{202e}text"})).is_err());
        assert!(
            access
                .review("Reader", "other", "lookup", &arguments)
                .is_err()
        );
    }

    #[test]
    fn observations_use_the_reviewed_bridge_entry_and_never_arguments() {
        let mut access = access();
        let call = |value| LibraryAction::Call {
            id: "handle".into(),
            tool: "lookup".into(),
            arguments: json!({"query":value}),
            schema_digest: "PRIVATE".into(),
        };
        let first = access.integration(&call("PRIVATE")).unwrap();
        assert_eq!(first.server, "directory");
        assert_eq!(first.tool, "lookup");
        assert_eq!(Some(first.clone()), access.integration(&call("other")));
        access.entries.get_mut("handle").unwrap().revision = "other".into();
        assert_ne!(Some(first), access.integration(&call("PRIVATE")));
        assert!(
            access
                .integration(&LibraryAction::List {
                    id: "handle".into(),
                    query: None,
                    cursor: None
                })
                .is_none()
        );
    }

    #[test]
    fn long_descriptions_cannot_displace_other_capabilities() {
        let items = (0..128)
            .map(|i| {
                (
                    format!("{i:064x}"),
                    Approved {
                        autostart: false,
                        id: i.to_string(),
                        name: "n".repeat(128),
                        revision: "r".into(),
                        summary: "é\"".repeat(1365),
                        manual: false,
                        payload: Payload::Skill(library::Skill {
                            instructions: "Body".into(),
                            ..Default::default()
                        }),
                    },
                )
            })
            .collect();
        let listing = access().inventory(&items);
        assert_eq!(listing["skills"].as_array().unwrap().len(), 128);
        assert!(listing.to_string().len() <= tools::MAX_INSPECT_BYTES);
    }

    #[test]
    fn mcp_transport_permission_limits_apply_before_any_connection() {
        let mut item = Approved {
            autostart: false,
            id: "id".into(),
            name: "svc".into(),
            revision: "r".into(),
            summary: "".into(),
            manual: false,
            payload: Payload::Mcp(Server::Http {
                query: None,
                query_digest: None,
                legacy_sse: false,
                headers: Default::default(),
                literals: Default::default(),
                automatic: false,
                options: Default::default(),
                url: "https://example.invalid/mcp".into(),
                bearer_env: None,
                allow: None,
                deny: vec![],
            }),
        };
        let mut scope = access().scope;
        scope.permission = FileAccess::ReadOnly;
        assert!(!scope.eligible(&item));
        scope.permission = FileAccess::WorkspaceEdit;
        assert!(scope.eligible(&item));
        item.payload = Payload::Mcp(Server::Stdio {
            cwd: None,
            literals: Default::default(),
            automatic: false,
            options: Default::default(),
            command: "/example".into(),
            args: vec![],
            sha256: "pin".into(),
            env: BTreeMap::new(),
            allow: None,
            deny: vec![],
        });
        assert!(!scope.eligible(&item));
        scope.permission = FileAccess::FullAccess;
        assert!(scope.eligible(&item));
        item.manual = true;
        assert!(!scope.eligible(&item));
    }
}
