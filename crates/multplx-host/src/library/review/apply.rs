//! Validate all choices against the same snapshot. No partial batch effects.
use super::*;

fn valid(values: &[String], allowed: &[&str]) -> bool {
    values.len() <= allowed.len()
        && values.iter().all(|v| allowed.contains(&v.as_str()))
        && values.iter().collect::<BTreeSet<_>>().len() == values.len()
}

impl Choice {
    fn save(&self, scope: Option<&Scope>, selection: &LibraryChoice) -> LibraryResult<Record> {
        let row = &self.row;
        if row.blocked.is_some()
            || self.candidate.payload.is_none()
            || (selection.autostart
                && (!selection.enabled || !row.local_stdio || self.candidate.project))
            || (selection.enabled
                && (row.disabled
                    || selection
                        .providers
                        .iter()
                        .any(|p| row.incompatible.contains_key(p))
                    || ((row.source_values || !row.environment.is_empty())
                        && !selection.approve_environment)))
        {
            return Err(INVALID.into());
        }
        let mut record = Record {
            conversation_id: selection.conversation_id.clone(),
            project: scope.filter(|_| self.candidate.project).cloned(),
            copy: self.candidate.clone(),
            env_file: envfile::approve(&self.candidate, selection)?,
            nonce: disk::nonce()?,
            roles: selection.roles.clone(),
            providers: selection.providers.clone(),
            enabled: selection.enabled,
            autostart: selection.autostart,
            revision: String::new(),
        };
        // Only an explicit, enabled reapproval upgrades v1 named inputs.
        if selection.enabled && selection.approve_environment && !row.environment.is_empty() {
            record.copy.set_automatic_bindings(true);
        }
        record.revision = record.digest(&row.id)?;
        Ok(record)
    }
}

pub(crate) fn validate_choices(choices: &[LibraryChoice]) -> LibraryResult<()> {
    if choices.is_empty() || choices.len() > LIMIT {
        return Err(INVALID.into());
    }
    let mut seen = BTreeSet::new();
    for choice in choices {
        if choice
            .conversation_id
            .as_deref()
            .is_some_and(|id| !multplx_core::mcp::visible(id))
            || !seen.insert(&choice.id)
            || !valid(&choice.providers, &PROVIDERS)
            || !valid(&choice.roles, &ROLES)
            || (choice.enabled && (choice.providers.is_empty() || choice.roles.is_empty()))
        {
            return Err(INVALID.into());
        }
    }
    Ok(())
}

fn apply(
    catalog: &mut Catalog,
    review: &Review,
    scope: Option<&Scope>,
    choices: &[LibraryChoice],
) -> LibraryResult<()> {
    for choice in choices {
        // Revocation never grants a new source, role, or destination. Let
        // the user turn off a pinned copy even after losing the source.
        if !choice.enabled
            && let Some(saved) = catalog.saved.get_mut(&choice.id)
        {
            review.check_saved(&choice.id, &choice.revision, saved, scope)?;
            saved.enabled = false;
            saved.autostart = false;
            saved.env_file = None;
            saved.nonce = disk::nonce()?;
            saved.revision = saved.digest(&choice.id)?;
            continue;
        }
        let item = review.find(&choice.id, &choice.revision)?;
        let record = item.save(scope, choice)?;
        if record.enabled
            && catalog.saved.iter().any(|(id, r)| {
                id != &choice.id
                    && r.enabled
                    && (r.project.is_none()
                        || record.project.is_none()
                        || r.project == record.project)
                    && record.providers.iter().any(|p| r.providers.contains(p))
                    && conflicts(&record.copy, &r.copy)
            })
        {
            return Err("Choose one version of a conflicting tool per destination.".into());
        }
        catalog.saved.insert(choice.id.clone(), record);
    }
    Ok(())
}

pub(crate) fn execute(
    root: &Path,
    scope: Option<Scope>,
    action: &SettingsAction,
) -> LibraryResult<Value> {
    use SettingsAction::*;
    let mut catalog = disk::load(root)?;
    if let LibraryReadLocal { id, revision } = action {
        if scope.is_some() {
            return Err(INVALID.into());
        }
        let (record, definition) = editable_local(root, &catalog, id, revision)?;
        // Older records may predate today's filters. Check presentation
        // safety without opening a missing executable or reading any inputs.
        if std::iter::once(&definition.command)
            .chain(&definition.args)
            .chain(&definition.cwd)
            .any(|text| discovery::sensitive_server_argument(text))
            || definition.env_vars.iter().any(|key| {
                !multplx_core::mcp::visible(key)
                    || !key.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
            })
        {
            return Err("Remove and recreate this command without inline credentials.".into());
        }
        let mut body = json!(definition);
        body["revision"] = json!(revision);
        body["providers"] = json!(record.providers);
        body["roles"] = json!(record.roles);
        body["conversation_id"] = json!(record.conversation_id);
        body["enabled"] = json!(record.enabled);
        body["autostart"] = json!(record.autostart);
        return Ok(body);
    }
    let review = Review::build(root, scope.as_ref(), &catalog, action)?;
    let changed = match action {
        LibraryScan { .. }
        | LibraryList { .. }
        | LibraryPreviewLocal { .. }
        | LibraryPreviewEditLocal { .. } => {
            return review.view();
        }
        LibraryAddLocal { choice, .. } | LibraryEditLocal { choice, .. } => {
            if let LibraryEditLocal { id, .. } = action {
                // Chat-specific grants keep their original conversation.
                // Reassigning a chat belongs to the separate assignment UI.
                if *id != choice.id
                    || catalog.saved.get(id).ok_or(STALE)?.conversation_id != choice.conversation_id
                {
                    return Err(STALE.into());
                }
                // Replace even when saving disabled. Only this in-memory copy
                // changes until every choice and the new pin are validated.
                catalog.saved.remove(id).ok_or(STALE)?;
            } else if !choice.enabled {
                // Adding a definition cannot revoke an existing grant.
                return Err(INVALID.into());
            }
            let choices = std::slice::from_ref(choice);
            validate_choices(choices)?;
            apply(&mut catalog, &review, None, choices)?;
            vec![&choice.id]
        }
        LibraryApply { choices, .. } => {
            apply(&mut catalog, &review, scope.as_ref(), choices)?;
            choices.iter().map(|c| &c.id).collect::<Vec<_>>()
        }
        LibraryRemove { id, revision, .. } => {
            review.check_saved(
                id,
                revision,
                catalog.saved.get(id).ok_or(STALE)?,
                scope.as_ref(),
            )?;
            catalog.saved.remove(id).ok_or(STALE)?;
            vec![id]
        }
        _ => return Err(INVALID.into()),
    };
    disk::save(root, &catalog)?;
    for id in changed {
        auth::forget(root, id);
        secrets::forget(root, id);
        mcp::catalog_changed(root, id, catalog.saved.get(id).map(|r| r.revision.as_str()));
    }
    Ok(Value::Null)
}
