# claude-controller

A backend/model switcher for [Claude Code](https://docs.anthropic.com/en/docs/claude-code). One command picks your backend, sets the right environment, and launches Claude Code — no manual `export` juggling.

## Files

| File | Purpose |
|---|---|
| `claude-controller.sh` | Main entry point — interactive picker and backend switcher |
| `ollama_resolver.py` | Queries the Ollama API live for installed models, real `num_ctx`, architecture |
| `model_profiles.json` | Curated knowledge: `tool_compat` ratings and `known_issues` from real session data |
| `cc-health` | Post-session JSONL analyser — detects tool loops, hallucinations, bad params |

## Installation

```bash
# Clone or copy all four files into the same directory
chmod +x claude-controller.sh cc-health

# Optional: add to PATH
ln -sf "$(pwd)/claude-controller.sh" ~/.local/bin/claude-controller
ln -sf "$(pwd)/cc-health"            ~/.local/bin/cc-health
```

**Prerequisites:** Claude Code CLI, Python 3, Ollama (for local backend), `nc`/`ss`/`lsof`

For OpenAI or Gemini backends, also install LiteLLM:

```bash
pip install 'litellm[proxy]' --break-system-packages
```

## Usage

```bash
claude-controller          # interactive picker → launches Claude Code
claude-controller --status # show active backend, model, compat profile
claude-controller --resolve qwen3-coder:30b  # full resolved profile (dynamic + curated)
claude-controller --profiles               # list all curated profiles
claude-controller --setup-litellm         # regenerate LiteLLM config
claude-controller --stop-litellm          # stop LiteLLM proxy
```

## API keys

```bash
mkdir -p ~/.config/switchmodel
cat >> ~/.config/switchmodel/keys.env <<EOF
OPENAI_API_KEY=sk-...
GEMINI_API_KEY=...
EOF
chmod 600 ~/.config/switchmodel/keys.env
```

Claude Code's Anthropic backend uses your existing `claude login` session — no API key needed.

## Post-session analysis

```bash
cc-health                  # check most recent session
cc-health --last 5         # check last 5 sessions
cc-health session.jsonl    # check a specific file
cc-health --watch          # watch for new sessions and auto-check
```

`cc-health` reads Claude Code's JSONL session logs and flags:

| Flag | What it means |
|---|---|
| `TOOL_LOOP` | Same tool called with identical params 2+ times — model stuck in a retry loop |
| `WRONG_PARAMS` | Known bad patterns: `pages:""` on Read (gpt-4o), `ReadFile` instead of `Read` (qwen3) |
| `RAW_XML` | `<function=...>` leaked as plain text — model partially trained on tool syntax |
| `CONTEXT_CAP` | All turns show identical `input_tokens` — history being truncated each call |
| `SYNTHETIC_ERROR` | API call died before reaching any model — LiteLLM config issue |
| `ROLE_SWITCH` | Model responded as a different assistant persona mid-session |
| `ZERO_OUTPUT` | Session produced no substantive end_turn text — task not completed |

## Design

There are two distinct sources of model knowledge, and they are deliberately kept separate:

**Dynamic facts** (read live from the Ollama API via `ollama_resolver.py`):
- Which models are installed
- Real `num_ctx` from the modelfile and native context length from model weights
- Architecture, parameter size, quantization, capabilities

**Curated knowledge** (stored in `model_profiles.json`):
- `tool_compat` rating: `native` / `partial` / `broken`
- `known_issues` from observed session behavior
- Human notes and recommendations

These are never mixed. `model_profiles.json` contains no `num_ctx` values, no parameter counts, nothing that Ollama already knows. This way the two sources can never contradict each other or go stale independently.

### Profile lookup chain

For any Ollama model, `ollama_resolver.py` runs this chain:

1. **Exact match** — full model name (e.g. `qwen3-coder:latest` is rated `broken` specifically)
2. **Family prefix** — progressively shorter prefix matches (`qwen3-coder`, `devstral`, `llama3`...)
3. **Architecture** — the `general.architecture` string from Ollama's `model_info` (e.g. `qwen3`, `llama`)
4. **Unknown fallback** — warns the user, proceeds with conservative defaults

This means a brand new model you just pulled gets a sensible answer based on its architecture, even if it has no explicit profile entry.

### num_ctx resolution

`num_ctx` is resolved in priority order:

1. If the modelfile explicitly sets `num_ctx` → use that value (model author or user chose it), but warn if it's below 16K
2. Else use the native `context_length` from model weights (from `model_info`), capped at 131072
3. Absolute fallback: 32768

The resolved value is exported as `OLLAMA_NUM_CTX` before launching Claude Code. You never have to set this manually.

### drop_params

LiteLLM is always configured with `drop_params: true`. This silently strips Claude-specific parameters (like `context_management`) that non-Anthropic models reject with HTTP 400. This is the root cause of the Gemini session failure documented in session `2e393533`.

## Compatibility ratings

Ratings are derived from real Claude Code session JSONL data:

| Rating | Meaning |
|---|---|
| ✅ `native` | Full Claude Code tool protocol support. No known issues. |
| ⚠️ `partial` | Works for most tasks. Known issues shown as warnings before launch. |
| ❌ `broken` | Fundamental tool-calling incompatibilities. Must type `yes` to proceed. |

### Known issues by model (from session data)

**`gpt-4o`** (session `a7385301`): Always passes `pages:""` on `Read` tool calls — an invalid value Claude Code rejects. Retried identically 5 times without self-correction. Never fell back to `Bash`. Final response incorrectly blamed the user's filesystem.

**`gemini-2.0-flash`** (session `2e393533`): Died immediately with HTTP 400 because LiteLLM forwarded Claude Code's `context_management` param without `drop_params: true`. Zero tokens consumed, zero output. Fixed by enforcing `drop_params: true` in the generated config.

**`qwen3-coder:latest`** (session `84b1c5cc`): Called `ReadFile` (hallucinated tool name), used `file_path` instead of `path`, read the wrong files, spontaneously became a Google Drive assistant, emitted raw `<function=...>` XML as plain text, and was capped at 32768 input tokens every turn due to a missing `num_ctx` setting.

**`claude-sonnet-4-6`** (session `97299b69`): 100% success rate, 92.2% cache efficiency, 340 output tokens/turn, correct tool usage throughout. The baseline all other models are compared against.

## Adding a new profile

Edit `model_profiles.json`. Add to `exact` for a specific model tag, or `families` for a whole model family:

```json
"families": {
  "my-new-model": {
    "tool_compat": "partial",
    "known_issues": [
      "some_issue: Description of the problem and when it manifests."
    ],
    "notes": "Human-readable recommendation.",
    "session_evidence": ["session-uuid-here"]
  }
}
```

Run `cc-health` after a test session to gather evidence before writing a profile entry.

## Extending LiteLLM model support

Edit the generated config at `~/.cache/agentrun/litellm_config.yaml`, or re-run:

```bash
claude-controller --setup-litellm
```

The config always includes `drop_params: true`. Do not remove it.