//! Only return reviewed copies. A changed reference, opt-out, transport or
//! executable pin invalidates the entire approval for that item.
use super::*;

impl Catalog {
    pub(super) fn id(&self, item: &Candidate, scope: Option<&Scope>) -> LibraryResult<String> {
        if item.project && scope.is_none() {
            return Err(INVALID.into());
        }
        self.origin(
            &item.source,
            &item.origin,
            &item.kind,
            scope.filter(|_| item.project),
        )
    }

    pub(super) fn origin(
        &self,
        source: &str,
        origin: &str,
        kind: &str,
        scope: Option<&Scope>,
    ) -> LibraryResult<String> {
        digest(&(&self.workspace, source, kind, origin, scope))
    }

    pub(super) fn refresh(
        &self,
        root: &Path,
        project: Option<&Path>,
        selected: &[&Candidate],
    ) -> LibraryResult<Scan> {
        if selected.is_empty() {
            return Ok(Scan::default());
        }
        Ok(discovery::refresh(&user_home(root)?, project, selected))
    }
}

impl Record {
    pub(super) fn digest(&self, id: &str) -> LibraryResult<String> {
        // Preserve the v1 digest for all existing, on-demand records.
        let fields = (
            id,
            &self.project,
            &self.copy,
            &self.providers,
            &self.roles,
            self.enabled,
            &self.nonce,
        );
        if let Some(id) = &self.conversation_id {
            return digest(&("conversation", id, &self.env_file, self.autostart, fields));
        }
        if let Some(pin) = &self.env_file {
            digest(&("envFile", pin, self.autostart, fields))
        } else if self.autostart {
            digest(&("autostart", fields))
        } else {
            digest(&fields)
        }
    }

    fn for_provider(&self, provider: &str) -> bool {
        self.enabled
            && !self.copy.disabled
            && self.copy.blocked.is_none()
            && self.providers.iter().any(|p| p == provider)
    }
}

impl Server {
    pub(super) fn automatic(&self) -> bool {
        match self {
            Self::Stdio { automatic, .. } | Self::Http { automatic, .. } => *automatic,
        }
    }

    pub(super) fn entry(&self) -> Value {
        match self {
            Self::Stdio { command, args, .. } => json!({"command":command,"args":args}),
            Self::Http { url, .. } => json!({"url":url}),
        }
    }
}

impl Candidate {
    // Presentation changes (for example showing the approved URL path) do
    // not change the source, its effective policy or the executable pin.
    pub(super) fn approval_digest(&self) -> LibraryResult<String> {
        digest(&(
            &self.source,
            &self.origin,
            self.project,
            &self.name,
            &self.kind,
            &self.blocked,
            self.disabled,
            self.manual,
            &self.fingerprint,
            &self.env_file,
            &self.binding_digest,
            &self.payload,
        ))
    }

    // A v1 variable reference granted manual entry only. Keep that mode for
    // this exact definition on upgrade, including after a host restart.
    pub(super) fn retain_manual_bindings(&mut self, saved: &Candidate) {
        if saved.server().is_none_or(Server::automatic)
            || self.fingerprint != saved.fingerprint
            || self.env_file.is_some()
        {
            return;
        }
        self.set_automatic_bindings(false);
    }

    pub(super) fn set_automatic_bindings(&mut self, approved: bool) {
        if let Some(Payload::Mcp(
            Server::Stdio {
                automatic,
                literals,
                ..
            }
            | Server::Http {
                automatic,
                literals,
                ..
            },
        )) = self.payload.as_mut()
            && literals.is_empty()
        {
            *automatic = approved;
        }
    }

    pub(super) fn server(&self) -> Option<&Server> {
        if let Some(Payload::Mcp(server)) = &self.payload {
            Some(server)
        } else {
            None
        }
    }

    pub(super) fn environment(&self) -> Vec<String> {
        self.server()
            .into_iter()
            .flat_map(secrets::names)
            .cloned()
            .collect()
    }

    pub(super) fn native_conflict(&self, root: &Path) -> bool {
        self.server().is_some_and(|s| {
            settings::conflicts_native_codex(root, &self.name, &s.entry()).unwrap_or(true)
        })
    }
}

