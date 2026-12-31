"""Private stdio entry point for a future self-contained helper. Not installed by build.sh."""
import argparse
import json
import os
from pathlib import Path
import signal
import sys

VERSION = "0.3.46"
CONTEXT = 4096


def serve(runtime, source, emit):
    try:
        if runtime.backend_kind != "metal":
            raise RuntimeError("Unexpected backend")
        emit(dict(ready=True, backend="metal", version=VERSION))
        while True:
            line = source.readline(256 * 1024 + 1)
            if not line:
                return
            if len(line) > 256 * 1024 or not line.endswith(b"\n"):
                raise ValueError("Invalid frame")
            request = json.loads(line)
            messages, limit = request["messages"], request["max_tokens"]
            if (not isinstance(messages, list) or not messages or type(limit) is not int
                    or not 1 <= limit < CONTEXT or not all(
                        isinstance(m, dict) and set(m) == {"role", "content"}
                        and m["role"] in ("user", "assistant") and isinstance(m["content"], str)
                        for m in messages) or messages[-1]["role"] != "user"):
                raise ValueError("Invalid request")
            ids, prefix = runtime.tok.encode_messages_with_prefix(messages, reasoning_effort="none")
            if not ids or len(ids) + limit >= CONTEXT:
                emit(dict(error="context"))
                continue
            stream = runtime.generate_stream(ids, max_tokens=limit, temperature=0.0, top_p=1.0,
                                             thinking_budget=0, sys_prefix_len=prefix)
            count = 0
            try:
                for _, delta, _ in stream:
                    count += 1
                    if count > limit:
                        raise ValueError("Worker exceeded output limit")
                    if delta:
                        emit(dict(delta=delta.replace("<|end_message|>", "")))
            finally:
                stream.close()
            emit(dict(prompt_tokens=len(ids), completion_tokens=count))
    finally:
        runtime.close()


def main():
    if not getattr(sys, "frozen", False):
        raise SystemExit("Packaged helper required")
    parser = argparse.ArgumentParser()
    parser.add_argument("--model-dir", required=True, type=Path)
    parser.add_argument("--draft-v4", action="store_true")
    args = parser.parse_args()
    # Keep native diagnostics off the protocol stream, including during imports.
    output = os.fdopen(os.dup(1), "w", encoding="utf-8")
    os.dup2(2, 1)
    os.environ.update(FERMION_BACKEND="metal", HF_HUB_OFFLINE="1",
                      COLLIDER_NO_PREFIX_CACHE="1", HF_HUB_DISABLE_TELEMETRY="1")
    from importlib.metadata import version
    if version("fermion-research") != VERSION:
        raise SystemExit("Unsupported Fermion version")
    from fermion._neutrino2.brand import TOKENIZER_DIR
    from fermion._neutrino2.runtime import ColliderRuntime

    def stop(*_):
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, stop)
    # The Swift owner verifies the bundle before launch. Never evaluate a model-folder template.
    base = args.model_dir / "neutrino-2-mac.weights"
    draft = args.model_dir / "neutrino-2-draft-mac-v4.weights" if args.draft_v4 else None
    if any(p.is_symlink() or not p.is_file() for p in (base, draft) if p is not None):
        raise SystemExit("Invalid weight path")
    runtime = ColliderRuntime(model_path=base, tok_dir=TOKENIZER_DIR, backend="metal",
                              max_seq=CONTEXT, spec_path=draft, enable_spec=args.draft_v4,
                              spec_mode="tree", kv_mode="fp16", quiet=True)
    serve(runtime, sys.stdin.buffer, lambda record: print(json.dumps(record), file=output, flush=True))


if __name__ == "__main__":
    main()
