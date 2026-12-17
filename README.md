<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/readme/hero-dark.svg">
  <img alt="Whisper: Hold fn to dictate on macOS. On-device or cloud speech recognition, AI cleanup, auto-paste." src=".github/readme/hero-light.svg">
</picture>

Voice dictation for macOS. Hold **fn**, speak, let go, and what you said is typed where your cursor is, as properly written text: filler words gone, your corrections applied, and punctuation, numbers, emails and lists written the way you'd type them. Everything you said is kept.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/home-dark.png">
  <img alt="Whisper's dashboard: words dictated, words per minute, days in a row, time saved and today's dictations" src="docs/images/home-light.png">
</picture>

## How it works

1. **fn down**: a small pill with a live waveform appears, and speech recognition starts listening immediately.
2. **While you talk**: each finished sentence is transcribed, and the cleanup model starts on it in the background. When you pause, even before letting go, cleanup starts on what you've said so far. In long dictation, earlier parts are cleaned for good in chunks of about 60 words, so after two minutes of talking only the last sentence or two remain. Stopping to think doesn't split the text: everything you say until you let go of fn is one dictation, and a sentence you paused in the middle of comes out whole. (Each chunk is cleaned again together with the last sentence of the one before, so no seam shows.)
3. **fn up**: the last bit is finished and the text is pasted with ⌘V. If you paused before letting go, it's usually ready at once (about 0.1 s for the final transcript); otherwise cleanup adds 0.3–0.6 s. Short phrases like "Okay." or "Go ahead." skip the cleanup model: speech recognition already writes them properly.

Other controls:
- **Hands-free**: double-tap fn, or press Space while holding fn. Press fn again to finish.
- **Cancel**: press Esc.
- **Spoken commands**: "new line", "new paragraph", "bullet point", "comma", "period", "question mark", "colon".

## Cursor: fn + Control

Hold **fn + Control**, ask something, let go, or tap them and type. Cursor, a second pointer, pops out next to yours, looks at your screen and answers by drawing: its pointer is the pen, and it narrates in a few words while the picture builds. Your own pointer is never moved or animated, and plain **fn** stays dictation, exactly as before.

- **Draws the answer.** Diagrams, graphs and pictures instead of paragraphs: a turbofan in cross-section with its parts named and air streaming through it, a robot's belief sliding and reshaping on real axes, a system as boxes and arrows, a comparison as bars. Words on the board are labels, and each step's narration is one sentence of a dozen words or fewer. When a question is too vague to picture, it asks one short question instead.
- **Draws complex things fast.** SVG paths for real outlines, mirroring for symmetric parts, repeats for blades, teeth and spokes, callouts that name parts, and flows that show what moves through a machine. The whole lesson arrives in one call, and each step starts drawing as soon as it has streamed in.
- **The board stays.** A drawing stays up until you close it with its × or Esc; clicking elsewhere doesn't close it. Drag it anywhere (the dots in its header are a handle, but any spot works), or shrink it into a corner with its small-size button. Ask about it and Cursor builds on it, and the board grows to make room. Change the subject and it starts a new drawing. Replay redraws it from the start.
- **Gets out of the way.** When Cursor marks or points at something on your screen, the board slides aside, shrinking if it has to, so it never hides what it's showing you, then comes back once the marks are gone. Cursor is told where its board and its marks are (screenshots can't see them), so it doesn't draw a box twice or on top of itself, and a follow-up replaces the old marks rather than piling new ones on.
- **Play it, drag it, turn it.** Anything that moves gets a timeline along the bottom of the board: play it again, pause, or drag through it frame by frame. A "what if" gets knobs: gravity, a spring's k or a learning rate, as a slider you turn while the drawing follows.
- **Every step on the board.** An algorithm is drawn as the trail of its steps, not boxes that name them: gradient descent's iterates zigzagging down the bowl, a Riemann sum's rectangles, a family of curves. Turn the learning rate and every step moves with it; push it too far and you watch it diverge out of the graph.
- **Symbols set like a textbook.** Labels written in TeX (θ₁, x̂, K_t, fractions, matrices) are typeset in STIX Two. The board stays a picture: Cursor doesn't write formulas on it unless you ask for one, and it never writes on the board what it's already saying. Labels find a clear spot by themselves: past an axis's arrow, beside a line, around a dot, never across what's drawn.
- **Step through it.** ‹ and › in the board's corner go back and forward a step; click the drawing and ← and → do the same. Any other key goes straight back to the app you're in.
- **Quizzes you.** ? asks one question about the drawing, then opens the chat box for your answer. Cursor marks it ✓ or ✗ and draws the correction.
- **Draws what you selected.** Select text in any app before asking, and "this" means that text. It goes along with your question; text in password fields is never read.
- **Saves in one click.** ↓ saves the board as a picture in Pictures › Cursor Drawings, with no dialog. The dashboard's Cursor page lists saved drawings to show again (and step through or ask about), open, search by title or by what's written on them, or throw away. Export video writes one as an MP4 that draws itself step by step, with its narration as captions. Make a cheat sheet puts every drawing shown (all, or what you searched for) two to a row on printable pages, light even if you saved them in dark mode.
- **Marks up your screen.** It can also circle a button, draw an arrow or highlight a menu right on what you're looking at.
- **Shows the way.** Stuck in Premiere Pro? Cursor flies to the control you need and waits until you click it, then guides the next step.
- **Does it for you.** It clicks, types, drags, scrolls and uses shortcuts with Claude's computer tools. Buttons and menus are pressed through Accessibility, so your pointer doesn't move. Apps open by name, links and files open directly, scriptable apps (Spotify, Music, Finder) are driven by AppleScript, and Calendar and Reminders go through EventKit.
- **Talks, or doesn't.** Turn voice off and Cursor shows captions instead.
- **Type instead.** A quick tap of fn + Control opens a chat box under the board. Return asks, Option-Return starts a new line, and Esc closes it. Your app stays in front while you type, so Cursor still sees what you were doing.

