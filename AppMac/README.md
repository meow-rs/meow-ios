# AppMac — the native macOS app

`meow-macos` is a native Mac app (SwiftUI, macOS 15+, Apple Silicon only),
not the iPad app running on a Mac. It ships outside the Mac App Store with a
Developer ID signature, so it is unsandboxed and runs its tunnel as a
NetworkExtension **system extension** (`PacketTunnelMac`) rather than an app
extension.

| | Bundle identifier |
|---|---|
| App | `com.tangzixiang.meow.mac` |
| System extension | `com.tangzixiang.meow.mac.PacketTunnel` |

The Mac app has its own identifiers so it never shares a VPN configuration or
a defaults domain with the iOS app, which can also run on Apple Silicon Macs.

## What it reuses

| Layer | Path | Shared? |
|---|---|---|
| Rust engine | `MeowCore.xcframework` | yes — `scripts/build-rust.sh` also packs an `aarch64-apple-darwin` slice |
| Tunnel provider | `PacketTunnel/Sources` | yes, plus `PacketTunnelMac/main.m` (`+[NEProvider startSystemExtensionMode]`) |
| Models, services, app composition | `App/Sources/{Models,Services}`, `AppModel.swift`, `AppModelContainer.swift` | yes |
| Strings | `App/Resources` (minus the asset catalog and GeoData) | yes |
| GeoIP / geosite data | `App/Resources/GeoData` | bundled into the **extension**, which stages it (`MWGeoAssets`) |
| Views | `App/Sources/Views` | **no** — replaced by `AppMac/Sources` |

## How the app and the extension talk

Both the app and the extension are unsandboxed (as Surge's are). The
extension runs as root, though, so the App Group container that iOS shares
between app and extension doesn't exist here: the extension keeps its files
under root's `Application Support/meow` (`MWAppGroup`), and the app keeps its
own in `~/Library/Application Support/meow` (`AppGroup.containerURL`). Darwin
notifications don't reliably cross from root to the user either. Everything
goes over provider messages instead (`MeowIPC/TunnelHostIPC.swift`):

- **Start.** The start options carry a `TunnelHostIntent`: the selected
  profile's YAML plus the tunnel-side preferences (`TunnelHostIntent.current`).
  The extension saves the preferences, so an on-demand start without the app
  still has the latest ones.
- **Intents** (reload, stop, …) go as a `0x08` message with the same payload.
- **State.** `AppIPCBridge` pulls a `0x07` snapshot every second while
  connected and mirrors it into the app's own `state.json`, `traffic.json`
  and REST credentials, so the shared services read them as on iOS.
- **Tunnel log** export is a `0x09` message.

## The app

`AppMac/Sources`:

- `MeowMacApp.swift` — scenes: the main `Window`, the `MenuBarExtra`
  (window style), `Settings`, and the Connection menu (⇧⌘K, route mode).
- `Window/` — the `NavigationSplitView` shell, sidebar, connect button and the
  extension-approval banners.
- `Pages/` — Configs, Proxy Groups, Connections, HTTP Capture, Rules, Providers, Traffic,
  Statistics, Logs, DNS.
- `MenuBar/` — the status item (paw outline / filled / breathing / error
  badge, optional live rate) and the popover.
- `Settings/` — General, Network, Appearance, Diagnostics, About.
- `Services/MacController.swift` — connect/disconnect, profile and route mode
  switching, Mac-only preferences (menu bar vs. Dock, appearance).
- `Services/SystemExtensionInstaller.swift` — `OSSystemExtensionRequest`
  activation; the first connect asks for approval in System Settings.

## HTTP Capture

1. Connect the tunnel and open **Engine → HTTP Capture → New Capture**.
2. Optionally enter an exact hostname without a port and a case-sensitive
   URL substring. Both filters apply to the original request. Choose
   **Headers only** to skip body previews, then click **Start Recording**.
3. For plain HTTP, set the client's HTTP proxy to `127.0.0.1:7890` (or the
   **Settings → Network → Mixed port** value). Plain HTTP carried as a
   TCP stream over TUN or SOCKS5 bypasses the HTTP recorder.
