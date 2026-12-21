//! Distinguish literal credentials from documentation and runtime references.
//! Never expand, evaluate, look up or log matching values.
use regex::Regex;
use serde_json::Value;
use std::sync::LazyLock;

static CREDENTIAL: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)PRIVATE KEY-----|\bsk-[A-Za-z0-9_-]{12,}|ghp_|github_pat_|xox[bp]-|AKIA[0-9A-Z]{12}|eyJ[A-Za-z0-9_-]{8,}\.|://[^/\s:@]+:[^/\s@]+@").unwrap()
});
// A credential can be assigned with a separator or passed as the next
// command argument. Match complete flag names, not paths or flag suffixes.
static ASSIGN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r#"(?ix)
        (?: (?: secret | token | password | passwd | api[_-]?key | authorization | access[_-]?key | private[_-]?key | client[_-]?secret | cookie )
             ["']? [\t\ ]* [:=] [\t\ ]*
          | (?: ^ | [\s"'\x60(\[,] ) -{1,2} (?: [a-z0-9]+ [_-] )*
            (?: secret | clientsecret | (?: api | access | auth | refresh )? token | password | passwd
              | api[_-]?key | authorization | access[_-]?key | private[_-]?key | cookie )
            ["']? (?: [\t\ ]+ (?: [:=] [\t\ ]* )? | , [\t\ ]* )
          | \bbearer [\t\ ]+ )
        "#,
    )
    .unwrap()
});
static PLACEHOLDER: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"(?ix)^
       (?:  \$ (?: \{(?:env:)?[\w.]+\} | [\w.]+ )
          | < [\w.\ -]+ > | \{\{ \s*[\w.-]+ \s*\}\}
          | (?:your|replace|insert|example|placeholder|dummy)[_-](?:api[_-]?)?(?:key|password|token|secret|value|me)(?:[_-]here)?
          | (?:example|placeholder|changeme|redacted|x{3,}|\*{3,}|\.\.\.)
          | (?:process\.env\.|env\.)\w+
          | \$\(security\s+find-(?:generic|internet)-password(?:\s+(?:-[asw]|["']?[\w.@/-]+["']?))+\)
          | (?:keyring\.)?get_password\(\s*["'][\w.-]+["']\s*,\s*["'][\w.-]+["']\s*\)
          | (?:os\.getenv|os\.environ\.get|os\.environ) [(\[] ["'][\w]+["'] [)\]]
          | \$\(cat\s+["']?(?:/|~/|\$)[\w./{}$-]+["']?\)
       ) (?:(?P<quote>["']) (?:$|[\s,;}\)\x60]|\]$) | (?:$|[\s,;}\)\x60]))
       "#).unwrap()
});

// Permit file and configuration lookups only in non-inline resources.
// Constrain the whole RHS so an embedded literal fallback is still rejected.
static LOOKUP: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r#"(?x)^
       (?:
           (?:\w+\.)*\w+(?:\[\s*["'][\w.-]+["']\s*\])+
         | (?:\w+\.)*\w+\.get\(\s*["'][\w.-]+["']\s*\)
         | (?:(?:\w+\.)*\w+\(\s*(?:["'](?:/|~/|\.\.?/)[\w\ ./@-]+["']|[\w.]+)\s*\)|[\w.]+)
             \.(?:read_text|read|readline)\(\s*(?:encoding\s*=\s*["'][\w-]+["'])?\s*\)
       )(?:\.(?:strip|trim)\(\))? \s* [,;]? \s* (?:\#.*)? $
    "#,
    )
    .unwrap()
});

pub(crate) fn sensitive(text: &str) -> bool {
    check(text, false)
}

pub(super) fn check(text: &str, helper: bool) -> bool {
    // Preserve the conservative prefix rule on any text delivered to a
    // provider. A short label in private legacy metadata is display-only.
    text.to_ascii_lowercase()
        .split(|c: char| !c.is_ascii_alphanumeric() && c != '-')
        .any(|word| word.starts_with("sk-"))
        || credential_or_assignment(text, helper)
}

pub(crate) fn private_header(text: &str) -> bool {
    credential_or_assignment(text, false)
}

fn credential_or_assignment(text: &str, helper: bool) -> bool {
    CREDENTIAL.is_match(text)
        || text.lines().any(|line| {
            ASSIGN.find_iter(line).any(|hit| {
                let rest = &line[hit.end()..];
                if rest.is_empty() {
                    // An empty .env slot is fine. A YAML block can put the
                    // actual credential on the next line.
                    return hit.as_str().contains(':');
                }
                if helper
                    && (LOOKUP.is_match(rest)
                        || matches!(
                            rest.trim_end_matches(['"', '\'', ';', ')']),
                            r"\n" | r"\r\n"
                        ))
                {
                    return false;
                }
                let opening = rest.get(..1).filter(|s| matches!(*s, "\"" | "'"));
                let value = opening.map_or(rest, |_| &rest[1..]);
                let value = if value
                    .get(..7)
                    .is_some_and(|s| s.eq_ignore_ascii_case("bearer "))
                {
                    value[7..].trim_start()
                } else {
                    value
                };
                // A quoted reference must fill the argument. Reject literal
                // suffixes both inside the quotes and immediately after them.
                !matches!(value.trim(), "\"" | "'")
                    && PLACEHOLDER.captures(value).is_none_or(|reference| {
                        opening.is_some() && opening != reference.name("quote").map(|m| m.as_str())
                    })
            })
        })
}

pub(crate) fn private_file(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    let name = lower.as_str();
    let template =
        name.ends_with(".example") || name.ends_with(".template") || name.ends_with(".sample");
    (!template
        && (name == ".env"
            || name.starts_with(".env.")
            || name.ends_with(".env")
            || (matches!(
                name.rsplit('.').next(),
                Some("json" | "ini" | "yaml" | "yml" | "toml" | "txt" | "config")
            ) || !name.contains('.'))
                && matches!(
                    name.split('.').next(),
                    Some(
                        "credentials"
                            | "credential"
                            | "secret"
                            | "secrets"
                            | "auth"
                            | "id_rsa"
                            | "id_ed25519"
                            | "id_ecdsa"
                            | "id_dsa"
                    )
                )))
        || matches!(
            name.rsplit('.').next(),
            Some("pem" | "key" | "p12" | "pfx" | "jks" | "keystore" | "kdbx")
        )
}

/// Reject credential-bearing arguments before rendering a permission prompt.
pub(crate) fn sensitive_arguments(value: &Value) -> bool {
    match value {
        Value::Object(fields) => fields.iter().any(|(key, value)| {
            let key = key.to_ascii_lowercase().replace(['_', '-'], "");
            matches!(
                key.as_str(),
                "apikey"
                    | "password"
                    | "secret"
                    | "clientsecret"
                    | "authorization"
                    | "token"
                    | "accesstoken"
                    | "refreshtoken"
                    | "cookie"
                    | "privatekey"
            ) || sensitive_arguments(value)
        }),
        Value::Array(items) => items.iter().any(sensitive_arguments),
        Value::String(text) => {
            crate::settings::sensitive(text) || sensitive(text) || text.contains("PRIVATE KEY-----")
        }
        _ => false,
    }
}
