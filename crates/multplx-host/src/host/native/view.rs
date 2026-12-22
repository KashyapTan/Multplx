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
    // A saved preference survives restart. Provider state does not.
    saved_only: bool,
    historical: bool,
    preview: bool,
}

impl Row<'_> {
    pub(super) fn revision(&self, project: Option<&str>) -> String {
        if self.preview {
            return digest(&("preview", self.id, self.binding, project));
        }
        digest(&(
            self.id,
            self.binding,
            self.item,
            project,
            self.missing,
            self.historical,
            &self.exclusions,
            self.saved.map(|s| &s.revision),
        ))
    }

    pub(super) fn blocked(&self) -> Option<&'static str> {
        if self.preview && self.missing {
            return Some(
                "The provider did not finish checking this item. Retry verification before assigning it.",
            );
        }
        if self.preview {
            return Some(
                "Discovery in progress. Wait for verification before assigning this item.",
            );
        }
        self.historical
            .then_some(
                "From a previous full refresh. Refresh the full directory to check current access.",
            )
            .or(self.missing.then_some(MISSING))
            .or_else(|| self.item.blocked())
    }

    pub(super) fn check(&self, project: Option<&str>, choice: &NativeChoice) -> Result<(), String> {
        if self.preview
            || choice.providers.first().map(String::as_str) != Some(self.provider)
            || self.revision(project) != choice.revision
            || self.historical && !choice.remove
            || choice.enabled && self.blocked().is_some()
            || choice.remove
                && !self.saved.is_some_and(|s| {
                    s.project_id.as_deref() == project
                        && s.conversation_id == choice.conversation_id
                        && s.roles.len() == choice.roles.len()
                        && s.roles.iter().all(|role| choice.roles.contains(role))
                })
        {
            return Err(STALE.into());
        }
        Ok(())
    }

    fn render(&self, project: Option<&str>) -> LibraryItem {
        let item = self.item;
        let saved = self.saved;
        // Suppress stale presentation metadata without modifying the
        // saved rule, its revision or the launch-time permission check.
        let unverified = self.saved_only || self.missing;
        let blocked = if self.saved_only && !self.missing {
            Some("Access rules are saved. Refresh discovery to verify current provider access.")
        } else {
            self.blocked()
        };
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
        if self.missing && saved.is_some()
            || saved.is_some_and(|s| s.suspended) && self.blocked().is_none()
        {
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
        let detail = if self.saved_only {
            "Saved access rules do not confirm a current provider connection."
        } else if self.preview && self.missing {
            "Unconfirmed listing from a previous discovery."
        } else if self.preview {
            "Checking availability with the provider."
        } else if self.historical {
            "This directory listing is for reference only."
        } else if item.selectable {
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
                preview: self.preview && !unverified,
                provider: self.provider.into(),
                exclusions: self.exclusions.clone(),
                installed: if unverified { None } else { item.installed },
                requires_installation: if unverified {
                    None
                } else {
                    item.requires_installation()
                },
                enabled: if unverified { None } else { item.enabled },
                authenticated: if unverified { None } else { item.authenticated },
                accessible: if unverified { None } else { item.accessible },
                restricted: item.restricted,
                selectable: item.selectable,
                excludable: item.excludable,
                invocation: if unverified {
                    None
                } else {
                    item.invocation.clone()
                },
                partial: unverified || item.partial,
            }),
            source_path: None,
            plugin: None,
            alternate_sources: vec![],
            alternate_plugins: vec![],
            skill_executable_indices: None,
            project_id: saved.and_then(|s| s.project_id.clone()),
            conversation_id: saved.and_then(|s| s.conversation_id.clone()),
            warnings,
            blocked: blocked.map(str::to_owned),
            conflicts: vec![],
            incompatible,
            disabled: !unverified && item.enabled == Some(false),
            manual: false,
            environment: vec![],
            authentication: (!unverified && item.authenticated == Some(false))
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
            enabled: saved.is_some_and(|s| s.enabled && !s.suspended) && blocked.is_none(),
        }
    }
}

impl Inventory {
    // Page only lightweight ID references. Materialize scope rules and
    // desktop metadata for the requested page or exact review IDs.
    pub(super) fn ordered(&self, project: Option<&str>) -> Vec<&str> {
        let assigned = self
            .assignments
            .values()
            .filter(|s| s.project_id.is_none() || s.project_id.as_deref() == project)
            .map(|s| s.id.as_str())
            .collect::<BTreeSet<_>>();
        let mut ids: Vec<_> = assigned.iter().copied().collect();
        let mut tiers = [vec![], vec![], vec![]];
        for scan in self.scans.values() {
            for (id, item) in scan.items.iter().chain(&scan.offers) {
                if !assigned.contains(id.as_str()) {
                    tiers[item.priority()].push(id.as_str());
                }
            }
        }
        if !self.previews.is_empty() {
            let mut seen = assigned;
            for scan in self.scans.values() {
                seen.extend(
                    scan.items
                        .keys()
                        .chain(scan.offers.keys())
                        .map(String::as_str),
                );
            }
            for page in self.previews.values().flatten() {
                for id in page.items.keys() {
                    if seen.insert(id) {
                        tiers[1].push(id);
                    }
                }
            }
        }
        ids.extend(tiers.into_iter().flatten());
        ids
    }

