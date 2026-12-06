# MetaClaude

Look at a question through Ray-Ban Meta glasses, trigger a capture, and hear Claude's answer in the glasses.

```
Glasses camera ──(Meta DAT SDK 1.0.1)──▶ iPhone app ──(HTTPS/LAN, bearer token)──▶ backend ──▶ Claude Messages API (vision)
                                            │                                                         │
Glasses speakers ◀──(Bluetooth A2DP)── AVSpeechSynthesizer ◀────────────── answer JSON ◀─────────────┘
```

- `ios/`: SwiftUI app built on Meta's official CameraAccess sample lifecycle (registration, `DeviceSession` → `Camera`/`Stream`, permission prompts, firmware/app update prompts, background teardown).
- `backend/`: minimal Node.js/TypeScript proxy that holds the Anthropic key and calls Claude.

## Requirements

| | Version |
|---|---|
| macOS / CPU | 26.x, Apple silicon |
| Xcode | 26.4+ (built with 27.1), license accepted, selected with `xcode-select` |
| iOS device | iOS 17.2+, Developer Mode on, trusted Mac |
| Node.js | 22+ (tested with 26) |
| Meta | Meta AI app, glasses paired, **Developer Mode** on (Meta AI › Settings › your glasses) |
| Anthropic | An API key with credit, in `backend/.env` |

## 1. One-time Mac setup

```sh
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
sudo xcodebuild -license accept
sudo xcodebuild -runFirstLaunch
```

## 2. Backend

```sh
cd backend
npm install
cp .env.example .env        # already done if .env exists
# edit .env: set ANTHROPIC_API_KEY. APP_AUTH_TOKEN was generated for you.
npm test                    # 20 unit tests, no network
npm start                   # listens on 0.0.0.0:3001
npm run smoke               # posts fixtures/biology-question.jpg to the running server
```

Environment variables (`backend/.env.example`):

| Variable | Default | Purpose |
|---|---|---|
| `ANTHROPIC_API_KEY` | none | Claude API key. Only read by the backend. |
| `ANTHROPIC_MODEL` | `claude-opus-5-5` | Any vision-capable Claude model ID. |
| `ANTHROPIC_EFFORT` | `low` | `low`/`medium`/`high`; low keeps spoken answers fast. |
| `PORT` | `3001` | |
| `APP_AUTH_TOKEN` | required | Shared secret the app sends as `Authorization: Bearer …`. The server refuses to start without it. |
| `ALLOW_MOCK_FALLBACK` | `true` | If the key is missing/rejected or out of credit, return a clearly labeled **MOCK** answer plus the real error in `diagnostics`. |
| `MOCK_CLAUDE` | `false` | Always return the mock answer. |
| `RATE_LIMIT_PER_MINUTE` | `20` | Per-client limit on `/v1/analyze`. |
| `MAX_IMAGE_BYTES` | 5 MB | Upload limit. |
| `CLAUDE_TIMEOUT_MS` / `CLAUDE_MAX_RETRIES` | 45000 / 2 | SDK timeout and retries (429/5xx/connection). |
| `TLS_CERT_PATH` / `TLS_KEY_PATH` | none | Serve HTTPS directly. |

API:

- `GET /health`: liveness, model, and whether a key is set (never the key itself).
- `POST /v1/analyze`: body is the raw JPEG/PNG (`Content-Type: image/jpeg`). Headers: `Authorization: Bearer <APP_AUTH_TOKEN>`, `X-Answer-Mode: answer_only|short|detailed`, `X-Capture-Id` (optional; duplicate submissions share one Claude call). Response: `{ answer, spokenText, mode, model, mock, usage, latencyMs, diagnostics? }`. Errors: `{ error: { code, message, retryable, recovery } }`, where code is one of `anthropic_auth`, `anthropic_credit`, `anthropic_rate_limit`, `anthropic_timeout`, `anthropic_overloaded`, `empty_response`, `refused`, `invalid_image`, `image_too_large`, `unauthorized`, ….

The Claude request uses the vision content block (`{type:"image", source:{type:"base64"}}`) plus the study-assistant system prompt in `backend/src/prompt.ts`, with server-side refusal fallback (`fallbacks: "default"`) enabled.

### Reaching the backend from the iPhone

`localhost` on the phone is the phone. Choose one:

1. **Same Wi-Fi (default for development).** Use `http://<Mac-name>.local:3001` or `http://<Mac-LAN-IP>:3001`. iOS permits plain HTTP only to local-network hosts (`NSAllowsLocalNetworking`). Requests are bearer-authenticated but **not encrypted** on the LAN. Use this only on a network you trust. iOS asks for Local Network permission the first time.
2. **HTTPS anywhere (recommended for pocket use / cellular).** Put the backend behind a TLS tunnel or host, e.g. `cloudflared tunnel --url http://localhost:3001` (creates a public HTTPS URL protected by `APP_AUTH_TOKEN`), Tailscale (`tailscale serve`), or deploy `backend/` to any Node host with HTTPS. This exposes an endpoint beyond your LAN, so it is not set up automatically.

## 3. iOS app

