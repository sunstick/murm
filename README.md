<p align="center">
  <img src="assets/logo.png" width="128" height="128" alt="Murm logo" />
</p>

<h1 align="center">Murm</h1>

<p align="center">
  <strong>Private, 100% local voice dictation for Mac</strong> — hold a key, speak naturally (English, Chinese, or mixed), release, and clean text appears right where your cursor is.
</p>

<p align="center">
  <a href="https://github.com/sunstick/murm/releases/latest"><strong>⬇️ Download Murm.dmg (Apple Silicon)</strong></a> ·
  <a href="#install">Install</a> ·
  <a href="#how-to-use">How to Use</a> ·
  <a href="#faq--uninstall">FAQ &amp; Uninstall</a> ·
  <a href="#under-the-hood">Under the Hood</a>
</p>

---

### Why Murm?

- **Hold to talk anywhere** — Hold Right Option (`⌥`), speak, and release. Clean text pastes straight into Slack, Cursor, Mail, Chrome, or Notes without overwriting your clipboard.
- **Cleans up natural speech** — Strips filler words (*"um"*, *"uh"*, *"嗯"*, *"那个"*), resolves mid-sentence self-corrections (*"3pm, wait no, 4pm"* → *"4pm"*), and handles Chinese + English code-switching smoothly.
- **Edit selected text with your voice** — Highlight any text, hold `⌥ + ⇧`, and say *"rewrite as a concise email"* or *"translate to English"* to replace it in place.
- **Local by default** — Recognition and cleanup run on your Mac. An optional remote cleanup endpoint must be configured explicitly.

---

## Install

**Requirements:** Apple Silicon Mac (`M1` / `M2` / `M3` / `M4`) · macOS 14+ · 16 GB RAM recommended. Allow room for the app, approximately 4 GB of models, and the recording limits below.

### Option 1 · Download `.dmg` Installer (Recommended)

Zero Homebrew, zero Python, zero Xcode, and zero compiling required.

