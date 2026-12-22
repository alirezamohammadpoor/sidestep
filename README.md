# Paper Links

A tiny Mac helper. A plain click on a web link that belongs to a desktop app
opens that app directly, without the browser.

macOS only lets an app's own maker do this properly (universal links, the way
Figma does it). Paper, Linear, Spotify and Discord don't on the Mac, so this
helper catches the click instead.

## What it does

- Watches left clicks in the Claude desktop app only (`allowedApps` in `main.swift`).
- If the click is on a link in the rule table, it opens the app link instead:

| Web link | Opens |
| --- | --- |
| `app.paper.design/file/...` | `paper://file/...` |
| `linear.app/<workspace>/issue/...` and other workspace pages | `linear://...` |
| `open.spotify.com/track/...` and album, artist, playlist, episode, show | `spotify:...` |
| `discord.com/channels/...` | `discord://-/channels/...` |

- Clicks with Cmd, Ctrl, Option or Shift, and every other link, pass through untouched.
- If the app is missing or refuses the link, the link opens in the browser as usual.
- No keyboard access, no network, no logging, no files.

## Build and install

    ./build.sh
    ditto "build/Paper Links.app" ~/Applications/"Paper Links.app"
    open ~/Applications/"Paper Links.app"

Grant it Accessibility in System Settings > Privacy & Security. To start it at
login, copy `com.alirezamohammadpoor.paperlinks.plist` to `~/Library/LaunchAgents`.

## Check

    PaperLinks --self-test   # link and click rules
    PaperLinks --probe       # looks up every visible link like a click would, prints counts

## Add an app

Add a `Rule` to `rules` in `main.swift` with the app's bundle id, the web host
and the path shapes the app is known to open, plus self-test cases.

## Known limits

- The first click right after Claude starts may still go to the browser, because Claude builds its link tree lazily.
- A drag or text selection can't start on a matched link: the mouse down is held back.
- It only acts when the allowed app is already in front.
- A link drawn as a button or card with no link element within 8 parents passes through.
- Link lookup runs inside the click path (2 to 3 ms measured in Claude, 100 ms cap). Measure it for each source app you add.
- Not yet tested with real input: modifier clicks, double clicks, multiple displays, permission being revoked while running.
