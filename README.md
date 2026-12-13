# llama.cpp - Windows Installation

These instructions are for Windows/Vulkan, but it's worth keeping an eye on developments with Linux and/or AMD-native approaches.

1. Clone [llama.cpp](https://github.com/ggml-org/llama.cpp).
2. Download and install the [Vulkan SDK](https://vulkan.lunarg.com/sdk/home#windows) with default settings.
3. Run the following commands in a `cl.exe` enabled terminal (portable MSVC is ok):
```
cd llama.cpp
cmake -B build -G Ninja -DGGML_VULKAN=ON
cmake --build build --parallel
```

4. Run with `ai.bat chat` or `ai.bat agent`

# whisper.cpp - Windows Installation

Build it:

```
cd whisper.cpp
cmake --preset x64-windows-vulkan-release
cmake --build build-x64-windows-vulkan-release
```

Run with `ai.bat voice`, then `uv run whisper_demo.py` in another tab.


# Kev decision model - Windows Installation
```
cd kev
uv sync --extra serve
```

# llama.cpp - Linux / ROCm

`./build-linux.sh` builds llama.cpp for the RX 6700 XT (RDNA2, gfx1031) against
ROCm/HIP, targeting the gfx1030 kernels and running with
`HSA_OVERRIDE_GFX_VERSION=10.3.0` (which `ai.sh` sets for you). Use
`BACKEND=vulkan` or `BACKEND=cpu` for other backends.

Run the small model with `./ai.sh chat` or `./ai.sh agent`, or the larger
mixture-of-experts model:

```
./ai.sh qwen4        # Qwen4-35B-A3B chat
./ai.sh qwen4-agent  # Qwen4-35B-A3B agent mode
```

`qwen4` runs Qwen4-35B-A3B (35B total, about 3B active per token) with the
routed experts in system RAM, the n-gram table on disk (`--lazy-mode auto`) and
MTP speculative decoding, which is what lets a 35B model fit a 12 GB card.
Environment overrides:

- `QWEN4_QUANT` - quant folder (default `UD-IQ2_S`; `UD-IQ3_XXS` for more
  quality, `UD-IQ2_XXS` for more headroom)
- `QWEN4_N_CPU_MOE` - expert layers kept on the CPU (default `10`; raise it until
  the model fits in VRAM)
- `QWEN4_CONTEXT_WINDOW` - context size (default `32768`)
- `QWEN4_MTP_DRAFT` - drafted tokens per step (default `2`; `0` disables MTP to
  free VRAM)
- `QWEN4_VISION=1` - also load the image projector

# To Do
- Look into search - Brave search API: https://api-dashboard.search.brave.com/app/plans?
- Look into System-one based decision models like [kev](https://github.com/jaredpalmer/kev.git)
