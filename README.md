<p align="center">
   <img src="AxoCleaner%20Resources/axocleaner-1024.png" align="center" width="160" height="160" />
   <br />
   <h1 align="center">AxoCleaner</h1>
</p>

<p align="center">
A macOS app cleaner: uninstall apps completely, sweep out orphaned leftovers, thin universal binaries, check for app updates, and manage Homebrew, all in one place.
</p>

## Lineage and credits

AxoCleaner is an independent fork maintained by [axolmain](https://github.com/axolmain).

- [Pearcleaner](https://github.com/alienator88/Pearcleaner) by Alin Lupascu (alienator88) is the original project. The design and the vast majority of the code are his work.
- [Onglai](https://github.com/ysya/Onglai) by ysya is a maintained continuation of Pearcleaner, and is what this fork branched from.
- AxoCleaner continues from there with its own identity: bundle ID `com.axolmain.AxoCleaner`, `axocleaner://` deep links, and the `axoclean` command-line tool.

## Status

There are no published releases yet. To use AxoCleaner, build it from source.

What has changed since the fork, and what is planned, is in [docs/progress.md](docs/progress.md).

## Build

Requires macOS and Xcode. From the repository root:

```bash
xcodebuild -project Pearcleaner.xcodeproj -scheme "Pearcleaner Debug" \
  -configuration Debug -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath build CODE_SIGNING_ALLOWED=NO build-for-testing

xcodebuild -project Pearcleaner.xcodeproj -scheme "Pearcleaner Debug" \
  -configuration Debug -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath build CODE_SIGNING_ALLOWED=NO test-without-building
```

The Xcode project, targets and schemes keep the Pearcleaner name. The built app is `AxoCleaner.app`. For a Release build use the `Pearcleaner Release` scheme with `-configuration Release`. Running the helper tool and the Finder extension needs a signing team of your own.

Update-source rules are documented in [docs/updater-rules.md](docs/updater-rules.md), and how the scans work in [docs/scanning.md](docs/scanning.md).

## License

[Apache 2.0 with Commons Clause](LICENSE.md). Free to use, modify, and share; may not be sold.

Pearcleaner (c) Alin Lupascu. Onglai modifications (c) ysya.
