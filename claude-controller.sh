#!/usr/bin/env bash
# claude-controller — backend/model switcher for Claude Code
#
# Architecture:
#   - Dynamic facts (installed models, real num_ctx, architecture, family)
#     are read LIVE from the Ollama API via ollama_resolver.py
#   - Curated knowledge (tool_compat, known_issues) comes from model_profiles.json
#   - This script never hardcodes model lists or context window sizes

set -euo pipefail

# ── Config ────────────────────────────────────────────────────────────────────
LITELLM_PORT="${LITELLM_PORT:-11435}"
LITELLM_MASTER_KEY="${LITELLM_MASTER_KEY:-sk-litellm-local}"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/switchmodel"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/agentrun"
STATE_FILE="$CACHE_DIR/backend_state.json"
KEYS_FILE="$CONFIG_DIR/keys.env"
LITELLM_CONFIG="$CACHE_DIR/litellm_config.yaml"
LITELLM_LOG="$CACHE_DIR/litellm.log"
LITELLM_PID="$CACHE_DIR/litellm.pid"

# Locate sibling scripts — resolver and profiles must be next to this script
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESOLVER="$SCRIPT_DIR/ollama_resolver.py"
PROFILES_FILE="$SCRIPT_DIR/model_profiles.json"

# ── ANSI ──────────────────────────────────────────────────────────────────────
RED='\033[0;31m'; YELLOW='\033[0;33m'; GREEN='\033[0;32m'
CYAN='\033[0;36m'; BOLD='\033[1m'; DIM='\033[2m'; RESET='\033[0m'

die()  { echo -e "${RED}✗ $*${RESET}" >&2; exit 1; }
info() { echo -e "${CYAN}ℹ $*${RESET}"; }
ok()   { echo -e "${GREEN}✓ $*${RESET}"; }
warn() { echo -e "${YELLOW}⚠ $*${RESET}"; }
bold() { echo -e "${BOLD}$*${RESET}"; }

mkdir -p "$CONFIG_DIR" "$CACHE_DIR"

# ── Load API keys ─────────────────────────────────────────────────────────────
load_keys() {
  [[ -f "$KEYS_FILE" ]] && source "$KEYS_FILE" || true
  OPENAI_API_KEY="${OPENAI_API_KEY:-}"
  GEMINI_API_KEY="${GEMINI_API_KEY:-}"
  ANTHROPIC_API_KEY="${ANTHROPIC_API_KEY:-}"
}

# ── Resolver helpers (delegate all model knowledge to ollama_resolver.py) ──────
resolver_available() {
  [[ -f "$RESOLVER" ]] && command -v python3 &>/dev/null
}

resolver() {
  # resolver <subcommand> [args...]
  # Exits script on resolver failure
  if ! resolver_available; then
    echo "" && return
  fi
  python3 "$RESOLVER" "$@" 2>/dev/null || true
}

resolver_required() {
  # Like resolver() but dies on failure
  if ! resolver_available; then
    die "ollama_resolver.py not found at $RESOLVER"
  fi
  python3 "$RESOLVER" "$@"
}

get_num_ctx() {
  local model="$1"
  local ctx
  ctx="$(resolver num_ctx "$model" 2>/dev/null)"
  # Validate it's a number; fall back to 65536 if not
  if [[ "$ctx" =~ ^[0-9]+$ ]] && [[ "$ctx" -gt 0 ]]; then
    echo "$ctx"
  else
    echo "65536"
  fi
}

get_compat() {
  local model="$1"
  resolver compat "$model" 2>/dev/null || echo "partial"
}

get_issues() {
  local model="$1"
  resolver issues "$model" 2>/dev/null || true
}

