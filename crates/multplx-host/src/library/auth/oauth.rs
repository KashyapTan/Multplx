//! Narrow MCP OAuth profile. All authority (including discovery, registration,
//! browser and revocation) stays on the explicitly approved HTTPS origin.
//! No redirects, implicit grant, confidential clients or offline credentials.
use super::*;
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use serde::{Deserialize, de::DeserializeOwned};
use sha2::{Digest, Sha256};
use url::{Url, form_urlencoded};
use zeroize::{Zeroize, Zeroizing};

type Outcome<T> = Result<T, &'static str>;
const CHALLENGE: &str = "The service sent invalid or conflicting sign-in details. Check that it sends one Bearer challenge, then disable and re-enable the server.";
const SCOPE: &str = "The service requested unsupported permissions. Review its access settings.";
const CLIENT: &str =
    "Provide a public desktop client ID registered for this service’s loopback callback.";
const REFUSED: &str = "The service declined sign-in. Check its desktop client settings and retry.";

#[derive(Clone, Default)]
pub(super) struct Challenge {
    metadata: Option<String>,
    scopes: Option<Vec<String>>,
    invalid: bool,
}

impl Challenge {
    // One Bearer challenge only. Commas inside a quoted realm or error
    // description must not split the parameter list or introduce a scope.
    pub(super) fn parse(header: Option<&str>) -> Self {
        let Some(header) = header else {
            return Self::default();
        };
        Self::bearer(header).unwrap_or_else(Self::invalid)
    }

    pub(super) fn for_rejection(header: Option<&str>, credential: &str) -> Self {
        let parsed = Self::parse(header);
        // Check the quoted-pair decoded hints too. A slash in a reflected
        // bearer can be escaped on the wire and reappear in the consent UI.
        if header
            .into_iter()
            .chain(parsed.metadata.as_deref())
            .chain(parsed.scopes.iter().flatten().map(String::as_str))
            .any(|value| value.contains(credential))
        {
            return Self::invalid();
        }
        parsed
    }

    fn invalid() -> Self {
        Self {
            invalid: true,
            ..Self::default()
        }
    }

    fn bearer(header: &str) -> Option<Self> {
        if header.len() > 4096
            || !header
                .bytes()
                .all(|c| c == b'\t' || (32..=126).contains(&c))
        {
            return None;
        }
        let header = header.trim();
        let (scheme, mut params) = header.split_once(' ').unwrap_or((header, ""));
        if !scheme.eq_ignore_ascii_case("Bearer") || params.is_empty() {
            return None;
        }
        let mut result = Self::default();
        let mut seen = std::collections::BTreeSet::new();
        while !params.is_empty() {
            let (key, raw) = params.split_once('=')?;
            // Parameter names use HTTP token syntax. In particular, a second
            // "Bearer scope" cannot masquerade as an unknown extension.
            let key = http::HeaderName::from_bytes(key.trim().as_bytes()).ok()?;
            if !seen.insert(key.as_str().to_owned()) {
                return None;
            }
            let raw = raw.trim_start();
            let (value, rest) = if let Some(quoted) = raw.strip_prefix('"') {
                let mut chars = quoted.chars();
                let mut value = String::new();
                loop {
                    match chars.next()? {
                        '"' => break,
                        // RFC 9110 §5.6.4. The field was already limited to
                        // visible ASCII, horizontal tabs and spaces above.
                        '\\' => value.push(chars.next()?),
                        c => value.push(c),
                    }
                }
                (value, chars.as_str().trim_start())
            } else {
                // RFC 9110 §11.2 allows a single token without quotes.
                // Validate its syntax without lowercasing case-sensitive scopes.
                let end = raw.find(',').unwrap_or(raw.len());
                let token = raw[..end].trim();
                http::HeaderName::from_bytes(token.as_bytes()).ok()?;
                (token.to_owned(), &raw[end..])
            };
            match key.as_str() {
                "resource_metadata" => result.metadata = Some(value),
                "scope" => result.scopes = Some(value.split(' ').map(String::from).collect()),
                _ => (),
            }
            if rest.is_empty() {
                break;
            }
            params = rest.strip_prefix(',')?.trim_start();
        }
        Some(result)
    }
}

