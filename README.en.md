# agy-cli-switcher

<p align="center">
  <a href="README.md">简体中文</a> |
  <a href="README.en.md">English</a> |
  <a href="documents/CHANGELOG.md">Changelog</a>
</p>

<p align="center">
  <a href="https://github.com/Cmochance/agy-cli-switcher/stargazers"><img alt="GitHub stars" src="https://img.shields.io/github/stars/Cmochance/agy-cli-switcher?style=social"></a>
  <a href="LICENSE.txt"><img alt="License" src="https://img.shields.io/github/license/Cmochance/agy-cli-switcher"></a>
  <a href="https://www.swift.org/"><img alt="Swift" src="https://img.shields.io/badge/Swift-5.10-F05138?logo=swift&logoColor=white"></a>
  <a href="https://developer.apple.com/macos/"><img alt="macOS" src="https://img.shields.io/badge/macOS-13%2B-000000?logo=apple&logoColor=white"></a>
</p>

**agy-cli-switcher** switches Antigravity CLI (`agy`) and Google Colab CLI (`colab`) logins on macOS. It comes in two forms: the `agy-cs` command for the terminal, and the menu bar tool Agy Switcher. Both are the same program and use the same data. Install either one, or both.

Current version **v0.2.5** (see [Changelog](documents/CHANGELOG.md)).

## What it does

- Switch between `agy` or `colab` (`agy-cs colab <command>`) logins, and keep the name, email, and active record
- Agy Switcher lists the saved accounts and their quota in the menu bar. Click one to switch, or use the bottom-bar button to toggle between Antigravity and Colab
- `agy-cs ls` shows each Antigravity account's plan and Gemini 5-hour and 7-day quota; `agy-cs colab ls` shows Colab CU balance, hourly burn rate, and active assignments
- `agy-cs switch` chooses in the terminal. Item 1 is the current account and cannot be selected. Item 2 adds an account. Later items are saved accounts. `agy` then starts in this terminal (Colab exits cleanly without spawning a nested shell)
- `agy-cs switch add` adds an account directly, without the menu. Antigravity keeps the current login, then opens `agy` in the terminal. Colab opens a browser and finishes after you allow access, without a terminal
- `agy-cs switch <name>` only switches. It does not start `agy`
- The current account is whatever login is actually in the keychain. When an `agy` that is still open writes its own login back, the display follows
- A login in the keychain that has not been saved yet is saved automatically, under the characters before `@`; if another account holds that name, `-2` is added
- Switching to another email deletes `~/.gemini/antigravity-cli/.quota_cache.json`. `~/.gemini/antigravity-cli/conversations` stays in place
- With no language chosen, the interface follows the system language. Codes: `zh-Hans`, `zh-Hant`, `en`, `ja`

## Install

Requires macOS 13 or later, on Apple silicon or Intel. Pick either form below.

### The menu bar tool, Agy Switcher

