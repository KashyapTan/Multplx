//! No ambient environment fallback. Only an explicit main-window request can
//! supply all references for one saved approval in this host process.
use super::{Server, auth_target, mcp};
use crate::protocol::SessionCredentials;
use std::{
    collections::{BTreeMap, BTreeSet},
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard, Weak},
};

type Values = BTreeMap<String, String>;
type Binding = (PathBuf, String, String);
enum Slot {
    Checking(Weak<()>),
    Ready(u64, Arc<SessionCredentials>),
}
type Sessions = BTreeMap<Binding, Slot>;
static SESSIONS: Mutex<Sessions> = Mutex::new(BTreeMap::new());

impl Slot {
    fn ready(values: SessionCredentials) -> Self {
        use std::sync::atomic::{AtomicU64, Ordering};
        static NEXT: AtomicU64 = AtomicU64::new(1);
        Self::Ready(NEXT.fetch_add(1, Ordering::Relaxed), Arc::new(values))
    }
}

/// Pending tool approvals must not survive a credential change. This identifier
/// is local to this process and independent of the value, even on re-entry.
pub(crate) fn generation(home: &Path, id: &str, revision: &str) -> u64 {
    match sessions().get(&(home.into(), id.into(), revision.into())) {
        Some(Slot::Ready(generation, _)) => *generation,
        _ => 0,
    }
}

fn sessions() -> MutexGuard<'static, Sessions> {
    SESSIONS.lock().unwrap_or_else(|e| e.into_inner())
}

impl SessionCredentials {
    pub(crate) fn get(&self, name: &str) -> Option<&String> {
        self.0.get(name)
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.0.is_empty()
    }
}

fn names(server: &Server) -> BTreeSet<&String> {
    match server {
        Server::Stdio { env, .. } => env.values().collect(),
        Server::Http { bearer_env, .. } => bearer_env.iter().collect(),
    }
}

fn validate(server: &Server, values: &Values) -> Result<(), String> {
    mcp::validate(server)?;
    if values.is_empty() || !values.keys().eq(names(server)) {
        return Err("Supply only the requested credentials for this service.".into());
    }
    for value in values.values() {
        if value.len() > 8192
            || value.trim().is_empty()
            || value.chars().any(char::is_control)
            || (matches!(server, Server::Http { .. })
                && !value.bytes().all(|b| b.is_ascii_graphic()))
        {
            return Err("Check each credential and enter it again.".into());
        }
    }
    Ok(())
}

/// Reserve on the host thread, revalidate the source off-thread. A later
/// Forget or catalog edit invalidates the reservation even if a read stalls.
pub(crate) fn prepare(
    home: &Path,
    id: String,
    revision: String,
    values: SessionCredentials,
    projects: Vec<multplx_domain::project_registry::ProjectBinding>,
) -> Result<impl FnOnce() -> Result<(), String> + Send + 'static, String> {
    let key: Binding = (home.into(), id, revision);
    let ticket = Arc::new(());
    {
        let mut entries = sessions();
        entries.retain(|_, entry| !matches!(entry, Slot::Checking(p) if p.strong_count() == 0));
        if entries.contains_key(&key) {
            return Err(
                "Credentials already supplied or pending. Forget them before replacing them."
                    .into(),
            );
        }
        entries.insert(key.clone(), Slot::Checking(Arc::downgrade(&ticket)));
    }
    Ok(move || {
        let (root, id, revision) = &key;
        super::auth_scope(root, id, &projects)?;
        let server = auth_target(root, id, revision)?;
        validate(&server, &values.0)?;
        let mut entries = sessions();
        if !matches!(entries.get(&key), Some(Slot::Checking(p)) if p.ptr_eq(&Arc::downgrade(&ticket)))
        {
            return Err("Credential entry cancelled. Review this service again.".into());
        }
        entries.insert(key, Slot::ready(values));
        Ok(())
    })
}

/// The caller has already rechecked the approved definition, role and scope.
/// Fetch all values under one lock so one launch cannot mix two submissions.
pub(crate) fn credentials(
    home: &Path,
    id: &str,
    revision: &str,
    server: &Server,
) -> Result<Arc<SessionCredentials>, String> {
    let required = names(server);
    let Some(first) = required.first() else {
        return Ok(Arc::new(SessionCredentials(Values::new())));
    };
    let entries = sessions();
    if let Some(Slot::Ready(_, values)) = entries.get(&(home.into(), id.into(), revision.into()))
        && values.0.keys().eq(required.iter().copied())
    {
        return Ok(Arc::clone(values));
    }
    Err(format!(
        "Enter {first} in the tools library for this session."
    ))
}

pub(crate) fn revoke(home: &Path, id: &str, revision: &str) {
    sessions().remove(&(home.into(), id.into(), revision.into()));
}

pub(crate) fn forget(home: &Path, id: &str) {
    sessions().retain(|(h, i, _), _| h != home || i != id);
}

