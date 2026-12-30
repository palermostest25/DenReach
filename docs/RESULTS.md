# What has been tested

Tested on 30 December 2026, version 0.1.0. **No physical phone, tablet or personal Mac has been used yet.** Nothing here is a claim about real-device speed.

Where it ran:

- **CI Mac:** GitHub’s macOS 26 virtual machine, one 1024 × 768 display at 1x, driving real apps through the real host.
- **iPhone 17 and iPad Pro 11-inch simulators** on that same Mac, against the real host.
- **Android tablet emulator** (2560 × 1600, Android 16, screen lock on), against a stand-in host with recorded video. The network code and protocol are the real ones; the Mac isn’t.
- **Linux:** 27 Swift tests, and 6 Kotlin tests using the same protocol cases.

## Measurements

From the test run of commit `ff9adfb`. Other runs that day gave a warm open p50 between 163 and 270 ms.

| What | Result | Conditions |
| --- | --- | --- |
| Warm open, 20 runs | p50 196 ms, p95 359 ms, 0 failed | CI Mac to itself. From connecting to the first video frame arriving, before decoding. TextEdit, 673 × 439 pt |
| Warm open on a poor link, 10 runs | p50 1.05 s, p95 2.02 s, 0 failed | Same, with 5 Mbps, 80 ms round trip and 1% loss simulated |
| Control round trip while scrolling on that link | p50 122 ms, p95 215 ms | 14 frames a second, 1.6 Mbps |
| Open with the display asleep, 5 runs | 0.43 to 0.51 s, 0 failed | CI Mac. On some runs it locks at once instead, and there is nothing to open |
| Still window | 8 frames a second, 191 kbps, in the first 3 seconds | CI Mac. It slows down once the picture has sharpened |
| Host with nobody connected | 0.1% CPU, 29 MB | CI Mac, CPU time used over 20 seconds |
| Tap accuracy | caret 3 pt from the tap | Near the bottom of a 439 pt window |
| Mac stops answering for 20 seconds | noticed in 14 to 17 s, back with the draft 23 to 28 s after it froze | iPhone and iPad simulators, 12 runs. Noticing was timed on 6 |

The targets of 2 seconds on a home network and 5 seconds over mobile are **untested**: they need a real phone.

## First two questions from the brief

**1. A real window on a phone in portrait.** Passes in the iPhone simulator with TextEdit: pair, open, tap, type with the keyboard up, Read, rotate, compose, leave and return, get a file. Text opens at 17 pt. The window’s size and position are the same afterwards. A wide window that refuses to shrink is covered by the viewport tests, but not with T3 Code or a browser.

**2. Display asleep, then locked,** on macOS 26.7:

- Asleep: macOS lists no displays and capture fails. The host wakes the display first, and then opening works. Some Macs lock as the display sleeps; then the next case applies.
- Locked: macOS **still hands over window contents and the lock screen**. Text can’t be read. DenReach refuses all of it while locked, and that is tested.
- Unlocking: signing in to macOS Screen Sharing through DenReach works. **The picture of the lock screen, typing the password and returning to the same session are untested.** The CI Mac only sent black, locked or not. That may be because the test signs in as a second user, as the CI Mac’s own password isn’t available, or it may be a fault in DenReach. Try it at home before you count on it.

## Passed

| Area | Where |
| --- | --- |
| Pairing: single use, expiry, wrong tries, rate limit, wrong Mac, owner’s approval | Linux |
| Removing a device stops control, files and Screen Sharing at once | Linux; Android emulator |
| One controller at a time, with takeover | Linux |
| Taps refused after a resize, on an old picture, or when another window covers the spot | Linux, CI Mac |
| Keys and buttons released when a connection drops | Linux |
| Unicode, multi-line paste with indentation, Mac clipboard put back, exactly one Return | CI Mac |
| Read: only visible text; selection; reading from the picture | CI Mac |
| Dialogs: the real words and buttons, the right one pressed, a stale press refused | CI Mac, Android emulator |
| Fit window, and putting it back after disconnecting **and after the host is killed** | CI Mac |
| Pairing survives a host restart | CI Mac |
| Video that drops on its own opens again by itself | iPhone and iPad simulators, Android emulator |
| After a lost connection: back to the same window, with the text being composed. Nothing is sent again | iPhone and iPad simulators, Android emulator |
| Typed letters and Return arrive in order, 300 in a row | Linux |
| Locked: no titles, capture or input | CI Mac |
| Video by WebRTC, and by the direct route when WebRTC is slow | iPhone simulator |
| The whole visit: pair, open, tap, type, Read, rotate, compose, leave and return, get a file | iPhone and iPad simulators |
| Files: folder limits, links refused, resume, checksum | Linux; 60 MB interrupted by killing the host on Android emulator |
| Android: PIN-protected key, compose, precise tap, rotation, phone-sized layout, hardware keys, away test, unlock screen, Android’s file picker | Android emulator |
| The app gives up on a frozen host in about 10 seconds | Android emulator |

## Untested, and why

| What | Needs |
| --- | --- |
| Speed, battery and heat on real devices | An iPhone, the tablet and the M4 Air |
| Face ID, Touch ID and the Secure Enclave key | A real iPhone. The simulator uses an ordinary key |
| VPN, mobile data, and moving from Wi-Fi to mobile mid-session | A real phone away from home |
| Retina, a second display, and displays left of or above the main one | The M4 Air with a display. The coordinate maths is tested |
| T3 Code, Terminal and browsers | The M4 Air |
| Rotating mid-drag, pinch, two-finger taps, a mouse, split screen | A person with a device |
| VoiceOver and TalkBack by ear | A person. Labels and sizes are set |
| WebRTC on Android | A real Mac on the same network. The stand-in only does direct video |
| Mac sound, and pictures on the clipboard | A real Mac and phone |
| Opening at login and restarting after a crash | An installed copy |

## Seen on overloaded test machines

- macOS once took 21 seconds to begin a capture. DenReach now gives up after 10 seconds and the app offers **Try again**.
- The simulator tests sometimes fail when the CI Mac stalls and drops the connection or the test’s own questions time out. CI allows one more go and marks the run with a warning.
- On Android, the first text typed into Compose within two seconds of it first opening once arrived with its first letters garbled. It didn’t happen again in 5 more tries, or in 8 passwords. Text is shown before you insert it.
- An iPhone or iPad decoder that fails part way now asks the Mac for a fresh picture. That repair hasn’t been seen working, because the failure can’t be caused on purpose.

## Known gaps

- iPhone’s Files app doesn’t show DenReach. Use Files inside the app. [Why](DESIGN.md#deliberate-choices).
- No automatic updates, for the reason given there.
- Nothing can reach a Mac that is asleep, has its lid closed, or is waiting at FileVault after a restart.
- Password prompts from macOS itself have to be answered at the Mac.
