# Signals

Feedback and errors from any app, straight to Familiar. One call sends one signal. Familiar turns it into work on the project, or joins it to work already under way on the same problem, so ten people reporting one bug make one fix.

## JavaScript (web, React Native, Node)

```sh
npm install @familiar/signals
```

```js
import { Signals } from "@familiar/signals";

const signals = Signals.init({ key: "fpk_…", release: "1.4 (31)" });
signals.screen("Checkout");               // where they are, kept for the trail
signals.step("Tapped Pay");               // what they did, kept for the trail
signals.feedback("The total is wrong", { screenshot: blob });
signals.error(err);                       // uncaught errors are sent by themselves
```

## Swift (iOS, macOS)

In Xcode, File > Add Package Dependencies, `https://github.com/sigilcraft/signals`, product `FamiliarSignals`. Then:

```swift
import FamiliarSignals

Signals.start(key: "fpk_…")
Signals.screen("Checkout")
await Signals.feedback("The total is wrong", image: screenshot)
await Signals.error(error)   // crashes are kept and sent at the next launch
```

## Anything else

```sh
curl https://unique-minnow-651.convex.site/v1/signals \
  -H "Authorization: Bearer fsk_…" -H "Content-Type: application/json" \
  -d '{"kind":"error","text":"Checkout failed","fingerprint":"posthog:123"}'
```

## Keys

`fpk_` keys are publishable: they go inside apps and can only send. `fsk_` keys are secret: keep them on your own servers and trackers. What they send runs right away, as the owner's own.

## Who runs right away

A signal from the project's owner, or from anyone on the project's People list, starts work at once. Everything else waits for the owner's OK. Who sent it has to be proven, never typed: either they sign in with Familiar (`signals.signInUrl` and `finishSignIn` in JavaScript, `Signals.signIn(returnScheme:)` in Swift), or an app that already knows them, like Familiar itself, gets a token for them and calls `setPerson`.

## Signals that can't be sent

Offline or unreachable, a signal waits in storage and goes out later with the same id, so it's never counted twice. The same error is sent at most once a minute, and no more than twenty errors a minute in all.

## The shape

`POST /v1/signals`, key as a bearer token, `Signals-Version: 2026-12-15`. JSON, or multipart with the JSON in `signal` and a picture in `screenshot` (PNG, JPEG, HEIC or WebP, at most 5 MB).

```json
{
  "id": "your id, so sending it twice is safe",
  "kind": "feedback | error | anomaly | report",
  "text": "what happened",
  "from": "a name they typed (shown, never trusted)",
  "where": { "screen": "", "release": "", "device": "", "os": "", "platform": "" },
  "error": { "type": "", "message": "", "stack": "" },
  "trail": [{ "at": 1765843200000, "kind": "action", "text": "Tapped Pay" }],
  "fingerprint": "your tracker's issue id",
  "links": { "replay": "https://…" },
  "person": "fpt_… from Sign in with Familiar"
}
```

Only `text` is required. The answer is `202 { "id", "status" }`, where status is `working` (an agent took it), `waiting` (for the owner's OK), `joined` (the same problem as open work) or `received` (being compared with open work).

## Developing

`cd js && npm install && npm test`. The Swift package builds with Xcode or `swift build` on a Mac.
