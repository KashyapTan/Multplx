use multplx_host::{
    coordinator::{Disposition, Tree},
    protocol::{BatchItem, Evidence, Target},
    queue::{Message, Mode, Outcome, QueueCommand, QueueEffect, QueueState, TurnEvent},
    store::{Domain, Home, Store, StoreError},
};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;

fn root() -> Target {
    Target {
        home_id: "root".into(),
        owner_id: "controller".into(),
        epoch: 1,
        conversation_id: "main".into(),
        task_id: "main".into(),
        attempt_id: "primary".into(),
        generation: 1,
        revision: 1,
        execution_id: "initial".into(),
        session_id: None,
        turn_id: None,
    }
}

fn item(id: &str, role: &str) -> BatchItem {
    BatchItem {
        id: id.into(),
        name: format!("Worker {id}"),
        role: role.into(),
        text: "Summarize with sources".into(),
        provider: "codex".into(),
        model: "test-model".into(),
        project_id: None,
        hold_seconds: 0,
    }
}

fn nested() -> (Tree, Target, Target, Target) {
    let r = root();
    let mut tree = Tree::new(&r, 1, 1);
    let c = tree
        .batch(&r, "one", &[item("coord", "coordinator")], 1)
        .unwrap()
        .remove(0);
    let w = tree
        .batch(&c, "two", &[item("same", "researcher")], 2)
        .unwrap()
        .remove(0);
    let s = tree
        .batch(&r, "two", &[item("same", "reviewer")], 3)
        .unwrap()
        .remove(0);
    (tree, c, w, s)
}

fn artifact(target: &Target, id: &str) -> Evidence {
    Evidence {
        id: id.into(),
        summary: "Verified by fixture".into(),
        target: Some(target.clone()),
        verified: true,
        path: None,
    }
}

fn done(tree: &mut Tree, target: &Target, id: &str) -> Message {
    tree.record(target, artifact(target, id)).unwrap();
    tree.report(target, id, "done", "Finished", Some(id))
        .unwrap()
        .unwrap()
}

fn restored(tree: &Tree) -> Tree {
    serde_json::from_slice(&serde_json::to_vec(tree).unwrap()).unwrap()
}

#[test]
fn validate_every_slot_before_provisioning_and_freeze_original_receipts() {
    let r = root();
    let mut t = Tree::new(&r, 2, 1);
    let mut items: Vec<_> = ["codex", "codex", "codex", "claude", "cursor"]
        .iter()
        .enumerate()
        .map(|(i, provider)| {
            let mut b = item(&format!("slot{i}"), "researcher");
            b.provider = provider.to_string();
            b.hold_seconds = 120;
            b
        })
        .collect();
    let original = items[4].clone();
    for (field, value) in [
        ("role", "implementer"),
        ("role", "unknown"),
        ("id", "main"),
        ("id", "slot0"),
        ("id", "../escape"),
        ("name", " "),
        ("model", ""),
        ("provider", ""),
        ("text", ""),
    ] {
        let mut object = serde_json::to_value(&original).unwrap();
        object[field] = value.into();
        items[4] = serde_json::from_value(object).unwrap();
        assert!(t.batch(&r, "batch", &items, 1).is_err(), "{field}");
        assert!(t.children(&r).unwrap().is_empty());
    }
    items[4] = original;
    items[4].hold_seconds = 86401;
    assert!(t.batch(&r, "batch", &items, 1).is_err());
    items[4].hold_seconds = 120;
    let accepted = t.batch(&r, "batch", &items, 10).unwrap();
    assert_eq!(
        5,
        accepted
            .iter()
            .map(|w| &w.home_id)
            .collect::<BTreeSet<_>>()
            .len()
    );
    for (i, w) in accepted.iter().enumerate() {
        let task = t.task(w).unwrap().unwrap();
        task.validate().unwrap();
        assert!(task.persistent && task.private_home);
        assert_eq!(task.runtime.provider, items[i].provider);
        assert_eq!(t.item(w).unwrap(), Some(&items[i]));
        assert!(t.brief(w).unwrap().contains("120 second hold"));
        assert!(w.turn_id.is_none() && w.session_id.is_none());
    }
    let mut t = restored(&t);
    assert_eq!(accepted, t.batch(&r, "batch", &items, 200).unwrap());
    items[4].text = "Different intent".into();
    assert!(t.batch(&r, "batch", &items, 10).is_err());
    assert_eq!(t.children(&r).unwrap().len(), 5);
    let later = t.batch(&r, "intentional-repeat", &items, 10).unwrap();
    assert_ne!(later[0].home_id, accepted[0].home_id);
}

#[test]
fn scoped_projects_do_not_follow_global_selection_or_expand_by_delegation() {
    let mut t = Tree::new(&root(), 3, 1);
    let mut c = item("exports", "sub-orchestrator");
    c.project_id = Some("repoA".into());
    let parent = t.batch(&root(), "exports", &[c], 3).unwrap().remove(0);
    let mut implementation = item("impl", "implementer");
    assert!(
        t.batch(&parent, "impl", &[implementation.clone()], 4)
            .is_err()
    );
    implementation.project_id = Some("repoB".into());
    assert!(
        t.batch(&parent, "impl", &[implementation.clone()], 4)
            .is_err()
    );
    implementation.project_id = Some("repoA".into());
    let child = t
        .batch(&parent, "impl", &[implementation], 4)
        .unwrap()
        .remove(0);
    assert!(t.brief(&child).unwrap().contains("repoA"));
    assert!(t.brief(&parent).unwrap().contains("Delegate"));
    assert!(t.brief(&root()).unwrap().contains("main orchestrator"));
    assert_eq!(
        t.task(&parent)
            .unwrap()
            .unwrap()
            .domain
            .as_ref()
            .unwrap()
            .projects,
        ["repoA"]
    );
    assert_eq!(t.parent(&child).unwrap(), Some(&parent));
    let idea = t
        .batch(&root(), "idea", &[item("idea", "coordinator")], 5)
        .unwrap()
        .remove(0);
    assert!(
        t.batch(
            &idea,
            "escape",
            &[t.item(&child).unwrap().unwrap().clone()],
            6
        )
        .is_err()
    );
}

