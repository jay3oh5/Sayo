# Security & Verification Policy

Sayo is designed as a **local-first, zero-telemetry** macOS dictation application. Everything runs directly on your Mac, and your audio and transcripts are never routed through any third-party proxy or developer-controlled server.

## 1. Zero-Telemetry & Direct-to-API Architecture
- **No Analytics or Tracking:** Sayo contains no analytics SDKs, crash-reporting services, usage counters, or phone-home endpoints.
- **Single Network Host:** When dictating, audio (FLAC-compressed) and your optional dictionary terms are sent directly from your Mac to Google's Gemini API (`generativelanguage.googleapis.com`) using **your own API key**.
- **Offline Queueing:** If you are offline, dictations are stored locally on disk and can be retried once connectivity returns.

## 2. Credential & Data Handling
- **API Key Storage:** Your Gemini API key is stored exclusively in the **macOS Keychain** (`Security.framework`) and is never written to plist preferences, logs, or plaintext files.
- **Local History & Audio:** Recordings and transcripts are saved locally under `~/Library/Application Support/` and are governed by your chosen retention policy in **Settings → Privacy & Storage** (with one-click deletion available at any time).
- **Secure Input Protection:** When macOS Secure Input is active (e.g., password fields), Sayo refuses to start dictation and never inserts or copies in-flight transcripts to the clipboard.

## 3. Technical Transparency (macOS System Hooks)
Sayo uses standard, user-approved macOS APIs for its core functionality:
- **Microphone (`AVFoundation` / `CoreAudio`):** Captures audio only while you actively hold or toggle your dictation key.
- **Global Hotkey (`CGEventTap`):** Watches for your configured dictation shortcut (and `Esc` / `Space` while dictating) without logging or transmitting keystrokes.
- **Text Insertion (`Accessibility` / `AXUIElement` & `NSPasteboard`):** Inserts formatted text at the active cursor position, falling back to clipboard paste only in apps/browsers where direct AX replacement is unsafe.

## 4. Independent Audit & Verification Guide
You can independently verify every claim above before running a pre-built release:

1. **Inspect Release Archives:**
   ```bash
   unzip -l Sayo-Universal.zip
   codesign -dv --verbose=4 Sayo.app
   ```
2. **Verify Universal Binary Architectures:**
   ```bash
   file Sayo.app/Contents/MacOS/Sayo
   ```
3. **Monitor Outbound Network Traffic:**
   Run `nettop -m tcp` or use Little Snitch while dictating to confirm that outbound connections go exclusively to `generativelanguage.googleapis.com`.
4. **Build from Source:**
   ```bash
   xcodegen generate
   ./scripts/build.sh
   ```

For additional privacy details, see [docs/PRIVACY.md](docs/PRIVACY.md).
