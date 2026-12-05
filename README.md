# flextunnel-ios

An iOS app for reaching **private resources** — hosts on your server's network
by **hostname** (including names that only resolve via the server's DNS),
the server's own `localhost`, or hosts by **IP** — without a VPN. It's the iOS
client for [flextunnel](https://github.com/flexaccessdev/flextunnel), a SOCKS5-over-QUIC proxy where the
**server** makes the outbound TCP connection from its own network, resolving DNS
server-side when the target is a hostname. Because the transport is [iroh](https://www.iroh.computer/)
QUIC (NAT traversal, relay fallback, TLS 1.3), the app dials the server by its
endpoint id — the server needs no public inbound port, and neither end needs
root or a TUN device. Connections are **post-quantum resistant**: an ML-KEM-1024
key exchange protects the traffic end to end, and the app and the server
authenticate each other with ML-DSA-87 keys ([what post-quantum covers](https://flexaccess.dev/post-quantum)).

> **Alpha.** Every iOS release is a GitHub prerelease. The tunnel runs inside
> the app, without a Network Extension, so background suspension interrupts
> connections. **Forward ports** offers opt-in location keep-alive; browser
> mode uses normal iOS/WebKit suspension. Expect rough edges around
> backgrounding, reconnects and WebKit routing.

There are two ways to use the tunnel, chosen on the setup screen: **Browse the
web**, an in-app browser that split-routes through an embedded Rust SOCKS5
proxy, and **Forward ports**, local `localhost` ports that other apps on the
device (SSH, RDP, databases…) connect to. Either way one session reaches any
number of servers — its **destinations**, each a name you pick for one server,
connected when something is first sent to it.

## User guide

Using the app is covered by the guide at
<https://flexaccess.dev/flextunnel/ios>:

- [Install](https://flexaccess.dev/flextunnel/ios#install) — sign the unsigned
  IPA from the [releases](https://github.com/flexaccessdev/flextunnel-ios/releases)
  for your own team and install it.
- [Auth keys](https://flexaccess.dev/flextunnel/ios#keys),
  [destinations](https://flexaccess.dev/flextunnel/ios#destinations) and
  [relays](https://flexaccess.dev/flextunnel/ios#relays).
- [Browsing](https://flexaccess.dev/flextunnel/ios#browse) and
  [how the browser routes](https://flexaccess.dev/flextunnel/ios#routing).
- [Port forwarding](https://flexaccess.dev/flextunnel/ios#port-forwarding),
  [background keep-alive](https://flexaccess.dev/flextunnel/ios#background) and
  [troubleshooting](https://flexaccess.dev/flextunnel/ios#troubleshooting).

## Development docs

- [Local FFI development](docs/local-ffi-development.md) — building against a
  local `../flextunnel` Rust checkout instead of the pinned release.
- [Running CI locally](docs/local-ci.md) — `ci/ci.sh` runs the workflows' checks
  against the working tree here (Simulator build, a launch smoke test, the
  unsigned-archive assertions, plus opt-in device and FFI builds), and
  `ci/e2e.sh` the browser end-to-end UI tests.
  `scripts/run-device-ios-host.sh` builds its own signed Release app, then
  installs and launches it through the Mac paired with the phone.
- [Building in a macOS VM](docs/deploy-from-a-vm.md) — build and sign in the VM,
  then install from a paired Mac.
- Over-the-air installs: `scripts/serve-ipa-ota.sh` serves a signed `.ipa`
  through a temporary HTTPS tunnel and prints an `itms-services://` link and QR
  code, so a dev-signed build installs on the phone with no Mac in the loop
  (needs the sibling `../devtools`; see `--help`).

## Prerequisites

- Xcode (tested with 26.x) on Apple Silicon.
- [`xcodegen`](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`.
- For local Rust/FFI development only: Rust and the sibling `../flextunnel`
  checkout. `build-ios.sh` installs the device and Simulator Rust targets.

The helper scripts that wrap shared tooling also need `../devtools`, or
`DEVTOOLS_DIR` pointing to that checkout.

The Rust static library (`libflextunnel.xcframework`) is delivered via a local
Swift package, `Packages/Flextunnel`. Its binary target downloads the **pinned
release zip** by URL + checksum, so a clean checkout builds reproducibly — there's
no vendored copy to stage. To move to a new release, run
`scripts/bump-xcframework.sh <tag>` (rewrites the url + checksum).

## Build & run

1. **Generate the Xcode project** (Xcode resolves and downloads the package on
   first build):

   ```sh
   xcodegen generate
   open Flextunnel.xcodeproj
   ```

2. **Set signing.** Copy the sample and fill in your Team ID (gitignored, so it
   stays local and survives `xcodegen generate`):

   ```sh
   cp Developer.local.xcconfig.sample Developer.local.xcconfig
   # then edit Developer.local.xcconfig and set DEVELOPMENT_TEAM
   ```

   The committed `Developer.xcconfig` (wired via `configFiles` in `project.yml`)
   `#include?`s it, so Xcode and `xcodebuild` sign automatically. You can still
   just pick a Team on the `FlextunnelApp` target in Xcode instead.

3. **Run** on a device or the Simulator, and set it up as the
   [user guide](https://flexaccess.dev/flextunnel/ios#keys) describes: an auth
   key, the destinations, then **Browse the web** or **Forward ports**.

## Archive & deploy (signed .ipa)

`scripts/create-archive-ios.sh` builds a Release `.xcarchive` and exports a
signed `.ipa` in one step. It needs an Apple Developer Team ID, which it reads
from `Developer.local.xcconfig` (gitignored, per-developer) or a `--team-id` flag.

1. **Set your Team ID** (once):

   ```sh
   cp Developer.local.xcconfig.sample Developer.local.xcconfig
   # then edit Developer.local.xcconfig and fill in DEVELOPMENT_TEAM
   ```

2. **Generate the project** if you haven't already (`xcodegen generate`).

3. **Build and export:**

   ```sh
   scripts/create-archive-ios.sh
   ```

   The archive lands in `build/flextunnel-ios.xcarchive` and the `.ipa` in
   `build/export/`. Pass `--team-id <ID>` to override the xcconfig, or
   `--allow-provisioning-updates` to let Xcode create/update signing assets.
   See `scripts/create-archive-ios.sh --help` for all options (configuration,
   output paths, and export method, which defaults to `debugging`).

## Unsigned release for self-signing

Run the **Release unsigned iOS (Manual)** workflow in GitHub Actions. It builds
without a development team and publishes the unsigned IPA, unsigned
`.xcarchive`, and checksums in a release tagged `v<MARKETING_VERSION>` from
`project.yml` and titled with the app version, build number and pinned core,
e.g. `Alpha iOS v0.0.1 (1, core 0.0.83)`. While the iOS client is alpha every
release is marked a GitHub **prerelease**, whatever branch it is run from, so
nothing is ever presented as a stable iOS build; the title says `Alpha` on
`main` and `Alpha (branch)` elsewhere. The workflow refuses to run if that tag already exists, so
bump `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` (on both the app and
widget targets) before each release.

The IPA cannot be installed as downloaded. Each user must sign both the main
app and its WidgetKit extension with separate profiles owned by their Apple
developer team; the
[user guide's install section](https://flexaccess.dev/flextunnel/ios#install)
has the complete process. The workflow also verifies that the unsigned build
still contains the app's background location mode and usage description.

## Notes

- Targets **iOS 26**: the browser uses the SwiftUI `WebView` / `WebPage` API.
  (`WKWebsiteDataStore.proxyConfigurations`, the runtime proxy hook, requires
  iOS 17+.)
- `libflextunnel.xcframework` is arm64-only. For a Simulator build, force the
  architecture without pinning an installed runtime:

  ```sh
  xcodebuild -project Flextunnel.xcodeproj -scheme FlextunnelApp \
    -destination 'generic/platform=iOS Simulator' ARCHS=arm64 build
  ```
- The `.xcodeproj` is git-ignored on purpose — regenerate it with `xcodegen`. The
  xcframework is fetched by Swift Package Manager (pinned release, or a local
  build in FFI-dev mode), not vendored into this repo.

## License

MIT — see [LICENSE](LICENSE).