It runs on your own key: Claude (`claude-opus-5-5`, with the computer toolset) or OpenAI. Instructions and earlier steps are cached, screenshots are scaled to what the model reads, and drawing calls answer the model immediately so it keeps writing while the picture is drawn. Cursor's pointer, board and chat box are hidden from screenshots and screen sharing. Set it up on the dashboard's **Cursor** page, which also has a free demo lesson.

```bash
W=/Applications/Whisper.app/Contents/MacOS/Whisper
$W --cursor-demo                    # plays the drawing demo in the running app (no API call)
$W --cursor-demo my-steps.json      # plays your own draw steps
$W --cursor-ask "How does a jet engine work?"   # one typed question, end to end (never clicks or types), then quits
$W --render-cursor /tmp/cursor-shots  # pictures of every pointer state, drawing and the chat box, light and dark
$W --render-cursor-lesson my-steps.json /tmp/frames   # plays a lesson offline: frames through each step, and the saved picture
$W --render-cursor-video my-steps.json /tmp/lesson.mp4   # writes a lesson as a video, as Export video does
$W --cursor-chat-check              # opens the chat box and a drawing for a second, types into them, reports what happened
```

The agent was first called Wisp, and the old `--wisp-…` flags still work.

## Costs

| Step | Default | Cost |
|---|---|---|
| Speech to text | Apple's on-device recognizer (macOS 26) | Free, private, about 0.1 s after you let go |
| | OpenAI `gpt-transcribe` (optional, streamed) | A fraction of a cent per minute; better with accents and jargon |
| Cleanup | Automatic: OpenAI `gpt-6-luna` if you have an OpenAI key | About $0.0001 per dictation. Pieces of 25 words or fewer always use `gpt-6-luna`, the fastest, even if you choose a bigger OpenAI model |
| | Groq free tier (`openai/gpt-oss-20b`) | Free within Groq's daily limits |
| | Claude (`claude-opus-5-5`, `claude-haiku-5-5`) | Opus is the most accurate and the most expensive; fast mode is opt-in and costs twice as much |
| | Apple Intelligence on this Mac | Free, but less reliable |

If cleanup fails, or drops part of what you said, Whisper pastes your own words instead, so nothing is lost.

