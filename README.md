# Cherri — Live Meeting Interpreter for macOS

Cherri (formerly MIAgent) sits between your meeting app (Zoom, Teams, Meet, …) and your real
audio devices, and runs both directions of the conversation through
**`gpt-realtime-translate`** — OpenAI's dedicated simultaneous-interpretation
model. It is translation-only *by design* (it cannot be prompted, cannot
answer questions, and streams translated speech while the speaker is still
talking), auto-detects the spoken input language (70+ languages), and outputs
in 13 target languages.

```
                        ┌─────────────────────────────────────────────┐
 Zoom / Teams           │                 Cherri app                 │
 ┌──────────────┐       │                                             │
 │ Speaker  ────┼──► Interpreter Line Output ──► GPT Realtime (A) ──┐ │
 │ (virtual)    │       │        │                                  │ │
 │              │       │        └── original (ducked) ──► mix ◄────┘ │──► Your real
 │              │       │                                  │          │    speakers
 │ Microphone ◄─┼── Interpreter Line Input ◄── GPT Realtime (B) ◄──── │◄── Your real
 │ (virtual)    │       │                                             │    microphone
 └──────────────┘       │        Live captions in your language       │
                        └─────────────────────────────────────────────┘
```

* **Inbound**: the meeting app plays into the virtual *Interpreter Line
  Output* device. Cherri captures it, translates it into your language, and
  plays it to your real speakers as an overdub — the original audio is ducked
  (lowered) while the translation speaks, so you keep the room's tone but
  hear the translation clearly. Captions of the translation appear in the UI.
* **Outbound**: Cherri captures your real microphone, translates what you
  say into the meeting language, and plays it into the virtual *Interpreter
  Line Input* device, which the meeting app uses as its microphone. In
  **conference mode** (default) the meeting hears your real voice
  continuously, dimmed while the interpreter speaks over it — like a
  conference interpreter feed. Toggle it off ("My voice" section) and the
  meeting hears only the translated voice.

## Components

| Path | What it is |
|---|---|
| [Driver/MIAgentAudio.c](Driver/MIAgentAudio.c) | Core Audio HAL virtual driver (`AudioServerPlugIn`): two loopback pairs — each a visible one-directional device for meeting apps plus a hidden companion (tap/feed) used by Cherri, so app pickers only show the correct direction |
| [App/Sources](App/Sources) | SwiftUI app: audio routing, ducking mix, Realtime API sessions, captions |
| [relay/](relay) | Optional Cloudflare Worker that lets Cherris on different networks share a meeting (see *Sharing a meeting*) |
| [Makefile](Makefile) | Builds everything with Command Line Tools only (no Xcode needed) |

## Requirements

- macOS 26+ (Apple Silicon; edit `TARGET` in the Makefile for Intel)
- Xcode Command Line Tools (`xcode-select --install`)
- An OpenAI API key with Realtime API access

## Build & install

Build the driver and the app:

```bash
make
```

Install the virtual audio driver (asks for your password; restarts Core Audio —
any audio playing on the Mac will glitch for a second):

```bash
make install-driver
```

After this, **System Settings → Sound** shows two new devices:
*Interpreter Line Output* and *Interpreter Line Input*.

Launch the app:

```bash
make run
```

## Using it in a meeting

1. In Cherri: pick the **meeting language** and **your language**, your real
   microphone and real speakers/headphones, paste your OpenAI API key, and
   press **Start**.
2. In Zoom/Teams audio settings:
   - **Speaker** → `Interpreter Line Output`
   - **Microphone** → `Interpreter Line Input`
3. Talk normally. You hear the meeting overdubbed in your language (original
   ducked underneath) with live captions; the meeting hears your speech
   translated into their language.

Keep your Mac's *system* default output on your real speakers — only the
meeting app should point at the virtual devices.

## Screen overlay subtitles

Click the captions-bubble button in the top bar (⇧⌘O), or use the menu bar
icon, to float the translation as subtitles above every window — full-screen
meeting apps included. Drag the box anywhere; hover it for − / + text size,
text color, the resize corner (bottom right), and close. Position, size, and
style are remembered. In meeting mode it shows the other side's speech; in
Live mode, both directions. It shows only the latest line by default;
**Earlier lines kept** in Settings (0–5) keeps previous lines above it.

