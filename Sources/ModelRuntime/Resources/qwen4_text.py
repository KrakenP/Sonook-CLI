"""Offline text-only worker for Sonook. Uses the installed oMLX runtime and data-only weights."""
import base64
import json
import os
from pathlib import Path
import sys

# Library diagnostics never share the response stream.
output = os.fdopen(os.dup(sys.stdout.fileno()), "w", encoding="utf-8")
os.dup2(sys.stderr.fileno(), sys.stdout.fileno())
os.environ["HF_HUB_OFFLINE"] = "1"
os.environ["TRANSFORMERS_OFFLINE"] = "1"

def respond(value):
    print(json.dumps(value, ensure_ascii=False), file=output, flush=True)

def serve(directory):
    import mlx.core as mx
    import tiktoken
    from mlx_lm.generate import BatchGenerator, generate_step
    from mlx_lm.sample_utils import make_logits_processors, make_sampler
    from mlx_vlm.utils import load_model
    from omlx.engine.vlm import _force_qwen4_exp_sanitize_on_load
    from omlx.model_settings import ModelSettings
    from omlx.models.vlm import VLMModelAdapter
    from omlx.utils.model_loading import maybe_apply_pre_load_patches

    config = json.loads((directory / "config.json").read_text())
    if config["model_type"] != "qwen4_moe":
        raise ValueError("Expected qwen4_moe weights")
    # oMLX checks the checkpoint for an embedded draft head. The target model
    # verifies its proposals during greedy director generation.
    maybe_apply_pre_load_patches(str(directory), model_settings=ModelSettings(mtp_enabled=True), for_vlm=True)
    with _force_qwen4_exp_sanitize_on_load(directory):
        model = VLMModelAdapter(load_model(directory, lazy=True))

    # The checkpoint supplies the vocabulary. Its optional Python tokenizer and processor
    # are never imported. Encode message content separately from trusted chat delimiters.
    ranks = {}
    for row in (directory / "tiktoken.model").read_bytes().splitlines():
        word, rank = row.split()
        ranks[base64.b64decode(word)] = int(rank)
    tokens = json.loads((directory / "tokenizer_config.json").read_text())["added_tokens_decoder"]
    special = {item["content"]: int(key) for key, item in tokens.items()}
    enc = tiktoken.Encoding(name="qwen4", mergeable_ranks=ranks, special_tokens=special,
        pat_str=r"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?[\p{L}\p{M}]+|\p{N}| ?[^\s\p{L}\p{M}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+")
    def control(text):
        return enc.encode(text, allowed_special="all")
    end_ids = {special["<|im_end|>"], special["<|endoftext|>"]}
    respond({"ready": True})
    for line in sys.stdin:
        request = json.loads(line)
        params = request["parameters"]
        start = control("<|im_start|>system\n") + enc.encode_ordinary(params.get("system_prompt", "你是一位中文助手。"))
        start += control("<|im_end|>\n<|im_start|>user\n") + enc.encode_ordinary(request["prompt"])
        start += control("<|im_end|>\n<|im_start|>assistant\n<think></think>")
        mx.random.seed(int(params.get("seed", 42)))
        temperature = float(params.get("temperature", 0))
        sampler = make_sampler(temperature, top_p=float(params.get("top_p", 0.9)))
        processors = make_logits_processors(repetition_penalty=float(params.get("repetition_penalty", 1)),
                                            repetition_context_size=64)
        reply = []
        limit = int(params.get("max_tokens", 2048))
        if temperature != 0:
            # Speculative sampling consumes extra RNG draws. Preserve the seeded
            # sequence of callers that explicitly request stochastic generation.
            for token, _ in generate_step(mx.array(start), model, max_tokens=limit,
                                          sampler=sampler, logits_processors=processors):
                if token in end_ids:
                    break
                reply.append(token)
        elif limit != 0:
            decoder = BatchGenerator(model, max_tokens=limit if limit > 0 else sys.maxsize,
                                     stop_tokens=[[token] for token in end_ids], sampler=sampler,
                                     logits_processors=processors, completion_batch_size=1, prefill_batch_size=1)
            try:
                decoder.insert([start])
                while responses := decoder.next_generated():
                    reply.extend(item.token for item in responses if item.token not in end_ids)
                    if responses[-1].finish_reason:
                        break
            finally:
                decoder.close()
        respond({"text": enc.decode(reply), "promptTokens": len(start), "outputTokens": len(reply)})
        mx.clear_cache()

if __name__ == "__main__":
    try:
        serve(Path(sys.argv[1]))
    except Exception as error:
        respond({"error": type(error).__name__})
        raise