## The pill

The pill rests on the right side of the screen, halfway up, as a small bar. On the left and right edges it stands upright; at the top, at the bottom and in the corners it lies flat. Choose where it sits under **General › Pill position** or **WHISPER › Pill Position** in the menu bar, and turn it off with **Show the pill when I'm not dictating** or **WHISPER › Hide Pill** (⌘P while that menu is open). Whisper keeps running either way, and the pill still appears while you dictate.

It uses pictures instead of words, and every change animates:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/pill-dark.png">
  <img alt="The pill resting, on hover, while holding fn, hands-free, writing, and when no speech was heard" src="docs/images/pill-light.png">
</picture>

- **Hover**: the bar grows into a mic button. Click it to dictate hands-free.
- **Holding fn**: a live waveform.
- **Hands-free**: a blinking dot, the waveform and a round stop button.
- **Writing** (after you let go of fn): the pill shrinks to a circle with a small dot circling inside.
- **Copied** (no text field to type into): a clipboard.
- **Problems**: the pill turns light. A row of dots that shakes means no speech was heard; a crossed-out mic means the microphone isn't available; × means cancelled. Anything else shows a word or two, such as OFFLINE or KEY REJECTED, with details in the log.

The look follows the Hairline design system (paper and ink, Inter Tight, no shadows), with rounded corners on the pill. Inter Tight is bundled under the SIL Open Font License (`Resources/Fonts`). Whisper's logo (`Resources/Logo.png`, black on transparent) is used everywhere it appears: the menu bar, the app icon and the dashboard. In the menu bar it stays the same while you dictate (the pill shows what's happening) and fades only when a permission is missing; macOS colors it for light and dark menu bars. The app icon is drawn from the same file by `build.sh` (ink on paper), and while Whisper runs in dark mode it switches to paper on near-black. To change the logo, replace `Resources/Logo.png` and rebuild.

## Dashboard

Open it from the menu-bar icon (**Open Whisper…**). It is set in the Hairline design system (`Hairline.swift`): warm paper and near-black ink in light mode, the reverse in dark mode, no accent color and no shadows. Structure comes from 1px rules rather than boxes; page titles and numbers are set very large in Inter Tight Black; labels, buttons and the numbered sidebar index are small uppercase. A header band under the title bar carries the logo, the current page and whether Whisper is ready. Hairline is square; Whisper softens its buttons, switches and the chosen style slightly.

<p>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/insights-dark.png">
  <img alt="Insights: speaking speed, fixes made and where you dictate" src="docs/images/insights-light.png" width="49%">
</picture>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/style-dark.png">
  <img alt="Style: Formal, Casual or Very casual for each kind of app" src="docs/images/style-light.png" width="49%">
</picture>
</p>

- **Home**: words dictated, words per minute, day streak, time saved, and today's dictations with copy buttons.
- **Insights**: speaking speed, fixes made, where you dictate (by app category), and a 20-week activity grid.
- **Dictionary**: names and terms Whisper listens for and spells your way.
- **Snippets**: say a short phrase ("my calendar link") and Whisper types the saved text.
- **Style**: Formal, Casual or Very casual, separately for personal messages, work messages, email and everything else.
- **Speech & AI** and **Settings**: engines, API keys, permissions, microphone, history.

History and stats are stored only on this Mac in `~/Library/Application Support/Whisper/`. API keys are kept in the macOS Keychain. The log (`~/Library/Logs/Whisper/whisper.log`) records events and timings, never your words.

## Setup

```bash
./install.sh        # builds, installs to /Applications, launches
```

1. Allow **Microphone** and **Accessibility** when asked (Settings page). For Cursor, also allow **Screen Recording** (Cursor page).
2. In System Settings ▸ Keyboard, set **"Press 🌐 key to"** to **Do Nothing**.
3. Optional: add an OpenAI, Groq or Anthropic key on the **Speech & AI** page. Without any key, Whisper still works fully on your Mac.
4. If another dictation app also uses fn, quit it or change its shortcut so both apps don't react.

Requires macOS 26.

## Testing without the fn key

