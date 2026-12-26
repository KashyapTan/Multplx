//! A review contains display metadata and opaque comparisons only. Rebuild the
//! exact selection inside the host before committing the entire batch.
use super::*;
use std::collections::BTreeSet;
mod apply;
pub(crate) use apply::{execute, validate_choices};

struct Source<'a> {
    id: String,
    candidate: Candidate,
    prior: Option<&'a Record>,
}

pub(super) struct SavedServer {
    pub row: LibraryItem,
    pub configuration: Option<multplx_core::mcp::ConfigurationPreview>,
}

/// Reuse the reviewed assignment checks without scanning unrelated skills
/// or materializing the full desktop review for every saved project.
pub(super) fn saved_servers(
    root: &Path,
    catalog: &Catalog,
    scope: Option<&Scope>,
) -> LibraryResult<Vec<SavedServer>> {
    let action = SettingsAction::LibraryList {
        project_id: scope.map(|s| s.id.clone()),
    };
    let (sources, _) = Source::collect(root, scope, catalog, &action)?;
    sources
        .into_iter()
        .map(|source| {
            let choice = source.choice(root, scope, catalog, false)?;
            Ok(SavedServer {
                row: choice.row,
                configuration: choice.candidate.configuration,
            })
        })
        .collect()
}

struct Choice {
    row: LibraryItem,
    candidate: Candidate,
}

struct Review {
    choices: Vec<Choice>,
    warnings: Vec<String>,
}

fn conflicts(first: &Candidate, second: &Candidate) -> bool {
    if first.kind != second.kind {
        return false;
    }
    match (first.server(), second.server()) {
        (Some(a), Some(b)) => {
            // A single launcher may expose several distinct services. Keep
            // normalized name collisions and equivalent launches exclusive.
            settings::same_server_name(&first.name, &second.name)
                || (settings::same_server(&first.name, &a.entry(), &second.name, &b.entry())
                    && first.binding_digest == second.binding_digest
                    && match (a, b) {
                        (
                            Server::Stdio { cwd, env, .. },
                            Server::Stdio {
                                cwd: dir,
                                env: vars,
                                ..
                            },
                        ) => cwd == dir && env == vars,
                        (
                            Server::Http {
                                headers,
                                query_digest,
                                bearer_env,
                                ..
                            },
                            Server::Http {
                                headers: other,
                                query_digest: options,
                                bearer_env: token,
                                ..
                            },
                        ) => headers == other && bearer_env == token && query_digest == options,
                        _ => false,
                    })
        }
        _ => first.name.eq_ignore_ascii_case(&second.name),
    }
}

fn destinations(
    root: &Path,
    catalog: &Catalog,
    id: &str,
    source: &Candidate,
    scope: Option<&Scope>,
) -> BTreeMap<String, String> {
    let mut reasons = BTreeMap::new();
    for (other, existing) in &catalog.saved {
        if other == id
            || !existing.enabled
            || (source.project && existing.project.is_some() && existing.project.as_ref() != scope)
            || !conflicts(source, &existing.copy)
        {
            continue;
        }
        for provider in &existing.providers {
            reasons.insert(
                provider.clone(),
                "Disable the conflicting library item first.".into(),
            );
        }
    }
    if source.native_conflict(root) {
        reasons.insert(
            "codex".into(),
            "Review the existing workspace server in MCP settings first.".into(),
        );
    }
    reasons
}

