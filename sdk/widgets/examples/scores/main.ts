import type { Game, Snapshot } from "../../index";

function scoreCard() {
    const card = document.createElement("article");
    const row = () => {
        const line = document.createElement("div");
        const name = document.createElement("span");
        const score = document.createElement("b");
        line.append(name, score);
        card.append(line);
        return {name, score};
    };
    const away = row(), home = row();
    const detail = document.createElement("small");
    card.append(detail);
    return {card, away, home, detail};
}

function update(field: HTMLElement, value: string) {
    if (field.textContent !== value) field.textContent = value;
}

function scheduleLabel({data, stale, error}: Snapshot<"nba.liveScores">) {
    if (!data) return error || "Scores unavailable";
    // Validate the calendar day in UTC, then display the source string unchanged.
    // asOf is the broker's fetch time and may fall on another day.
    const {date, games} = data;
    const time = /^\d{4}-\d{2}-\d{2}$/.test(date) ? Date.parse(date + "T00:00:00Z") : NaN;
    const valid = Number.isFinite(time) && new Date(time).toISOString().slice(0, 10) === date;
    const title = games.length ? "Schedule" : "No games";
    return (stale ? "Cached · " : "") + title + " · " + (valid ? date : "Date unavailable");
}

multplx.initialize(({preview}) => {
    const stamp = document.querySelector<HTMLElement>("#stamp")!;
    const board = document.querySelector("main")!;
    const count = document.querySelector<HTMLElement>("#count")!;
    const cards = new Map<Game["id"], ReturnType<typeof scoreCard>>();
    function display(result: Snapshot<"nba.liveScores">) {
        const games = result.data?.games ?? [];
        board.dataset.stale = String(result.stale);
        update(stamp, scheduleLabel(result));
        update(count, games.length ? games.length + (games.length === 1 ? " game" : " games") : "");
        const ids = new Set(games.map(game => game.id));
        for (const [id, entry] of cards) {
            if (ids.has(id)) continue;
            entry.card.remove();
            cards.delete(id);
        }
        for (const game of games) {
            const entry = cards.get(game.id) ?? scoreCard();
            if (!cards.has(game.id)) {
                cards.set(game.id, entry);
                board.append(entry.card);
            }
            for (const team of ["away", "home"] as const) {
                update(entry[team].name, game[team].team);
                update(entry[team].score, String(game[team].score));
            }
            update(entry.detail, game.status);
        }
    }
    if (preview) {
        stamp.textContent = "Scores load after activation";
        return;
    }
    // Registration during initialization is safe. Delivery starts after native acceptance.
    const unsubscribe = multplx.data.subscribe("nba.liveScores", display);
    multplx.on("destroy", unsubscribe);
});