#[test]
fn nested_question_reaches_both_hops_and_accepts_one_revision_bound_answer() {
    let (mut t, c, mut w, s) = nested();
    w.session_id = Some("s".into());
    w.turn_id = Some("turn".into());
    t.update_target(&w).unwrap();
    let q = t.ask(&w, "Q7", "Include archives?").unwrap();
    assert_eq!(q.status, "pending");
    assert_eq!(t.ask(&w, "Q7", "Include archives?").unwrap(), q);
    assert!(t.ask(&w, "Q7", "Overwritten").is_err());
    assert_eq!(t.state(&w).unwrap(), "blocked");
    assert_eq!(t.inbox(&c, 0).unwrap().len(), 1);
    let fact = t.inbox(&root(), 0).unwrap()[0];
    assert_eq!(fact.hops.len(), 2);
    assert_eq!(&fact.hops[0].home, &c.home_id);
    assert_eq!(&fact.hops[1].home, &root().home_id);
    assert!(matches!(&fact.hops[0].disposition,Disposition::Waiting(q) if q=="Q7"));
    assert!(t.inbox(&s, 0).unwrap().is_empty());
    assert!(!t.admit(&w, 7).unwrap());
    assert!(t.admit(&s, 7).unwrap());
    assert!(t.answer(&s, "bad", "Q7", "Exclude").is_err());
    let mut t = restored(&t);
    w.turn_id = None;
    t.update_target(&w).unwrap();
    assert_eq!(t.questions()[0].target, w);
    assert!(t.answer(&q.target, "old", "Q7", "Exclude").is_err());
    let answer = t.answer(&w, "A9", "Q7", "Exclude").unwrap();
    assert_eq!(answer, t.answer(&w, "A9", "Q7", "Exclude").unwrap());
    assert!(t.answer(&w, "other", "Q7", "Include").is_err());
    assert!(t.answer(&w, "A9", "Q7", "Include").is_err());
    assert_eq!(t.questions()[0].status, "saved");
    assert!(t.brief(&w).unwrap().contains(&answer.id));
    assert!(!t.admit(&w, 8).unwrap());
    t.set_concurrency(2).unwrap();
    assert!(t.admit(&w, 8).unwrap());
    assert!(t.reply(&s, &answer.id, "other").is_err());
    t.record(&w, artifact(&w, "w1")).unwrap();
    assert!(t.report(&w, "result", "done", "done", Some("w1")).is_err());
    t.reply(&w, &answer.id, "Excluded").unwrap();
    t.submitted(&w, &answer.id).unwrap();
    assert_eq!(t.questions()[0].status, "answered");
    assert!(t.reply(&w, &answer.id, "Included").is_err());
    assert!(!t.brief(&w).unwrap().contains(&answer.id));
    assert_eq!(t.inbox(&root(), 1).unwrap().len(), 3);
    let q = t.ask(&root(), "root-q", "Decision?").unwrap();
    let m = t.answer(&root(), "root-answer", &q.id, "yes").unwrap();
    t.submitted(&root(), &m.id).unwrap();
    assert!(t.wait(&root(), "root-wait", &m.id, None).unwrap());
    let status = |t: &Tree| {
        t.questions()
            .into_iter()
            .find(|v| v.id == q.id)
            .unwrap()
            .status
    };
    assert_eq!(status(&t), "sent");
    t.reply(&root(), &m.id, "Understood").unwrap();
    assert_eq!(status(&t), "answered");
}

#[test]
fn done_requires_current_evidence_and_delivery_requires_settled_children() {
    let (mut t, c, w, s) = nested();
    assert!(t.report(&w, "result", "done", "done", None).is_err());
    assert!(
        t.report(&w, "result", "done", "done", Some("missing"))
            .is_err()
    );
    let mut invalid = artifact(&w, "fake");
    invalid.verified = false;
    assert!(t.record(&w, invalid).is_err());
    assert!(t.record(&s, artifact(&w, "wrong")).is_err());
    t.record(&s, artifact(&s, "x")).unwrap();
    assert!(t.report(&w, "result", "done", "done", Some("x")).is_err());
    t.record(&c, artifact(&c, "summary")).unwrap();
    assert!(
        t.report(&c, "coord", "done", "done", Some("summary"))
            .is_err()
    );
    assert!(t.admit(&w, 10).unwrap());
    let notice = done(&mut t, &w, "result");
    assert_eq!(t.completion(&w).unwrap(), Some("result"));
    assert!(
        matches!(&t.inbox(&c,0).unwrap().last().unwrap().hops[0].disposition,Disposition::FollowUp(id) if id==&notice.id)
    );
    assert!(t.deliver(&c, &w, "review", "OK").is_err());
    t.release(&w).unwrap();
    assert!(t.deliver(&root(), &w, "fake", "OK").is_err());
    assert!(t.cancel(&w).is_err());
    assert!(t.retire(&w).is_err());
    t.deliver(&c, &w, "review", "OK").unwrap();
    assert!(t.delivered(&w).unwrap());
    assert!(
        t.report(&c, "coord", "done", "done", Some("summary"))
            .unwrap()
            .is_some()
    );
    assert!(t.retire(&w).unwrap_err().contains("coordinator result"));
    t.deliver(&root(), &c, "delivered", "Complete").unwrap();
    assert!(t.retire(&w).unwrap_err().contains("coordinator result"));
    let mut t = restored(&t);
    for finished in [&c, &w] {
        assert_eq!(t.state(finished).unwrap(), "completed");
        assert!(!t.admit(finished, 999).unwrap());
        assert!(t.ask(finished, "late", "more?").is_err());
        assert!(
            t.batch(finished, "more", &[item("next", "researcher")], 10)
                .is_err()
        );
    }
    assert!(t.due(u64::MAX).is_empty());
    assert!(t.revise(&root(), &c, "reuse", "more").is_err());
    let next = t.follow_up(&c, "J2", "Explicit follow-up").unwrap();
    assert_eq!(next.revision, 2);
    assert_eq!(next.home_id, c.home_id);
    assert_eq!(t.task(&next).unwrap().unwrap().briefs.len(), 2);
    assert!(
        t.report(&next, "next", "done", "done", Some("summary"))
            .is_err()
    );
    assert_eq!(t.evidence().len(), 3);
    t.retire(&w).unwrap();
    assert_eq!(t.state(&w).unwrap(), "retired");
    assert!(t.follow_up(&w, "bad", "more").is_err());
    assert!(t.retire(&root()).is_err());
}

