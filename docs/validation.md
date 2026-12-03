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

## Adaptive and Refine validation

The mode benchmark covers simple shapes, a landscape, patterned graphics, gradients, the upstream illustration, a dense spiral drawing that reproduces a Q8 loop and a pattern that reproduces early EOS in Q8. It prints one `MODE` line per precision, image and mode. Lines include the completion status, validation of the exported SVG, loop and recovery counts, visual similarity, first-token latency, decode rate, total time, MLX and process RSS peaks, token and SVG sizes, element counts, and attempted and accepted crops. Decode rate omits the first-token latency of each inference pass. Total time covers all passes and visual evaluation, excluding checkpoint loading. The visual score is specific to this evaluator and its 256-pixel raster. The Fast and Adaptive loop counts use their respective detection rules.

```sh
scripts/test.sh build-for-testing -configuration Release ENABLE_TESTABILITY=YES

UNLIMITEDSVG_TEST_Q8="/absolute/path/to/Unlimited-SVG-MLX-Q8" \
UNLIMITEDSVG_TEST_BF16="/absolute/path/to/Unlimited-SVG-MLX-BF16" \
UNLIMITEDSVG_TEST_MODES=1 \
xcrun xctest .build/xcode/Build/Products/Release/UnlimitedSVGTests.xctest
```

`UNLIMITEDSVG_TEST_MODE_CASES` accepts comma-separated fixture names or absolute image paths. `UNLIMITEDSVG_TEST_MODE_SELECTION` selects from `fast,adaptive,refine`. `UNLIMITEDSVG_TEST_MODE_PRECISION` restricts the benchmark to `q8` or `bf16`. The recovery test uses `loop-spirals.png` and covers completed and exhausted recovery paths and cancellation during rewind. The benchmark flag adds the sampling comparison. `UNLIMITEDSVG_TEST_RECOVERY_CASE` overrides the image, and `UNLIMITEDSVG_TEST_RECOVERY_PRECISION` selects a checkpoint, defaulting to Q8. Set `UNLIMITEDSVG_TEST_REFERENCES` to include intermediate tensor parity and the live decoder rewind check.

### Sampling experiment

All three schedules used the same spiral input with each checkpoint. The table lists the first recovery window. Subsequent windows increased temperature, candidate counts and repetition penalties with the number of attempts.

| Schedule | Temperature | Top-k | Top-p | Penalty | Window | Q8 result / score / time | BF16 result / score / time |
| --- | ---: | ---: | ---: | ---: | ---: | --- | --- |
| Short | 0.15 | 8 | 0.85 | 1.02 | 16 | Complete / 0.8184 / 17.83 s | Repetition / — / 26.68 s |
| Moderate | 0.25 | 12 | 0.90 | 1.04 | 32 | Complete / 0.7090 / 15.02 s | Repetition / — / 37.66 s |
| Wide | 0.55 | 32 | 0.94 | 1.07 | 48 | Incomplete / — / 81.48 s | Complete / 0.7774 / 23.78 s |

Q8 uses the short schedule, which completed after one attempt. BF16 uses the wide schedule, which completed after three attempts. Calibration used one naturally looping fixture for both precisions.

### Release benchmark on the 16 GiB M1 Pro

Each row covers seven inputs. A valid export includes a structurally valid partial preview. A completed loop recovery requires a detected loop followed by a complete model output. Times, decode rates and output sizes are medians. MLX peak is the largest run allocation and RSS is the largest process lifetime reading. Each image ran in Fast, Adaptive and Refine order with a reused model. The table uses the BF16 spiral rerun with the calibrated policy.

| Precision and mode | Complete | Valid export | Inputs with loops | Completed loop recoveries | First token | Decode tokens/s | Total | Peak MLX / RSS | Source bytes / elements | Accepted crops |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Q8 Fast | 5/7 | 7/7 | 1 | 0 | 5.63 s | 162.0 | 7.77 s | 4.24 / 2.89 GB | 669 / 9 | 0 |
| Q8 Adaptive | 6/7 | 7/7 | 1 | 1 | 5.39 s | 156.5 | 9.90 s | 4.31 / 2.89 GB | 1,273 / 19 | 0 |
| Q8 Refine | 6/7 | 7/7 | 1 | 1 | 5.54 s | 161.8 | 15.71 s | 4.31 / 2.89 GB | 1,273 / 19 | 3 |
| BF16 Fast | 6/7 | 7/7 | 1 | 0 | 6.24 s | 105.9 | 10.37 s | 7.41 / 3.26 GB | 975 / 19 | 0 |
| BF16 Adaptive | 7/7 | 7/7 | 1 | 1 | 6.80 s | 108.1 | 10.41 s | 7.41 / 3.26 GB | 1,273 / 19 | 0 |
| BF16 Refine | 7/7 | 7/7 | 1 | 1 | 5.32 s | 106.3 | 18.72 s | 7.41 / 3.26 GB | 2,294 / 19 | 3 |