#[cfg(test)]
pub(crate) fn fixture(home: &Path, id: &str, revision: &str, server: &Server, values: Values) {
    validate(server, &values).unwrap();
    sessions().insert(
        (home.into(), id.into(), revision.into()),
        Slot::ready(SessionCredentials(values)),
    );
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::library::execute;
    use serde_json::{Value, json};
    use std::fs;

    const TOKEN: &str = "synthetic-session-only-fixture";

    #[test]
    fn checks_exact_names_and_safe_values_before_use() {
        let server = Server::Stdio {
            command: "/test/mcp".into(),
            args: vec![],
            sha256: "0".repeat(64),
            env: BTreeMap::from([
                ("LOCAL_KEY".into(), "SOURCE_KEY".into()),
                ("ALT_KEY".into(), "SOURCE_KEY".into()),
            ]),
            allow: None,
            deny: vec![],
        };
        let valid = BTreeMap::from([("SOURCE_KEY".into(), TOKEN.into())]);
        validate(&server, &valid).unwrap();
        for bad in [
            json!({}),
            json!({"LOCAL_KEY":TOKEN}),
            json!({"SOURCE_KEY":TOKEN, "OTHER_KEY":TOKEN}),
            json!({"SOURCE_KEY":""}),
            json!({"SOURCE_KEY":" "}),
            json!({"SOURCE_KEY":"a\nb"}),
            json!({"SOURCE_KEY":"a\0b"}),
            json!({"SOURCE_KEY":"x".repeat(8193)}),
        ] {
            let error = validate(&server, &serde_json::from_value(bad).unwrap()).unwrap_err();
            assert!(!error.contains(TOKEN));
        }
        let mut rejected = server;
        if let Server::Stdio { env, .. } = &mut rejected {
            env.insert("PATH".into(), "SOURCE_KEY".into());
        }
        assert!(validate(&rejected, &valid).is_err());
    }

    #[test]
    fn approval_lifetime_and_revocation_are_per_definition() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap().join("workspace");
        crate::store::private_directory(&root).unwrap();
        let user = root.join("test-user/.codex");
        fs::create_dir_all(&user).unwrap();
        let source = "[mcp_servers.docs]\nurl='https://example.org/mcp'\nbearer_token_env_var='SERVICE_TOKEN'\n";
        let file = user.join("config.toml");
        fs::write(&file, source).unwrap();
        let run = |v: Value| execute(&root, None, &serde_json::from_value(v).unwrap()).unwrap();
        let scan = || run(json!({"kind":"library_scan"}))["items"][0].clone();
        let row = scan();
        let id = row["id"].as_str().unwrap();
        let input = || SessionCredentials(BTreeMap::from([("SERVICE_TOKEN".into(), TOKEN.into())]));
        let bind = |rev: &str| prepare(&root, id.into(), rev.into(), input(), vec![]).unwrap();
        assert!(bind(row["revision"].as_str().unwrap())().is_err());
        run(
            json!({"kind":"library_apply","choices":[{"id":id,"revision":row["revision"],
            "providers":["claude"],"roles":["researcher"],"enabled":true,"approve_environment":true}]}),
        );
        let saved = scan();
        let rev = saved["revision"].as_str().unwrap();
        let server = auth_target(&root, id, rev).unwrap();
        let read = || credentials(&root, id, rev, &server);
        assert!(read().is_err());
        assert!(saved["authentication"].is_string());

        let delayed = bind(rev);
        revoke(&root, id, rev);
        let next = bind(rev);
        assert!(delayed().is_err());
        assert!(read().is_err());
        next().unwrap();
        let first = generation(&root, id, rev);
        assert_ne!(first, 0);
        assert!(
            read()
                .unwrap()
                .get("SERVICE_TOKEN")
                .is_some_and(|v| v == TOKEN)
        );
        assert!(prepare(&root, id.into(), rev.into(), input(), vec![]).is_err());
        assert!(credentials(&root, id, "different", &server).is_err());
        assert!(credentials(&root, "other", rev, &server).is_err());
        assert!(credentials(&user, id, rev, &server).is_err());
        let view = scan();
        assert!(view["authentication"].is_null());
        assert!(!view.to_string().contains(TOKEN));
        let catalog = root.join("artifacts/settings/tools-v1.json");
        assert!(!fs::read_to_string(catalog).unwrap().contains(TOKEN));
        revoke(&root, id, rev);
        assert_eq!(generation(&root, id, rev), 0);
        assert!(read().is_err());
        fs::write(&file, source.replace("example.org", "example.net")).unwrap();
        assert!(bind(rev)().is_err());
        fs::write(&file, source).unwrap();
        bind(rev)().unwrap();
        assert_ne!(generation(&root, id, rev), first);
        run(
            json!({"kind":"library_apply","choices":[{"id":id,"revision":rev,
            "providers":[],"roles":[],"enabled":false}]}),
        );
        assert!(read().is_err());
        assert!(bind(rev)().is_err());
        forget(&root, id);
    }
}
