# Unlimited-SVG for Mac

[简体中文](README.zh-CN.md)

Unlimited SVG is an unofficial, native macOS client for Baidu’s Unlimited-SVG. Turn images into editable SVGs locally on Apple Silicon with MLX.

- SwiftUI workspace with side-by-side comparison, synchronized zoom, a transparency grid, source view, copy and export.
- Local image conversion with streaming output, cancel, and recovery of partial SVGs.
- Guided model downloads with automatic Hugging Face → ModelScope fallback, resumable transfers, and SHA‑256 verification. Existing verified model folders can be imported in place.
- Offline conversion after model setup. The app includes its inference runtime, so users can open it directly from Applications.
- English and Simplified Chinese, with a system-language setting.

## Install and use

Requires an **Apple Silicon Mac with macOS 27 or later**. We recommend 16 GB of unified memory for the available checkpoints.

Open the signed and notarized `UnlimitedSVG.dmg` from a published GitHub Release when available and drag `UnlimitedSVG.app` into Applications. This source checkout also supports producing a local developer build.

1. Open Unlimited SVG and choose **Download** for the recommended Q8 model, or choose **Import…** and select a complete checkpoint folder. ModelScope fallback happens automatically with **Auto** selected.
2. Drop an image on the workspace, choose **Open Image** (⌘O), or paste an image (⌘V).
3. Press ⌘↩ to generate, or Escape to stop. Use **Source** to inspect the result and ⌘S to export it.

The toolbar's **Adaptive** mode is the default and can retry a detected generation loop locally. **Fast** runs the original single-pass decoder. **Refine (Experimental)** evaluates the render and tries a limited number of local vector repairs, keeping only measured improvements.

| Model | Download size | Unified memory recommendation |
| --- | ---: | ---: |
| Q8, recommended | 3.57 GB | 16 GB |
| BF16 | 6.68 GB | 16 GB |

Model download size includes the required tokenizer, configuration, index and license files. See the [pinned checkpoint catalog](UnlimitedSVG/Resources/Models.json) for exact byte counts, revisions and digests, and the [validation report](docs/validation.md) for measured resource use.

The app stores data in `~/Library/Application Support/UnlimitedSVG/`. Settings can change the model location for future downloads, open the data folder, remove an imported folder reference or delete a managed download, and clear cached downloads and app data. Imported checkpoint folders remain at their original locations.

## Build and test

Build with Xcode 27 and its Metal Toolchain. Xcode resolves the pinned Swift packages and compiles the MLX Metal shaders.

```sh
scripts/test.sh
scripts/build-app.sh
scripts/package-dmg.sh
```

The resulting local test artifacts are `dist/UnlimitedSVG.app` and `dist/UnlimitedSVG.dmg`. The Xcode project can also build the SwiftUI shell for editing and debugging. See [development and releases](docs/build-release.md) for Metal setup, GPU integration tests, signing, notarization, and the draft-release workflow.

## Architecture and credits

SwiftUI handles the workspace and calls a Swift package for model management and local inference. ImageIO decodes the input, MLX Swift runs Q8 or BF16 inference on Metal, and WebKit renders sanitized SVG in image mode. See the [native inference architecture](docs/inference.md).

The original model is by [Baidu](https://github.com/baidu/Unlimited-SVG). The checkpoint conversions are by [Anionex](https://github.com/Anionex/unlimited-svg-mlx). The app is released under the [MIT License](LICENSE). See [third-party notices](THIRD_PARTY_NOTICES.md) for source and license details.