Both precisions reproduced the same SVG in Fast and Adaptive on every input that completed without recovery. Across those paired inputs the median change in Adaptive elapsed time was +1.0% for Q8 and −0.5% for BF16. Q8 completed the spiral after one rewind and BF16 after three. The dense grid still ended early in Q8, and Adaptive and Refine kept its exportable partial SVG.

The BF16 spiral passed the XML checks and produced a bitmap. CoreSVG reported an incorrect parameter count in a cubic path command, which can omit geometry in clients that enforce the path grammar. The completion counts measure document closure and XML structure.

The Release regression suite passed 25 tests. It compared Q8 and BF16 intermediate tensors and reference outputs, replayed Q8 logits after a real Metal cache rewind, cancelled during recovery, switched models and unloaded the engine. Three separately gated tests were skipped in that run. The mode benchmark and sampling comparisons ran separately.

### Representative visual results

| Input and mode | Status | Visual score | First token | Decode tokens/s | Total | Peak MLX | Source bytes | Elements |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Q8 spiral loop, Fast | Repetition | — | 5.63 s | 160.3 | 11.29 s | 4.23 GB | 100 | 2 |
| Q8 spiral loop, Adaptive | Complete | 0.8184 | 6.56 s | 156.5 | 16.88 s | 4.23 GB | 3,060 | 22 |
| BF16 spiral loop, Fast | Repetition | — | 5.71 s | 109.6 | 13.67 s | 7.33 GB | 100 | 2 |
| BF16 spiral loop, Adaptive | Complete | 0.7774 | 5.60 s | 99.1 | 23.99 s | 7.33 GB | 2,294 | 9 |
| Q8 repeated motifs, Adaptive | Complete | 0.9735 | 5.38 s | 158.5 | 13.01 s | 4.23 GB | 3,696 | 71 |
| Q8 repeated motifs, Refine | Complete | 0.9829 | 5.28 s | 161.8 | 27.08 s | 4.23 GB | 6,503 | 115 |
| Q8 upstream illustration, Adaptive | Complete | 0.9927 | 5.76 s | 134.8 | 9.71 s | 4.23 GB | 1,402 | 22 |
| Q8 upstream illustration, Refine | Complete | 0.9942 | 5.82 s | 152.6 | 15.71 s | 4.31 GB | 2,330 | 38 |
| BF16 dense grid, Adaptive | Complete | 0.5997 | 7.39 s | 95.3 | 10.41 s | 7.33 GB | 975 | 19 |
| BF16 dense grid, Refine | Complete | 0.6148 | 6.60 s | 102.0 | 31.05 s | 7.33 GB | 7,700 | 141 |

Refine also raised the BF16 motif score from 0.9842 to 0.9925 and the BF16 illustration score from 0.9885 to 0.9936. Refine remains experimental. The additional inference passes increase total time and can increase SVG size.

## Natural-language prompt probe

The macOS converter uses the official `<image> SVG:` prompt. The Q8 and BF16 checkpoints have byte-identical tokenizer files. Their tokenizer configuration enables BOS and has no `chat_template` field. Baidu's Hugging Face inference uses the `plain` conversation format, which adds no role markers or separators to its prompt. [Baidu inference entry point](https://github.com/baidu/Unlimited-SVG/blob/main/infer_hf.py) · [Prompt assembly](https://huggingface.co/baidu/Unlimited-SVG/blob/main/modeling_unlimitedsvg.py) · [Plain conversation format](https://huggingface.co/baidu/Unlimited-SVG/blob/main/conversation.py)

The byte-level BPE encodes the default as `[0, 128815, 125430, 28]`. The native encoder replaces the image marker with 1,057 positions for the 1,024 image embeddings, 32 row delimiters and one view separator. The decoder therefore receives 1,060 positions for the baseline. The experiment supplied text embeddings before or after the same image positions and checked the tokenizer round-trip, the single image marker and the actual decoder prefix length on every run.

### Method

