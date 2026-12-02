# Native migration validation

Local host was an Apple M1 Pro with 16 GiB unified memory, macOS 27.2.1, Xcode 27.2 (27B52) and Swift 6.4.2. Xcode built MLX Swift 0.33.0 from pinned sources. The host initially lacked the Metal toolchain. Apple's 27B47 component was exported and the compiler was made available for the local builds. The project uses the same Xcode shader build path with a normally installed component.

## Checkpoints and math

The model tests verify each checkpoint against its existing download catalog and evaluate all native weights. Q8 contains 1,159 tensors across seven shards. BF16 contains 631 tensors across 14 shards. Both use the original tokenizer. The small regression fixtures live in the test bundle.

The initial Xcode build used fast Metal math and produced numerical differences beginning in SAM. The shared build configuration uses precise Metal math, matching the native MLX shader build. The BF16 path uses fused bias addition on affine layers, matching the reference's rounding. The largest BF16 discrepancies in the first implementation came from rounding the intermediate matrix product before adding bias.

For the mountains fixture the two model references cover normalized pixels, SAM, CLIP, projection, the assembled prefix, and the complete first-step vocabulary. The test also compares each generated token and the final SVG with the full and screened heads. The Q8 Anionex fixture comes from the upstream benchmark input at revision `e44570f`. [Anionex test image](https://github.com/Anionex/unlimited-svg-mlx/blob/e44570f57c0edcc102bc398693fdbecfb8ec35ab/benchmarks/inputs/sample.png)

The image tests include exact RGB PNG and RGBA PNG checksums, JPEG EXIF orientation, an 8192 × 2 image and invalid input. JPEG pixels can differ from the legacy decoder because ImageIO uses its own JPEG decode path.

## Local results

The Xcode Debug test action and Release build passed. The Release test bundle ran under a process policy denying network access, with only system commands on its path. Sixteen tests passed and two optional live download checks were skipped. The real tests covered consecutive generations, cancellation with partial output, recovery from a checkpoint error, invalid input, a busy engine, Q8-to-BF16 switching, unload during encoding, and model reload.

Both precision paths produced zero maximum error at each saved intermediate tensor and in the complete first-step logits on the mountains fixture. The screened and full heads each reproduced all 255 reference tokens and the exact SVG. The second Q8 fixture reproduced all 532 tokens and its SVG. After releasing each model, MLX reported 24 bytes active and zero bytes cached.

### Performance

The screened-head comparison uses the mountains PNG with 255 generated tokens. Q8 reference values are the earlier experiment's medians. BF16 reference and native Release values are individual runs. First-token latency excludes checkpoint load and includes image preparation. RSS is the process lifetime peak, and the final native measurements came from one XCTest process.

| Model and backend | First token | Decode tokens/s | Peak MLX | Peak RSS |
| --- | ---: | ---: | ---: | ---: |
| Q8 legacy reference | 4.78 s | 169.7 | 5.07 GB | 1.23 GB |
| Q8 native experiment | 5.31 s | 175.7 | 4.78 GB | 3.49 GB |
| Q8 native Release | 5.77 s | 167.2 | 4.23 GB | 3.58 GB |
| BF16 legacy reference | 7.68 s | 112.1 | 8.17 GB | 0.92 GB |
| BF16 native Release | 11.48 s | 92.5 | 7.33 GB | 3.58 GB |

The Q8 experiment measured 4.83 s for native vision encoding versus 4.20 s for the legacy reference. Release materializes each prefill layer to bound live allocations and provide cancellation points. Cold JIT, file cache state and the larger BF16 working set can affect these timings. Their individual contributions were not isolated. The native loader materializes weights through MLX's shared Metal allocator and retains the original precision. Peak RSS also includes test and process allocations. The RSS and MLX columns are separate views of unified memory.

### Distribution

The Release app passed ad hoc code-sign verification. The APFS DMG passed its image and SHA-256 checks and was mounted read-only. The mounted app opened to the Ready state under a process policy denying network access with an empty command search path. The desktop automation connection stopped responding before a conversion could be exercised through the mounted app's window. Offline conversions were verified separately through the Release test bundle.

| Artifact | Previous bytes | Native bytes | Reduction |
| --- | ---: | ---: | ---: |
| App bundle, sum of file lengths | 434,106,998 | 34,272,158 | 92.11% |
| Compressed DMG | 216,536,481 | 7,206,872 | 96.67% |

The app links only system dynamic libraries and embeds a 4,629,392-byte Metal library produced by Xcode. The app reads checkpoints from the user's model store. The package audit found the native executable, Metal library, model catalog, localizations and license notices.

## Remaining coverage

Developer ID signing, Apple notarization, GitHub-hosted execution, and installation on a second clean Mac require the corresponding environment or credentials. The KV cache test reaches 32,768 positions with synthetic keys and values. Engine tests exercised timer-triggered unload's idle guard and explicit unload. The full five-minute UI countdown was not measured. A real SVG that reaches the context limit and a physical out-of-memory event still need dedicated tests.
