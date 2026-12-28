use super::*;
use serde_json::json;

#[test]
fn public_links_are_normalized_and_inert() {
    let text = "Review [42](https://GitHub.com/Example/Project/pull/42/files?token=PRIVATE#diff-a)
        and \u{60}Example/Project#17\u{60}. <https://acme.ghe.com/Org/.github/pull/3>
        https://git.example.test/team_1/my-repo/pull/31#discussion_r1";
    let rows: Vec<_> = links(text).map(|(link, _)| link).collect();
    assert_eq!(
        rows,
        [
            "https://github.com/example/project/pull/42",
            "https://github.com/example/project/pull/17",
            "https://acme.ghe.com/org/.github/pull/3",
            "https://git.example.test/team_1/my-repo/pull/31",
        ]
    );
    for token in [
        "pr=https://github.com/org/repo/pull/19",
        "Merged PR_URL=https://github.com/org/repo/pull/19",
        "PR:https://github.com/org/repo/pull/19",
        "|https://github.com/org/repo/pull/19|",
        "|pull_request_url=Org/Repo#19|",
    ] {
        assert_eq!(
            links(token).next().unwrap().0,
            "https://github.com/org/repo/pull/19"
        );
    }
    for invalid in [
        "ghp_credentials/org#5",
        "https://ghp_token@github.com/org/project/pull/41",
        "https://user:password@github.com/org/project/pull/41",
        "https://github.com:443/org/project/pull/41",
        "http://github.com/org/project/pull/41",
        "https://github.com/org/../pull/4",
        "https://github.com/org/project/issues/9",
        "https://github.com/ghp_value/project/pull/14",
        "https://github.com/org%2Fproject/pull/41",
        "https://.example.org/org/project/pull/41",
        "https://api.github.com/org/project/pull/41",
        "https://127.0.0.1/org/project/pull/41",
        "https://xn--bcher-kva.example/org/project/pull/41",
        "https://github.com/org/ghu_fixture/pull/41",
        "https://redirect.test/?target=https://github.com/org/project/pull/41",
        "https://redirect.test/?pr=https://github.com/org/project/pull/41",
        "api_key=https://github.com/org/project/pull/41",
        "https://github.com/org/project/pull/41x",
        "https://github.com/org/project/pull/41-branch",
        "https://github.com/org/project/pull/041",
        "/tmp/owner/name#3",
        "x/owner/name#3",
        "name/repo#0",
        "name/repo#9223372036854775808",
        "See PR #3",
    ] {
        assert!(links(invalid).next().is_none(), "{invalid}");
    }
}

#[test]
fn creation_recognizes_only_gh_and_one_canonical_url_or_named_result_field() {
    for command in [
        "gh pr create --fill",
        "/bin/zsh -lc 'gh pr create -B main -H topic --title PRIVATE'",
        "/usr/bin/bash -c '/opt/homebrew/bin/gh -R ORG/repo pr create --fill'",
    ] {
        assert!(CreatedPull::gh_create(command), "{command}");
    }
    for other in [
        "gh pr view",
        "cat PRIVATE",
        "echo gh pr create",
        "/tmp/notgh pr create",
        "git pr create",
    ] {
        assert!(!CreatedPull::gh_create(other), "{other}");
    }
    let url = "https://github.com/org/project/pull/19";
    for output in [
        json!(format!("{url}\n")),
        json!([{"type":"text", "text":url}]),
        json!([{"type":"content", "content":{"type":"text","text":url}}]),
    ] {
        let created = CreatedPull::command(&output).unwrap();
        assert!(!format!("{created:?}").contains("org"));
        assert_eq!(created.url(), url);
    }
    for other in [
        json!(format!("PRIVATE {url}")),
        json!(format!("{url}?token=PRIVATE")),
        json!(format!("{url}\n{url}")),
        json!({"body":url}),
        json!([{"type":"text","text":"PRIVATE"},{"type":"text","text":url}]),
    ] {
        assert!(CreatedPull::command(&other).is_none());
    }
    for tool in [
        "create_pull_request",
        "mcp__github__create_pull_request",
        "github_create_pull_request",
    ] {
        for result in [
            json!({"structuredContent":{"html_url":url,"body":"PRIVATE"}}),
            json!({"content":[{"type":"text","text":json!({"url":url,"description":"PRIVATE"}).to_string()}]}),
            json!({"url":url}),
            json!({"url":"https://api.github.com/repos/org/project/pulls/19"}),
        ] {
            assert_eq!(CreatedPull::integration(tool, &result).unwrap().url(), url);
        }
    }
    for (tool, result) in [
        ("lookup", json!({"html_url":url})),
        ("create_pull_request", json!({"body":url})),
        ("create_pull_request", json!({"url":url, "isError":true})),
        (
            "create_pull_request",
            json!({"url":"https://user:secret@github.com/org/project/pull/19"}),
        ),
    ] {
        assert!(CreatedPull::integration(tool, &result).is_none());
    }
}
