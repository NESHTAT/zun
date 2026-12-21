"""Single-model, offline text worker. Studio owns process and thermal gates."""
import hashlib
import json
import os
from pathlib import Path
import sys

SITE = "/Applications/oMLX.app/Contents/Resources/Python/framework-mlx-base/lib/python3.11/site-packages"
QWEN_TEXT_TEMPLATE = "c3cf9e34abf4f9e36c2d72165aa9c132d3e2a725b6c2586aaa3a8af9d7a81041"


def emit(**packet):
    print(json.dumps(packet, ensure_ascii=False), flush=True)


def metadata(path, limit=16 << 20):
    if not path.is_file() or path.is_symlink() or path.stat().st_size > limit:
        raise ValueError("invalid metadata")
    return json.loads(path.read_bytes())


def check(path):
    if not path.is_absolute() or path.resolve() != path or any(c in str(path) for c in "*?["):
        raise ValueError("path")
    for file in path.iterdir():
        if file.is_symlink() or file.suffix in {".py", ".so", ".dylib", ".pkl", ".bin"}:
            raise ValueError("custom code")
    config = metadata(path / "config.json")
    tokenizer = metadata(path / "tokenizer_config.json")
    for obj in (config, tokenizer):
        if any(obj.get(k) for k in ("auto_map", "model_file", "trust_remote_code", "custom_pipelines")):
            raise ValueError("custom code")
    if config.get("model_type") not in {"qwen3_5", "qwen3_5_moe", "qwen2", "qwen3",
                                         "qwen3_moe", "llama", "mistral"}:
        raise ValueError("architecture")
    if not isinstance(config.get("quantization"), dict):
        raise ValueError("expected MLX quantization")
    manifest = path / "model.safetensors.index.json"
    shards = {f.name for f in path.glob("model*.safetensors") if f.is_file()}
    expected = set(metadata(manifest)["weight_map"].values()) if manifest.exists() else {"model.safetensors"}
    if not shards or expected != shards:
        raise ValueError("unexpected shards")
    template = path / "chat_template.jinja"
    if template.exists():
        if not template.is_file() or not 0 < template.stat().st_size <= 1 << 20:
            raise ValueError("invalid template")
        if (config["model_type"] == "qwen3_5"
                and hashlib.sha256(template.read_bytes()).hexdigest() == QWEN_TEXT_TEMPLATE):
            return "qwen-text"
    elif not tokenizer.get("chat_template"):
        raise ValueError("missing chat template")
    return "runtime"


class QwenText:
    """Share a single ByteLevel vocabulary across prompt encoding and streaming."""
    eos_token_ids = frozenset((248044, 248046))

    def __init__(self, encode, vocabulary):
        self.encode = encode
        self.vocabulary = vocabulary
        self.reset()

    @property
    def detokenizer(self):
        return self

    def reset(self):
        self.pending = []
        self.last_segment = ""

    def add_token(self, token):
        if not 0 <= token < 248044 or self.vocabulary.id_to_token(token) is None:
            raise ValueError("unexpected control or padding in Qwen output")
        self.pending.append(token)
        text = self.vocabulary.decode(self.pending, skip_special_tokens=False)
        # A ByteLevel token may end in the middle of a Unicode character.
        if text.endswith("\ufffd"):
            self.last_segment = ""
        else:
            self.last_segment = text
            self.pending.clear()

    def finalize(self):
        self.last_segment = self.vocabulary.decode(self.pending, skip_special_tokens=False)
        self.pending.clear()