pub(crate) fn conflicts_bridge_codex(
    root: &Path,
    name: &str,
    entry: &Value,
) -> LibraryResult<bool> {
    let catalog = disk::load(root)?;
    Ok(catalog.saved.values().any(|r| {
        r.for_provider("codex")
            && r.copy
                .server()
                .is_some_and(|s| settings::same_server(name, entry, &r.copy.name, &s.entry()))
    }))
}

/// Reconcile the selected subset. Never recalculate approval from mutable
/// source bytes and never substitute a name match for an origin match.
fn fresh(
    catalog: &Catalog,
    root: &Path,
    project: Option<&Path>,
    checkout: Option<&Path>,
    selected: &[&Candidate],
) -> LibraryResult<BTreeMap<String, Candidate>> {
    let scan = if let Some(worktree) =
        checkout.filter(|path| Some(*path) != project && !selected.is_empty())
    {
        discovery::refresh_in_checkout(&user_home(root)?, project, Some(worktree), selected)
    } else {
        catalog.refresh(root, project, selected)?
    };
    // The reviewed digest includes the original definition fingerprint.
    // Only the matching in-memory candidate can supply source-bound values.
    scan.items
        .into_iter()
        .map(|mut item| {
            if let Some(saved) = selected.iter().find(|c| {
                c.origin == item.origin
                    && c.source == item.source
                    && c.kind == item.kind
                    && c.project == item.project
            }) {
                item.retain_manual_bindings(saved);
            }
            Ok((item.approval_digest()?, item))
        })
        .collect()
}

#[cfg(test)]
pub(crate) fn approved(
    root: &Path,
    project: Option<&Path>,
    provider: &str,
    role: &str,
) -> LibraryResult<Vec<Approved>> {
    approved_in_checkout(root, project, None, provider, role, None)
}

#[cfg(test)]
pub(crate) fn approved_in_checkout(
    root: &Path,
    project: Option<&Path>,
    checkout: Option<&Path>,
    provider: &str,
    role: &str,
    requested: Option<&str>,
) -> LibraryResult<Vec<Approved>> {
    approved_for_conversation(root, project, checkout, provider, role, None, requested)
}

pub(crate) fn approved_for_conversation(
    root: &Path,
    project: Option<&Path>,
    checkout: Option<&Path>,
    provider: &str,
    role: &str,
    conversation: Option<&str>,
    requested: Option<&str>,
) -> LibraryResult<Vec<Approved>> {
    if !PROVIDERS.contains(&provider) || !ROLES.contains(&role) {
        return Err(INVALID.into());
    }
    let catalog = disk::load(root)?;
    let eligible = |id: &str, r: &Record| {
        requested.is_none_or(|request| request == id)
            && r.conversation_id
                .as_deref()
                .is_none_or(|id| Some(id) == conversation)
            && r.for_provider(provider)
            && r.roles.iter().any(|choice| choice == role)
            && r.project.as_ref().is_none_or(|s| s.matches(project))
    };
    let selected = catalog
        .saved
        .iter()
        .filter(|(id, r)| eligible(id, r))
        .map(|(_, r)| &r.copy)
        .collect::<Vec<_>>();
    let mut current = fresh(&catalog, root, project, checkout, &selected)?;
    let mut result = vec![];
    for (id, r) in catalog.saved {
        if !eligible(&id, &r) || (provider == "codex" && r.copy.native_conflict(root)) {
            continue;
        }
        let Some(mut live) = current.remove(&r.copy.approval_digest()?) else {
            continue;
        };
        // Inventory and access snapshots never need environment values.
        if requested.is_some() {
            envfile::bind(&r, &mut live)?;
        } else if envfile::change(&r).is_some() {
            continue;
        }
        result.push(Approved {
            autostart: r.autostart,
            id,
            revision: r.revision,
            name: r.copy.name,
            summary: r.copy.summary,
            manual: r.copy.manual,
            payload: live.payload.ok_or(UNSAFE)?,
        });
    }
    Ok(result)
}

