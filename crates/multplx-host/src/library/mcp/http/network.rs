//! Enterprise settings come exclusively from the desktop host, never from a
//! project or a service. Loopback MCP always stays direct. Never log errors
//! from URL or certificate decoders, which can include sensitive input.
use std::{io::Read, path::Path};
use ureq::{
    Proxy, ProxyProtocol,
    tls::{Certificate, PemItem, TlsConfig, parse_pem},
};

const PROXY: &str = "Check the HTTPS proxy and NO_PROXY settings, then retry this connection.";
const TRUST: &str = "Check the enterprise CA bundle. Use a readable PEM certificate file or directory without private keys.";
type Lookup<'a> = dyn Fn(&str) -> Option<String> + 'a;

pub(super) fn settings(https: bool) -> Result<(Option<Proxy>, TlsConfig), String> {
    if !https || cfg!(any(test, feature = "host-fixtures")) {
        return Ok((None, TlsConfig::default()));
    }
    let get = crate::providers::driver::environment::network;
    Ok((proxy(&get)?, trust(&get)?))
}

fn proxy(get: &Lookup<'_>) -> Result<Option<Proxy>, String> {
    let Some(url) = [
        "HTTPS_PROXY",
        "https_proxy",
        "ALL_PROXY",
        "all_proxy",
        "HTTP_PROXY",
        "http_proxy",
    ]
    .into_iter()
    .find_map(get) else {
        return Ok(None);
    };
    let proxy = Proxy::new(&url).map_err(|_| PROXY)?;
    if !matches!(proxy.protocol(), ProxyProtocol::Http | ProxyProtocol::Https)
        || proxy.host().is_empty()
        || proxy.port() == 0
        || proxy.uri().query().is_some()
        || !matches!(proxy.uri().path(), "" | "/")
    {
        return Err(PROXY.into());
    }
    let mut builder = Proxy::builder(proxy.protocol())
        .host(proxy.host())
        .port(proxy.port());
    if let Some(user) = proxy.username() {
        builder = builder.username(user);
    }
    if let Some(password) = proxy.password() {
        builder = builder.password(password);
    }
    if let Some(list) = get("NO_PROXY").or_else(|| get("no_proxy")) {
        for entry in list.split(',').map(str::trim).filter(|s| !s.is_empty()) {
            builder = builder.no_proxy(entry);
        }
    }
    builder.build().map(Some).map_err(|_| PROXY.into())
}

fn trust(get: &Lookup<'_>) -> Result<TlsConfig, String> {
    let mut files = Vec::new();
    let explicit_file = get("SSL_CERT_FILE");
    let explicit_dir = get("SSL_CERT_DIR");
    let use_public = explicit_file.is_none() && explicit_dir.is_none();
    for path in [explicit_file, get("NODE_EXTRA_CA_CERTS")]
        .into_iter()
        .flatten()
    {
        files.push(std::path::PathBuf::from(path));
    }
    if let Some(list) = explicit_dir {
        for dir in std::env::split_paths(&list) {
            if !dir.is_absolute() {
                return Err(TRUST.into());
            }
            let entries = std::fs::read_dir(&dir).map_err(|_| TRUST)?;
            for (i, entry) in entries.enumerate() {
                if i >= 1024 {
                    return Err(TRUST.into());
                }
                let path = entry.map_err(|_| TRUST)?.path();
                if matches!(
                    path.extension().and_then(|p| p.to_str()),
                    Some("pem" | "crt" | "cer" | "0")
                ) {
                    files.push(path);
                }
            }
        }
        if files.is_empty() {
            return Err(TRUST.into());
        }
    }
    if files.is_empty() {
        return Ok(TlsConfig::default());
    }
    if files.len() > 1024 {
        return Err(TRUST.into());
    }
    let mut roots = Vec::<Certificate<'static>>::new();
    let mut total = 8 * 1024 * 1024_u64;
    let mut seen = std::collections::BTreeSet::new();
    for path in files {
        if !path.is_absolute() {
            return Err(TRUST.into());
        }
        let path = path.canonicalize().map_err(|_| TRUST)?;
        if seen.insert(path.clone()) {
            load(&path, &mut total, &mut roots)?;
        }
    }
    // NODE_EXTRA_CA_CERTS augments the default public trust store.
    // An explicit SSL_CERT_FILE or SSL_CERT_DIR defines the trust store.
    if use_public {
        roots.extend(
            webpki_root_certs::TLS_SERVER_ROOT_CERTS
                .iter()
                .map(|c| Certificate::from_der(c.as_ref())),
        );
    }
    Ok(TlsConfig::builder().root_certs(roots.into()).build())
}

