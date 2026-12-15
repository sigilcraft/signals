/**
 * Signals: feedback and errors from any app, straight to Familiar.
 *
 *   import { Signals } from "@sigilcraft/signals";
 *   const signals = Signals.init({ key: "fpk_…" });
 *   signals.feedback("The timer skips a second");
 *
 * Every call sends one signal to `POST /v1/signals`: words, where it happened, what happened just before, and who sent
 * it when they're known. Familiar turns it into work on the project, or joins it to work already under way on the same
 * problem. Nothing here decides that; the app only says what it saw.
 *
 * Works in browsers, React Native and Node 18+, with no dependencies. Signals that can't be sent (offline, Familiar
 * unreachable) wait in storage and go out with the next one, each with the same id, so none is ever counted twice.
 */

/** The shape version this package speaks (the server's `Signals-Version`). */
export const VERSION = "2026-12-15";
export const DEFAULT_HOST = "https://unique-minnow-651.convex.site";
/** Familiar's Convex address, which the editor and its list talk to. */
export const DEFAULT_APP_HOST = "https://unique-minnow-651.convex.cloud";

export type Kind = "feedback" | "error" | "anomaly" | "report";

/** Where it happened. Everything is optional; the package fills in what it can find. */
export type Where = { screen?: string; release?: string; device?: string; os?: string; platform?: string; via?: string };

export type Step = { at?: number; kind?: string; text: string };

/** The wire shape (convex/signals.ts `signal`). */
export type Signal = {
  id: string;
  kind: Kind;
  text: string;
  from?: string;
  where?: Where;
  error?: { type?: string; message?: string; stack?: string };
  trail?: Step[];
  fingerprint?: string;
  links?: Record<string, string>;
  person?: string;
  /** This install of the app, so whoever sent it sees it in their list here. */
  install?: string;
};

/**
 * What became of a signal. `working`: an agent took it. `waiting`: it's on the owner's list to approve. `joined`: it's
 * the same problem as work already open. `received`: being compared with open work. `queued`: not sent yet, will be.
 * `dropped`: refused (a bad or revoked key, or nothing to say); it won't be retried.
 */
export type Result =
  | { ok: true; id: string; status: "working" | "waiting" | "joined" | "received" | "queued" }
  | { ok: false; id: string; status: "dropped"; error: string };

/** Anything with localStorage's three methods, sync or async (AsyncStorage in React Native). */
export type Storage = {
  getItem(key: string): string | null | Promise<string | null>;
  setItem(key: string, value: string): void | Promise<void>;
  removeItem(key: string): void | Promise<void>;
};

export type Options = {
  /** The project's key. A publishable `fpk_` key in apps; a secret `fsk_` key only on your own servers. */
  key: string;
  /** Familiar's address. */
  host?: string;
  /** Your app's version, sent with every signal so fixes land on the right build. */
  release?: string;
  /** "web", "ios", "android", "server"… Found by itself when left out. */
  platform?: string;
  /** Send uncaught errors and unhandled promise rejections by themselves. Default true. */
  captureErrors?: boolean;
  /** Where signals that couldn't be sent wait. Default localStorage when there is one, else memory. */
  storage?: Storage | null;
  /** How many steps of the trail to keep. Default 30. */
  trailSize?: number;
  /** A fetch to use instead of the global one. */
  fetch?: typeof fetch;
  /** Called with each result, for logging. */
  onResult?: (r: Result, s: Signal) => void;
};

export type Extra = {
  /** The screen or page, when it isn't the one last given to `screen()`. */
  screen?: string;
  /** A name they typed. Shown to the owner, never trusted: only a person token is. */
  from?: string;
  /** A picture of what they saw, drawn on or not. PNG, JPEG, HEIC or WebP, at most 5 MB. */
  screenshot?: Blob;
  /** Your own id for this signal, to make resending it safe. */
  id?: string;
  /** Your tracker's grouping (a Sentry or PostHog issue id): Familiar never splits what it already merged. */
  fingerprint?: string;
  /** Where to see more: a replay, the issue in your tracker. https only. */
  links?: Record<string, string>;
};