#[test]
fn revision_and_attempt_fences_render_old_answers_and_results_historical() {
    let (mut t, c, w, s) = nested();
    t.ask(&w, "old", "Proceed?").unwrap();
    let m = t.answer(&w, "decision", "old", "yes").unwrap();
    t.record(&w, artifact(&w, "history")).unwrap();
    let w2 = t.revise(&c, &w, "new", "New scope").unwrap();
    assert!(t.answer(&w2, "new", "old", "no").is_err());
    assert!(t.reply(&w2, &m.id, "done").is_err());
    assert!(t.update_target(&w).is_err());
    assert!(
        t.report(&w2, "wrong", "done", "new", Some("history"))
            .is_err()
    );
    assert_eq!(t.questions()[0].status, "superseded");
    assert!(t.replace(&w2, &s, "x", false).is_err());
    assert!(t.replace(&w2, &w2, "cycle", true).is_err());
    assert!(t.admit(&w2, 19).unwrap());
    assert!(t.replace(&w2, &s, "x", true).is_err());
    t.release(&w2).unwrap();
    let w3 = t.replace(&w2, &s, "transfer", true).unwrap();
    assert_eq!(w3.home_id, w.home_id);
    assert_eq!(w3.generation, 2);
    assert_ne!(w3.attempt_id, w2.attempt_id);
    assert_eq!(t.parent(&w3).unwrap(), Some(&s));
    assert_eq!(t.task(&w3).unwrap().unwrap().prior_attempts.len(), 1);
    t.task(&w3).unwrap().unwrap().validate().unwrap();
    assert!(t.startup(&w2, "late", "started", "alive").is_err());
    assert!(
        t.report(&w2, "late", "done", "old", Some("history"))
            .is_err()
    );
    assert!(t.revise(&c, &w3, "x", "stale").is_err());
    assert!(
        t.report(&w3, "after", "progress", "Working", None)
            .unwrap()
            .is_none()
    );
    assert_eq!(t.inbox(&s, 0).unwrap()[0].origin, w3);
}

#[test]
fn worker_headroom_and_fairness_apply_across_shared_descendants() {
    let (mut t, c, w, s) = nested();
    t.set_concurrency(2).unwrap();
    let other = t
        .batch(&root(), "extra-lead", &[item("another", "coordinator")], 9)
        .unwrap()
        .remove(0);
    assert!(t.admit(&root(), 10).unwrap());
    assert!(t.admit(&c, 11).unwrap());
    assert!(!t.admit(&other, 11).unwrap());
    assert!(t.admit(&w, 12).unwrap());
    assert!(!t.admit(&s, 12).unwrap());
    assert_eq!(t.active(), 3);
    t.release(&root()).unwrap();
    t.release(&c).unwrap();
    t.release(&w).unwrap();
    assert!(t.release(&w).is_err());
    t.set_provider_limit("codex", 1);
    assert!(t.admit(&c, 13).unwrap());
    assert!(!t.admit(&s, 14).unwrap());
    t.release(&c).unwrap();
    t.set_provider_limit("codex", 2);
    t.set_project_limit("elsewhere", 0);
    let mut extra = item("different", "implementer");
    extra.project_id = Some("elsewhere".into());
    let blocked = t.batch(&root(), "extra", &[extra], 16).unwrap().remove(0);
    assert!(!t.admit(&blocked, 17).unwrap());
    let tasks = [w.clone(), s, c];
    let mut homes = vec![];
    for i in 0..12 {
        let picked = t.next(&tasks, 20 + i).unwrap();
        homes.push(t.parent(&picked).unwrap().unwrap().home_id.clone());
        assert!(t.admit(&picked, 20 + i).unwrap());
        t.release(&picked).unwrap();
    }
    assert!(homes.windows(2).all(|v| v[0] != v[1]));
    assert!(t.next(&[blocked], 50).is_none());
}

#[test]
fn concurrency_existing_capacity_keeps_its_value_and_adds_separate_chat() {
    for saved in [1_u16, 8, 20] {
        let mut image = serde_json::to_value(Tree::new(&root(), 8, 1)).unwrap();
        image["scheduler"] = serde_json::json!({
            "capacity": saved, "worker_reserve": 1, "provider_limits": {},
            "project_limits": {}, "dispatches": 0
        });
        let mut tree: Tree = serde_json::from_value(image).unwrap();
        assert_eq!(tree.concurrency(), usize::from(saved));
        let workers: Vec<_> = (0..=saved)
            .map(|n| item(&format!("worker{n}"), "researcher"))
            .collect();
        let mut targets = tree.batch(&root(), "after-upgrade", &workers, 0).unwrap();
        let extra = targets.pop().unwrap();
        for target in targets {
            assert!(tree.admit(&target, 1).unwrap());
        }
        assert!(!tree.admit(&extra, 2).unwrap());
        assert!(tree.admit(&root(), 2).unwrap());
        assert_eq!(tree.active_background(), usize::from(saved));
    }
}

