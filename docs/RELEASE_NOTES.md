First version of DenReach. [Set it up](https://github.com/palermostest25/DenReach/blob/main/docs/SETUP.md) and read [what has been tested](https://github.com/palermostest25/DenReach/blob/main/docs/RESULTS.md) first.

- `…-mac.dmg`: Mac app, not notarised. macOS asks you to allow it the first time.
- `…-android-arm64.apk`: phones and tablets. `x86_64` is for emulators.
- `…-ios-unsigned.ipa`: iPhone and iPad, needs signing. Building with Xcode is simpler; see the setup guide.
- `…-ios-simulator.zip`: for Xcode’s simulator.

The Android app is signed with a temporary key. To install a later release, you may have to remove this one first and pair again.
