#!/bin/sh
# Build first with ./build-linux.sh.

set -eu

ROOT="$(cd "$(dirname "$0")" && pwd)"
DEFAULT_CHAT_MODEL="$ROOT/models/Qwen_Qwen3.5-9B-Q4_K_M.gguf"
DEFAULT_VOICE_MODEL="$ROOT/models/ggml-large-v3-turbo.bin"
CHAT_MODEL="${CHAT_MODEL:-$DEFAULT_CHAT_MODEL}"
VOICE_MODEL="${VOICE_MODEL:-$DEFAULT_VOICE_MODEL}"
CHAT_REPO="bartowski/Qwen_Qwen3.5-9B-GGUF"
VOICE_REPO="ggerganov/whisper.cpp"
KEV_RUN="jaredpalmer/kev-4b"

# Qwen4-35B-A3B: a 35B mixture-of-experts with about 3B active per token, plus a
# large n-gram table that llama.cpp leaves on disk (--lazy-mode auto). Each quant
# is two shards. UD-IQ3_XXS trades speed for quality; UD-IQ2_XXS frees headroom.
QWEN4_REPO="unsloth/Qwen4-35B-A3B-GGUF"
QWEN4_QUANT="${QWEN4_QUANT:-UD-IQ2_S}"
QWEN4_DIR="$ROOT/models/Qwen4-35B-A3B"
QWEN4_CONTEXT_WINDOW="${QWEN4_CONTEXT_WINDOW:-32768}"
# Routed experts stay in system RAM; raise this until the model fits in VRAM.
# 10 keeps the 32K context and the MTP drafter inside a 12 GB card.
QWEN4_N_CPU_MOE="${QWEN4_N_CPU_MOE:-10}"
# MTP speculative decoding costs VRAM; set to 0 to disable it when memory is tight.
QWEN4_MTP_DRAFT="${QWEN4_MTP_DRAFT:-2}"

# TODO this is optimal for my ROCm setup, what's optimal for mac?
CHAT_CONTEXT_WINDOW=32768

# The RX 6700 XT (gfx1031) runs the gfx1030 kernels ROCm ships.
export HSA_OVERRIDE_GFX_VERSION="${HSA_OVERRIDE_GFX_VERSION:-10.3.0}"

# Ask before a download. Enter means yes; end of input (no one to ask) means no.
confirm() {
    printf '%s [Y/n] ' "$1" >&2
    read -r reply || return 1
    case "$reply" in
        "" | [Yy] | [Yy][Ee][Ss]) return 0 ;;
        *) return 1 ;;
    esac
}

# ensure_model <path> <default path> <hugging face repo> <size>
# Only the default model can be downloaded: there's no telling where an override comes from.
ensure_model() {
    [ -f "$1" ] && return 0
    echo "Model not found: $1" >&2
    [ "$1" = "$2" ] || exit 1
    file="$(basename "$1")"
    confirm "Download $file ($4) from huggingface.co/$3?" || exit 1
    mkdir -p "$(dirname "$1")"
    # Download to a .part file so an interrupted transfer resumes and never looks complete.
    curl -fL --retry 3 -C - -o "$1.part" "https://huggingface.co/$3/resolve/main/$file"
    mv "$1.part" "$1"
}

