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
        "Create a shared star log." => ("shared", "Staged shared star log"),
        "Give the orbit counter draft access." => ("draft", "Staged orbit draft"),
        _ => return None,
    };
    let (id, name) = if key == "shared" {
        ("shared-star-log", "Shared star log")
    } else if key == "stars" {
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
    let revision = if matches!(key, "create" | "stars" | "shared") {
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
        "shared" => SHARED_STARS.into(),
        "draft" => DRAFT.into(),
        "update" => COUNTER.replace("step = 1", "step = 2"),
        _ => COUNTER.to_owned(),
    };
    let mut surfaces = vec!["widget", "expanded", "window"];
    if matches!(key, "stars" | "shared") {
        surfaces.extend(["chat", "composer", "inspector"]);
    }
    // The draft release must still read the counter without declaring storage.
    let permission = if key == "draft" {
        "agent.draft"
    } else {
        "storage"
    };
    let item = application(
        "invoke",
        "widget_stage",
        json!({
            "request_id":format!("orbit-{key}-{revision}"),"expected_revision":revision,
            "manifest":{"id":id,"name":name,"sdkVersion":1,
                "surfaces":surfaces,"permissions":[permission]},
            "html":html
        }),
    );
    assert_eq!(item["state"], "staging");
    assert!(item["candidate"]["version"].is_u64());
    Some(reply.into())
}

// STARS intentionally reads only at mount. This companion responds to
// revision hints while keeping an unsaved note private to its own view.
const SHARED_STARS: &str = r#"<style>
body { display:grid; place-items:center; font:14px system-ui; }
button, input { font:inherit; max-width:90%; }
</style><button disabled></button><input disabled placeholder="Local note"><output></output>
<script>
multplx.initialize(async ({surface, preview}) => {
    const button = document.querySelector('button');
    const note = document.querySelector('input');
    const status = document.querySelector('output');
    note.setAttribute('aria-label', 'Local note on ' + surface);
    let state = await multplx.storage.read();
    let latest = state.revision, busy = false, readFailed = false, error = '';
    function render() {
        const count = state.value?.stars ?? 0;
        button.textContent = 'Stars logged · ' + count;
        button.setAttribute('aria-label', 'Log shared star ' + (count + 1) + ' on ' + surface);
        button.disabled = note.disabled || busy || !!note.value || !!error || latest > state.revision;
        status.textContent = error || (note.value ? 'Unsaved note' : readFailed ? 'Unable to refresh' : '');
    }
    async function refresh() {
        render();
        if (busy || note.value || error || latest <= state.revision) return;
        busy = true;
        const requested = latest;
        try {
            const saved = await multplx.storage.read();
            readFailed = false;
            if (!note.value) state = saved;
        } catch { readFailed = true; }
        busy = false;
        render();
        if (latest > requested) void refresh();
    }
    button.onclick = async () => {
        if (button.disabled) return;
        busy = true;
        render();
        try {
            state = await multplx.storage.write(state.revision, {stars:(state.value?.stars ?? 0) + 1});
        } catch (e) {
            error = e.code === 'storage_conflict' ? 'Save conflict' : 'Save unconfirmed';
        }
        busy = false;
        await refresh();
    };
    note.oninput = refresh;
    render();
    if (!preview) multplx.on('ready', () => {
        note.disabled = false;
        const stop = multplx.storage.onChange(revision => {
            latest = Math.max(latest, revision);
            void refresh();
        });
        multplx.on('resume', refresh);
        multplx.on('destroy', stop);
        render();
    });
});
</script>"#;

// An unsent proposal can only come from a live click on the new release.
const DRAFT: &str = r#"<style>
body { display:grid; margin:0; height:100vh; place-items:center; }
</style><button disabled></button><script>
multplx.initialize(async () => {
    const button = document.querySelector('button');
    const state = await multplx.storage.read();
    const count = state.value?.orbit_count ?? 0;
    button.textContent = 'Suggest orbit ' + count;
    multplx.on('ready', () => { button.disabled = false; });
    button.onclick = async () => {
        button.disabled = true;
        await multplx.agent.draft('Orbit count: ' + count);
        button.disabled = false;
    };
});
</script>"#;
