<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/hero-dark.jpg">
    <img src="docs/images/hero-light.jpg" width="880" alt="A Mac window with a pond of glowing dots, and an iPhone that shows the same picture at 108 frames per second">
  </picture>
</p>

<h1 align="center">Nearglass</h1>

<p align="center">Low-latency screen streaming from a Mac to iPhone, iPad and other Macs, as a Swift package.</p>

<p align="center">
  <a href="https://github.com/Hadevs/nearglass/actions/workflows/ci.yml"><img src="https://github.com/Hadevs/nearglass/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <img src="https://img.shields.io/badge/Swift-6-f05138" alt="Swift 6">
  <img src="https://img.shields.io/badge/platforms-macOS%2014%20%7C%20iOS%2017-257de0" alt="macOS 14, iOS 17">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-3f8f5f" alt="MIT license"></a>
</p>

Nearglass captures a display, a window or your own pictures with ScreenCaptureKit, encodes them with the hardware H.264 encoder and shows them in a SwiftUI view on the other device. It is made for things you touch while you watch: remote control, a second screen, a live preview on the phone.

When the connection cannot keep up, a stream that sends every picture falls behind. Nearglass leaves out pictures and lowers the bitrate instead, so that what you see stays recent.

- One call to share, one view to watch
- Encrypted with a shared key, or with a short code that people type
- Finds the Mac on the local network by itself
- Carries your own messages both ways, for example touches
- Swift 6 with strict concurrency, no dependencies

