# v0.1.0 local release candidate validation

Built and tested from the `unlimited-svg-mac` source workspace on December 2, 2026 on an Apple M1 Pro with 16 GiB of unified memory, macOS 27.2.1 (26B131), Xcode 27.2 (27B52) and MLX 0.32.5.

## End-to-end conversion

The `realModelConversion` test ran once for each precision against the bundled worker on the read-only mounted v0.1.0 test DMG. The test reused the Q8 checkpoint from the sibling `unlimited-svg/models` directory and the previously downloaded BF16 checkpoint. It verified each checkpoint against the bundled catalog before inference.

The input was a generated 256 × 256 PNG with a blue circle on white. Both outputs parsed as XML and contained editable background and circle paths. The two sanitized SVG files were byte-identical with SHA‑256 `ea587c533b44278a54252b38c11cfbb7f674cf997c02970be7b970948c642f35`.

| Path | Load | First token | Tokens | Decode tokens/s | Generation | Peak MLX bytes | Worker peak RSS bytes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Legacy Q8 baseline | 3.07 s | 4.69 s | 106 | 169.4 | 5.31 s | 5,071,669,022 | 1,132,363,776 |
| v0.1.0 Q8 | 3.70 s | 6.32 s | 106 | 149.6 | 7.04 s | 5,071,669,494 | 577,683,456 |
| v0.1.0 BF16 | 3.48 s | 6.07 s | 106 | 111.0 | 7.03 s | 8,173,864,734 | 1,014,775,808 |

The legacy baseline used the original model loader and image-generation pipeline directly. First-token latency and generation time include image encoding. Decode throughput starts after the first token. Worker RSS covers only the worker process. The measurements are cold worker runs of one input with different package locations and filesystem cache states.

## Earlier checkpoint-source checks

| Checkpoint | Exact bytes | Hugging Face | ModelScope |
| --- | ---: | --- | --- |
| Q8 | 3,567,941,488 | Pinned weight GET timed out from this Mac in URLSession. | Ranged weights returned successfully through the actual CDN. The pinned file list and SHA‑256 values match all required files in the existing local Q8 checkpoint. |
| BF16 | 6,683,462,465 | Pinned weight GET timed out from this Mac in URLSession. | Ranged weights returned successfully and all 20 required files were downloaded and verified against the pinned per-file SHA‑256 values. |

A live Auto-mode installation reused the verified local Q8 shards, probed the real weight on both sources, fell back from Hugging Face to ModelScope, fetched the missing config and validated the published model directory.

The Anionex Q8 and BF16 checkpoint revisions and file hashes are in the [catalog](../UnlimitedSVG/Resources/Models.json). Community 4-bit and 5-bit checkpoints were identified on Hugging Face. The current runtime accepts the Anionex Q8 and BF16 layouts. Q4, Q5 and Q6 are outside the verified catalog.

## Build and release checks

- `swift test` passed all eight regular tests from the new workspace. Four opt-in tests were skipped by the regular suite. The mounted-image GPU conversion test passed separately for both checkpoints.
- The Xcode Release build reused CPython and the locked wheels from the legacy checkout. A separate offline staging check installed all 30 locked wheels from the legacy `.cache/uv`.
- The arm64 app passed deep, strict ad hoc signature verification both before packaging and on the read-only DMG. The mounted image contained `UnlimitedSVG.app` at version 0.1.0 and an Applications shortcut.
- `hdiutil verify` and `shasum -a 256 -c UnlimitedSVG.dmg.sha256` passed. The tested 216,536,481-byte DMG had SHA‑256 `9a53b1d7f4a9725b17b827cc3be65fd28474872ae1a885a5f70deb9c32bfcccd`.
- Earlier checks exercised real generation cancellation and restart, source probes, and the SwiftUI flow for image import, preview, source inspection, clipboard copy, export and live language switching.
- Public distribution requires Developer ID Application signing, notarization and a Gatekeeper clean-install test. This Mac has zero valid code-signing identities. Hosted GitHub workflows are pending verification.
