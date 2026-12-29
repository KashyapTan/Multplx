# Multplx widget SDK

A widget is a self-contained HTML document with an SDK v1 manifest.
Multplx injects `multplx` before the first script and places the document in a sandboxed frame.
For a small tool, ask an agent in the [Mac app](../../docs/mac-app.md#create-a-custom-widget) to create or revise it by name.
An inline script can use the same API as compiled TypeScript.

```html
<button>Show local time</button>
<script>
multplx.initialize(({preview}) => {
  const button = document.querySelector("button");
  button.disabled = preview;
  button.addEventListener("click", () => {
    button.textContent = new Date().toLocaleTimeString();
  });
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
The app ships only the JavaScript bridge and runs widgets without Node or a development server.
Exercise the actual WebKit rendering, appearance, persistence and permission prompts separately on a disposable Mac.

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
- [Courtside](examples/scores) subscribes to NBA scores and displays the schedule date from `data.date`.
  The broker's `asOf` timestamp records when it captured the data and may fall on a different day.
  Stale schedules carry a **Cached** label even when the schedule is empty.
  Scroll the game list to see additional matchups, or focus it and use the arrow keys.
  It renders its preview without a live subscription.

To create another package, copy either example to a new folder under `examples` and edit `manifest.json`, `index.html` and `main.ts`.
Keep editable code in these files so the source travels with the runnable artifact.
The build writes `dist/<folder>.json` with `manifest`, runnable `html` and a `source` string containing the template and TypeScript.
Keep each of `html` and `source` within 192 KiB of UTF-8 and 384 KiB after JSON escaping.
The app does not compile edits to `source`.
Update the runnable HTML whenever you change the source.

Give the package to the intended authoring session and ask the agent to use `widget_guide` and `widget_stage` through `mx_application`.
The agent adds a unique `request_id` and the current item’s `expected_revision`, zero for a new ID.
Use `widget_chunk` for fields that would put an encoded request over 32 KiB.
Check `widget_status` after preview and any required native approval.
An active version with `provisional: true` still needs a successful live start.
Open a declared surface and check the active version and `provisional` again after startup.
A failed first start can restore the previous working version.
Keep the ID stable across revisions and put only public content in source files.
Settings controls placements, sharing with other agent sessions and access to integrations.

## Startup and cleanup

Register one `multplx.initialize(async ({preview,theme,surface}) => { ... })` before load.
Await initial state restoration and the first render there.
Throw if the stored state is incompatible so the preview fails safely.
During initialization only `storage.read()` is available to restore declared storage.
Live widgets may also register subscriptions whose first request waits for native acceptance.
The SDK rejects direct data reads, writes and proposals immediately during initialization, including calls through the read shorthands.
Finish the initializer promptly so native validation can complete.
Preview stays read-only.

Use the `ready` event for work that requires a live widget.
Register the listener before load or inside the initializer.
The following example assumes the `workspace.summary` permission and an `<output>` element.

```js
multplx.on("ready", async ({preview}) => {
  if (preview) return;
  const output = document.querySelector("output");
  try {
    const {data} = await multplx.workspace.summary();
    output.textContent = data ? String(data.active) : "Unavailable";
  } catch {
    output.textContent = "Unavailable";
  }
});
```

The host confirms live startup before the SDK delivers this event.
A failed initializer cannot write the document, trigger a proposal or start a subscription.

Use `multplx.on(event, listener)` to receive context on `mount`, `ready`, `change`, `suspend`, `resume` or `destroy`.
Call the returned function to unsubscribe.
The SDK exposes `surface`, `preview` and `theme` after mounting and sets `data-theme` on the document root.
Use responsive CSS, accessible labels and visible focus states.
Cancel animations and disconnect observers on suspension or destruction.
The app can remove hidden frames immediately, so persist completed edits as they happen.

## Store a document

Declare `storage` for one revisioned JSON document shared by this widget's placements.
`await multplx.storage.read()` returns `{revision,value}`, initially `{revision:0,value:null}`.
Use `await multplx.storage.write(revision, nextValue)` and keep the returned revision for the next edit.
Serialize writes and show an unsaved state on failure.
A confirmed revision mismatch rejects the write with `error.code === "storage_conflict"`.
A timeout can leave the outcome uncertain even if the host saved the edit.
In either case, reread and reconcile before inviting the user to retry.
Keep the JSON document within 96 KiB and the logical bridge request within 128 KiB of UTF-8.
The native transport allows up to 257 KiB for the separately escaped envelope.
The logical result limit remains 128 KiB.

### Follow saves in other views

Register `const stop = multplx.storage.onChange(revision => …)` during initialization or synchronously in the `ready` handler.
Call `stop()` to unsubscribe.
The SDK delivers a revision number when another live view of the same widget saves.
It holds the highest pending revision until live startup completes or a suspended view resumes.
Previews receive no notifications.
Use the response from your own writes to update the current view.

Treat the revision as a hint to reread with `multplx.storage.read()`.
Keep the revision and value from each read together.
Never combine a notified revision with an older value to overwrite a concurrent edit.
Serialize reads with writes and track the highest notification while either is pending.
Check for local edits both before the read and when it resolves.
If the user started editing, keep the local work visible and offer explicit conflict resolution.
The app can clear its [native notice](../../docs/mac-app.md#create-a-custom-widget) on a successful read, so show any unresolved edits in the widget itself.
See the [whiteboard](examples/whiteboard/main.ts) for a complete implementation.

## Read approved data

Declare the operation name in `permissions`.
`await multplx.data.read(name)` returns a snapshot with `version`, `data`, `asOf` in Unix milliseconds or null, `stale`, optional `error` and `retry_after_ms`.
Handle unavailable data separately from an empty list.
`multplx.data.subscribe(name, listener)` returns a synchronous unsubscribe function.
It delivers changed snapshots, reports request failures with null data and stops refreshing while suspended.
The SDK coalesces pending reads and follows the broker's refresh delays.
A single data request to the native bridge has a 25-second timeout.
A one-shot read waits up to 90 seconds for Jira or 45 seconds for other feeds, including time spent waiting for the broker.
Keep network, polling, process and credential handling in the host.

| Read shorthand | Projection |
| --- | --- |
| `multplx.http.get("nba.liveScores")` | Scores, periods, clock and game status |
| `multplx.mcp.call("jira.assigned")` | Assigned open issue keys, summaries and status |
| `multplx.cli.run("git.changes")` | Aggregate change counts for the approved project |
| `multplx.workspace.summary()` | Agent, pending, project and active counts |
| `multplx.http.get("public.weather")` | JSON from the exact approved manifest destination |

For Jira the host uses an enabled global Tool library web server named `widget-jira` with only `jira_search` enabled and `readOnlyHint` true.
Use a server that accepts `jql` equal to `assignee = currentUser() AND statusCategory != Done ORDER BY updated DESC`, `fields` equal to `summary,status` and `limit` equal to 25.
It must return an issues list with key, summary and status in structured or JSON text content.
Keep the definition free of project, conversation, program and manual approval overrides.
Widgets cannot supply alternate commands or query arguments.
Jira approval is tied to the reviewed connection and sign-in.
After a connection or sign-in change, or a host restart with saved credentials, [review Jira access again](../../docs/mac-app.md#connect-jira-to-a-widget).

A manifest can declare up to three static public HTTPS feeds.
This illustrative destination is a placeholder.

```json
{"id":"forecast","name":"Forecast","sdkVersion":1,"surfaces":["widget"],"permissions":["public.weather"],"sources":[{"name":"public.weather","url":"https://api.example.org/weather?city=denver"}]}
```

Use a unique name matching `^public\.[a-z][a-z0-9-]{0,31}$` and a matching permission for each feed.
Keep each canonical ASCII DNS URL within 256 bytes and use simple public path components and query pairs.
Avoid ports, raw addresses, credentials, personal information, fragments and encoded or interpolated values.
The host uses direct GET requests without proxies or redirects and limits JSON objects or arrays to 64 KiB and 16 levels.
Authored code passes only the feed name.
Refreshes are at least five minutes apart.

## Request a native action

Declare the matching permission and call the API from a deliberate user action.
`multplx.agent.draft(text)` accepts up to 4096 UTF-8 bytes and `multplx.notifications.propose(text)` accepts up to 1024.
`multplx.window.open()` also requires a declared `window` surface.
These methods request native review and resolve with `{accepted:boolean}`.
A draft still requires the user to send it.
Handle rejected promises for denied, stale, timed-out or unavailable requests.