# ── Compatibility gate ────────────────────────────────────────────────────────
compatibility_gate() {
  # Returns: 0=proceed, 1=user aborted
  local model="$1"
  local compat
  compat="$(get_compat "$model")"

  case "$compat" in
    native)
      ok "Model: $model — native Claude Code compatibility ✅"
      return 0
      ;;
    partial)
      echo ""
      warn "Model '$model' has PARTIAL Claude Code tool compatibility"
      local issues
      issues="$(get_issues "$model")"
      if [[ -n "$issues" ]]; then
        echo -e "${YELLOW}  Known issues:${RESET}"
        while IFS= read -r line; do
          echo -e "${YELLOW}    • ${line}${RESET}"
        done <<< "$issues"
      fi
      echo ""
      read -rp "$(echo -e "${YELLOW}  Proceed anyway? [y/N]: ${RESET}")" choice
      [[ "${choice,,}" == "y" ]] && return 0 || return 1
      ;;
    broken)
      echo ""
      echo -e "${RED}${BOLD}  ✗ Model '$model' has BROKEN Claude Code tool compatibility${RESET}"
      local issues
      issues="$(get_issues "$model")"
      if [[ -n "$issues" ]]; then
        echo -e "${RED}  Known issues:${RESET}"
        while IFS= read -r line; do
          echo -e "${RED}    • ${line}${RESET}"
        done <<< "$issues"
      fi
      echo ""
      echo -e "${RED}  This model is likely to hallucinate tool names, emit raw XML,${RESET}"
      echo -e "${RED}  lose context between turns, and fail to complete tasks.${RESET}"
      echo ""
      read -rp "$(echo -e "${RED}  Proceed anyway? (type 'yes' to confirm): ${RESET}")" choice
      [[ "$choice" == "yes" ]] && return 0 || return 1
      ;;
    *)
      # Unknown model — no profile match, proceed with warning
      echo ""
      warn "No compatibility profile found for '$model' — tool-calling behavior is untested."
      read -rp "$(echo -e "${YELLOW}  Proceed anyway? [y/N]: ${RESET}")" choice
      [[ "${choice,,}" == "y" ]] && return 0 || return 1
      ;;
  esac
}

# ── LiteLLM ───────────────────────────────────────────────────────────────────
litellm_running() {
  ss -tlnp 2>/dev/null | grep -q ":$LITELLM_PORT " ||
  nc -z 127.0.0.1 "$LITELLM_PORT" 2>/dev/null ||
  lsof -i :"$LITELLM_PORT" -sTCP:LISTEN >/dev/null 2>&1
}

generate_litellm_config() {
  load_keys
  cat > "$LITELLM_CONFIG" <<YAML
model_list:
  - model_name: gpt-4o
    litellm_params:
      model: gpt-4o
      api_key: "${OPENAI_API_KEY}"

  - model_name: gpt-4o-mini
    litellm_params:
      model: gpt-4o-mini
      api_key: "${OPENAI_API_KEY}"

  - model_name: gemini-2.0-flash
    litellm_params:
      model: gemini/gemini-2.0-flash
      api_key: "${GEMINI_API_KEY}"

  - model_name: gemini-2.5-pro
    litellm_params:
      model: gemini/gemini-2.5-pro
      api_key: "${GEMINI_API_KEY}"

litellm_settings:
  # CRITICAL: Claude Code injects context_management and other Claude-specific
  # params that non-Anthropic models reject with HTTP 400. drop_params silently
  # strips unsupported parameters before forwarding. Always leave this true.
  drop_params: true
  master_key: "${LITELLM_MASTER_KEY}"

general_settings:
  master_key: "${LITELLM_MASTER_KEY}"
YAML
  ok "LiteLLM config written (drop_params: true enforced)"
}

start_litellm() {
  if litellm_running; then
    ok "LiteLLM already running on :$LITELLM_PORT"
    return
  fi
  command -v litellm &>/dev/null || die "litellm not installed. Run: pip install 'litellm[proxy]' --break-system-packages"
  generate_litellm_config
  load_keys
  info "Starting LiteLLM on :$LITELLM_PORT..."
  OPENAI_API_KEY="$OPENAI_API_KEY" \
  GEMINI_API_KEY="$GEMINI_API_KEY" \
  nohup litellm --config "$LITELLM_CONFIG" --port "$LITELLM_PORT" \
    >> "$LITELLM_LOG" 2>&1 &
  echo $! > "$LITELLM_PID"
  local i=0
  while ! litellm_running && [[ $i -lt 16 ]]; do
    sleep 0.5
    i=$((i+1))
  done
  litellm_running || die "LiteLLM failed to start — check $LITELLM_LOG"
  ok "LiteLLM started (PID $(cat "$LITELLM_PID"))"
}

stop_litellm() {
  if [[ -f "$LITELLM_PID" ]]; then
    local pid
    pid="$(cat "$LITELLM_PID")"
    kill -0 "$pid" 2>/dev/null && kill "$pid" && ok "LiteLLM (PID $pid) stopped"
    rm -f "$LITELLM_PID"
  else
    local pid
    pid="$(lsof -ti :"$LITELLM_PORT" 2>/dev/null || true)"
    [[ -n "$pid" ]] && kill "$pid" && ok "LiteLLM (PID $pid) stopped" || info "LiteLLM not running"
  fi
}