fn scopes_valid(scopes: &[String]) -> bool {
    scopes.len() <= 32
        && scopes.iter().all(|s| {
            !s.is_empty()
                && s.len() <= 80
                && s != "offline_access"
                && s.split([':', '/'])
                    .all(|part| part.is_empty() || multplx_core::mcp::visible(part))
                && s.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"-_./:".contains(&b))
        })
}

#[derive(Deserialize)]
struct Resource {
    resource: String,
    authorization_servers: Vec<String>,
    scopes_supported: Option<Vec<String>>,
}

#[derive(Deserialize)]
struct Issuer {
    issuer: String,
    authorization_endpoint: String,
    token_endpoint: String,
    registration_endpoint: Option<String>,
    revocation_endpoint: Option<String>,
    code_challenge_methods_supported: Vec<String>,
    response_types_supported: Vec<String>,
    token_endpoint_auth_methods_supported: Option<Vec<String>>,
    #[serde(default)]
    authorization_response_iss_parameter_supported: bool,
}

#[derive(Clone)]
pub(super) struct Metadata {
    pub(super) issuer: String,
    pub(super) scopes: Vec<String>,
    pub(super) registration: Option<String>,
    authorization: Url,
    token: String,
    revoke: Option<String>,
    require_issuer: bool,
}

pub(super) struct Grant {
    pub(super) generation: u64,
    pub(super) access: String,
    pub(super) expires: Instant,
    client: String,
    revoke: Option<String>,
}

impl Drop for Grant {
    fn drop(&mut self) {
        self.access.zeroize();
    }
}

pub(super) trait Http {
    fn get(&self, url: &str) -> Outcome<Option<Vec<u8>>>;
    fn post(&self, url: &str, content_type: &str, body: &str) -> Outcome<Vec<u8>>;
}

fn read(mut response: http::Response<ureq::Body>) -> Outcome<Vec<u8>> {
    if !response.status().is_success() {
        return Err(REFUSED);
    }
    response
        .body_mut()
        .with_config()
        .limit(64 * 1024)
        .read_to_vec()
        .map_err(|_| FAILED)
}

// A broken proxy or CA must not prevent local cancellation or disconnect.
impl Http for Result<ureq::Agent, String> {
    fn get(&self, url: &str) -> Outcome<Option<Vec<u8>>> {
        Http::get(self.as_ref().map_err(|_| FAILED)?, url)
    }
    fn post(&self, url: &str, content_type: &str, body: &str) -> Outcome<Vec<u8>> {
        Http::post(self.as_ref().map_err(|_| FAILED)?, url, content_type, body)
    }
}
impl Http for ureq::Agent {
    fn get(&self, url: &str) -> Outcome<Option<Vec<u8>>> {
        let response = self
            .get(url)
            .header("accept", "application/json")
            .call()
            .map_err(|_| FAILED)?;
        match response.status().as_u16() {
            404 | 410 => Ok(None),
            _ => read(response).map(Some),
        }
    }
    fn post(&self, url: &str, content_type: &str, body: &str) -> Outcome<Vec<u8>> {
        read(
            self.post(url)
                .header("content-type", content_type)
                .header("accept", "application/json")
                .config()
                .timeout_global(Some(Duration::from_secs(8)))
                .build()
                .send(body)
                .map_err(|_| FAILED)?,
        )
    }
}

fn same_site(origin: &str, raw: &str) -> Outcome<Url> {
    let url = Url::parse(raw).map_err(|_| UNSUPPORTED)?;
    if url.scheme() != "https"
        || url.origin().ascii_serialization() != origin
        || !multplx_core::mcp::endpoint(raw)
        || raw.len() > 512
        || (url.as_str() != raw && origin != raw)
        || !url
            .path()
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"/-._~".contains(&c))
    {
        return Err(UNSUPPORTED);
    }
    Ok(url)
}

fn metadata<T: DeserializeOwned>(
    http: &impl Http,
    urls: Vec<String>,
    active: &impl Fn() -> bool,
) -> Outcome<T> {
    for url in urls {
        if !active() {
            return Err(CHANGED);
        }
        if let Some(bytes) = http.get(&url)? {
            return serde_json::from_slice(&bytes).map_err(|_| UNSUPPORTED);
        }
    }
    Err(UNSUPPORTED)
}

