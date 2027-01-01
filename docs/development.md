# Working on the launcher

Before you change anything about patching or signing in, read [How LOTRO's launcher and patcher work](how-lotro-works.md). There's a lot in there that isn't obvious from the code, along with the rules that keep the game and your account safe.

## Building

```
swift test
scripts/build-app.sh --install
```

The icon is made from the ring in your installed game. If the game isn't found, you get a plain one. So if your game is somewhere unusual, set `LOTRO_ICON` to its `icon.ico`.

After each rebuild, macOS asks for access to Documents again, which gets old quickly. Signing the app with a certificate stops that. Run `scripts/make-signing-certificate.sh` once to make one for your Mac, and the build script uses it from then on.

There are two reasons there's no ready-made download. macOS blocks apps from the internet that Apple hasn't notarized, and the icon belongs to the game.

## Testing

`swift test` doesn't use the network or a real game, so you can run it whenever you want. Just to note, a compiler warning fails the macOS 15 job on GitHub. To get the same on your Mac, use `swift test -Xswiftc -warnings-as-errors`.

For checks against the real thing, `swift run lotro-probe` runs live checks one at a time: `worlds`, `login`, `ticket`, `play <world>`, `patch-clone [server]`, `patch-old <folder>`, `language-clone de|fr <folder>`, `repair-clone <file> [folder]`, `check-files [folder]`, `bullroarer`, `test-server`, `loading-screens`, `times`, `touchid` and `detect`.

`bullroarer` sets up the test server's game in a folder of its own, updates it twice and deletes it again. Just to note, it downloads 47 GB. `test-server` shows whether the expired certificate is accepted. macOS is stricter inside an app, so also run it there: put the built `lotro-probe` into a copy of the finished app, in place of the launcher, and sign the copy again.

To draw every state of the window:

```
SCREENSHOTS=/some/folder BANNER=/some/banner.png swift test --filter Screenshots
```

`BANNER` is optional. With it, the folder also gets `readme-light.png` and `readme-dark.png`, the pictures in the README. They're made smaller with `cwebp -q 92 -sharp_yuv`.

## Passwords and login tickets

When you sign in, SSG's server answers with a ticket. It's what the game uses to prove that you've signed in, so it needs to be protected like a password.

- The app can't read a password or a login ticket. `Password`'s text and `Session.ticket` are internal to LotroKit, so the app can only hold them, pass them on, and compare a password with another as a whole: with `==`, or by hiding it in the activity log. Neither gives away any part of it.
- Inside LotroKit, only `LoginClient.swift` reads a password, and only to send it to `gls.lotro.com` or `gls-bullroarer.lotro.com` over HTTPS. The ticket goes only to those servers and to the game's command line. The game sends it to the same servers, and to the world's login server, an address that SSG's status reply gives over HTTPS.
- Nothing that holds a password or ticket is `Codable`, because encoding it would give the text to anyone. Saved passwords are sealed through `StoredCredentials`, inside LotroKit.
- `SecretsStayHomeTests` reads the code to keep it that way. It also fails if a new way to reach the network appears. If it fails, look at the change closely before you update the test.

## Translating the launcher

The English text is in the code. The other languages are in `Resources`, with the English as the key, and `build-app.sh` copies them into the app. I know string catalogs are the newer way to do this, but the command line tools can't compile them, so these are plain `.strings` files.

- Text that isn't a plain SwiftUI label is a `Message`. It holds the Mac's language to show, and English for the activity log. Write `message.shown` where a person sees it. Anywhere else, a `Message` turns into English.
- `swift test` compares the code with the tables, so new text needs a line in each. To check that the finished app finds it, run `scripts/build-app.sh`, then `scripts/test-in-app.sh de`.
- To add a language, add its folder to `Resources`, and its code to `TranslationTests` and the workflow.

To draw the window in German:

```
SCREENSHOTS=/some/folder scripts/test-in-app.sh de Screenshots
```

## What VoiceOver says

- `Status` holds the words at the bottom of the window. `Announcement` decides which changes of it VoiceOver says by itself, in the same words.
- Problems interrupt what VoiceOver is saying. Everything else waits for its turn.
- States that the model only passes through aren't said, such as being ready just before the game starts.
- In a queue, VoiceOver says the first place, then the next one each time about half of the line is gone.
- Other apps' developers report that VoiceOver ignores announcements from an app that isn't in front. Apple's documentation doesn't say.
- The news is one Tab stop, and the arrow keys go through it. With a stop at every item, SwiftUI orders them by position, including those scrolled out of view, so Tab went from Play to the middle of the list. Check keyboard changes with SSG's real feed, because a short list doesn't show this.
- `AccessibilityTests` reads the window the way VoiceOver does, but can't tell how it sounds. To record what VoiceOver really says, turn on **Allow VoiceOver to be controlled with AppleScript** in VoiceOver Utility and read `content of last phrase`. Use SSG's real news, because a short made-up list hides problems with the order.

## How updating behaves

- If the patch server doesn't answer, or goes away during a check, the app stops the patcher and tries once more. It waits 30 seconds, or 2 minutes for a check that's still connected.
- Once an update is changing the game, the app never stops it by itself. After 2 minutes without any progress, it offers **Stop and Try Again**.
- That includes a patcher left over from an earlier launch. The app stops only a patcher that holds its own `patcher.log` open, so never one that something else started.
- Progress means new output in that log. Time before the Mac last woke up doesn't count.
- A repair doesn't replace an older backup, in case the game was already broken.
- **Ask before installing updates** downloads program files before asking, and can't see an update that changes only game data.
- If SSG turns patching off (`DisablePatch` in its launcher settings), the app skips the check.
- The pictures that the game shows while loading aren't part of the patcher's work. The app refreshes them in the background once the game is ready to play, and downloads only the ones that changed.

## How checking and repairing the game's data behaves

There are three parts to this. `GameData` does the work, `DataFileReader` reads one file, and `BackupStore.replaceGame` swaps the new files in.

- A check holds the same lock as an update, and needs the game, its launcher and the patcher to be closed. It reads with `pread`, because a mapped file that shrinks, or a bad spot on the disk, would crash the app.
- A check must never call a healthy file damaged. After changing the reader, run `lotro-probe check-files` on an installed game.
- Only `client_*.dat` and `client_*.datx` files at the top of the game folder are ever replaced, and only as whole sets. The sets come from the names in SSG's list. If the list has a data file that can't be used, none of the list is.
- Downloads wait in `Repair Files` until all of them match the list. They stay there until the replaced files are up to date and checked, so another try doesn't download them again.
- **The game folder is swapped as a whole.** The new files go into a clone of it, which then trades places with the game in one step. So there's never a game with only a part of a set.
- From just before the swap, `state.json` says that the game is damaged, and `unchecked` names the replaced files. That lasts until the patcher has succeeded and they've been read again.

If the app ends at some point, this is what the next launch finds:

| When | What's in the game folder | What the next launch does |
| --- | --- | --- |
| During a check | The old files | Opens as usual |
| During the download, or while the clone is prepared | The old files | Opens as usual, and deletes the clone. Another repair takes up the download |
| After the backup, before the swap | The old files, marked as unfinished | Says that the repair didn't finish. **Try Again** updates and checks, finds the damage and offers the repair again |
| After the swap, or during the update | SSG's originals, marked as unfinished | Says the same. **Try Again** finishes the repair |
| After the update, before the check | Up-to-date files, not checked yet | Checks them before it offers Play |

**Missing files.** The patcher can report success even when some data files aren't there, so the app can't just trust it. It looks for them after every update and before it offers Play. The names come from SSG's list for the language, which it asks for once per game version and keeps in `Game Files.json`. If the list doesn't come within 10 seconds, the files that were there after the last good update have to be there. The high-resolution files are optional only if SSG's settings don't have `GameClient.AlwaysPatchHighRes` turned on and the game never had any of them.

An update of a game that lacks files counts as a repair, so it doesn't replace an older backup.

## How changing the language behaves

- Downloads wait in `Language Files` until all of them are there and match SSG's list. Only then do they go into the game folder, where nothing is overwritten. Unfinished ones are deleted after a week.
- The old language stays in use until the patcher has updated the new one. The patcher's own word isn't enough: `corestrings.dll` has to be the new language's too. If it isn't, nothing is removed, and the old language is checked again before playing.
- If a restored backup doesn't have the current language, the app uses one that it does have.
- Only files that the old language's list has and the new one's doesn't are removed.

## How Bullroarer behaves

`BullroarerFiles` has the test server's game, `SharedSettings` looks after the settings that both games use, and `TestServerCertificate` decides about the expired certificate. In the app, `BullroarerWatch` knows whether the server is up. While Bullroarer is chosen, `LauncherModel` sets the normal game's services and state aside and uses Bullroarer's. So think of it as a second game that borrows the same window.

- **Its server is asked by a loop of its own.** Nothing about the other worlds waits for it, and no answer from it changes them. It can be chosen only while the normal game is ready to play, so there's always something to go back to.
- **It starts as a clone of the normal game without `client_*.dat` and `client_*.datx`.** Those come from Bullroarer's own list. The folder is in the launcher's own, which `y:` or `z:` in the bottle leads to. If no drive does, the launcher says so before the download.
- **The files are complete before they go in, and then the patcher has to succeed.** Play is offered only after that, and only if no data file is missing.
- **Result code 0x81930003** means that the patch server can't update this data. The launcher remembers that. Once `Game.Version` differs from the one that was downloaded, it offers the download again. The old data is deleted first, because both wouldn't fit on many disks.
- Whatever was interrupted is taken up the next time Bullroarer is chosen. There are no backups of it, because everything can be downloaded again.
- Its world and subscription aren't saved for the account, and signing in never starts it by itself.
- Checking files, restoring, repairing program files, changing the language and the official launcher are for the normal game, so they're off while Bullroarer is chosen.

If the app ends at some point, this is what's there afterwards:

| When | What's on the disk | What happens next |
| --- | --- | --- |
| While the folder is made or the program files are cloned | A folder without a game, or an unfinished clone named `New` | Choosing Bullroarer asks about the download. The clone is made again |
| During the download | The program files and a part of the download | Choosing it asks about the rest. After a week without another try, all of it is deleted |
| While the data files go in, or during the update | Data that's marked as unfinished | Choosing it goes on with whichever is missing |
| While old data is deleted | Data without a version | Choosing it asks about the new download |
| During the deletion | The folder under a hidden name, `.Bullroarer deleted` | The next launch deletes the rest |
| While Bullroarer is running | `Bullroarer Session`, with the normal settings | The next launch waits for the game to end, then puts them back |

**Deleting.** The launcher deletes only the folder `Bullroarer` in its own folder. It has to be a real folder with the launcher's `state.json` in it, not a link, and must not have the normal game in it. A link inside is deleted itself, never what it leads to.

**When it counts as closed.** Only a server that was seen open since the last question can close. It has to answer without its world for an hour, or not to answer at all for a day. Neither counts while this Mac is offline or no other world is up. A certificate that was refused never counts.

**The settings.** Before each session, `UserPreferences.ini` and `lotro.keymap` are copied to `Bullroarer Session`. Bullroarer doesn't start if that fails. Afterwards they go back, and the ones that Bullroarer left are kept beside them in `Saved Game Settings`, for the last 10 sessions. So nothing is lost even if the normal game was played some other way in between. The normal game and the official launcher don't start from here until the settings are back. If the app gives up waiting for the game to appear, they're put back later, because it may still come. `PluginData` isn't covered.

## How accounts are saved

- Each account has a folder in `Accounts`, named with a random ID, with its own Secure Enclave key, the encrypted password and the username. The user defaults have the last world and subscription of each, by that ID, and the account chosen last.
- A folder is written under a name that starts with a dot, then renamed. Replacing a password swaps the two folders in one step, so the ID stays. Folders that still start with a dot are left over, and are deleted the next time the accounts are read.
- Until December 2026 there was only one account, in `Account`. It's renamed into `Accounts` the first time the app opens, which needs no fingerprint. If that fails, it's used where it is. If an older version was used again afterwards, the login that was saved last counts.
- Usernames are compared without regard to capital letters.
- `lastWorld` and `subscriptionID` in the user defaults are for whoever signs in without being saved. Beside saved accounts, that person's place in the menu lasts only until the game has started, because the ticket is used up then.
- The tests use real Secure Enclave keys that don't ask for a fingerprint. They run one after another, because many requests at once can hang.

## Files

Everything is in `~/Library/Application Support/LOTRO Launcher`.

- `Accounts` has the saved logins. Nothing in it can be used on another Mac.
- `Backups` is excluded from Time Machine. Its `state.json` records which copy is good, so don't delete it.
- `Language Files` exists only while a language is being added.
- `Repair Files` exists only while a repair is unfinished.
- `Game Files.json` has the names of the data files that the game needs.
- `Saved Game Settings` has copies of the game's `UserPreferences.ini`, each from before the first launch in another language, and those from before and after the last 10 sessions on Bullroarer. They name the account, so the diagnostic report leaves them out.
- `Bullroarer` has the test server's game and downloads. Time Machine leaves it out.
- `Bullroarer Session` exists only while someone plays there, or until the settings are back.
- `Logs` has the activity log, the output of the last 10 patcher runs, and that of the last one that failed. To share them, use the diagnostic report, which takes your Mac username out of file paths.
