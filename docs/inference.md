# Inference architecture

The previous tool served a Web UI over a loopback HTTP server. Its effective model path used Anionex’s loader, the pinned local Q8 tensors, a 2048 × 2048 centered RGB canvas, the prompt `<image> SVG:`, greedy generation and the optimized vocabulary projection. Swift retains the single-job lifecycle, progressive safe preview, repeat checks and partial-result recovery. The legacy checkout files remain a local rollback reference and are excluded from the app and release packaging.

## Swift feasibility

The Q8 checkpoint declares `deepseek_vl_v2` and a 32,768-token context. Its physical format uses affine group-size 64 weights, including packed U32 attention projections and routed experts, a floating point router, and BF16 position and image tokens. Inspection of the actual shard headers confirms Q/K/V/O weight keys and a 64-expert tensor. The checkpoint stores a 64 × 64 × 768 SAM position table. The existing vision path runs global SAM attention in query blocks to bound memory, feeds its features through the CLIP encoder and projects a 32 × 32 feature grid into the language model. It inserts a per-row newline and view separator among the visual tokens.

The reviewed [MLX Swift LM revision](https://github.com/ml-explore/mlx-swift-lm/tree/f6b6bfe3fd80fc6703054ced0b5ed90381d4413d) registers DeepSeek V2 as a text model. Its implementation assumes MLA projections such as `kv_a_proj_with_mqa`. This checkpoint sets `use_mla=false` and contains separate packed `k_proj` and `v_proj` weights. The VLM registry lacks the SAM-plus-CLIP Unlimited-SVG architecture. The tokenizer can be loaded independently, but interoperable token IDs alone cannot provide a compatible forward pass. The local Swift Metal build preflight found the Xcode Metal toolchain component missing. The independent MLX wheels provide a working Metal runtime on the same machine.

A reliable port has to reproduce the non-MLA decoder and router reduction, the two vision stages and relative position attention, the visual embeddings and quantized layer mapping. A numerical test should compare token IDs, projected image features and representative logits against the reference, followed by image-to-SVG parity, cancellation, and peak memory measurements. A weight-load test cannot demonstrate that. The application uses the verified reference inference path while that port remains open.

## Current application

Swift validates each pinned model, controls one MLX worker and processes output from it. The worker runs within the app bundle without an HTTP listener. A switch waits for the previous worker to exit before loading the next model. Idle cleanup closes the worker after five minutes. Generation stops at the SVG end marker, EOS, the model context boundary, or a confirmed repeat or user stop. Source and available safe preview are retained after partial output.

A bounded XML parser rebuilds a static subset of SVG presentation elements for preview and export. The WebKit view loads this result as an image with webpage JavaScript disabled, a restrictive content policy, an ephemeral store and no file base URL. An app-owned script in an isolated content world swaps each image into the existing page after decoding it.