```bash
say -o /tmp/test.aiff "Um, the meeting is at 3, no wait, at 4 pm"
W=/Applications/Whisper.app/Contents/MacOS/Whisper
$W --transcribe /tmp/test.aiff --app Slack            # live, as if spoken; prints timings
$W --transcribe /tmp/test.aiff --engine openai        # OpenAI speech instead of on-device
$W --clean "so um write a reply saying I'll be late"  # cleanup step only
$W --demo                                             # shows every overlay state
```

Screenshots of every dashboard page, light and dark, plus the menu-bar logo (sample history goes into the scratch folder, never your own). For pictures you'll share, add `WHISPER_SNAPSHOT_READY=1` (shows permissions as granted) and `WHISPER_SNAPSHOT_NAME=` (Home greets no one instead of your Mac account's name):

```bash
WHISPER_DATA_DIR=/tmp/whisper-shots-data WHISPER_NO_KEYCHAIN=1 build/Whisper.app/Contents/MacOS/Whisper --render-dashboard /tmp/whisper-shots
```

Every pill state, upright and flat. `WHISPER_SNAPSHOT_SCALE` sets the pixel scale (default 2), `WHISPER_SNAPSHOT_CLEAR=1` drops the gray backdrop and `WHISPER_SNAPSHOT_DARK=1` draws the dark-mode pill:

```bash
WHISPER_SNAPSHOT_SCALE=4 WHISPER_SNAPSHOT_CLEAR=1 build/Whisper.app/Contents/MacOS/Whisper --render-overlay /tmp/whisper-pill
```

## Rebuilding and permissions

Run `./sign-setup.sh` once: it makes a self-signed code-signing certificate in a keychain of its own (under `~/Library/Application Support/Whisper/Signing`), and every build is signed with it, so macOS keeps Whisper's permissions and its access to your saved keys across rebuilds. Without it builds are signed ad-hoc, and macOS treats every rebuild as a new app: you grant Microphone, Accessibility and Screen Recording again, and macOS asks once whether Whisper may read its saved keys. `WHISPER_SIGN_IDENTITY="Your Cert Name" ./install.sh` signs with a certificate of your own instead.

## Files

- `HotkeyMonitor.swift`: fn/Space/Esc listener (CGEvent tap)
- `Audio.swift`: microphone capture at 24 kHz mono, speech detection, WAV encoding
- `LiveTranscriber.swift`: on-device speech recognition while you talk (SpeechAnalyzer)
- `Realtime.swift`: OpenAI speech streamed over a WebSocket while you talk
- `Cleanup.swift`: cleanup while you talk, Apple Intelligence, style and snippets
- `SpokenCommands.swift`: "new line", "bullet point" and spoken punctuation, applied by rules
- `Pipeline.swift`: ties it together; the cleanup prompt and the checks that nothing you said is lost
- `AIClients.swift`: OpenAI, Groq and Anthropic HTTP calls
- `Stats.swift`: history, daily stats, app categories
- `Dashboard.swift`, `SettingsView.swift`, `AppDelegate.swift`: dashboard window and menu-bar item
- `SystemIntegration.swift`: reading text near the cursor, pasting, permissions
- `Overlay.swift`: the floating pill and waveform
- `Hairline.swift`: the design system's colors, type styles and controls (buttons, underlined fields, switches, option dots, rules)
- `Cursor/`: the on-screen agent. `CursorController` (fn + Control to answer), `CursorClaude` and `CursorOpenAI` (streamed model calls), `CursorBrain` (tools and instructions), `CursorStage` (plays words, drawings and actions in order), `CursorCanvas` (the drawing engine), `CursorMath` (formulas, knobs), `CursorTeX` (typeset symbols), `CursorOverlay` (pointer, board, captions), `CursorChat` (the chat box), `CursorLibrary` (saved drawings), `CursorHands` (mouse and keyboard), `CursorApps` (apps, scripts, calendar), `CursorScreen`, `CursorVoice`, `CursorPage`

Groq as a free cleanup option was inspired by [FreeFlow](https://github.com/zachlatta/freeflow) (MIT). No FreeFlow code is included.
