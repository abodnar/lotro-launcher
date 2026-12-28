# LOTRO Launcher

A Mac launcher for The Lord of the Rings Online. It signs in with Touch ID, updates the game and starts it in your CrossOver bottle. The game itself is still the Windows version.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/launcher-dark.webp">
  <img src="docs/images/launcher-light.webp" width="900" alt="The launcher's window. On the left is SSG's current banner. On the right is a list of news, and below it a world menu set to Peregrin, the words “Online. Game is up to date.” and a Play button.">
</picture>

The news here is made up. The banner is the one Standing Stone Games (SSG) was showing in December 2026.

- Signs in with Touch ID, or with a password from your password manager
- Lets you press Play while it checks for updates, and starts the game when the check is done
- Copies the game before each update, so you can go back
- Shows the news, and which worlds are online. If yours is down, it tells you when it's back

This is a free, unofficial fan project. It isn't connected with or endorsed by SSG, and contains none of the game's software. See [Trademarks and artwork](#trademarks-and-artwork).

## Requirements

- macOS 15 or later
- CrossOver, with LOTRO installed in a bottle named `LOTRO` (the app asks where to look if it can't find it). It only has to be installed, not open
- The game on an APFS disk, which is what Macs normally use. The instant backups need it
- Xcode 26 or its command line tools, to build it
- The English version of the game. Other languages aren't supported

## Build and install

```
swift test
scripts/build-app.sh --install
```

This puts `LOTRO Launcher.app` in `~/Applications`. Its icon is made from the ring in your installed game, or is a plain one if the game isn't found. If the game is somewhere unusual, set `LOTRO_ICON` to its `icon.ico`.

macOS asks for access to your Documents folder. LOTRO keeps its settings, plugins and screenshots there, so allow it. The game may also ask for the microphone, for voice chat. It works without it.

macOS asks again after each rebuild, unless the app is signed with a certificate. To make one for this Mac, run `scripts/make-signing-certificate.sh` once. The build script uses it from then on.

There's no ready-made download. macOS blocks apps from the internet that aren't notarized by Apple, and the icon comes from your own copy of the game.

## Playing

Open the app and press **Play**. The launcher closes once the game's window is in front; to keep it open, change that in Settings. **Game > Open Official Launcher** is there if something goes wrong or SSG has new terms to accept.

If the world you've chosen is down, such as during maintenance, leave the launcher open. It checks every minute while your Mac is awake, and sends a notification when the world is back. macOS asks you to allow that the first time. To turn it off, use **Tell me when my world is back** in Settings.

## Updates and backups

LOTRO's own patcher does the updating, out of sight. Before each run, the app makes an instant copy of the game folder. The copy shares its data with the game, so it takes up space only as the two become different.

- If an update changes something, the copy is kept for a week, or until the next update replaces it.
- To repair the game, choose **Repair…** in Settings. It replaces program files that are missing or wrong, but may not fix damaged game data (`.dat` files). For those, use the official launcher's repair.
- A repair doesn't replace an older backup, in case the game was already broken.
- To go back, choose **Game > Restore Backup**. You'll need to update again before playing.
- If the patch server doesn't answer, or goes away during a check, the app stops the patcher and tries once more. It waits 30 seconds, or 2 minutes for a check that's still connected.
- Once an update is changing the game, the app never stops it by itself. After 2 minutes without any progress, it offers **Stop and Try Again**.
- If an update fails, **Try Again** or **Restore Backup** appear in the window.

Backups are in `~/Library/Application Support/LOTRO Launcher/Backups`. They're excluded from Time Machine. Exclude that folder from any other backup program too, because it would read the whole copy. In Borg or Vorta, the pattern is `sh:**/Application Support/LOTRO Launcher/Backups`.

Don't delete `state.json` from that folder. It records which copy is good.

The pictures that the game shows while loading aren't part of the patcher's work. The app refreshes them in the background once the game is ready to play, and downloads only the ones that changed.

If SSG turns patching off (`DisablePatch` in its launcher settings), the app skips the check.

**Ask before installing updates** downloads program files before asking, and can't see an update that changes only game data.

## Password

The password is saved only if you sign in with Touch ID turned on. It's encrypted with a key in this Mac's Secure Enclave, which needs your fingerprint or Mac password each time. It is sent only to `lotro.com` over HTTPS. Turning off Touch ID in Settings, or choosing **Sign Out** from your account name at the top right, deletes it.

## Not proven yet

Waiting in a login queue, and leaving it, hasn't come up in real use yet. Neither has the notification that a world is back, and what SSG's servers answer during maintenance isn't known for certain. Updates and server failures were tested with LOTRO's real patcher on copies of the game.

## If something goes wrong

Choose **Help > Save Diagnostic Report…**. It makes a zip file with:

- what the launcher did, and when
- the output of the last 10 patcher runs, and of the last one that failed
- the records of the backups, and the logs that LOTRO's patcher keeps in the bottle

It has no password, login ticket, LOTRO username or subscription name in it, and it isn't sent anywhere. Look through it, then attach it to an issue here if you like. The launcher's own logs are in `~/Library/Application Support/LOTRO Launcher/Logs`. The report also takes your Mac username out of file paths, so share that rather than the folder.

## Development

[How LOTRO's launcher and patcher work](docs/how-lotro-works.md) covers what isn't obvious from the code, and the rules that keep the game and account safe. Read it before changing anything about patching or signing in.

`swift test` uses no network and no real game. `swift run lotro-probe` runs live checks one at a time: `worlds`, `login`, `play <world>`, `patch-clone [server]`, `patch-old <folder>`, `loading-screens`, `times`, `touchid` and `detect`.

To draw every state of the window:

```
SCREENSHOTS=/some/folder BANNER=/some/banner.png swift test --filter Screenshots
```

`BANNER` is optional. With it, the folder also gets `readme-light.png` and `readme-dark.png`, the pictures at the top of this page. They're made smaller with `cwebp -q 92 -sharp_yuv`.

## Thanks

[OneLauncher](https://github.com/JuneStepp/OneLauncher) and [ddolauncher](https://github.com/n0la/ddolauncher) showed how the login queue and the patcher's progress work.

## License

Copyright © 2026 Adam Bodnar

This program is free software: you can redistribute it and/or modify it under the terms of the [GNU General Public License](LICENSE) as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version. It comes with no warranty.

## Trademarks and artwork

The Lord of the Rings Online, its logo and its artwork, including the banner in the pictures above, belong to Standing Stone Games, Middle-earth Enterprises and their licensors. They're shown only so you can see what the launcher looks like, and the license above doesn't cover them.