const QUEUE = "familiar.signals.queue";
const PERSON = "familiar.signals.person";
const INSTALL = "familiar.signals.install";
const MAX_QUEUED = 50;
/** The same error is sent once a minute at most, and no more than this many errors a minute in all. */
const SAME_ERROR_MS = 60_000;
const ERRORS_PER_MINUTE = 20;

const memory = (): Storage => {
  const m = new Map<string, string>();
  return { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => void m.set(k, v), removeItem: (k) => void m.delete(k) };
};

const g = globalThis as any;

function newId() {
  if (g.crypto?.randomUUID) return `sig_${g.crypto.randomUUID()}`;
  return `sig_${Date.now().toString(36)}${Math.random().toString(36).slice(2, 12)}`;
}

function guessPlatform() {
  if (g.navigator?.product === "ReactNative") return g.nativePlatform ?? "react-native";
  if (typeof g.document !== "undefined") return "web";
  if (g.process?.versions?.node) return "server";
  return undefined;
}

function guessScreen() {
  return typeof g.location?.href === "string" ? `${g.location.pathname ?? ""}${g.location.hash ?? ""}` || undefined : undefined;
}

function guessDevice() {
  const ua = g.navigator?.userAgent;
  return typeof ua === "string" && ua ? ua.slice(0, 200) : undefined;
}

/** An error, whatever was thrown. */
function errorOf(e: unknown): { type?: string; message: string; stack?: string } {
  if (e instanceof Error) return { type: e.name, message: e.message || e.name, stack: e.stack };
  if (e && typeof e === "object" && "message" in e) return { type: (e as any).name, message: String((e as any).message), stack: (e as any).stack };
  return { message: typeof e === "string" ? e : JSON.stringify(e) ?? String(e) };
}

export class Signals {
  private static shared: Signals | null = null;

  /** Starts Signals for this app; the instance is also `Signals.current`. */
  static init(options: Options) {
    Signals.shared?.close();
    Signals.shared = new Signals(options);
    return Signals.shared;
  }

  /** The instance `init` made, if any. */
  static get current() {
    return Signals.shared;
  }

  readonly host: string;
  private readonly key: string;
  private readonly storage: Storage;
  private readonly send: typeof fetch;
  private trail: Step[] = [];
  private where: Where = {};
  private person: string | null | undefined;
  private recent = new Map<string, number>();
  private errorTimes: number[] = [];
  private flushing: Promise<void> | null = null;
  private undo: (() => void)[] = [];
  private personListeners = new Set<(token: string | null) => void>();

  private readonly options: Options;

  constructor(options: Options) {
    this.options = options;
    if (!options.key) throw new Error("Signals needs the project's key");
    this.key = options.key;
    this.host = (options.host ?? DEFAULT_HOST).replace(/\/+$/, "");
    this.storage = options.storage ?? (g.localStorage ? g.localStorage : memory());
    const f = options.fetch ?? g.fetch;
    if (!f) throw new Error("Signals needs fetch");
    this.send = f.bind(g);
    this.where = { release: options.release, platform: options.platform ?? guessPlatform(), device: guessDevice(), via: "signals-js" };
    if (options.captureErrors !== false) this.captureErrors();
    if (typeof g.addEventListener === "function") {
      const online = () => void this.flush();
      g.addEventListener("online", online);
      this.undo.push(() => g.removeEventListener?.("online", online));
    }
    void this.flush();
  }

  /** Something someone said about the app. */
  feedback(text: string, extra: Extra = {}) {
    return this.signal("feedback", text, extra);
  }

  /** An error the app caught. Uncaught ones are sent by themselves unless `captureErrors` is off. */
  error(error: unknown, extra: Extra = {}) {
    const e = errorOf(error);
    const id = extra.id ?? newId();
    if (!this.allowError(e)) return Promise.resolve<Result>({ ok: false, id, status: "dropped", error: "Sent recently" });
    return this.signal("error", e.message, { ...extra, id }, { error: e });
  }

  /** Something that looks wrong without anyone saying so: a drop in signups, a page gone slow. */
  anomaly(text: string, extra: Extra = {}) {
    return this.signal("anomaly", text, extra);
  }

  /** The screen they're on now. Sent with everything after, and kept in the trail. */
  screen(name: string) {
    this.where.screen = name;
    this.step(`Opened ${name}`, "screen");
  }

