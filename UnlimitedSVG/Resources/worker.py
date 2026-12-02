"""Private stdio adapter for the pinned Anionex MLX runtime."""
import json
import os
from pathlib import Path
import queue
import re
import resource
import sys
import threading
import time
import traceback

os.environ.update(
    HF_HUB_OFFLINE="1",
    TRANSFORMERS_OFFLINE="1",
    HF_HUB_DISABLE_TELEMETRY="1",
    TOKENIZERS_PARALLELISM="false",
)

requests = queue.Queue()
cancelled = threading.Event()
output = sys.stdout
sys.stdout = sys.stderr
model = None
model_key = None


def emit(kind, **fields):
    print(json.dumps({"kind": kind, **fields}, ensure_ascii=False), file=output, flush=True)


def read_commands():
    try:
        for line in sys.stdin:
            command = json.loads(line)
            if command["kind"] == "cancel":
                cancelled.set()
            elif command["kind"] == "run":
                cancelled.clear()
                requests.put(command)
    finally:
        cancelled.set()
        requests.put(None)


def generate(command):
    global model, model_key
    import mlx.core as mx
    from PIL import Image
    from unlimited_svg_mlx import UnlimitedSVG
    from unlimited_svg_mlx.model import load_canvas

    Image.MAX_IMAGE_PIXELS = 64_000_000
    key = command["precision"], command["model"]
    if model_key != key:
        model = model_key = None
        mx.clear_cache()
        started = time.perf_counter()
        emit("loading")
        model = UnlimitedSVG(key[0], key[1], screened_head=True)
        model_key = key
        emit("loaded", loadSeconds=time.perf_counter() - started)
    if cancelled.is_set():
        emit("finished", raw="", tokens=0, elapsed=0, tps=0)
        return

    start = time.perf_counter()
    mx.reset_peak_memory()
    emit("encoding")
    canvas = load_canvas(Path(command["image"]))
    ids = []
    first = last = 0
    last_update = start
    raw = ""
    stream = model._tokens(canvas, temperature=0, max_tokens=32768 - len(model.ids), seed=None)
    try:
        for token in stream:
            if cancelled.is_set():
                break
            if token == model.eos:
                break
            last = time.perf_counter()
            if not ids:
                first = last
            ids.append(int(token))
            if len(ids) % 4 == 0:
                raw = model.tokenizer.decode(ids, skip_special_tokens=True)
                if re.search(r"</svg\s*>", raw):
                    break
            if last - last_update >= 0.18:
                emit("progress", raw=raw, tokens=len(ids), elapsed=last - start,
                     tps=(len(ids) - 1) / max(last - first, 0.01))
                last_update = last
    finally:
        stream.close()
        mx.synchronize()
        mx.clear_cache()
    raw = model.tokenizer.decode(ids, skip_special_tokens=True)
    elapsed = time.perf_counter() - start
    emit("finished", raw=raw, tokens=len(ids), elapsed=elapsed,
         tps=max(0, len(ids) - 1) / max(last - first, 0.01), firstToken=first - start if first else None,
         peakBytes=mx.get_peak_memory(), rssBytes=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss)


def main():
    threading.Thread(target=read_commands, daemon=True).start()
    while (command := requests.get()) is not None:
        try:
            generate(command)
        except BrokenPipeError:
            return
        except Exception:
            traceback.print_exc()
            emit("failed")


if __name__ == "__main__":
    main()
