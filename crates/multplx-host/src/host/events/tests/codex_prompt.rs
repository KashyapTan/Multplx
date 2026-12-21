use super::*;

#[test]
fn codex_live_answer_is_not_chat() {
    let (_tmp, mut host, _, parent, child) = fixture();
    let mut state = host.store.state().clone();
    let live = Target {
        session_id: Some("thread".into()),
        turn_id: Some("turn".into()),
        ..child.clone()
    };
    let chat = state.chat(&child).unwrap();
    let Some(QueueEffect::Start { turn_id, .. }) = chat.queue.release().unwrap() else {
        panic!()
    };
    chat.queue
        .observe(
            &turn_id,
            TurnEvent::Started {
                provider_turn_id: "turn".into(),
            },
        )
        .unwrap();
    chat.agent.provider = "codex".into();
    chat.agent.target = live.clone();
    state.tree.update_target(&live).unwrap();
    let id = "codex-input.fixture.1";
    let prompt = serde_json::from_value(json!({
        "id":id,"kind":"permission","target":live,"text":"Choose a team","status":"pending"
    }))
    .unwrap();
    assert!(state.request_permission(prompt).unwrap());
    host.store.commit(state).unwrap();
    let answer = |key: &str, t: &Target| {
        request(
            key,
            Command::Answer {
                target: t.clone(),
                question_id: id.into(),
                text: "synthetic ephemeral response".into(),
            },
        )
    };
    assert!(host.handle(&answer("parent", &parent)).is_err());
    assert!(host.handle(&answer("stale", &child)).is_err());
    let binary = request(
        "allow",
        Command::Decide {
            target: live.clone(),
            question_id: id.into(),
            allow: true,
        },
    );
    assert!(host.handle(&binary).is_err());
    // This fixture has no live delivery endpoint. An accepted response is
    // consumed once and never added to the conversation or saved history.
    apply(&mut host, &answer("submit", &live));
    assert!(host.handle(&answer("repeat", &live)).is_err());
    let state = host.store.state();
    assert_eq!(
        state.chats[&child.conversation_id].permissions[0].status,
        "saved"
    );
    assert!(
        !serde_json::to_string(state)
            .unwrap()
            .contains("synthetic ephemeral response")
    );
}