def qwen_encoder(path):
    """Encode the reviewed text-only template with thinking disabled, without Jinja."""
    from tokenizers import Tokenizer
    data = metadata(path / "tokenizer.json", 64 << 20)
    if data["decoder"]["type"] != "ByteLevel":
        raise ValueError("expected ByteLevel decoder")
    if set(metadata(path / "config.json")["eos_token_id"]) != QwenText.eos_token_ids:
        raise ValueError("unexpected Qwen EOS")
    added = data.pop("added_tokens")
    for token, expected in (("<|endoftext|>", 248044), ("<|im_start|>", 248045), ("<|im_end|>", 248046),
                            ("<think>", 248068), ("</think>", 248069)):
        if [(t["content"], t["id"]) for t in added if t["content"] == token or t["id"] == expected] != [(token, expected)]:
            raise ValueError("unexpected Qwen controls")
    # encode_special_tokens alone does not disable non-special added tokens such as <think>.
    data["added_tokens"] = []
    ordinary = Tokenizer.from_str(json.dumps(data, ensure_ascii=False))

    def encode(messages):
        ids = []
        for message in messages:
            assistant = message["role"] == "assistant"
            ids.extend([248045, 74455 if assistant else 846, 198])
            if assistant:
                ids.extend([248068, 271, 248069, 271])
            body = ordinary.encode(message["content"].strip(), add_special_tokens=False).ids
            if any(i >= 248044 for i in body):
                raise ValueError("unexpected control in text")
            ids.extend(body)
            ids.extend([248046, 198])
        ids.extend([248045, 74455, 198, 248068, 271, 248069, 271])
        return ids

    if encode([{"role": "user", "content": "Hello"}]) != [
            248045, 846, 198, 9419, 248046, 198, 248045, 74455, 198, 248068, 271, 248069, 271]:
        raise ValueError("unexpected Qwen vocabulary")
    return QwenText(encode, ordinary)


def respond(request, model, tokenizer, mx, generate_step, encode=None):
    limit = request["max_tokens"]
    messages = request["messages"]
    if (type(limit) is not int or not 1 <= limit <= 1024 or not isinstance(messages, list)
            or not len(messages) % 2 or any(m["role"] != ("user", "assistant")[i % 2]
            or not isinstance(m["content"], str) for i, m in enumerate(messages))):
        raise ValueError("invalid input")
    ids = encode(messages) if encode else tokenizer.apply_chat_template(
        messages, tokenize=True, add_generation_prompt=True, enable_thinking=False)
    if not ids or len(ids) + limit > 4096:
        emit(error="context")
        return
    decoder = tokenizer.detokenizer
    decoder.reset()
    count = 0
    # Use the step iterator directly: no automatic wired-limit context manager.
    for token, _ in generate_step(mx.array(ids), model, max_tokens=limit, prefill_step_size=64):
        count += 1
        if token in tokenizer.eos_token_ids:
            break
        decoder.add_token(token)
        segment = decoder.last_segment
        if segment:
            emit(delta=segment)
    decoder.finalize()
    segment = decoder.last_segment
    if segment:
        emit(delta=segment)
    emit(prompt_tokens=len(ids), completion_tokens=count)


def main():
    path = Path(sys.argv[1])
    mode = check(path)
    if not sys.flags.isolated or not sys.flags.no_site:
        raise RuntimeError("expected isolated interpreter")
    os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1",
                      TOKENIZERS_PARALLELISM="false")
    sys.path.append(SITE)
    codec = qwen_encoder(path) if mode == "qwen-text" else None
    if sys.argv[2:] == ["--check"]:
        emit(checked=True, template=mode, inference=False)
        return
    if sys.argv[2:]:
        raise ValueError("invalid worker arguments")
    import mlx.core as mx
    from mlx_lm.generate import generate_step

    if codec is not None:
        from mlx_lm.utils import load_model
        model, config = load_model(path, trust_remote_code=False, lazy=True)
        if set(config["eos_token_id"]) != codec.eos_token_ids:
            raise ValueError("inconsistent Qwen EOS")
        tokenizer = codec
    else:
        from mlx_lm import load
        model, tokenizer = load(str(path), trust_remote_code=False, lazy=True,
                                tokenizer_config={"trust_remote_code": False, "local_files_only": True})
    emit(ready=True)
    for line in sys.stdin:
        respond(json.loads(line), model, tokenizer, mx, generate_step, codec.encode if codec else None)


if __name__ == "__main__":
    main()