#[test]
fn capacity_tiers_and_burst_preserve_all_slots() {
    for (count, cap) in [
        (1, 1),
        (5, 5),
        (10, 10),
        (20, 20),
        (50, 4),
        (101, 100),
        (102, 101),
        (501, 500),
    ] {
        let mut t = Tree::new(&root(), cap, 1);
        let items: Vec<_> = (0..count)
            .map(|i| item(&format!("item{i}"), "researcher"))
            .collect();
        let mut waiting = t.batch(&root(), "burst", &items, 0).unwrap();
        let mut seen = BTreeSet::new();
        while !waiting.is_empty() {
            let expected = waiting.len().min(cap);
            let mut active = vec![];
            while let Some(next) = t.next(&waiting, 1) {
                assert!(seen.insert(next.home_id.clone()));
                assert!(t.admit(&next, 1).unwrap());
                assert!(!t.admit(&next, 1).unwrap());
                waiting.retain(|w| w != &next);
                active.push(next);
            }
            assert_eq!(active.len(), expected);
            assert_eq!(active.len(), t.active());
            assert!(t.admit(&root(), 2).unwrap());
            assert_eq!(t.active(), expected + 1);
            assert_eq!(t.active_background(), expected);
            t.release(&root()).unwrap();
            for turn in active {
                t.release(&turn).unwrap();
            }
        }
        assert_eq!(count, seen.len());
        assert_eq!(0, t.active());
    }
}

#[test]
fn stale_or_revoked_dependency_evidence_does_not_release_work() {
    let (mut t, c, w, s) = nested();
    t.schedule(&s, 2, std::slice::from_ref(&w)).unwrap();
    assert!(t.schedule(&w, 1, std::slice::from_ref(&s)).is_err());
    assert!(t.schedule(&w, 1, std::slice::from_ref(&w)).is_err());
    assert!(t.schedule(&s, 1, &[w.clone(), w.clone()]).is_err());
    assert!(!t.admit(&s, 5).unwrap());
    assert!(t.admit(&w, 6).unwrap());
    t.report(&w, "status", "progress", "Almost there", None)
        .unwrap();
    assert!(!t.admit(&s, 7).unwrap());
    done(&mut t, &w, "proof");
    assert!(!t.admit(&s, 8).unwrap());
    t.release(&w).unwrap();
    assert_eq!(t.dependencies(&s).unwrap(), std::slice::from_ref(&w));
    assert!(t.admit(&s, 9).unwrap());
    t.release(&s).unwrap();
    assert!(t.revoke(&s, "proof").is_err());
    t.revoke(&w, "proof").unwrap();
    assert!(!t.admit(&s, 10).unwrap());
    assert!(t.deliver(&c, &w, "review", "good").is_err());
    let revised = t.revise(&c, &w, "repair", "Fix").unwrap();
    done(&mut t, &revised, "new-proof");
    assert!(t.dependencies(&s).is_err());
    assert!(!t.admit(&s, 11).unwrap());
    t.schedule(&s, -2, &[revised]).unwrap();
    assert!(t.admit(&s, 12).unwrap());
}

#[test]
fn timing_is_service_authored_and_late_callbacks_cannot_revive_jobs() {
    let mut t = Tree::new(&root(), 2, 1);
    let mut hold = item("timed", "researcher");
    hold.hold_seconds = 120;
    let targets = t
        .batch(
            &root(),
            "timer",
            &[hold.clone(), item("normal", "researcher")],
            0,
        )
        .unwrap();
    let w = &targets[0];
    let timer = t.brief(w).unwrap();
    let normal = t.brief(&targets[1]).unwrap();
    assert!(timer.contains("mx_start_hold") && timer.contains("blocked"));
    assert!(!timer.contains("Return the requested text"));
    assert!(normal.contains("Return the requested text"));
    assert!(!normal.contains("mx_start_hold"));
    t.record(w, artifact(w, "clock")).unwrap();
    assert!(
        t.report(w, "early", "done", "I waited", Some("clock"))
            .is_err()
    );
    assert!(
        t.finish_hold(&targets[1], "early", "Wrong worker", "clock")
            .is_err()
    );
    assert!(
        t.finish_hold(w, "late", "120 seconds", "clock")
            .unwrap()
            .is_some()
    );
    assert!(t.finish_hold(w, "late", "120 seconds", "clock").is_err());
    let cancelled = t.batch(&root(), "cancelled", &[hold], 4).unwrap().remove(0);
    t.record(&cancelled, artifact(&cancelled, "other")).unwrap();
    t.cancel(&cancelled).unwrap();
    assert!(
        t.finish_hold(&cancelled, "late", "120 seconds", "other")
            .is_err()
    );
    t.retire(&cancelled).unwrap();
}

