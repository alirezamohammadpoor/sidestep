# Sidestep

A menu bar helper for the Mac. Click a link to Paper, Linear, Spotify or Discord
and it opens in the desktop app right away, without a browser tab in between.

macOS only lets an app's own maker do this properly (universal links, the way
Figma does it). These apps don't on the Mac, so their links open your browser
first, which then hands over to the app a second or two later and leaves a tab
behind. Sidestep catches the click instead. Your default browser stays as it is.

## What it does

- Watches left clicks in Claude, Slack, Linear, Scape, Notion, Notes and Mail (`allowedApps` in `main.swift`). Claude, Slack, Linear and Scape are measured; Notion, Notes and Mail are not yet.
- A link to the app you are already in is left alone.
- In the Dia browser a link is taken only when the page it sits on belongs to another site, so open.spotify.com and the other web versions keep working by clicking. Links typed or pasted into the address bar are not seen.
- If the click is on a link in the rule table, it opens the app link instead:

| Web link | Opens |
| --- | --- |
| `app.paper.design/file/<file>[/<page>[/<layer>]]` | `paper://file/...` |
| `linear.app/<workspace>/issue/...` and other workspace pages | `linear://...` |
| `open.spotify.com/track/...` and album, artist, playlist, episode, show | `spotify:...` |
| `discord.com/channels/...` | `discord://-/channels/...` |

- Every other link, and any click with Cmd, Ctrl, Option or Shift, passes through untouched.
- If the app is missing or refuses the link, the link opens in the browser as usual.

The menu bar panel turns it on or off, has one switch per app, and shows how
many links it handed over today.

## Privacy

Sidestep needs the Accessibility permission, because that is how it reads the
link under the pointer. It reads nothing else: no keyboard, no page text.
It stores one number, today's count. The only network use is the update check.
An optional debug log (`defaults write com.alirezamohammadpoor.sidestep debug -bool YES`)
records why a click was or wasn't taken, never the address.

## Install

Requires macOS 14 and the Xcode command line tools.

    ./install.sh

This builds the app, puts it in `~/Applications`, and starts it at login. Then
click the Sidestep icon in the menu bar and choose **Allow access**.

`build.sh` needs Sparkle in `vendor/`; it prints the one command to fetch it.

## Check

    Sidestep --self-test          # link and click rules
    Sidestep --probe [bundle id]  # looks up every visible link like a click would, prints counts
    Sidestep --snapshot out.png   # draws the panel to an image

`tools/audit.swift` is a deeper read-only check: it tests the lookup at many
points inside and around every link in the Claude window.

## Add an app

Add a `Rule` to `rules` in `main.swift` with the app's bundle id, the web host
and the path shapes the app is known to open, plus self-test cases.

## Known limits

- Only a plain click on a real link can be caught. A button or card that opens a page through code, "Open link" in a right-click menu, and Enter on a focused link all go to the browser.
- A drag or text selection can't start on a matched link, because the mouse down is held back.
- It only acts when the watched app is already in front.
- Link lookup runs inside the click path (1 to 10 ms measured in Claude, 100 ms cap). Measure it for each app you add to `allowedApps`.
- Not yet tested: links wrapped over two lines, links in tables and cards, real clicks on Spotify and Discord links, multiple displays.

## Why the lookup searches twice

Chromium answers "what is under this point" from a single cached result, so
right after one lookup the next one nearby can come back as the whole message
row or the text beside the link. When the first answer has no link, Sidestep
searches down from the highest parent it reached, following only the elements
under the pointer.

## Credits

MIT license. Uses [Sparkle](https://sparkle-project.org) for updates and the
Geist typeface (SIL Open Font License, see `Fonts/OFL.txt`).