impl<'a> Source<'a> {
    fn collect(
        root: &Path,
        scope: Option<&Scope>,
        catalog: &'a Catalog,
        action: &SettingsAction,
    ) -> LibraryResult<(Vec<Self>, Vec<String>)> {
        use SettingsAction::*;
        if let LibraryPreviewLocal { server } | LibraryAddLocal { server, .. } = action {
            if scope.is_some() {
                return Err(INVALID.into());
            }
            let candidate = local::candidate(server)?;
            let id = catalog.id(&candidate, None)?;
            if catalog.saved.contains_key(&id) {
                return Err("This local server already exists. Manage it in the Tool Library or choose another name.".into());
            }
            let source = Self {
                id,
                candidate,
                prior: None,
            };
            return Ok((vec![source], vec![]));
        }
        let discover = matches!(action, LibraryScan { .. });
        let mut requested = BTreeSet::new();
        match action {
            LibraryApply { choices, .. } => {
                validate_choices(choices)?;
                for c in choices {
                    if c.enabled
                        || catalog
                            .saved
                            .get(&c.id)
                            .is_none_or(|r| r.revision != c.revision)
                    {
                        requested.insert(&c.id);
                    }
                }
            }
            LibraryRemove { id, revision, .. }
                if catalog
                    .saved
                    .get(id)
                    .is_none_or(|r| r.revision != *revision) =>
            {
                requested.insert(id);
            }
            _ => {}
        }
        let mutation = !action.is_read();
        let project = scope
            .filter(|s| s.identity.is_some())
            .map(|s| s.path.as_path());
        let visible = |r: &Record| {
            r.project
                .as_ref()
                .is_none_or(|s| s.same_registration(scope))
        };
        let selected = catalog
            .saved
            .values()
            .filter(|r| r.project.is_none() || r.project.as_ref() == scope)
            .map(|r| &r.copy)
            .collect::<Vec<_>>();
        let Scan {
            items,
            mut warnings,
        } = if discover {
            discovery::scan(&user_home(root)?, project)
        } else if mutation {
            // The main handler serializes commits. Only re-open the reviewed
            // origins; ordinary revocation needs no mutable source at all.
            if requested.is_empty() {
                return Ok((vec![], vec![]));
            }
            let workspace = requested
                .iter()
                .filter_map(|id| catalog.saved.get(*id))
                .map(|r| &r.copy)
                .filter(|item| item.source == local::SOURCE)
                .collect::<Vec<_>>();
            let mut scan = if workspace.len() == requested.len() {
                Scan::default()
            } else {
                discovery::review(
                    &user_home(root)?,
                    project,
                    &|source, origin, kind, local| {
                        catalog
                            .origin(source, origin, kind, scope.filter(|_| local))
                            .is_ok_and(|id| requested.contains(&id))
                    },
                )
            };
            local::refresh(&workspace, &mut scan);
            scan
        } else {
            catalog.refresh(root, project, &selected)?
        };
        let mut candidates = BTreeMap::new();
        for item in items {
            if candidates.insert(catalog.id(&item, scope)?, item).is_some() {
                return Err(
                    "Two tools have the same source identity. Check the source settings.".into(),
                );
            }
        }
        if discover {
            // An earlier unselected entry may exhaust the broad scan budget.
            // Check missing approved origins independently before marking them stale.
            let missing = catalog
                .saved
                .iter()
                .filter(|(id, r)| {
                    !candidates.contains_key(*id)
                        && (r.project.is_none() || r.project.as_ref() == scope)
                })
                .map(|(_, r)| &r.copy)
                .collect::<Vec<_>>();
            let refreshed = catalog.refresh(root, project, &missing)?;
            for item in refreshed.items {
                candidates.insert(catalog.id(&item, scope)?, item);
            }
        }
        // Always prioritize the reviewed origin over an identical alternative.
        let mut rows = Vec::new();
        for (id, old) in &catalog.saved {
            if !visible(old) || (mutation && !requested.contains(id)) {
                continue;
            }
            let source = candidates.remove(id).unwrap_or_else(|| {
                let mut unavailable = old.copy.clone();
                unavailable.blocked = Some(if old.project.is_some() && old.project.as_ref()!=scope {
                    "The original project folder moved or is unavailable. Review its new location before importing again.".into()
                } else {
                    "Source unavailable. Restore it and find tools again, or remove this copy.".into()
                });
                unavailable.payload = None;
                unavailable
            });
            rows.push(Self {
                id: id.clone(),
                candidate: source,
                prior: Some(old),
            });
        }
        if discover || mutation {
            rows.extend(candidates.into_iter().map(|(id, candidate)| Self {
                id,
                candidate,
                prior: None,
            }));
        }
        if scope.is_some() && project.is_none() {
            warnings
                .push("The project folder is unavailable. Locate it before enabling tools.".into());
        }
        Ok((rows, warnings))
    }