```sh
cd ios
xcodegen generate                         # project.yml → MetaClaude.xcodeproj (already generated)
open MetaClaude.xcodeproj
```

Optionally seed the backend settings at build time (git-ignored):

```sh
cp Config/Secrets.xcconfig.example Config/Secrets.xcconfig   # then edit
```

Otherwise enter the URL and token in the app under **Settings › Backend**. The token is stored in the Keychain. The Anthropic key is never in the app.

Signing uses team `78978HS7HB` with automatic provisioning and bundle ID `com.daksheshkaki.metaclaude`. Build from the command line:

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcodebuild -project MetaClaude.xcodeproj -scheme MetaClaude -destination 'platform=iOS Simulator,name=iPhone 17' test
xcodebuild -project MetaClaude.xcodeproj -scheme MetaClaude -destination 'id=<UDID>' -allowProvisioningUpdates build
xcrun devicectl device install app --device <UDID> <DerivedData>/Build/Products/Debug-iphoneos/MetaClaude.app
```

On first install, trust the developer certificate on the phone: **Settings › General › VPN & Device Management**.

## 4. Using it

1. Start the backend. In the app, open **Settings**, set the backend, and tap **Test connection**.
2. Tap **Connect Glasses**. Meta AI opens; approve MetaClaude and you return automatically.
3. Tap **Start Session**. This connects and starts the preview automatically. The first time, approve camera access in Meta AI (choose **Allow always**).
4. Check **Audio Output: Ray-Bans** on the status card. If it says iPhone, follow the on-screen hint or use the route picker.
5. Look at a question and press **Capture and Ask**, or press the glasses **capture button** if Inputs is approved (see table). MetaClaude captures, plays a short cue, uploads, and speaks the answer automatically. **Stop Speech** / **Replay Answer** are on the main screen.

Answer style (Answer Only / Answer + Short Explanation / Detailed), speaking rate, the cue, and the experimental options are in Settings. Diagnostics (timings, route changes, mock/real answers, errors) are at the bottom of Settings. Logs never include image data, the app token, or the Anthropic key.

**Overlap policy:** a trigger while a photo is still being captured is ignored. A trigger while analyzing or speaking cancels that request and speech and starts a fresh capture. Triggers less than 1 s apart count as one.

Debug builds have a 🐞 menu with MockDeviceKit glasses (camera returns a bundled biology question), injected capture-button presses, disconnect simulation, and "send fixture to Claude".

## Feature availability (Meta Wearables DAT SDK 1.0.1)

| Capability | SDK status | Used in MetaClaude | Notes |
|---|---|---|---|
| Registration via Meta AI (Developer Mode) | Stable | Yes | No Meta App ID / client token needed in Developer Mode. Only one third-party app can be registered at a time in Developer Mode. |
| `DeviceSession`, device discovery, compatibility | Stable | Yes | Firmware / on-glasses app update prompts wired. |
| Camera stream + `capturePhoto(format: .jpeg)` | Stable | Yes, the capture path | Photo requires an active stream; the app starts it automatically. |
| Phone-button "Capture and Ask" | n/a | Yes, the supported fallback | Works whenever the session is active and the app is in the foreground. |
| **Inputs** (`MWDATInputs`, capture-button / touchpad events) | **Beta**, dev/beta channels only, must be **enabled for the app in Wearables Developer Center** | Yes, opt-in (on by default), degrades gracefully | If not approved, the status shows "not approved" and you use the phone button. Whether the glasses' own photo-to-gallery still fires alongside the event has not been verified on hardware. The normal shutter is not intercepted outside this API. |
| **Voice Invocations** ("Hey Meta, start MetaClaude") | **Beta**, needs Developer Center approval + spoken name | Yes, opt-in (off) | On launch it starts session + preview; it does not capture by itself. |
| Standalone high-res `Camera.photo` | Beta | No | Stream capture is the stable path. |
| Audio to glasses | iOS Bluetooth A2DP (not a DAT API) | Yes, `.playback` session | Route is read from `AVAudioSession`, not assumed. |
| Raw camera frames in background | Not delivered (raw codec is foreground-only) | No | |
| Session while app backgrounded / phone locked | Not guaranteed; the official sample ends the session on background | Default: end session (sample behavior). Experimental toggle keeps it. | Hands-free with the phone locked is **unverified** until tested on hardware. |

## Security notes

- The Anthropic key lives only in `backend/.env` (git-ignored, mode 600). It is not in Swift sources, the Xcode project, or the binary.
- The app ↔ backend link uses a bearer token, compared in constant time and rate-limited. Use HTTPS for anything beyond your own Wi-Fi.
- Upstream errors are passed to the app with `sk-ant-…` strings redacted.

## Project layout

```
backend/   src/{server,claude,config,errors,prompt}.ts · test/ · scripts/{smoke.ts,make-fixture.swift} · fixtures/
ios/       project.yml · Config/ · MetaClaude/{MetaClaudeApp.swift, Views/, ViewModels/, Services/, Models/, Utilities/, Resources/}
           MetaClaudeTests/ (unit + MockDeviceKit integration)
```