pub(super) fn discover(
    http: &impl Http,
    resource: &str,
    challenge: &Challenge,
    active: impl Fn() -> bool,
) -> Outcome<Metadata> {
    if challenge.invalid {
        return Err(CHALLENGE);
    }
    let origin = Url::parse(resource)
        .map_err(|_| UNSUPPORTED)?
        .origin()
        .ascii_serialization();
    let endpoint = same_site(&origin, resource)?;
    let mut urls = vec![];
    if let Some(url) = &challenge.metadata {
        same_site(&origin, url)?;
        urls.push(url.clone());
    } else {
        let base = format!("{origin}/.well-known/oauth-protected-resource");
        if endpoint.path() != "/" {
            urls.push(format!("{base}{}", endpoint.path()));
        }
        urls.push(base);
    }
    let protected: Resource = metadata(http, urls, &active)?;
    let [issuer] = protected.authorization_servers.as_slice() else {
        return Err(UNSUPPORTED);
    };
    if protected.resource != resource {
        return Err(UNSUPPORTED);
    }
    let mut scopes = challenge
        .scopes
        .clone()
        .or(protected.scopes_supported)
        .unwrap_or_default();
    if !scopes_valid(&scopes) {
        return Err(SCOPE);
    }
    scopes.sort();
    scopes.dedup();
    let issuer_url = same_site(&origin, issuer)?;
    let path = issuer_url.path().trim_end_matches('/');
    let mut urls = vec![
        format!("{origin}/.well-known/oauth-authorization-server{path}"),
        format!("{origin}/.well-known/openid-configuration{path}"),
    ];
    if !path.is_empty() {
        urls.push(format!("{origin}{path}/.well-known/openid-configuration"));
    }
    let config: Issuer = metadata(http, urls, &active)?;
    if &config.issuer != issuer
        || !config
            .code_challenge_methods_supported
            .iter()
            .any(|v| v == "S256")
        || !config.response_types_supported.iter().any(|v| v == "code")
        || config
            .token_endpoint_auth_methods_supported
            .is_some_and(|methods| !methods.iter().any(|v| v == "none"))
    {
        return Err(UNSUPPORTED);
    }
    for raw in [
        Some(&config.token_endpoint),
        config.registration_endpoint.as_ref(),
        config.revocation_endpoint.as_ref(),
    ]
    .into_iter()
    .flatten()
    {
        same_site(&origin, raw)?;
    }
    Ok(Metadata {
        issuer: config.issuer,
        scopes,
        authorization: same_site(&origin, &config.authorization_endpoint)?,
        registration: config.registration_endpoint,
        token: config.token_endpoint,
        revoke: config.revocation_endpoint,
        require_issuer: config.authorization_response_iss_parameter_supported,
    })
}

#[derive(Deserialize)]
struct Registration {
    client_id: String,
    client_secret: Option<String>,
    token_endpoint_auth_method: String,
    redirect_uris: Vec<String>,
}
fn client_id(
    http: &impl Http,
    config: &Metadata,
    client: Option<String>,
    redirect: &str,
) -> Outcome<String> {
    let id = if let Some(id) = client {
        id
    } else {
        let body = json!({"client_name":"Multplx","redirect_uris":[redirect],"token_endpoint_auth_method":"none",
            "grant_types":["authorization_code"],"response_types":["code"]});
        let response = http.post(
            config.registration.as_deref().ok_or(CLIENT)?,
            "application/json",
            &body.to_string(),
        )?;
        let reg: Registration = serde_json::from_slice(&response).map_err(|_| CLIENT)?;
        if reg.client_secret.is_some()
            || reg.token_endpoint_auth_method != "none"
            || reg.redirect_uris != [redirect]
        {
            return Err(CLIENT);
        }
        reg.client_id
    };
    if !multplx_core::mcp::visible(&id) {
        return Err(CLIENT);
    }
    Ok(id)
}

pub(super) fn challenge(verifier: &str) -> String {
    URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()))
}

#[derive(Deserialize)]
struct Token {
    access_token: String,
    token_type: String,
    expires_in: Option<u64>,
    scope: Option<String>,
    resource: Option<String>,
}