/// A widget has its own native grant. Never impersonate a provider or use
/// a project, conversation, local program or ordinary agent server as Jira.
/// The dedicated name and exact one-tool allowlist are both required.
pub(crate) fn widget_jira(root: &Path) -> LibraryResult<(String, String, Server)> {
    let catalog = disk::load(root)?;
    let mut matches = catalog
        .saved
        .iter()
        .filter(|(_, r)| r.copy.name == "widget-jira" && r.enabled && r.copy.kind == "mcp");
    let (id, record) = matches.next().ok_or(INVALID)?;
    if matches.next().is_some()
        || record.project.is_some()
        || record.conversation_id.is_some()
        || record.copy.disabled
        || record.copy.blocked.is_some()
        || record.copy.manual
        || record.copy.native_conflict(root)
    {
        return Err(INVALID.into());
    }
    let mut live = fresh(&catalog, root, None, None, &[&record.copy])?
        .remove(&record.copy.approval_digest()?)
        .ok_or(STALE)?;
    envfile::bind(record, &mut live)?;
    let Some(Payload::Mcp(server)) = live.payload else {
        return Err(INVALID.into());
    };
    let Server::Http {
        allow: Some(tools),
        deny,
        options,
        ..
    } = &server
    else {
        return Err(INVALID.into());
    };
    if tools != &["jira_search"]
        || deny.iter().any(|tool| tool == "jira_search")
        || options.approvals.requirement("jira_search").is_some()
    {
        return Err(INVALID.into());
    }
    mcp::auth_ready(root, id, &record.revision, &server)?;
    Ok((id.clone(), record.revision.clone(), server))
}

pub(crate) fn auth_scope(
    root: &Path,
    id: &str,
    projects: &[multplx_domain::project_registry::ProjectBinding],
) -> LibraryResult<()> {
    let catalog = disk::load(root)?;
    let record = catalog.saved.get(id).ok_or(STALE)?;
    if let Some(scope) = &record.project
        && !projects
            .iter()
            .any(|p| p.checkout_id == scope.id && Scope::registered(p) == *scope)
    {
        return Err(STALE.into());
    }
    Ok(())
}

/// Only the desktop Settings path can initiate an authorization flow.
pub(crate) fn auth_target(root: &Path, id: &str, revision: &str) -> LibraryResult<Server> {
    let catalog = disk::load(root)?;
    let record = catalog
        .saved
        .get(id)
        .filter(|r| r.revision == revision && r.enabled)
        .ok_or(STALE)?;
    let project = record.project.as_ref().map(|s| s.path.as_path());
    if record.project.as_ref().is_some_and(|s| !s.matches(project)) {
        return Err(STALE.into());
    }
    let mut live = fresh(&catalog, root, project, None, &[&record.copy])?
        .remove(&record.copy.approval_digest()?)
        .ok_or(STALE)?;
    envfile::bind(record, &mut live)?;
    live.server().cloned().ok_or_else(|| INVALID.into())
}

pub(crate) fn skill_rows(root: &Path, projects: &[PathBuf]) -> LibraryResult<Vec<SkillRow>> {
    let catalog = disk::load(root)?;
    let mut groups: BTreeMap<Option<&Path>, Vec<(&String, &Record)>> = BTreeMap::new();
    for (id, r) in &catalog.saved {
        if !matches!(r.copy.payload, Some(Payload::Skill(_))) {
            continue;
        }
        let project = r.project.as_ref().map(|s| s.path.as_path());
        if r.project
            .as_ref()
            .is_some_and(|s| !projects.contains(&s.path) || !s.matches(project))
        {
            continue;
        }
        groups.entry(project).or_default().push((id, r));
    }
    let mut result = vec![];
    for (project, records) in groups {
        let selected = records
            .iter()
            .filter(|(_, r)| r.enabled)
            .map(|(_, r)| &r.copy)
            .collect::<Vec<_>>();
        let current = fresh(&catalog, root, project, None, &selected)?;
        for (id, r) in records {
            result.push(SkillRow {
                conversation_id: r.conversation_id.clone(),
                id: id.clone(),
                revision: r.revision.clone(),
                name: r.copy.name.clone(),
                summary: r.copy.summary.clone(),
                enabled: r.enabled && current.contains_key(&r.copy.approval_digest()?),
                manual: r.copy.manual,
                providers: r.providers.clone(),
                project: project.map(Path::to_path_buf),
                roles: r.roles.clone(),
            });
        }
    }
    Ok(result)
}
