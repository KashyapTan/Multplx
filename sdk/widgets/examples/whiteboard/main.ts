import type { JSONValue, Stored } from "../../index";

type Point = [number, number];
type Stroke = { pen: number; points: Point[] };
const maxPoints = 4000;
const maxStrokes = 180;
const scale = 10000;
// v1 stores normalized points without dimensions. Use a single 16:10 sheet
// in every surface and invert the same transform when sampling the pointer.
const aspect = 16 / 10;
function sheet(width: number, height: number) {
    const h = Math.min(height, width / aspect), w = h * aspect;
    return {w, h, left: (width - w) / 2, top: (height - h) / 2};
}

const pens = ["--ink", "--blue", "--red"];
const coordinate = (n: unknown): n is number =>
    typeof n === "number" && Number.isInteger(n) && n >= 0 && n <= scale;

function restore(value: JSONValue): Stroke[] {
    if (value === null) return [];
    if (typeof value === "object" && !Array.isArray(value) && value.format === 1 &&
        Array.isArray(value.strokes) && value.strokes.length <= maxStrokes) {
        let points = 0;
        const valid = value.strokes.every(line => line && typeof line === "object" &&
            !Array.isArray(line) && coordinate(line.pen) && line.pen < pens.length &&
            Array.isArray(line.points) && line.points.length && (points += line.points.length) <= maxPoints &&
            line.points.every(p => Array.isArray(p) && p.length === 2 && p.every(coordinate)));
        if (valid) return value.strokes as Stroke[];
    }
    throw new Error("Incompatible sketch format");
}