fn form(http: &impl Http, url: &str, pairs: &[(&str, &str)]) -> Outcome<Vec<u8>> {
    let body = Zeroizing::new(
        form_urlencoded::Serializer::new(String::new())
            .extend_pairs(pairs)
            .finish(),
    );
    http.post(url, "application/x-www-form-urlencoded", &body)
}

struct Exchange<'a> {
    resource: &'a str,
    redirect: &'a str,
    client: &'a str,
    verifier: &'a str,
}
impl Exchange<'_> {
    fn url(&self, config: &Metadata, state: &str) -> Url {
        let mut url = config.authorization.clone();
        url.query_pairs_mut().extend_pairs(&[
            ("response_type", "code"),
            ("client_id", self.client),
            ("redirect_uri", self.redirect),
            ("resource", self.resource),
            ("state", state),
            ("code_challenge", &challenge(self.verifier)),
            ("code_challenge_method", "S256"),
        ]);
        if !config.scopes.is_empty() {
            url.query_pairs_mut()
                .append_pair("scope", &config.scopes.join(" "));
        }
        url
    }

    fn exchange(&self, http: &impl Http, config: &Metadata, code: &str) -> Outcome<Grant> {
        let now = Instant::now();
        let bytes = form(
            http,
            &config.token,
            &[
                ("grant_type", "authorization_code"),
                ("code", code),
                ("client_id", self.client),
                ("redirect_uri", self.redirect),
                ("resource", self.resource),
                ("code_verifier", self.verifier),
            ],
        )?;
        let bytes = Zeroizing::new(bytes);
        let token: Token = serde_json::from_slice(&bytes).map_err(|_| REFUSED)?;
        if !token.token_type.eq_ignore_ascii_case("bearer")
            || token.access_token.is_empty()
            || token.access_token.len() > 8192
            || !token
                .access_token
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"-._~+/=".contains(&b))
            || token.resource.is_some_and(|s| s != self.resource)
            || token.expires_in == Some(0)
        {
            return Err(REFUSED);
        }
        if let Some(scopes) = token.scope
            && scopes
                .split(' ')
                .any(|s| !config.scopes.iter().any(|scope| s == scope))
        {
            return Err(SCOPE);
        }
        let expires = now + Duration::from_secs(token.expires_in.unwrap_or(3600).min(86400));
        if expires <= Instant::now() {
            return Err(REFUSED);
        }
        use std::sync::atomic::{AtomicU64, Ordering};
        static NEXT: AtomicU64 = AtomicU64::new(1);
        Ok(Grant {
            generation: NEXT.fetch_add(1, Ordering::Relaxed),
            access: token.access_token,
            expires,
            client: self.client.into(),
            revoke: config.revoke.clone(),
        })
    }
}

pub(super) fn revoke(http: &impl Http, grant: &Grant) -> bool {
    grant.revoke.as_ref().is_some_and(|url| {
        form(
            http,
            url,
            &[
                ("token", &grant.access),
                ("token_type_hint", "access_token"),
                ("client_id", &grant.client),
            ],
        )
        .is_ok()
    })
}

pub(super) fn authorize(
    job: &Job,
    http: &impl Http,
    config: &Metadata,
    client: Option<String>,
) -> Outcome<Phase> {
    let active = || job.pending(&mut sessions()).is_ok();
    if !job.key.current() || !active() {
        return Err(CHANGED);
    }
    let listener = callback::Listener::open()?;
    let redirect = listener.redirect();
    let client = client_id(http, config, client, &redirect)?;
    let verifier = Zeroizing::new(disk::nonce().map_err(|_| FAILED)?);
    let state = disk::nonce().map_err(|_| FAILED)?;
    let request = Exchange {
        resource: &job.key.url,
        redirect: &redirect,
        client: &client,
        verifier: &verifier,
    };
    job.publish(Phase::Browser(Some(request.url(config, &state).into())))?;
    let code =
        Zeroizing::new(listener.wait(&state, &config.issuer, config.require_issuer, active)?);
    if !job.key.current() || !active() {
        return Err(CHANGED);
    }
    let grant = request.exchange(http, config, &code)?;
    if !job.key.current() {
        return Err(CHANGED);
    }
    Ok(Phase::Issued(grant))
}

#[cfg(test)]
mod tests;
