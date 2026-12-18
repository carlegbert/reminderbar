# reminderbar

macOS menu bar app that tracks GitHub PRs waiting on your review, using the `gh` CLI.

## DISCLAIMER

This is entirely vibecoded. I don't even known swift. Use at your own risk.

## Install

Requires `gh` (logged in) and the Xcode command line tools (`swiftc`).

```
./install.sh
```

Builds to `~/.local/bin/reminderbar` and registers a LaunchAgent so it starts at login. Re-run the install script after any code change.

## What it does

- Menu bar shows `PR n`. Turns red with `● NEW` when a new review request arrives; opening the menu clears it.
- Lists PRs awaiting your review, plus PRs you've commented on but not approved (GitHub drops you from "requested" after any review).
- Weekday notification at 8am (sent on first successful fetch after 8am if GitHub was unreachable).
- Shows `PR ⚠︎` if GitHub is unreachable (e.g. no network/VPN) or `gh` is logged out, and retries every minute.
- Hold Alt/Option/⌥ and click a PR to dismiss it. Restore from the "Dismissed" submenu.

State is saved in `defaults read reminderbar`.

## Uninstall

```
./uninstall.sh          # add --purge to also delete saved state
```
