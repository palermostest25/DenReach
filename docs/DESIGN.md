# How it works

```
Phone or tablet                          Mac
 control  ── TLS 1.3, both sides pinned ──  HostServer → Accessibility, CGEvent, Vision
 media    ── the same, or WebRTC UDP ─────  ScreenCaptureKit → VideoToolbox
 files    ── the same ────────────────────  FileService, read only
 unlock   ── the same, opt-in ────────────  127.0.0.1:5900, macOS Screen Sharing
```

- `Sources/DenReachProtocol`: messages, pairing codes and viewport maths. `protocol/fixtures` holds the cases both the Swift and Kotlin tests run.
- `Sources/DenReachNet`: identities, framing, dialling. `Sources/DenReachHostCore`: everything about the host that isn’t macOS, so it is tested on Linux.
- `apps/host`, `apps/ios`, `android`: the three apps.

**Frames** are a 4-byte length, a kind byte and a payload. Kind 0 is JSON; 1 video; 2 audio; 3 file data; 4 Screen Sharing. Video, files and unlocking have their own connections, so none of them delays input. Every tap carries the stream and geometry revision it was aimed at. The host refuses it if either has changed, or if another window now covers the spot.

## Security

- Each device and Mac has its own P-256 key, and each side pins the other’s certificate. On iPhone the key is in the Secure Enclave and needs Face ID, Touch ID or the passcode. On Android it is in the Keystore and works for 15 minutes after an unlock; leaving the app asks again.
- A pairing code works once, for five minutes, and contains the Mac’s fingerprint. Five wrong tries cancel it, and the Mac’s owner must choose Allow.
- WebRTC uses no STUN, TURN or outside signalling. Its fingerprints travel over the pinned connection. If no picture arrives in four seconds, video moves to that connection.
- When the Mac locks, the host stops capture, titles, clipboard and input itself. **It has to:** on macOS 26.7 ScreenCaptureKit still returned window contents while locked. Files you shared stay readable.
- Unlocking uses Apple’s Screen Sharing sign-in, an old scheme that is only safe because it runs inside the pinned connection. The host passes bytes along without reading them. The apps don’t store the name or password.
- Read never returns secure fields. OCR runs on the Mac and refuses when a password field is in view.
- The host trusts the Mac account it runs in. Anyone who can already run software as you can also use what DenReach is allowed to do.
- Nothing is logged about content, and there are no analytics.

## Deliberate choices

- **No automatic updates.** Unsigned builds lose their macOS permissions when replaced, so a silent update could cut you off while you’re away.
- **Fit window and sound start off**, in the Mac’s options.
- **No File Provider on iPhone yet.** Its extension would need the pairing key while the app is closed, and the key only works after Face ID. Android’s file picker is supported because its key keeps working for a few minutes after you unlock the app.
