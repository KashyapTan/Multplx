# Multplx widget SDK

A widget is a self-contained HTML document with an SDK v1 manifest.
Multplx injects `multplx` before the first script and places the document in a sandboxed frame.
For a small tool, ask an agent in the [Mac app](../../docs/mac-app.md#create-a-custom-widget) to create or revise it by name.
An inline script can use the same API as compiled TypeScript.

```html
<button disabled>Loading…</button>
<script>
const button = document.querySelector("button");
multplx.initialize(() => {
  button.addEventListener("click", () => {
    button.textContent = new Date().toLocaleTimeString();
  });
});
multplx.on("ready", ({preview}) => {
  if (preview) return;
  button.textContent = "Show local time";
  button.disabled = false;
});
</script>
```

A minimal manifest for this example follows.

```json
{"id":"local-time","name":"Local time","sdkVersion":1,"surfaces":["widget","expanded"],"permissions":[]}
```

## Build and test locally

Use a current Node.js LTS release with npm in this directory.
These developer commands install the locked tools locally with installation scripts disabled.

```sh
npm ci --ignore-scripts --no-audit --no-fund
npm test
```

`npm run build` type-checks the examples and [SDK declarations](index.d.ts) with strict TypeScript and bundles each entry into a local script with esbuild.
`npm test` also runs the shipped shell, SDK and compiled examples in isolated JavaScript fixtures with simulated clocks and host responses.
The examples here are repository fixtures for development and testing.
The app ships the JavaScript bridge and runs user-created widgets without Node or a development server.
It does not install the examples.
Exercise WebKit rendering, appearance, persistence and native actions separately on a disposable Mac.

- [Whiteboard](examples/whiteboard) saves strokes with revision checks and supports touch, mouse, undo and redo.
  Draw inside the dotted area.
  The centered sheet keeps a 16:10 aspect ratio when the widget changes size.
  Existing v1 sketches keep their saved coordinates and use the same sheet because the original format omitted canvas dimensions.
  Focus the canvas, move with the arrow keys and press Space to start or finish a stroke.
  Escape cancels the current keyboard stroke.
  A clean board follows saves from other views and resets its redo history when it loads a new sketch.
  If the refresh fails, **Reload board** tries reading the sketch again.
  After a failed save, **Check and retry** rereads the storage revision.
  If another window saved a newer board, your local marks stay visible in this window and automatic saves pause.
  Choose **Discard mine and reload** to replace the local sketch with the latest saved copy.
  Closing or hiding the widget can discard unsaved marks.
- [Readings](examples/readings) shows values from a [public JSON feed](#use-a-public-json-feed).
  Replace its placeholder URL before staging it.
  The cards use the calendar date from the source, which can differ from the date the host received it.
  Empty lists show **No readings**, stale results carry a **Cached** label and unavailable data shows **No data**.
  Scroll the list or focus it and use the arrow keys.
  Offscreen validation and automated tests use no network.

To create another package, copy either example to a new folder under `examples` and edit `manifest.json`, `index.html` and `main.ts`.
Keep editable code in these files so the source travels with the runnable artifact.
The build writes `dist/<folder>.json` with `manifest`, runnable `html` and a `source` string containing the template and TypeScript.
Keep each of `html` and `source` within 192 KiB of UTF-8 and 384 KiB after JSON escaping.
The app does not compile edits to `source`.
Update the runnable HTML whenever you change the source.

## Register and update a widget

Give the package to an agent in a normal workspace chat and ask it to use `widget_guide` and `widget_stage` through `mx_application`.
The agent can find existing widgets with `widget_list` and read their code with `widget_read`.
Authoring sessions across projects in the same workspace can read and revise this source.
Keep private data and credentials out of widget code.
Authoring tools do not expose the saved document or grant access to Settings.
Side Chat cannot author widgets.

Keep the ID stable across revisions.
The agent adds a unique `request_id` and the current item’s `expected_revision`, zero for a new ID.
Use `widget_chunk` for fields that would put an encoded request over 32 KiB.
Use `widget_edit` for precise changes to existing fields, or stage a replacement package to change the manifest.
Multplx registers and installs new widgets and updates automatically after validation.
Check `widget_status` for the requested `active.version` after offscreen validation.
An active version with `provisional: true` still needs a successful live start.
Open a declared surface and check the active version and `provisional` again after startup.
A failed first start can restore the previous working version.
Respect existing disablement, rejection and revocation when revising a widget.

### Choose where to use it

Declare the supported `surfaces` in the manifest.
In **Settings → Widgets**, use the layout menu next to the widget's switch.
**Show in** controls ongoing placement and **Open in** opens a view immediately.

| Manifest surface | Menu | Destination |
| --- | --- | --- |
| `widget` | Show in | Home |
| `sidebar` | Show in | Thread sidebar |
| `chat` | Show in | Chat |
| `composer` | Show in | Composer |
| `expanded` | Manage | Settings preview |
| `inspector` | Open in | Inspector |
| `workspace` | Open in | Full workspace |
| `window` | Open in | New window |

New widgets appear on Home by default when they declare `widget`.
Users choose the side on Home. Right-click the widget title and choose **Move to left** or **Move to right**.
The manifest cannot choose a side or add content to the Threads list.
Updates preserve existing placement choices for supported surfaces.
Adding a surface to an existing widget makes it available in the menu.
**Enlarge** on Home uses `expanded` when declared and falls back to `widget`.
Declare both for a Home card with a separate enlarged layout.
For a widget that declares only `expanded`, the layout menu shows **Settings preview** directly.
**Settings preview** opens a live view of the active widget and can save changes.

**Thread sidebar** replaces Tasks and Git on the right.
The left thread list has no widget slot.
**Chat** opens above the transcript with up to 168 points of height.
A storage notice can leave less space.
**Inspector** opens a separate overlay on the right.
Tell the user where to open the widget, how to use it and which checks you performed.

## Startup and cleanup

Register one `multplx.initialize(async ({preview,theme,surface}) => { ... })` before load.
Read `preview`, `theme` and `surface` from the context passed to `initialize` or `ready` on each mount.
Never capture these values at script load.
Before the context arrives, `multplx.surface` and `multplx.theme` are `undefined` and `multplx.preview` defaults to `true` even for live views.
Choose the layout in the initializer and refresh it on `change`.
Avoid labeling a loading view as read-only.

Await state restoration and the first render in the initializer.
Render promptly and throw if the stored state is incompatible.
During initialization, `storage.read()` is the only permitted host request.
A live initializer can register subscriptions, but data requests wait for native acceptance.
The SDK rejects direct data reads, writes and proposals during initialization, including calls through the read shorthands.
If a live widget catches an early read and starts without a subscription to that declared source, Settings → Widgets offers **Get help**.
The rejected read sends no data request. A successful live read clears the warning.

Register the `ready` listener before load or inside the initializer.
Both offscreen validation and live views can receive `ready`.
When the callback reports `preview: true`, validation remains read-only and permits only storage reads.
On live `ready`, refresh the status and controls together and enable interaction.
Direct data reads and writes can begin then.
Require a user action for each proposal.
The following example assumes the `workspace.summary` permission and an `<output>` element.

```js
multplx.on("ready", async ({preview}) => {
  if (preview) return;
  const output = document.querySelector("output");
  try {
    const {data, stale} = await multplx.workspace.summary();
    output.textContent = data ? (stale ? "Cached · " : "") + data.active : "No data";
  } catch {
    output.textContent = "No data";
  }
});
```

The host acknowledges startup before the SDK delivers this event.
A failed initializer cannot write the document, trigger a proposal or fetch subscription data.

Use `multplx.on(event, listener)` to receive context on `mount`, `ready`, `change`, `suspend`, `resume` or `destroy`.
Call the returned function to unsubscribe.
The SDK exposes `surface`, `preview` and `theme` after mounting and sets `data-theme` on the document root.
Use responsive CSS, accessible labels and visible focus states.
Try compact viewports such as 288 × 144 and 288 × 184 CSS pixels on Home or 350 × 210 in Composer.
Sizes vary, so reserve room for primary actions before sizing artwork or secondary text.
Check the actual view because automatic startup validation cannot verify that controls fit.
In short, wide views, reflow content as the height changes and let users scroll to anything that overflows.
Avoid repeating the host title or showing redundant status and debug labels.
Aim for a contrast ratio of 4.5:1 between text and its background in both app themes, including button labels.
Check that primary artwork stands out against its backgrounds in both themes.
Cancel animations and disconnect observers on suspension or destruction.
The app can remove hidden frames immediately, so persist completed edits as they happen.

## Store a document

Each widget automatically gets one revisioned JSON document shared across its views in this workspace.
For local storage alone you can omit `permissions`, use `[]` or keep an explicit `["storage"]`.
The host includes `storage` in the normalized manifest.
Each widget can read only its own document.
Both `await multplx.storage.read()` and `await multplx.storage.write(revision, nextValue)` return `{revision,value}`.
The initial document is `{revision:0,value:null}`.
Pass only the numeric `reply.revision` as the first argument of the next write.
Keep the full reply as the confirmed document, separate from the current draft.

Save promptly, one write at a time.
While a save is pending, coalesce rapid edits into the latest valid draft.
Keep incomplete input local. For a numeric field, check for a temporary blank before conversion because `Number("")` yields zero.
An explicit zero can be valid.
When the write succeeds, keep any newer edits and send the latest complete draft if it differs from the confirmed value.
Show **Saved** only when the displayed draft matches the confirmed document.
On failure, preserve the draft and show that it is unsaved.
A confirmed revision mismatch rejects the write with `error.code === "storage_conflict"`.
A timeout can leave the outcome uncertain even if the host saved the edit.
In either case, pause the queue and reread.
Compare the stored value with the submitted change and reconcile divergent edits before resuming.
Never replay an uncertain write or attach a fresh revision to stale data.
Keep the JSON document within 96 KiB and the logical bridge request within 128 KiB of UTF-8.
The native transport allows up to 257 KiB for the separately escaped envelope.
The logical result limit remains 128 KiB.

### Follow saves in other views

Register `const stop = multplx.storage.onChange(revision => …)` during initialization or synchronously in the `ready` handler.
Call `stop()` to unsubscribe.
The SDK delivers a revision number when another live view of the same widget saves.
It holds the highest pending revision until live startup completes or a suspended view resumes.
Offscreen validation receives no storage notifications.
Use the response from your own writes to update the current view.

Treat the revision as a hint to reread with `multplx.storage.read()`.
Keep the revision and value from each read together.
Never combine a notified revision with an older value to overwrite a concurrent edit.
Serialize reads with writes and track the highest notification while either is pending.
Check for local edits both before the read and when it resolves.
If the user started editing, keep the local work visible and offer explicit conflict resolution.
The app can clear its [native notice](../../docs/mac-app.md#create-a-custom-widget) on a successful read, so show any unresolved edits in the widget itself.
See the [whiteboard](examples/whiteboard/main.ts) for a complete implementation.

## Read widget data

Declare the operation name in `permissions`.
`await multplx.data.read(name)` returns a snapshot with `version`, `data`, `asOf` in Unix milliseconds or null, `stale`, optional `error` and `retry_after_ms`.
Catch rejected reads and handle snapshots with `data: null`.
An unavailable snapshot has `version: 0` and can include a `reason` hint.
Use `project` to suggest choosing a project.
For `unavailable` or a missing hint, avoid guessing the cause.
Keep the widget enabled and usable, show **No data** for unavailable information and explain which connection or project is needed.
Point users to **Get help** on the notice in **Settings → Widgets**.
Never substitute invented results.
Label stale data as cached, and distinguish valid empty lists or zero counts from missing data.
`multplx.data.subscribe(name, listener)` returns a synchronous unsubscribe function.
It delivers changed snapshots, reports request failures with null data and stops refreshing while suspended.
Render the snapshot in the callback. Reading the same source again can delay the update.
The SDK coalesces pending reads and follows the broker's refresh delays.
A single data request to the native bridge has a 25-second timeout.
A one-shot read waits up to 45 seconds including time spent waiting for the broker.
Keep network, polling, process and credential handling in the host.

| Read shorthand | Projection |
| --- | --- |
| `multplx.cli.run("git.changes")` | Declare `"permissions":["git.changes"]`. Read the total staged count in `data.staged` and the breakdown in `data.added`, `data.modified`, `data.deleted` and `data.other`. Unstaged and untracked files are excluded. |
| `multplx.workspace.summary()` | Declare `"permissions":["workspace.summary"]`. Read numeric counts from `data.agents`, `data.active`, `data.projects` and `data.pending` (questions and approvals). Use `data?.active ?? "—"` to preserve zero. |
| `multplx.http.get("public.readings")` | JSON from a fixed destination you declare in the manifest |

The host enables these built-in and public sources after validation, subject to project restrictions.
Private feeds require [an explicit connection](#connect-a-private-json-feed).
Git counts use the current authorized checkout when unambiguous.
Editing from a different project keeps the original project binding.
If the project is unclear, direct the user to select it in the app.
An older widget may reference a source the host no longer supports.
To repair it, keep the widget ID, remove the obsolete declaration and update the code and manifest together.
Use a supported operation or your own public feed.

### Use a public JSON feed

A manifest can declare up to three static public HTTPS feeds.
For the Readings example replace the placeholder destination in [manifest.json](examples/readings/manifest.json) with the public URL you want to display.

```json
{"id":"readings","name":"Readings","sdkVersion":1,"surfaces":["widget","expanded","sidebar","window"],"permissions":["public.readings"],"sources":[{"name":"public.readings","url":"https://data.example.org/readings.json"}]}
```

This is the JSON shape used by the [example code](examples/readings/main.ts).

```json
{"date":"2026-12-31","readings":[{"label":"North wing","value":96,"unit":"visitors"}]}
```

The example validates up to 64 entries, each with a nonempty label, finite numeric value and unit string.
Adapt the parser and display to your data before building.
To change the destination later, update `sources` and stage the revised package with the current item revision.
Keeping the feed name stable lets the same subscription use the new destination after validation.

Use a unique name matching `^public\.[a-z][a-z0-9-]{0,31}$` and a matching permission for each feed.
Keep each canonical ASCII DNS URL within 256 bytes and use simple public path components and query pairs.
Avoid ports, raw addresses, credentials, personal information, fragments and encoded or interpolated values.
The host uses direct GET requests without proxies or redirects and limits JSON objects or arrays to 64 KiB and 16 levels.
Authored code passes only the feed name.
Refreshes are at least five minutes apart.

### Connect a private JSON feed

Use a private source only when the user requests an authenticated read.
Declare its logical name in `permissions` and request the smallest set of fields needed for display.
Installing a widget or mentioning a saved credential grants no access.

```json
{"id":"counter","name":"Item count","sdkVersion":1,"surfaces":["widget"],"permissions":["private.stats"],"privateSources":[{"name":"private.stats","fields":["count"]}]}
```

Declare up to three unique names matching `^private\.[a-z][a-z0-9-]{0,31}$`.
Each declaration requests 1–8 distinct top-level fields matching `^[A-Za-z][A-Za-z0-9_]{0,31}$`.
Each selected value must be a boolean or JavaScript safe integer.
The endpoint must return HTTP 200 and an uncompressed `application/json` object within 64 KiB.
An absent field, duplicate selected key or incompatible value makes the whole reading unavailable.
Validate the expected type in your widget.
For example, a count of zero is valid.

```html
<output aria-live="polite">No data</output>
<script>
multplx.initialize(({preview}) => {
  if (preview) return;
  const output = document.querySelector("output");
  const stop = multplx.data.subscribe("private.stats", ({data}) => {
    if (data === null) {
      output.textContent = "No data · Check Settings → Secrets";
      return;
    }
    const count = data?.count;
    output.textContent = Number.isSafeInteger(count) ? String(count) : "No data";
  });
  multplx.on("destroy", stop);
});
</script>
```

For a one-time read, call `await multplx.data.read("private.stats")` after live readiness and catch failures.
Only the logical name goes into the read request.
Private sources have no HTTP shorthand or runtime options.
Keep endpoints, credential names and values out of source, manifests, chats and saved documents.
Display the selected values transiently and keep them out of logs and storage.

The user [connects the private feed](../../docs/mac-app.md#connect-a-private-feed) in the app.

1. In [Settings → Secrets](../../docs/mac-app.md#secrets), choose **Add secret** and enter the bearer credential in the secure field.
   Homebrew and development builds default to an encrypted vault.
   Set up or unlock the vault and choose **Save**.
   Provisioned builds offer **Save in Keychain**.
   For temporary storage, choose **Use until quit** and then **Save until quit**.
2. Choose **Connect** on the saved secret and select the matching widget version and source.
   Obtain the exact HTTPS address from the trusted service.
   Do not use a signed link, query string, custom port, embedded credentials or fragment.
3. Review the full GET destination and selected fields before choosing **Allow**.
   Only authorize a trusted service because it receives the bearer credential.
   A new release, replacement secret, changed binding or vault lock requires fresh authorization.
   Use **Disconnect** to remove an inactive association before reconnecting.

Each upstream request has a ten-second timeout and cannot follow redirects.
For each approved connection the host allows one request per view and up to four across all views in any 60-second interval.
When a private subscription is waiting to refresh, new subscribers and one-time reads join its next scheduled request.
The SDK retains no private snapshot for late callers.
A one-time read can reach its 45-second deadline before the next refresh without disturbing subscribers.
For a continuously displayed value, subscribe once and update the display from the callback.
An unavailable connection can return `data: null` and an error together without disclosing the reason.
Keep the widget usable and direct the user to **Settings → Secrets** to check the connection.
The [offline tests](tests/private.test.mjs) run the example with simulated responses.

## Request a native action

Declare the matching operation in `permissions` and call its API only from a deliberate user action.
The app asks for confirmation at the time of the action.
Check the returned `{accepted:boolean}` and respect refusals.
The next action can be proposed after 30 seconds on refusal or 2 seconds on acceptance.
Show the remaining delay if the user tries again early. Never retry automatically.

- `multplx.agent.draft(text)` with `agent.draft` places up to 4096 UTF-8 bytes in an empty main draft.
  Only the user can send it.
- `multplx.window.open()` with `window.open` requests a new window and requires the `window` surface.
  Declaring the surface alone lets the user open it from Settings.
- `multplx.notifications.propose(text)` with `notifications.propose` submits up to 1024 UTF-8 bytes for a notification.
  Acceptance does not guarantee delivery.

Handle rejected promises for denied, stale, timed-out or unavailable requests.
