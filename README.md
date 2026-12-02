# WebScrcpy

Mirror and control your Android phone from a web browser — no app install, works over USB or Wi-Fi.

## Features

- 📱 Screen mirroring via WebUSB or Wi-Fi (ADB over TCP)
- 🖱️ Full control: touch, keyboard, virtual remote for TV/Android boxes
- 🌐 Runs fully in the browser (Chrome/Edge recommended — needs WebUSB + WebCodecs)
- 📦 PWA — installable on desktop and mobile

## Quick Start

1. **Connect over Wi-Fi — one command** (no downloads):

   **macOS / Linux:**
   ```bash
   curl -fsSL https://webscrcpy.vercel.app/connect-wifi.sh | bash
   ```

   **Windows (PowerShell):**
   ```powershell
   powershell -ExecutionPolicy Bypass -c "irm https://webscrcpy.vercel.app/connect-wifi.ps1 | iex"
   ```

   It looks for a phone already on Wi-Fi and connects to it. If nothing is
   found it walks you through the one-time USB handoff.

2. **Start the helper** (lets phones appear under *Nearby*):

   **Mac:**
   ```bash
   curl -fsSL https://webscrcpy.vercel.app/install-mac.sh | bash
   ```

   **Windows (PowerShell):**
   ```powershell
   powershell -ExecutionPolicy Bypass -c "irm https://webscrcpy.vercel.app/install-windows.ps1 | iex"
   ```

3. **Enable USB debugging on your phone**: Settings → About phone → tap Build number 7× → Developer options → USB debugging ON

4. **USB**: plug in, open the site, tap your phone.

5. **Wi-Fi (plug & play)**: plug the phone in via USB once and run the
   `connect-wifi` command above — it switches the phone to wireless mode and
   tells you when to unplug.

> Windows users need `adb` on PATH: `winget install Google.PlatformTools`.

## Wireless without typing an IP

The Wi-Fi Helper listens for your phone's mDNS advertisement, so the app finds
it by name instead of making you read an address off the screen:

- Open **Connect** → phones that are broadcasting appear under **Nearby** — tap one to connect.
- Saved phones are matched by **serial**, so if the router gives the phone a new
  IP the app updates the address automatically.
- **Pair Wireless Debugging** fills in the pairing address itself once you open
  "Pair device with pairing code" on the phone; you only type the 6-digit code.
  The bridge runs `adb pair` for you — no copy-pasting commands.

This works with Android's built-in Wireless Debugging (Android 11+) and classic
`adb tcpip 5555` mode. Tailscale addresses (`100.64.0.0/10`) are supported too.

## After a phone reboot / Wi-Fi drop

ADB wireless mode resets. Just run `connect-wifi.command` again with the cable in.
With Wireless Debugging enabled, the app can often reconnect on its own — open
**Connect** and tap the phone under **Nearby**.

## Troubleshooting

| Problem | Fix |
|---|---|
| "Device is busy / in use" | Run `adb kill-server` in Terminal, retry. The helper script does this automatically. |
| Phone shows "unauthorized" | Unlock phone, tap **Allow** on the USB debugging prompt (tick "Always allow"). |
| Phone not found on Wi-Fi | Open **Connect** — the app scans for the phone automatically. If nothing appears, phone and computer must be on the same network (or both on Tailscale). |
| "Wi-Fi bridge is unreachable" | The Wi-Fi Helper isn't running. Re-run the install command or `node wifi-bridge.mjs`. |
| Only one helper should run | If port 8765 is busy, check `launchctl list \| grep webscrcpy` — remove any duplicate agent. |
| Using HTTPS/Vercel and bridge fails | Open `https://127.0.0.1:8766` once in a new tab → Advanced → Proceed (accepts local cert). |
| macOS blocks the script | Right-click → Open, or `chmod +x connect-wifi.command`. |

## Manual Wi-Fi setup (no script)

```bash
adb tcpip 5555              # phone plugged in via USB
adb connect <phone-ip>:5555 # find IP: Settings → Wi-Fi → details
adb kill-server             # release USB so the browser can use it
```
## Development

Static site — serve locally with any HTTP server, e.g. `npx serve .`.

Files:
- `index.html` — main app
- `remote.html` — TV remote UI
- `wifi-bridge.mjs` — local WebSocket→TCP bridge for wireless
- `tango-bundle.js` — WebADB library (bundled)
- `scrcpy-server-v3.3.3` — scrcpy server binary pushed to the phone
# Local Share and Second Screen

Cloud Share uses the HTTPS website on every device, not the local bridge. Create a private code in the Share panel and pair with the same code on your other device. Save the code privately if you want to rejoin after reloading. Items expire after 24 hours; the mailbox holds up to 20 items, each up to 3 MiB including any ZIP overhead. The relay stores encrypted names and contents, but can see mailbox activity and ciphertext sizes. Anyone who has the pairing code can read or delete the mailbox contents.

To deploy Cloud Share, set `UPSTASH_REDIS_REST_URL` and `UPSTASH_REDIS_REST_TOKEN` as server-side Vercel environment variables and redeploy. Use a dedicated database and configure provider quotas or edge rate limits before public use, since anyone can create a mailbox. Large uploads require a storage plan that accepts Redis requests larger than 4.2 MB.

For USB Second Screen, disconnect WebUSB mirroring before launching `second-screen.sh`; keep native adb running while viewing the screen. Stop adb manually only after finishing that session if switching back to WebUSB.

The helper listens on loopback by default. An administrator can explicitly set `WIFI_BRIDGE_LAN_SHARE=1` when starting the helper to test Share on a trusted, isolated network. This mode has no user authentication or transport encryption: do not use it on shared/public networks or expose it to the internet. Screen streaming, remote input and ADB relay remain local-only. Private internet sharing requires additional authenticated transport.
