# Set up and recover DenReach

## Mac, about five minutes

1. Open the DMG and drag **DenReach** to Applications. This build isn’t notarised, so macOS blocks it the first time. Try to open it, then choose **System Settings → Privacy & Security → Open Anyway**.
2. Allow **Screen Recording** and **Accessibility** when DenReach asks. The page updates by itself. If macOS asks to quit and reopen, do that once.
3. Turn on **Open DenReach when I log in**, then choose **Show Code**.
4. In **Settings → Files**, share a folder such as Downloads if you want files on your phone. Nothing is shared until you do.

## Phone or tablet

1. Install the app: [iPhone and iPad](IOS-INSTALL.md), or open the arm64 APK on Android.
2. Scan the code. Without a camera, choose **Enter code** and type it.
3. Check the device’s name on the Mac, then choose **Allow**.

## Before you go out

1. Set up a VPN into your home: WireGuard, UniFi Teleport or Tailscale. DenReach never opens a port on your router.
2. If the VPN gives the Mac another address or name, add it under **Settings** in the app.
3. Keep the Mac on power with its lid open. In the menu bar panel, choose **Keep this Mac awake** for as long as you need.
4. On the phone, turn off Wi-Fi, turn on the VPN and run **Settings → Test away access**. It waits for a real picture.

### Getting past the lock screen

DenReach shows nothing while the Mac is locked. If yours locks while you’re out, set this up first:

1. In DenReach on the Mac: **Settings → Options → Unlock through Screen Sharing**.
2. Choose **Turn on Screen Sharing in System Settings**, turn it on, and allow only your own account.
3. Lock the Mac. In the app, choose **Unlock…** and type your Mac name and password. **Try this at home before you rely on it.**

Turning on Screen Sharing also lets other computers on your home network reach macOS’s sign-in on port 5900. The router doesn’t expose it unless you forward that port, and you shouldn’t.

## When something is wrong

| You see | Do this |
| --- | --- |
| Can’t reach the Mac | Away: is the VPN on? At home: is the phone on the same network, and is the Mac awake? A sleeping Mac can’t be woken by DenReach. |
| The Mac is locked | Choose **Unlock…**, or unlock it at the Mac. Files keep working. |
| Nobody is signed in | After a restart, someone has to sign in at the Mac. FileVault can’t be unlocked remotely. |
| No picture on a VPN | Turn on direct video in the app’s settings. |
| Not allowed | The device was removed. Pair it again. |
| Permissions look on, but nothing works | In System Settings, remove DenReach from Screen Recording and Accessibility, then allow it again. This happens after installing a new unsigned build. |
| A key seems stuck, or a window stayed narrow | Disconnect. DenReach releases keys and puts the window back, also after a crash. |

**Lost phone:** on the Mac, **Settings → Devices → Remove**. It disconnects at once. Files already saved on the phone stay there. Remove the phone from your VPN too.

**Stop everything:** choose **Quit Host** in the menu bar panel. Nothing can connect until you open DenReach again.

**Update:** quit the host, replace the app, open it, and allow both permissions again if macOS asks. Pairings are kept in `~/Library/Application Support/DenReach`. To go back, install the older DMG.

**Remove it:** turn off opening at login, quit, then delete the app and that folder.
