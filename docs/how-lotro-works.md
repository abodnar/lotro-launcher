# How LOTRO's launcher and patcher work

This is what I've learned by watching the official software and testing on copies of the game. Almost none of it is documented by SSG, so any of it can change.

## Rules this app follows

- Never test the patcher on a real install. `lotro-probe patch-clone` makes a throwaway copy.
- Never stop the patcher once it starts checking files. Stopping it while it's still connecting is safe, because it hasn't touched the game yet.
- Don't update, repair or restore while the game, the official launcher, the patcher or its self-patch helper is running.
- Never log or print a password, login ticket, username or subscription name.
- Send passwords and tickets only over HTTPS to `lotro.com` or its subdomains, and never follow a redirect with them.
- Never retry a sign-in automatically. It could lock the account.

## Running Windows programs through CrossOver

Everything from LOTRO is a Windows program, so the launcher has CrossOver run it like this:

```
/Applications/CrossOver.app/Contents/SharedSupport/CrossOver/bin/wine
    --bottle LOTRO --no-gui --no-update --wait --workdir <game folder> --cx-app C:\path\to\program.exe
```

- The program must be a path that starts with a drive letter. CrossOver 26.2 takes any letter as it is, and looks for everything else on `C:`. The bottle's drives are the links in `dosdevices`: usually `y:` for the home folder and `z:` for the whole Mac. `--workdir` is a Mac path.
- **CrossOver rewrites arguments.** One that names an existing file or folder is turned into a Windows path. The game folder has folders called `de` and `fr`, so `--language DE` reaches the program as `--language C:\...\DE`. `--no-convert` turns this off.
- macOS holds this app answerable for what the game asks for. `scripts/build-app.sh` declares a reason for the microphone, the camera and the Documents folder. Without one, macOS aborts the request and the game hangs on a black screen. To check for that, run `sample` on `lotroclient64.exe` and look for `__TCC_CRASHING_DUE_TO_PRIVACY_VIOLATION__`.
- A Windows program holds the file that its output goes to open for as long as it runs. No other program does, apart from CrossOver's own, so that's how the app knows its own patcher. This was tested with CrossOver's `ping.exe`.
- The game's window opens behind the app that started it. The launcher has to hand over the front (`GameFocus.swift`).

## Server information

