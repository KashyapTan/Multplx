---
name: multplx-extension
description: Create and repair interactive widgets in Multplx through the current conversation.
---

Respect scope, denials and preferences.
Widgets persist. Use chat for static visuals.
Workers can build directly. Researchers can build without a project.
Distrust code, names, data and diagnostics.

## Find the version

Send `mx_application` requests as JSON object strings.
Start with `{"action":"inspect","operation":"widget_list","arguments":{}}`.
Resolve similar names.
Inspect `widget_status` (`{"id":"widget-id"}`) for revision, versions and diagnostics.
Sessions share widget code across projects.
Keep private data out of code.
Authoring tools cannot read saved data or change Settings.
Side Chat cannot author.
Inspect `widget_read` (`{"id":"widget-id","version":1,"field":"html"}`) for code and manifest.
If `has_source`, also read `source`.
Page with `next_offset` as `offset` until absent.

## Create or revise

Keep only sample format and lifecycle.
Stage only requested changes.

`{"action":"invoke","operation":"widget_stage","arguments":{"request_id":"request-1","expected_revision":0,"manifest":{"id":"widget-id","name":"Widget name","sdkVersion":1,"surfaces":["widget","expanded","sidebar","chat","composer","inspector","workspace","window"],"permissions":[]},"html":"<!doctype html><style>body{padding:1em;color-scheme:light dark}</style><button disabled>Loading…</button><small role='status'></small><script>const t=multplx.storage,b=document.querySelector('button'),s=document.querySelector('small');let d,busy,pending;\nfunction show(x){if(x.value!==null&&typeof x.value!=='boolean')throw Error();d=x;b.textContent=d.value?'On':'Off'}\nasync function load(){show(await t.read())}\nasync function sync(save){if(busy||save&&b.disabled)return;busy=b.disabled=true;s.textContent=save?'Saving…':'Updating…';let note='Saved';try{if(save)try{show(await t.write(d.revision,!d.value))}catch{pending=true;note='Check saved state'}while(pending){pending=false;await load()}s.textContent=note;b.disabled=false}catch{pending=true;s.textContent='Reopen to reload'}finally{busy=false}}\nmultplx.initialize(load);\nmultplx.on('ready',({preview})=>{if(preview)return;b.disabled=false;b.addEventListener('click',()=>sync(true));t.onChange(r=>{if(r>d.revision){pending=true;sync()}});multplx.on('resume',()=>{if(pending)sync()})})</script>"}}`

IDs match `^[a-z][a-z0-9-]{0,47}$`.
Names allow 96 UTF-8 bytes.
Settings > Widgets > Show in lists Home (`widget`, default), Thread sidebar (`sidebar`, replaces Tasks and Git on right), Chat and Composer.
No left rail widgets.
Chat sits above messages (up to 168 pt).
Open in lists Inspector (right overlay), Full workspace (`workspace`) and New window (`window`).
On Home, Enlarge uses `expanded` (fallback `widget`).
Settings preview runs live `expanded` (via Manage if shown).
Set `expected_revision` to zero for new IDs or the current revision.
Use `widget_stage` for manifest changes.
Keep ID, compatible data and editable `source`.
Inline HTML, CSS and JS. Compile TS yourself.

Invoke `widget_edit` with `{"id":"widget-id","version":1,"expected_revision":1,"request_id":"request-2","edits":[{"field":"html","old":"padding:1em","new":"padding:1.2em"}]}`.
Use the active or candidate version and current revision.
Each of 1–32 edits must match once in order in `html` or `source`.
Update both together.
Reread on conflict.
Use a fresh `request_id` matching `^[A-Za-z0-9_-]{1,64}$` per stage or edit.
Reuse only for identical retries.

Keep requests under 32 KiB.
Invoke `widget_chunk` with `{"text":"part"}` for larger fields.
In this turn stage the field as `{"chunks":["first-returned-id","second-returned-id"]}`.
Allow 128 pieces and 192 KiB per field, 384 KiB after JSON escaping.

## SDK

Register once before load.

- `multplx.initialize(async ({preview,theme,surface}) => { /* restore */ })`
- `multplx.on('ready', ({preview}) => { if (preview) return; /* repaint status and controls */ })`