> [!NOTE]
> This is version 0.1. The API and the protocol can still change, so use the same version on both ends.
>
> So far it has been tested on macOS 15, 26 and 27 and in the iOS 27 simulator, but not yet on a real iPhone or iPad, over Wi-Fi, or on macOS 14 and iOS 17. [Tell me](https://github.com/Hadevs/nearglass/issues) how it goes.

## Quick start

On the Mac:

```swift
import Nearglass

let code = SharedKey.randomCode()      // show it to the user, for example "H7KQM-2XW9T"
let host = ScreenHost(source: .mainDisplay, security: .code(code))
try await host.run()                   // until the task is cancelled
```

On the iPhone, the iPad or another Mac:

```swift
import Nearglass
import SwiftUI

struct RemoteScreen: View {
    let code: String
    @State private var viewer: ScreenViewer?

    var body: some View {
        ZStack {
            if let viewer { ScreenView(viewer) }
        }
        .task(id: code) {
            let viewer = ScreenViewer(security: .code(code))
            self.viewer = viewer
            try? await viewer.stream(from: .nearby())
        }
    }
}
```

`viewer.state` says whether it is connecting, streaming or has failed, with a text to show. To let people choose a Mac, list them with `DiscoveredHost.discover()`. Without Bonjour, use `.host("192.168.1.20", port: 5123)` and set the port in `ScreenHost.Configuration`.

## Installation

In Xcode, choose *File > Add Package Dependencies* and enter `https://github.com/Hadevs/nearglass`. Or in `Package.swift`:

```swift
.package(url: "https://github.com/Hadevs/nearglass", .upToNextMinor(from: "0.1.0"))
```

You need Swift 6, macOS 14 or later for hosts, and macOS 14 or iOS 17 for viewers.

### Permissions

| Where | What |
| --- | --- |
| Mac, sharing a display or windows of other apps | macOS asks for *Screen & System Audio Recording* and applies it after a restart of the app. From macOS 14.4 an app can share its own windows with `.ownWindow` and needs no permission. |
| Mac app with the sandbox | *Incoming Connections* for a host, *Outgoing Connections* for a viewer |
| Mac with the firewall on | macOS asks once whether the app may accept connections. Until then viewers keep connecting without success. |
| iPhone and iPad | `NSLocalNetworkUsageDescription` in the Info.plist, and `_nearglass._tcp` under `NSBonjourServices` |

## How it works

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/architecture-dark.svg">
    <img src="docs/images/architecture-light.svg" width="880" alt="On the Mac, ScreenSource captures and H264Encoder encodes, while FrameFlow decides what to send. The viewer shows each picture in a ScreenView and confirms it. Your own messages go both ways over the same connection.">
  </picture>
</p>

A network that is too slow for a moment is normal, above all with Wi-Fi. A stream that sends every picture anyway builds up a queue, and from then on everything on the screen is late. Nearglass keeps only a few pictures on their way. While they are, it skips new ones, and as soon as there is room it encodes the newest.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/skipping-dark.svg">
    <img src="docs/images/skipping-light.svg" width="880" alt="The link needs two ticks for each picture. A queue sends pictures 1 to 6, each one older than the last. Nearglass sends 1, 3, 5, 7, 9 and 11, all of them fresh.">
  </picture>
  <br><sub>An illustration, not a measurement.</sub>
</p>

- **Skipping happens before encoding.** An encoded picture refers to the one before it, so it cannot be left out any more. A picture that was never encoded can.
- **The viewer confirms each picture.** From the time that takes, the host learns how many pictures the connection can hold and which bitrate it can carry.
- **No regular keyframes.** Over a reliable connection they are only bursts of data. The host sends one when a viewer starts or asks for it.
- **A still screen gets sharp.** When nothing moves, the last picture is sent again a few times with what the connection has left, until small text is clean.

The decision itself is in [`FrameFlow`](Sources/Nearglass/Flow/FrameFlow.swift), a plain struct that knows nothing about video or networks. It has its own tests with simulated links, and you can use it without the rest:

```swift
var flow = FrameFlow(framesPerSecond: 60)

// For every new picture:
if flow.reserve() { /* encode it at flow.bitrate */ } else { /* skip it */ }

// For every frame that leaves the encoder:
flow.sent(frame.id, byteCount: frame.data.count, isKeyframe: frame.isKeyframe)

// For every confirmation from the other side:
if let bitrate = flow.confirm(id).newBitrate { /* encode at this bitrate from now on */ }
```

The bytes on the wire are described in [PROTOCOL.md](PROTOCOL.md).

## Measurements

`nearglass-bench` opens a window with a clock drawn in black and white cells, streams it to a viewer in the same process and reads the clock in each decoded picture. The result is the time from drawing to decoded, through ScreenCaptureKit, the encoder, TLS, TCP and the decoder.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/latency-dark.svg">
    <img src="docs/images/latency-light.svg" width="880" alt="Line chart of the age of each picture over 15 seconds. While the link is limited to 4 Mbit/s, the age grows to almost two seconds when every picture is queued, and stays below a tenth of a second with Nearglass.">
  </picture>
</p>

| 1920x1080, a page of text that scrolls | Pictures per second | Median | 95 % | Oldest |
| --- | --: | --: | --: | --: |
| No limit | 58 | 13.9 ms | 16.1 ms | 108 ms |
| Link limited to 4 Mbit/s | 57 | 23.0 ms | 47.9 ms | 84 ms |
| The same without flow control | 36 | 968 ms | 1830 ms | 1933 ms |

MacBook Pro with M5, macOS 27.3, a 60 Hz display. **This is one Mac talking to itself.** It does not include Wi-Fi or the time until the viewer's display shows the picture, so expect more between two devices. Your numbers:

```sh
swift run -c release nearglass-bench
swift run -c release nearglass-bench --seconds 15 --link 4
swift run -c release nearglass-bench --seconds 15 --link 4 --no-flow
```

## Your own messages

The connection also carries data of your app, up to 65535 bytes at a time, in order. A viewer that sends taps, inside a `GeometryReader`:

```swift
ScreenView(viewer)
    .onTapGesture { location in
        guard case .streaming(let screen) = viewer.state,
              let point = screen.screenPoint(at: location, in: geometry.size) else { return }
        try? viewer.send(Data("tap \(Int(point.x)) \(Int(point.y))".utf8))
    }
```

And the host that gets them:

```swift
for await event in host.events {
    guard case .connected(let viewer) = event else { continue }
    Task {
        for await message in viewer.messages { print("\(viewer.name) sent \(message.count) bytes") }
    }
}
```

Nearglass does not turn them into clicks. That needs the Accessibility permission and a decision about who may do what, which is up to your app.

## Example

[`Examples`](Examples) has two small apps, the ones in the picture at the top. *Pond Host* shares its own window, so it needs no permission. *Pond Viewer* shows it on an iPhone or iPad, and every touch makes a wave in the window on the Mac. The picture at the top shows both, with the viewer in the iOS simulator and the devices drawn around them.

Open `Examples/Examples.xcodeproj`, run the scheme `Host` on the Mac and `Viewer` on the device or in the simulator, and type the code.

## Security

- **There is no default.** You choose `.key`, `.code` or, by that name, `.insecurePlaintext`.
- `.key` and `.code` use TLS 1.2 with a pre-shared key, an ephemeral key exchange and ChaCha20-Poly1305. A connection that ends up with anything else is closed before a picture or message is sent.
- A device without the key sees nothing of the stream. It can see the name of the Mac if Bonjour is on.
- A code from `SharedKey.randomCode()` has about 49 bits. That is enough for a pairing that lasts minutes. For devices that stay paired, send a `SharedKey.random()` over the first connection and keep it in the Keychain.
- **Everyone with the key sees everything you capture**, notifications and passwords included. Prefer a window to a display, and show people that they are sharing.

Nobody has audited this code. To report a problem, see [SECURITY.md](SECURITY.md).

## What it does not do

- Sound
- Clicks and keys on the Mac
- Connections through routers and the internet. It works over a VPN such as Tailscale or WireGuard.
- HEVC, AV1 or HDR
- Many viewers. Each one has its own capture and its own encoder, so a few are fine and fifty are not.
- Networks that lose a lot of packets. TCP stops until they have been sent again.

If you need these, look at [WebRTC](https://webrtc.org) for the internet and lossy networks, AirPlay and Sidecar for what is built into the system, and [NDI](https://ndi.video) for studios. [Sill](https://github.com/Saffsanity/sill) is a finished open source app that brings single Mac windows to an iPhone or iPad, with touch, Pencil and keys.

## Contributing

Bug reports and pull requests are welcome, see [CONTRIBUTING.md](CONTRIBUTING.md). `swift test` runs everything: a simulated network for the flow control, real encoders and decoders, real TLS connections and a real capture of a small window.

Nearglass was taken out of [Pult](https://github.com/Hadevs/pult-host), a remote control for the Mac, which has a license of its own.

## License

[MIT](LICENSE)
