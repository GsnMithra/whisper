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
2. **While you talk**: each finished sentence is transcribed, and the cleanup model starts on it in the background. In long dictation, earlier parts are cleaned for good in chunks of about 60 words, so after two minutes of talking only the last sentence or two remain.
3. **fn up**: the last bit is finished and the text is pasted with ⌘V, usually within a second (about 0.1 s for the transcript and 0.4–1 s for cleanup).

Other controls:
- **Hands-free**: double-tap fn, or press Space while holding fn. Press fn again to finish.
- **Cancel**: press Esc.
- **Spoken commands**: "new line", "new paragraph", "bullet point", "comma", "period", "question mark", "colon".

## Costs

| Step | Default | Cost |
|---|---|---|
| Speech to text | Apple's on-device recognizer (macOS 26) | Free, private, about 0.1 s after you let go |
| | OpenAI `gpt-transcribe` (optional, streamed) | A fraction of a cent per minute; better with accents and jargon |
| Cleanup | Automatic: OpenAI `gpt-6-luna` if you have an OpenAI key | About $0.0001 per dictation |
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

1. Allow **Microphone** and **Accessibility** when asked (Settings page).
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

Builds are signed ad-hoc, so macOS treats every rebuild as a new app: you grant Microphone and Accessibility again, and macOS asks once whether Whisper may read its saved keys. To avoid that, create a self-signed code-signing certificate in Keychain Access (Certificate Assistant ▸ Create a Certificate ▸ type "Code Signing"), then build with `WHISPER_SIGN_IDENTITY="Your Cert Name" ./install.sh`.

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

Groq as a free cleanup option was inspired by [FreeFlow](https://github.com/zachlatta/freeflow) (MIT). No FreeFlow code is included.
