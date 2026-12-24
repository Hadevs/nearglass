# Contributing

Bug reports with steps to repeat them are the most useful thing. For a larger change, open an issue first, so that nobody works in vain.

```sh
swift build
swift test
```

- Tests that need the low-latency encoder or a login session skip themselves where those are missing. Run them on a real Mac before a pull request that touches `Video` or `Capture`.
- A change in `Flow` or `Video` can make the stream slower without breaking a test. Run `swift run -c release nearglass-bench`, with and without `--link 4`, before and after, and put both results into the pull request.
- A change in `Wire` belongs into [PROTOCOL.md](PROTOCOL.md) too.
- No dependencies.
- The projects in `Examples` come from [XcodeGen](https://github.com/yonaskolb/XcodeGen). Edit `project.yml`, then run `xcodegen` in that folder.