  /** Something that happened, kept for the next signal's trail ("Tapped Pay", "Loaded 3 items"). */
  step(text: string, kind = "action") {
    this.trail.push({ at: Date.now(), kind, text: text.slice(0, 300) });
    const n = this.options.trailSize ?? 30;
    if (this.trail.length > n) this.trail.splice(0, this.trail.length - n);
  }

  /**
   * Who's using the app, as Familiar knows them: the token from Sign in with Familiar, or one your own backend got
   * for them. With it, the owner's list of people decides whether what they send runs right away. Null signs out.
   */
  async setPerson(token: string | null) {
    this.person = token;
    this.personListeners.forEach((l) => l(token));
    if (token) await this.storage.setItem(PERSON, token);
    else await this.storage.removeItem(PERSON);
  }

  /**
   * Where to send someone to Sign in with Familiar. They come back to `returnTo` with `?token=…&email=…&state=…`;
   * give that address to `finishSignIn`. `returnTo` must be on the project's list of return addresses (your app's
   * scheme, like `ombu://signals`), or a loopback address for a command line tool.
   */
  signInUrl(returnTo: string, state?: string) {
    const q = new URLSearchParams({ key: this.key, return: returnTo });
    if (state) q.set("state", state);
    return `${this.host}/v1/signals/signin?${q}`;
  }

  /** Keeps the person from the address Sign in with Familiar came back to. Returns who they are, or why not. */
  async finishSignIn(url: string): Promise<{ email: string; state?: string } | { error: string; state?: string }> {
    const q = new URL(url).searchParams;
    const state = q.get("state") ?? undefined;
    const token = q.get("token");
    if (!token) return { error: q.get("error") ?? "No token", state };
    await this.setPerson(token);
    return { email: q.get("email") ?? "", state };
  }

  /** Sends uncaught errors and unhandled rejections by themselves. Returns a function that stops it. */
  captureErrors() {
    const stops: (() => void)[] = [];
    if (typeof g.addEventListener === "function" && typeof g.document !== "undefined") {
      const onError = (ev: any) => void this.error(ev?.error ?? ev?.message ?? "Unknown error");
      const onRejection = (ev: any) => void this.error(ev?.reason ?? "Unhandled rejection");
      g.addEventListener("error", onError);
      g.addEventListener("unhandledrejection", onRejection);
      stops.push(() => { g.removeEventListener("error", onError); g.removeEventListener("unhandledrejection", onRejection); });
    } else if (g.ErrorUtils?.getGlobalHandler) {
      // React Native: send, then let the app's own handler (the red screen, or the crash) carry on.
      const previous = g.ErrorUtils.getGlobalHandler();
      g.ErrorUtils.setGlobalHandler((e: unknown, fatal?: boolean) => {
        void this.error(e);
        previous?.(e, fatal);
      });
      stops.push(() => g.ErrorUtils.setGlobalHandler(previous));
    } else if (g.process?.on) {
      const onError = (e: unknown) => void this.error(e);
      g.process.on("unhandledRejection", onError);
      stops.push(() => g.process.off?.("unhandledRejection", onError));
    }
    const stop = () => stops.forEach((s) => s());
    this.undo.push(stop);
    return stop;
  }

  /** Sends whatever is still waiting. Safe to call any time; it runs once at a time. */
  flush(): Promise<void> {
    this.flushing ??= this.drain().finally(() => { this.flushing = null; });
    return this.flushing;
  }

  /** The project's key, for the editor. */
  get projectKey() {
    return this.key;
  }

  /**
   * This install's id, made once and kept: the request list shows each person what they sent from here, and (signed in
   * with Familiar) from anywhere. Nobody else's.
   */
  async install() {
    if (!this.installId) {
      const kept = await this.storage.getItem(INSTALL);
      this.installId = kept ?? newId().replace(/^sig_/, "in_");
      if (!kept) await this.storage.setItem(INSTALL, this.installId);
    }
    return this.installId;
  }

  /** Calls back with who's signed in now and whenever it changes; returns a function that stops it. */
  onPerson(listener: (token: string | null) => void) {
    this.personListeners.add(listener);
    void this.personToken().then((t) => this.personListeners.has(listener) && listener(t ?? null));
    return () => void this.personListeners.delete(listener);
  }

