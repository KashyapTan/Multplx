//! The settings inventory never grants execution. Cache only display metadata
//! for file sources, independently from reviewed grants and session credentials.
use super::*;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

#[derive(Clone, Default)]
pub(crate) struct IntegrationCache(Arc<Mutex<Cache>>);

#[derive(Default)]
struct Cache {
    epoch: u64,
    scope_set: String,
    metadata: BTreeMap<String, Arc<Snapshot>>,
}

#[derive(Clone)]
struct Snapshot {
    checked: Instant,
    inputs: Inputs,
    rows: Vec<Value>,
    partial: bool,
}

type Stamp = Option<(u64, u64, i64, i64, u64)>;

#[derive(Clone, Default)]
pub(super) struct Inputs(BTreeMap<(PathBuf, bool), Stamp>);

impl Inputs {
    fn stamp(path: &Path, dir: bool) -> Stamp {
        let meta = discovery::open(path, dir).ok()?.metadata().ok()?;
        Some((
            meta.dev(),
            meta.ino(),
            meta.ctime(),
            meta.ctime_nsec(),
            meta.size(),
        ))
    }

    pub(super) fn add(&mut self, path: &Path, dir: bool) {
        self.0
            .entry((path.to_owned(), dir))
            .or_insert_with(|| Self::stamp(path, dir));
    }

    // For display invalidation only. Never derive a public revision from
    // file contents or re-open the source for every listed server.
    pub(super) fn revision(&self, path: &Path, origin: &str) -> String {
        let stamp = self.0.get(&(path.to_owned(), false));
        digest(&("mcp-file-v1", origin, stamp)).unwrap_or_default()
    }

    fn unchanged(&self) -> bool {
        self.0
            .iter()
            .all(|((path, dir), stamp)| *stamp == Self::stamp(path, *dir))
    }
}