#[test]
fn event_arriving_before_wait_is_not_lost_and_deadlines_fire_once() {
    let (mut t, c, w, s) = nested();
    t.startup(&w, "seen", "blocked", "Sign in").unwrap();
    t.startup(&w, "seen", "blocked", "Sign in").unwrap();
    assert!(t.startup(&w, "seen", "failed", "retry").is_err());
    assert!(t.startup(&w, "gone", "unknown", "status").is_err());
    assert_eq!(t.inbox(&c, 0).unwrap().len(), 1);
    assert!(t.wait(&c, "early", "seen", Some(5)).unwrap());
    assert!(!t.wait(&s, "deadline", "never", Some(10)).unwrap());
    assert!(t.wait(&s, "deadline", "different", Some(10)).is_err());
    let mut t = restored(&t);
    assert!(t.due(9).is_empty());
    let wake = t.due(10);
    assert_eq!(wake.len(), 1);
    assert_eq!(wake[0].0, s);
    assert!(restored(&t).due(11).is_empty());
    assert!(!t.wait(&w, "park", "wake", Some(20)).unwrap());
    t.cancel(&w).unwrap();
    assert!(t.due(20).is_empty());
    assert!(t.retire(&c).is_err());
    let other = t
        .batch(&c, "new", &[item("other", "reviewer")], 50)
        .unwrap()
        .remove(0);
    assert!(!t.wait(&c, "late", "ready", Some(60)).unwrap());
    t.report(&other, "ready", "blocked", "Need input", None)
        .unwrap();
    assert!(t.wait(&c, "late", "ready", Some(60)).unwrap());
    assert!(t.due(60).is_empty());
}

#[test]
fn cancellation_supersedes_only_its_own_decisions_and_waits_across_restart() {
    let (mut t, c, mut w, s) = nested();
    t.ask(&s, "sibling", "Keep working?").unwrap();
    t.ask(&w, "ack", "Previous decision?").unwrap();
    let acknowledged = t.answer(&w, "first", "ack", "yes").unwrap();
    t.reply(&w, &acknowledged.id, "Understood").unwrap();
    t.ask(&w, "sent", "Publish?").unwrap();
    let answer = t.answer(&w, "second", "sent", "no").unwrap();
    t.submitted(&w, &answer.id).unwrap();
    t.ask(&w, "pending", "More input?").unwrap();
    assert!(!t.wait(&w, "park", "release", Some(42)).unwrap());
    assert!(t.quiescent(&w).is_err());
    let decisions = t.task(&w).unwrap().unwrap().schedule.decisions.clone();
    t.cancel(&w).unwrap();
    t.quiescent(&w).unwrap();
    assert!(t.reply(&w, &answer.id, "Late acknowledgement").is_err());
    assert!(t.answer(&w, "late", "pending", "yes").is_err());

    let mut t = restored(&t);
    let previous = w.clone();
    w.owner_id = "restarted".into();
    w.epoch += 1;
    t.update_target(&w).unwrap();
    assert!(t.reply(&previous, &answer.id, "Late").is_err());
    assert!(t.reply(&w, &answer.id, "Still late").is_err());
    assert!(t.due(100).is_empty());
    assert!(!t.brief(&w).unwrap().contains(&answer.id));
    t.quiescent(&w).unwrap();
    t.quiescent(&c).unwrap();
    t.retire(&w).unwrap();
    t.quiescent(&w).unwrap();
    assert_eq!(t.task(&w).unwrap().unwrap().schedule.decisions, decisions);
    let questions = t.questions();
    for (id, status) in [
        ("ack", "answered"),
        ("sent", "superseded"),
        ("pending", "superseded"),
        ("sibling", "pending"),
    ] {
        assert_eq!(
            questions.iter().find(|q| q.id == id).unwrap().status,
            status
        );
    }
    assert!(t.quiescent(&s).is_err());
    assert!(t.answer(&s, "continue", "sibling", "yes").is_ok());
}

#[test]
fn cancellation_fences_late_work_without_releasing_ambiguous_reservation() {
    let (mut t, c, w, s) = nested();
    assert!(t.admit(&w, 1).unwrap());
    assert!(t.cancel(&c).is_err());
    t.cancel(&w).unwrap();
    assert!(t.startup(&w, "late", "started", "late receipt").is_ok());
    assert!(t.record(&w, artifact(&w, "late")).is_err());
    assert_eq!(t.state(&w).unwrap(), "cancelled");
    assert!(t.quiescent(&w).is_err());
    assert!(t.retire(&w).is_err());
    assert_eq!(t.active(), 1);
    assert!(!t.admit(&s, 2).unwrap());
    t.set_concurrency(2).unwrap();
    assert!(t.admit(&s, 2).unwrap());
    t.release(&w).unwrap();
    t.retire(&w).unwrap();
    t.cancel(&c).unwrap();
    t.retire(&c).unwrap();
    assert_eq!(t.active(), 1);
    assert_eq!(t.parent(&s).unwrap(), Some(&root()));
}

#[derive(Clone, Serialize, Deserialize)]
struct Workspace {
    tree: Tree,
    root: Target,
    chats: Vec<Target>,
    queue: QueueState,
}

impl Domain for Workspace {
    fn homes(&self) -> Vec<Home> {
        std::iter::once(&self.root)
            .chain(&self.chats)
            .map(|t| Home {
                id: t.home_id.clone(),
                generation: t.generation,
                parent: self.tree.parent(t).unwrap().map(|p| p.home_id.clone()),
            })
            .collect()
    }
}

