# FarziPedia for iPhone

The FarziPedia Chrome extension, as a native SwiftUI iPhone app.

Paste a YouTube link, tap **Render the Codex**, and the app:

1. Opens the video in a built-in web view (m.youtube.com).
2. Reads the transcript from the page.
3. Seeks to ~15–25 moments and grabs a frame at each one.
4. Sends transcript + frames to Claude through FarziPedia's proxy at farzipedia.com (same prompt, model and
   schema as extension v0.5.5; no API key needed).
5. Saves the codex on the phone and publishes it to farzipedia.com.

Saved codices appear in **Thy Library** on the home screen. Each one can be shared as PDF or Markdown.

## Get the code

The app lives on the `ios-app` branch of the extension's repo. The branch has its own history, separate from
the extension's `main`, so check it out into its own folder:

```bash
git clone -b ios-app https://github.com/FarziBuilder/farzipedia-extension.git farzipedia-iphone
```

Or, from an existing clone of the extension: `git worktree add ../farzipedia-iphone ios-app`.

## Run it in the Simulator

Open `FarziPedia.xcodeproj`, pick an iPhone simulator, press **Run** (⌘R). From the command line:

```bash
xcodebuild -project FarziPedia.xcodeproj -scheme FarziPedia -sdk iphonesimulator \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro' -derivedDataPath build build
xcrun simctl install booted build/Build/Products/Debug-iphonesimulator/FarziPedia.app
xcrun simctl launch booted com.farzipedia.FarziPedia
```

Debug builds can talk to a local copy of the backend instead of farzipedia.com:
`xcrun simctl spawn booted defaults write com.farzipedia.FarziPedia FPBaseURL http://127.0.0.1:8000`
(`defaults delete com.farzipedia.FarziPedia FPBaseURL` to undo).

## Run it on your iPhone

Needs a Mac with Xcode 16 or newer, and iOS 17+ on the phone.

1. Get the code (above).
2. Open `FarziPedia.xcodeproj`.
3. Click the **FarziPedia** target → **Signing & Capabilities** → pick your Team (a free Apple ID works for your own phone).
   If Xcode says the bundle ID is taken, change `com.farzipedia.FarziPedia` to something unique.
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
├── ClaudeClient.swift    farzipedia.com proxy call + folio upload (port of analyzer.js)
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
- **Transcripts are the fragile step.** YouTube only answers caption requests that carry a token its own player
  mints. The app gets the player to make one such request, then rewrites it to the English track (or to
  YouTube's English translation when there's no English track). On iOS the player can sit idle with captions
  "on", so the app reloads its captions module to wake it. Fallbacks follow; if all fail, the error names each
  one.
- **Frame grab** tries reading the video pixels directly first. If iOS blocks that, it screenshots the player
  area instead (lower resolution, roughly the phone's screen width).
- Ads: tap "Skip" in the player shown on the render screen; the app waits.
