import type { JSONValue, Snapshot } from "../../index";

type Reading = { label: string; value: number; unit: string };

function isReading(item: JSONValue): item is Reading {
    return item !== null && typeof item === "object" && !Array.isArray(item)
        && typeof item.label === "string" && item.label.trim().length > 0 && item.label.length <= 80
        && typeof item.value === "number" && Number.isFinite(item.value)
        && typeof item.unit === "string" && item.unit.length <= 24;
}

// Keep the source's calendar day separate from the host's retrieval timestamp.
function sourceDate(date: JSONValue | undefined) {
    if (typeof date !== "string" || !/^\d{4}-\d\d-\d\d$/.test(date)) return "Date unavailable";
    const time = Date.parse(date + "T00:00:00Z");
    return Number.isFinite(time) && new Date(time).toISOString().startsWith(date)
        ? date : "Date unavailable";
}

function createCard(board: HTMLElement) {
    const card = document.createElement("article");
    const label = document.createElement("span");
    const value = document.createElement("b");
    const unit = document.createElement("small");
    card.append(label, value, unit);
    board.append(card);
    return {card, label, value, unit};
}

function update(field: HTMLElement, value: string) {
    if (field.textContent !== value) field.textContent = value;
}

multplx.initialize(({preview}) => {
    const stamp = document.querySelector<HTMLElement>("#stamp")!;
    const board = document.querySelector("main")!;
    const count = document.querySelector<HTMLElement>("#count")!;
    const cards: ReturnType<typeof createCard>[] = [];
    function display({data, stale}: Snapshot<"public.readings">) {
        const feed = data && typeof data === "object" && !Array.isArray(data) ? data : null;
        const list = feed?.readings;
        const readings = Array.isArray(list) && list.length <= 64 && list.every(isReading) ? list : null;
        const n = readings?.length ?? 0;
        const title = n ? "Readings" : "No readings";
        board.dataset.stale = String(stale);
        update(stamp, readings ? (stale ? "Cached · " : "") + title + " · " + sourceDate(feed?.date) : "No data");
        update(count, n ? n + (n === 1 ? " item" : " items") : "");
        while (cards.length > n) cards.pop()!.card.remove();
        readings?.forEach((reading, i) => {
            const fields = cards[i] ??= createCard(board);
            update(fields.label, reading.label);
            update(fields.value, String(reading.value));
            update(fields.unit, reading.unit);
        });
    }
    if (preview) {
        stamp.textContent = "Readings load after activation";
        return;
    }
    // Registration during initialization is safe. Delivery starts after native acceptance.
    const unsubscribe = multplx.data.subscribe("public.readings", display);
    multplx.on("destroy", unsubscribe);
});
