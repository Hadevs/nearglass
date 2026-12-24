# ``Nearglass``

Low-latency screen streaming from a Mac to iPhone, iPad and other Macs.

## Overview

A ``ScreenHost`` on the Mac captures a display, a window or your own pictures and streams them to every viewer that has the key. A ``ScreenViewer`` connects to it, and a ``ScreenView`` shows the picture in SwiftUI.

```swift
let code = SharedKey.randomCode()
let host = ScreenHost(source: .mainDisplay, security: .code(code))
try await host.run()
```

When the connection cannot keep up, pictures are skipped and get less sharp instead of late. ``FrameFlow`` makes that decision. It knows nothing about capture, encoding or the network, so it can be used in other streaming code as well.

## Topics

### Sharing a screen

- ``ScreenHost``
- ``HostedViewer``
- ``ScreenSource``
- ``CaptureOptions``

### Watching

- ``ScreenViewer``
- ``ScreenView``
- ``HostAddress``
- ``DiscoveredHost``
- ``ScreenInfo``
- ``StreamStatistics``

### Security

- ``LinkSecurity``
- ``SharedKey``

### Bringing your own pictures or your own renderer

- ``FrameSource``
- ``Capture``
- ``CapturedFrame``
- ``FrameSink``
- ``FrameRenderer``

### Parts to use on their own

- ``FrameFlow``
- ``H264Encoder``
- ``H264Decoder``
- ``EncodedFrame``
- ``H264ParameterSets``
- ``PixelSize``

### Errors

- ``NearglassError``
