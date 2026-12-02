# Build and release

The Xcode scheme and executable are `UnlimitedSVG`. Finder displays **Unlimited SVG** and the bundle identifier is `com.chenlongapps.unlimitedsvg`.

## Local build

Use Apple Silicon, macOS 27 or later and Xcode 27. Verify your selected Xcode and its Metal compiler.

```sh
scripts/check-toolchain.sh
```

If Xcode reports a missing Metal Toolchain, install it from **Xcode → Settings → Components**, or run `xcodebuild -downloadComponent MetalToolchain` in Terminal. The build script checks for the component before starting. Xcode compiles the shaders shipped with MLX Swift and copies the resulting library into the app. [Apple's Xcode component documentation](https://developer.apple.com/documentation/xcode/downloading-and-installing-additional-xcode-components)

```sh
scripts/test.sh
scripts/build-app.sh
scripts/package-dmg.sh
(cd dist && shasum -a 256 -c UnlimitedSVG.dmg.sha256)
```

Xcode resolves MLX Swift 0.33.0 and Swift Numerics 1.1.1 using the lockfile. MLX Swift's pinned sources include its MLX and MLX C submodules. Build and test through Xcode, which compiles the Metal sources in Swift packages. The scripts apply `Config/Metal.xcconfig` to all targets, including package targets, to match MLX's arithmetic mode. For the same settings in the Xcode UI, launch Xcode with `XCODE_XCCONFIG_FILE` set to the absolute path of that file. [MLX Swift build instructions](https://github.com/ml-explore/mlx-swift/tree/0.33.0#xcodebuild)

`scripts/build-app.sh` builds Release, verifies that the MLX Metal library is present, adds license notices, and signs and verifies the assembly. The default signature is ad hoc and the resulting DMG is for local testing. Set `BUILD_OUTPUT` to use a separate directory.

## Real-model tests

On a physical Apple Silicon Mac, run `scripts/test.sh build-for-testing`. Then run the compiled bundle with already downloaded checkpoints. You can set either or both model folders. The tests verify catalog hashes, weight loading, tokenizer parity, generation, cancellation and model switching. The test bundle contains small raster fixtures and reference token sequences.

```sh
UNLIMITEDSVG_TEST_Q8="/absolute/path/Unlimited-SVG-MLX-Q8" \
UNLIMITEDSVG_TEST_BF16="/absolute/path/Unlimited-SVG-MLX-BF16" \
xcrun xctest .build/xcode/Build/Products/Debug/UnlimitedSVGTests.xctest
```

To compare intermediate tensors, set `UNLIMITEDSVG_TEST_REFERENCES` to a directory containing `q8/ref.safetensors` and/or `bf16/ref.safetensors` for the selected checkpoint and the mountains fixture. Each reference contains `normalized`, `sam`, `clip`, `projected`, `prefix`, and `logits`. The ordinary real-model run compares tokens and source SVG using the checked-in references.

Set `UNLIMITEDSVG_TEST_NETWORK=1` to run ranged GETs against the pinned checkpoint URLs. With `UNLIMITEDSVG_TEST_FALLBACK=1` and a local Q8 checkpoint, the test stages existing shards and downloads the missing config through the Auto flow.

To test installation, mount the DMG, drag the app to Applications, launch it and use **Import…** to select a verified model. Disconnect networking and convert a local image to check offline inference.

## Developer ID distribution

Install an Apple Developer ID Application certificate and configure a `notarytool` keychain profile. Use the same identity for the app and DMG.

```sh
export SIGN_IDENTITY='Developer ID Application: Name (TEAMID)'
export NOTARY_PROFILE='UnlimitedSVG-Release'
scripts/build-app.sh
scripts/package-dmg.sh
```

The packaging script submits the app and disk image to Apple, staples and validates both, and assesses the image in Gatekeeper. [Apple's notarization documentation](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)

GitHub Actions uses an Apple Silicon `xcode-27` runner. It checks the Metal compiler and provisions it on the ephemeral runner if needed. The manual release workflow creates a draft for an existing `vMAJOR.MINOR.PATCH` tag matching `MARKETING_VERSION`. Configure the protected `release` environment and its secrets.

- `APPLE_SIGN_IDENTITY`
- `APPLE_CERTIFICATE_P12_BASE64` and `APPLE_CERTIFICATE_PASSWORD`
- `APPLE_NOTARY_KEY_P8_BASE64`, `APPLE_NOTARY_KEY_ID`, and `APPLE_NOTARY_ISSUER_ID`

## Data layout

`Models/` holds managed checkpoints by default. A custom location uses an `UnlimitedSVG Models` subdirectory. Import records a reference to a verified folder. `Downloads/` holds verified shards and partial transfers. `Cache/` holds local integrity receipts. Changing the configured location leaves previous downloads at their original location.
