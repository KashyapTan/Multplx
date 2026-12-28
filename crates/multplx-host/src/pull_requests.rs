//! Canonical, inert GitHub references. No network, filesystem, checkout or
//! provider session lookup. Never copy the original URL or its query string.
use regex::Regex;
use serde_json::Value;
use std::sync::LazyLock;

#[cfg(test)]
mod tests;

static REFERENCE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"(?-u)(?:(?i:https://)([a-zA-Z0-9.-]{1,253})/)?([a-zA-Z0-9][a-zA-Z0-9_-]{0,99})/([a-zA-Z0-9._-]{1,100})(/pull/|#)([1-9][0-9]{0,18})",
    )
    .unwrap()
});

fn valid_site(host: &str) -> bool {
    // Match GitHubSite, including registered Enterprise servers. The reader
    // alone can authorize a site. An arbitrary link never creates a site.
    host.contains('.')
        && matches!(url::Host::parse(host), Ok(url::Host::Domain(domain)) if domain == host)
        && host.split('.').all(|part| {
            // Foundation decodes IDNA labels before GitHubSite checks the
            // exact original origin. Keep those out of the host projection.
            !part.is_empty()
                && part.len() <= 63
                && !part.starts_with('-')
                && !part.starts_with("xn--")
                && !part.ends_with('-')
        })
        && !host.ends_with(".github.com")
        && host != "ghe.com"
        && (!host.ends_with(".ghe.com") || host.split('.').count() == 3)
}

fn starts_reference(prefix: &str) -> bool {
    fn boundary(text: &str) -> bool {
        text.chars()
            .next_back()
            .is_none_or(|c| c.is_whitespace() || "([<{\"'\u{60}*~“‘|".contains(c))
    }

    // Accept a delivery field such as pr=URL or pr_url=URL without treating
    // arbitrary query strings and redirect parameters as a second source.
    boundary(prefix)
        || prefix.strip_suffix(['=', ':']).is_some_and(|key| {
            ["pr", "pr_url", "pull_request", "pull_request_url"]
                .iter()
                .any(|label| {
                    key.split_at_checked(key.len().saturating_sub(label.len()))
                        .is_some_and(|(before, token)| {
                            token.eq_ignore_ascii_case(label) && boundary(before)
                        })
                })
        })
}

pub(crate) fn sensitive(value: &str) -> bool {
    crate::settings::sensitive(value)
        || crate::library::skills::sensitive(value)
        || ["ghu_", "gho_", "ghs_", "ghr_"]
            .iter()
            .any(|prefix| value.contains(prefix))
}

pub(crate) fn links(text: &str) -> impl Iterator<Item = (String, usize)> + '_ {
    let candidates = if text.contains('#') || text.contains("/pull/") {
        text
    } else {
        ""
    };
    REFERENCE
        .captures_iter(candidates)
        .filter_map(move |parts| {
            let span = parts.get(0)?;
            if !starts_reference(&text[..span.start()])
                || text[span.end()..].chars().next().is_some_and(|c| {
                    !c.is_whitespace() && !"/#?)]}>\"'\u{60}*~.,;:!?…”’|".contains(c)
                })
            {
                return None;
            }
            let host = match (parts.get(1), &parts[4]) {
                (Some(host), "/pull/") => host.as_str().to_ascii_lowercase(),
                (None, "#") => "github.com".to_owned(),
                _ => return None,
            };
            if !valid_site(&host)
                || matches!(&parts[3], "." | "..")
                || parts[5].parse::<i64>().is_err()
            {
                return None;
            }
            let repo = format!("{}/{}", &parts[2], &parts[3]).to_ascii_lowercase();
            let url = format!("https://{host}/{repo}/pull/{}", &parts[5]);
            if sensitive(&url) {
                return None;
            }
            Some((url, span.end()))
        })
}

/// The only tool-derived payload allowed through the provider boundary.
/// Activity labels, diagnostics and logs continue to omit arguments/results.
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct CreatedPull(String);

impl std::fmt::Debug for CreatedPull {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("CreatedPull(redacted)")
    }
}

impl CreatedPull {
    pub(crate) fn url(self) -> String {
        self.0
    }

    fn exact(value: &str) -> Option<Self> {
        let value = value.trim().trim_end_matches('/');
        let (url, end) = links(value).next()?;
        (value.len() == end && url.eq_ignore_ascii_case(value)).then_some(Self(url))
    }

    pub(crate) fn gh_create(command: &str) -> bool {
        static CREATE: LazyLock<Regex> = LazyLock::new(|| {
            Regex::new(r#"^(?:(?:/(?:[a-zA-Z0-9._-]+/)+)?(?:zsh|bash|sh) -l?c ['"]?)?(?:/(?:[a-zA-Z0-9._-]+/)+)?gh(?: (?:-R|--repo) [a-zA-Z0-9./_-]+)? pr create(?:\s|$|["'])"#).unwrap()
        });
        CREATE.is_match(command.trim_start())
    }

    pub(crate) fn command(output: &Value) -> Option<Self> {
        // gh pr create writes one URL to stdout. Accept only that shape.
        // Do not search command logs, error strings, or arbitrary JSON.
        let stdout = output.as_str().or_else(|| {
            let [block] = output.as_array()?.as_slice() else {
                return None;
            };
            if block["type"] == "text" {
                block["text"].as_str()
            } else if block["type"] == "content" && block["content"]["type"] == "text" {
                block["content"]["text"].as_str()
            } else {
                None
            }
        })?;
        if stdout.len() > 1024 {
            return None;
        }
        Self::exact(stdout)
    }

    pub(crate) fn integration(tool: &str, result: &Value) -> Option<Self> {
        if !matches!(
            tool.rsplit("__").next()?,
            "create_pull_request" | "github_create_pull_request" | "createPullRequest"
        ) || !matches!(result.get("isError"), None | Some(Value::Bool(false)))
        {
            return None;
        }
        fn fields(data: &Value) -> Option<CreatedPull> {
            let url = data["html_url"].as_str().or_else(|| data["url"].as_str())?;
            if url.len() > 1024 {
                return None;
            }
            if let Some(api) = url.strip_prefix("https://api.github.com/repos/") {
                let (repo, number) = api.split_once("/pulls/")?;
                return CreatedPull::exact(&format!("https://github.com/{repo}/pull/{number}"));
            }
            CreatedPull::exact(url)
        }
        if let Some(pull) = fields(&result["structuredContent"]).or_else(|| fields(result)) {
            return Some(pull);
        }
        let content = result.get("content").unwrap_or(result);
        if let Some(pull) = Self::command(content) {
            return Some(pull);
        }
        let text = if let Some(text) = content.as_str() {
            text
        } else {
            let [block] = content.as_array()?.as_slice() else {
                return None;
            };
            if block["type"] != "text" {
                return None;
            }
            block["text"].as_str()?
        };
        if text.len() > 16 * 1024 || !text.trim_start().starts_with('{') {
            return None;
        }
        fields(&serde_json::from_str::<Value>(text).ok()?)
    }
}
