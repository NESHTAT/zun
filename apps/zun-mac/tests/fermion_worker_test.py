import io
import json
from pathlib import Path
import runpy
import unittest

worker = runpy.run_path(str(Path(__file__).resolve().parents[1] / "fermion_worker.py"))


class Fixture:
    backend_kind = "metal"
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


class WorkerTests(unittest.TestCase):
    def setUp(self):
        self.runtime = Fixture()
        self.events = []

    def run_frames(self, *frames):
        data = b"".join(json.dumps(frame).encode() + b"\n" for frame in frames)
        worker["serve"](self.runtime, io.BytesIO(data), self.events.append)

    def test_context_then_reply_and_eof(self):
        def turn(content):
            return dict(messages=[dict(role="user", content=content)], max_tokens=4)
        self.run_frames(turn("x" * 4095), turn("abc"))
        self.assertEqual(self.events, [dict(ready=True, backend="metal", version="0.3.46"),
                                      dict(error="context"), dict(delta="Привет"), dict(delta="!"),
                                      dict(prompt_tokens=3, completion_tokens=2)])
        self.assertTrue(self.runtime.closed)

    def test_no_backend_fallback(self):
        self.runtime.backend_kind = "cpu"
        with self.assertRaises(RuntimeError):
            self.run_frames()
        self.assertEqual(self.events, [])
        self.assertTrue(self.runtime.closed)

    def test_invalid_request_releases_engine(self):
        with self.assertRaises(ValueError):
            self.run_frames(dict(messages=[dict(role="system", content="bad")], max_tokens=4))
        self.assertTrue(self.runtime.closed)


if __name__ == "__main__":
    unittest.main()