1. Download the latest **`Murm-v*-arm64.dmg`** from [**GitHub Releases**](https://github.com/sunstick/murm/releases/latest).
2. Open the `.dmg` and drag **Murm** into **`/Applications`** (or **`~/Applications`** on non-admin corporate Macs).
3. **First launch** — clear macOS Gatekeeper's unsigned-app quarantine flag once and open Murm:
   ```bash
   xattr -cr /Applications/Murm.app 2>/dev/null || xattr -cr ~/Applications/Murm.app
   open -a Murm
   ```
4. Click the **`waveform`** icon in the top macOS menu bar:
   - Click **Grant** to allow **Microphone** access.
   - Click **Grant Accessibility** for single-key hold-to-talk + auto-paste (personal Mac), **or** click **Use Clipboard Mode** on locked-down corporate / MDM Macs (uses zero-permission **`⌥ + Space`** + ready chime + `⌘V`).
   - Click **Start & Warm** — on first run, Murm downloads the default models into `~/.murm/models`, reusing compatible Hugging Face cache files.
   - Once the status dot turns green, hold your hotkey anywhere to dictate!

<details>
<summary>Option 2 · Build from source</summary>

Use Apple Silicon, Xcode Command Line Tools, CMake and Ninja.

```bash
xcode-select --install  # if needed
brew install cmake ninja
git clone https://github.com/sunstick/murm.git
cd murm
bash scripts/install.sh --no-install
open macos/dist/Murm.app
```

- Run `bash scripts/install.sh` without the flag to install the app. Quit the existing copy first. Choose **Start & Warm** inside Murm to download models.
- To package a self-contained disk image, run `bash macos/scripts/build_dmg.sh`. Use `MURM_DIST_DIR` with an absolute path to isolate a test build.
- The build downloads pinned MLX native files, sglang-omni and llama.cpp. It requires no Python interpreter or virtual environment. Set `SGLANG_OMNI_DIR` to reuse an existing source checkout.
- **Keep macOS permissions across local rebuilds**: ad-hoc signatures reset TCC permissions on recompile. Create a self-signed **Code Signing** certificate named `Murm Dev` in **Keychain Access → Certificate Assistant → Create a Certificate…**, then run `bash macos/scripts/build_app.sh --install`.
- **Remove local C++/Swift build intermediates**: `rm -rf .build macos/.build`.

</details>

---

## How to Use

| Action | Personal Mac (With Accessibility) | Corporate Mac (Clipboard Mode, No AX) | What happens |
| :--- | :--- | :--- | :--- |
| **Dictate** | Hold **Right Option (`⌥`)** | Hold **`⌥ + Space`** (or **`⌃ + Space`**) | Live preview appears at bottom of screen; release → auto-paste or auto-copy (`⌘V`) |
| **Voice Command** | Select text, hold **`⌥ + ⇧`** | Copy text (`⌘C`), hold **`⌥ + ⇧ + Space`** | Speak an edit/translation instruction → replaces selection or updates clipboard |
| **Cancel** | Press **`Esc`** while holding | Press **`Esc`** while holding | Aborts recording immediately |

### Menu Bar Controls

Click the **`waveform`** icon in the menu bar to:
- **Dictionary & Snippets…** — Add custom names, acronyms, technical jargon (supports comma-separated bulk input), or voice expansion triggers (e.g. `"my email"` → `"you@example.com"`). Takes effect immediately with no restart.
- **Hotkey** — Choose single-modifier **Right `⌥` / `Fn` / Right `⌘`** (with Accessibility) or zero-permission **`⌥ + Space` / `⌃ + Space`**.
- **Mode** — **Clean (LLM)** for smart filler/disfluency cleanup, or **Raw (Fast)** for instant ~250 ms verbatim transcription.
- **Style** — **Auto (by App)** adapts tone automatically:
  - Slack, Lark, Messages, WeChat, Discord → `chat`
  - Mail, Outlook, Spark → `email`
  - Cursor, VS Code, Terminal, Ghostty, iTerm2 → `code`
  - Everything else → `default`
- **Memory & History** — Local ASR and LLM workers load lazily on demand and stay warm in memory by default. Click the per-row eject (`⏏`) button whenever idle to unload either model and free memory. Click any recent item to copy it again.

---

## Local history and recording retention

Open **Recordings & Storage** in the menu bar to turn recording on or off, set limits, check the last save, or delete recent audio by recording, date or all at once. Choose **Save Changes** to apply settings immediately. Lowering limits can delete older WAVs. Deleting recent audio keeps text history and separately archived copies.

By default, the native app keeps up to **2 GB** of local WAVs for **180 days** under `~/.murm/recordings/`. It prunes oldest first and skips new audio if saving it would leave less than **2 GB** free. Turning recording off lets existing files expire. Cancelled dictations are discarded. A committed dictation whose inference fails can still retain audio and a failure label. No background AI review runs.

History in `~/.murm/murm.db` includes app/window context, style, glossary, model and prompt versions, raw transcript, text before snippet expansion and final output. Treat both history and audio as sensitive.

For direct edits to `~/.murm/config.json`, relaunch the app after saving. Units are decimal MB.

| Key | Default | Meaning |
| --- | --- | --- |
| `save_recent_audio` | `true` | Save new WAVs |
| `recent_audio_retention_days` | `180` | Maximum age |
| `recent_audio_max_mb` | `2000` | Rolling audio budget |
| `recent_audio_min_free_mb` | `2000` | Disk space reserved |
| `recent_audio_max_files` | omitted | Optional legacy cap, removable in settings |

Setting the age, audio budget or file count to zero clears tracked rolling recordings at launch. To pause capture without clearing them, use `save_recent_audio`.

The optional [`$murm-refine` workflow](bench/README.md) runs separately. Archived cases have separate retention.

## FAQ & Uninstall

- **macOS says *"Murm is damaged"* or *"Apple could not verify Murm"***
  Murm is an open-source indie build without a paid Apple notarization certificate. Run `xattr -cr /Applications/Murm.app` (or `~/Applications/Murm.app`) once in Terminal, then open it again.

- **Corporate / MDM Mac without admin access or Accessibility permission**
  Drag `Murm.app` into `~/Applications` instead of `/Applications`, then click **Use Clipboard Mode** in the menu bar. Murm will use Carbon `RegisterEventHotKey` (`⌥ + Space`) with zero system permissions required.

- **Lower memory use**
  Choose Raw mode and use the per-row eject (`⏏`) button when idle to unload local models. To re-enable automatic idle unloading, set `llm_idle_unload_s` and/or `asr_idle_unload_s` (in seconds; `0` disables) in `~/.murm/config.json` alongside `"idle_policy_version": 2` (unversioned legacy configs are reset once on upgrade to the stay-warm default), then relaunch Murm for edits to take effect. For a smaller cleanup model set both `llm_gguf_repo` and `llm_gguf_file` in `~/.murm/config.json` and relaunch. The old `llm_model_repo` setting no longer controls the app.

- **Uninstall**
  Quit Murm and move the app to Trash. Keep `~/.murm` to retain history, recordings, vocabulary, settings and model downloads. Removing that directory also removes archived cases. Hugging Face caches may be shared by other apps.

## Architecture and migration

The menu bar app supervises two native workers directly. See the [runtime overview](docs/architecture-and-benchmark.md) and [benchmark instructions](bench/README.md).

The standalone `sotto` CLI, `sottod`, its Unix socket and the port 18765 API have been retired. Existing app settings, history, dictionary and snippets remain in place. Remove obsolete shell aliases or symlinks if you created them. Stop any running legacy daemon before retiring its environment. Scripts that depend on file dictation or the old HTTP API require migration. The benchmark runner does not provide those public interfaces.

## License

Apache-2.0 — see [LICENSE](LICENSE).