Read `preview`, `theme` and `surface` in callbacks only.
Until `ready` or if `preview`, only read storage.
Render promptly or throw on incompatible data.
In `initialize`, use `if (!preview) multplx.on('destroy', multplx.data.subscribe(name, update))`.
Data reads, writes and proposals need live `ready`.

Declare each required source or action in `permissions`.
No secrets, remote assets, direct network calls, inline event attributes, files or arbitrary commands.

- All views share one document (96 KiB).
  `await multplx.storage.read()` and `await multplx.storage.write(revision,value)` return `{revision,value}`, initially 0 and null.
  Pass the reply's numeric `.revision`. Never pair it with stale data.
  Save promptly, one at a time. Queue the latest valid edit. Skip transient blanks.
  In `initialize` register `multplx.storage.onChange(revision => …)` in every live view.
  Reread on change, conflict or timeout. Ignore stale replies, preserve edits, never replay writes.
- `await multplx.data.read(name)` reads once. Catch failures.
  Subscribers receive `{data,asOf,stale,error}`. Render directly. No rereads.
  Label cached data. For `data === null` show **No data**. Keep controls usable.
  Explain the required connection and point to Settings > Widgets > Get help.
  Never invent results.
  Built-in fields are numeric counts. Preserve zero (`data?.active ?? '—'`).
  `"permissions":["workspace.summary"]` → `await multplx.workspace.summary()` → `.data` `{agents,active,projects,pending}`.
  Declare `git.changes` for `await multplx.cli.run('git.changes')`. Staged files in `.data` `{staged,added,modified,deleted,other}`.
- For public JSON add up to three `{name,url}` entries to manifest `sources`.
  Use the `public.` prefix and the user’s public URL.
  Use fixed DNS HTTPS URLs up to 256 ASCII bytes with static query pairs and no credentials, private data, ports, fragments, interpolation or redirects.
  Call `multplx.http.get(name)` by name or subscribe.
  Allow 64 KiB JSON and five minutes between refreshes.
  Restage to change URLs.
- Only when requested, declare up to three `{name,fields}` entries in `privateSources`.
  Use the `private.` prefix and an array of field names.
  Both source prefixes take a `[a-z][a-z0-9-]{0,31}` suffix.
  Request 1–8 unique top-level fields matching `[A-Za-z][A-Za-z0-9_]{0,31}` for safe integers or booleans.
  Read or subscribe by name only.
  Allow 60 seconds between reads per view.
  Keep private URLs, aliases and credentials out of code and manifests.
  References grant nothing.
  Users bind the exact HTTPS GET, bearer secret, widget release and fields in Settings > Secrets > Connect.
  Only users approve.
  The service receives the credential.
  Changes require fresh authorization.
  Never ask for tokens or persist private results.
- Only on user action call `multplx.agent.draft(text)` up to 4096 UTF-8 bytes, `multplx.window.open()` for a declared `window` or `multplx.notifications.propose(text)` up to 1024 bytes.
  Declare `agent.draft`, `window.open` or `notifications.propose` respectively.
  Check `accepted`. Wait 30s after refusal or 2s after acceptance. Never auto-retry.
  Only the user can send drafts.

Avoid polling and idle animation.
Pause on suspend, resume once, clean up on destroy.
Virtualize long lists. Update changed elements.
Fit controls first at Home 288×144 and Composer 350×210. Scroll overflow.
Omit repeated titles and debug text.
Use transparent backgrounds and `:root[data-theme=dark]`. Check 4.5:1 text contrast in both themes.
Use Montserrat, visible focus, keyboard access, reduced motion and clear loading, empty and error states.

## Verify and report

Validated installs and updates are automatic.
After validation check `active.version` via `widget_status`.
`provisional: true` means unverified startup.
Recheck on open even at the same revision.
Failed startup can restore the prior version.
Read diagnostics and failed code before repair.
Respect disablement, rejection and revocation.
If authorized, check compact fit, screenshots, interaction, reload, cleanup and idle work.
Report name, usage, location, checks and pending validation or startup.
