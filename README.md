# Signals

**Your users tell you what's broken. Signals hands it to Familiar, and Familiar fixes it.**

```mermaid
flowchart LR
  A[Feedback<br/>Errors<br/>Crashes] --> B[Signals]
  B --> C{Familiar}
  C -->|already being fixed| D[Joins that fix]
  C -->|from you or your people| E[Fix starts now]
  C -->|from anyone else| F[Waits for your OK]
```

Ten people reporting one bug make one fix, not ten.

## Install

**Web, React Native, Node**

```sh
npm install @sigilcraft/signals
# or straight from GitHub
npm install github:sigilcraft/signals
```

```js
import { Signals } from "@sigilcraft/signals";

const signals = Signals.init({ key: "fpk_…" });
```

**iOS and Mac**

In Xcode, choose File › Add Package Dependencies and paste `https://github.com/sigilcraft/signals`.

```swift
import FamiliarSignals

Signals.start(key: "fpk_…")
```

Or skip all this: in Familiar, open the project and tap **Set up** under In app feedback. Your agent adds Signals to your app, key and all.

## Use

| To send | JavaScript | Swift |
|---|---|---|
| Feedback | `signals.feedback("The total is wrong")` | `await Signals.feedback("The total is wrong")` |
| With a picture | `signals.feedback(text, { screenshot })` | `await Signals.feedback(text, image: shot)` |
| An error | `signals.error(err)` | `await Signals.error(error)` |
| Where they are | `signals.screen("Checkout")` | `Signals.screen("Checkout")` |
| What they did | `signals.step("Tapped Pay")` | `Signals.step("Tapped Pay")` |

Uncaught errors and crashes are sent by themselves. So is everything that couldn't go out while offline.

## The drawing editor

Let people draw on what they see and say what to change. On iPhone, a screenshot opens it. On the web, ⌘⇧E does.

```swift
await Signals.startEditor(appName: "Ombu", from: user?.name)
```

```jsx
import { SignalsEditor } from "@sigilcraft/signals/react";
import "@sigilcraft/signals/style.css";

<SignalsEditor from={user?.name} listing={open} onListing={setOpen} />
```

`onSent` (on both) is called once a request has gone, for counting them in your own analytics.

On iPhone, `ChangeRequests.shared.state` can return a note about your app's own state. It's read once when the screenshot is taken and goes with the request as `context.state`, up to 2000 characters; nil or empty sends none.

It looks like Familiar out of the box: fine shades of white, hairlines, soft shadows and a black send button, in light and dark on iPhone, set in Söhne when your app has it and the system font otherwise. To match your own app instead, pass a `FeedbackStyle` in Swift, or set the `--fl-*` variables at the top of `style.css` on the web.

On iPhone, people can talk instead of typing: the mic in the field writes what they say as they say it, heard on the phone itself. It shows once your app's Info.plist says why it listens:

| Key | Needed for |
|---|---|
| `NSMicrophoneUsageDescription` | Every iPhone |
| `NSSpeechRecognitionUsageDescription` | iPhones before iOS 26 |

`listing` opens their list of requests, with where each stands and what the agent said. Each person sees only their own: what they sent from this install, or from anywhere once your app gives them a person token. You see everyone's. Put it behind a menu item.

## Who gets a fix right away

You do, and anyone you add under **People** on the project's screen in Familiar. Everyone else's feedback waits for your OK.

For Signals to know your own copy of the app is you, your server asks Familiar for a person token with the secret key, and hands it to that copy:

```sh
curl -X POST https://unique-minnow-651.convex.site/v1/signals/person \
  -H "Authorization: Bearer fsk_…"
# → { "token": "fpt_…" }
```

```js
await signals.setPerson(token); // null forgets it
```

```swift
Signals.setPerson(token) // nil forgets it
```

A name someone types is shown to you but never trusted.

## Keys

| Key | Where it goes | What it can do |
|---|---|---|
| `fpk_…` | Inside your app | Send |
| `fsk_…` | Your own servers only | Send, read, and start fixes right away |

## From anywhere else

Anything that can make a web request can send a signal:

```sh
curl https://unique-minnow-651.convex.site/v1/signals \
  -H "Authorization: Bearer fsk_…" \
  -d '{"kind": "error", "text": "Checkout failed"}'
```

<details>
<summary>Everything a signal can carry</summary>

`POST /v1/signals` with the key as a bearer token. Send JSON, or multipart with the JSON in `signal` and a picture in `screenshot` (PNG, JPEG, HEIC or WebP, up to 5 MB). Only `text` is required.

```json
{
  "id": "your own id, so sending twice is safe",
  "kind": "feedback | error | anomaly | report",
  "text": "what happened",
  "from": "a name they typed",
  "where": { "screen": "", "release": "", "device": "", "os": "", "platform": "" },
  "error": { "type": "", "message": "", "stack": "" },
  "trail": [{ "at": 1765843200000, "kind": "action", "text": "Tapped Pay" }],
  "fingerprint": "your tracker's issue id",
  "links": { "replay": "https://…" },
  "person": "fpt_… from POST /v1/signals/person"
}
```

The answer is `202 { "id", "status" }`. The status is `working` (a fix started), `waiting` (for your OK), `joined` (same problem as a fix already open) or `received` (still being compared).

</details>

## Developing

`npm install && npm test`. The Swift package builds with Xcode, or `swift build` on a Mac.

MIT license.
