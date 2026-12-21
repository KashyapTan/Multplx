use super::*;

fn catalog() -> Vec<ModelOption> {
    [
        ("codex", "gpt-5.6-luna"),
        ("codex", "gpt-6-luna"),
        ("claude", "claude-sonnet-4-6"),
        ("claude", "claude-opus-4-8"),
    ]
    .into_iter()
    .map(|(provider, model)| ModelOption {
        id: model.into(),
        model: model.into(),
        provider: provider.into(),
        controls: vec![],
        efforts: vec!["high".into(), "medium".into()],
    })
    .collect()
}

#[test]
fn indexed_mentions_are_bound_to_source_not_english_instructions() {
    for input in [
        "Implement task A with GPT 5.6 Luna and task B with GPT 6 Luna",
        "Use GPT-5.6 Luna to implement task A and GPT-6 Luna for task B.",
        "Task A: GPT 5.6 Luna. Task B: GPT6 Luna",
        "Use GPT 5.6 Luna to implement A and GPT 6 Luna for B",
        "For task A, use GPT 5.6 Luna. For task B, use GPT 6 Luna.",
        "Task A @gpt-5.6-luna:codex; Task B @gpt-6-luna:codex",
        "请使用 GPT-5.6 Luna 完成任务 A，使用 GPT-6 Luna 完成任务 B。",
        "For A use `gpt-5.6-luna`; for B use GPT-6 Luna without editing files.",
    ] {
        let entries = language::parse("source", input, &catalog());
        assert_eq!(entries.len(), 2, "{input}");
        assert_eq!(entries[0].options, ["gpt-5.6-luna"], "{input}");
        assert_eq!(entries[1].options, ["gpt-6-luna"], "{input}");
        let other = language::parse("other", input, &catalog());
        assert_ne!(entries[0].token, other[0].token);
    }
}

#[test]
fn catalog_aliases_keep_provider_and_version_boundaries() {
    let mut models = catalog();
    models.push(ModelOption {
        provider: "cursor".into(),
        id: "cursor-luna".into(),
        model: "gpt-6-luna".into(),
        controls: vec![],
        efforts: vec![],
    });
    for input in [
        "Use GPT-6 Luna via Codex for task A.",
        "Use Codex GPT-6 Luna for A",
        "@gpt-6-luna:codex",
    ] {
        assert_eq!(
            language::parse("source", input, &models)[0].options,
            ["gpt-6-luna"],
            "{input}"
        );
    }
    assert_eq!(
        language::parse("source", "Use GPT-6 Luna", &models)[0]
            .options
            .len(),
        2
    );
    assert_eq!(
        language::parse("source", "GPT Luna", &models)[0]
            .options
            .len(),
        3
    );
    assert!(language::parse("source", "GPT-9 Luna", &models).is_empty());
    let route = language::parse("source", "Claude Sonnet 4.6 with high effort", &models).remove(0);
    assert_eq!(route.efforts, ["high"]);
    for input in ["Claude Sonnet 9.9", "GPT-6 Luna Mini", "GTP-6 Luna"] {
        assert!(
            language::parse("source", input, &models)
                .iter()
                .all(|g| g.options.is_empty()),
            "{input}"
        );
    }
}

#[test]
fn number_and_provider_in_next_sentence_do_not_modify_a_route() {
    let mut models = catalog();
    models.push(ModelOption {
        provider: "cursor".into(),
        id: "cursor-luna".into(),
        model: "gpt-6-luna".into(),
        controls: vec![],
        efforts: vec![],
    });
    for text in [
        "1. Task A with GPT-6 Luna\n2. Task B with GPT-5.6 Luna",
        "GPT 6 Luna for Task A. Task B with GPT 5.6 Luna.",
        "Task A with GPT 6 Luna. Cursor GPT 5.6 Luna for Task B",
    ] {
        let routes = language::parse("source", text, &models);
        assert_eq!(routes[0].options.len(), 2, "{text}");
        assert!(!routes[0].span.contains("task b"));
        assert!(!routes[1].span.contains("task a"));
    }
}

#[test]
fn provider_prefix_is_not_reused_as_previous_model_suffix() {
    let mut models = catalog();
    for model in ["gpt-6-luna", "gpt-5.6-luna"] {
        models.push(ModelOption {
            provider: "cursor".into(),
            id: format!("second-{model}"),
            model: model.into(),
            controls: vec![],
            efforts: vec![],
        });
    }
    for separator in [", ", " and "] {
        let text = format!("Task A with GPT-6 Luna{separator}Cursor GPT-5.6 Luna for task B");
        let routes = language::parse("source", &text, &models);
        assert_eq!(routes[0].options.len(), 2);
        assert_eq!(routes[1].options, ["second-gpt-5.6-luna"]);
    }
}