# The selected Qwen4 quant is split into shards; find the first one to load.
qwen4_model() {
    for f in "$QWEN4_DIR/$QWEN4_QUANT"/*-00001-of-*.gguf; do
        [ -f "$f" ] && { printf '%s\n' "$f"; return 0; }
    done
    return 1
}

# Download every shard of the selected Qwen4 quant from Hugging Face.
ensure_qwen4() {
    qwen4_model >/dev/null 2>&1 && return 0
    echo "Model not found: $QWEN4_DIR/$QWEN4_QUANT" >&2
    confirm "Download $QWEN4_REPO ($QWEN4_QUANT, about 26 GB) from huggingface.co?" || exit 1
    # Ask the Hub which shards make up this quant, then fetch each (resumable).
    for f in $(curl -fsSL "https://huggingface.co/api/models/$QWEN4_REPO/tree/main/$QWEN4_QUANT" \
                   | grep -o '"path":"[^"]*\.gguf"' | sed 's/.*"path":"//; s/"$//'); do
        out="$QWEN4_DIR/$f"
        [ -f "$out" ] && continue
        mkdir -p "$(dirname "$out")"
        curl -fL --retry 3 -C - -o "$out.part" "https://huggingface.co/$QWEN4_REPO/resolve/main/$f"
        mv "$out.part" "$out"
    done
    qwen4_model >/dev/null 2>&1 || { echo "Download failed: $QWEN4_QUANT" >&2; exit 1; }
}

# The vision projector is optional; set QWEN4_VISION=1 to enable it.
ensure_qwen4_mmproj() {
    [ -f "$QWEN4_DIR/mmproj-BF16.gguf" ] && return 0
    confirm "Download the Qwen4 vision projector (mmproj-BF16.gguf, 0.9 GB)?" || exit 1
    mkdir -p "$QWEN4_DIR"
    curl -fL --retry 3 -C - -o "$QWEN4_DIR/mmproj-BF16.gguf.part" \
        "https://huggingface.co/$QWEN4_REPO/resolve/main/mmproj-BF16.gguf"
    mv "$QWEN4_DIR/mmproj-BF16.gguf.part" "$QWEN4_DIR/mmproj-BF16.gguf"
}

# kev loads an adapter and the base model it names from the Hugging Face cache.
# "check" succeeds if both are cached; "download" fetches them. Run from the kev directory.
kev_models() {
    uv run --no-sync python - "$1" "$KEV_RUN" <<'EOF'
import json, os, sys
import torch
from huggingface_hub import snapshot_download

mode, run = sys.argv[1:]
offline = mode == "check"
patterns = ["*.json", "*.safetensors", "*.pt", "*.txt", "*.jinja"]

def fetch(repo, revision, required):
    path = snapshot_download(repo, revision=revision, allow_patterns=patterns, local_files_only=offline)
    index = os.path.join(path, "model.safetensors.index.json")
    if os.path.exists(index):
        with open(index) as f:
            required = set(json.load(f)["weight_map"].values())
    missing = [n for n in required if not os.path.exists(os.path.join(path, n))]
    if missing:
        sys.exit(1)
    return path

try:
    repo, _, revision = run.partition("@")
    path = fetch(repo, revision or None, ["head.pt", "adapter_model.safetensors"])
    meta = torch.load(os.path.join(path, "head.pt"), map_location="cpu")
    fetch(meta["base"], meta.get("base_revision"), ["config.json", "tokenizer.json", "model.safetensors"])
except Exception as e:
    if offline:
        sys.exit(1)
    sys.exit(f"Download failed: {e}")
EOF
}

MODE="${1:-}"
if [ $# -gt 0 ]; then shift; fi

case "$MODE" in
    chat)
        ensure_model "$CHAT_MODEL" "$DEFAULT_CHAT_MODEL" "$CHAT_REPO" "6.2 GB"
        exec "$ROOT/llama.cpp/build/bin/llama-server" -m "$CHAT_MODEL" -ngl 99 -c "$CHAT_CONTEXT_WINDOW" "$@"
        ;;
    agent)
        ensure_model "$CHAT_MODEL" "$DEFAULT_CHAT_MODEL" "$CHAT_REPO" "6.2 GB"
        exec "$ROOT/llama.cpp/build/bin/llama-server" -m "$CHAT_MODEL" -ngl 99 -c "$CHAT_CONTEXT_WINDOW" --agent "$@"
        ;;
    voice)
        ensure_model "$VOICE_MODEL" "$DEFAULT_VOICE_MODEL" "$VOICE_REPO" "1.6 GB"
        exec "$ROOT/whisper.cpp/build/bin/whisper-server" --model "$VOICE_MODEL" --port 8081 "$@"
        ;;
    kev)
        # --no-sync keeps uv from swapping the ROCm torch build-linux.sh installed for the CUDA one.
        # bf16 matmul segfaults in torch's bundled rocBLAS on the 6700 XT, so serve in fp16.
        export KEV_DTYPE="${KEV_DTYPE:-fp16}"
        cd "$ROOT/kev"
        if ! kev_models check; then
            echo "Model not found in the Hugging Face cache: $KEV_RUN" >&2
            confirm "Download $KEV_RUN and its base model (about 9.5 GB) from huggingface.co?" || exit 1
            kev_models download
        fi
        exec uv run --no-sync python -m kev.serve --run "$KEV_RUN" --port 8009 "$@"
        ;;
    qwen4 | qwen4-agent)
        ensure_qwen4
        model="$(qwen4_model)" || { echo "Qwen4 quant not found: $QWEN4_QUANT" >&2; exit 1; }
        # Experts in RAM plus the n-gram table on disk is what fits a 35B MoE on 12 GB.
        # MTP draft decoding helps on ROCm; on Vulkan drop --spec-type/--spec-draft-n-max.
        extra=""
        [ "$MODE" = "qwen4-agent" ] && extra="--agent"
        if [ "${QWEN4_VISION:-0}" = "1" ]; then
            ensure_qwen4_mmproj
            extra="$extra --mmproj $QWEN4_DIR/mmproj-BF16.gguf --no-mmproj-offload"
        fi
        # MTP costs VRAM; QWEN4_MTP_DRAFT=0 turns it off when memory is tight.
        spec=""
        [ "$QWEN4_MTP_DRAFT" -gt 0 ] 2>/dev/null && \
            spec="--spec-type draft-mtp --spec-draft-n-max $QWEN4_MTP_DRAFT"
        # shellcheck disable=SC2086
        exec "$ROOT/llama.cpp/build/bin/llama-server" -m "$model" \
            -ngl 99 --n-cpu-moe "$QWEN4_N_CPU_MOE" --lazy-mode auto \
            -c "$QWEN4_CONTEXT_WINDOW" -np 1 -fa on -ctk q4_0 -ctv q4_0 \
            -b 512 -ub 256 --fit off --jinja \
            $spec $extra "$@"
        ;;
    *)
        echo "Usage: ai.sh [chat|agent|qwen4|qwen4-agent|voice|kev] [extra args...]"
        echo "  chat        - Run Qwen3.5-9B in chat mode"
        echo "  agent       - Run Qwen3.5-9B in agent mode"
        echo "  qwen4       - Run Qwen4-35B-A3B MoE (ROCm) in chat mode"
        echo "  qwen4-agent - Run Qwen4-35B-A3B MoE (ROCm) in agent mode"
        echo "  voice       - Run whisper speech recognition server (port: 8081)"
        echo "  kev         - Run kev decision model server (port: 8009)"
        exit 1
        ;;
esac
