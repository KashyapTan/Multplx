//! A scripted author for the signed app and private host fixtures. All
//! revisions and receipts come from the same tool available to real agents.
use serde_json::{Value, json};

// Only show the count returned by the host. Reopening the widget reads that
// same document. A changed step makes a successful code swap observable.
const COUNTER: &str = r#"<style>
html { color-scheme: light dark; }
body { display:grid; place-items:center; height:100vh; margin:0; }
button { font:600 clamp(12px, 6vw, 18px) Montserrat, system-ui; border:1px solid;
    background:transparent; color:inherit; border-radius:32px; padding:clamp(4px, 6vh, 18px); }
button:hover { background:color-mix(in srgb, currentColor 10%, transparent); }
</style><button disabled></button><script>
multplx.initialize(async () => {
    const step = 1;
    const button = document.querySelector('button');
    let state = await multplx.storage.read();
    function render() {
        button.textContent = 'Orbit ' + (state.value?.orbit_count ?? 0) + ' plus ' + step;
    }
    multplx.on("ready", () => { button.disabled = false; });
    button.addEventListener('click', async () => {
        button.disabled = true;
        const orbit_count = (state.value?.orbit_count ?? 0) + step;
        state = await multplx.storage.write(state.revision, {orbit_count});
        render();
        button.disabled = false;
    });
    render();
});
</script>"#;

// A second document gives the mixed-board test an independent storage
// principal. The same control adapts to the compact and expanded viewports.
const STARS: &str = r#"<style>
body { display:grid; margin:0; height:100vh; place-items:center; }
button { color:inherit; background:transparent; border:0; border-radius:20px;
    font:600 clamp(12px, 5vw, 20px) Montserrat, system-ui; padding:0; }
svg { display:block; width:min(80vw, 420px); height:clamp(12px, 50vh, 200px); }
@media (min-width:480px) { button { display:flex; align-items:center; gap:12px; } svg { width:48vw; } }
</style><button disabled>
<svg viewBox="0 0 200 80" aria-hidden="true">
<path d="M14 60L52 19L94 44L139 28L185 54" stroke="currentColor" opacity=".35" fill="none"/>
<g fill="currentColor"><circle cx="14" cy="60" r="3"/><circle cx="52" cy="19" r="5"/>
<circle cx="94" cy="44" r="3"/><circle cx="139" cy="28" r="4"/><circle cx="185" cy="54" r="3"/></g>
</svg><span></span></button><script>
multplx.initialize(async ({surface}) => {
    const button = document.querySelector('button');
    let state = await multplx.storage.read();
    function render() {
        const count = state.value?.stars ?? 0;
        document.querySelector('span').textContent = 'Stars logged · ' + count;
        button.setAttribute('aria-label', 'Log star ' + (count + 1) + ' on ' + surface);
        document.querySelectorAll('circle').forEach((dot, index) => {
            dot.style.opacity = index < count ? '1' : '.35';
        });
    }
    multplx.on('ready', () => { button.disabled = false; });
    button.onclick = async () => {
        button.disabled = true;
        state = await multplx.storage.write(state.revision, {stars:(state.value?.stars ?? 0) + 1});
        render();
        button.disabled = false;
    };
    render();
});
</script>"#;

pub(super) fn run(
    text: &str,
    rpc: &mut impl FnMut(&str, Value) -> (bool, Value),
) -> Option<String> {
    let (key, reply) = match text {
        "Create an orbit counter." => ("create", "Staged orbit counter"),
        "Update the orbit counter." => ("update", "Staged improved counter"),
        "Break the orbit counter." => ("break", "Staged broken counter"),
        "Break the orbit counter on first use." => ("live", "Staged live failure"),
        "Create a star log." => ("stars", "Staged star log"),
        "Give the orbit counter draft access." => ("draft", "Requested draft access"),
        _ => return None,
    };
    let (id, name) = if key == "stars" {
        ("star-log", "Star log")
    } else {
        ("orbit-counter", "Orbit counter")
    };
    let mut application = |action: &str, operation: &str, arguments: Value| {
        let request = json!({"action":action,"operation":operation,"arguments":arguments});
        let (ok, item) = rpc("mx_application", json!({"request":request.to_string()}));
        assert!(ok && item["id"] == id, "{operation} failed");
        item
    };
    let revision = if matches!(key, "create" | "stars") {
        0
    } else {
        let item = application("inspect", "widget_status", json!({"id":id}));
        item["revision"].as_u64().unwrap()
    };
    let html = match key {
        "break" => {
            "<script>multplx.initialize(() => { throw new Error('Broken counter'); });</script>"
                .into()
        }
        "live" => "<p>Ready</p><script>multplx.initialize(({preview}) => { if (!preview) throw new Error('Live only'); });</script>".into(),
        "stars" => STARS.into(),
        "update" => COUNTER.replace("step = 1", "step = 2"),
        _ => COUNTER.to_owned(),
    };
    let mut surfaces = vec!["widget", "expanded", "window"];
    if key == "stars" {
        surfaces.extend(["chat", "composer", "inspector"]);
    }
    let mut permissions = vec!["storage"];
    if key == "draft" {
        permissions.push("agent.draft");
    }
    let item = application(
        "invoke",
        "widget_stage",
        json!({
            "request_id":format!("orbit-{key}-{revision}"),"expected_revision":revision,
            "manifest":{"id":id,"name":name,"sdkVersion":1,
                "surfaces":surfaces,"permissions":permissions},
            "html":html
        }),
    );
    assert_eq!(
        item["state"],
        if key == "draft" { "pending" } else { "staging" }
    );
    assert!(item["candidate"]["version"].is_u64());
    Some(reply.into())
}
