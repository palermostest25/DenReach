# DenReach

Reach your own Mac from your phone or tablet, one readable window at a time. Your devices talk directly to each other: no account, no cloud service, no subscription.

- **Window:** one Mac window at a size you can read, following the cursor as you type.
- **Read:** the window’s text as real text you can select and copy.
- **Compose:** write with dictation and paste, insert it, look, then press Return.
- **Files:** folders you choose, read only, without starting video.
- **Desktop:** the whole screen when you need it.

**[Set it up](docs/SETUP.md)** · [Install on iPhone or iPad](docs/IOS-INSTALL.md) · [What has been tested](docs/RESULTS.md) · [How it works](docs/DESIGN.md)

Needs macOS 14.4, iOS or iPadOS 17, or Android 10. This is an early version. Read the test results before you rely on it away from home.

<img src="docs/images/demo.gif" width="260" alt="Opening a TextEdit window on an iPhone, typing in it, reading its text, composing a reply and opening a file"> <img src="docs/images/ipad.png" width="560" alt="The iPad app: home, a window, and Read">

Screenshots from the iPhone and iPad simulators, connected to a real Mac app. The steps are shown at a fixed pace, not at real speed. [More](docs/images)

## Build

```sh
swift test                                      # protocol and host core, on Mac or Linux
brew install xcodegen
scripts/build.sh host                           # Mac app: build/dd/Build/Products/Release/DenReach.app
scripts/build.sh ios                            # unsigned iPhone and iPad app
scripts/package.sh                              # DMG, unsigned .ipa and simulator app, in dist/
cd android && ./gradlew assembleRelease         # APKs. Your own key: -PdenreachKeystore=… -PdenreachPassword=…
```

End-to-end tests change settings on the Mac they run on, so they are meant for CI: `scripts/mac-e2e.sh` drives a real TextEdit window, and `scripts/ios-e2e.sh "iPhone 17"` runs the app in a simulator against the real host.

[Third-party software](docs/THIRD-PARTY.txt)