#[test]
fn durable_owner_rotates_and_recovers_a_lost_receipt_without_resending() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("owner");
    let mut store = Store::open(&home, |lease| {
        let mut r = root();
        r.home_id = lease.root_id.clone();
        r.owner_id = lease.owner_id.clone();
        r.epoch = lease.epoch;
        Workspace {
            queue: QueueState::new("main"),
            tree: Tree::new(&r, 1, 1),
            root: r,
            chats: vec![],
        }
    })
    .unwrap();
    let mut state = store.state().clone();
    let items = [item("same", "researcher"), item("other", "researcher")];
    state.chats = state.tree.batch(&state.root, "request", &items, 0).unwrap();
    let w = state.chats[0].clone();
    let receipt = store
        .accept("request", &items, state, "saved", "batch accepted")
        .unwrap();
    let mut state = store.state().clone();
    assert!(state.tree.admit(&w, 1).unwrap());
    state
        .tree
        .startup(&w, "start", "starting", "No session receipt yet")
        .unwrap();
    state
        .tree
        .startup(&w, "lost", "uncertain", "Stream lost")
        .unwrap();
    store.commit(state).unwrap();
    let lease = store.home_lease(&w.home_id).unwrap().token.clone();
    drop(store);
    let mut store = Store::<Workspace>::open(&home, |_| panic!("must reopen")).unwrap();
    assert_ne!(store.home_lease(&w.home_id).unwrap().token, lease);
    assert_eq!(store.lookup("request", &items).unwrap().unwrap(), receipt);
    assert!(matches!(
        store.lookup("request", &[item("other", "researcher")]),
        Err(StoreError::Conflict)
    ));
    let mut state = store.state().clone();
    for target in std::iter::once(&mut state.root).chain(state.chats.iter_mut()) {
        target.epoch = store.lease().epoch;
        target.owner_id = store.lease().owner_id.clone();
        state.tree.update_target(target).unwrap();
    }
    assert_eq!(state.tree.active(), 1);
    assert!(state.tree.release(&w).is_err());
    assert!(state.tree.next(&state.chats, 500).is_none());
    assert_eq!(state.tree.inbox(&state.root, 0).unwrap().len(), 2);
    let current = &state.chats[0];
    state
        .tree
        .startup(current, "matched", "started", "Verified late proof")
        .unwrap();
    assert!(
        state
            .tree
            .replace(current, &state.root, "reissue", true)
            .is_err()
    );
    state.tree.release(current).unwrap();
    assert!(state.tree.admit(&state.chats[1], 502).unwrap());
    store.commit(state).unwrap();
}

fn send(queue: &mut QueueState, id: &str, mode: Mode, turn: Option<String>) -> Option<QueueEffect> {
    queue
        .apply(
            id,
            QueueCommand::Send {
                message: Message {
                    id: id.into(),
                    text: id.into(),
                    attachments: vec![],
                },
                mode,
                expected_turn: turn,
            },
        )
        .unwrap()
}

#[test]
fn steering_main_does_not_cancel_reassign_or_duplicate_running_worker() {
    let (mut t, c, w, _) = nested();
    let mut r = root();
    let mut main = QueueState::new("main");
    assert!(send(&mut main, "initial", Mode::Queue, None).is_none());
    assert!(t.admit(&r, 0).unwrap());
    let Some(QueueEffect::Start { turn_id, .. }) = main.release().unwrap() else {
        panic!()
    };
    main.observe(
        &turn_id,
        TurnEvent::Started {
            provider_turn_id: "primary".into(),
        },
    )
    .unwrap();
    r.turn_id = Some("primary".into());
    t.update_target(&r).unwrap();
    assert!(t.admit(&w, 1).unwrap());
    let original = t.task(&w).unwrap().cloned();
    assert!(send(&mut main, "later", Mode::Queue, r.turn_id.clone()).is_none());
    assert!(
        matches!(send(&mut main,"now",Mode::Steer,r.turn_id.clone()),Some(QueueEffect::Steer{provider_turn_id, message, ..}) if provider_turn_id=="primary" && message.id=="now")
    );
    assert!(main.release().unwrap().is_none());
    main.observe(
        &turn_id,
        TurnEvent::Verified {
            provider_turn_id: "primary".into(),
            outcome: Outcome::Completed,
        },
    )
    .unwrap();
    t.release(&r).unwrap();
    r.turn_id = None;
    t.update_target(&r).unwrap();
    assert_eq!(t.active(), 1);
    assert!(t.admit(&r, 2).unwrap());
    assert!(
        matches!(main.release().unwrap(),Some(QueueEffect::Start{message,..}) if message.id=="later")
    );
    assert!(main.items().is_empty());
    assert_eq!(t.task(&w).unwrap().cloned(), original);
    assert_eq!(t.children(&c).unwrap(), std::slice::from_ref(&w));
    assert!(!t.admit(&w, 2).unwrap());
}

#[test]
fn waiting_parent_receives_correlated_continuation_once_and_only_in_current_scope() {
    let (mut t, c, w, _) = nested();
    assert!(!t.wait(&c, "listen", "phase2", Some(50)).unwrap());
    let got = t.report(&w, "phase2", "working", "ready", None).unwrap();
    assert!(got.is_none());
    let mut t = restored(&t);
    let due = t.due(50);
    assert_eq!(due.len(), 1);
    assert_eq!(due[0].0, c);
    assert!(due[0].1.text.contains("phase2"));
    assert!(t.due(51).is_empty());
    assert!(!t.wait(&w, "old", "future", Some(55)).unwrap());
    t.revise(&c, &w, "change", "New scope").unwrap();
    assert!(t.due(56).is_empty());
    assert!(t.wait(&c, "listen", "changed", Some(50)).is_err());
}

#[test]
fn history_keeps_insertion_order_and_automatic_progress_stays_quiet() {
    let (mut t, c, w, _) = nested();
    for i in (1..=42).rev() {
        let evidence = artifact(&w, &format!("artifact-{i}"));
        t.record(&w, evidence.clone()).unwrap();
        t.record(&w, evidence).unwrap();
    }
    assert_eq!(t.evidence().last().unwrap().id, "artifact-1");
    assert_eq!(t.inbox(&c, 0).unwrap().len(), 32);
    assert_eq!(t.inbox(&c, 32).unwrap().len(), 10);
    let report = t
        .report(&w, "last", "done", "Done", Some("artifact-1"))
        .unwrap()
        .unwrap();
    assert!(report.text.contains("artifact-1"));
    assert_eq!(
        t.inbox(&root(), 42).unwrap()[0].hops[1].disposition,
        Disposition::Handled
    );
}

