# CADQuickLook

A native macOS viewer for STEP, IGES, BREP, STL, and DXF files, with Finder thumbnails and interactive Quick Look previews. The standalone viewer also runs on iPhone and iPad.

## iPhone and iPad

The iOS 26+ app opens STEP, IGES, BREP, STL and DXF from Files. Choose **Try Sample Model** for the [STEP flange](iOS/Flange.step) or **Try Sample Drawing** for its [DXF plan](iOS/Flange.dxf).

- Drag to orbit, pinch to zoom around the pinch midpoint, drag with two fingers to pan, or twist to roll. Drag with one finger to pan a drawing. Use the Fit button to reframe.
- Tap anywhere on the top-right cube to open the View menu. Choose a standard view, switch projection or change the orbit pivot.
- Tap a vertex, edge or face to measure it. Hold and drag to aim with the iOS magnifier, then lift to select. Tap a second feature for distance or angle. Tap the readout to copy it or tap empty space to clear.
- Use the ruler to choose a selection filter, units, precision, radius or diameter, distance or angle and additional details. Choose **Edges** when a nearby vertex keeps getting selected.
- In DXF, tap two points, lines, arcs or circles to measure the shortest distance between them. Tap the middle of a polyline side to select it. STL is mesh-only.

Look for the unsigned iOS IPA in [GitHub Releases](https://github.com/lflanagan/CADQuickLook/releases). Sign it with your own certificate and provisioning profile before installing, or build from source.

Build on Apple silicon with Xcode 26 or later. Use Xcode 27.1 or later for the full iPhone Duo layout, which iOS enables only for apps built with the iOS 27.1 SDK or newer. The first build compiles Open CASCADE 7.9.3 from source for the selected SDK. The libraries stay in `.build/ios` and can be reused across app builds.

```sh
brew install cmake ninja xcodegen
./script/build_ios_occt.sh iphoneos
xcodegen generate
open CADQuickLook.xcodeproj
```

Select **CADQuickLookiOS**, choose a development team under Signing & Capabilities and run on the connected device. For Simulator, run `./script/build_ios_occt.sh iphonesimulator` first. Use Product → Test to run the import and viewer tests. Finder extensions and Sparkle updates are macOS-only.

## macOS features

- Perspective and orthographic views
- Onshape-style navigation and standard view snaps
- Hover for a measurement: edge length, circle or cylinder diameter, face area, vertex position; click two entities for the distance or angle between them; ⌘C copies the value with its unit
- Display options: shaded with or without edges, unshaded, translucent, wireframe; hidden edges visible or removed; tangent edges visible, phantom, or removed
- STEP assembly placement and part colours through Open CASCADE
- DXF drawings with layer colours, text, dimensions, and hatch boundaries. Measure between points, lines, arcs and circles, including individual polyline sides.
- View menu shortcuts (⌘1–⌘7 standard views, ⌘0 fit, P projection, E edges), Open Recent, drag and drop, one window per file
- Large STEP, IGES and BREP models open in about a second the second time: a model cache keeps the processed model, never stores file names, stays under a size you choose (2 GB by default) and drops entries unused for 30 days
- STL files are viewed as meshes: no edges or measurements, but multi-million-triangle scans open in seconds
- The same viewer and controls in the app and Quick Look

## Install on macOS

Download the latest build from [GitHub Releases](https://github.com/lflanagan/CADQuickLook/releases/latest), unzip it, and move `CADQuickLook.app` to Applications.

The app checks for updates once a day via [Sparkle](https://sparkle-project.org/) and can install them in place. Use **CADQuickLook › Check for Updates…** to check manually, or turn automatic checks off in Settings.

## Build for macOS

Requires an Apple silicon Mac, macOS 26, Xcode 26, Homebrew, and XcodeGen.

```sh
brew bundle
xcodegen generate
DEVELOPMENT_TEAM=YOUR_TEAM_ID ./script/build_and_run.sh --verify
./script/install.sh
```

Development builds link against Homebrew's Open CASCADE libraries. Release archives bundle them.

Set `DEVELOPMENT_TEAM` to sign development builds with your Apple Development certificate; it also prefixes the App Group that the app and Quick Look extensions use for shared preferences. Without it, builds are ad-hoc signed, preferences are not shared with the extensions, and macOS asks for privacy consent on every launch.

Maintainers can create a signed archive with:

```sh
SIGNING_IDENTITY="Developer ID Application: …" ./script/package_release.sh
```

### Publishing a release

1. `./script/bump_version.sh X.Y.Z` sets `CFBundleShortVersionString` and `CFBundleVersion` (kept equal) in the app and both extension `Info.plist`s. Without an argument it bumps the patch component, which is what dev builds do.
2. `SIGNING_IDENTITY="Developer ID Application: …" NOTARY_PROFILE=… ./script/package_release.sh`
3. Set the matching marketing version in `iOS/Info.plist`, then run `./script/build_ios_occt.sh iphoneos`, `xcodegen generate` and `./script/package_ios.sh`.
4. `gh release create vX.Y.Z dist/CADQuickLook-X.Y.Z-arm64.zip dist/CADQuickLook-X.Y.Z-iOS-unsigned.ipa --title "CADQuickLook X.Y.Z" --notes-file notes.md`
5. The `Publish Sparkle appcast` workflow signs the archive with the Ed25519 key in the `SPARKLE_PRIVATE_KEY` repository secret and uploads `appcast.xml` to the release, which the app reads from `releases/latest/download/appcast.xml`. To do the same locally with the key in your Keychain, run `./script/publish_appcast.sh vX.Y.Z`.

For an iOS-only release, use the tag `vX.Y.Z-ios` and `gh release create --prerelease --latest=false` with the unsigned IPA. This keeps the latest Mac release and its Sparkle feed in place.

The Ed25519 key pair is created once with Sparkle's `generate_keys` (found under `.build/*/SourcePackages/artifacts/sparkle/Sparkle/bin/` after a build); the public half lives in `SUPublicEDKey` in `Info.plist`. Back up the private key: without it, existing installs can no longer verify updates.

Parasolid and other proprietary CAD formats require a licensed translator.

## License

MIT. Open CASCADE and bundled libraries retain their respective licenses; see [third-party notices](THIRD_PARTY_NOTICES.md).
