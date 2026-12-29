<a id="top"></a>

<p align="center">
  <img src="docs/assets/logo.png" width="700" alt="project-logo">
</p>

<h1 align="center">🔁 Claude Switcher</h1>
<p align="center"><em>A native macOS menu bar app that switches the Claude desktop app between accounts. Your chats, projects and running work come along.</em></p>

<p align="center">
    <a aria-label="ElsiKora logo" href="https://elsikora.com">
  <img src="https://img.shields.io/badge/MADE%20BY%20ElsiKora-333333.svg?style=for-the-badge" alt="ElsiKora">
</a> <img src="https://img.shields.io/badge/Swift%206-F05138.svg?style=for-the-badge&logo=swift&logoColor=white" alt="Swift"> <img src="https://img.shields.io/badge/SwiftUI-0071E3.svg?style=for-the-badge&logo=swift&logoColor=white" alt="SwiftUI"> <img src="https://img.shields.io/badge/macOS%2026-000000.svg?style=for-the-badge&logo=apple&logoColor=white" alt="macOS 26"> <img src="https://img.shields.io/badge/Xcode-147EFB.svg?style=for-the-badge&logo=xcode&logoColor=white" alt="Xcode"> <img src="https://img.shields.io/badge/Swift%20Charts-5856D6.svg?style=for-the-badge&logo=swift&logoColor=white" alt="Swift Charts"> <img src="https://img.shields.io/badge/license-Apache%202.0-D22128.svg?style=for-the-badge&logo=apache&logoColor=white" alt="Apache 2.0">
</p>

> [!NOTE]
> Claude Switcher is an unofficial tool. It is not made by, affiliated with or endorsed by Anthropic. "Claude" is a trademark of Anthropic.

## 💡 Highlights

- 🔁 One click switches Claude to another account. The app quits Claude cleanly, swaps the saved sign-in and opens Claude again.
- 🧵 Chats, projects and Claude Code sessions are the same in every account. Work that a switch cuts off continues by itself after the restart.
- 📊 Both limits of every account live in the menu bar with when they run out at your pace, and Claude Switcher can switch for you before they do, as rarely as it can.
- 💸 Analytics shows what your Claude Code usage would cost at API prices, what your plans covered and what extra usage paid for, by day, model, account and chat.

<p align="center">
  <img src="docs/assets/menu-bar.png" width="340" alt="The menu bar panel">
  &nbsp;
  <img src="docs/assets/switch.png" width="360" alt="The switch finished">
</p>

## 📚 Table of Contents