#[test]
fn admission_ages_priority_even_as_more_work_arrives_and_prevents_implicit_cycles() {
    let (mut t, c, w, s) = nested();
    assert!(t.schedule(&w, 0, std::slice::from_ref(&c)).is_err());
    t.schedule(&s, -5, &[]).unwrap();
    let mut selected = false;
    for i in 0..16 {
        let b = t
            .batch(
                &root(),
                &format!("b{i}"),
                &[item(&format!("hi{i}"), "researcher")],
                i,
            )
            .unwrap()
            .remove(0);
        t.schedule(&b, 5, &[]).unwrap();
        let picked = t.next(&[s.clone(), b], i).unwrap();
        if picked == s {
            selected = true;
            break;
        }
        assert!(t.admit(&picked, i).unwrap());
        t.release(&picked).unwrap();
    }
    assert!(selected);
}

#[test]
fn failed_child_needs_explicit_recovery_and_one_verified_successor() {
    let (mut t, c, w, _) = nested();
    assert!(t.report(&w, "bad", "new-status", "error", None).is_err());
    assert!(
        t.report(&w, "failure", "failed", "error", None)
            .unwrap()
            .is_some()
    );
    assert_eq!(t.state(&w).unwrap(), "failed");
    assert!(!t.admit(&w, 3).unwrap());
    let resumed = t.replace(&w, &c, "repair", true).unwrap();
    assert_ne!(w.attempt_id, resumed.attempt_id);
    assert!(t.replace(&w, &c, "repair", true).is_err());
    assert!(t.admit(&resumed, 4).unwrap());
    assert!(t.revise(&c, &resumed, "x", "bad").is_err());
    assert!(t.release(&w).is_err());
    t.release(&resumed).unwrap();
    assert!(t.retire(&resumed).is_err());
}

#[test]
fn concurrency_drains_without_losing_queued_identity_or_uncertain_descendants() {
    let (mut t, c, w, s) = nested();
    let ready = [root(), s.clone()];
    t.set_concurrency(2).unwrap();
    assert!(t.admit(&c, 1).unwrap());
    assert!(t.admit(&w, 2).unwrap());
    t.startup(&w, "missing", "uncertain", "Provider receipt missing")
        .unwrap();
    assert!(t.set_concurrency(0).is_err());
    assert_eq!(t.concurrency(), 2);
    for limit in [21, 101, 500, 100_000, usize::MAX] {
        t.set_concurrency(limit).unwrap();
        assert_eq!(restored(&t).concurrency(), limit);
    }
    t.set_concurrency(1).unwrap();
    let mut t = restored(&t);
    assert_eq!(t.active(), 2);
    assert_eq!(t.concurrency(), 1);
    assert_eq!(t.next(&ready, 3), Some(root()));
    assert!(t.admit(&root(), 3).unwrap());
    assert_eq!(t.next(&ready, 3), None);
    t.release(&c).unwrap();
    assert_eq!(t.next(&ready, 4), None);
    assert!(!t.admit(&s, 5).unwrap());
    t.set_concurrency(20).unwrap();
    assert_eq!(t.next(&ready, 6), Some(s.clone()));
    assert!(!t.admit(&root(), 6).unwrap());
    assert_eq!(t.next(&ready, 7), Some(s.clone()));
    assert!(t.admit(&s, 7).unwrap());
    assert_eq!(t.active(), 3);
    assert!(!t.admit(&w, 8).unwrap());
    assert_eq!(t.children(&c).unwrap(), [w]);
}

#[test]
fn concurrency_one_alternates_primary_and_workers_across_nested_homes() {
    let (mut t, c, w, s) = nested();
    t.set_concurrency(1).unwrap();
    let ready = [root(), w.clone(), s.clone()];
    let mut workers = vec![];
    for i in 0..12 {
        let selected = t.next(&ready, i).unwrap();
        assert_eq!(selected == root(), i % 2 == 0);
        if selected != root() {
            workers.push(selected.clone());
        }
        assert!(t.admit(&selected, i).unwrap());
        let other = t.next(&ready, i).unwrap();
        assert_ne!(selected == root(), other == root());
        t.release(&selected).unwrap();
        t = restored(&t);
    }
    assert!(workers.windows(2).all(|pair| pair[0] != pair[1]));
    assert!(t.admit(&c, 14).unwrap());
    assert_eq!(t.next(&ready, 15), Some(root()));
    assert!(!t.admit(&w, 15).unwrap());
    t.set_provider_limit("codex", 0);
    assert_eq!(t.next(&ready, 16), Some(root()));
    assert!(t.admit(&root(), 16).unwrap());
    assert!(t.next(&ready, 17).is_none());
    t.release(&root()).unwrap();
    t.release(&c).unwrap();
    t.set_provider_limit("codex", 2);
    assert!(t.admit(&root(), 18).unwrap());
    assert!(t.admit(&c, 19).unwrap());
    assert!(!t.admit(&w, 20).unwrap());
}

#[test]
fn concurrency_one_rotates_the_single_background_slot_after_cooperative_yield() {
    let mut t = Tree::new(&root(), 1, 1);
    let lead = t
        .batch(&root(), "first", &[item("lead", "coordinator")], 0)
        .unwrap()
        .remove(0);
    assert!(t.admit(&root(), 1).unwrap());
    assert!(t.admit(&lead, 2).unwrap());
    let child = t
        .batch(&lead, "nested", &[item("child", "researcher")], 3)
        .unwrap()
        .remove(0);
    let ready = [lead.clone(), child.clone()];
    assert!(t.next(&ready, 3).is_none());
    t.release(&lead).unwrap();
    for i in 0..12 {
        let next = t.next(&ready, i + 4).unwrap();
        assert_eq!(&next, if i % 2 == 0 { &child } else { &lead });
        assert!(t.admit(&next, i + 4).unwrap());
        assert_eq!(t.active(), 2);
        t.release(&next).unwrap();
        t = restored(&t);
    }
    assert_eq!(t.children(&lead).unwrap(), [child]);
}

