use super::*;
use crate::projects::changes::Comparison;

fn inspect(host: &mut Host, id: &str, target: &Target, project: &str) {
    let req = request(
        id,
        Command::ReadChanges {
            target: target.clone(),
            project_id: project.into(),
            comparison: Comparison::Working,
            file: None,
        },
    );
    let cursor = host.store.cursor();
    assert!(matches!(host.handle(&req),
        Ok(Reply::Receipt { id: read, status, .. }) if read == id && status == "pending"));
    assert!(matches!(host.handle(&req), Err(Fault("busy", _))));
    assert_eq!(host.store.cursor(), cursor);
    assert_eq!(host.readers.get(id), Some(target));
    assert!(host.change_deadlines[id].is_some());
    assert!(host.results.is_empty());
}

fn receive(host: &mut Host, id: &str, project: &str) -> Reply {
    // Wait for a genuine successful read, then put that same update back for
    // the owner. This avoids sleeps and distinguishes a stale reply from a
    // Git failure or a read that never started.
    let update = host.inbox.recv_timeout(Duration::from_secs(10)).unwrap();
    assert!(matches!(&update,
        Update::Inspection(reader, false, Ok(Reply::Changes { id: read, changes }))
        if reader == id && read == id && changes.project_id == project));
    assert!(host.updates.try_send(update).is_ok());
    host.pump().unwrap_or_else(|e| panic!("{}", e.1));
    assert!(host.readers.is_empty() && host.change_deadlines.is_empty());
    assert_eq!(host.results.len(), 1);
    host.results.pop().unwrap()
}

#[test]
fn widget_changes_dispatches_one_result_for_the_managed_checkout() {
    let (_tmp, mut host, target, source) = managed();
    let checkout = prepared(&mut host, &target);
    git(&checkout.path, &["mv", "tracked", "staged name"]);
    let before = host.store.cursor();
    inspect(&mut host, "read", &target, &checkout.project_id);
    let Reply::Changes { id, changes } = receive(&mut host, "read", &checkout.project_id) else {
        panic!("expected the managed checkout changes")
    };
    assert_eq!(id, "read");
    assert_eq!(changes.project_id, checkout.project_id);
    assert_eq!(changes.head, checkout.head);
    assert_eq!(changes.comparison, Comparison::Working);
    assert_eq!((changes.staged, changes.unstaged), (1, 0));
    assert_eq!(changes.files.len(), 1);
    assert_eq!(changes.files[0].previous.as_deref(), Some("tracked"));
    assert_eq!(changes.files[0].path, "staged name");
    assert_eq!(host.store.cursor(), before);
    assert_eq!(
        fs::read(source.join("tracked")).unwrap(),
        b"borrowed changes"
    );
}

#[test]
fn widget_changes_rechecks_selected_project_before_returning_a_completed_read() {
    let temp = TempDir::new().unwrap();
    let mut host = open(&temp);
    let mut state = host.store.state().clone();
    let main = state.chats[MAIN].agent.target.clone();
    let mut register = |name: &str| {
        let path = temp.path().canonicalize().unwrap().join(name).join("shop");
        fs::create_dir_all(&path).unwrap();
        git(&path, &["init", "-b", "main"]);
        git(
            &path,
            &[
                "-c",
                "user.name=Test",
                "-c",
                "user.email=test@example.invalid",
                "commit",
                "--allow-empty",
                "-m",
                "base",
            ],
        );
        fs::write(path.join(name), name).unwrap();
        state.projects.add(&host.home, &path).unwrap()
    };
    let first = register("first");
    let next = register("next");
    assert_eq!(first.name, next.name);
    assert_ne!(first.id, next.id);
    host.store.commit(state).unwrap();
    let select = |host: &mut Host, project: &str| {
        host.handle(&request(
            &format!("select-{project}"),
            Command::SelectProject {
                target: main.clone(),
                project_id: project.into(),
            },
        ))
        .unwrap_or_else(|e| panic!("{}", e.1));
    };
    select(&mut host, &first.id);
    inspect(&mut host, "old", &main, &first.id);
    // Owner cannot deliver an inspection until pump runs. Switch first,
    // regardless of whether the Git reader has already finished.
    select(&mut host, &next.id);
    assert_eq!(host.store.state().chats[MAIN].agent.target, main);
    assert!(matches!(receive(&mut host, "old", &first.id),
        Reply::Error { id, code, retryable: true, .. }
        if id == "old" && code == "stale_target"));
    inspect(&mut host, "current", &main, &next.id);
    assert!(matches!(receive(&mut host, "current", &next.id),
        Reply::Changes { id, changes }
        if id == "current" && changes.project_id == next.id && changes.names == ["next"]));
}