1. Download `Agy-Switcher-v0.2.5-macOS-universal.dmg` from [Releases](https://github.com/Cmochance/agy-cli-switcher/releases/latest), open it, and drag `Agy Switcher.app` onto the Applications folder next to it
2. The first time you open it, macOS blocks it, because it is not notarized by Apple. Go to System Settings → Privacy & Security and click Open Anyway

You can also download it in the terminal. A file downloaded this way has no `com.apple.quarantine` mark, so there is nothing to allow in System Settings:

```bash
tmp="$(mktemp -d)" && \
  curl -fL -o "$tmp/Agy-Switcher.dmg" https://github.com/Cmochance/agy-cli-switcher/releases/download/v0.2.5/Agy-Switcher-v0.2.5-macOS-universal.dmg && \
  hdiutil attach -quiet -nobrowse -readonly -mountpoint "$tmp/mnt" "$tmp/Agy-Switcher.dmg" && \
  { ditto "$tmp/mnt/Agy Switcher.app" "/Applications/Agy Switcher.app"; copied=$?; hdiutil detach -quiet "$tmp/mnt"; [ "$copied" -eq 0 ]; } && \
  open "/Applications/Agy Switcher.app"
```

The directory made by `mktemp -d` can only be entered by you, and each step runs only if the one before it succeeded. The disk image is detached whether or not the copy succeeded.

To update, quit Agy Switcher and delete the old `Agy Switcher.app` first, then install the new one.

### The `agy-cs` command

The prebuilt command is a single file:

```bash
mkdir -p ~/.local/bin
curl -fL https://github.com/Cmochance/agy-cli-switcher/releases/download/v0.2.5/agy-cs-v0.2.5-macOS-universal.tar.gz | tar -xz -C ~/.local/bin
```

If Agy Switcher is already installed, there is nothing more to download. The app contains the same program:

```bash
mkdir -p ~/.local/bin
ln -s "/Applications/Agy Switcher.app/Contents/MacOS/agy-cs" ~/.local/bin/agy-cs
```

Or build it from source, which needs Swift from Xcode or the Command Line Tools:

```bash
git clone https://github.com/Cmochance/agy-cli-switcher.git
cd agy-cli-switcher
make install
```

`make install` builds the release binary and points `~/.local/bin/agy-cs` at `build/agy-cs` in this checkout.

The terminal needs `~/.local/bin` on `PATH`:

```bash
export PATH="$HOME/.local/bin:$PATH"
```

Each download has a file of the same name plus `.sha256` on the same page. Put the two side by side to check it, for example `shasum -a 256 -c Agy-Switcher-v0.2.5-macOS-universal.dmg.sha256`.

## Quick start

1. Run `agy-cs` to see saved accounts
2. Run `agy-cs switch` to choose an account, or to sign in to a new one
3. Run `agy-cs help` to see every command

## The menu bar tool

Click the icon in the menu bar to open the panel.

- Each row is one saved account: Antigravity shows email, plan, and the 5h and 7d quota; Colab shows email, CU balance, hourly burn rate, and active assignments. The ticked row is the current account; when one login is saved under several names, all of those rows are ticked and show the name after the email
- The button to the right of "Add account…" switches the active panel provider between **Antigravity** and **Colab**, persisted in `~/.agy-cs/provider`
- Click a row to switch to it. This is the same as `agy-cs switch <name>` (or `agy-cs colab switch <name>`): it only switches and does not start `agy`
- Press a row and drag it up or down to change the order. This is the same as `agy-cs move <name> <position>`
- When you save the current login under a name that already holds another account, the panel asks before replacing it
- "Refresh quota" is the same as `agy-cs refresh quota`. When the panel opens and the quota records are more than a minute old, it looks them up in the background by itself; a spinning arrow on the button means a lookup is running
- "Add account…": Antigravity opens a terminal that runs `agy-cs switch add`. Colab signs in through the browser and finishes after you allow access; if the browser shows a code instead, paste it in the panel. Open the panel again afterwards to see the new account
- In Antigravity mode, the top bar switches between **Accounts / Session / Stats**: **Session** shows the live context window breakdown, compaction badge, generation speed, 5-minute cache observation countdown, and subagent rollups; **Stats** shows request/token/API-reference cost sparklines, the 53-week heatmap, and the model health timeline across weekly quota or preset time ranges (closing the panel resets to **Accounts**)
- The `…` at the end of a row renames or deletes it. The gear saves the current login, toggles blocking old Antigravity session write-backs, toggles showing live context & speed in the menu bar, toggles switching agy sessions in Ghostty along with the account, changes the language, and quits
- Right-clicking the menu bar icon also lets you quit
- Opening the panel reads the recorded results and the email of the current login in the keychain. When the records are more than a minute old, it starts a separate background lookup (the same as `agy-cs refresh quota`), at most once a minute. The closed panel makes no request

## Commands

| Command | What it does |
|---|---|
| `agy-cs` | List saved accounts |
| `current` | Show the email of the login in the keychain |
| `list` | List saved accounts with the most recently recorded plan and quota. `ls` is the same |
| `save <name>` | Save the current login under a name. A name that already holds another login is not replaced |
| `save <name> --force` | Replace another login that is already saved under that name |
| `switch` | Choose in the terminal. Item 1 is the current account and cannot be selected. Item 2 adds an account. Later items are saved accounts. `agy` then starts in this terminal |
| `switch add` | Add an account directly, without the menu. The current login is kept, then `agy` opens |
| `switch <name>` | Switch to a saved account without starting `agy` |
| `next` | Switch to the next saved account |
| `refresh quota` | Look up the plan and quota of every saved account again, then list them |
| `rename <new>` | Rename the current account |
| `rename <old> <new>` | Rename one saved account |
| `move <name> <position>` | Move an account to that position in the list. 1 is the top. `ls`, the `switch` menu, `next` and the menu bar panel all follow this order |
| `rm <name>` | Delete a saved copy. The current login stays |
| `guard` | Show whether blocking old Antigravity session write-backs is enabled |
| `guard on` / `off` | Enable or disable blocking old-session write-backs. When on, switching watches existing `agy` processes and restores the target login if an old session writes back |
| `stats` | Show local Antigravity usage overview, heatmap, and model health timeline (merges Desktop and CLI) |
| `session` | Show context window breakdown, cache observation, and token generation speed for an Antigravity session |
| `statusbar [on\|off]` | Enable or disable live context and speed display in the menu bar |
| `relaunch [on\|off]` | Enable or disable switching agy sessions in Ghostty along with the account; see the next section |
| `language` | Show or change the interface language. `lg` is the same |
| `help` | Show every command |

## Switching agy sessions along with the account

Off by default. After `agy-cs relaunch on` (or the toggle in the panel's gear menu), switching to another email lists the `agy` sessions that are still open and asks, for each one, whether to switch it. The default is to keep it:

- Panel: one row per session with "Don't restart | Restart", and a single "Confirm" at the bottom. Leaving everything at the default only switches the account. Closing the panel before confirming changes nothing
- Terminal: `switch <name>`, `next`, `switch` without a name, and `switch add` ask `[y/N]` per session; pressing Enter keeps it. Without a terminal every session is kept
- A session you choose to switch is ended (a single `SIGTERM`) and reopened in the same Ghostty pane with the new account: one with a conversation runs `agy --conversation=<id>` and continues it; one that has not sent a message yet reopens with its original arguments
- Sessions running a task are marked, because restarting interrupts them. A session that starts a task after you chose is not interrupted
- Only Ghostty 1.4.0 or later is supported. Sessions in other terminals or in tmux, and sessions that cannot be identified safely, are skipped with a reason, such as "\"xxx\" was skipped: not running in Ghostty"
- The first time the panel controls Ghostty, macOS asks whether Agy Switcher may control Ghostty. Running the command line inside Ghostty does not ask
- Text typed into a session's input box but not sent is not kept

## Plan and quota

```
* alice  alice@example.com  Pro   5h 62% 11-21 23:35  7d 100%
  bob    bob@example.com    Free  7d 99% 11-28 18:23
```

- Each entry is the percentage left, followed by the reset time in the local time zone. At 100% the reset time is not shown
- An entry whose reset time has passed is shown as 100%
- A quota the account does not have is left out, with no placeholder. A free account usually shows only the 7-day quota
- `Pro (non-paid)` means the plan is Pro but Google does not count it as a paid subscription. Such an account cannot use Gemini 4 models reserved for paid subscribers (Carbon, Neon, etc.)
- `ls` only reads the recorded results and makes no request
- While `agy` is in use, the current account's quota follows the numbers `agy` itself records on this Mac (about once a minute while it is working), without waiting for the next lookup. They are used only when they can be matched to the same account
- `agy-cs refresh quota` asks for every account right away and lists the result
- After a `switch`, `next`, or a new account, a separate background process does the lookup. The switch does not wait for it and is not affected by it; `ls` is usually up to date a few seconds later. If that background lookup missed an account, the next `ls` says so
- The requests go to the endpoints `agy` itself uses. Google does not document them, and they may stop working after an `agy` update

## Where data lives

| Location | Contents |
|---|---|
| `~/.agy-cs/` | Antigravity names, emails, the active record, the order, the language, `provider`, `block-writeback`/`guard.json`, `status-telemetry`, `relaunch-sessions`, `account-timeline.json`, sanitized telemetry cache/90-day archive, and the plan and quota records. No login secrets. `add-account.command`, used by "Add account…", lives here too |
| `~/.agy-cs/colab/` | Colab non-secret account records, order, CU usage cache, and locks |
| `~/.gemini/antigravity-cli/accounts/` | `agy`'s own login copies |
| `~/.gemini/antigravity-cli/cache/quota_snapshot.json` | The quota `agy` itself records for the current login. Only read, to show the current account's quota; never changed or deleted |
| `~/.config/colab-cli/accounts/` | Colab saved login copies and per-account `sessions.json` / `sessions.attached.json` backups (`history/` and `colab.log` stay untouched) |
| Generic password items in the login keychain | Antigravity uses service `gemini`, account `antigravity`; Colab uses service `google-colab-cli`, account `oauth_token`. A switch replaces only the matching item |

Directories are mode `700`. Files are mode `600`.

## Interface text

The four languages live in [`Sources/AgyAccount/i18n`](Sources/AgyAccount/i18n). Edit the txt file directly. The format is in that directory's `README.md`. Then run `make install`.

## Local development

```bash
make test       # swift test --disable-sandbox
make install    # rebuild and update ~/.local/bin/agy-cs
make app        # build "build/Agy Switcher.app"; open it with: open "build/Agy Switcher.app"
make dist       # build the two release packages and their .sha256 files in dist/
```

`make test` runs `swift test --disable-sandbox`.

Pushing a tag that starts with `v` runs the release workflow: the tests, `make dist`, then a draft release. The tag has to match the version in `Packaging/Info.plist`.

## License

MIT License. Full text: [LICENSE.txt](LICENSE.txt).