4. Select a row to inspect headers and body previews. For HTTPS, compare
   **Request**, **Upstream Request**, **Origin Response** and **Response**
   to see changes made by the proxy. The inspector shows the stages that
   ran and any matching script events still in the tunnel's log.
5. Click **Stop Recording** to freeze the session. **Save** keeps it on
   this Mac. Open the **Current** menu to switch to a saved session.
   **Clear** discards the current session and **Delete** removes the
   selected saved session. **Export** writes one JSON record per line
   to an NDJSON file, with body previews encoded as Base64.

The tunnel holds one current session in memory. Starting a new one replaces
the previous session. The extension keeps the five most recent saves in
`meow/capture/sessions.db` under its Application Support directory. URLs,
headers and bodies can contain private data. See [capture privacy](../PRIVACY.md#http-capture-on-macos).

### HTTPS, MITM and scripts

HTTPS capture requires HTTP/1.1 traffic already selected by the profile's
MITM policy. The client must trust the signing CA. Opening the capture
page or starting a recording leaves the profile's host list in control.

The Mac sends the profile YAML to the system extension. Place referenced
files alongside the extension's `effective-config.yaml` using relative paths.
This directory belongs to root, typically
`/var/root/Library/Application Support/meow/`. The extension reads the files
when starting or reloading the profile. Keep the PKCS#12 signing identity
and its UTF-8 passphrase file readable only by the extension's user.

For example, add the following to a local test profile, substituting your
test host. Hostnames default to port 443. Use `host:port` for other ports.

```yaml
mitm:
  ca-p12-file: private/ca.p12
  ca-passphrase-file: private/ca.pass
  hostname: [api.example.org]
module:
  - name: Test headers
    type: inline
    content: |
      [Header Rewrite]
      http-request ^https://api\.example\.org/probe header-add X-Probe meow
script:
  - 'reply = type=http-response, pattern=^https://api\.example\.org/probe, script-path=reply.js, requires-body=true'
```

For a plain-text response, save the following as `reply.js` next to
`effective-config.yaml`. The Mac runs these hooks with JavaScriptCore.
Reload the profile and compare the origin and final response bodies.

```js
$done({ body: $response.body + " (checked)" })
```

## Building and running

```sh
scripts/build-rust.sh            # once, or after a meow-rs bump
xcodegen generate
xcodebuild -project meow-ios.xcodeproj -scheme meow-macos \
  -destination 'platform=macOS,arch=arm64' build
```

An unsigned build (`CODE_SIGNING_ALLOWED=NO`) compiles but can't activate the
extension. To run the tunnel:

1. Enable **Network Extensions** and **System Extension** on the App ID
   `com.tangzixiang.meow.mac`, and **Network Extensions** on
   `com.tangzixiang.meow.mac.PacketTunnel`. The extension also claims the
   team-prefixed app group `<TeamID>.com.tangzixiang.meow.mac`, which its
   `NEMachServiceName` has to start with.
2. Sign both with a Developer ID Application certificate and provisioning
   profiles carrying those capabilities. Exporting for Developer ID rewrites
   the extension's `packet-tunnel-provider` entitlement to
   `packet-tunnel-provider-systemextension`.
3. Move `meow.app` to `/Applications` — macOS only activates system
   extensions of apps there. While developing, `systemextensionsctl developer
   on` (with SIP adjusted) lifts that requirement.
4. Connect once and allow the extension in System Settings › General ›
   Login Items & Extensions.

Notarize the exported app (`xcrun notarytool submit … --wait`, then
`xcrun stapler staple`) before handing it to anyone else.

### Test capture locally

After building the XCFramework and generating the project, run the Mac
tests on Apple Silicon with Node.js, system curl and OpenSSL available.
The test bundle starts the embedded engine with temporary certificates
and local HTTP and HTTPS servers. It exercises the REST client, filtering,
redaction, script reload, saving and export without activating the VPN.

```sh
xcodebuild -project meow-ios.xcodeproj -scheme meow-macos \
  -destination 'platform=macOS,arch=arm64' CODE_SIGNING_ALLOWED=NO test
```
