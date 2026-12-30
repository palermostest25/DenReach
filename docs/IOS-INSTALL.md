# Install on iPhone or iPad

Apple only runs apps signed by your own account, so you build this one with Xcode. A free Apple account works, but the app stops opening after 7 days until you install it again. A paid membership makes that a year.

You need a Mac with Xcode 26 or later and [Homebrew](https://brew.sh).

1. In Terminal:

   ```sh
   brew install xcodegen
   git clone https://github.com/palermostest25/DenReach.git
   cd DenReach
   scripts/generate-project.sh
   open apps/DenReach.xcodeproj
   ```

2. In Xcode, open **Settings → Accounts** and add your Apple account.
3. Select the **DenReach** project, then the **DenReach** target (not DenReachHost), then **Signing & Capabilities**.
4. Tick **Automatically manage signing** and choose your team.
5. If Xcode says the bundle identifier is taken, change `app.denreach.ios` to something of your own.
6. Connect the phone by cable, unlock it and choose **Trust**. Turn on **Settings → Privacy & Security → Developer Mode** and let it restart.
7. At the top of Xcode choose the **DenReach** scheme and your phone. In **Product → Scheme → Edit Scheme → Run**, set Build Configuration to **Release**. Press **Run**.
8. With a free account, also open **Settings → General → VPN & Device Management** on the phone and trust yourself.

To keep your choice when the project is regenerated, create `apps/config/Signing.local.xcconfig`, which git ignores:

```
DEVELOPMENT_TEAM = YOURTEAMID
CODE_SIGN_STYLE = Automatic
CODE_SIGN_IDENTITY = Apple Development
```

The same file signs the Mac app. Then macOS remembers its permissions between builds: `scripts/build.sh host`.

The release also has an unsigned `.ipa`, for people who sign with their own tools.
