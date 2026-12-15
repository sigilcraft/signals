import { describe, expect, test } from "vitest";
import { Signals, VERSION, type Signal } from "../src/index";

/** A stand-in for Familiar's `POST /v1/signals`: the key, the shape, the same id twice, and who runs right away. */
function familiar() {
  const got: { signal: Signal; screenshot?: Blob; headers: Headers }[] = [];
  let offline = false;
  let down = false;
  const fetch = (async (url: string, init: RequestInit) => {
    if (offline) throw new TypeError("Network request failed");
    expect(new URL(url).pathname).toBe("/v1/signals");
    if (down) return new Response("", { status: 503 });
    const headers = new Headers(init.headers);
    if (headers.get("authorization") !== "Bearer fpk_good") return Response.json({ error: "Signals are turned off for this app" }, { status: 403 });
    let signal: Signal;
    let screenshot: Blob | undefined;
    if (init.body instanceof FormData) {
      signal = JSON.parse(init.body.get("signal") as string);
      screenshot = init.body.get("screenshot") as Blob;
    } else signal = JSON.parse(init.body as string);
    if (!got.some((g) => g.signal.id === signal.id)) got.push({ signal, screenshot, headers });
    return Response.json({ id: signal.id, status: signal.person === "fpt_owner" ? "working" : "waiting" }, { status: 202 });
  }) as unknown as typeof globalThis.fetch;
  return { got, fetch, setOffline: (v: boolean) => { offline = v; }, setDown: (v: boolean) => { down = v; } };
}

function store() {
  const m = new Map<string, string>();
  return { m, storage: { getItem: (k: string) => m.get(k) ?? null, setItem: (k: string, v: string) => void m.set(k, v), removeItem: (k: string) => void m.delete(k) } };
}

const make = (f: ReturnType<typeof familiar>, s = store(), key = "fpk_good") =>
  new Signals({ key, host: "https://familiar.test/", release: "2.0 (7)", captureErrors: false, fetch: f.fetch, storage: s.storage });

describe("Signals", () => {
  test("feedback goes in one shape, with where it happened and what came before", async () => {
    const f = familiar();
    const signals = make(f);
    signals.screen("Checkout");
    signals.step("Tapped Pay");
    expect(await signals.feedback("The total is wrong", { from: "Ana" })).toMatchObject({ ok: true, status: "waiting" });
    const [{ signal, headers }] = f.got;
    expect(headers.get("signals-version")).toBe(VERSION);
    expect(signal).toMatchObject({
      kind: "feedback", text: "The total is wrong", from: "Ana",
      where: { screen: "Checkout", release: "2.0 (7)", platform: "server", via: "signals-js" },
      trail: [{ kind: "screen", text: "Opened Checkout" }, { kind: "action", text: "Tapped Pay" }],
    });
    expect(signal.id).toMatch(/^sig_/);
  });

  test("a screenshot goes as multipart beside the signal", async () => {
    const f = familiar();
    await make(f).feedback("Make the button bigger", { screenshot: new Blob([new Uint8Array([137, 80, 78, 71])], { type: "image/png" }) });
    expect(f.got[0].screenshot?.type).toBe("image/png");
    expect(f.got[0].signal.text).toBe("Make the button bigger");
  });

  test("errors carry their stack, and the same one goes once a minute", async () => {
    const f = familiar();
    const signals = make(f);
    const boom = new TypeError("Cannot read properties of undefined (reading 'total')");
    expect(await signals.error(boom)).toMatchObject({ ok: true });
    expect(await signals.error(boom)).toMatchObject({ ok: false, error: "Sent recently" });
    expect(await signals.error("A string thrown")).toMatchObject({ ok: true });
    expect(f.got[0].signal).toMatchObject({ kind: "error", error: { type: "TypeError", message: boom.message } });
    expect(f.got[0].signal.error!.stack).toContain("TypeError");
  });

  test("offline or down, a signal waits and goes later with the same id, once", async () => {
    const f = familiar();
    const s = store();
    const signals = make(f, s);
    f.setOffline(true);
    const queued = await signals.feedback("Coupons don't apply");
    expect(queued).toMatchObject({ ok: true, status: "queued" });
    f.setOffline(false);
    f.setDown(true);
    await signals.flush();
    expect(JSON.parse(s.m.get("familiar.signals.queue")!)).toHaveLength(1);
    f.setDown(false);
    // A new start of the app finds it and sends it.
    await make(f, s).flush();
    expect(s.m.has("familiar.signals.queue")).toBe(false);
    expect(f.got.map((g) => g.signal.id)).toEqual([queued.id]);
  });

  test("the person token is kept, sent with every signal, and cleared on sign out", async () => {
    const f = familiar();
    const s = store();
    await make(f, s).setPerson("fpt_owner");
    const signals = make(f, s);
    expect(await signals.feedback("Bigger start button")).toMatchObject({ status: "working" });
    await signals.setPerson(null);
    expect(await signals.feedback("Smaller start button")).toMatchObject({ status: "waiting" });
    expect(s.m.has("familiar.signals.person")).toBe(false);
  });

  test("every signal carries this install's id, made once and kept across launches", async () => {
    const f = familiar();
    const s = store();
    const first = make(f, s);
    await first.feedback("One");
    await make(f, s).feedback("Two");
    await make(f).feedback("Elsewhere");
    const [one, two, elsewhere] = f.got.map((g) => g.signal.install);
    expect(one).toMatch(/^in_/);
    expect(two).toBe(one);
    expect(await first.install()).toBe(one);
    expect(elsewhere).not.toBe(one);
  });

  test("Sign in with Familiar: the address to go to, and the token from the way back", async () => {
    const f = familiar();
    const signals = make(f);
    const url = new URL(signals.signInUrl("ombu://signals", "abc"));
    expect(url.origin + url.pathname).toBe("https://familiar.test/v1/signals/signin");
    expect(Object.fromEntries(url.searchParams)).toEqual({ key: "fpk_good", return: "ombu://signals", state: "abc" });
    expect(await signals.finishSignIn("ombu://signals?token=fpt_owner&email=me%40example.com&state=abc")).toEqual({ email: "me@example.com", state: "abc" });
    expect(await signals.finishSignIn("ombu://signals?error=denied&state=abc")).toEqual({ error: "denied", state: "abc" });
    expect(await signals.feedback("Hi")).toMatchObject({ status: "working" });
  });

  test("a wrong key is dropped, not kept for later", async () => {
    const f = familiar();
    const s = store();
    expect(await make(f, s, "fpk_wrong").feedback("Hello")).toMatchObject({ ok: false, status: "dropped", error: "Signals are turned off for this app" });
    expect(s.m.has("familiar.signals.queue")).toBe(false);
  });
});