    fn choice(
        self,
        root: &Path,
        scope: Option<&Scope>,
        catalog: &Catalog,
        mutation: bool,
    ) -> LibraryResult<Choice> {
        let Self {
            id,
            mut candidate,
            prior,
        } = self;
        let stale_file = prior.filter(|r| r.enabled).and_then(envfile::change);
        let changed = if let Some(r) = prior {
            candidate.retain_manual_bindings(&r.copy);
            stale_file.is_some() || r.copy.approval_digest()? != candidate.approval_digest()?
        } else {
            false
        };
        let revision = match prior {
            Some(r) if !changed || candidate.blocked.is_some() => r.revision.clone(),
            Some(r) if stale_file.is_some() => {
                digest(&(&id, &candidate, &r.revision, &stale_file))?
            }
            _ => digest(&(&id, &candidate, prior.map(|r| &r.revision)))?,
        };
        let enabled = !changed && prior.is_some_and(|r| r.enabled);
        let server = candidate.server().filter(|_| enabled && !mutation);
        let autostart = enabled && prior.is_some_and(|r| r.autostart);
        let mut row = LibraryItem {
            native: None,
            source_path: candidate.source_path.clone(),
            plugin: candidate.plugin.clone(),
            alternate_sources: vec![],
            alternate_plugins: vec![],
            conversation_id: prior.and_then(|r| r.conversation_id.clone()),
            env_file: candidate.env_file.as_ref().map(|file| file.path.clone()),
            env_file_external: candidate.env_file.as_ref().map(|file| file.external),
            source_values: candidate.server().is_some_and(Server::automatic),
            local_stdio: matches!(candidate.server(), Some(Server::Stdio { .. }))
                || prior.is_some_and(|r| {
                    r.copy.source == local::SOURCE
                        && matches!(r.copy.server(), Some(Server::Stdio { .. }))
                }),
            autostart,
            startup_status: (autostart && !mutation)
                .then(|| mcp::startup_status(root, &id, &revision)),
            revision: revision.clone(),
            source: candidate.source.clone(),
            kind: candidate.kind.clone(),
            project_id: scope.filter(|_| candidate.project).map(|s| s.id.clone()),
            name: candidate.name.clone(),
            summary: candidate.summary.clone(),
            detail: candidate.detail.clone(),
            skill_executable_indices: match &candidate.payload {
                Some(Payload::Skill(skill)) => Some(
                    skill
                        .references
                        .keys()
                        .chain(skill.assets.keys())
                        .enumerate()
                        .filter_map(|(i, path)| skill.executable.contains(path).then_some(i))
                        .collect(),
                ),
                _ => None,
            },
            warnings: candidate.warnings.clone(),
            blocked: candidate.blocked.clone(),
            conflicts: vec![],
            incompatible: destinations(root, catalog, &id, &candidate, scope),
            disabled: candidate.disabled,
            manual: candidate.manual,
            environment: candidate.environment(),
            authentication: server.and_then(|s| {
                // Session inputs were bound alongside the file's private values.
                // Do not read those values back into an inventory operation.
                if candidate.env_file.is_some()
                    && (secrets::names(s).is_empty()
                        || secrets::generation(root, &id, &revision) != 0)
                {
                    None
                } else {
                    mcp::auth_ready(root, &id, &revision, s).err()
                }
            }),
            service_auth: server.and_then(|s| auth::status(root, &id, &revision, s)),
            saved_enabled: prior.is_some_and(|r| r.enabled),
            imported: prior.is_some(),
            changed,
            providers: prior.map(|r| r.providers.clone()).unwrap_or_default(),
            roles: prior.map(|r| r.roles.clone()).unwrap_or_default(),
            enabled,
            id,
        };

        if stale_file.is_some() {
            row.warnings.push(envfile::CHANGED.into());
        }
        if scope.is_some_and(|s| s.identity.is_none()) {
            row.enabled = false;
            row.blocked
                .get_or_insert_with(|| "Locate the original project folder first.".into());
        }
        Ok(Choice { row, candidate })
    }
}

