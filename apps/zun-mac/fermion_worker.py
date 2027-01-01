"""Private stdio entry point for a future self-contained helper. Not installed by build.sh."""
import argparse
import json
import os
from pathlib import Path
import select
import signal
import sys
import time

VERSION = "0.3.46"
WINDOWS = (4096, 8192, 16384, 32768)
SAMPLE_TIMEOUT = 2.0


class Balance:
    rates = ((1150, 90), (800, 85), (450, 35))

    def __init__(self, sample, clock=time.monotonic, sleep=time.sleep):
        self.sample, self.clock, self.sleep = sample, clock, sleep
        self.band = self.next_read = 0
        self.cpu = self.gpu = self.cooling = self.pacing = 0
        self.prefill = self.tokens = 0
        self.start = clock()
        self.first_token = None
        self.first_visible = None

    def check(self, force=False):
        if not force and self.clock() < self.next_read:
            return
        cooling_since = None
        while True:
            timeout = SAMPLE_TIMEOUT
            if cooling_since is not None:
                elapsed = self.clock() - cooling_since
                if elapsed >= 60:
                    self.cooling += elapsed
                    raise TimeoutError("Cooling timeout")
                timeout = min(timeout, 60 - elapsed)
            pair = self.sample(timeout)
            cpu, gpu = pair["cpu"], pair["gpu"]
            if not all(type(v) in (float, int) and 0 < v < 125 for v in (cpu, gpu)):
                raise ValueError("Invalid thermal sample")
            self.cpu, self.gpu = max(cpu, self.cpu), max(gpu, self.gpu)
            heat = max(cpu - 10, gpu)
            if heat >= 70:
                raise RuntimeError("Temperature limit")
            if heat >= 63 or (self.band == 2 and heat >= 60):
                self.band = 2
            elif heat >= 60 or (self.band and heat >= 57):
                self.band = 1
            else:
                self.band = 0
            now = self.clock()
            if cooling_since is None and heat >= 65:
                cooling_since = now
            elapsed = now - cooling_since if cooling_since is not None else 0
            # A sensor round trip may itself cross the deadline.
            if elapsed >= 60:
                self.cooling += elapsed
                raise TimeoutError("Cooling timeout")
            if cooling_since is None or heat < 62:
                self.cooling += elapsed
                self.next_read = now + .25
                return
            self.sleep(min(.25, 60 - elapsed))

    def pace(self, start, count, phase):
        while True:
            self.check()
            now = self.clock()
            remaining = start + count / self.rates[self.band][phase] - now
            if remaining <= 0:
                return
            self.sleep(min(.25, remaining))
            self.pacing += self.clock() - now

    def emit_text(self, text, emit):
        # Timestamp filtered content before pipe I/O, not delivery to the Mac UI.
        if self.first_visible is None and text.strip():
            self.first_visible = self.clock()
        emit(dict(delta=text))

    def report(self, count):
        first = self.first_token
        decode = self.clock() - first
        report = dict(cpu_peak_c=self.cpu, gpu_peak_c=self.gpu, cooling_s=self.cooling,
                      pacing_s=self.pacing, prefill_s=self.prefill, first_token_s=first-self.start,
                      prefill_tps=self.tokens/self.prefill if self.prefill else 0,
                      decode_tps=(count-1)/decode if decode and count > 1 else 0)
        if self.first_visible is not None:
            report["first_visible_s"] = self.first_visible - self.start
        return report


class BalancedMetal:
    def _apple_prefill(self, tokens, need_logits):
        if not tokens:
            return super()._apple_prefill(tokens, need_logits)
        controller = self.balance
        began = controller.clock()
        for offset in range(0, len(tokens), 512):
            controller.check(force=True)
            block = tokens[offset:offset+512]
            start = controller.clock()
            result = super()._apple_prefill(block, need_logits and offset + len(block) == len(tokens))
            controller.pace(start, len(block), 0)
            controller.tokens += len(block)
        controller.prefill += controller.clock() - began
        return result

    def generate_stream(self, *args, **kwargs):
        controller = self.balance
        controller.check(force=True)
        stream = super().generate_stream(*args, **kwargs)
        previous = None
        try:
            for item in stream:
                if previous is None:
                    # Preserve engine timing even if a stale reading now requires cooling.
                    controller.first_token = controller.clock()
                    controller.check()
                else:
                    controller.pace(previous, 1, 1)
                previous = controller.clock()
                yield item
                # The consumer may have blocked on stdout since the last sample.
                controller.check()
        finally:
            stream.close()


class AnswerStream:
    """Keep control frames, tool payloads and private thinking out of visible text."""
    def __init__(self, direct):
        self.visible = direct
        self.pending = ""
        self.ended = False

    def feed(self, delta):
        if self.ended:
            return
        self.pending += delta
        while self.pending and not self.ended:
            start = self.pending.find("<|")
            if start < 0:
                start = len(self.pending) - int(self.pending.endswith("<"))
            if start:
                text, self.pending = self.pending[:start], self.pending[start:]
                if self.visible:
                    yield text
            if not self.pending or self.pending == "<":
                return
            end = self.pending.find("|>", 2)
            if end < 0:
                if len(self.pending) > 128:
                    raise ValueError("Invalid control frame")
                return
            tag = self.pending[2:end]
            self.pending = self.pending[end+2:]
            self.visible = tag == "content_text"
            self.ended = tag in ("end_turn", "content_model_end_sampling")

    def finish(self):
        if self.visible and self.pending == "<":
            yield "<"