# ── State persistence ─────────────────────────────────────────────────────────
save_state() {
  python3 -c "
import json, sys
with open('$STATE_FILE', 'w') as f:
    json.dump({'backend': sys.argv[1], 'model': sys.argv[2]}, f)
" "$1" "$2"
}

load_state() {
  [[ -f "$STATE_FILE" ]] || { echo " "; return; }
  python3 -c "
import json
try:
    d = json.load(open('$STATE_FILE'))
    print(d.get('backend',''), d.get('model',''))
except: print(' ')
"
}

# ── Apply backends ────────────────────────────────────────────────────────────
apply_anthropic() {
  local model="$1"
  unset ANTHROPIC_BASE_URL ANTHROPIC_AUTH_TOKEN 2>/dev/null || true
  export CLAUDE_MODEL="$model"
  save_state "anthropic" "$model"
  ok "Backend: Anthropic (native) — $model"
  info "Launching Claude Code..."
  exec claude --model "$model"
}

apply_ollama() {
  local model="$1"

  # Read the full resolved profile to get both num_ctx values
  local resolved_json
  resolved_json="$(resolver resolve "$model" 2>/dev/null || echo '{}')"

  local num_ctx_modelfile num_ctx_recommended
  num_ctx_modelfile="$(echo "$resolved_json" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('num_ctx_modelfile',0))")"
  num_ctx_recommended="$(echo "$resolved_json" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('num_ctx_recommended',65536))")"

  local AGENTIC_MINIMUM=16384
  local launch_model="$model"

  # OLLAMA_NUM_CTX is a client-side env var — Ollama ignores it for HTTP API requests.
  # The only reliable way to set num_ctx for Claude Code is to bake it into the Modelfile.
  # If the modelfile num_ctx is missing or too low, create a pinned variant automatically.
  if [[ "$num_ctx_modelfile" -eq 0 || "$num_ctx_modelfile" -lt "$AGENTIC_MINIMUM" ]]; then
    echo ""
    if [[ "$num_ctx_modelfile" -eq 0 ]]; then
      warn "num_ctx not set in Modelfile — Ollama will use server default (often 2048-4096)."
    else
      warn "num_ctx=$num_ctx_modelfile in Modelfile is too low for agentic tasks (minimum: ${AGENTIC_MINIMUM})."
    fi
    info "Creating a pinned variant with num_ctx=$num_ctx_recommended..."
    echo ""

    # Derive pinned variant name: base-cc:<ctx>ctx  e.g. qwen3-coder-cc:131072ctx
    local base_name="${model%%:*}"
    local pinned_name="${base_name}-cc:${num_ctx_recommended}ctx"

    if ollama list 2>/dev/null | grep -q "^${pinned_name} "; then
      ok "Pinned variant already exists: $pinned_name"
    else
      local modelfile
      modelfile="$(mktemp /tmp/cc-modelfile.XXXXXX)"
      printf "FROM %s\nPARAMETER num_ctx %s\n" "$model" "$num_ctx_recommended" > "$modelfile"
      if ollama create "$pinned_name" -f "$modelfile" >/dev/null 2>&1; then
        ok "Created $pinned_name (num_ctx=$num_ctx_recommended)"
      else
        warn "Could not create pinned variant — launching original model. Context may be limited."
        pinned_name="$model"
      fi
      rm -f "$modelfile"
    fi
    launch_model="$pinned_name"
  else
    info "num_ctx=$num_ctx_modelfile already set in Modelfile — using as-is."
    launch_model="$model"
  fi

  # Keep model loaded between Claude Code requests — avoids cold-start on every turn
  export OLLAMA_KEEP_ALIVE="${OLLAMA_KEEP_ALIVE:-30m}"
  export ANTHROPIC_BASE_URL="http://localhost:11434"
  export ANTHROPIC_AUTH_TOKEN="ollama"
  export ANTHROPIC_API_KEY="ollama"
  export CLAUDE_MODEL="$launch_model"
  save_state "ollama" "$launch_model"
  ok "Backend: Ollama — $launch_model  [num_ctx: ${num_ctx_modelfile:-$num_ctx_recommended}]"
  info "Launching Claude Code..."
  exec claude --model "$launch_model"
}