impl Candidate {
    fn duplicate_key(&self) -> LibraryResult<String> {
        digest(&(
            self.project,
            self.disabled,
            self.manual,
            (self.kind == "skill").then_some((&self.name, &self.summary, &self.bundle_digest)),
            &self.binding_digest,
            &self.env_file,
            &self.payload,
        ))
    }
}

/// The library list can carry a newer review token if an installed script
/// changed. Accept that exact token, but never a stale assignment or another
/// origin. Reconstruct only the workspace command, never a provider source.
fn editable_local<'a>(
    root: &Path,
    catalog: &'a Catalog,
    id: &str,
    revision: &str,
) -> LibraryResult<(&'a Record, crate::protocol::LocalServer)> {
    let record = catalog
        .saved
        .get(id)
        .filter(|r| r.project.is_none())
        .ok_or(STALE)?;
    let definition = local::definition(&record.copy).ok_or(STALE)?;
    if record.revision != revision {
        let original = Source {
            id: id.into(),
            candidate: local::candidate(&definition)?,
            prior: Some(record),
        };
        if original.choice(root, None, catalog, true)?.row.revision != revision {
            return Err(STALE.into());
        }
    }
    Ok((record, definition))
}

impl Review {
    fn build(
        root: &Path,
        scope: Option<&Scope>,
        catalog: &Catalog,
        action: &SettingsAction,
    ) -> LibraryResult<Self> {
        use SettingsAction::*;
        if let LibraryPreviewEditLocal {
            id,
            revision,
            server,
        }
        | LibraryEditLocal {
            id,
            revision,
            server,
            ..
        } = action
        {
            let (record, original) = editable_local(root, catalog, id, revision)?;
            if scope.is_some() || server.name != original.name {
                return Err(STALE.into());
            }
            let candidate = local::candidate(server)?;
            if catalog.id(&candidate, None)? != *id {
                return Err(STALE.into());
            }
            // Never inherit previous approval, automatic startup or inputs.
            // Bind the new executable pin to this exact grant and preview.
            let mut choice = Source {
                id: id.clone(),
                candidate,
                prior: None,
            }
            .choice(root, None, catalog, true)?;
            choice.row.revision = digest(&(
                "edit-local",
                &record.revision,
                revision,
                &choice.row.revision,
            ))?;
            return Ok(Self {
                choices: vec![choice],
                warnings: vec![],
            });
        }
        let (rows, mut warnings) = Source::collect(root, scope, catalog, action)?;
        let mut seen = BTreeMap::<String, usize>::new();
        let mut choices = Vec::<Choice>::new();
        let mut duplicates = 0;
        // A stale or unavailable copy cannot stand in for a matching
        // candidate. Compare live origins only. Apply independently checks
        // destination conflicts against the saved approvals.
        for source in rows {
            let choice = source.choice(root, scope, catalog, !action.is_read())?;
            if choice.candidate.payload.is_some()
                && choice.row.blocked.is_none()
                && !choice.row.changed
            {
                let key = choice.candidate.duplicate_key()?;
                let index = *seen.entry(key).or_insert(choices.len());
                // Keep every saved destination independently revocable, even
                // when separate origins have converged on the same contents.
                if index != choices.len() && !choice.row.imported {
                    let first = &mut choices[index].row;
                    if choice.row.source != first.source
                        && !first.alternate_sources.contains(&choice.row.source)
                    {
                        first.alternate_sources.push(choice.row.source);
                    }
                    if let Some(plugin) = choice.row.plugin
                        && first.plugin.as_ref() != Some(&plugin)
                        && !first.alternate_plugins.contains(&plugin)
                    {
                        first.alternate_plugins.push(plugin);
                    }
                    duplicates += 1;
                    continue;
                }
            }
            choices.push(choice);
        }
        for choice in &mut choices {
            let row = &mut choice.row;
            if !row.alternate_sources.is_empty() || !row.alternate_plugins.is_empty() {
                row.alternate_sources.sort();
                row.alternate_plugins.sort();
                let sources = row
                    .alternate_sources
                    .iter()
                    .cloned()
                    .chain(
                        row.alternate_plugins
                            .iter()
                            .take(4)
                            .map(|name| format!("plugin {name}")),
                    )
                    .collect::<Vec<_>>()
                    .join(", ");
                row.warnings.push(format!("Identical copies also found in {sources}. Approval applies only to the displayed source."));
            }
        }
        if duplicates > 0 {
            warnings.push(format!("Skipped {duplicates} identical copies."));
        }
        Ok(Self { choices, warnings })
    }

