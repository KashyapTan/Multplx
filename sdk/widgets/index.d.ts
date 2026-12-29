/** The host installs this API before the widget's first script. */
export type Surface = "widget" | "expanded" | "sidebar" | "chat" | "composer" | "workspace" | "window" | "inspector";
export type PublicSource = `public.${string}`;
export type Source = keyof Projections;
export type Permission = Source | "storage" | "agent.draft" | "notifications.propose" | "window.open";
export type Manifest = {
    id: string;
    name: string;
    sdkVersion: 1;
    surfaces: Surface[];
    permissions: Permission[];
    sources?: { name: PublicSource; url: `https://${string}` }[];
};

export type Context = Readonly<{ preview: boolean; theme: "light" | "dark"; surface: Surface }>;
export type Lifecycle = "mount" | "suspend" | "resume" | "destroy" | "change" | "ready";
export type Unsubscribe = () => void;
export type JSONValue = string | number | boolean | null | JSONValue[] | { [key: string]: JSONValue };
export type Stored = { revision: number; value: JSONValue };
export type Team = { team: string; score: number };
export type Game = { id: string; status: string; period: number; clock: string; home: Team; away: Team };
export type Issue = { key: string; summary: string; status: string };
export type Projections = {
    [key: PublicSource]: JSONValue;
    "nba.liveScores": { date: string; games: Game[] };
    "jira.assigned": { issues: Issue[] };
    "git.changes": { staged: number; added: number; modified: number; deleted: number; other: number };
    "workspace.summary": { agents: number; pending: number; projects: number; active: number };
};
export type Snapshot<K extends Source> = {
    version: number;
    asOf: number | null;
    stale: boolean;
    data: Projections[K] | null;
    error?: string;
    retry_after_ms: number;
};
type Proposal = Promise<{ accepted: boolean }>;
export interface WidgetSDK {
    readonly preview: boolean;
    readonly surface: Surface | undefined;
    readonly theme: Context["theme"] | undefined;
    /** Register once before load. Await only storage reads here. Live subscriptions may be registered. */
    initialize(fn: (context: Context) => void | Promise<void>): void;
    /** Use "ready" for live operations after native acceptance. Always check context.preview first. */
    on(event: Lifecycle, listener: (context: Context) => void): Unsubscribe;
    readonly storage: {
        /** A live sibling saved. Reread when clean. The revision alone cannot be used to rebase edits. */
        onChange(listener: (revision: number) => void): Unsubscribe;
        read(): Promise<Stored>;
        /** A confirmed revision mismatch rejects with error.code === "storage_conflict". */
        write(expectedRevision: number, value: JSONValue): Promise<Stored>;
    };
    readonly data: {
        read<K extends Source>(name: K): Promise<Snapshot<K>>;
        /** During live initialization this registers immediately and starts delivery after "ready". */
        subscribe<K extends Source>(name: K, callback: (snapshot: Snapshot<K>) => void): Unsubscribe;
    };
    readonly http: { get<K extends "nba.liveScores" | PublicSource>(name: K): Promise<Snapshot<K>> };
    readonly mcp: { call(name: "jira.assigned"): Promise<Snapshot<"jira.assigned">> };
    readonly cli: { run(name: "git.changes"): Promise<Snapshot<"git.changes">> };
    readonly workspace: { summary(): Promise<Snapshot<"workspace.summary">> };
    readonly agent: { draft(text: string): Proposal };
    readonly window: { open(): Proposal };
    readonly notifications: { propose(text: string): Proposal };
}

declare global {
    const multplx: WidgetSDK;
}