fn load(path: &Path, total: &mut u64, roots: &mut Vec<Certificate<'static>>) -> Result<(), String> {
    let mut bytes = zeroize::Zeroizing::new(Vec::new());
    crate::library::discovery::open(path, false)
        .map_err(|_| TRUST)?
        .take(*total + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| TRUST)?;
    *total = total.checked_sub(bytes.len() as u64).ok_or(TRUST)?;
    let count = roots.len();
    for part in parse_pem(&bytes) {
        match part {
            Ok(PemItem::Certificate(cert)) if roots.len() < 4096 => roots.push(cert),
            _ => return Err(TRUST.into()),
        }
    }
    if roots.len() == count {
        return Err(TRUST.into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_desktop_proxy_settings_are_used_and_credentials_never_reach_errors() {
        let lookup = |key: &str| match key {
            "https_proxy" => Some("https://agent:private@localhost:8800".into()),
            "no_proxy" => Some("example.org, .example.net".into()),
            _ => None,
        };
        let p = proxy(&lookup).unwrap().unwrap();
        assert_eq!(p.port(), 8800);
        assert!(p.is_no_proxy(&"https://example.org/".parse().unwrap()));
        assert!(p.is_no_proxy(&"https://tool.example.net/".parse().unwrap()));
        assert!(!p.is_no_proxy(&"https://example.com/".parse().unwrap()));
        assert_eq!(
            proxy(&|_| Some("invalid proxy:private".into())).unwrap_err(),
            PROXY
        );
        assert!(settings(false).unwrap().0.is_none());
    }

    #[test]
    fn additional_ca_supplements_public_roots_but_explicit_store_replaces_them() {
        use base64::Engine;
        let roots = webpki_root_certs::TLS_SERVER_ROOT_CERTS;
        let d = tempfile::tempdir().unwrap();
        let path = d.path().join("fixture.pem");
        let cert = base64::engine::general_purpose::STANDARD.encode(&roots[0]);
        std::fs::write(
            &path,
            format!("-----BEGIN CERTIFICATE-----\n{cert}\n-----END CERTIFICATE-----\n"),
        )
        .unwrap();
        for (key, count) in [
            ("NODE_EXTRA_CA_CERTS", roots.len() + 1),
            ("SSL_CERT_FILE", 1),
            ("SSL_CERT_DIR", 1),
        ] {
            let config = trust(&|k| {
                (k == key).then(|| {
                    if k == "SSL_CERT_DIR" { d.path() } else { &path }
                        .to_str()
                        .unwrap()
                        .to_owned()
                })
            })
            .unwrap();
            let ureq::tls::RootCerts::Specific(certs) = config.root_certs() else {
                panic!("missing CA");
            };
            assert_eq!(certs.len(), count);
            assert_eq!(certs[0].der(), roots[0].as_ref());
        }
    }

    #[test]
    fn malformed_certificate_inputs_fail_closed_without_exposing_paths() {
        let d = tempfile::tempdir().unwrap();
        let path = d.path().join("private.pem");
        std::fs::write(&path, "invalid").unwrap();
        for key in ["SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS", "SSL_CERT_DIR"] {
            assert_eq!(
                trust(&|k| (k == key).then(|| {
                    if k == "SSL_CERT_DIR" { d.path() } else { &path }
                        .to_str()
                        .unwrap()
                        .to_owned()
                }))
                .err()
                .as_deref(),
                Some(TRUST)
            );
        }
    }
}
