//! The native vault grants one read. The registry confirms the exact active
//! code and projection at dispatch and again before releasing its result.
use super::{DENIED, Result, WidgetStore, code, lookup};

impl WidgetStore {
    pub(crate) fn authorize_private(
        &mut self,
        id: &str,
        version: u64,
        generation: u64,
        release_digest: &str,
        name: &str,
        fields: &[String],
    ) -> Result<()> {
        self.transaction(false, |db| {
            let entry = lookup(db, id)?.ok_or(DENIED)?;
            let item = &entry.item;
            let active = item.active.as_ref().ok_or(DENIED)?;
            if !item.enabled
                || entry.starting()
                || item.id != id
                || item.generation != generation
                || active.version != version
                || active.release_digest.as_deref() != Some(release_digest)
                || active.manifest.id != id
                || !active.manifest.declares_private(name, fields)
                || code(db, id, version)?.release != *active
            {
                return Err(DENIED.into());
            }
            Ok(())
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::widgets::store::{Code, pack};
    use serde_json::{Value, json};
    use std::os::unix::fs::PermissionsExt;

    const NAME: &str = "private.stats";

    fn store() -> (tempfile::TempDir, WidgetStore) {
        let home = tempfile::tempdir().unwrap();
        std::fs::set_permissions(home.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let store = WidgetStore::open(home.path()).unwrap();
        (home, store)
    }

    fn proposal() -> Value {
        json!({"request_id":"one","expected_revision":0,
            "manifest":{"id":"sample","name":"Sample","sdkVersion":1,
                "surfaces":["widget"],"permissions":[NAME],
                "privateSources":[{"name":NAME,"fields":["count"]}]},
            "html":"<p>Example</p>"})
    }

    #[test]
    fn only_closed_named_declarations_can_be_staged() {
        let (_dir, mut store) = store();
        for (key, value) in [
            ("privateSources", json!([])),
            (
                "privateSources",
                json!([{"name":NAME,"url":"https://example.org/","fields":["count"]}]),
            ),
            (
                "privateSources",
                json!([{"name":NAME,"credential":"alias","fields":["count"]}]),
            ),
            (
                "privateSources",
                json!([{"name":NAME,"fields":["count"],"method":"GET"}]),
            ),
            (
                "privateSources",
                json!([{"name":NAME,"fields":["count"]},{"name":NAME,"fields":["open"]}]),
            ),
            ("privateSources", json!([{"name":NAME,"fields":[]} ])),
            ("privateSources", json!([{"name":NAME,"fields":["a.b"]}])),
            ("privateSources", json!([{"name":NAME,"fields":["a","a"]}])),
            (
                "privateSources",
                json!([{"name":"public.stats","fields":["count"]}]),
            ),
            (
                "sources",
                json!([{"name":NAME,"url":"https://example.org/"}]),
            ),
            ("permissions", json!([])),
            ("permissions", json!([NAME, NAME])),
            ("permissions", json!([NAME, "private.other"])),
            ("release_digest", json!("a".repeat(64))),
        ] {
            let mut args = proposal();
            args["manifest"][key] = value;
            assert!(store.stage("owner", args).is_err());
        }
        for name in [
            "private.",
            "private.2",
            "private.mixedCase",
            "private.b/c",
            "private.a_b",
            "public.feed",
        ] {
            let mut args = proposal();
            args["manifest"]["permissions"] = json!([name]);
            args["manifest"]["privateSources"][0]["name"] = name.into();
            assert!(store.stage("owner", args).is_err());
        }
        let mut many = proposal();
        let names = ["private.a", "private.b", "private.c", "private.d"];
        many["manifest"]["permissions"] = json!(names);
        many["manifest"]["privateSources"] = Value::Array(
            names
                .iter()
                .map(|name| json!({"name":name,"fields":["count"]}))
                .collect(),
        );
        assert!(store.stage("owner", many.clone()).is_err());
        assert_eq!(store.revision().unwrap(), 0);
        many["manifest"]["permissions"]
            .as_array_mut()
            .unwrap()
            .pop();
        many["manifest"]["privateSources"]
            .as_array_mut()
            .unwrap()
            .pop();
        assert!(store.stage("owner", many).is_ok());
    }

    #[test]
    fn a_private_read_rechecks_the_exact_immutable_release_even_after_restart() {
        let (home, mut store) = store();
        let staged = store.stage("owner", proposal()).unwrap();
        assert_eq!(staged["state"], "staging");
        let active = store
            .manage(json!({"op":"activate","id":"sample","version":1,
            "expected_revision":staged["revision"]}))
            .unwrap();
        let digest = active["active"]["release_digest"].as_str().unwrap();
        let check = |store: &mut WidgetStore| {
            store.authorize_private("sample", 1, 1, digest, NAME, &["count".into()])
        };
        assert!(check(&mut store).is_err());
        store
            .manage(json!({"op":"live_ready","id":"sample","version":1,"expected_generation":1}))
            .unwrap();
        assert!(check(&mut store).is_ok());
        assert!(
            store.status_for("sample", "owner").unwrap()["active"]
                .get("release_digest")
                .is_none()
        );
        drop(store);
        let mut store = WidgetStore::open_existing(home.path()).unwrap().unwrap();
        assert!(check(&mut store).is_ok());
        let mut replaced: Code = code(&store.db, "sample", 1).unwrap();
        replaced.release.release_digest = None;
        replaced.html = "<p>Replaced</p>".into();
        let (payload, checksum) = pack("sample/1", &replaced).unwrap();
        store
            .db
            .execute(
                "UPDATE releases SET payload=?1,checksum=?2 WHERE id='sample' AND version=1",
                [payload, checksum],
            )
            .unwrap();
        assert!(check(&mut store).is_err());
    }

    #[test]
    fn v1_migration_never_promotes_an_unknown_private_name_to_a_declaration() {
        let (home, mut store) = store();
        let mut old = proposal();
        old["manifest"]
            .as_object_mut()
            .unwrap()
            .remove("privateSources");
        old["manifest"]["permissions"] = json!(["workspace.summary"]);
        store.stage("owner", old).unwrap();
        store
            .manage(json!({"op":"activate","id":"sample","version":1,"expected_revision":1}))
            .unwrap();
        store
            .manage(json!({"op":"live_ready","id":"sample","version":1,"expected_generation":1}))
            .unwrap();
        store.retire_source_fixture("sample", NAME);
        store.db.pragma_update(None, "user_version", 1).unwrap();
        drop(store);
        let mut store = WidgetStore::open_existing(home.path()).unwrap().unwrap();
        let item = store.status("sample").unwrap();
        assert_eq!(item["grants"], json!(["storage"]));
        assert!(item["active"].get("release_digest").is_none());
        let generation = item["generation"].as_u64().unwrap();
        assert!(store.authorize("sample", 1, generation, NAME).is_err());
        assert!(
            store
                .authorize_private(
                    "sample",
                    1,
                    generation,
                    &"a".repeat(64),
                    NAME,
                    &["count".into()]
                )
                .is_err()
        );
        let release = store.read_for("sample", 1, "editor").unwrap();
        assert_eq!(release["manifest"]["permissions"], json!([NAME, "storage"]));
        assert!(release["manifest"].get("privateSources").is_none());
    }
}
