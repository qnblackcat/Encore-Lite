# The Sileo package

`dev.px86.encore-lite` does on the phone what `scripts/rewrite_installed.py` does from a Mac, for apps on iOS 16's SwiftUI.
It is published at <https://repo.px86.dev>. The iOS 27 SwiftUI family is Apple's code, so it is not part of the package: apps
that need it are adapted for iOS 16's SwiftUI, and may not work.

It needs iOS 16.0 to 16.7 on any chip, a rootful (`iphoneos-arm`), rootless (`iphoneos-arm64`) or RootHide (`iphoneos-arm64e`) jailbreak,
ElleKit, and AppSync Unified. The names of the packages say which jailbreak they are for, not which chip. Only the iPhone X with iOS 16.7
has been tested; for the others it was checked that the code uses nothing they lack (`tweak/tests/instructions.py`, and the exports of iOS 16.0.3 and 16.1).
The repository also carries ElleKit, so that Sileo can install it as a dependency: the author's official release, unmodified,
with its license. It carried AppSync Unified too until 0.2.0. Other repositories have the same files under another package name
(CyPwn's is `xyz.cypwn.appsyncunified`), and dpkg refuses to install ours over them. The package accepts any of those names.

## What happens

1. `EncoreInstaller` ([source](../tweak/installer/EncoreInstaller.m)) lets the App Store deliver, and the installer accept, apps
   whose minimum is iOS 17 or 18. It reports iOS 18.7 to the store, which then also offers newer versions of apps that
   run on iOS 16 without help. `/private/var/tmp/encore-installer.off` turns it off.
2. launchd starts `encore-patch auto` when the folder of installed apps changes. It takes apps that are as the App Store
   delivered them and require iOS 17 to 18, and for each: decrypts a copy, asks this system which imports it lacks, rewrites the
   binaries and shader libraries, signs them, keeps the originals and replaces the files. A failure is tried three times.
3. `EncoreCellular` ([source](../tweak/cellular/EncoreCellular.m)), in CommCenter, keeps apps with extensions of kinds iOS 16 does not know from
   ending the service that runs the modem. On RootHide, tweak injection has to be on for CommCenter.
4. `EncoreApps16` and the smaller libraries provide what the apps ask for. `widget-memory` raises the widgets' memory limit.

The app does not open until step 2 has finished, about 20 to 60 seconds after the download, or longer when others are in line before it.
`EncoreLaunch` ([source](../tweak/launch/EncoreLaunch.m)), in SpringBoard, shows an alert when it is opened before that, instead of
letting it crash. Apps that were restored, or could not be adapted, are not held back: `encore-patch` lists those in
`/private/var/tmp/encore-launch.plist`. SpringBoard has to be restarted once after installing the package for this.

```
encore-patch list                  what is installed, and its state
encore-patch patch <bundle id>     adapt one app now
encore-patch restore <bundle id>   put the App Store files back and leave the app alone
```

The control app does the same: tap an app in its list to patch it, to update its patch, to put its App Store files back, or to have it left
alone ("Don't Patch This App", for one that works on iOS 16 although it asks for a newer version). It leaves a file named after the app in
`/private/var/tmp/encore-choices`, with `adapt`, `leave`, `discard` or `libraries` in it (or `clean`, `clear-logs`), and launchd starts
`encore-patch auto`. That says what there is in `status.plist`, what it is doing in `working.plist` and how a request ended in `result.plist`,
all in its state folder. While `.manual` is in the folder of requests, patched apps are only updated when that is asked for.

The log is `/var/log/encore-patch.log`; originals are in `/var/lib/encore-lite` (rootless: `/var/jb/var/log/encore-patch.log` and
`/var/root/Library/encore-lite`). Removing the package restores every app it
adapted.

When the package is updated, `encore-patch auto` also brings the apps up to date that an older version adapted. A name the older library
lacked was bound to nothing in them, so they would never see what the new one adds. They are rewritten from the files on the phone,
without decrypting them again, in a few seconds each, and stay as they were if anything fails. An app that was adapted from a Mac against `EncoreApps16` stops working then, because the library belongs to the package.

On a rootful jailbreak the libraries are at the paths apps name, except `ImagePlayground` and `ContactProvider`. `/System` is read-only on
some of these jailbreaks, so they are in `/usr/lib/encore-lite`, and the apps' load commands are changed to that (0.3.2; before it, dpkg failed there).

## iOS 16.0 to 16.3

What iOS 16.1 to 16.4 added is in `shims/older16`, and used only where the system lacks it.

ActivityKit became a public framework in iOS 16.1. iOS 16.0 has the same library as a private one, so an app's calls to it went to
address 0: Muse stopped after signing in and Grok at launch. `encore-patch` gives the apps the path that exists
(`encore_present_path` in `rewrite.cpp`; the Mac's `rewrite_app.py` does not, it is for phones on 16.7), and `EncoreApps16` takes ActivityKit's names from the one the app loaded. The content of
an activity (16.2), the Dynamic Island (16.1) and widgets inside `if #available` (16.1) have stand-ins.

`scripts/older_gaps.py` lists what an app would still miss there; it needs the app itself, so run it on every app somebody reports.

No phone with iOS 16.0 was at hand. The stand-ins ran on iOS 16.7 in place of the system's own: a Live Activity from start to end, and the
widgets of Muse, Todoist and Duolingo, which gave the same descriptions as with the system's. The path was checked with the shared cache of 16.0.3.

## Apps from TrollStore (0.4.7)

An app for iOS 17 or 18 that something else than the App Store installed is not encrypted and has another signature. It used to be left
alone (issue 21) and ended at launch. It is adapted now like one from decrypt.day, without the mark: every program is signed again, and
"Don't Adapt This App" puts the files back as they were installed.

## Decrypting without a launch

Since 0.4.6 the helper (`direct.c`) maps each program of the app as iOS's loader does, asks the kernel to decrypt the mapping
(`mremap_encrypted`) and writes down what it reads. The app does not run, so nothing depends on catching it. For GitHub's 67 programs the
result is the same as from a launch, byte for byte. Launching, described next, is only for what is left after that.
On RootHide the kernel does not allow the mapping (issue 16: "map"). If launching the app does not give its own program either, it is started and
stopped before its first instruction, as its extensions are.

## Decrypting an app that does not stay suspended

The decryption has SpringBoard launch the app suspended. On RootHide (iPhone 14 Pro Max, iOS 16.6 beta) the app ran all the same, missed a
library iOS 16 lacks and was gone after 45 ms, before the helper, which looked every 50 ms, had seen it: no app was ever adapted there.
Since 0.4.2 the helper watches while SpringBoard starts the app, freezes it at once, and finds dyld in its memory by itself. That is inferred from
crash reports; it has not run on such a phone. On the iPhone X it gives the same files as before, in a tenth of the time.

The helper leaves out the Apple Watch app inside an app since 0.4.5, and each launch begins with another framework. Some phones give it only
one or two threads for each launch, and the watch app used them up: Claude, Alexa and Authenticator stayed "still encrypted".

## Large apps

Since 0.4.5 `encore-patch auto` adapts each app in a process of its own and writes every program to disk as soon as it is rewritten. Before,
it kept all of them in memory (860 MB for Gmail, 290 MB now), and iOS ended it. It began with the same app each time, so that one showed
"adapting" forever and those after it never got their turn. A run that iOS ends counts as a failed attempt now, and that app goes last.

An app that was updated by a version from 0.3.2 to 0.4.4 on a rootless phone could have our own libraries in its record as files of the app. Once the
App Store's files were back it could not be adapted again ("cannot write ... encore-lite"). Such entries are ignored now.

## Changing an app's own pages

Swift 5.7 has to be told about types with parameter packs by changing flags in the app's read-only pages (`writeImage` in `packs.cpp`). Until
0.4.1 another page was mapped over them. A12 and later refuse that for signed code and take every permission from the page in the process:
Claude crashed on an M1 iPad, which looked like a shortage of memory first. The pages are changed in place now, with the other threads
paused. It has run on the iPhone X only, where the old way worked too.

## Opened before it is ready

`EncoreLaunch` holds an app back until it is adapted. An app that could not be adapted opens, says why, and most likely closes at once with
"Library missing" in its crash report. Until SpringBoard has been restarted after the first installation nothing is held back.

## Rootless

iOS's own `/usr/lib` and `/System` are read-only there, so the libraries cannot be where a rewritten app looks for them. They are in
`/var/jb/usr/lib/encore-lite`, and `encore-patch` copies those an app needs into its `Frameworks/encore-lite`, where the app's sandbox
always allows loading them, before any part of the jailbreak runs in the process. The rewriting is the same as on a rootful jailbreak;
afterwards the load commands of these libraries are changed to `@loader_path/...`. This costs about 4 MB for each app.

When the package is updated, the next `encore-patch auto` copies the new libraries into the apps. Restoring an app removes them.

On Dopamine the re-signed programs count as platform binaries, and iOS does not let those load libraries with the App Store's signature.
So the libraries that need no rewriting are signed again too, decrypted first if need be (0.3.2; before it, ChatGPT stopped at launch). If one cannot be
decrypted, the third attempt leaves it as it is.
Of a universal library only the arm64 part is kept, which is the one apps load (0.3.3; before it, Grok stopped at launch).

A program whose header would grow beyond 16 KB loads the libraries through `Frameworks/e`, a link to that folder: iOS 16 refuses longer headers on
some phones with `EBADEXEC` (issue 7). On RootHide a file `_TrollStoreLite` is put beside the app, without which Dopamine's RootHide does not trust
our signature and the app does not open (issue 10). Both are by yxm9264 (pull request 8), tested by them on an iPhone SE with iOS 16.3.1.

RootHide is the same with the package's files in a folder whose name changes with each jailbreak. The apps note that name beside the
libraries, and it is written again when it has changed.

Tested on one phone (iPhone X, iOS 16.7, palera1n rootless) with one app of 416 binaries: the download from the App Store, adapting it,
running it and its Live Activity extension, updating the package, and restoring. Not tested: installing through Sileo, removing the
package, and other rootless jailbreaks.

- SpringBoard has to be restarted once after AppSync Unified is installed, or it refuses adapted apps because of their signature.
- Apps adapted on a rootful jailbreak do not open after the same phone is started rootless, because their library is not there. iOS may
  show them with a cloud. They are not gone: they need the rootful jailbreak again.

## Building it

```
python3 tweak/build.py             build/tweak/dev.px86.encore-lite_<version>_{iphoneos-arm,iphoneos-arm64,iphoneos-arm64e}.deb
python3 tweak/repo.py              build/tweak/repo, to copy to the web server
```

This packs components that the other build scripts left in `build/`; the version is in `tweak/package/control`.

## Same result as the Mac

The rewriter is a C++ port of `scripts/rewrite_app.py` and `scripts/modern/retarget_metallib.py`. A change to one has to be made in
the other, and these have to pass:

- `tweak/tests/run_all.py --old PACKAGE.deb`: all of these at once.
- `tweak/tests/classic_fixups.py FOLDER`: programs in the older `LC_DYLD_INFO` format have the same pointers after the conversion, as Apple's
  `dyld_info` reads them.
- `tweak/tests/relocate.py`: the paths of the libraries that are not in `/System` on rootful jailbreaks.
- `tweak/tests/waiting.py`: which apps `EncoreLaunch` holds back.
- `tweak/tests/parity_metallib.py`: every shader library, byte for byte.
- `tweak/tests/parity_macho.py`: every binary of twelve apps, byte for byte before signing.
- `tweak/tests/parity_device.py`: the same apps on the phone, with its own probe and system libraries. Some imports are bound
  differently there, because the Mac's symbol stubs are incomplete; the test checks that each resolves to the same thing.
- `tweak/tests/embed_macho.py`: the rootless form of the same apps differs from the rootful one only in the libraries' paths, and
  every library is where the binaries look for it.

- `tweak/tests/update.py --old PACKAGE.deb`: adapting an app with an older package and updating it gives every import the same source
  as adapting it fresh. Also with `--embed`, the rootless way.
- `tweak/tests/instructions.py`: the programs for iOS's own processes use no instruction the oldest chip lacks.
- `scripts/compat_check.py lost OLD.dylib`: no name an earlier release gave apps is gone.

An Apple Watch app inside an app is left alone by both.

## Apps from decrypt.day (0.4.0)

With the switch in the control app on and the version spoof off, the App Store's GET buttons read `GET*` and open the control app, which
downloads the app from decrypt.day and installs it with iOS's own installer (`tweak/app/Install.m`). It passes the App Store id and name on,
so the App Store shows OPEN by itself. Such an app is not encrypted, and its signatures do not fit the decrypted code. The control app
therefore leaves a mark in `/private/var/tmp/encore-decrypted`, named after the bundle identifier; encore-patch signs the marked app again,
adapts it if it needs iOS 17 or 18, and removes the mark. Until then EncoreLaunch holds the app back.

EncoreStore also corrects buttons with both switches off: an app installed without App Store metadata has a download button there, though it
is on the phone. It is recognized by its bundle identifier, whose current App Store name comes from Apple's lookup service.