#[test]
fn concurrency_counting_stalled_nested_coordinators_preserves_both_reserves() {
    for (cap, reserve, max_leads) in [(3, 1, 2), (5, 2, 3), (5, usize::MAX, 1), (3, 0, 3)] {
        let mut t = Tree::new(&root(), cap, reserve);
        let mut parent = root();
        for i in 0..max_leads {
            let lead = t
                .batch(&parent, "lead", &[item("nested", "coordinator")], i)
                .unwrap()
                .remove(0);
            assert!(t.admit(&lead, i).unwrap());
            t.startup(&lead, "lost", "uncertain", "Awaiting proof")
                .unwrap();
            parent = lead;
        }
        let extra = t
            .batch(&parent, "more", &[item("pending", "coordinator")], 3)
            .unwrap()
            .remove(0);
        assert!(!t.admit(&extra, 4).unwrap());
        assert!(t.next(std::slice::from_ref(&extra), 4).is_none());
        for i in 0..cap - max_leads as usize {
            let worker = t
                .batch(
                    &parent,
                    &format!("batch{i}"),
                    &[item(&format!("worker{i}"), "researcher")],
                    5,
                )
                .unwrap()
                .remove(0);
            assert!(t.admit(&worker, 5).unwrap());
        }
        let mut t = restored(&t);
        assert_eq!(t.next(&[extra, root()], 6), Some(root()));
        assert!(t.admit(&root(), 6).unwrap());
        assert_eq!(t.active_background(), cap);
        assert_eq!(t.active(), cap + 1);
    }
}

#[test]
fn concurrency_respects_human_provider_and_project_gates_after_raising() {
    let (mut t, c, w, s) = nested();
    t.set_concurrency(1).unwrap();
    t.ask(&w, "decision", "Which rows?").unwrap();
    assert!(t.admit(&s, 2).unwrap());
    t.set_provider_limit("codex", 1);
    t.set_concurrency(20).unwrap();
    assert!(!t.admit(&c, 3).unwrap());
    t.release(&s).unwrap();
    assert_eq!(t.next(&[w.clone(), c.clone()], 4), Some(c));
    let mut b = item("other", "researcher");
    b.project_id = Some("other".into());
    let other = t.batch(&root(), "later", &[b], 5).unwrap().remove(0);
    t.set_project_limit("other", 0);
    assert!(t.next(&[w.clone(), other.clone()], 6).is_none());
    t.set_project_limit("other", 1);
    assert_eq!(t.next(&[w, other.clone()], 7), Some(other));
}

#[test]
fn delivered_leaf_cannot_revise_under_a_closed_coordinator_after_restart() {
    for phase in ["cancelled", "retired", "failed", "completed", "delivered"] {
        let (mut tree, parent, child, _) = nested();
        done(&mut tree, &child, "result");
        tree.deliver(&parent, &child, "delivery", "Reviewed")
            .unwrap();
        match phase {
            "cancelled" | "retired" => {
                tree.cancel(&parent).unwrap();
                if phase == "retired" {
                    tree.retire(&parent).unwrap();
                }
            }
            "failed" => {
                tree.report(&parent, "failure", "failed", "Failed", None)
                    .unwrap();
            }
            _ => {
                done(&mut tree, &parent, "summary");
                if phase == "delivered" {
                    tree.deliver(&root(), &parent, "accept", "Reviewed")
                        .unwrap();
                }
            }
        }
        let mut tree = restored(&tree);
        let error = tree
            .follow_up(&child, "new", "Additional work")
            .unwrap_err();
        assert!(error.contains("coordinator"), "{phase}: {error}");
        assert!(tree.delivered(&child).unwrap());
        assert_eq!(tree.completion(&child).unwrap(), Some("result"));
        assert_eq!(tree.parent(&child).unwrap(), Some(&parent));
    }
}

#[test]
fn failed_ancestor_blocks_delegation_retries_and_dispatch_but_preserves_late_reports() {
    let (mut tree, top, _, _) = nested();
    let middle = tree
        .batch(&top, "sub", &[item("mid", "coordinator")], 3)
        .unwrap()
        .remove(0);
    let leaf = tree
        .batch(&middle, "research", &[item("leaf", "researcher")], 4)
        .unwrap()
        .remove(0);
    tree.report(&top, "failure", "failed", "Failed", None)
        .unwrap();
    assert_eq!(tree.state(&middle).unwrap(), "idle");
    assert!(!tree.admit(&middle, 5).unwrap());
    assert!(!tree.admit(&leaf, 6).unwrap());
    assert!(
        tree.batch(&middle, "more", &[item("other", "researcher")], 7)
            .is_err()
    );
    assert!(
        tree.report(&leaf, "late", "failed", "Cannot finish", None)
            .unwrap()
            .is_none()
    );
    let mut tree = restored(&tree);
    assert!(tree.follow_up(&leaf, "retry", "Try again").is_err());
    assert!(tree.revise(&middle, &leaf, "revise", "Try again").is_err());
    assert!(tree.replace(&leaf, &middle, "replace", true).is_err());
    assert_eq!(tree.state(&leaf).unwrap(), "failed");
    assert!(
        tree.inbox(&middle, 0)
            .unwrap()
            .iter()
            .any(|event| event.envelope.kind == "failed")
    );
    tree.cancel(&leaf).unwrap();
    tree.cancel(&middle).unwrap();
}
