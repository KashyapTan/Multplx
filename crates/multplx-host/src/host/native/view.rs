//! Merge independent, account-scoped rows with the file discovery view.
//! A cursor belongs to the exact verified inventory and project.
use super::*;
use serde_json::{Value, json};

pub(super) struct Row<'a> {
    id: &'a str,
    pub(super) provider: &'a str,
    pub(super) owner: &'a str,
    pub(super) binding: &'a str,
    pub(super) item: &'a NativeCapability,
    saved: Option<&'a Assignment>,
    exclusions: Vec<NativeExclusion>,
    pub(super) missing: bool,
}

impl Row<'_> {
    pub(super) fn revision(&self, project: Option<&str>) -> String {
        digest(&(
            self.id,
            self.binding,
            self.item,
            project,
            self.missing,
            &self.exclusions,
            self.saved.map(|s| &s.revision),
        ))
    }

    pub(super) fn blocked(&self) -> Option<&'static str> {
        self.missing
            .then_some(MISSING)
            .or_else(|| self.item.blocked())
    }

    pub(super) fn check(&self, project: Option<&str>, choice: &NativeChoice) -> Result<(), String> {
        if choice.providers.first().map(String::as_str) != Some(self.provider)
            || self.revision(project) != choice.revision
            || choice.enabled && self.blocked().is_some()
            || choice.remove
                && !self
                    .saved
                    .is_some_and(|s| s.project_id.as_deref() == project)
        {
            return Err(STALE.into());
        }
        Ok(())
    }

    fn render(&self, project: Option<&str>) -> LibraryItem {
        let item = self.item;
        let saved = self.saved;
        let imported = saved.is_some_and(|s| s.project_id.as_deref() == project);
        let mut warnings = vec![];
        if !imported && saved.is_some() {
            warnings
                .push("Inherited from workspace. Saving here overrides this project only.".into());
        }
        if !self.exclusions.is_empty() {
            warnings.push("An exclusion applies to this item or a required integration. Check access for the intended role and chat.".into());
        }
        if imported && saved.is_some_and(|s| s.conversation_id.is_some()) {
            warnings
                .push("Changing the chat replaces the previous assignment in this scope.".into());
        }
        if self.missing || saved.is_some_and(|s| s.suspended) && self.blocked().is_none() {
            warnings.push("The provider inventory changed. Review the assignment again.".into());
        }
        let mut incompatible = BTreeMap::new();
        for provider in ["codex", "claude", "cursor"] {
            if provider != self.provider {
                incompatible.insert(
                    provider.into(),
                    "Requires its own account connection.".into(),
                );
            }
        }
        let detail = if item.selectable {
            "Assignment permits requests on future turns. Provider policy and tool approvals still apply."
        } else if item.excludable {
            "Provider-managed integration. Disable to exclude it from future turns. Remove to restore provider defaults."
        } else {
            "The provider controls access. Assignment recommends this item on future turns. Removal leaves provider access unchanged."
        };
        LibraryItem {
            id: self.id.into(),
            revision: self.revision(project),
            name: item.name.clone(),
            source: self.provider.into(),
            kind: item.kind.clone(),
            summary: item.description.clone(),
            detail: detail.into(),
            native: Some(NativeItem {
                provider: self.provider.into(),
                exclusions: self.exclusions.clone(),
                installed: item.installed,
                enabled: item.enabled,
                authenticated: item.authenticated,
                accessible: if self.missing { None } else { item.accessible },
                restricted: item.restricted,
                selectable: item.selectable,
                excludable: item.excludable,
                invocation: item.invocation.clone(),
                partial: self.missing || item.partial,
            }),
            source_path: None,
            plugin: None,
            skill_executable_indices: None,
            project_id: saved.and_then(|s| s.project_id.clone()),
            conversation_id: saved.and_then(|s| s.conversation_id.clone()),
            warnings,
            blocked: self.blocked().map(str::to_owned),
            conflicts: vec![],
            incompatible,
            disabled: item.enabled == Some(false),
            manual: false,
            environment: vec![],
            authentication: (item.authenticated == Some(false))
                .then(|| "Sign in with the original provider, then refresh.".into()),
            service_auth: None,
            env_file: None,
            env_file_external: None,
            source_values: false,
            autostart: false,
            local_stdio: false,
            startup_status: None,
            saved_enabled: saved.is_some_and(|s| s.enabled),
            imported,
            changed: saved.is_some_and(|s| s.suspended),
            providers: vec![self.provider.into()],
            roles: saved.map(|s| s.roles.clone()).unwrap_or_default(),
            enabled: saved.is_some_and(|s| s.enabled && !s.suspended) && self.blocked().is_none(),
        }
    }
}