def thermal_frame(source, deadline):
    # The owner sends exactly one line in response to each sample request.
    # A readable pipe may contain only part of it; readline could still block.
    frame = bytearray()
    while len(frame) < 256 and not frame.endswith(b"\n"):
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([source], [], [], remaining)[0]:
            raise TimeoutError("Thermal sample timeout")
        chunk = source.read1(256 - len(frame))
        if not chunk:
            break
        if time.monotonic() >= deadline:
            raise TimeoutError("Thermal sample timeout")
        frame.extend(chunk)
    return frame


def serve(runtime, source, emit, controller=Balance, budget=None, read_sample=thermal_frame):
    def sample(timeout):
        deadline = time.monotonic() + timeout
        emit(dict(sample=True))
        frame = read_sample(source, deadline)
        if not frame.endswith(b"\n") or len(frame) > 256:
            raise ValueError("Missing thermal sample")
        return json.loads(frame)

    try:
        if runtime.backend_kind != "metal":
            raise RuntimeError("Unexpected backend")
        context = runtime.max_seq
        if context not in WINDOWS or runtime.kv_mode != "fp16":
            raise RuntimeError("Unexpected context or cache mode")
        emit(dict(ready=True, backend="metal", version=VERSION, context=context))
        while True:
            line = source.readline(256 * 1024 + 1)
            if not line:
                return
            if len(line) > 256 * 1024 or not line.endswith(b"\n"):
                raise ValueError("Invalid frame")
            request = json.loads(line)
            effort = request.get("reasoning_effort", "none")
            if effort not in ("none", "low", "high", "xhigh"):
                raise ValueError("Invalid effort")
            messages, limit = request["messages"], request["max_tokens"]
            if (not isinstance(messages, list) or not messages or type(limit) is not int
                    or not 1 <= limit < context or not all(
                        isinstance(m, dict) and set(m) == {"role", "content"}
                        and m["role"] in ("user", "assistant") and isinstance(m["content"], str)
                        for m in messages) or messages[-1]["role"] != "user"):
                raise ValueError("Invalid request")
            runtime.balance = controller(sample)
            ids, prefix = runtime.tok.encode_messages_with_prefix(messages, reasoning_effort=effort)
            if not ids or len(ids) + limit >= context:
                emit(dict(error="context"))
                continue
            direct = effort == "none"
            answer = AnswerStream(direct)
            thinking = 0 if direct else budget(limit, effort)
            stream = runtime.generate_stream(ids, max_tokens=limit, temperature=0.0, top_p=1.0,
                                             thinking_budget=thinking, sys_prefix_len=prefix)
            count = 0
            try:
                for _, delta, _ in stream:
                    count += 1
                    if count > limit:
                        raise ValueError("Worker exceeded output limit")
                    for text in answer.feed(delta or ""):
                        runtime.balance.emit_text(text, emit)
                for text in answer.finish():
                    runtime.balance.emit_text(text, emit)
            finally:
                stream.close()
            result = dict(prompt_tokens=len(ids), completion_tokens=count)
            if count and isinstance(runtime, BalancedMetal):
                result["balance"] = runtime.balance.report(count)
            emit(result)
    finally:
        runtime.close()


def main():
    if not getattr(sys, "frozen", False):
        raise SystemExit("Packaged helper required")
    parser = argparse.ArgumentParser()
    parser.add_argument("--model-dir", required=True, type=Path)
    parser.add_argument("--context", required=True, type=int, choices=WINDOWS)
    parser.add_argument("--draft-v4", action="store_true")
    args = parser.parse_args()
    # Keep native diagnostics off the protocol stream, including during imports.
    output = os.fdopen(os.dup(1), "w", encoding="utf-8")
    os.dup2(2, 1)
    # Fermion 0.3.46 spills evicted conversation snapshots independently of the prefix cache.
    os.environ.update(FERMION_BACKEND="metal", HF_HUB_OFFLINE="1",
                      COLLIDER_NO_PREFIX_CACHE="1", FERMION_CONV_SPILL_GB="0",
                      HF_HUB_DISABLE_TELEMETRY="1")
    from importlib.metadata import version
    if version("fermion-research") != VERSION:
        raise SystemExit("Unsupported Fermion version")
    from fermion._neutrino2.brand import TOKENIZER_DIR
    from fermion._neutrino2.runtime import ColliderRuntime, default_thinking_budget

    def stop(*_):
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, stop)
    # The Swift owner verifies the bundle before launch. Never evaluate a model-folder template.
    base = args.model_dir / "neutrino-2-mac.weights"
    draft = args.model_dir / "neutrino-2-draft-mac-v4.weights" if args.draft_v4 else None
    if any(p.is_symlink() or not p.is_file() for p in (base, draft) if p is not None):
        raise SystemExit("Invalid weight path")
    class BalancedRuntime(BalancedMetal, ColliderRuntime):
        pass

    runtime = BalancedRuntime(model_path=base, tok_dir=TOKENIZER_DIR, backend="metal",
                              max_seq=args.context, spec_path=draft, enable_spec=args.draft_v4,
                              spec_mode="tree", kv_mode="fp16", quiet=True)
    serve(runtime, sys.stdin.buffer, lambda record: print(json.dumps(record), file=output, flush=True),
          budget=default_thinking_budget)


if __name__ == "__main__":
    main()
