# Scubadive

Scubadive is a small macOS menu-bar app. It is an open, Skydive-style computer-use agent.
You type or dictate a task. Scubadive watches the screen, and it clicks and types for you.

## How it works

1. **You ask.** Click the menu-bar icon, choose **New task…**, and type the task.
   To speak it, press Fn twice in the text field (macOS dictation).
2. **Capture** (`Capture.swift`) watches the main display with ScreenCaptureKit.
   It keeps only frames where the screen changed, two a second at most.
3. **Agent** (`Agent.swift`) sends the newest frame and your words to a vision model.
   The model answers in plain command lines (see below).
   A line runs only when it is whole: at its newline, or when the reply ends cleanly.
   A half line never runs.
4. **Executor** (`Executor.swift`) runs each line as it arrives, with CGEvent clicks, keys and scrolls.
5. **Overlay** (`Overlay.swift`) draws the agent's cursor, and a countdown before a `confirm` click.
6. **InputTap** (`InputTap.swift`) watches your mouse and keys.
   If you touch the mouse, the agent skips the rest of its lines and waits until you stop.
   Press Esc twice within one second to stop it.

### Command lines

```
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

### Choose a model

Scubadive talks to one OpenAI-compatible chat endpoint (`POST {base}/chat/completions`)
that accepts image input. Set three values, in the environment or with `defaults`:

| Setting  | Environment          | defaults key |
|----------|----------------------|--------------|
| Base URL | `SCUBADIVE_BASE_URL` | `baseURL`    |
| Model    | `SCUBADIVE_MODEL`    | `model`      |
| API key  | `SCUBADIVE_API_KEY`  | `apiKey`     |

The environment wins over `defaults`. The default base URL is `http://127.0.0.1:8080/v1`.
There is no default model. Scubadive holds no keys; keep yours in your environment.

**Way 1: a local MLX server.** Nothing leaves your Mac.
Run an OpenAI-compatible MLX server with a vision model, for example mlx-vlm's server,
LM Studio (MLX engine) or Osaurus. Then point Scubadive at it:

```sh
SCUBADIVE_BASE_URL=http://127.0.0.1:8080/v1 \
SCUBADIVE_MODEL=<the model id your server lists> \
.build/release/Scubadive
```

The pointer model we chose is Dexter-1-0.8B, in the OsaurusAI MXFP8 build for MLX
(`OsaurusAI/Dexter-1-0.8B-MXFP8`). Dexter-1 is a pointer, not a chat model:
it takes two frames and the mouse history and returns where the pointer goes.
It does not answer the chat API with command lines, so Scubadive cannot call it by itself yet.
Use a local vision chat model for the full loop today.

**Way 2: any hosted vision API.** Any OpenAI-compatible endpoint with image input works:

```sh
export SCUBADIVE_BASE_URL=https://api.openai.com/v1   # or another provider's /v1
export SCUBADIVE_MODEL=<a vision model id>
export SCUBADIVE_API_KEY=<your key>
.build/release/Scubadive
```

Or store them once:

```sh
defaults write app.scubadive baseURL https://api.example.com/v1
defaults write app.scubadive model <a vision model id>
```

A key stored with `defaults` is plain text on disk. The environment is the better place for it.

## Permissions

macOS asks for two permissions. Grant them in **System Settings → Privacy & Security**:

- **Screen Recording**, so Capture can see the screen.
- **Accessibility**, so Executor can click and type and InputTap can see your mouse and keys.

When you run the binary from Terminal, macOS gives the permissions to Terminal (or your terminal app),
not to Scubadive. Quit and open the terminal again after you grant them.

## Limits

- **Still frames, not live video.** Skydive streams live video of the desktop.
  Scubadive sends one still picture per turn, from frames taken at most two a second.
  It is slower, and it can miss what happens between pictures.
- **One turn at a time.** Each turn is a new request. Skydive keeps one call open.
- **No always-on voice.** You type the task, or dictate it with macOS dictation.
- **Main display only.** Other displays are not captured, and points map to the main display.
- **US key layout.** `key` names map to US ANSI key codes. `type` works for any text.
- **The model decides.** A weak model clicks in the wrong place. Watch it,
  keep your hand near the mouse, and use Esc twice to stop.
- **`confirm` is a request, not a guarantee.** The model must choose to use it before
  it sends or deletes. Scubadive cannot tell which clicks are risky.

## License

MIT. See `LICENSE`.