    fn view(mut self) -> LibraryResult<Value> {
        let choices = &mut self.choices;
        for index in 0..choices.len() {
            let conflicts = choices
                .iter()
                .enumerate()
                .filter(|(other, c)| {
                    index != *other && conflicts(&choices[index].candidate, &c.candidate)
                })
                .map(|(_, c)| c.row.id.clone())
                .take(16)
                .collect::<Vec<_>>();
            if !conflicts.is_empty() {
                choices[index].row.conflicts = conflicts;
                choices[index].row.warnings.push(
                    "Another source has the same name or server. Choose one per destination."
                        .into(),
                );
            }
        }
        let mut view = LibraryView {
            items: vec![],
            warnings: self.warnings,
        };
        let mut size = serde_json::to_vec(&view).map_err(|_| UNSAFE)?.len();
        let mut saved = self.choices.iter().filter(|c| c.row.imported).count();
        for Choice { mut row, candidate } in self.choices {
            let mut bytes = serde_json::to_vec(&row).map_err(|_| UNSAFE)?.len() + 1;
            let available = (crate::protocol::MAX_FRAME_BYTES - 4096).saturating_sub(size);
            // A long bundle inventory must never hide a different item's
            // revoke/remove controls. Keep the command, consent and status.
            if row.imported {
                if bytes > available / saved {
                    row.conflicts.clear();
                    row.skill_executable_indices = None;
                    if let Some(Payload::Skill(skill)) = &candidate.payload {
                        row.summary = row.summary.chars().take(160).collect();
                        row.detail =
                            format!("SKILL.md and {} reference files", skill.references.len());
                        row.warnings
                            .push("Some descriptions and file names were shortened to fit.".into());
                    } else if candidate.kind == "skill" {
                        row.summary.clear();
                        row.detail.clear();
                    }
                    bytes = serde_json::to_vec(&row).map_err(|_| UNSAFE)?.len() + 1;
                }
                saved -= 1;
            }
            if bytes > available {
                view.warnings
                    .push("Some tools are too large to display together.".into());
                break;
            }
            size += bytes;
            view.items.push(row);
        }
        serde_json::to_value(view).map_err(|_| UNSAFE.into())
    }

    fn check_saved(
        &self,
        id: &str,
        revision: &str,
        saved: &Record,
        scope: Option<&Scope>,
    ) -> LibraryResult<()> {
        if saved
            .project
            .as_ref()
            .is_some_and(|s| !s.same_registration(scope))
        {
            return Err(STALE.into());
        }
        if saved.revision != revision {
            self.find(id, revision)?;
        }
        Ok(())
    }

    fn find(&self, id: &str, revision: &str) -> LibraryResult<&Choice> {
        self.choices
            .iter()
            .find(|c| c.row.id == id && c.row.revision == revision)
            .ok_or_else(|| STALE.into())
    }
}

