import io
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import unittest

worker = runpy.run_path(str(Path(__file__).resolve().parents[1] / "fermion_worker.py"))


class Fixture:
    backend_kind = "metal"
    max_seq = 4096
    kv_mode = "fp16"
    closed = False

    def __init__(self):
        self.tok = self

    def encode_messages_with_prefix(self, messages, reasoning_effort):
        return list(messages[-1]["content"]), 0

    def generate_stream(self, ids, **kwargs):
        yield 1, "Привет", {}
        yield 2, "!<|end_message|>", {}

    def close(self):
        self.closed = True


class BalanceTests(unittest.TestCase):
    def setUp(self):
        self.now = 0
        self.pair = dict(cpu=50, gpu=50)
        self.control = worker["Balance"](lambda timeout: self.pair, lambda: self.now, self.advance)

    def advance(self, seconds):
        self.now += seconds

    def test_both_sensors_and_recovery(self):
        for key, offset in (("cpu", 10), ("gpu", 0)):
            for heat, band in [(60, 1), (63, 2), (60, 2), (59, 1), (57, 1), (56, 0)]:
                self.pair[key] = heat + offset
                self.control.check(force=True)
                self.assertEqual(self.control.band, band)
            for invalid in [None, float("nan"), 0, 125, True, 70 + offset]:
                self.pair[key] = invalid
                with self.assertRaises((ValueError, RuntimeError)):
                    self.control.check(force=True)
            self.pair[key] = 50

    def test_cooling_and_deadline(self):
        self.pair["cpu"] = 75
        with self.assertRaises(TimeoutError):
            self.control.check()
        self.assertEqual(self.now, 60)
        readings = iter([65, 62, 61])
        self.control.sample = lambda timeout: dict(cpu=50, gpu=next(readings))
        self.control.check(force=True)
        self.assertEqual(self.control.cooling, 60.5)

    def test_late_cool_sample_cannot_resume_generation(self):
        def delayed(timeout):
            if not self.now:
                return dict(cpu=75, gpu=50)
            self.advance(59.8)
            return dict(cpu=60, gpu=50)
        self.control.sample = delayed
        with self.assertRaises(TimeoutError):
            self.control.check()
        self.assertAlmostEqual(self.control.cooling, 60.05)

    def test_cooling_includes_sensor_wait(self):
        def sample(timeout):
            if not self.now:
                return dict(cpu=50, gpu=65)
            self.advance(.1)
            return dict(cpu=50, gpu=61)
        self.control.sample = sample
        self.control.check()
        self.assertAlmostEqual(self.control.cooling, .35)

    def test_sensor_wait_uses_remaining_cooling_budget(self):
        def sample(timeout):
            if self.now == 0:
                self.assertEqual(timeout, 2)
                return dict(cpu=50, gpu=65)
            self.assertAlmostEqual(timeout, .05)
            raise TimeoutError("Thermal sample timeout")
        self.control.sample = sample
        self.control.sleep = lambda _: self.advance(59.95)
        with self.assertRaisesRegex(TimeoutError, "Thermal sample timeout"):
            self.control.check()

    def test_hot_after_backpressure_stops_before_next_decode(self):
        calls = []

        class Fake:
            def generate_stream(self):
                try:
                    for token in range(2):
                        calls.append(token)
                        yield token
                finally:
                    calls.append("closed")

        class Model(worker["BalancedMetal"], Fake):
            balance = self.control

        stream = Model().generate_stream()
        self.assertEqual(next(stream), 0)
        self.advance(.3)
        self.pair["gpu"] = 70
        with self.assertRaisesRegex(RuntimeError, "Temperature limit"):
            next(stream)
        self.assertEqual(calls, [0, "closed"])

    def test_cancel_during_cooling(self):
        self.pair["gpu"] = 65
        def cancel(_):
            raise SystemExit
        self.control.sleep = cancel
        with self.assertRaises(SystemExit):
            self.control.check()

    def test_short_and_long_virtual_prefill(self):
        class Fake:
            def _apple_prefill(self, tokens, need_logits):
                blocks.append((len(tokens), need_logits))
                return "logits"

            def generate_stream(self):
                yield from range(10)

        class Model(worker["BalancedMetal"], Fake):
            balance = self.control

        model = Model()
        for size in (23, 20659):
            blocks = []
            start = self.now
            self.assertEqual(model._apple_prefill(range(size), True), "logits")
            self.assertEqual(blocks, [(512, False)] * (size // 512) + [(size % 512, True)])
            self.assertAlmostEqual(self.now - start, size / 1150)
        self.assertEqual(list(model.generate_stream()), list(range(10)))
        report = self.control.report(10)
        self.assertAlmostEqual(report["decode_tps"], 90)
        self.assertAlmostEqual(report["prefill_tps"], 1150)
        self.assertAlmostEqual(report["pacing_s"], self.now)


class WorkerTests(unittest.TestCase):
    def test_first_token_thermal_gate(self):
        class Fake(Fixture):
            def generate_stream(self, ids, **kwargs):
                try:
                    advance(delay)
                    yield 1, "first", {}
                finally:
                    self.stream_closed = True

        class Metal(worker["BalancedMetal"], Fake):
            pass

        def advance(seconds):
            nonlocal now
            now += seconds

        turn = dict(messages=[dict(role="user", content="abc")], max_tokens=4)
        for delay, readings, error in [
                (.249, [50], None), (.25, [50, 70], RuntimeError),
                (.3, [50, 65, 61], None), (.3, [50], ValueError)]:
            with self.subTest(delay=delay, readings=readings):
                now = 0.0
                model, events = Metal(), []
                frames = [turn, *(dict(cpu=50, gpu=gpu) for gpu in readings)]
                data = b"".join(json.dumps(frame).encode() + b"\n" for frame in frames)
                def run():
                    worker["serve"](model, io.BytesIO(data), events.append,
                                    controller=lambda sample: worker["Balance"](sample, lambda: now, advance),
                                    read_sample=lambda source, deadline: source.readline(257))
                if error:
                    with self.assertRaises(error):
                        run()
                    self.assertFalse(any("delta" in e or "completion_tokens" in e for e in events))
                else:
                    run()
                    self.assertEqual(events[1:-2], [dict(sample=True)] * len(readings))
                    self.assertEqual(events[-2], dict(delta="first"))
                    report = events[-1]["balance"]
                    self.assertAlmostEqual(report["first_token_s"], delay)
                    self.assertAlmostEqual(report["first_visible_s"], delay + (.25 if 65 in readings else 0))
                self.assertTrue(model.stream_closed and model.closed)

    def test_stalled_sensor_releases_worker(self):
        turn = dict(messages=[dict(role="user", content="abc")], max_tokens=4)
        for partial in (b"", b'{"cpu":50,"gpu":50}'):
            with self.subTest(partial=partial), subprocess.Popen(
                    [sys.executable, "-I", __file__, "--pipe-fixture"],
                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
                try:
                    self.assertTrue(json.loads(child.stdout.readline())["ready"])
                    child.stdin.write(json.dumps(turn).encode() + b"\n")
                    child.stdin.flush()
                    self.assertEqual(json.loads(child.stdout.readline()), {"sample": True})
                    child.stdin.write(partial)
                    child.stdin.flush()
                    # Keep stdin open: EOF must not be the reason the worker exits.
                    self.assertNotEqual(child.wait(timeout=4), 0)
                    self.assertEqual(child.stdout.read(), b"")
                    self.assertIn(b"TimeoutError: Thermal sample timeout", child.stderr.read())
                finally:
                    if child.poll() is None:
                        child.kill()
                        child.wait()

    def test_disk_caches_disabled_before_runtime_import(self):
        # Stop at the version check, before any Fermion code or weights are loaded.
        probe = """
import importlib.metadata, os, runpy, sys
def version(name):
    if name != 'fermion-research':
        raise SystemExit(2)
    if os.environ.get('COLLIDER_NO_PREFIX_CACHE') != '1' or os.environ.get('FERMION_CONV_SPILL_GB') != '0':
        raise SystemExit(3)
    raise SystemExit(0)
importlib.metadata.version = version
sys.frozen = True
sys.argv = [sys.argv[1], '--model-dir', '.', '--context', '4096']
runpy.run_path(sys.argv[0], run_name='__main__')
"""
        subprocess.run([sys.executable, "-I", "-c", probe, worker["__file__"]], check=True,
                       env=dict(os.environ, COLLIDER_NO_PREFIX_CACHE="0", FERMION_CONV_SPILL_GB="6"))

    def test_control_frames_at_every_split(self):
        raw = ("<|message_model|><|content_thinking|>private<|end_message|>"
               "<|message_model|><|content_invoke_tool_json|>payload<|end_message|>"
               "<|message_model|><|content_text|>a < b > c<|end_turn|>ignored")
        for split in range(len(raw) + 1):
            stream = worker["AnswerStream"](False)
            parts = [*stream.feed(raw[:split]), *stream.feed(raw[split:]), *stream.finish()]
            self.assertEqual("".join(parts), "a < b > c")
        stream = worker["AnswerStream"](True)
        parts = [piece for c in "1<2<|content_thinking|>hidden<|end_mess" for piece in stream.feed(c)]
        self.assertEqual("".join(parts + list(stream.finish())), "1<2")

    def test_invalid_effort(self):
        with self.assertRaises(ValueError):
            self.run_frames(dict(messages=[dict(role="user", content="abc")], max_tokens=8,
                                 reasoning_effort="unlimited"))
        self.assertTrue(self.runtime.closed)

    def setUp(self):
        self.runtime = Fixture()
        self.events = []

    def run_frames(self, *frames):
        # A fixed sequence of samples must not depend on host scheduling delays.
        now = 0.0
        def advance(seconds):
            nonlocal now
            now += seconds

        data = b"".join(json.dumps(frame).encode() + b"\n" for frame in frames)
        worker["serve"](self.runtime, io.BytesIO(data), self.events.append,
                        controller=lambda sample: worker["Balance"](sample, lambda: now, advance),
                        read_sample=lambda source, deadline: source.readline(257))

    def test_context_then_reply_and_eof(self):
        def turn(content):
            return dict(messages=[dict(role="user", content=content)], max_tokens=4)
        self.run_frames(turn("x" * 4095), turn("abc"))
        self.assertEqual(self.events, [dict(ready=True, backend="metal", version="0.3.46", context=4096),
                                      dict(error="context"), dict(delta="Привет"), dict(delta="!"),
                                      dict(prompt_tokens=3, completion_tokens=2)])
        self.assertTrue(self.runtime.closed)

    def test_long_prompt_and_reserved_token(self):
        self.runtime.max_seq = 32768
        def turn(size):
            return dict(messages=[dict(role="user", content="x" * size)], max_tokens=2048)
        self.run_frames(turn(30720), turn(20659), turn(30719))
        self.assertEqual(self.events[0]["context"], 32768)
        self.assertEqual(self.events[1], dict(error="context"))
        self.assertEqual([e["prompt_tokens"] for e in self.events if "prompt_tokens" in e], [20659, 30719])

    def test_unbudgeted_cache_or_window_rejected(self):
        for key, value in [("kv_mode", "k4v2"), ("max_seq", 65536)]:
            self.runtime = Fixture()
            setattr(self.runtime, key, value)
            with self.assertRaises(RuntimeError):
                self.run_frames()
            self.assertTrue(self.runtime.closed)
            self.assertFalse(self.events)

    def test_no_backend_fallback(self):
        self.runtime.backend_kind = "cpu"
        with self.assertRaises(RuntimeError):
            self.run_frames()
        self.assertEqual(self.events, [])
        self.assertTrue(self.runtime.closed)

    def test_visible_time_ignores_hidden_and_blank_output_and_resets(self):
        class Fake(Fixture):
            def generate_stream(self, ids, **kwargs):
                yield 1, "<|content_thinking|>secret", {}
                yield 2, "<|content_text|> \n", {}
                if ids == ["a"]:
                    yield 3, "<", {}  # Only released by finish().

        class Metal(worker["BalancedMetal"], Fake):
            pass

        now = [0.0]
        def advance(seconds):
            now[0] += seconds
        def emit(event):
            self.events.append(event)
            if event.get("delta") == "<":
                advance(.1)

        data = b""
        for content in ("a", "b"):
            turn = dict(messages=[dict(role="user", content=content)], max_tokens=4)
            data += json.dumps(turn).encode() + b'\n{"cpu":50,"gpu":50}\n'
        worker["serve"](Metal(), io.BytesIO(data), emit,
                        controller=lambda sample: worker["Balance"](sample, lambda: now[0], advance),
                        read_sample=lambda source, deadline: source.readline(257))
        first, second = [e["balance"] for e in self.events if "balance" in e]
        self.assertEqual(first["first_token_s"], 0)
        self.assertAlmostEqual(first["first_visible_s"], 2 / 90)
        self.assertNotIn("first_visible_s", second)
        self.assertEqual([e["delta"] for e in self.events if "delta" in e], [" \n", "<", " \n"])

    def test_worker_requests_fresh_samples_and_reports_turn(self):
        class Fake(Fixture):
            def _apple_prefill(self, tokens, need_logits):
                return None

            def generate_stream(self, ids, **kwargs):
                self._apple_prefill(ids, True)
                yield from super().generate_stream(ids, **kwargs)

        class Metal(worker["BalancedMetal"], Fake):
            pass

        self.runtime = Metal()
        turn = dict(messages=[dict(role="user", content="abc")], max_tokens=4)
        self.run_frames(turn, dict(cpu=71, gpu=51), dict(cpu=60, gpu=60))
        self.assertEqual([e for e in self.events if "sample" in e], [dict(sample=True)] * 2)
        report = self.events[-1]["balance"]
        self.assertEqual((report["cpu_peak_c"], report["gpu_peak_c"]), (71, 60))
        self.assertAlmostEqual(report["prefill_s"], 3 / 800)
        self.assertTrue(self.runtime.closed)
        self.runtime = Metal()
        with self.assertRaises(ValueError):
            self.run_frames(turn)
        self.assertTrue(self.runtime.closed)

    def test_invalid_request_releases_engine(self):
        with self.assertRaises(ValueError):
            self.run_frames(dict(messages=[dict(role="system", content="bad")], max_tokens=4))
        self.assertTrue(self.runtime.closed)


def pipe_fixture():
    class Engine(Fixture):
        max_seq = 32768

        def encode_messages_with_prefix(self, messages, reasoning_effort):
            self.effort = reasoning_effort
            # Simulate compression of repeated delimiters without loading a tokenizer.
            content = messages[-1]["content"]
            if content and not content.strip("/"):
                return ["/"] * ((len(content) + 15) // 16), 0
            return super().encode_messages_with_prefix(messages, reasoning_effort)

        def _apple_prefill(self, tokens, need_logits):
            return None

        def generate_stream(self, ids, **kwargs):
            self._apple_prefill(ids, True)
            if ids == list("zero-output"):
                return
            if self.effort == "high":
                assert kwargs["thinking_budget"] == 256
                yield 3, "<|content_think", {}
                yield 4, "ing|>hidden<|end_message|><|message_model|><|content_text|>", {}
            else:
                assert kwargs["thinking_budget"] == 0
            yield from super().generate_stream(ids, **kwargs)

    class Metal(worker["BalancedMetal"], Engine):
        pass

    # Exercise the actual framing and pacing code with a virtual monotonic clock.
    clock = [0.0]
    def advance(seconds):
        clock[0] += seconds
    worker["serve"](Metal(), sys.stdin.buffer, lambda record: print(json.dumps(record), flush=True),
                    controller=lambda sample: worker["Balance"](sample, lambda: clock[0], advance),
                    budget=lambda limit, effort: 256)


if __name__ == "__main__" and sys.argv[1:] == ["--pipe-fixture"]:
    pipe_fixture()
elif __name__ == "__main__":
    unittest.main()