apply_litellm() {
  local model="$1" display="$2"
  start_litellm
  export ANTHROPIC_BASE_URL="http://localhost:$LITELLM_PORT"
  export ANTHROPIC_AUTH_TOKEN="$LITELLM_MASTER_KEY"
  export ANTHROPIC_API_KEY="$LITELLM_MASTER_KEY"
  export CLAUDE_MODEL="$model"
  save_state "litellm" "$model"
  ok "Backend: $display — $model"
  info "Launching Claude Code..."
  exec claude --model "$model"
}

# ── Ollama model picker (dynamic from API) ────────────────────────────────────
# Result is written to $CC_SELECTED_MODEL — never use $() to call this function
# because a subshell would swallow all terminal output (table, prompts, etc.)
CC_SELECTED_MODEL=""

pick_ollama_model() {
  CC_SELECTED_MODEL=""
  echo ""

  if ! resolver_available; then
    warn "ollama_resolver.py not found — falling back to manual entry."
    read -rp "  Model name: " CC_SELECTED_MODEL
    return
  fi

  # Temp file for the JSON list of model names
  local names_file
  names_file="$(mktemp /tmp/cc-models.XXXXXX.json)"

  # Resolver prints the table directly to terminal, writes names to temp file
  if ! python3 "$RESOLVER" picker "$names_file" 2>/dev/null; then
    rm -f "$names_file"
    warn "Could not list Ollama models — is Ollama running?"
    read -rp "  Enter model name manually: " CC_SELECTED_MODEL
    return
  fi

  local num_models
  num_models="$(python3 -c "import json; print(len(json.load(open('$names_file'))))" 2>/dev/null || echo 0)"

  if [[ "$num_models" -eq 0 ]]; then
    rm -f "$names_file"
    warn "No models installed. Pull one first: ollama pull devstral-small-2:24b"
    exit 1
  fi

  echo -e "  ${DIM}Enter number or type a model name directly (e.g. qwen3-coder:30b)${RESET}"
  echo ""
  local choice
  read -rp "  Select model [1-$num_models or name]: " choice

  if [[ "$choice" =~ ^[0-9]+$ ]]; then
    CC_SELECTED_MODEL="$(python3 -c "
import json, sys
names = json.load(open('$names_file'))
idx = int(sys.argv[1]) - 1
print(names[idx] if 0 <= idx < len(names) else '')
" "$choice" 2>/dev/null)"
    [[ -z "$CC_SELECTED_MODEL" ]] && { rm -f "$names_file"; die "Invalid selection: $choice"; }
  else
    CC_SELECTED_MODEL="$choice"
  fi

  rm -f "$names_file"
}