multplx.initialize(async ({preview}) => {
    const doc = await multplx.storage.read();
    let revision = doc.revision, notified = revision, ready = false;
    const strokes = restore(doc.value);
    const redo: Stroke[] = [];
    const canvas = document.querySelector("canvas")!;
    const ctx = canvas.getContext("2d")!;
    const status = document.querySelector<HTMLElement>("#status")!;
    const retry = document.querySelector<HTMLButtonElement>("#save")!;
    const back = document.querySelector<HTMLButtonElement>("#undo")!;
    const forward = document.querySelector<HTMLButtonElement>("#redo")!;
    const palette = [...document.querySelectorAll<HTMLButtonElement>("[aria-pressed]")];
    let pen = 0, paint = 0, changes = 0, saved = 0, saving = false, paused = false;
    let recovery: "check" | "discard" | "reload" | undefined;
    let active: Stroke | undefined, pointer: number | undefined, cursor: Point | undefined;
    let count = strokes.reduce((n, line) => n + line.points.length, 0);
    const actions = new AbortController();
    const options = {signal: actions.signal};

    function draw() {
        paint = 0;
        const w = canvas.clientWidth, h = canvas.clientHeight;
        if (!w || !h || paused) return;
        const ratio = Math.min(devicePixelRatio, 2, 4096 / w, 4096 / h);
        const width = Math.round(w * ratio), height = Math.round(h * ratio);
        if (width !== canvas.width || height !== canvas.height) {
            canvas.width = width;
            canvas.height = height;
        }
        ctx.setTransform(ratio, 0, 0, ratio, 0, 0);
        ctx.clearRect(0, 0, w, h);
        ctx.lineCap = ctx.lineJoin = "round";
        ctx.lineWidth = 2.5;
        const style = getComputedStyle(canvas);
        const colors = pens.map(key => style.getPropertyValue(key).trim());
        const page = sheet(w, h);
        // Mask the dot grid outside the drawable sheet.
        ctx.fillStyle = style.getPropertyValue("--paper").trim();
        ctx.fillRect(0, 0, page.left, h);
        ctx.fillRect(w - page.left, 0, page.left, h);
        ctx.fillRect(0, 0, w, page.top);
        ctx.fillRect(0, h - page.top, w, page.top);
        const xAt = (x: number) => page.left + x * page.w / scale;
        const yAt = (y: number) => page.top + y * page.h / scale;
        for (const line of active ? [...strokes, active] : strokes) {
            ctx.strokeStyle = colors[line.pen]!;
            ctx.beginPath();
            for (const [x, y] of line.points) ctx.lineTo(xAt(x), yAt(y));
            if (line.points.length === 1) {
                const [x, y] = line.points[0]!;
                ctx.lineTo(xAt(x) + 0.1, yAt(y));
            }
            ctx.stroke();
        }
        if (cursor) {
            ctx.strokeStyle = colors[pen]!;
            ctx.lineWidth = 1;
            ctx.beginPath();
            ctx.arc(xAt(cursor[0]), yAt(cursor[1]), 5, 0, Math.PI * 2);
            ctx.stroke();
        }
        back.disabled = !strokes.length;
        forward.disabled = !redo.length;
    }

    function invalidate() {
        if (!paint && !paused) paint = requestAnimationFrame(draw);
    }

    function replace(latest: Stored) {
        const replacement = restore(latest.value);
        strokes.splice(0, strokes.length, ...replacement);
        redo.length = 0;
        count = strokes.reduce((n, line) => n + line.points.length, 0);
        revision = latest.revision;
        saved = changes;
        status.textContent = "Saved";
        invalidate();
    }

    function unsaved(step: "check" | "discard" = "check") {
        recovery = step;
        status.textContent = step === "check" ? "Unsaved" : "Unsaved · Board changed";
        retry.textContent = step === "check" ? "Check and retry" : "Discard mine and reload";
        retry.hidden = false;
    }

    // A failed write may have committed, or another window may have edited the board.
    // Keep local strokes until the user explicitly chooses a fresh saved copy.
    async function recover(event: MouseEvent) {
        // A double-click on Check must not also confirm a newly offered discard.
        if (event?.detail > 1 || !recovery || saving || paused || active) return;
        if (recovery === "reload") {
            recovery = undefined;
            return sync();
        }
        const before = changes;
        saving = retry.disabled = true;
        try {
            const latest = await multplx.storage.read();
            if (actions.signal.aborted || paused) return;
            if (latest.revision < Math.max(notified, revision)) return unsaved();
            if (latest.revision !== revision || recovery === "discard") {
                if (recovery !== "discard" || changes !== before || active) return unsaved("discard");
                replace(latest);
            }
            retry.hidden = true;
            recovery = undefined;
        } catch {
            unsaved();
        } finally {
            saving = retry.disabled = false;
        }
        if (!recovery) void sync();
    }

    // Serialize reads and writes. A notification never advances the base of a local edit.
    async function sync() {
        if (!ready || saving || recovery || paused || preview || actions.signal.aborted) return;
        saving = true;
        retry.hidden = true;
        try {
            while (!paused && !actions.signal.aborted) {
                if (notified > revision) {
                    if (saved !== changes) return unsaved("discard");
                    status.textContent = "Board changed";
                    if (active) return;
                    const target = notified;
                    const latest = await multplx.storage.read();
                    if (paused || actions.signal.aborted || active) return;
                    if (saved !== changes) return unsaved("discard");
                    if (latest.revision < target) throw new Error("Older saved board");
                    if (latest.revision >= notified) replace(latest);
                    continue;
                }
                if (saved === changes) return;
                status.textContent = "Saving…";
                const batch = changes;
                const next = await multplx.storage.write(revision, {format: 1, strokes});
                revision = next.revision;
                saved = batch;
                status.textContent = "Saved";
            }
        } catch {
            if (saved !== changes) unsaved();
            else if (!paused && !actions.signal.aborted) {
                recovery = "reload";
                status.textContent = "Board changed";
                retry.textContent = "Reload board";
                retry.hidden = false;
            }
        } finally {
            saving = false;
        }
    }

    function edit() {
        changes++;
        if (recovery) unsaved();
        invalidate();
        void sync();
    }

    function history(undo: boolean) {
        if (active) return;
        const stroke = (undo ? strokes : redo).pop();
        if (!stroke) return;
        (undo ? redo : strokes).push(stroke);
        count += (undo ? -1 : 1) * stroke.points.length;
        edit();
    }

    function begin(point: Point) {
        if (strokes.length >= maxStrokes || count >= maxPoints) {
            status.textContent = "Sketch full · Undo a stroke";
            return;
        }
        active = {pen, points: [point]};
        invalidate();
    }

    function move(point: Point) {
        if (active && active.points.length + count < maxPoints) {
            const [x, y] = active.points.at(-1)!;
            if (x !== point[0] || y !== point[1]) active.points.push(point);
        }
        invalidate();
    }

    function finish(commit: boolean) {
        if (active && commit) {
            strokes.push(active);
            count += active.points.length;
            redo.length = 0;
            edit();
        }
        active = undefined;
        pointer = undefined;
        if (!commit && notified > revision) void sync();
        invalidate();
    }

    const clamp = (n: number) => Math.max(0, Math.min(scale, Math.round(n)));
    function location(event: PointerEvent): Point | undefined {
        const rect = canvas.getBoundingClientRect();
        const {w, h, left, top} = sheet(rect.width, rect.height);
        const x = event.clientX - rect.left - left, y = event.clientY - rect.top - top;
        if (!w || !h || (!active && (x < 0 || y < 0 || x > w || y > h))) return;
        return [clamp(x * scale / w), clamp(y * scale / h)];
    }

    status.textContent = preview ? "Preview" : "Opening…";
    draw();
    if (preview) return;
    multplx.on("ready", () => {
        ready = true;
        if (!changes) status.textContent = "Saved";
        void sync();
    });
    multplx.storage.onChange(next => {
        notified = Math.max(notified, next);
        void sync();
    });
    palette.forEach((button, index) => button.addEventListener("click", () => {
        pen = index;
        palette.forEach((swatch, i) => swatch.setAttribute("aria-pressed", String(i === pen)));
        invalidate();
    }, options));
    retry.addEventListener("click", recover, options);
    back.addEventListener("click", () => history(true), options);
    forward.addEventListener("click", () => history(false), options);
    canvas.addEventListener("pointerdown", event => {
        if (active || event.button !== 0) return;
        const point = location(event);
        if (!point) return;
        cursor = undefined;
        begin(point);
        if (active) canvas.setPointerCapture(pointer = event.pointerId);
    }, options);
    canvas.addEventListener("pointermove", event => {
        if (pointer !== event.pointerId) return;
        const point = location(event);
        if (point) move(point);
    }, options);
    canvas.addEventListener("pointerup", event => {
        if (pointer !== event.pointerId) return;
        const point = location(event);
        if (point) move(point);
        finish(true);
    }, options);
    canvas.addEventListener("lostpointercapture", event => {
        if (pointer === event.pointerId) finish(false);
    }, options);
    canvas.addEventListener("blur", () => {
        if (pointer === undefined) finish(false);
        cursor = undefined;
    }, options);
    window.addEventListener("keydown", event => {
        if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === "z") {
            event.preventDefault();
            history(!event.shiftKey);
            return;
        }
        if (event.target !== canvas || pointer !== undefined) return;
        const [x, y] = cursor ?? [5000, 5000];
        const step = event.shiftKey ? 1000 : 180;
        switch (event.key) {
            case "ArrowLeft": cursor = [clamp(x - step), y]; break;
            case "ArrowRight": cursor = [clamp(x + step), y]; break;
            case "ArrowUp": cursor = [x, clamp(y - step * aspect)]; break;
            case "ArrowDown": cursor = [x, clamp(y + step * aspect)]; break;
            case "Escape": finish(false); break;
            case " ":
                if (!event.repeat) active ? finish(true) : begin(cursor = [x, y]);
                break;
            default: return;
        }
        if (cursor) move(cursor);
        event.preventDefault();
    }, options);

    const observer = new ResizeObserver(invalidate);
    observer.observe(canvas);
    multplx.on("change", invalidate);
    multplx.on("suspend", () => {
        paused = true;
        finish(false);
        cancelAnimationFrame(paint);
        paint = 0;
        observer.disconnect();
    });
    multplx.on("resume", () => {
        paused = false;
        observer.observe(canvas);
        invalidate();
        void sync();
    });
    multplx.on("destroy", () => {
        actions.abort();
        observer.disconnect();
        cancelAnimationFrame(paint);
    });
});