## Projects & meetings

Every session runs inside a **meeting**, and meetings live in **projects**.
Pick the active meeting from the **Project › Meeting** menu at the top left
(it also has **New Meeting** and **New Project…**); Start is refused until
one is selected, and the selection is locked while a session runs.

- A **project** has a name and a context shared by all its meetings.
- A **meeting** has its own title, agenda and context, and permanently keeps
  the conversation recorded while it was active — start again in the same
  meeting and it carries on from there.
- Call Insight sends the project context plus the meeting's agenda and
  context to the deeper model.

The **Projects** tab manages all of it: create, rename and delete projects
and meetings, edit context and agenda, and read or copy a meeting's stored
conversation. Data lives in `~/Library/Application Support/Cherri`
(`projects.json` plus one `transcripts/<meeting>.jsonl` per meeting).

## Transcription only (no dubbing)

Toggle **Transcription only** (⌘D, the button under the translate switches,
Settings, or the menu bar icon) to stop dubbing and translating altogether.
The interpreter sessions stay disconnected, so nothing is billed there; only
speech-to-text runs, in the original language, feeding the captions, the
subtitle overlay and Call Insight. It needs the OpenAI key and can be flipped
mid-session — the interpreter connects the moment you turn dubbing back on.

## Call Insight

The **Call Insight** tab is a silent copilot for the meeting. Turn on **Live
insights**, optionally add files and pre-context, and Start. It reads the same
transcript as the Live captions:

- A light model (`gpt-5-mini`) sees every finished line. It keeps the
  **Meeting so far** summary current, spots questions put to you, and decides
  whether the moment needs deeper thinking.
- The deeper model (`gpt-5`) is called only then: a detected question gets
  suggested answers; a meaningful turn in the discussion adds to the board.

The view has three sub-tabs. **Insights** and **Questions** are message
boxes: each new item arrives at the bottom as its own bubble, colored by
type — insights and recommendations in the first; questions put to you
(orange, with suggested answers — the tab label announces new ones) and
questions worth asking in the second. Nothing is removed: a bubble that no
longer holds is crossed out. **Meeting so far** is the running summary. The
**Transcript** button shows or hides the transcript panel.

Insights always use the OpenAI key, whichever provider translates.

## Sharing a meeting

One Cherri runs the meeting and **hosts**; other Cherris **view** it — the
same transcript, subtitle overlay and Call Insight board (insights,
questions with suggested answers, the running summary), updating live — and
the meeting's **sound**. Viewers only watch and listen: no files or API keys
leave the host, and a viewer needs no keys or audio setup of its own.

Open the **people button** in the top bar.

- **Host**: *Start sharing*. The panel shows the **join code**, who is
  watching, and *Copy invite*. Sharing is independent of Start/Stop — turn it
  on before the meeting and viewers wait for you to start. *New code*
  disconnects everyone and invalidates the old invite; sharing is off again
  after a relaunch.
- **Viewer**: paste the invite (or pick the host under *Nearby* and type its
  code) and *Join*. The Live tab, the overlay and Call Insight now mirror the
  host; *Leave meeting* goes back to your own Cherri. A viewer joining late
  gets the board so far and the latest 100 transcript lines. What a viewer
  sees is not saved into its own Projects.

**Audio.** With *Share audio* on in the host's panel (the default), viewers
hear what the host hears — the meeting with the translation dubbed over it —
plus the host's own voice; muting the mic mutes it for them too. It plays on
the viewer's selected output device, about a third of a second behind the
host, and *Listening* / *Listen* on the viewer turns it off and on. Use
headphones when viewing in the same room as the host, or mute it. The sound
is Opus at about 32 kbit/s, sent down the same links as the transcript with
the same protection; when a link falls behind, sound is dropped rather than
played late.

There are two ways to reach a host, used side by side:

| | Nearby | Anywhere |
|---|---|---|
| Reach | Same network (or Macs close by, over peer-to-peer Wi-Fi) | Any network |
| How | Viewer connects straight to the host, found over Bonjour | Host and viewers each connect out to a relay |
| Setup | None — macOS asks once to allow local-network access | Deploy the relay once (below) |
| Protection | TLS keyed by the join code | Encrypted end to end with a key derived from the join code |

### The relay (sharing across the internet)

