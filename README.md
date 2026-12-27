<div align="center">

<img src="docs/icon.png" width="160" alt="Widmut app icon" />

# Widmut

**The modern, powerful, and private Mac cleaner.**  
A fast, native macOS application designed to clean caches, uninstall apps with all leftovers, visualize and manage disk space, optimize performance, and protect your privacy.

<a href="#quick-navigation">Jump to a feature</a> · <a href="https://github.com/VedasarathiV/widmut">View source</a>

<p>
<a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0-2fa37a" alt="GPL-3.0 license" /></a>
<a href="#requirements"><img src="https://img.shields.io/badge/macOS-14%2B-111?logo=apple" alt="macOS 14 or later" /></a>
<a href="https://github.com/VedasarathiV/widmut/actions/workflows/ci.yml"><img src="https://github.com/VedasarathiV/widmut/actions/workflows/ci.yml/badge.svg?branch=main" alt="macOS CI" /></a>
</p>

<br/>

<img src="docs/widmut-preview.png" width="880" alt="Widmut macOS overview and live system monitor" />

</div>

---

## Quick navigation

<p id="quick-navigation">
<a href="#free-up-space">Free up space</a> ·
<a href="#cleanup">Clean caches</a> ·
<a href="#uninstaller">Uninstall apps</a> ·
<a href="#developer-storage">Developer storage</a> ·
<a href="#ai-models">Manage local AI</a> ·
<a href="#safety-and-privacy">Safety and privacy</a> ·
<a href="#building-from-source">Build from source</a>
</p>

<details>
<summary><strong>Choose what you want to do</strong></summary>