- [Description](#-description)
- [Tech Stack](#-tech-stack)
- [Features](#-features)
- [Screenshots](#-screenshots)
- [Architecture](#-architecture)
- [Project Structure](#-project-structure)
- [Prerequisites](#-prerequisites)
- [Installation](#-installation)
- [Usage](#-usage)
- [Privacy and Security](#-privacy-and-security)
- [Roadmap](#-roadmap)
- [FAQ](#-faq)
- [License](#-license)
- [Acknowledgments](#-acknowledgments)

## 📖 Description

The Claude desktop app is signed in to one account at a time. When you have more than one account, for example a personal and a work plan, changing accounts means signing out, signing in again, and losing the chats and running work of the other account.

Claude Switcher keeps a saved sign-in for every account you add. A switch quits Claude the way Claude quits itself, puts the other account's sign-in in place, and opens Claude again. Claude Code chats and projects are kept in one shared list, so every account sees the same chats. Chats the restart interrupted are marked the way Claude marks them on its own quit, so Claude continues them on launch.

It runs in the menu bar, reads each account's 5-hour and weekly limits from Anthropic, and suggests the account with the most room left.

### Real-World Use Cases

- **Several plans, one Mac**: keep a personal and a work subscription, and move between them without signing out.
- **Long agent runs**: when one account's 5-hour limit runs out mid-task, switch and let the same chats continue on the next account.
- **Weekly limits that would go unused**: move to an account whose week resets soon, so its remaining usage is not lost.
- **Knowing what you use**: see how many tokens Claude Code used, on which model and account, and what it would have cost at API prices.

## 🛠️ Tech Stack

| Category          | Technologies                                                      |
| ----------------- | ----------------------------------------------------------------- |
| **Language**      | Swift 6 (strict concurrency, warnings as errors)                  |
| **UI**            | SwiftUI, Liquid Glass, Swift Charts, AppKit for the HUD panel     |
| **Platform**      | macOS 26, `MenuBarExtra`, `SMAppService`, App Intents, UserNotifications |
| **Core library**  | `SwitcherCore`, a Swift package with no third-party dependencies  |
| **Storage**       | JSON files, SQLite (read-only, for Claude's cookie store), CommonCrypto |
| **Testing**       | Swift Testing                                                     |
| **Build**         | XcodeGen, `xcodebuild`                                            |

## 🚀 Features

- ✨ **One-click switch**: quits Claude cleanly (the same shutdown as quitting it yourself), swaps the sign-in and opens Claude again.
- ✨ **Add Account**: restarts Claude on its sign-in screen and keeps your current sign-in. Sign in with the other account and Claude Switcher picks it up.
- ✨ **Add Several Accounts**: chats a restart cuts off wait while you add accounts one after another; press Done on the last one and every waiting chat continues there. Forgot Done? The mode ends on its own when the limit runs out (moving to the account with room) or 30 idle minutes after the last account.
- ✨ **Shared chats and projects**: every account's Claude Code chat list holds the same chats. A chat you delete in one account goes from all of them at the next switch. Archiving, unarchiving or renaming a chat carries over at the next switch, also after switching accounts or workspaces in Claude itself.
- ✨ **Work continues after a switch**: chats that were mid-turn, running a command, waiting on a background agent, or stopped by the usage limit are marked as interrupted. When every account is out, the journal and a notification say which account has room again first, and when. Claude continues the main chats, and they check on their side sessions.
- ✨ **Live limits**: both limits of every account, as rings in the menu bar and the window, with their reset times and when they run out at the pace of the last checks.
- ✨ **Weekly-only accounts**: an account claude.ai sets no 5-hour limit, only the weekly one, gets an ∞ after its name in the list of accounts and in the menu bar, and its page shows the week alone.
- ✨ **Sign in again without leaving your account**: when claude.ai ends a saved sign-in, *Sign In Again* on the account's page opens claude.ai's sign-in page in a Chrome window of that account's own. Claude keeps working in the account it has; the window closes by itself and the new sign-in is saved.
- ✨ **Banned and suspended accounts**: mark an account banned from its menu or its page's … menu, and Claude Switcher leaves it out of automatic switching and stops reading it. When claude.ai suspends an account, it is marked Suspended on its own, with claude.ai's words, and comes back once claude.ai lifts it.
- ✨ **"Sign in again" seen**: when claude.ai calls an account's sign-in too old for Claude (Claude then shows "Sign in again" and its chats can't start), Claude Switcher reads it from Claude's own record and log, leaves the account out of rotation, and with automatic switching on moves off it at once. The mark goes once the account is signed in anew.
- ✨ **Accounts in groups**: the window and the menu bar list the accounts in rotation, those that need attention (sign in again, verify identity, suspended) and those left out (banned, free, excluded), with a count each; groups fold, and the window has a search field. Each account shows one status, and its page says what is wrong and has the button that fixes it.
- ✨ **Service mode**: signs in every account that needs it again, one after another in Chrome windows of their own, while Claude keeps working and nothing switches on its own until you press Done.
- ✨ **Fixing an account**: switch by hand to an account that can't work (or is full) and automatic switching stays there while you deal with it, until it works, you press Done, or 30 minutes pass.
- ✨ **Quick switches with many accounts**: Claude Switcher keeps an index of the chat lists and reads only what changed, before it closes Claude, so Claude is closed for seconds.
- ✨ **Sync Now**: reads one account's name, email, plan, workspaces and limits from claude.ai at once, for example after renaming it there.
- ✨ **Limit resets**: when claude.ai gives an account limit resets, a badge shows how many are left, and the account's page shows what each one refills (the 5-hour limit, the week, or what Fable used) and the date to use it by. You use a reset in Claude itself, once the account reaches its limit; Claude Switcher never uses one, and automatic switching does not count on them. When no account has room, the notice names the accounts that still have resets.
- ✨ **Subscription dates**: each account's page shows until when each of its plans is paid and whether it renews, as claude.ai's Billing settings say: its own plan, and a Team or Enterprise workspace's once one of your accounts is that team's admin (claude.ai shows a team's billing to its admins only; one admin's read shows on every member's seat). With less than a week left, a badge next to the limit resets, in the list of accounts and in the menu bar, says how long: orange for a plan that renews, red for one that ends.
- ✨ **KYC**: an account claude.ai asks to verify its identity is marked KYC. Automatic switching leaves it out and its usage isn't read while claude.ai keeps it turned off; the account's page opens claude.ai in Chrome to verify, and the switcher notices within half an hour when it's done.
- ✨ **Open in Chrome**: an account's claude.ai, its billing and subscription or its usage page opens in Google Chrome already signed in, from the account's page or a right-click on it. Each account has a Chrome profile of its own, apart from your own Chrome, and gets the switcher's saved sign-in before it opens. Logging out in that window signs the account out of Claude too.
- ✨ **Automatic switching** (optional), built to switch rarely, since every switch makes each open chat read its context again in the new account:
  - before the limit runs out at the current pace, or at your threshold at the latest; earlier on an account with extra usage on;
  - to the account whose free room would reset unused first, never to one that is already billing extra usage;
  - at a pause between replies when there is still room, waiting three minutes at most;
  - to an account whose week resets within a day, only when that week is worth clearly more than the switch costs;
  - leaving Enterprise accounts and workspaces out, if you choose;
  - paused for two hours with one click.
- ✨ **Same setup everywhere**: compares each account's connectors, tool permissions, plugins and skills on claude.ai with a reference account. Copy Setup adds what is missing, and only runs when you click it.
- ✨ **Workspaces**: an account in a team shows its Personal and Team workspaces, each with its own limits and its own setup; automatic switching counts every workspace, and you can leave one out. Switch workspaces in Claude, and the switcher follows.
- ✨ **Free accounts stay out of the way**: an account without a plan Claude Code runs on is marked Free and never rotated to.
- ✨ **Claude Code settings in sync**: session presets, folder permissions and sidebar sections follow you from one account to the next.
- ✨ **Analytics**: tokens, replies, cache hits and API-price value:
  - filtered by account and model, for today, 7 or 30 days, this month or all time;
  - a breakdown table by day, account, model or chat, sortable by every column;
  - what each plan covered and what extra usage paid for, and what claude.ai billed beyond each plan by day, in that account's currency.
- ✨ **Chats**: one table of every Claude Code chat across accounts. It shows status, project, model, tokens and API value, and opens a chat in Claude with a double click.
- ✨ **Shortcuts and Siri**: *Switch Claude Account*, *Switch to the Account with the Most Room* and *Get Claude Usage*.
- ✨ **Notifications**: when a limit resets, an account passes 90%, extra usage billed today passes an amount you set, or an account is billing with nowhere to move; and a morning summary of the day before.
- ✨ **A regular Mac app**: Dock icon, a window that stays, the menu bar panel, Settings… (⌘,) and Check for Updates… in the app menu.
- ✨ **Names follow claude.ai**: a new name, email or plan shows up within half an hour.
- ✨ **Safety backup**: before the first switch, Claude's chat lists, projects and the files a switch touches are copied. Every switch also keeps a backup of the files it changes.

## 📸 Screenshots

> All screenshots use the built-in demo mode (`--demo`): made-up accounts and chats.

<p align="center">
  <img src="docs/assets/account.png" width="860" alt="Account page with limits and setup">
</p>

<p align="center">
  <img src="docs/assets/workspaces.png" width="860" alt="An account with Personal and Team workspaces">
</p>

<p align="center">
  <img src="docs/assets/analytics.png" width="860" alt="Analytics">
</p>

<p align="center">
  <img src="docs/assets/chats.png" width="860" alt="Every chat of every account">
</p>

<p align="center">
  <img src="docs/assets/service.png" width="860" alt="Service mode: accounts signed in again one after another">
</p>

## 🏗 Architecture

### System Architecture

```mermaid
flowchart TD
    ui[SwiftUI app: menu bar panel, window, HUD, Shortcuts]
    model[AppModel: refresh loop, switch and add flows]
    engine[SwitchEngine]
    core[SwitcherCore]

    ui --> model
    model --> engine
    engine --> core

    core --- desktop[ClaudeDesktop: sign-in files]
    core --- process[ClaudeProcess: quit, launch, live chats]
    core --- chats[ChatSync and CutOffTurns]
    core --- api[AnthropicAPI: profile and usage]
    core --- web[ClaudeWeb and CloudSetup: claude.ai setup]
    core --- usage[UsageIndex, Pricing, Analytics]
```

### A Switch, Step by Step

```mermaid
sequenceDiagram
    participant U as You
    participant S as Claude Switcher
    participant C as Claude desktop
    U->>S: Switch to another account
    S->>C: Quit (SIGTERM, Claude's own graceful shutdown)
    C-->>S: Exited
    S->>S: Mark interrupted chats, save this account's sign-in
    S->>S: Put the other account's sign-in in place
    S->>C: Launch
    C->>C: Continue the marked chats
```

## 📁 Project Structure

```
Claude-Switcher/
├── App/ClaudeSwitcher/        # SwiftUI app: menu bar panel, window, HUD, intents
├── Sources/SwitcherCore/      # Switching, chat sync, usage, analytics (no UI)
├── Tests/SwitcherCoreTests/   # Swift Testing suite for SwitcherCore
├── Resources/                 # App icon (Icon Composer) and string catalog
├── docs/assets/               # Logo and screenshots
├── docs/dmg/                  # DMG window background, 1x and 2x
├── scripts/
│   ├── build-app.sh           # Build, and with --install put it in /Applications
│   ├── make-dmg.sh            # Pack the built app into build/Claude-Switcher.dmg
│   ├── dmg-settings.py        # DMG window layout (dmgbuild)
│   ├── render-dmg-background.swift
│   └── render-logo.swift      # Renders docs/assets/logo.png
├── project.yml                # XcodeGen project definition
├── Package.swift              # SwitcherCore package
├── LICENSE                    # Apache License 2.0
└── NOTICE
```

## 📋 Prerequisites

- macOS 26 or later
- The [Claude desktop app](https://claude.ai/download)
- To build from source: Xcode 26 and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)

## 🛠 Installation

### From a Release

1. Download `Claude-Switcher.dmg` from the [latest release](https://github.com/ElsiKora/Claude-Switcher/releases/latest) and open it.
2. Drag **Claude Switcher** onto **Applications**.
3. The build is not notarized, so macOS blocks it the first time. Open it once, then go to **System Settings → Privacy & Security** and click **Open Anyway**.

A `.zip` of the app is attached to each release too.

### From Source

```bash
git clone https://github.com/ElsiKora/Claude-Switcher.git
cd Claude-Switcher
scripts/build-app.sh --install
```

`scripts/build-app.sh` generates the Xcode project, builds a Release app into `build/`, and with `--install` replaces `/Applications/Claude Switcher.app` and opens it.

To pack it as a disk image like the releases (needs `pip install dmgbuild`):

```bash
scripts/make-dmg.sh
```

### Development Setup

```bash
swift test                     # SwitcherCore tests
xcodegen generate              # then open ClaudeSwitcher.xcodeproj
```

Run the app with `--demo` to see the interface with made-up accounts, without touching Claude (`--demo --panel` shows the menu bar panel alone):

```bash
"build/Claude Switcher.app/Contents/MacOS/ClaudeSwitcher" --demo --select=analytics
```

## 💡 Usage

### First Account

Open Claude Switcher while Claude is signed in. The account shows up within a minute.

> [!IMPORTANT]
> The first read asks for access to **Claude Safe Storage** in your keychain. That is the key Claude encrypts its sign-in with, and Claude Switcher needs it to read the sign-in. Click **Always Allow**.

> [!TIP]
> With automatic switching on, the menu bar panel asks you to allow Claude Switcher in **Privacy & Security → Accessibility**. When chats are working, Claude asks "Claude is still working" before it quits, and Claude Switcher answers **Quit anyway** for you. Without the permission, a switch waits up to 100 seconds for that answer and then closes Claude by force.

### More Accounts

Click **Add Account…**. Claude restarts on its sign-in screen and your current sign-in is kept. Sign in with the other account. Claude Switcher adds it and brings your chats and projects into it.

> [!WARNING]
> Never use **Sign Out** in Claude to change accounts: it ends the saved sign-in on Anthropic's side, and that account has to be added again.

### Switching

Click an account in the menu bar panel or in the window. The HUD shows each step: Close, Sign-in, Chats, Start. Chats that were working when Claude quit continue on their own once it is open again.

### Automatic Switching

In **Settings → Automatic Switching** you can turn on:

- **Switch when nearly full**: before the active account's limit runs out at the pace of its last checks (or at the threshold you pick, at the latest), Claude Switcher moves to the account whose free room would reset unused first, else the one with the most room. It only picks an account well below the threshold, never one already billing extra usage, and waits at least 10 minutes between automatic switches. When there is still room, it waits for a pause between replies, three minutes at most.
- **Use up expiring weeks**: when another account's week resets within a day with half or more left, Claude Switcher moves there once your chats have been idle for 15 minutes and no command is running, if that week is worth at least three times re-reading every open chat. A switch by hand pauses this for 5 hours.

**Pause Automatic Switching for 2 Hours** is in the menu bar panel and in Settings.

### Adding Several Accounts

Choose **Add Several Accounts…** in the menu bar panel, or from the arrow next to **Add Account…** in the window. Sign in to one account after another with **Add Another**: chats a restart cuts off wait instead of continuing, and nothing switches on its own. Press **Done** on the account they should continue in; Claude restarts once and continues them all there. If you forget, the mode ends on its own: when the signed-in account is nearly full it switches to the account with room and continues the waiting chats there, and 30 minutes after the last account was added it finishes once chats are idle.

### Workspaces

When an account belongs to a team, its page shows a **Workspaces** section: its own plan (Personal) and each Team or Enterprise workspace, with the limits of each. A checkmark marks the one Claude has open. Switch workspaces in Claude itself; Claude Switcher follows. Automatic switching counts every workspace and may move Claude between them when one runs low; turn off **Use for automatic switching** under a workspace to leave it out. Free workspaces and accounts without a plan Claude Code runs on are shown but never rotated to.

### Connectors

Connectors, plugins and skills live in a workspace on claude.ai, so each workspace has its own Setup section, compared with the reference you pick (any account or workspace). **Copy Setup…** adds what is missing, then reads claude.ai again and says what is there. New connectors are signed in to in Claude, under Customize → Connectors.

### Command Line

```bash
"/Applications/Claude Switcher.app/Contents/MacOS/ClaudeSwitcher" --status
```

Prints every saved account with its usage, then exits.

## 🔒 Privacy and Security

- Sign-ins stay on your Mac, in `~/Library/Application Support/Claude Switcher`.
- Access tokens are sent only to `api.anthropic.com`, to read each account's profile and usage. The claude.ai session cookie is sent only to `claude.ai`, to read and copy connectors, plugins and skills.
- The update check, which you can turn off, reads this repository's latest release from `api.github.com`. Nothing else leaves your Mac: no analytics, no telemetry.
- Analytics is read from Claude Code's own transcripts in `~/.claude/projects` and stays local.
- Copy Setup changes an account on claude.ai, so it only runs when you click it and confirm.

## 🛣 Roadmap

| Task / Feature                                          | Status         |
| ------------------------------------------------------- | -------------- |
| One-click switch with graceful quit and relaunch        | ✅ Done        |
| Shared chats and projects across accounts               | ✅ Done        |
| Continue interrupted chats and background work          | ✅ Done        |
| Live limits, suggestions and automatic switching        | ✅ Done        |
| Connector, plugin and skill setup from a reference      | ✅ Done        |
| Analytics and the all-chats table                       | ✅ Done        |
| Shortcuts, notifications, start at login                | ✅ Done        |
| Forecast-driven switching, pause, plan vs extra usage   | ✅ Done        |
| Personal and Team workspaces, setup per workspace       | ✅ Done        |
| Desktop and Notification Center widgets                 | 🚧 In Progress |
| Signed and notarized releases                           | 🚧 In Progress |

## ❓ FAQ

<details>
<summary><strong>Does it work with Claude Code in the terminal?</strong></summary>

Claude Switcher switches the Claude desktop app. Analytics and the chat list also read the Claude Code transcripts in `~/.claude/projects`, so terminal sessions count toward the totals.

</details>

<details>
<summary><strong>Will a switch interrupt my running agents?</strong></summary>

Claude has to restart to change accounts, so running turns stop. Before the restart, Claude Switcher marks every chat that was working, running a command, waiting on a background agent, or stopped by the account's usage limit. After the restart, Claude continues the main chats, and they check on their side sessions.

</details>

<details>
<summary><strong>What is "API value"?</strong></summary>

It is what the same tokens would cost through the Anthropic API, priced per reply with that reply's model. A subscription does not charge this. What claude.ai billed beyond a plan (extra usage) is shown separately, in the account's currency.

</details>

<details>
<summary><strong>Will macOS ask for keychain and Accessibility again after an update?</strong></summary>

0.4.4 to 0.8.0 are signed with the same ElsiKora certificate, so macOS keeps both between them. The other builds, 0.9.0 and 0.10.0 among them, are signed ad hoc, which makes each one a new app to macOS: when you update to or from one of them, click **Always Allow** once more, remove the old Claude Switcher from **Privacy & Security → Accessibility** with **−**, and allow it again from the menu bar panel.

</details>

<details>
<summary><strong>Can I undo everything?</strong></summary>

Before the first switch, Claude Switcher copies Claude's chat lists, projects and the files a switch touches to `~/Library/Application Support/Claude Switcher/safety-backup`. Every switch also keeps a backup of the files it changes in `backups/`.

</details>

## 🔒 License

This project is licensed under the **Apache License 2.0**. See [LICENSE](LICENSE) and [NOTICE](NOTICE).

## 🙏 Acknowledgments

- Built and maintained by [ElsiKora](https://github.com/ElsiKora)
- Based on [claude-account-switcher](https://github.com/SnlperStripes/claude-account-switcher) by SnlperStripes (Apache-2.0). The file layout it relies on, the switch rules and the chat import follow that project; the code and the interface are new.
- Charts by [Swift Charts](https://developer.apple.com/documentation/charts), project generation by [XcodeGen](https://github.com/yonaskolb/XcodeGen)

---

<p align="center">
  <a href="#top">Back to Top</a>
</p>
