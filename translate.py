#!/usr/bin/env python3
"""Persistent local translation worker using mlx-lm and TranslateGemma."""

import glob
import json
import os
import sys

# Avoid broken conda scipy/sklearn imports inside transformers
sys.modules["sklearn"] = None
sys.modules["scipy"] = None

DEFAULT_MODEL_REPO = "mlx-community/translategemma-4b-it-8bit"

# Map app language codes to TranslateGemma chat_template language codes
LANG_MAP = {
    "en": "en",
    "ru": "ru",
    "de": "de",
    "es": "es",
    "fr": "fr",
    "zh-CN": "zh-Hans",
    "zh": "zh-Hans",
    "uk": "uk",
}


def find_cached_model_path(repo_id: str = DEFAULT_MODEL_REPO) -> str | None:
    """Return local HuggingFace snapshot directory if the model is already cached."""
    hf_hub = os.path.expanduser("~/.cache/huggingface/hub")
    folder_name = "models--" + repo_id.replace("/", "--")
    candidates = [os.path.join(hf_hub, folder_name)]

    # Also check any other cached translategemma MLX model directory
    for match in sorted(glob.glob(os.path.join(hf_hub, "models--*translategemma*"))):
        if match not in candidates:
            candidates.append(match)

    for model_dir in candidates:
        snapshots_dir = os.path.join(model_dir, "snapshots")
        if not os.path.isdir(snapshots_dir):
            continue
        for snap in sorted(os.listdir(snapshots_dir), reverse=True):
            snap_path = os.path.join(snapshots_dir, snap)
            config_path = os.path.join(snap_path, "config.json")
            has_weights = any(
                f.endswith(".safetensors") for f in os.listdir(snap_path)
            ) if os.path.isdir(snap_path) else False
            if os.path.isfile(config_path) and has_weights:
                return snap_path
    return None


def detect_source_lang(text: str, hint: str) -> str:
    """Resolve a valid TranslateGemma source language code."""
    hint = (hint or "").strip()
    if hint and hint != "auto":
        return LANG_MAP.get(hint, hint.split("-")[0])

    # Fallback heuristic from text script
    for ch in text:
        code = ord(ch)
        if 0x0400 <= code <= 0x04FF:
            return "ru"
        if 0x4E00 <= code <= 0x9FFF:
            return "zh-Hans"
    return "en"


def build_prompt(tokenizer, text: str, source_lang: str, target_lang: str) -> str:
    src = detect_source_lang(text, source_lang)
    tgt = LANG_MAP.get(target_lang, target_lang)
    if src == tgt:
        # If source and target match, TranslateGemma still expects distinct or valid codes
        pass

    messages = [
        {
            "role": "user",
            "content": [
                {
                    "type": "text",
                    "source_lang_code": src,
                    "target_lang_code": tgt,
                    "text": text,
                }
            ],
        }
    ]
    return tokenizer.apply_chat_template(
        messages, tokenize=False, add_generation_prompt=True
    )


def main():
    from mlx_lm import generate, load

    cached_path = find_cached_model_path()
    model_source = cached_path if cached_path else DEFAULT_MODEL_REPO

    sys.stdout.write(json.dumps({"status": "loading", "cached": cached_path is not None}) + "\n")
    sys.stdout.flush()

    model, tokenizer = load(model_source)

    sys.stdout.write(json.dumps({"status": "ready", "model_path": model_source}) + "\n")
    sys.stdout.flush()

    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
            if req.get("cmd") == "quit":
                break
            text = req.get("text", "").strip()
            source_lang = req.get("source_lang", "auto")
            target_lang = req.get("target_lang", "en")

            if not text:
                sys.stdout.write(json.dumps({"translated": ""}) + "\n")
                sys.stdout.flush()
                continue

            prompt = build_prompt(tokenizer, text, source_lang, target_lang)
            max_tokens = max(256, min(2048, len(text) * 3))
            result = generate(
                model,
                tokenizer,
                prompt=prompt,
                max_tokens=max_tokens,
                verbose=False,
            )
            # Strip any trailing end-of-turn marker if present
            cleaned = result.replace("<end_of_turn>", "").strip()
            sys.stdout.write(json.dumps({"translated": cleaned}, ensure_ascii=False) + "\n")
            sys.stdout.flush()
        except Exception as exc:
            sys.stdout.write(json.dumps({"error": str(exc)}, ensure_ascii=False) + "\n")
            sys.stdout.flush()


if __name__ == "__main__":
    main()