impl Inventory {
    pub(super) fn rows(&self, project: Option<&str>) -> BTreeMap<&str, Row<'_>> {
        let mut rows = BTreeMap::new();
        for (provider, scan) in &self.scans {
            for (id, item) in &scan.items {
                rows.insert(
                    id.as_str(),
                    Row {
                        id,
                        provider,
                        owner: &scan.owner,
                        binding: &scan.binding,
                        item,
                        saved: None,
                        exclusions: vec![],
                        missing: false,
                    },
                );
            }
        }
        for saved in self.assignments.values() {
            if saved.project_id.is_some() && saved.project_id.as_deref() != project {
                continue;
            }
            let row = rows.entry(saved.id.as_str()).or_insert_with(|| Row {
                id: &saved.id,
                provider: &saved.provider,
                owner: &saved.owner,
                binding: &saved.binding,
                item: &saved.item,
                saved: None,
                exclusions: vec![],
                missing: saved.suspended || self.scans.contains_key(&saved.provider),
            });
            if saved.project_id.is_some() || row.saved.is_none() {
                row.saved = Some(saved);
            }
        }
        if !self.assignments.is_empty() {
            for row in rows.values_mut() {
                for id in std::iter::once(row.id).chain(row.item.parents.iter().map(String::as_str))
                {
                    row.exclusions
                        .extend(self.exclusions(id, project, row.binding));
                }
            }
        }
        rows
    }

    /// Render precisely the reviewed items for an application permission
    /// request, independent of the desktop's current page or file scan.
    pub(in crate::host) fn review(
        &self,
        project: Option<&str>,
        choices: &[NativeChoice],
    ) -> Result<Vec<Value>, String> {
        NativeChoice::validate(choices)?;
        let rows = self.rows(project);
        choices
            .iter()
            .map(|choice| {
                let row = rows.get(choice.id.as_str()).ok_or(STALE)?;
                row.check(project, choice)?;
                Ok(json!(row.render(project)))
            })
            .collect()
    }

    pub(in crate::host) fn has_items(&self) -> bool {
        !self.assignments.is_empty() || self.scans.values().any(|scan| !scan.items.is_empty())
    }

    pub(in crate::host) fn stamp(&self) -> String {
        let scans: Vec<_> = self
            .scans
            .values()
            .map(|s| (&s.owner, s.observed))
            .collect();
        let assignments: Vec<_> = self
            .assignments
            .values()
            .map(|s| (&s.revision, s.suspended))
            .collect();
        digest(&(self.generation, scans, assignments))
    }

    pub(in crate::host) fn append(
        &self,
        mut view: Value,
        project: Option<&str>,
        cursor: Option<&str>,
    ) -> Result<Value, String> {
        let stamp = self.stamp();
        let page = digest(&(&stamp, project));
        let offset = if let Some(cursor) = cursor {
            let (token, start) = cursor.split_once('.').ok_or(STALE)?;
            if token != page {
                return Err(STALE.into());
            }
            start.parse::<usize>().map_err(|_| STALE)?
        } else {
            0
        };
        let rows = self.rows(project);
        if cursor.is_some() && offset >= rows.len() {
            return Err(STALE.into());
        }
        view["native_stamp"] = json!(stamp);
        view["native_observed_at"] = json!(
            self.scans
                .iter()
                .map(|(p, s)| (p, s.observed))
                .collect::<BTreeMap<_, _>>()
        );
        if cursor.is_none() {
            for (provider, scan) in &self.scans {
                if scan.partial {
                    view["warnings"].as_array_mut().ok_or(STALE)?.push(json!(format!(
                        "{provider} returned a partial inventory. Refresh to retry unavailable sources."
                    )));
                }
            }
        }
        let mut bytes = serde_json::to_vec(&view).map_err(|_| STALE)?.len();
        // A file copy can be useful for another provider. A matching label
        // alone cannot establish that both entries have the same origin.
        let native_names = rows
            .values()
            .filter(|row| {
                matches!(row.item.kind.as_str(), "mcp" | "skill") && row.blocked().is_none()
            })
            .map(|row| {
                (
                    row.provider,
                    row.item.kind.as_str(),
                    row.item.name.to_ascii_lowercase(),
                )
            })
            .collect::<BTreeSet<_>>();
        const DUPLICATE: &str = "This provider also lists a native item with the same name. Check the native entry before adding a separate copy.";
        for file in view["items"].as_array_mut().ok_or(STALE)? {
            if bytes + DUPLICATE.len() + 3 > MAX_FRAME_BYTES - 2048 {
                break;
            }
            if let (Some(provider), Some(kind), Some(name)) = (
                file["source"].as_str(),
                file["kind"].as_str(),
                file["name"].as_str(),
            ) && native_names.contains(&(provider, kind, name.to_ascii_lowercase()))
            {
                file["warnings"]
                    .as_array_mut()
                    .ok_or(STALE)?
                    .push(json!(DUPLICATE));
                bytes += DUPLICATE.len() + 3;
            }
        }
        for (index, row) in rows.values().enumerate().skip(offset) {
            let item = row.render(project);
            bytes += serde_json::to_vec(&item).map_err(|_| STALE)?.len() + 1;
            if bytes > MAX_FRAME_BYTES - 2048 {
                view["native_cursor"] = json!(format!("{page}.{index}"));
                break;
            }
            view["items"].as_array_mut().ok_or(STALE)?.push(json!(item));
        }
        Ok(view)
    }
}
