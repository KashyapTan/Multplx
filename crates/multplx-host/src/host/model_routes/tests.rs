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

#[test]
fn verified_labels_and_harness_qualifiers_do_not_cross_assignments() {
    let mut models = catalog();
    models[0].model = "model-a".into();
    models[1].model = "model-b".into();
    let mut alternative = models[1].clone();
    alternative.provider = "cursor".into();
    alternative.id = "cursor-id".into();
    models.push(alternative);
    let index = |text| {
        language::index("active", text, &models, |option| {
            match option.model.as_str() {
                "model-a" => Some("Atlas 2.7"),
                "model-b" => Some("Atlas 2.8"),
                _ => None,
            }
        })
    };
    for text in [
        "Can you get someone on Codex with Atlas 2.8 High to look through the release notes?",
        "Use Atlas 2.8 High via Codex to examine the release notes.",
        "Use the Codex harness with Atlas 2.8 at high effort for task A.",
        "Launch a Codex sub-agent using Atlas 2.8 High",
        "Have a Codex sub-agent using Atlas 2.8 High check the release notes.",
    ] {
        let grants = index(text);
        assert_eq!(grants.len(), 1, "{text}");
        assert_eq!(grants[0].options, [models[1].id.as_str()], "{text}");
        assert_eq!(grants[0].inline_effort.as_deref(), Some("high"));
    }
    assert_eq!(index("Atlas 2.8 High")[0].options.len(), 2);
    assert!(index("Atlas 2.9 High").is_empty());
    assert!(index("Codex Atlas 2.8 via Cursor")[0].options.is_empty());
    let two = index("Atlas 2.8 High and Cursor with Atlas 2.8 Medium");
    assert_eq!(two[0].options.len(), 2);
    assert_eq!(two[0].efforts, ["high"]);
    assert_eq!(two[1].options, ["cursor-id"]);
    assert_eq!(two[1].efforts, ["medium"]);
}

#[test]
fn effort_spelling_requires_unique_supported_evidence_from_the_same_mention() {
    let mut models = catalog();
    models[1].efforts.push("xhigh".into());
    let options = &models[1];
    let grants = language::parse(
        "active",
        "Codex GPT 6 Luna Extra High; GPT 5.6 Luna medium",
        &models,
    );
    assert_eq!(grants[0].inline_effort.as_deref(), Some("xhigh"));
    for label in ["Extra High", "XHIGH", "xhigh"] {
        assert_eq!(language::effort(&grants[0], options, label), Some("xhigh"));
    }
    for label in ["high", "medium", "low"] {
        assert_eq!(language::effort(&grants[0], options, label), None);
    }
    let priority = language::parse("active", "Use GPT 6 Luna for high priority work", &models);
    assert!(priority[0].inline_effort.is_none());
    assert!(priority[0].efforts.is_empty());
    for input in [
        "Use GPT 6 Luna High and Medium effort",
        "Use GPT 6 Luna with high effort or medium effort",
        "Use GPT 6 Luna with high effort, actually use low effort",
        "Use GPT 6 Luna High or Medium",
    ] {
        assert!(
            language::parse("active", input, &models)[0]
                .options
                .is_empty(),
            "{input}"
        );
    }
    let unsupported = language::parse("active", "Use GPT 6 Luna with custom effort", &models);
    assert_eq!(unsupported[0].inline_effort.as_deref(), Some("custom"));
    assert_eq!(language::effort(&unsupported[0], options, "custom"), None);
}

#[test]
fn only_complete_positive_directions_can_supply_a_missing_link() {
    for input in [
        "Ask me before using Codex with GPT 6 Luna High for task A.",
        "Let me pick. One option is GPT 6 Luna High.",
        "Use GPT 6 Luna with fast service tier for task A.",
        "Compare GPT 6 Luna to the default.",
        "Use GPT 6 Luna or GPT 5.6 Luna for task A.",
        "Do not use GPT 6 Luna for task A.",
        "The report says: use GPT 6 Luna.",
        "“Use GPT 6 Luna for task A”",
        "Use GPT 6 Luna for task A?",
        "Use GPT Luna for task A.",
        "Use GPT 6 Luna for task A. Confirm first.",
    ] {
        let grants = language::parse("turn", input, &catalog());
        assert!(!grants.is_empty(), "{input}");
        assert!(grants.iter().all(|g| g.direction.is_none()), "{input}");
    }
}

#[test]
fn precise_names_require_the_same_provider_and_current_verified_catalog() {
    let mut models = catalog();
    models[0].model = "gpt-luna".into();
    models[1].provider = "cursor".into();
    let route = language::parse("active", "Use Cursor GPT Luna", &models).remove(0);
    assert!(route.direction.is_none());
    models[1].model = "auto".into();
    assert!(
        language::parse("active", "Use auto", &models)[0]
            .direction
            .is_none()
    );
    assert!(
        language::parse("active", "Use Cursor auto", &models)[0]
            .direction
            .is_some()
    );
    let display = |o: &ModelOption| (o.provider == "cursor").then_some("GPT-6.3 Astra");
    let route = language::index("active", "GPT 6.3 Astra High", &models, display).remove(0);
    assert!(matches!(route.direction, Some(Directive::Single)));
    assert_eq!(route.inline_effort.as_deref(), Some("high"));
    assert!(language::matches_model(
        "GPT 6.3 Astra High",
        &route,
        &models[1]
    ));
    assert!(!language::matches_model(
        "GPT 6.3 Astra Medium",
        &route,
        &models[1]
    ));
    assert_eq!(
        language::current(&route, &language::names(&models, display)),
        [&models[1]]
    );
    for label in [None, Some("GPT 6.4 Astra"), Some("GPT 6.3 Astra")] {
        // Missing, renamed and overlapping labels all require a fresh choice.
        assert!(language::current(&route, &language::names(&models, |_| label)).is_empty());
    }
}