| Your goal | Start here |
|---|---|
| Find a safe way to make room | [Free Up Space](#free-up-space) |
| Preview and clean temporary files | [Cleanup](#cleanup) |
| Remove an app and review its leftovers | [Uninstaller](#uninstaller) |
| Check Xcode, Docker, or VM storage | [Developer storage](#developer-storage) |
| See what local AI models use | [AI Models](#ai-models) |
| Understand CPU, memory, or heat warnings | [Mac Checkup](#mac-checkup) |

</details>

## Highlights

* **100% Free & Open Source:** Full GPL-3.0 license. No subscriptions, no ads, no telemetry, no tracking.
* **Modern Pro Design:** Solid dark surfaces with soft, distinct light tints per feature and full-pill controls, built entirely with native SwiftUI and SF Pro typography.
* **Review Before Cleanup:** Widmut previews actions before you confirm. Storage items go to the Trash; cache and AI model removal explain when deletion is permanent.
* **Storage Clarity:** Interactive folder map, cleanup estimates, Trash guidance, and observed Mac free space before and after a run.
* **Guided Space Recovery:** One read-only starting point for cleanup and storage scans, with separate estimates, clear safety notes, on-demand large-app sizing, and expandable Docker and VM storage review for developers.
* **App Uninstaller & Leftover Cleaner:** Completely remove applications alongside their hidden Application Support, cache, and preference files.
* **AI Model Manager:** Inspect Apple Intelligence assets, Ollama models, and LM Studio models. See what is loaded in memory; unload local models or remove their disk files with provider-specific safeguards.
* **Live System Monitor:** Real-time menu bar and dashboard monitor for CPU, memory pressure, battery, network, and disk usage.
* **Mac Checkup:** Flags sustained CPU load, high memory pressure, low storage, and high reported CPU temperature. Apple’s on-device model can explain measured findings when available; it never chooses or runs cleanup actions.
* **Low Storage Alerts:** Optional threshold notifications while Widmut is running.
* **Developer Cache Cleanup:** From Cleanup, preview and clear selected Xcode, npm, pip, Yarn, or Homebrew cache folders in a one-time run. Project folders and source files are not targets. Active tools, open files, or inconclusive safety checks cause a cache to be skipped.
* **Scheduled Safe Cleanup:** On first launch, Widmut offers weekly setup for regenerable developer caches, shows the current size, and asks once before enabling it. A fresh install starts with the developer-cache preset; browser caches are not included. You can change the selection or choose a low-storage rule in Settings; cleanup stays off until you opt in.

---

## Features

| Feature | Description |
|---|---|
| <a id="mac-checkup"></a>**Mac Checkup** | Real-time Mac vitals and a checkup with clear next steps for storage, CPU, memory, and temperature |
| <a id="free-up-space"></a>**Free Up Space** | A read-only recovery plan for temporary files and safe-to-review storage items, on-demand large-app sizing, and separate Docker and VM inventory for developers |
| <a id="cleanup"></a>**Cleanup** | Scan and preview system and user caches, log files, and temporary data with one-click safe cleaning |
| <a id="uninstaller"></a>**Uninstaller** | Comprehensive app catalog sorted by size or name with leftovers detection for already-deleted apps |
| **Speed Up** | Preview and run supported system maintenance routines |
| **Storage** | Folder-by-folder space visualizer, safe review actions, Finder reveals, and clear Trash/free-space feedback |
| <a id="ai-models"></a>**AI Models** | Inspect Apple Intelligence, Ollama, and LM Studio models; see memory and disk use; unload or remove with explicit confirmation. Keep Apple Intelligence off for good with the Widmut configuration profile (below) |
| **Dev Hub** | Listening TCP ports with verified process identities, one-click **Stop All** for dev servers, and confirmed project-junk trashing |
| **Proactive Alerts** | While Widmut runs: low storage, sustained high CPU, dev servers left running, battery thresholds, new background services, growing caches, and a warning as macOS starts sleeping with work still running |
| **Privacy** | Review the system preferences Widmut can change, with an undo journal |
| **Activity** | Searchable audit trail of actions, scheduled cache cleanup, and observed free-space changes |
| **Settings** | Protected paths, optional low-storage notifications, scheduled package-cache cleanup, login behavior, and menu bar controls |
| **Menu Bar Tray** | Discreet, lightweight status monitor with quick actions right from your menu bar |

<a id="developer-storage"></a>

<details>
<summary><strong>How developer storage review works</strong></summary>

Xcode and package-manager cache estimates appear in Cleanup. Widmut can also inventory Docker usage and host-allocated Colima/Lima VM files. Docker usage is checked when requested; VM disk limits are shown separately from bytes allocated on the Mac. Widmut does not remove VM files from this inventory.

Colima profiles are matched to their Lima instance and backing disk, so a stopped profile still reports the storage it occupies on the host. If the active Docker context belongs to a stopped Colima profile, Widmut names that profile and explains how to retry after starting it.

</details>

---

## Keyboard Shortcuts

| Shortcut | Action |
|---|---|
| <kbd>⌘</kbd> <kbd>1</kbd> … <kbd>⌘</kbd> <kbd>9</kbd>, <kbd>⌘</kbd> <kbd>,</kbd> | Jump directly to any page |
| <kbd>⌘</kbd> <kbd>R</kbd> | Rescan or stop current scan |
| <kbd>⌘</kbd> <kbd>F</kbd> | Search applications in Uninstall |
| <kbd>Esc</kbd> | Clear current selection |
| <kbd>Return</kbd> | Confirm selected action |

---

## Installation

### Requirements
* macOS 14.0 (Sonoma) or later
* Intel or Apple Silicon Mac

### Install a release

Download `Widmut.dmg` from [GitHub Releases](https://github.com/VedasarathiV/widmut/releases), open it, and drag Widmut to Applications. The free direct-download build is ad-hoc signed and not notarized, so macOS may ask you to approve first launch with **Control-click → Open** or **System Settings → Privacy & Security → Open Anyway**. Keep Gatekeeper enabled; do not remove quarantine with `xattr`.

### Local AI connections

Widmut reads Ollama and LM Studio through their local services on this Mac. It does not send model names, paths, or model data to a remote service. LM Studio must have its local server running; its downloaded model folders can be moved to the Trash only when Widmut can match the listed model to the selected models folder. Ollama removal uses Ollama’s local delete API and is permanent. A confirmation names the selected model and action.

Apple Intelligence assets are owned by macOS. Widmut measures only supported model sets it can identify and asks Apple’s asset service to purge those sets. macOS can reject a request, delay reclaiming the space, or download assets again; Widmut reports the service result and never sends a guessed or empty purge list.

#### Keep Apple Intelligence off (profile + purge)

Purging alone is temporary: macOS downloads the models again. Widmut includes the full flow from [RemoveMacAI](https://github.com/omlahore/RemoveMacAI) (MIT; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)) so the removal sticks:

1. Open **AI Models → Keep Apple Intelligence off**.
2. Tick any features you want to keep (Siri, Writing Tools, …); everything unticked will be turned off.
3. Click **Install / update profile**, then approve **“Widmut — Apple Intelligence Off”** in **System Settings → General → Device Management** (your password/Touch ID is required; nothing changes until you approve it there).
4. Back in Widmut, press **Refresh** on the card, then **Purge models** above it. Locked model sets are retried automatically after 5 s and 15 s.
5. Verified result on the development Mac (macOS 27.2.1): 6.79 GB of Apple Intelligence purged, free space 18.9 GB → 24.5 GB, Siri off (`Assistant Enabled = 0`), and all six model-download overrides forced to a refused Apple CDN path so the models cannot silently return.

To undo everything, remove the profile in **System Settings → General → Device Management**; the models can then download again.

Widmut only generates the profile; it cannot approve it for you. The profile is written to `~/Downloads/Widmut-AppleAI.mobileconfig` so you can inspect it before approving.

The Mac Checkup uses fixed measurements for warnings. On macOS 26 or later, when Apple’s on-device Foundation Model is available, it can summarize those findings locally. On earlier macOS versions, or when Apple Intelligence is unavailable, the measured warnings and next steps still work.

One-time developer-cache cleanup is available from the Cleanup page and does not enable a schedule. On first launch, Widmut offers weekly setup for npm, pip, Yarn, Homebrew downloads, and Xcode build data when no prior cache selection exists, previews its current size, and asks once before enabling it. Browser caches are not selected. Scheduled Safe Cleanup requires notification permission and stays off until you opt in; the first weekly run is seven days later. You can change the selection or choose a low-storage rule in Settings. Widmut permanently clears only selected folders when the rule is due. Homebrew’s cache location comes from `brew --cache`, so custom `HOMEBREW_CACHE` locations are respected; Widmut only targets its `downloads` subfolder. Package managers, browsers, and Xcode are checked before their caches are cleared and are skipped while active. Widmut also checks selected cache folders for open files with a four-second timeout, and skips the folder if macOS does not return a conclusive result or if its path changes during the check. Package downloads may need to be fetched again, and Xcode build outputs are regenerated when needed. Widmut checks while it is running; if it was closed, it checks again the next time it opens.

### Building from Source

Widmut requires only the standard Swift toolchain and command-line tools:

```bash
# Clone the repository
git clone https://github.com/VedasarathiV/widmut.git
cd widmut

# Run the test suite
swift test

# Build and bundle the application
./scripts/bundle.sh
```

The source build is ad hoc signed. See [release preparation](docs/RELEASE.md) for the no-cost release path and the optional Developer ID notarization path.

<a id="safety-and-privacy"></a>

### What Widmut can and cannot clean

Widmut previews each supported action and keeps automation limited to explicitly selected cache folders. Developer cache cleanup permanently clears only the named generated cache folders after you review the preview and confirm; project sources are not selected. Removing an app or model can affect its data; review the named paths and confirmation before proceeding. Disk space may remain occupied by Trash, snapshots, or macOS-managed storage after a cleanup. CPU usage and temperature are measurements that Widmut can explain; they are not storage items and cannot be “cleared.”

---

## Storage numbers you can trust

Every free-space figure in Widmut comes from one source: the Data volume’s physical free bytes (`AccurateDiskMetrics`), cross-checked against Finder and `diskutil` (verified: app 18.82 GB vs `diskutil` Container Free 18.9 GB on the same live disk). Purgeable space is always shown separately and never added into “free”.

## Recent verification (December 2026 audit)

An inch-by-inch audit of every page, store, and provider on macOS 27.2.1 found and fixed:

* **One-gold-icon theme** — every feature icon previously collapsed to a single amber accent; each page now has its own soft light tint, and all buttons are full pills.
* **Sluggish navigation** — page animation, stagger delays, and blur were cut (0.38–0.5 s → 0.16–0.2 s) so clicks respond instantly.
* **Two competing disk sources** producing mismatched free-space numbers — unified on the Data volume.
* **Missing Apple Intelligence profile** — purge existed, but the “keep it off” profile did not; it is now implemented (above).
* **Purge lock failures** — locked model sets now retry automatically (5 s, 15 s), matching RemoveMacAI.
* **Dead DNS switcher** — the active-service parser dropped “Wi-Fi”, so DNS could never be read; fixed and verified (service, IP, and servers now populate).
* **Misleading post-purge state** — an emptied inventory now reads a true 0 bytes instead of “size unavailable”.
* **Speed Up hero contradiction** — a finished scan no longer says “Not scanned yet”.
* **Dev Hub Stop All**, **proactive alerts** (storage/CPU/ports/battery/services/cache + sleep warning), and a **Full Disk Access** shortcut where scans are blocked.

Verified live: Cleanup scan (39 items, 4.94 GB), Uninstaller catalog (58 apps, 153 Homebrew formulas), Duplicates (exact SHA-256 groups on test files), Dev Hub port stop (sacrificial server killed; user servers untouched), Ollama online / LM Studio offline detection, battery and sleep-assertion reads, and the full test suite — **93 tests passing**, release-bundle checks passing.

---

## License

Widmut is free software licensed under the **GNU General Public License v3.0** ([GPL-3.0](LICENSE)).

---

Developed by [DigiMartrix](https://digimartrix.com/).
