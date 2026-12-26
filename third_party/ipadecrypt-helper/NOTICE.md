# ipadecrypt helper (vendored source)

Source files in this directory are from the MIT-licensed
[londek/ipadecrypt](https://github.com/londek/ipadecrypt) project.
They are the on-device FairPlay decryption helper. See `LICENSE` for terms.

Changed here: programs are first decrypted without starting the app (`direct.c`); lines of the log have the time; programs of an Apple Watch app are not tried, and each launch begins with another framework; `--out-dir`, which leaves the decrypted app in a folder instead of packing an IPA; the app is launched again for
frameworks that are still encrypted; a launch is watched while SpringBoard
starts it, the app frozen at once, and dyld found before it runs; and frameworks are dumped as soon
as dyld maps them, because an app may quit before the three seconds are over.

Local build: `scripts/build_decrypt_helper.sh` (output `build/decrypt/ipadecrypt-helper-arm64`).
