"""Offline protocol tests. No MLX import or forward pass."""
import contextlib
import io
import json
import os
from pathlib import Path
import runpy
import sys
import tempfile
import unittest


worker = runpy.run_path(str(Path(__file__).resolve().parents[1] / "mlx_worker.py"))


class WorkerTests(unittest.TestCase):
    def test_invalid_history_rejected_before_encoding(self):
        user = {"role": "user", "content": "Hello"}
        assistant = {"role": "assistant", "content": "Hi"}
        for messages, limit in [
            ([], 1), ([assistant], 1), ([user, assistant], 1),
            ([user, user, user], 1), ([user, {"role": "system", "content": "x"}, user], 1),
            ([{"role": "user", "content": 1}], 1), ([user], True), ([user], 0), ([user], 1025)
        ]:
            with self.subTest(messages=messages, limit=limit), self.assertRaisesRegex(ValueError, "invalid input"):
                worker["respond"]({"messages": messages, "max_tokens": limit},
                                  None, None, None, None, lambda _: self.fail("unexpected encoding"))

    def test_single_file_preflight(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp).resolve()
            (path / "config.json").write_text(json.dumps({
                "model_type": "qwen2", "quantization": {"bits": 4, "group_size": 64},
            }))
            (path / "tokenizer_config.json").write_text('{"chat_template":"test"}')
            weights = path / "model.safetensors"
            weights.write_bytes(b"fixture")
            self.assertEqual(worker["check"](path), "runtime")
            extra = path / "model-2.safetensors"
            extra.write_bytes(b"extra")
            with self.assertRaisesRegex(ValueError, "unexpected shards"):
                worker["check"](path)
            extra.unlink()
            (path / "model.safetensors.index.json").write_text('{"weight_map":{"x":"other.safetensors"}}')
            with self.assertRaisesRegex(ValueError, "unexpected shards"):
                worker["check"](path)

    def test_context_error_then_stream(self):
        class Fake:
            eos_token_ids = {42}
            array = staticmethod(tuple)

            def reset(self):
                self.last_segment = ""

            def add_token(self, token):
                self.last_segment = chr(token)

            def finalize(self):
                self.last_segment = ""

        fake = Fake()
        fake.detokenizer = fake
        calls = []

        def generate(ids, model, **options):
            calls.append((len(ids), options))
            yield from ((token, None) for token in [ord("Д"), ord("а"), 42, ord("!")])

        request = {"max_tokens": 3, "messages": [{"role": "user", "content": "test"}]}
        stream = io.StringIO()
        with contextlib.redirect_stdout(stream):
            for count in (4094, 4093):
                worker["respond"](request, None, fake, fake, generate, lambda _: [1] * count)
        self.assertEqual(calls, [(4093, {"max_tokens": 3, "prefill_step_size": 64})])
        self.assertEqual([json.loads(s) for s in stream.getvalue().splitlines()], [
            {"error": "context"}, {"delta": "Д"}, {"delta": "а"},
            {"prompt_tokens": 4093, "completion_tokens": 3},
        ])

    @unittest.skipUnless(os.environ.get("ZUN_QWEN38_DIR"), "requires local Qwen3.8 tokenizer")
    def test_local_text_template(self):
        os.environ["TOKENIZERS_PARALLELISM"] = "false"
        sys.path.append(worker["SITE"])
        from tokenizers import Tokenizer
        path = Path(os.environ["ZUN_QWEN38_DIR"])
        self.assertEqual(worker["check"](path), "qwen-text")
        codec = worker["qwen_encoder"](path)
        encode = codec.encode
        original = Tokenizer.from_file(str(path / "tokenizer.json"))
        for sample in ["Привет, мир!", "Hello", "你好，世界！", "  🚀 test\n", "e\u0301", "fn main() {}"]:
            history = [{"role": "user", "content": sample},
                       {"role": "assistant", "content": " Проверка "},
                       {"role": "user", "content": "Продолжай"}]
            prompt = (f"<|im_start|>user\n{sample.strip()}<|im_end|>\n"
                      "<|im_start|>assistant\n<think>\n\n</think>\n\nПроверка<|im_end|>\n"
                      "<|im_start|>user\nПродолжай<|im_end|>\n"
                      "<|im_start|>assistant\n<think>\n\n</think>\n\n")
            self.assertEqual(encode(history), original.encode(prompt, add_special_tokens=False).ids)
            tokens = original.encode(sample, add_special_tokens=False).ids
            codec.reset()
            parts = []
            for token in tokens:
                codec.add_token(token)
                parts.append(codec.last_segment)
            codec.finalize()
            self.assertEqual("".join(parts) + codec.last_segment, original.decode(tokens))
        for eos in (248044, 248046):
            stream = io.StringIO()
            tokens = original.encode("Да 🚀!", add_special_tokens=False).ids
            def generate(*args, **kwargs):
                yield from ((t, None) for t in tokens + [eos, 0])
            with contextlib.redirect_stdout(stream):
                worker["respond"]({"messages": [{"role": "user", "content": "Hello"}], "max_tokens": 16},
                                  None, codec, type("MX", (), {"array": tuple}), generate, encode)
            packets = [json.loads(line) for line in stream.getvalue().splitlines()]
            self.assertEqual("".join(p["delta"] for p in packets[:-1]), "Да 🚀!")
            self.assertEqual(packets[-1]["completion_tokens"], len(tokens) + 1)
        for invalid in [248068, 248319, -1]:
            with self.assertRaises(ValueError):
                codec.add_token(invalid)
        for marker in original.get_added_tokens_decoder().values():
            body = encode([{"role": "user", "content": marker.content}])[3:-9]
            self.assertLess(max(body), 248044)
            self.assertEqual(original.decode(body), marker.content)


if __name__ == "__main__":
    unittest.main()