#[test]
fn long_descriptions_and_reference_lists_preserve_every_revoke_control() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path();
    let catalog = Catalog {
        workspace: "test".into(),
        saved: BTreeMap::new(),
    };
    let mut choices = vec![];
    for i in 0..LIMIT {
        let candidate = Candidate {
            source: "shared".into(),
            kind: "skill".into(),
            name: format!("docs-{i}"),
            summary: "文".repeat(1300),
            detail: "reference-name.md, ".repeat(500),
            payload: Some(Payload::Skill(Skill {
                instructions: "Read".into(),
                ..Default::default()
            })),
            ..Default::default()
        };
        let record = Record {
            conversation_id: None,
            project: None,
            autostart: false,
            copy: candidate.clone(),
            env_file: None,
            enabled: true,
            providers: vec!["codex".into()],
            roles: vec!["reviewer".into()],
            nonce: String::new(),
            revision: digest(&i).unwrap(),
        };
        let row = Source {
            id: digest(&i).unwrap(),
            candidate,
            prior: Some(&record),
        };
        choices.push(row.choice(root, None, &catalog, false).unwrap());
    }
    let reply = Review {
        choices,
        warnings: vec![],
    }
    .view()
    .unwrap();
    let rows = reply["items"].as_array().unwrap();
    assert_eq!(rows.len(), LIMIT);
    let mut compacted = 0;
    for (i, row) in rows.iter().enumerate() {
        assert_eq!(row["id"], digest(&i).unwrap());
        if row["detail"] == "SKILL.md and 0 reference files" {
            compacted += 1;
            assert!(row.get("skill_executable_indices").is_none());
        }
        assert_eq!(row["saved_enabled"], true);
        assert_eq!(row["enabled"], true);
        assert!(row["blocked"].is_null());
    }
    assert!(compacted > 0);
    assert!(serde_json::to_vec(&reply).unwrap().len() < crate::protocol::MAX_FRAME_BYTES - 4096);
}

/// Re-discover just the selected origin. A saved project row opened from
/// Skills has no project selector, so recover its registration from disk.
pub(crate) fn view_skill(
    root: &Path,
    bindings: &[multplx_domain::project_registry::ProjectBinding],
    project: Option<&str>,
    id: &str,
    revision: &str,
) -> LibraryResult<Value> {
    let catalog = disk::load(root)?;
    let prior = catalog.saved.get(id);
    let scope = project
        .or_else(|| prior?.project.as_ref().map(|s| s.id.as_str()))
        .map(|project| {
            bindings
                .iter()
                .find(|b| b.checkout_id == project && b.at_registered_location())
                .map(Scope::registered)
                .ok_or(STALE)
        })
        .transpose()?;
    let scope = scope.as_ref();
    if prior.is_some_and(|r| r.project.is_some() && r.project.as_ref() != scope) {
        return Err(STALE.into());
    }
    let scan = discovery::review(
        &user_home(root)?,
        scope
            .filter(|s| s.identity.is_some())
            .map(|s| s.path.as_path()),
        &|source, origin, kind, local| {
            kind == "skill"
                && catalog
                    .origin(source, origin, kind, scope.filter(|_| local))
                    .is_ok_and(|key| key == id)
        },
    );
    let mut candidates = scan
        .items
        .into_iter()
        .filter(|item| item.kind == "skill" && catalog.id(item, scope).is_ok_and(|key| key == id));
    let candidate = candidates.next().ok_or(STALE)?;
    if candidates.next().is_some() || candidate.blocked.is_some() {
        return Err(STALE.into());
    }
    let choice = Source {
        id: id.into(),
        prior,
        candidate,
    }
    .choice(root, scope, &catalog, false)?;
    if choice.row.revision != revision {
        return Err(STALE.into());
    }
    match choice.candidate.payload {
        Some(Payload::Skill(skill)) => skill.preview(),
        _ => Err(INVALID.into()),
    }
}
