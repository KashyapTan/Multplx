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
        digest(&(
            id,
            &self.project,
            &self.copy,
            &self.providers,
            &self.roles,
            self.enabled,
            &self.nonce,
        ))
    }

    fn for_provider(&self, provider: &str) -> bool {
        self.enabled
            && !self.copy.disabled
            && self.copy.blocked.is_none()
            && self.providers.iter().any(|p| p == provider)
    }
}

impl Server {
    pub(super) fn entry(&self) -> Value {
        match self {
            Self::Stdio { command, args, .. } => json!({"command":command,"args":args}),
            Self::Http { url, .. } => json!({"url":url}),
        }
    }
}

impl Candidate {
    pub(super) fn server(&self) -> Option<&Server> {
        if let Some(Payload::Mcp(server)) = &self.payload {
            Some(server)
        } else {
            None
        }
    }

    pub(super) fn environment(&self) -> Vec<String> {
        match self.server() {
            Some(Server::Stdio { env, .. }) => env
                .values()
                .cloned()
                .collect::<std::collections::BTreeSet<_>>()
                .into_iter()
                .collect(),
            Some(Server::Http { bearer_env, .. }) => bearer_env.iter().cloned().collect(),
            None => vec![],
        }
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
) -> LibraryResult<std::collections::BTreeSet<String>> {
    let scan = if let Some(worktree) =
        checkout.filter(|path| Some(*path) != project && !selected.is_empty())
    {
        discovery::refresh_in_checkout(&user_home(root)?, project, Some(worktree), selected)
    } else {
        catalog.refresh(root, project, selected)?
    };
    scan.items.iter().map(digest).collect()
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

pub(crate) fn approved_in_checkout(
    root: &Path,
    project: Option<&Path>,
    checkout: Option<&Path>,
    provider: &str,
    role: &str,
    requested: Option<&str>,
) -> LibraryResult<Vec<Approved>> {
    if !PROVIDERS.contains(&provider) || !ROLES.contains(&role) {
        return Err(INVALID.into());
    }
    let catalog = disk::load(root)?;
    let eligible = |id: &str, r: &Record| {
        requested.is_none_or(|request| request == id)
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
    let current = fresh(&catalog, root, project, checkout, &selected)?;
    let mut result = vec![];
    for (id, r) in catalog.saved {
        if !eligible(&id, &r)
            || !current.contains(&digest(&r.copy)?)
            || (provider == "codex" && r.copy.native_conflict(root))
        {
            continue;
        }
        result.push(Approved {
            id,
            revision: r.revision,
            name: r.copy.name,
            summary: r.copy.summary,
            manual: r.copy.manual,
            payload: r.copy.payload.ok_or(UNSAFE)?,
        });
    }
    Ok(result)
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
    if record.project.as_ref().is_some_and(|s| !s.matches(project))
        || !fresh(&catalog, root, project, None, &[&record.copy])?.contains(&digest(&record.copy)?)
    {
        return Err(STALE.into());
    }
    record.copy.server().cloned().ok_or_else(|| INVALID.into())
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
                id: id.clone(),
                revision: r.revision.clone(),
                name: r.copy.name.clone(),
                summary: r.copy.summary.clone(),
                enabled: r.enabled && current.contains(&digest(&r.copy)?),
                manual: r.copy.manual,
                providers: r.providers.clone(),
                project: project.map(Path::to_path_buf),
                roles: r.roles.clone(),
            });
        }
    }
    Ok(result)
}