    pub(super) fn saved_rule(&self, project: Option<&str>, id: &str) -> Option<&Assignment> {
        if self.assignments.is_empty() {
            return None;
        }
        project
            .and_then(|_| self.assignments.get(&key(id, project)))
            .or_else(|| self.assignments.get(&key(id, None)))
    }

    pub(super) fn row(&self, project: Option<&str>, id: &str) -> Option<Row<'_>> {
        let saved = self.saved_rule(project, id);
        let mut row = if let Some((provider, scan, key, item, historical)) =
            self.scans.iter().find_map(|(provider, scan)| {
                scan.items
                    .get_key_value(id)
                    .map(|(key, item)| (provider, scan, key, item, false))
                    .or_else(|| {
                        scan.offers
                            .get_key_value(id)
                            .map(|(key, item)| (provider, scan, key, item, true))
                    })
            }) {
            Row {
                id: key,
                provider,
                owner: &scan.owner,
                binding: &scan.binding,
                item,
                saved,
                exclusions: vec![],
                saved_only: false,
                missing: self.failures.contains_key(provider),
                historical,
                preview: false,
            }
        } else if let Some(saved) = saved {
            Row {
                id: &saved.id,
                provider: &saved.provider,
                owner: &saved.owner,
                binding: &saved.binding,
                item: &saved.item,
                saved: Some(saved),
                exclusions: vec![],
                historical: false,
                preview: false,
                saved_only: true,
                missing: saved.suspended
                    || self.scans.contains_key(&saved.provider)
                    || self.failures.contains_key(&saved.provider),
            }
        } else {
            let (provider, page, key, item) =
                self.previews.iter().find_map(|(provider, pages)| {
                    pages.iter().find_map(|page| {
                        page.items
                            .get_key_value(id)
                            .map(|(key, item)| (provider, page, key, item))
                    })
                })?;
            return Some(Row {
                id: key,
                provider,
                owner: &page.owner,
                binding: &page.binding,
                item,
                saved: None,
                exclusions: vec![],
                historical: false,
                preview: true,
                saved_only: false,
                missing: page.unconfirmed || self.failures.contains_key(provider),
            });
        };
        if !self.assignments.is_empty() {
            for id in std::iter::once(row.id).chain(row.item.parents.iter().map(String::as_str)) {
                row.exclusions
                    .extend(self.exclusions(id, project, row.binding));
            }
        }
        Some(row)
    }

    /// Render precisely the reviewed items for an application permission
    /// request, independent of the desktop's current page or file scan.
    pub(in crate::host) fn review(
        &self,
        project: Option<&str>,
        choices: &[NativeChoice],
    ) -> Result<Vec<Value>, String> {
        NativeChoice::validate(choices)?;
        choices
            .iter()
            .map(|choice| {
                let row = self.row(project, &choice.id).ok_or(STALE)?;
                row.check(project, choice)?;
                Ok(json!(row.render(project)))
            })
            .collect()
    }

    pub(in crate::host) fn has_items(&self) -> bool {
        !self.assignments.is_empty()
            || !self.previews.is_empty()
            || self
                .scans
                .values()
                .any(|scan| !scan.items.is_empty() || !scan.offers.is_empty())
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
        digest(&(self.generation, &self.connections, scans, assignments))
    }

    // Preview pages are append-only during a probe. Pin the prefix that
    // was visible on page one so an arriving batch cannot starve paging.
    // A changed account, assignment or terminal scan still fences the read.
    pub(super) fn preview_prefix(&self) -> String {
        self.connections
            .keys()
            .map(|provider| self.previews.get(provider).map_or(0, Vec::len).to_string())
            .collect::<Vec<_>>()
            .join(",")
    }

    pub(in crate::host) fn append(
        &self,
        view: Value,
        project: Option<&str>,
        cursor: Option<&str>,
    ) -> Result<Value, String> {
        let Some(cursor) = cursor else {
            return self.append_page(view, project, None);
        };
        let (cursor, prefix) = cursor.rsplit_once('.').ok_or(STALE)?;
        if prefix == self.preview_prefix() {
            return self.append_page(view, project, Some(cursor));
        }
        self.pin_previews(prefix)?
            .append_page(view, project, Some(cursor))
    }

    pub(super) fn pin_previews(&self, prefix: &str) -> Result<Self, String> {
        let mut snapshot = self.clone();
        let mut counts = prefix.split(',');
        for provider in self.connections.keys() {
            let count = counts
                .next()
                .ok_or(STALE)?
                .parse::<usize>()
                .map_err(|_| STALE)?;
            if count == 0 {
                snapshot.previews.remove(provider);
            } else {
                let pages = snapshot.previews.get_mut(provider).ok_or(STALE)?;
                if count > pages.len() {
                    return Err(STALE.into());
                }
                pages.truncate(count);
            }
        }
        if counts.next().is_some() {
            return Err(STALE.into());
        }
        Ok(snapshot)
    }

    fn append_page(
        &self,
        mut view: Value,
        project: Option<&str>,
        cursor: Option<&str>,
    ) -> Result<Value, String> {
        let stamp = self.stamp();
        let revision = self.display_revision(&stamp);
        let page = digest(&(&revision, project));
        let offset = if let Some(cursor) = cursor {
            let (token, start) = cursor.split_once('.').ok_or(STALE)?;
            if token != page {
                return Err(STALE.into());
            }
            start.parse::<usize>().map_err(|_| STALE)?
        } else {
            0
        };
        let ids = self.ordered(project);
        if cursor.is_some() && offset >= ids.len() {
            return Err(STALE.into());
        }
        view["native_stamp"] = json!(stamp);
        view["native_revision"] = json!(revision);
        view["native_discovery"] = json!(self.discovery);
        view["native_observed_at"] = json!(
            self.scans
                .iter()
                .map(|(p, s)| (p, s.observed))
                .collect::<BTreeMap<_, _>>()
        );
        view["native_full_catalog"] = json!(
            self.scans
                .iter()
                .map(|(p, s)| (p, !s.installed_only && !s.incomplete.contains("apps")))
                .collect::<BTreeMap<_, _>>()
        );
        view["native_catalog_observed_at"] = json!(
            self.scans
                .iter()
                .filter_map(|(p, s)| s.catalog_observed.map(|t| (p, t)))
                .collect::<BTreeMap<_, _>>()
        );
        if cursor.is_none() {
            // The UI preserves local scan results across provider-only reads.
            // Count the prefix instead of sending a second copy of the text.
            view["file_warning_count"] = json!(view["warnings"].as_array().ok_or(STALE)?.len());
            for (provider, scan) in &self.scans {
                if scan.omitted != 0 {
                    view["warnings"].as_array_mut().ok_or(STALE)?.push(json!(format!(
                        "{provider} inventory reached the size limit. {} items were omitted. Review the complete list in the original provider.",scan.omitted
                    )));
                }
                if scan.partial {
                    view["warnings"]
                        .as_array_mut()
                        .ok_or(STALE)?
                        .push(json!(scan.partial_warning(provider)));
                }
            }
        }
        // Reserve room for effective agent availability after pagination.
        const BUDGET: usize = MAX_FRAME_BYTES - 105 * 1024;
        let mut bytes = serde_json::to_vec(&view).map_err(|_| STALE)?.len();
        // A file copy can be useful for another provider. A matching label
        // alone cannot establish that both entries have the same origin.
        let mut native_names = BTreeSet::new();
        if cursor.is_none()
            && view["items"]
                .as_array()
                .is_some_and(|items| !items.is_empty())
        {
            for (provider, scan) in &self.scans {
                for item in scan
                    .items
                    .values()
                    .filter(|i| matches!(i.kind.as_str(), "mcp" | "skill") && i.blocked().is_none())
                {
                    native_names.insert((
                        provider.as_str(),
                        item.kind.as_str(),
                        item.name.to_ascii_lowercase(),
                    ));
                }
            }
        }
        const DUPLICATE: &str = "A matching source also lists a native item with the same name. Check the native entry before adding a separate copy.";
        for file in view["items"].as_array_mut().ok_or(STALE)? {
            if bytes + DUPLICATE.len() + 3 > BUDGET {
                break;
            }
            let mut sources = file["source"].as_str().into_iter().chain(
                file["alternate_sources"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(Value::as_str),
            );
            if let (Some(kind), Some(name)) = (file["kind"].as_str(), file["name"].as_str())
                && sources.any(|provider| {
                    native_names.contains(&(provider, kind, name.to_ascii_lowercase()))
                })
            {
                file["warnings"]
                    .as_array_mut()
                    .ok_or(STALE)?
                    .push(json!(DUPLICATE));
                bytes += DUPLICATE.len() + 3;
            }
        }
        for (index, id) in ids.into_iter().enumerate().skip(offset) {
            let row = self.row(project, id).ok_or(STALE)?;
            let mut item = json!(row.render(project));
            // A pending choice needs this marker even when per-agent access
            // details do not fit. Count it before deciding the page boundary.
            if row.saved_only || (row.historical && row.saved.is_some()) {
                item["saved_only"] = json!(true);
            }
            bytes += serde_json::to_vec(&item).map_err(|_| STALE)?.len() + 1;
            if bytes > BUDGET {
                view["native_cursor"] = json!(format!("{page}.{index}.{}", self.preview_prefix()));
                break;
            }
            view["items"].as_array_mut().ok_or(STALE)?.push(item);
        }
        self.enrich(&mut view, project);
        Ok(view)
    }
}
