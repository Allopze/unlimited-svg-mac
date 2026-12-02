# Build and release

GitHub repository name `unlimited-svg-mac`.

> Native macOS app for Unlimited-SVG, powered by MLX. Turn images into SVGs locally on Apple Silicon.

The scheme and product are `UnlimitedSVG`. The bundle identifier is `com.chenlongapps.unlimitedsvg`, and Finder displays **Unlimited SVG**.

## Local build

Run the following from an Apple Silicon Mac with macOS 27 or later, Xcode 27 and uv 0.13.12.

```sh
swift test
scripts/build-app.sh
scripts/package-dmg.sh
(cd dist && shasum -a 256 -c UnlimitedSVG.dmg.sha256)
```

`scripts/build-app.sh` builds the Xcode target, stages a relocatable CPython 3.12.16 plus the arm64 wheels in `scripts/runtime.lock`, collects notices, signs nested code and verifies the assembled bundle. The local signing default is ad hoc. The DMG produced in that mode is a development artifact. `BUILD_OUTPUT` can point to a different destination.

If the legacy checkout is in the sibling `unlimited-svg` directory, run this from `unlimited-svg-mac` to reuse its installed Python and locked wheels.

```sh
legacy="$(cd ../unlimited-svg && pwd)"
RUNTIME_PYTHON_ROOT="$legacy/.runtime/python/cpython-3.12-macos-aarch64-none" \
RUNTIME_SITE_PACKAGES="$legacy/.venv/lib/python3.12/site-packages" \
scripts/build-app.sh
```

Versions are checked against the runtime lock. Neither path is written into the product. Model weights are independent of the Python build path.

## GPU test and model source probe

The regular suite uses tiny fixtures and a simulated URL session. On a physical Apple Silicon Mac, use a verified checkpoint and a local raster image to exercise the same Swift inference controller and the worker inside a built application.

```sh
legacy="$(cd ../unlimited-svg && pwd)"
UNLIMITEDSVG_TEST_APP="$PWD/dist/UnlimitedSVG.app" \
UNLIMITEDSVG_TEST_MODEL="$legacy/models/Unlimited-SVG-MLX-Q8" \
UNLIMITEDSVG_TEST_IMAGE="/absolute/path/input.png" \
UNLIMITEDSVG_TEST_OUTPUT="/tmp/unlimited-svg-test.svg" \
swift test --filter realModelConversion

UNLIMITEDSVG_TEST_NETWORK=1 swift test --filter liveWeightProbes

UNLIMITEDSVG_TEST_FALLBACK=1 \
UNLIMITEDSVG_TEST_MODEL="$legacy/models/Unlimited-SVG-MLX-Q8" \
swift test --filter liveFallbackInstallsFromVerifiedCache
```

To test the packaged runtime, mount the DMG read-only and set `UNLIMITEDSVG_TEST_APP` to the mounted app. For BF16, set `UNLIMITEDSVG_TEST_MODEL` to the path of a verified `Unlimited-SVG-MLX-BF16` folder. In the app, use **Import…** to reuse either checkpoint in place. The inference test reports loading time, first-token latency, generation time, token count, TPS, MLX peak allocation and worker peak RSS. The network test performs small ranged GETs to the pinned weight URLs. The live fallback test stages already available Q8 shards and downloads the missing config via the normal Auto flow. Use a physical Mac for GPU validation because runner GPU availability varies.

## Developer ID distribution

Install an Apple Developer ID Application certificate and configure a `notarytool` keychain profile. Use the same Developer ID signing identity for the bundle and DMG.

```sh
export SIGN_IDENTITY='Developer ID Application: Name (TEAMID)'
export NOTARY_PROFILE='UnlimitedSVG-Release'
scripts/build-app.sh
scripts/package-dmg.sh
(cd dist && shasum -a 256 -c UnlimitedSVG.dmg.sha256)
```

The packaging script submits the app and the disk image to Apple, staples and validates both, and assesses the disk image in Gatekeeper. Before publishing, mount the signed image and test dragging the app to Applications, launching on a clean Apple Silicon macOS 27 machine, downloading a model and converting a local image. [Apple’s notarization documentation](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)

GitHub Actions builds and tests on the `xcode-27` runner. The release workflow is manual and creates a **draft** for an existing version tag matching `MARKETING_VERSION`. Configure the protected `release` environment and these secrets.

- `APPLE_SIGN_IDENTITY`
- `APPLE_CERTIFICATE_P12_BASE64` and `APPLE_CERTIFICATE_PASSWORD`
- `APPLE_NOTARY_KEY_P8_BASE64`, `APPLE_NOTARY_KEY_ID` and `APPLE_NOTARY_ISSUER_ID`

A maintainer publishes the draft after reviewing the signed `UnlimitedSVG.dmg`, the SHA‑256 file and the clean-install results.

## Data layout

`Models/` holds managed models by default. A custom location uses an `UnlimitedSVG Models` subdirectory. Import keeps a reference to the verified folder. `Downloads/` holds verified shards and per-source partial transfers during installation. `Cache/` holds the local validation receipts and image files used by the worker during conversion. Existing downloads will stream from local disk on later launches after validation.

Changing the configured model location leaves downloads in the previous location. To remove those downloads using Settings, select the previous location first. The worker starts on demand and releases its model after five idle minutes or when the app changes models.

If the legacy uv cache already contains the locked wheels, stage its managed CPython and use the cache for an offline build. The installed-Python example above skips uv entirely.

```sh
legacy="$(cd ../unlimited-svg && pwd)"
managed_python=cpython-3.12.16-macos-aarch64-none
mkdir -p .build/python
ditto "$legacy/.runtime/python/$managed_python" ".build/python/$managed_python"
UV_OFFLINE=1 RUNTIME_UV_CACHE_DIR="$legacy/.cache/uv" scripts/build-app.sh
```