  /** Stops capturing errors and listening for the network. */
  close() {
    this.undo.forEach((u) => u());
    this.undo = [];
  }

  private allowError(e: { message: string; stack?: string }) {
    const now = Date.now();
    const shape = `${e.message}\n${(e.stack ?? "").split("\n").slice(0, 3).join("\n")}`;
    const last = this.recent.get(shape);
    if (last && now - last < SAME_ERROR_MS) return false;
    this.errorTimes = this.errorTimes.filter((t) => now - t < 60_000);
    if (this.errorTimes.length >= ERRORS_PER_MINUTE) return false;
    this.recent.set(shape, now);
    if (this.recent.size > 100) this.recent.delete(this.recent.keys().next().value!);
    this.errorTimes.push(now);
    return true;
  }

  private installId?: string;

  private async personToken() {
    if (this.person === undefined) this.person = (await this.storage.getItem(PERSON)) ?? null;
    return this.person ?? undefined;
  }

  private async signal(kind: Kind, text: string, extra: Extra, more: Partial<Signal> = {}): Promise<Result> {
    const where: Where = { ...this.where, screen: extra.screen ?? this.where.screen ?? guessScreen() };
    const s: Signal = {
      id: extra.id ?? newId(),
      kind,
      text: text.slice(0, 8000),
      from: extra.from,
      where: Object.fromEntries(Object.entries(where).filter(([, v]) => v)) as Where,
      trail: this.trail.length ? [...this.trail] : undefined,
      fingerprint: extra.fingerprint,
      links: extra.links,
      person: await this.personToken(),
      install: await this.install(),
      ...more,
    };
    const r = await this.post(s, extra.screenshot);
    // Kept to send later, without the picture: too big to keep, and what they said matters most.
    if (r === "retry") {
      await this.enqueue(s);
      void this.flush();
      return this.report({ ok: true, id: s.id, status: "queued" }, s);
    }
    return this.report(r, s);
  }

  private report(r: Result, s: Signal) {
    this.options.onResult?.(r, s);
    return r;
  }

  /** One signal to Familiar: its result, or "retry" when it may go through later. */
  private async post(s: Signal, screenshot?: Blob): Promise<Result | "retry"> {
    let res: Response;
    try {
      const headers: Record<string, string> = { Authorization: `Bearer ${this.key}`, "Signals-Version": VERSION };
      let body: BodyInit;
      if (screenshot && typeof g.FormData === "function") {
        const form = new g.FormData();
        form.append("signal", JSON.stringify(s));
        form.append("screenshot", screenshot);
        body = form;
      } else {
        headers["Content-Type"] = "application/json";
        body = JSON.stringify(s);
      }
      res = await this.send(`${this.host}/v1/signals`, { method: "POST", headers, body });
    } catch {
      return "retry";
    }
    if (res.status === 429 || res.status >= 500) return "retry";
    const json = (await res.json().catch(() => ({}))) as { id?: string; status?: string; error?: string };
    if (res.ok) return { ok: true, id: s.id, status: (json.status ?? "received") as "received" };
    return { ok: false, id: s.id, status: "dropped", error: json.error ?? `HTTP ${res.status}` };
  }

  private async read(): Promise<Signal[]> {
    try {
      const q = JSON.parse((await this.storage.getItem(QUEUE)) ?? "[]");
      return Array.isArray(q) ? q : [];
    } catch {
      return [];
    }
  }

  private async write(q: Signal[]) {
    if (q.length) await this.storage.setItem(QUEUE, JSON.stringify(q.slice(-MAX_QUEUED)));
    else await this.storage.removeItem(QUEUE);
  }

  private async enqueue(s: Signal) {
    const q = await this.read();
    if (!q.some((x) => x.id === s.id)) q.push(s);
    await this.write(q);
  }

  private async drain() {
    let q = await this.read();
    while (q.length) {
      const r = await this.post(q[0]);
      if (r === "retry") return;
      this.report(r, q[0]);
      // Re-read: another tab or call may have added to it meanwhile.
      q = (await this.read()).filter((x) => x.id !== q[0].id);
      await this.write(q);
    }
  }
}

export default Signals;