impl IntegrationCache {
    pub(crate) fn epoch(&self) -> u64 {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).epoch
    }

    pub(crate) fn invalidate(&self) {
        let mut cache = self.0.lock().unwrap_or_else(|e| e.into_inner());
        cache.epoch = cache.epoch.wrapping_add(1);
        cache.metadata.clear();
    }

    fn metadata(
        &self,
        root: &Path,
        scopes: &[Scope],
        catalog: &Catalog,
    ) -> LibraryResult<(Vec<Value>, bool)> {
        let home = user_home(root)?;
        let scope_set = digest(&(&catalog.workspace, &home, scopes))?;
        let (epoch, previous, same_scope) = {
            let cache = self.0.lock().unwrap_or_else(|e| e.into_inner());
            (
                cache.epoch,
                cache.metadata.clone(),
                cache.scope_set == scope_set,
            )
        };
        let mut current = BTreeMap::new();
        let start = Instant::now();
        let mut rows = Vec::new();
        let mut partial = false;
        for scope in std::iter::once(None).chain(scopes.iter().map(Some)) {
            if rows.len() >= 4096 || start.elapsed() >= Duration::from_secs(3) {
                partial = true;
                break;
            }
            if scope.is_some_and(|s| s.identity.is_none()) {
                partial = true;
                continue;
            }
            let key = digest(&(&catalog.workspace, &home, scope))?;
            // Even a recently read profile can change as a project is
            // attached or removed. Recheck file identity on scope changes.
            let snapshot = if let Some(cached) = previous.get(&key)
                && same_scope
                && cached.checked.elapsed() < Duration::from_secs(20)
            {
                Arc::clone(cached)
            } else if let Some(cached) = previous.get(&key)
                && !cached.partial
                && cached.inputs.unchanged()
            {
                // Recheck only the metadata of the files that contributed
                // this scope. A changed project never forces a CLI scan.
                let mut cached = Arc::clone(cached);
                Arc::make_mut(&mut cached).checked = Instant::now();
                cached
            } else {
                let mut inputs = Inputs::default();
                let scan =
                    discovery::mcp_metadata(&home, scope.map(|s| s.path.as_path()), &mut inputs);
                let mut items = Vec::new();
                for item in scan.items {
                    items.push(json!({
                        "id":catalog.id(&item,scope)?, "name":item.name, "revision":item.fingerprint,
                        "kind":"mcp", "source":item.source, "plugin":item.plugin,
                        "configuration":item.configuration,
                        "disabled":item.disabled, "project_id":scope.map(|s| &s.id),
                        "imported":false, "providers":[item.source], "roles":[]
                    }));
                }
                Arc::new(Snapshot {
                    inputs,
                    checked: Instant::now(),
                    rows: items,
                    partial: !scan.warnings.is_empty(),
                })
            };
            partial |= snapshot.partial;
            rows.extend(snapshot.rows.iter().cloned());
            current.insert(key, snapshot);
        }
        let mut cache = self.0.lock().unwrap_or_else(|e| e.into_inner());
        if epoch == cache.epoch {
            cache.metadata = current;
            cache.scope_set = scope_set;
        }
        Ok((rows, partial))
    }

    pub(crate) fn servers(
        &self,
        root: &Path,
        scopes: &[Scope],
    ) -> LibraryResult<(Vec<Value>, bool)> {
        let mut catalog = disk::load(root)?;
        catalog.saved.retain(|_, r| r.copy.kind == "mcp");
        let mut rows = BTreeMap::new();
        let mut partial = false;
        // Group by actual saved scope. Project checks re-open only those
        // registrations, never a path provided by the caller.
        let mut groups = BTreeMap::<Option<String>, Catalog>::new();
        for (id, record) in std::mem::take(&mut catalog.saved) {
            groups
                .entry(record.project.as_ref().map(|s| s.id.clone()))
                .or_insert_with(|| Catalog {
                    workspace: catalog.workspace.clone(),
                    saved: BTreeMap::new(),
                })
                .saved
                .insert(id, record);
        }
        for (project, group) in groups {
            let scope = scopes.iter().find(|s| Some(&s.id) == project.as_ref());
            if project.is_some() && scope.is_none() {
                continue;
            }
            match review::saved_servers(root, &group, scope) {
                Ok(items) => {
                    for item in items {
                        let mut row = json!(item.row);
                        row["configuration"] = json!(item.configuration);
                        rows.insert(item.row.id, row);
                    }
                }
                Err(_) => partial = true,
            }
        }
        match self.metadata(root, scopes, &catalog) {
            Ok((files, incomplete)) => {
                partial |= incomplete;
                for row in files {
                    if let Some(id) = row["id"].as_str() {
                        rows.entry(id.into()).or_insert(row);
                    }
                }
            }
            Err(_) => partial = true,
        }
        Ok((rows.into_values().collect(), partial))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn timed_check_detects_in_place_changes_only_at_the_edited_source() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap().join("workspace");
        crate::store::private_directory(&root).unwrap();
        let home = user_home(&root).unwrap();
        std::fs::create_dir_all(home.join(".cursor")).unwrap();
        let edited = home.join(".claude.json");
        for file in [&edited, &home.join(".cursor/mcp.json")] {
            std::fs::write(file, r#"{"mcpServers":{"Reports":{"command":"old"}}}"#).unwrap();
        }
        let cache = IntegrationCache::default();
        let read = || {
            let (rows, partial) = cache.servers(&root, &[]).unwrap();
            assert!(!partial);
            assert_eq!(rows.len(), 2);
            rows
        };
        let mut before = read();
        std::fs::write(
            &edited,
            r#"{"mcpServers":{"Reports":{"command":"private-replacement"}}}"#,
        )
        .unwrap();
        assert_eq!(read(), before);
        age(&cache);
        let after = read();
        assert!(!json!(after).to_string().contains("private"));
        let i = before.iter().position(|r| r["source"] == "claude").unwrap();
        let revision = after[i]["revision"].as_str().unwrap();
        assert!(revision.len() == 64 && revision.bytes().all(|b| b.is_ascii_hexdigit()));
        assert_ne!(before[i]["revision"], revision);
        before[i]["revision"] = json!(revision);
        assert_eq!(before, after);
        cache.invalidate();
        assert_eq!(read(), after);
    }

    fn age(cache: &IntegrationCache) {
        for cached in cache.0.lock().unwrap().metadata.values_mut() {
            Arc::make_mut(cached).checked = Instant::now() - Duration::from_secs(31);
        }
    }

    #[test]
    fn project_and_profile_origins_are_separate_and_cache_refreshes_explicitly() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let root = base.join("workspace");
        crate::store::private_directory(&root).unwrap();
        let home = user_home(&root).unwrap();
        let project = base.join("checkout");
        let name = "Directory";
        let config = json!({"mcpServers":{name:{"type":"http","url":"https://example.invalid/api?key=private"}}});
        for (folder, file) in [(&home, ".claude.json"), (&project, ".mcp.json")] {
            std::fs::create_dir_all(folder).unwrap();
            std::fs::write(folder.join(file), config.to_string()).unwrap();
        }
        let cache = IntegrationCache::default();
        let (workspace, partial) = cache.servers(&root, &[]).unwrap();
        assert!(!partial);
        assert_eq!(workspace.len(), 1);
        let scopes = [Scope::new("project", &project, true)];
        let (both, partial) = cache.servers(&root, &scopes).unwrap();
        assert!(!partial);
        assert_eq!(both.len(), 2);
        assert_ne!(both[0]["id"], both[1]["id"]);
        assert!(both.iter().any(|v| v["project_id"] == "project"));
        assert!(
            both.iter()
                .all(|row| row["name"] == name && !row.to_string().contains("private"))
        );
        let personal = home.join(".claude.json");
        std::fs::write(
            &personal,
            r#"{"mcpServers":{"Directory":{"disabled":true}}}"#,
        )
        .unwrap();
        assert_eq!(cache.servers(&root, &scopes).unwrap().0, both);
        cache.invalidate();
        let updated = cache.servers(&root, &scopes).unwrap().0;
        let disabled = updated.iter().find(|v| v["disabled"] == true).unwrap();
        assert_eq!(disabled["id"], workspace[0]["id"]);
        assert_eq!(disabled["project_id"], Value::Null);
        std::fs::remove_file(&personal).unwrap();
        assert!(cache.servers(&root, &[]).unwrap().0.is_empty());

        // Restore the same registration and verify that timed checks also
        // refresh the profile without any project or explicit reload.
        std::fs::write(&personal, config.to_string()).unwrap();
        let (restored, partial) = cache.servers(&root, &scopes).unwrap();
        assert!(!partial);
        let mut expected = both.clone();
        let profile = expected
            .iter_mut()
            .find(|r| r["project_id"].is_null())
            .unwrap();
        let replacement = restored.iter().find(|r| r["project_id"].is_null()).unwrap();
        assert_ne!(profile["revision"], replacement["revision"]);
        profile["revision"] = replacement["revision"].clone();
        assert_eq!(restored, expected);
        std::fs::remove_file(personal).unwrap();
        // Age the clock without a sleep. Ordinary refresh picks up changed
        // external files while unchanged snapshots remain reusable.
        age(&cache);
        let (remaining, partial) = cache.servers(&root, &scopes).unwrap();
        assert!(!partial);
        assert_eq!(remaining.len(), 1);
        assert_eq!(remaining[0]["project_id"], "project");
        assert!(cache.servers(&root, &[]).unwrap().0.is_empty());
    }
}