# ── Interactive picker ────────────────────────────────────────────────────────
mode_interactive() {
  load_keys
  local state cur_backend cur_model
  state="$(load_state)"
  cur_backend="$(echo "$state" | awk '{print $1}')"
  cur_model="$(echo "$state" | awk '{print $2}')"

  echo ""
  if [[ -n "$cur_backend" && "$cur_backend" != " " ]]; then
    echo -e "  ${DIM}Last used: $cur_backend / $cur_model${RESET}"
  fi
  echo ""
  bold "  Select backend:"
  echo ""
  echo -e "  ${BOLD}1${RESET}  Anthropic (native)     ${DIM}Claude Sonnet/Opus · login session · best tool compat${RESET}"
  echo -e "  ${BOLD}2${RESET}  Ollama (local)         ${DIM}RTX 3090 · private · reads installed models from API${RESET}"
  echo -e "  ${BOLD}3${RESET}  OpenAI via LiteLLM     ${DIM}GPT-4o · $([[ -n "$OPENAI_API_KEY" ]] && echo 'key set' || echo 'no key — add to keys.env')${RESET}"
  echo -e "  ${BOLD}4${RESET}  Gemini via LiteLLM     ${DIM}Gemini 2.0/2.5 · $([[ -n "$GEMINI_API_KEY" ]] && echo 'key set' || echo 'no key — add to keys.env')${RESET}"
  echo ""
  read -rp "  Backend [1-4 / q]: " backend_choice

  local model
  case "$backend_choice" in
    q|Q) echo "Bye."; exit 0 ;;

    1)
      echo ""
      bold "  Select Claude model:"
      echo -e "  ${BOLD}1${RESET}  claude-sonnet-4-6"
      echo -e "  ${BOLD}2${RESET}  claude-opus-4-6"
      echo -e "  ${BOLD}3${RESET}  claude-haiku-4-5-20251001"
      echo -e "  ${BOLD}4${RESET}  Custom model name"
      echo ""
      read -rp "  Model [1-4]: " m_choice
      case "$m_choice" in
        1) model="claude-sonnet-4-6" ;;
        2) model="claude-opus-4-6" ;;
        3) model="claude-haiku-4-5-20251001" ;;
        4) read -rp "  Model name: " model ;;
        *) die "Invalid selection" ;;
      esac
      compatibility_gate "$model" || { info "Aborted."; exit 0; }
      apply_anthropic "$model"
      ;;

    2)
      pick_ollama_model
      local model="$CC_SELECTED_MODEL"
      [[ -z "$model" ]] && die "No model selected"
      compatibility_gate "$model" || { info "Aborted."; exit 0; }
      apply_ollama "$model"
      ;;

    3)
      echo ""
      bold "  Select OpenAI model:"
      echo -e "  ${BOLD}1${RESET}  gpt-4o       ${DIM}⚠ partial compat — pages:\"\" Read bug${RESET}"
      echo -e "  ${BOLD}2${RESET}  gpt-4o-mini  ${DIM}⚠ partial compat · cheaper${RESET}"
      echo -e "  ${BOLD}3${RESET}  Custom model name"
      echo ""
      read -rp "  Model [1-3]: " m_choice
      case "$m_choice" in
        1) model="gpt-4o" ;;
        2) model="gpt-4o-mini" ;;
        3) read -rp "  Model name: " model ;;
        *) die "Invalid selection" ;;
      esac
      compatibility_gate "$model" || { info "Aborted."; exit 0; }
      apply_litellm "$model" "OpenAI"
      ;;

    4)
      echo ""
      bold "  Select Gemini model:"
      echo -e "  ${BOLD}1${RESET}  gemini-2.0-flash  ${DIM}⚠ drop_params auto-set${RESET}"
      echo -e "  ${BOLD}2${RESET}  gemini-2.5-pro    ${DIM}⚠ drop_params auto-set${RESET}"
      echo -e "  ${BOLD}3${RESET}  Custom model name"
      echo ""
      read -rp "  Model [1-3]: " m_choice
      case "$m_choice" in
        1) model="gemini-2.0-flash" ;;
        2) model="gemini-2.5-pro" ;;
        3) read -rp "  Model name: " model ;;
        *) die "Invalid selection" ;;
      esac
      compatibility_gate "$model" || { info "Aborted."; exit 0; }
      apply_litellm "$model" "Gemini"
      ;;

    *)
      die "Invalid selection: $backend_choice"
      ;;
  esac
}

# ── --status ──────────────────────────────────────────────────────────────────
show_status() {
  local state backend model
  state="$(load_state)"
  backend="$(echo "$state" | awk '{print $1}')"
  model="$(echo "$state" | awk '{print $2}')"

  echo ""
  bold "claude-controller status"
  echo ""
  echo "  Backend:              ${backend:-not set}"
  echo "  Model:                ${model:-not set}"
  echo "  ANTHROPIC_BASE_URL:   ${ANTHROPIC_BASE_URL:-unset (native)}"
  echo "  ANTHROPIC_AUTH_TOKEN: ${ANTHROPIC_AUTH_TOKEN:+set}${ANTHROPIC_AUTH_TOKEN:-unset}"
  echo "  CLAUDE_MODEL:         ${CLAUDE_MODEL:-unset}"
  echo "  OLLAMA_NUM_CTX:       ${OLLAMA_NUM_CTX:-unset}"
  echo ""
  litellm_running && ok "LiteLLM running on :$LITELLM_PORT" || echo -e "  ${DIM}LiteLLM: not running${RESET}"

  if [[ -n "$model" && "$model" != " " ]] && resolver_available; then
    echo ""
    local compat issues
    compat="$(get_compat "$model" 2>/dev/null || echo '')"
    issues="$(get_issues "$model" 2>/dev/null || true)"
    [[ -n "$compat" ]] && echo "  Tool compat:          $compat"
    if [[ -n "$issues" ]]; then
      echo "  Known issues:"
      while IFS= read -r line; do
        echo "    • $line"
      done <<< "$issues"
    fi
  fi
  echo ""
}