- Everything on `gls.lotro.com` answers over HTTPS, even where SSG's own links say `http`.
- `GetDatacenters` (SOAP) gives the worlds and the addresses of the login, patch and configuration services.
- Each world's status address gives its login servers and queue addresses. An empty reply means that the world is unavailable. The queue addresses are private ones that SSG expects back as form values, not places to connect to.
- **Maintenance** was watched on 30 December 2026. All worlds' replies became empty within two minutes of 9:00 Eastern. About 20 minutes later they had login servers again, but their `allow_billing_role` was only `SSGEmployee`, so just SSG's staff could enter. The app takes a world as unavailable while it admits only staff. The server information kept working all along.
- The news notice isn't a sign that the worlds are back: it said "The game worlds have reopened" the evening before.
- **Updates** come with maintenance. The [news archive](https://www.lotro.com/archive) listed 31 from February to December 2026: 28 on a Wednesday and 3 on a Thursday, with the release notes a day or two earlier. Maintenance is nearly always from 9:00 to 13:00 Eastern. So Play checks for updates again only if 9:00 or 13:00 Eastern has passed since the last check, or if the chosen world was down. `UpdateSchedule.swift` has the hours. An update at another time that comes out while the Mac sleeps is missed until the next of those hours.
- **Alerts:** the official launcher opens a window for news whose `<category>` contains `high` or `fatal`, in any case, and remembers the date of the last one read. The app remembers each one instead, since two can have the same date, and leaves out any older than a week. A feed has 30 items, about 12 weeks, and the same post has a slightly different date in each language. On 30 December 2026 no item in any language had a category, so it's unknown whether SSG still uses them. The activity log has a line, `News marked …`, for each one seen.
- The app takes any answer that can't be used, such as an error, to mean that they're down. If there's no answer twice in a row, it takes them to be down only if `www.lotro.com` answers, so that a Mac without a connection isn't mistaken for an outage.
- SSG's launcher reads the news again every 300 seconds, unless the configuration has `Launcher.NewsFeedRefreshInSec`, which it doesn't. It loads the banner only once, and again if the language changes. Each new banner replaces the old one at the same address. This app also reads the news every 5 minutes, and looks for a new banner every hour.
- The configuration XML gives the game's argument template, the news and banner links, the queue settings, and switches such as `DisablePatch`.

## Patching

```
C:\windows\syswow64\rundll32.exe patchclient.dll,Patch
    patch.lotro.com:6015 --language=English --productcode LOTRO --highres
```

- **The exit code is always 0**, even on failure. So you have to read the output to know how it went. Success needs the line `All patching complete.`, no `Failed` line, and no result code other than zero.
- **An unknown language is ignored without a word**, by the patcher and by the game, and the patcher still reports success. The names are `English`, `DE` and `FR`. The patcher takes `--language=DE`, which CrossOver leaves alone. The game doesn't: it needs `--language DE`, started with `--no-convert`.
- `--filesonly` ends at `File patching complete` instead.
- **`--noapply` breaks the data check** (`E_NOINTERFACE`), so it works only with `--filesonly`. That preview still downloads the program files, into the game's `forward` folder, and can't see an update to game data alone.
- SSG's configuration sets `GameClient.AlwaysPatchHighRes`, so `--highres` is always passed.
- `Self patch required. Program will restart.` means that a helper replaces files after the patcher exits, and may start it again. Wait until neither is running before judging the result. It happens when a file is in use (`File in use. It will be self patched.`). The helper tries 5 times, then shows an error window.
- **It can wait forever.** Normally `Checking files...` follows `Connecting to` within a second, and the whole check takes a few seconds. These all left it hanging in tests:
  - A refused connection prints nothing after `Connecting to`.
  - A lost connection during a check prints `OnNetworkDisconnected()`.
  - A patch or download server that goes silent prints nothing.
- **It changes the game only between `files to patch:` and `File patching complete`, and after `data patches:`.** Until then it can be stopped safely. After that, stop it only if the person asks. It recovered from being killed there in tests, and there's a backup.
- Files come over plain HTTP from `akamai.lotro.com`. If that server fails, the patcher prints `Failed!` and ends by itself.
- Deleted program files are restored. Data files aren't: see [Data files](#data-files).

Progress, as recorded from real updates in `Tests/LotroKitTests/Fixtures/patcher`:

1. `files to patch: N` counts program files. Each has a `Downloading` line. The dots after `Decrypting` come in bunches, so they don't say which file is done.
2. `data patches: N`, after `checking data...`, counts game data downloads.
3. `Applying N forward iterations` comes next, followed by a dot for each step. This is quick.
4. Then each download has a `Downloading` line. This is the long part.

The patcher's own log messages, `Removing [...` and `Renaming [...`, can land in the middle of any line.

**Testing failures:** the patcher obeys the `http_proxy` environment variable, even for port 6015. A local proxy can then break either server partway.

**Testing a real update:** SSG's download server has the files that a new install starts from. `lotro-probe patch-old <folder>` puts older files into a clone of the game and updates it. A 187 MB update from October to December 2026 gave these results:

- Every record that the update changed matches the installed game.
- The `.dat` files themselves aren't identical, because records are stored in a different order. `client_cell_14.dat` also has about 1,100 records that differ between SSG's October file and an older install. The patcher accepts both.
- After the patcher was killed during the steps or the downloads, the next run finished the update with the same result.

The patcher leaves the game's loading screens alone. The official launcher fetches those listed at `URL.DownloadFilesList`. The servers send an `ETag` with each picture, so unchanged ones can be skipped.

## Data files

The game's data is in 31 files, `client_*.dat` and `client_*.datx`, 47 GB in all. You'd think the patcher would notice if one of them was damaged, but it doesn't. That's why the launcher has its own check and repair.

- **The patcher doesn't notice damage.** With a data file damaged, emptied or deleted, it reported success. Only heavy damage made it fail, without naming a file.
- **It brings SSG's originals up to date.** A file from the download list, put in place of the installed one, had the same entries as before once the patcher was done.
- **Files belong together in sets**: `client_mesh.dat` with `client_mesh_aux_1.datx`, and the same for `surface`, `sound` and `highres`. With only one file of a set replaced, the patcher printed `Failed to check data: Unknown result code: 0x81930006`, **deleted the whole set** and ended with 0. The next run reported success without them.
- SSG's checksums are those of the originals. Most installed files differ from them, so they can't show damage.

Here's how a file is built. All numbers are little-endian and 4 bytes long:

- At 0x140 is 0x5442, at 0x144 the block size, at 0x148 the size of the file, and at 0x160 the place of the first table.
- A table has 2,460 bytes: 8 unknown ones, 62 pairs of size and place for the tables below it, the number of entries (up to 61) at 504, and 32 bytes for each entry from 508. Without tables below it, the first place is 0. Otherwise there's one more of them than entries.
- An entry has its policy, ID, place, size, time, version, size of its first block, and an unknown number.
- An entry's data starts with the number of further pieces and 4 unknown bytes. The end of the first block lists the size and place of each piece.
- With the lowest bit of the policy set, the data is compressed: the unpacked size, then zlib, which has a checksum.
- Most other entries start with their own ID. In `client_general.dat` it's three quarters of them, and in `client_anim.dat` less than half.
- IDs from 0xffff0000 are for bookkeeping. 0xffff0005 has an ID that the files of a set share, the file's number in it, and how many there are.

Compressed entries make up 72 to 99% of the landscape (`cell`), animation, 3D model (`mesh`) and texture files. Sounds, maps, text, game logic and general data have none. There, only a wrong size, a broken table, entries that don't fit, or IDs missing from most entries can be noticed.

`lotro-probe repair-clone client_cell_6.dat` damages that file in a clone of the game and repairs it with the real patcher. Name a folder to take SSG's originals from there.

## Languages

- Each language has its own `client_local_<name>.dat` (text and voices) and 86 videos in `raw/en`, `raw/de` or `raw/fr`. The game needs only one language.
- SSG's launcher settings give the address of a list for each: `{URL.AkamaiDownloadURL}/{Game.Version}/de_highres_download_list.xml`. It has the size and MD5 of every file that a new install starts from. The files are months old, so the patcher has to update them.
- That server has no valid certificate, so the list and files come over plain HTTP. The app takes only the language's own data file and videos from there, never a program. macOS blocks plain HTTP inside an app, so `scripts/build-app.sh` allows it for that server alone.
- The patcher can download missing files too. But one that's cut off leaves part of a file in `forward`, and the next run fails with `PATCH_E_HASH`. That's why the app downloads them itself.
- **`corestrings.dll` tells which language the patcher worked on.** There's one for each language, and the patcher swaps it. Its MD5 is in the list. Leave the swapping to the patcher.
- `LastLocale` in `UserPreferences.ini` belongs to the official launcher, not the game.

`lotro-probe language-clone` gave these results in December 2026, with files from October. In both cases the updated file had all 318,671 records that the English one has, and a second run found nothing to do, with English there or removed.

| | Added | Update |
| --- | --- | --- |
| German | 87 files, 4.62 GB | 1 file and 852 data patches, 90 MB |
| French | 87 files, 3.75 GB | 1 file and 778 data patches, 85 MB |

Changing back to English swapped `corestrings.dll` and nothing else.

Started with `--language DE` and `--no-convert`, both clients opened `client_local_DE.dat` and noted `Current locale set to German_Germany.1252` in their log. That was without signing in, and with English there too.

## Bullroarer, the test server

- It has its own everything: `https://gls-bullroarer.lotro.com/GLS.DataCenterServer/Service.asmx` gives its world, sign-in, status, settings and patch server (`64.37.178.42:8015` in December 2026).
- **Its patcher refuses the normal game's data**: `Data patch check failed result code: 0x81930003`. That's also so for the originals that a normal install starts from. It does update the program files, 15 of them with 25 MB.
- It accepts the data files from its own list, `{URL.AkamaiDownloadURL}/{Game.Version}/en_highres_download_list.xml` with its own settings: 31 files, 46.6 GB.
- Its argument template also has `{BUGURL}`, `{SUPPORTURL}` and `{SUPPORTSERVICEURL}`. The values are in its settings, under `GameClient.Arg`.
- **It keeps running while it's closed.** On 28 December 2026 its news said "Closed", but its status had login servers as usual. Only `allow_billing_role` was different: `TurbineEmployee,TurbineVIP,EnterLockedWorld`, where every live world also has `AngmarStd`, `MoriaSTD` and others. The app takes that as closed. What it says while a test is open hasn't been seen yet, nor whether `TurbineVIP` would let a VIP in.
- The items in its news feed have no link of their own, only one in their text.
- **It most likely shares the normal game's settings.** `lotro.launcherconfig` names the same folder in Documents, and `lotroclient64.exe` has that name and `UserPreferences.ini` built in. This was read from the normal game's program, not seen in a real session. The program also has an option `prefs` for another settings file. It's untested, so the app doesn't use it.

### Its certificate

The certificate of `gls-bullroarer.lotro.com` expired on 30 April 2026. SSG has run a test since without replacing it. It's for `*.lotro.com`, and the live servers have a newer one with the same key.

Normally you shouldn't accept an expired certificate. Once it has expired, nobody has to say anymore that its key was stolen. But the live servers still use that same key, with a certificate that's valid. So if someone had stolen it, they could already pose as the live servers, with or without an exception here. That's why the app accepts the expired one only if all of this holds:

1. The host is exactly `gls-bullroarer.lotro.com`.
2. Nothing else is wrong. Today macOS has to say that it has expired, and nothing else. An hour before it expired, the same certificates have to be fully valid for that name, up to a root that macOS trusts. The ones above it have to be valid today.
3. Its key is the one that `gls.lotro.com` proves to have, in a connection that macOS has fully checked. This is asked each time. The key is never stored or built in, so once SSG changes it on the live servers, the old one is no good here either.

If anything is missing, such as an answer from the live server, the connection is refused. A certificate that's valid goes the usual way, so nothing has to change when SSG replaces it. `TestServerCertificate.swift` does this, and only requests to the test server's services use it.

Inside an app, macOS refuses such a certificate before the app is asked. `NSExceptionAllowsInsecureHTTPLoads` for that one host is the only setting that changed this in tests. `NSExceptionRequiresForwardSecrecy`, or giving the checked certificate another date, didn't. With that setting and without the app's own rule, the certificate was still refused, so it doesn't weaken the check by itself. It would also allow plain HTTP to that host, but every address goes through `secured`, which makes it HTTPS.

## Signing in and starting the game

SSG calls what you get for signing in a ticket. Think of it as a temporary pass: the game shows it instead of your password.

1. `LoginAccount` (SOAP) returns a ticket and the account's subscriptions. Each has a `Status`: `Active`, `VIP`, `notVIP`, `Suspended`, `Expired`, `ExpiredTrial` or `Banned`. The official launcher turns away only `Banned`, and shows it as "Inaccessible".
2. `TakeANumber` gives a place in the world's queue. Repeating it with the same ticket reports the same place, so waiting means asking again every 20 seconds until the number served reaches yours. Asking too often is refused. In `HResult`, only the top bit means failure. A world may have several queues. The official launcher picks one at random.
3. The configuration's `GameClient.WIN32.ArgTemplate` is filled in and passed to `x64\lotroclient64.exe` or `lotroclient.exe`. Adding `--safe` resets the display settings.

A ticket expires. [SSG's description of the service](https://gls.lotro.com/GLS.AuthServer/Service.asmx) says to use `RefreshTicket` to keep one for longer than a few minutes, but it doesn't say how long either kind lasts. So I measured it on 1 January 2027 with `swift run lotro-probe ticket`:

- SSG still accepted both a new ticket and one from `RefreshTicket` after 23.5 hours, and refused both after 24 ("The supplied ticket has expired").
- Renewing a ticket doesn't end the old one, and doesn't make the old one last longer.
- The second ticket was renewed right after signing in. So I still don't know whether you can keep renewing for more than a day after that.

The official launcher first renews its ticket after 3 hours, half of the configuration's `glsticketlifetime`. This one works like this:

- It renews every hour while someone is signed in and the launcher has nothing else to do, and before playing if the ticket is older than that. It doesn't renew the normal game's ticket while Bullroarer is chosen.
- If SSG refuses, the old ticket stays until Play, and the person signs in again then.
- If there's no answer, or an error page as during maintenance, the old ticket is used for up to 18 hours after the sign-in. That leaves the 6 hours that `glsticketlifetime` promises the game.
- After those 18 hours, Play always renews the ticket first, and asks for a new sign-in if that fails.

When the patch server doesn't answer, the official launcher tries again every minute (`PatchConnectRetryInterval`). Here, each try has to start the patcher in CrossOver, so it tries after a minute and then every 5.

Just to note, the ticket is a command-line argument, so other programs running as the same user can see it briefly. That's not something I'd have chosen, but it's SSG's design and the official launcher does the same.