The Release test bundle ran on an Apple M1 Pro with 16 GiB of unified memory, macOS 27.2.1, Xcode 27.2 and MLX Swift 0.33.0. SHA-256 matched all seven Q8 and 14 BF16 weight shards against `Models.json`. Each precision used its own baseline on the same PNG bytes. The native pipeline used the same image preparation, screened decoding head and Adaptive recovery policy within each precision. The experiment capped generation at 4,096 output tokens per run. Timing includes normal image preparation and encoding and excludes checkpoint loading and subsequent render checks.

Six controlled raster inputs isolate the changes requested by the prompts. They include a colored icon, a wordmark logo, a fish on a solid background, a house in a layered landscape, a poster with two text lines, and an illustration with a shaded sphere. The main Q8 grid crosses all six images with the official baseline and all seven instructions. Further prompts vary position, line breaks and wording. BF16 provides matched checks on the cases with the clearest expected changes.

The probe saved decoded model text, emitted token IDs, the app's extracted SVG source and the generation metrics for each run. XML checks and librsvg rendering used that SVG source directly. Visual checks compared the output with the input and baseline. Pixel checks measured transparency in known background regions, hue in known red regions and the fraction of opaque pixels that were gray. Text and detail were checked in the render because SVG paths can draw letters and several shapes can occupy one path. Only a visible requested edit with the subject and intended content preserved counted as instruction following.

### Results

None of the seven requested edits passed on the fixtures where the instruction applied. The clearest matched examples are below. The BF16 check used the same corresponding input and prompt for each instruction. For the foreground instruction, it used the fish input.

| Instruction | Representative observation |
| --- | --- |
| Remove the background | The yellow fish backdrop stayed opaque in both precisions. Zero percent of the original background color mask became transparent. |
| Keep only the foreground object | The fish backdrop remained in both precisions. The Q8 house still had its mountains, sky, sun and grass. |
| Change all red elements to blue | The heart, logo and teacup stayed red in Q8. The heart also stayed red in BF16. Zero pixels in the heart's red mask turned blue in either precision. |
| Convert to monochrome | The six Q8 outputs retained their palettes. The house stayed colored in both precisions, with about 0.002% of its opaque pixels measuring gray in the prompted outputs. |
| Simplify shapes and remove fine details | Both house results retained 18 drawing elements, including the window crossbars and grass tufts. |
| Remove all text elements | Q8 retained the logo's outlined `NOVA` lettering. Both precisions kept the poster's two visible text lines. |
| Use flat colors without gradients | Both precisions increased the shaded sphere example from three SVG gradients with the default prompt to four with the custom prompt. |

All 48 runs in the main Q8 grid produced complete SVG. The aggregate Q8 raster similarity medians were 0.9862 for the six baselines and 0.9859 across the 42 custom-prompt runs. This score is one minus normalized mean absolute RGB error on a white background. The renders preserve the subjects and colors while missing the intended edits.

| Main Q8 prompt | Complete / total | Median output tokens | Median elapsed |
| --- | ---: | ---: | ---: |
| Default | 6 / 6 | 485 | 8.26 s |
| Remove the background | 6 / 6 | 532 | 8.55 s |
| Keep only the foreground object | 6 / 6 | 523 | 8.94 s |
| Change all red elements to blue | 6 / 6 | 493 | 8.35 s |
| Convert to monochrome | 6 / 6 | 499.5 | 8.40 s |
| Simplify shapes and remove fine details | 6 / 6 | 477 | 8.24 s |
| Remove all text elements | 6 / 6 | 448.5 | 8.04 s |
| Use flat colors without gradients | 6 / 6 | 502 | 8.38 s |

The full experiment comprised 67 Q8 runs and 14 BF16 runs. Of those, 80 emitted standalone SVG that passed XML validation and rendered. All runs finished within 921 output tokens, with zero detected loops or recovery attempts. The single incomplete result was Q8 with the color instruction placed after `SVG:`. It produced drawing groups and a closing tag with no opening SVG root and ended after 265 tokens. Nine repeated Q8 configurations reproduced both the emitted IDs and raw text byte for byte. These repeats check reproducibility of the same decoding settings on this machine.

Line breaks, placement before the image, short prompts such as `Transparent background.` or `Black and white.`, and opposite color targets also yielded no verified edit. The recommended conversion prefix is `<image> SVG:`. Future probes can use plain `<image> <instruction> SVG:` to keep the image marker and SVG cue explicit. The application decision is to omit the Prompt setting and shortcuts because none of the tested instruction types showed practical value in the model output.

The local evidence archive at `dist/prompt-validation-2026-12-03.zip` includes input images, per-run raw text, token IDs, SVG, renders, timings, the run matrix and a reproducible test patch. The corpus consists of six controlled illustrations. The results apply to the tested checkpoints, prompt formats and Adaptive decode settings.