# ── --profiles ────────────────────────────────────────────────────────────────
show_profiles() {
  [[ -f "$PROFILES_FILE" ]] || die "model_profiles.json not found at $PROFILES_FILE"
  python3 - "$PROFILES_FILE" <<'PYEOF'
import sys, json
data = json.load(open(sys.argv[1]))
compat_sym = {"native": "✅", "partial": "⚠️ ", "broken": "❌"}
print()
print("Exact model profiles:")
print(f"  {'Model':<35} {'Compat':<10} Evidence")
print(f"  {'─'*35} {'─'*10} {'─'*20}")
for name, p in data.get("exact", {}).items():
    sym = compat_sym.get(p.get("tool_compat", ""), "?")
    ev = ", ".join(p.get("session_evidence", []) or ["none"])
    print(f"  {name:<35} {sym} {p.get('tool_compat',''):<8} sessions: {ev}")
print()
print("Family profiles:")
print(f"  {'Family prefix':<25} {'Compat':<10} Notes")
print(f"  {'─'*25} {'─'*10} {'─'*40}")
for name, p in data.get("families", {}).items():
    sym = compat_sym.get(p.get("tool_compat", ""), "?")
    notes = p.get("notes", "")[:45]
    print(f"  {name:<25} {sym} {p.get('tool_compat',''):<8} {notes}")
print()
print("Architecture profiles:")
for name, p in data.get("architectures", {}).items():
    sym = compat_sym.get(p.get("tool_compat", ""), "?")
    print(f"  {name:<25} {sym} {p.get('tool_compat',''):<8}")
print()
PYEOF
}

# ── --resolve ─────────────────────────────────────────────────────────────────
show_resolve() {
  local model="$1"
  resolver_required resolve "$model"
}

# ── --export ──────────────────────────────────────────────────────────────────
show_export() {
  local state backend model
  state="$(load_state)"
  backend="$(echo "$state" | awk '{print $1}')"
  model="$(echo "$state" | awk '{print $2}')"
  echo "export CLAUDE_MODEL='$model'"
  echo "export ANTHROPIC_BASE_URL='${ANTHROPIC_BASE_URL:-}'"
  echo "export ANTHROPIC_AUTH_TOKEN='${ANTHROPIC_AUTH_TOKEN:-}'"
  [[ -n "${OLLAMA_NUM_CTX:-}" ]] && echo "export OLLAMA_NUM_CTX='$OLLAMA_NUM_CTX'"
}

# ── --help ────────────────────────────────────────────────────────────────────
show_help() {
  cat <<EOF

${BOLD}Usage:${RESET} claude-controller [option]

  ${BOLD}(no args)${RESET}              Interactive backend + model picker → launches Claude Code
  ${BOLD}--status${RESET}               Show active backend, model, env vars, and compat profile
  ${BOLD}--export${RESET}               Print env vars for sourcing into current shell
  ${BOLD}--profiles${RESET}             List curated model compatibility profiles
  ${BOLD}--resolve <model>${RESET}      Show full resolved profile for a model (dynamic + curated)
  ${BOLD}--setup-litellm${RESET}        Regenerate LiteLLM config (drop_params: true enforced)
  ${BOLD}--diagnose [model]${RESET}     Profile Ollama performance — identify why it is slow
  ${BOLD}--stop-litellm${RESET}         Stop the LiteLLM proxy
  ${BOLD}--help${RESET}                 Show this help

${BOLD}Workflow:${RESET}
  claude-controller              # one command — pick backend, pick model, launch

${BOLD}Post-session analysis:${RESET}
  cc-health                      # analyse most recent session JSONL
  cc-health --last 5             # check last 5 sessions
  cc-health <session.jsonl>      # check a specific file

${BOLD}Design:${RESET}
  Ollama model list and num_ctx → read live from Ollama API (ollama_resolver.py)
  tool_compat and known_issues  → curated in model_profiles.json
  These never get out of sync because dynamic facts are never hardcoded.

${BOLD}Files:${RESET}
  $KEYS_FILE
  $LITELLM_LOG
  $PROFILES_FILE
  $RESOLVER

EOF
}

# ── Entry point ───────────────────────────────────────────────────────────────
case "${1:-}" in
  --help|-h)           show_help ;;
  --status)            show_status ;;
  --export)            show_export ;;
  --profiles)          show_profiles ;;
  --resolve)
    [[ -z "${2:-}" ]] && die "--resolve requires a model name"
    show_resolve "$2"
    ;;
  --setup-litellm)     generate_litellm_config ;;
  --stop-litellm)      stop_litellm ;;
  --diagnose)
    model="${2:-}"
    diag_script="$SCRIPT_DIR/cc-diagnose"
    [[ -f "$diag_script" ]] || die "cc-diagnose not found at $diag_script"
    exec python3 "$diag_script" ${model:+"$model"}
    ;;
  "")                  mode_interactive ;;
  *)                   die "Unknown option: $1 — run 'claude-controller --help'" ;;
esac