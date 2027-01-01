# LOTRO Launcher

A Mac launcher for The Lord of the Rings Online. It signs in with Touch ID, updates the game and starts it in your CrossOver bottle. The game itself is still the Windows version.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/launcher-dark.webp">
  <img src="docs/images/launcher-light.webp" width="900" alt="The launcher's window. On the left is SSG's current banner. On the right is a list of news, and below it a world menu set to Peregrin, the words “Online. Game is up to date.” and a Play button.">
</picture>

The news here is made up. The banner is the one Standing Stone Games (SSG) was showing in December 2026.

- Signs in with Touch ID, or with a password from your password manager
- Lets you press Play while it checks for updates, and starts the game when the check is done
- Remembers more than one account
- Copies the game before each update, so you can go back
- Checks the game's files, and downloads new ones if some are damaged or missing
- Plays in English, German or French
- Is itself in English, German or French, depending on your Mac's language. If you're fluent and something sounds wrong, corrections are welcome
- Shows the news, and which worlds are online. If yours is down, it tells you when it's back
- Shows each new alert that SSG marks as important, once
- Plays on Bullroarer, SSG's test server, beside your normal game
- Works with VoiceOver, which tells you when an update starts, finishes or runs into trouble, when the game is ready to play, and your place in the queue

This is a free, unofficial fan project. It isn't connected with or endorsed by SSG, and contains none of the game's software. See [Trademarks and artwork](#trademarks-and-artwork).

## Requirements

- macOS 15 or later
- CrossOver, with LOTRO installed in a bottle named `LOTRO` (the app asks where to look if it can't find it). It only has to be installed, not open
- The game on an APFS disk, which is what Macs normally use. The instant backups need it
- Xcode 26 or its command line tools (free from Apple), to build the app

## Install

There's no ready-made download yet, so you build the app yourself. Download this project, open Terminal in its folder and run:

```
scripts/build-app.sh --install
```

This puts `LOTRO Launcher.app` in the Applications folder inside your home folder. Its icon comes from your own copy of the game.

The first time you play, macOS asks for access to your Documents folder. LOTRO keeps its settings, plugins and screenshots there, so allow it. The game may also ask for the microphone, for voice chat. It works without it.

## Playing

Open the app and press **Play**. The launcher closes once the game's window is in front; to keep it open, change that in Settings. **Game > Open Official Launcher** is there if something goes wrong or SSG has new terms to accept.

If the world you've chosen is down, such as during maintenance, leave the launcher open. It checks every minute while your Mac is awake, and sends a notification when the world is back. macOS asks you to allow that the first time you sign in. To turn it off, use **Tell me when my world is back** in Settings.

## Playing in German or French

Choose **Game language** in Settings. The news uses it too.

The first time, the launcher downloads what's missing: about 4.6 GB for German, or 3.8 GB for French. It needs another 5 GB free while it works. You can cancel and resume within a week. The game stays in its old language until the new one is ready.

The old language is then removed, unless you choose to keep it. It can take up to a week to get that space back, because the backup still has it. Going back later means downloading it again.

Before the first launch in another language, the launcher saves a copy of your game settings in `~/Library/Application Support/LOTRO Launcher/Saved Game Settings`.

## Playing on Bullroarer

Bullroarer is where SSG tests new versions of the game. It's open only at times, has its own characters, and needs its own copy of the game's data. When it's open, you can choose it at the end of the world menu.

- **The first time**, the launcher asks before it downloads about 47 GB, and needs another 5 GB free while it works. You can cancel and resume within a week. When SSG starts a new test, you may have to download it all again.
- **Your normal game isn't changed.** Both versions use the same settings file in your Documents folder, though. So the launcher saves your settings and key bindings before you play on Bullroarer, and puts them back afterwards. Leave it open while you play. What plugins save isn't covered.
- **To get the space back,** choose **Game > Delete Bullroarer's Files…**. The launcher also offers that once after Bullroarer has closed.
- It's always in English, and there are no backups of it.

## Updates and backups

LOTRO's own patcher does the updating, out of sight. The launcher copies the game first, so you can go back if something goes wrong. The copy is instant, and takes up space only as the update changes the game.

It checks for updates when you open it. Play checks again first if an update may have come out since then, such as after your world was down.

- **Going back:** choose **Game > Restore Backup**. You'll need to update again before playing. A backup is kept for a week, or until the next update replaces it.
- **Checking the game:** choose **Game > Check Game Files…**. It reads all of the game's data, which takes about a minute, and changes nothing.
- **Repairing the game:** if files are damaged or missing, the launcher offers to download new ones. It says how much that is first, and needs another 5 GB free while it works. You can cancel the download and resume within a week. A backup is made before anything is replaced, so it can take up to a week to get the old files' space back.
- **If something still looks or sounds wrong:** damage in sounds, maps, text and game logic can't always be found. After the check, choose **Replace Files…** to replace them anyway. For program files, choose **Repair…** in Settings.
- **If LOTRO's patch server doesn't answer:** the launcher tries again by itself, after a minute and then every 5 minutes. If your world is down, it waits for that to come back instead.
- **If an update stops moving:** after 2 minutes, the launcher offers **Stop and Try Again**.
- **Other backup programs:** Time Machine skips these backups automatically. If you use another backup program, exclude `~/Library/Application Support/LOTRO Launcher/Backups` yourself, because it would save the whole game again.

## Password

The password is saved only if you sign in with Touch ID turned on. It's encrypted, and using it takes your fingerprint or Mac password each time. It is sent only to `lotro.com` over HTTPS.

If you have more than one account, choose **Add Account…** from your account name at the top right. That's also where you switch between them. Each saved account keeps its own password, last world and subscription. An account that you sign in to without **Remember with Touch ID** isn't added to the list.

If the game doesn't start right after you sign in, such as while your world is down, the launcher keeps you signed in while it's open, as long as SSG allows. If it can't reach SSG, or your Mac is asleep, for most of a day, you sign in again. Once the game has started, playing again takes a new sign-in.

If an account has more than one LOTRO subscription, the launcher asks which one to use, and says if SSG lists one as suspended, expired or blocked. You can try to play with any that isn't blocked.

**Sign Out**, in the same menu, deletes that account's password and takes it off the list. Turning off Touch ID in Settings deletes every saved password. After the last one is gone, your username stays filled in, unless you turned off **Remember with Touch ID** when you signed in.

## Not proven yet

Playing has only been tested on macOS 15. If you play on macOS 26 or 27, please open an issue to say whether it works.

Waiting in a login queue, and leaving it, hasn't come up in real use yet. Neither has playing with more than one account, or with a subscription that's suspended, expired or blocked. Nobody has signed in to Bullroarer or played there with this launcher yet, and what its server says while a test is open hasn't been seen. SSG hasn't sent an important alert since the launcher can show them, so that has only been tested with made-up ones. The launcher has replaced damaged data files only in tests, not in a real game. Updates, repairs and server failures were tested with LOTRO's real patcher on copies of the game.

## If something goes wrong

Choose **Help > Save Diagnostic Report…**. It makes a zip file of what the launcher and LOTRO's patcher did. Look through it, then attach it to an issue here if you like.

It doesn't contain your password, login ticket, LOTRO username, subscription name or Mac username, and it isn't sent anywhere.

## Development

See [Working on the launcher](docs/development.md).

## Thanks

[OneLauncher](https://github.com/JuneStepp/OneLauncher) and [ddolauncher](https://github.com/n0la/ddolauncher) showed how the login queue and the patcher's progress work.

## License

Copyright © 2026 Adam Bodnar

This program is free software: you can redistribute it and/or modify it under the terms of the [GNU General Public License](LICENSE) as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version. It comes with no warranty.

## Trademarks and artwork

The Lord of the Rings Online, its logo and its artwork, including the banner in the pictures above, belong to Standing Stone Games, Middle-earth Enterprises and their licensors. They're shown only so you can see what the launcher looks like, and the license above doesn't cover them.