Two Macs behind different routers can't connect to each other directly, so
both dial out to a small relay that passes frames between them. It is a
single Cloudflare Worker ([relay/worker.js](relay/worker.js)) and fits the
free plan. Deploy it once, with a Cloudflare account:

```bash
cd relay && npx wrangler deploy
```

It prints an address like `https://cherri-relay.<you>.workers.dev`. The
deployed relay's address is built in as `MeetingShare.defaultRelay`, so
sharing across the internet works with no setup; to use a different relay,
paste its address into **Relay** at the bottom of the share panel on the
host (clearing the field turns the relay off). *Copy invite* produces
`wss://cherri-relay…#ABCD-EFGH` — relay and code in one line — so a viewer
who pastes it always reaches the host's relay.

The relay never sees the meeting: frames are sealed (ChaCha20-Poly1305) with
a key derived from the join code before they leave the host, and the room a
meeting uses is a one-way hash of the code. It stores nothing.

The join code is the only secret — treat an invite like a meeting link.
It is 8 characters (about 40 bits), which keeps outsiders out but is not
built to resist someone who records the traffic and has the means to grind
through codes offline; use *New code* per meeting if that matters.

## Translation providers & engines

Two providers, selectable in **Translation service** (each with its own API
key, stored in the keychain):

- **OpenAI** — the two engines below.
- **Google Gemini** — `gemini-3.5-live-translate-preview` via the Gemini Live
  API: continuous streaming translation, auto-detected input language (70+),
  adaptive voice, target language per direction. Like OpenAI's translate
  model it accepts no prompts/context — interpreter-only by design. Audio in
  at 16 kHz PCM16, out at 24 kHz.

With OpenAI selected, two engines are available in **Meeting context**:

| | Fast (default) | Context-aware |
|---|---|---|
| Model | `gpt-realtime-translate` | `gpt-realtime-2.1` |
| Latency | Streams mid-sentence | Turn-based (waits for pauses) |
| Voice | Adapts to each speaker | Fixed voice |
| Meeting context / glossary | Not supported by the model | Injected into the interpreter prompt (terminology only) |
| Strictness | Enforced by the model itself | Enforced by a hardened prompt |

Use context-aware for jargon-heavy meetings (product names, legal/medical
terms, participant names); use fast for everything else.

## Strict-translation guardrails

Both directions use the dedicated Realtime translation endpoint
(`wss://api.openai.com/v1/realtime/translations`) with
`gpt-realtime-translate`. Strictness is enforced by the model itself: it was
trained exclusively as an interpreter, supports no custom prompting or voice
selection, and only ever emits translation. Questions in the audio get
translated, never answered.

## Notes & current limitations

- **Latency**: `gpt-realtime-translate` streams translation *while* the
  speaker talks (200 ms audio chunks), so the overdub trails by only enough
  context to translate accurately — much tighter than turn-based VAD models.
- **Echo**: the mic is captured through macOS's VoiceProcessingIO unit
  (the FaceTime echo canceller) with your selected output device as the
  reference, so the overdub playing from open speakers is subtracted from the
  mic signal before it reaches the outbound translator. If voice processing
  can't start for a device combo, the app falls back to plain capture and
  says so in the status line — use headphones in that case.
- The virtual devices are fixed at 2ch / 44.1 or 48 kHz, Float32.
- Two Realtime sessions run while started; mind API cost for long meetings.
- The driver is ad-hoc signed — fine for your own machine; distributing to
  other Macs needs a Developer ID signature + notarization.

## Release packaging

```bash
make package          # build/Cherri-<version>.pkg — app + driver installer
```

The pkg installs Cherri.app to /Applications and the driver to
/Library/Audio/Plug-Ins/HAL, restarting Core Audio at the end. Signing is
automatic: with **Developer ID Application/Installer** certificates in the
keychain (Apple Developer Program) it produces a distribution-ready package —
then notarize it:

```bash
APPLE_ID=you@example.com TEAM_ID=XXXXXXXXXX APP_PASSWORD=app-specific-pw make notarize
```

Without Developer ID certs it signs with the best local identity (e.g. the
self-signed "Cherri Dev"): fine for this Mac, but Gatekeeper blocks it on
other machines. The app is signed with hardened runtime plus the
`audio-input` entitlement either way.

## Uninstall

```bash
make uninstall-driver
```
