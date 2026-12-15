# Locus — install & first teleport

## 1. Sideload the IPA

Install the latest IPA from [Releases](https://github.com/ChrisMack32/Locus/releases) (or build from source) with Feather, SideStore, AltStore, Sideloadly, or LiveContainer.

Bundle ID: `com.chrismack.locus`

### LiveContainer

File pickers often break inside LiveContainer. Do one of the following:

1. Long-press **Locus** in LiveContainer → **Settings** → enable **Fix File Picker**, then try Import again.
2. Share / open the pairing file **into LiveContainer → Locus** (iOS share sheet).
3. Copy the RPPairing plist contents, open Locus → **Paste RPPairing from clipboard** (setup or Settings).

## 2. Pairing

### On iOS 27 — no computer

1. Open Locus → **Settings → Pair on this iPhone** → **Start pairing**.
2. Allow **Local Network** (and Location / Notifications if asked).
3. Leave Locus open. Go to **Settings › Privacy & Security › Developer Mode › Pair with Host**.
4. Pick **Locus** → **Pair**.
5. Enter your **iPhone unlock passcode** first (authorizes pairing).
6. When the second prompt appears, type the **6-digit code** Locus shows (also sent as a notification).
7. Done — RPPairing file is saved on-device.

### On iOS 18–26

1. On a computer, download [idevice_pair](https://github.com/jkcoxson/idevice_pair/releases).
2. Plug in your iPhone, unlock, Trust.
3. Generate an **RPPairing** file (not lockdown / SideStore `.mobiledevicepairing`).
4. AirDrop / Share → Open in **Locus**, **Import**, or **Paste from clipboard**.

## 3. Connect a tunnel helper

Use only one helper at a time. Stop any active Locus session before switching.

### WireGuard (experimental)

Use a build with the **WireGuard** option. Older IPAs do not contain the peer.

1. Install the official [WireGuard app](https://apps.apple.com/app/id1441195209).
2. In setup or **Settings → Tunnel**, select **WireGuard**. Tap **Save Locus.conf** and save to **On My iPhone**, not cloud storage.
3. In WireGuard tap **+ → Create from file or archive**, select `Locus.conf`, approve the VPN configuration and turn **Locus** on.
4. Return to Locus. Wait for **Peer authenticated**. Delete the exported file from Files and Recently Deleted after import.

The profile contains a device-specific private key. Never share it, paste it in
an issue or use another app's profile. Re-exporting reuses the keys. If a file
was shared or you need to rotate keys, disable and remove the profile in
WireGuard, use **Forget WireGuard keys** in Locus, then repeat steps 2–4.

**Waiting for peer?** Keep Locus open and toggle the Locus profile off and on
in WireGuard, then return. The peer runs in Locus, so suspension or a force-quit
can interrupt the connection. If the peer cannot start, close any conflicting
local helper and tap **Retry local peer**. A handshake verifies WireGuard only;
check Developer Mode and pairing separately.

### LocalDevVPN (existing installs)

Select **LocalDevVPN** and open the installed app to connect. The default target
is `10.7.0.1`; existing custom tunnel addresses are preserved when switching.
[LocalDevVPN is no longer listed in the App Store](https://github.com/jkcoxson/LocalDevVPN).

## 4. Teleport

On Wi‑Fi: drop a pin → **Teleport**. Then joystick / routes / GPX work; the session can continue on cellular.
