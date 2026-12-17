# Scubadive

Scubadive is a small macOS menu-bar app. It is an open, Skydive-style computer-use agent.
You say or type a task. Scubadive watches the screen, clicks and types for you, and tells you what it does.

## How it works

```
voice ─► Speech (on device) ─► task ─► planner (Terra via Codex) ─► lines ─┬─► executor ─► screen
                                          ▲                                │                  │
                                          └────────── next frame ──────────┼──────────────────┘
                                                                           └─► say ─► speech out
```

1. **You ask.** Click the menu-bar icon and choose **Talk**, then say the task.
   Apple Speech turns it into text, on this Mac when the Mac supports it.
   The task starts after a 2-second pause, or when you choose **Start now**.
   You can also choose **New task…** and type it.
2. **Capture** (`Capture.swift`) watches the main display with ScreenCaptureKit.
   It keeps only frames where the screen changed, two a second at most.
3. **Planner** (`Planner.swift`, `Codex.swift`) gets the newest frame, your words and the lines run so far.
   It answers in plain command lines (see below).
   A line runs only when it is whole: at its newline, or when the reply ends cleanly.
   A half line never runs.
4. **Executor** (`Executor.swift`) runs each line as it arrives, with CGEvent clicks, keys and scrolls.
5. **Voice** (`Voice.swift`) says "On it.", each `say` line, then "Done." or "Stopped.".
   It is silent while the mic listens, and it stops when you touch the mouse or keys.
6. **Overlay** (`Overlay.swift`) draws the agent's cursor, and a countdown before a `confirm` click.
7. **InputTap** (`InputTap.swift`) watches your mouse and keys.
   If you touch the mouse, the agent skips the rest of its lines and waits until you stop.
   Press Esc twice within one second to stop it.

### Command lines

```
say TEXT        tell the person what it does now, in under 8 words
move X,Y        move the mouse to pixel X,Y of the screenshot
click           click where the mouse is
type TEXT       type TEXT
scroll DY       scroll by DY pixels (negative is up)
key COMBO       press keys, such as cmd+space, return, esc
confirm MS X,Y  a countdown of MS milliseconds, then a click at X,Y (for send, buy, delete)
done            the task is finished
```

During a countdown, move the mouse or press a key to cancel the click.

## Setup

You need macOS 14 or later and Swift 5.9 or later (Xcode or the command-line tools).

```sh
git clone https://github.com/marmikcfc/scubadive
cd scubadive
swift build -c release
```

`Package.swift` links `Info.plist` into the binary (`-sectcreate __TEXT __info_plist`).
A Swift package executable has no app bundle, and macOS reads the microphone and
speech-recognition usage strings from this section.

### Choose a planner

Scubadive has two planners. `SCUBADIVE_PLANNER` picks one: `codex` or `http`.
Without it, Scubadive uses `codex` when it finds the `codex` CLI signed in with ChatGPT, else `http`.

Settings come from the environment or from `defaults write app.scubadive <key> <value>`.
The environment wins.

| Setting  | Environment          | defaults key | Default |
|----------|----------------------|--------------|---------|
| Planner  | `SCUBADIVE_PLANNER`  | `planner`    | `codex` if signed in, else `http` |
| Model    | `SCUBADIVE_MODEL`    | `model`      | `gpt-6.1-terra` for codex, none for http |
| Base URL | `SCUBADIVE_BASE_URL` | `baseURL`    | `http://127.0.0.1:8080/v1` (http only) |
| API key  | `SCUBADIVE_API_KEY`  | `apiKey`     | none (http only) |
| Codex    | `SCUBADIVE_CODEX`    |              | the first `codex` on your login shell's PATH |

**Way 1: your ChatGPT subscription, through Codex.** No API key.

```sh
npm install -g @openai/codex
codex login                      # choose "Sign in with ChatGPT"
.build/release/Scubadive
```

Scubadive starts one `codex app-server` for each task and keeps one thread open for it.
Each turn sends the screenshot as a local image (`localImage`) on that thread, so Codex
does not start a new agent per turn. The thread uses the model at low reasoning effort,
a read-only sandbox and no tool approvals; the planner only writes command lines.
The model must be listed in `~/.codex/models_cache.json` for your account.
To see the models, run `codex` and type `/model`. To pick one:

```sh
SCUBADIVE_MODEL=gpt-6.1-sol .build/release/Scubadive
```

**Way 2: a local MLX server.** Nothing leaves your Mac.
Run an OpenAI-compatible MLX server with a vision model, for example mlx-vlm's server,
LM Studio (MLX engine) or Osaurus. Then point Scubadive at it:

```sh
SCUBADIVE_PLANNER=http \
SCUBADIVE_BASE_URL=http://127.0.0.1:8080/v1 \
SCUBADIVE_MODEL=<the model id your server lists> \
.build/release/Scubadive
```

The pointer model we chose is Dexter-1-0.8B, in the OsaurusAI MXFP8 build for MLX
(`OsaurusAI/Dexter-1-0.8B-MXFP8`). Dexter-1 is a pointer, not a chat model:
it takes two frames and the mouse history and returns where the pointer goes.
It does not answer the chat API with command lines, so Scubadive cannot call it by itself yet.

**Way 3: any hosted vision API.** Any OpenAI-compatible endpoint (`POST {base}/chat/completions`)
with image input works:

```sh
export SCUBADIVE_PLANNER=http
export SCUBADIVE_BASE_URL=https://api.openai.com/v1   # or another provider's /v1
export SCUBADIVE_MODEL=<a vision model id>
export SCUBADIVE_API_KEY=<your key>
.build/release/Scubadive
```

A key stored with `defaults` is plain text on disk. The environment is the better place for it.

## Permissions

macOS asks for four permissions. Grant them in **System Settings → Privacy & Security**:

- **Screen Recording**, so Capture can see the screen.
- **Accessibility**, so Executor can click and type and InputTap can see your mouse and keys.
- **Microphone**, so Talk can hear you.
- **Speech Recognition**, so Talk can turn your words into the task.

When you run the binary from Terminal, macOS gives the permissions to Terminal (or your terminal app),
not to Scubadive. Quit and open the terminal again after you grant them.

## Limits

- **Each turn takes several seconds through Codex.** The model reads a screenshot and
  thinks before it answers. A local or hosted HTTP planner can be faster.
- **Still frames, not live video.** Skydive streams live video of the desktop.
  Scubadive sends one still picture per turn, from frames taken at most two a second.
  It can miss what happens between pictures.
- **Subscription limits apply.** Codex turns count against your ChatGPT plan's usage limits.
  Every screenshot of a task stays in its thread, so long tasks use more.
- **Main display only.** Other displays are not captured, and points map to the main display.
- **US key layout.** `key` names map to US ANSI key codes. `type` works for any text.
- **The model decides.** A weak model clicks in the wrong place. Watch it,
  keep your hand near the mouse, and use Esc twice to stop.
- **`confirm` is a request, not a guarantee.** The model must choose to use it before
  it sends or deletes. Scubadive cannot tell which clicks are risky.

## License

MIT. See `LICENSE`.
