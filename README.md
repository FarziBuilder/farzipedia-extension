# FarziPedia for iPhone

The FarziPedia Chrome extension, as a native SwiftUI iPhone app.

Paste a YouTube link, tap **Render the Codex**, and the app:

1. Opens the video in a built-in web view (m.youtube.com).
2. Reads the transcript from the page.
3. Seeks to ~15–25 moments and grabs a frame at each one.
4. Sends transcript + frames to Claude through the farzi.me proxy (same prompt as the extension, no API key needed).
5. Saves the codex on the phone and publishes it to farzi.me.

Saved codices appear in **Thy Library** on the home screen. Each one can be shared as PDF or Markdown.

## Run it on your iPhone

Needs a Mac with Xcode 16 or newer, and iOS 17+ on the phone.

1. Copy this `farzipedia-ios` folder to the Mac.
2. Open `FarziPedia.xcodeproj`.
3. Click the **FarziPedia** target → **Signing & Capabilities** → pick your Team (a free Apple ID works for your own phone).
   If Xcode says the bundle ID is taken, change `me.farzi.FarziPedia` to something unique.
4. Plug in the iPhone, pick it as the run destination, press **Run** (⌘R).
5. First time only, on the phone: Settings → General → VPN & Device Management → trust your developer certificate.
   With a free Apple ID the app must be re-installed from Xcode every 7 days.

## Files

```
FarziPedia/
├── FarziPediaApp.swift   app entry + navigation routes
├── HomeView.swift        link box, Render button, library list
├── RenderView.swift      live progress; shows the YouTube page while capturing
├── RenderJob.swift       the pipeline (port of the extension's runJob)
├── Planner.swift         cue-driven timestamp picking (port of planner.js)
├── ClaudeClient.swift    farzi.me proxy call + folio upload (port of analyzer.js)
├── CodexStore.swift      saved codices in Documents/codices/
├── CodexView.swift       reader + PDF / Markdown share
├── Theme.swift           parchment colours, wordmark, button style
└── Web/
    ├── capture.js        injected into YouTube: transcript + frame grab
    ├── result.html/.js   codex page (the extension's result page)
    └── result.css        unchanged from the extension
```

## Known limits

- **Keep the app open during capture.** Frames come from the on-screen player.
- **Transcripts are the fragile step.** YouTube now signs caption requests with a token. The app catches the
  player's own caption request first, then falls back to three other methods. If all fail you get an error
  naming each one.
- **Frame grab** tries reading the video pixels directly first. If iOS blocks that, it screenshots the player
  area instead (lower resolution, roughly the phone's screen width).
- Ads: tap "Skip" in the player shown on the render screen; the app waits.
