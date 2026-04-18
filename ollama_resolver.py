#!/usr/bin/env python3
"""
ollama_resolver.py — Dynamic Ollama model resolver for claude-controller.

Responsibilities:
  1. Query Ollama API for installed models, real num_ctx, architecture, family
  2. Look up curated tool_compat / known_issues from model_profiles.json
  3. Merge dynamic facts + curated knowledge into a single ModelInfo object
  4. Provide the profile lookup chain: exact → family → architecture → unknown

Usage (called by claude-controller.sh via subprocess):
  python3 ollama_resolver.py list                     # list installed models as JSON
  python3 ollama_resolver.py resolve <model_name>     # full resolved profile as JSON
  python3 ollama_resolver.py num_ctx <model_name>     # just the recommended num_ctx (int)
  python3 ollama_resolver.py compat <model_name>      # just the tool_compat string
  python3 ollama_resolver.py issues <model_name>      # known_issues, one per line
  python3 ollama_resolver.py picker                   # interactive model picker table
"""

import sys
import json
import os
import re
import urllib.request
import urllib.error
from dataclasses import dataclass, asdict
from typing import Optional

OLLAMA_BASE = os.environ.get("OLLAMA_HOST", "http://localhost:11434")
DEFAULT_PROFILES_PATH = os.path.join(os.path.dirname(__file__), "model_profiles.json")

# ── Data model ────────────────────────────────────────────────────────────────

@dataclass
class ModelInfo:
    name: str                        # e.g. "qwen3-coder:30b"
    # Dynamic facts from Ollama API
    installed: bool = False
    parameter_size: str = ""         # e.g. "30.0B"
    quantization: str = ""           # e.g. "Q4_K_M"
    architecture: str = ""           # e.g. "qwen3" (from model_info general.architecture)
    family: str = ""                 # e.g. "qwen3" (from details.family)
    context_length_native: int = 0   # max context the model supports (from model_info *.context_length)
    num_ctx_modelfile: int = 0       # num_ctx set in modelfile/parameters (may be lower than native)
    num_ctx_recommended: int = 0     # what claude-controller will actually set (resolved value)
    size_gb: float = 0.0
    capabilities: list = None        # e.g. ["completion", "vision", "tools"]
    # Curated knowledge from model_profiles.json
    tool_compat: str = "partial"     # native | partial | broken
    known_issues: list = None
    notes: str = ""
    profile_source: str = "unknown"  # exact | family | architecture | unknown
    session_evidence: list = None

    def __post_init__(self):
        if self.capabilities is None:
            self.capabilities = []
        if self.known_issues is None:
            self.known_issues = []
        if self.session_evidence is None:
            self.session_evidence = []


# ── Ollama API helpers ────────────────────────────────────────────────────────

def ollama_get(path: str) -> dict:
    url = f"{OLLAMA_BASE}{path}"
    try:
        with urllib.request.urlopen(url, timeout=5) as r:
            return json.loads(r.read())
    except urllib.error.URLError as e:
        raise RuntimeError(f"Ollama not reachable at {OLLAMA_BASE}: {e}")


def ollama_post(path: str, body: dict) -> dict:
    url = f"{OLLAMA_BASE}{path}"
    data = json.dumps(body).encode()
    req = urllib.request.Request(url, data=data, headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=8) as r:
            return json.loads(r.read())
    except urllib.error.URLError as e:
        raise RuntimeError(f"Ollama not reachable at {OLLAMA_BASE}: {e}")


def list_installed_models() -> list[dict]:
    """Return raw list of installed models from /api/tags."""
    data = ollama_get("/api/tags")
    return data.get("models", [])


def show_model(name: str) -> dict:
    """Return full /api/show response for a model."""
    return ollama_post("/api/show", {"name": name})


# ── Fact extraction from Ollama show response ─────────────────────────────────

def extract_context_length(show: dict) -> tuple[int, int]:
    """
    Returns (native_context_length, modelfile_num_ctx).

    native_context_length: the absolute maximum the model weights support,
      from model_info (e.g. qwen3.context_length, llama.context_length).
      This is what the model *can* handle — not what it's been asked to use.

    modelfile_num_ctx: the num_ctx explicitly set in the Modelfile/parameters block.
      May be much lower than native (e.g. 2048 default even if model supports 32K+).
      Zero if not explicitly set.
    """
    native = 0
    model_info = show.get("model_info", {})
    # Context length key varies by architecture family:
    # qwen3.context_length, llama.context_length, gemma3.context_length, etc.
    for key, val in model_info.items():
        if key.endswith(".context_length") and isinstance(val, int):
            native = max(native, val)

    modelfile_ctx = 0
    parameters = show.get("parameters", "")
    if parameters:
        for line in parameters.splitlines():
            m = re.match(r"num_ctx\s+(\d+)", line.strip(), re.IGNORECASE)
            if m:
                modelfile_ctx = int(m.group(1))
                break

    return native, modelfile_ctx


def extract_architecture(show: dict) -> str:
    """Extract architecture string from model_info (e.g. 'qwen3', 'llama', 'gemma3')."""
    model_info = show.get("model_info", {})
    arch = model_info.get("general.architecture", "")
    if arch:
        return arch.lower()
    # Fallback: details.family
    return show.get("details", {}).get("family", "").lower()


def recommended_num_ctx(native: int, modelfile: int, model_name: str) -> int:
    """
    Decide what num_ctx to actually pass to Claude Code / Ollama.

    Priority:
      1. If modelfile explicitly sets num_ctx → respect it (user or model author chose it)
         BUT warn if it seems too low for agentic work (<16K)
      2. Else use native context_length, capped at a sensible agentic ceiling (131072)
      3. Absolute fallback: 32768
    """
    AGENTIC_MINIMUM = 16384    # below this, warn
    AGENTIC_CEILING = 131072   # don't blindly set 1M+ even if the model claims it

    if modelfile > 0:
        return modelfile  # explicit modelfile setting wins — controller will warn if low

    if native > 0:
        return min(native, AGENTIC_CEILING)

    return 32768  # safe fallback


# ── Profile lookup chain ──────────────────────────────────────────────────────

def load_profiles(path: str = DEFAULT_PROFILES_PATH) -> dict:
    if not os.path.exists(path):
        return {}
    with open(path) as f:
        return json.load(f)


def model_family(model_name: str) -> str:
    """
    Extract the family prefix from a model name.
    'qwen3-coder:30b'   → 'qwen3-coder'
    'devstral-small-2:24b' → 'devstral'  (first dash-segment)
    'llama3.3:70b'      → 'llama3'
    'claude-sonnet-4-6' → 'claude'
    """
    base = model_name.split(":")[0]     # strip tag
    parts = base.split("-")
    # For multi-word families (qwen3-coder, qwen2.5-coder), try longest match first
    # We'll check 2-segment then 1-segment in the lookup function
    return base  # return full base; lookup will try progressively shorter prefixes


def lookup_profile(model_name: str, architecture: str, profiles: dict) -> tuple[dict, str]:
    """
    Run the four-step lookup chain. Returns (profile_dict, source_label).
    """
    exact = profiles.get("exact", {})
    families = profiles.get("families", {})
    architectures = profiles.get("architectures", {})

    # Step 1: exact match
    if model_name in exact:
        return exact[model_name], "exact"

    # Step 2: family prefix match — try progressively shorter prefixes
    base = model_name.split(":")[0]
    segments = base.split("-")
    for length in range(len(segments), 0, -1):
        prefix = "-".join(segments[:length])
        if prefix in families:
            return families[prefix], f"family:{prefix}"

    # Also try dot-separated (qwen2.5-coder → try "qwen2.5" then "qwen2")
    dot_parts = base.split(".")
    if len(dot_parts) > 1:
        prefix = dot_parts[0]
        if prefix in families:
            return families[prefix], f"family:{prefix}"

    # Step 3: architecture match
    if architecture and architecture in architectures:
        return architectures[architecture], f"architecture:{architecture}"

    # Step 4: unknown fallback
    return profiles.get("unknown", {
        "tool_compat": "partial",
        "known_issues": ["unverified: No compatibility profile found for this model."],
        "notes": "No profile found. Proceed with caution."
    }), "unknown"


# ── Main resolver ─────────────────────────────────────────────────────────────

def resolve(model_name: str, profiles_path: str = DEFAULT_PROFILES_PATH) -> ModelInfo:
    """
    Full resolution: Ollama API facts + profile lookup merged into ModelInfo.
    Works even if Ollama is not running (installed=False, dynamic facts empty).
    """
    profiles = load_profiles(profiles_path)
    info = ModelInfo(name=model_name)

    # ── Dynamic facts from Ollama ──
    try:
        show = show_model(model_name)
        info.installed = True

        details = show.get("details", {})
        info.parameter_size = details.get("parameter_size", "")
        info.quantization = details.get("quantization_level", "")
        info.family = details.get("family", "").lower()
        info.architecture = extract_architecture(show)
        info.capabilities = show.get("capabilities", [])

        # Size from /api/tags (show doesn't include size directly)
        try:
            tags = list_installed_models()
            for m in tags:
                if m.get("name") == model_name or m.get("model") == model_name:
                    info.size_gb = round(m.get("size", 0) / 1e9, 1)
                    break
        except Exception:
            pass

        native, modelfile_ctx = extract_context_length(show)
        info.context_length_native = native
        info.num_ctx_modelfile = modelfile_ctx
        info.num_ctx_recommended = recommended_num_ctx(native, modelfile_ctx, model_name)

    except RuntimeError:
        # Ollama not running — populate what we can from profile only
        info.installed = False

    # ── Curated facts from profiles ──
    # Use architecture from Ollama if available; otherwise infer from model name
    arch = info.architecture or model_name.split(":")[0].split("-")[0].split(".")[0].lower()
    profile, source = lookup_profile(model_name, arch, profiles)

    info.tool_compat = profile.get("tool_compat", "partial")
    info.known_issues = profile.get("known_issues", [])
    info.notes = profile.get("notes", "")
    info.profile_source = source
    info.session_evidence = profile.get("session_evidence", [])

    return info


# ── CLI interface for bash ────────────────────────────────────────────────────

def cmd_list():
    """Print installed models as a JSON array with key fields."""
    profiles = load_profiles()
    try:
        raw = list_installed_models()
    except RuntimeError as e:
        print(json.dumps({"error": str(e)}))
        sys.exit(1)

    result = []
    for m in raw:
        name = m.get("name", m.get("model", ""))
        # Quick profile lookup (no show call — keep list fast)
        arch = m.get("details", {}).get("family", "")
        profile, source = lookup_profile(name, arch, profiles)
        compat = profile.get("tool_compat", "partial")
        result.append({
            "name": name,
            "size_gb": round(m.get("size", 0) / 1e9, 1),
            "parameter_size": m.get("details", {}).get("parameter_size", ""),
            "quantization": m.get("details", {}).get("quantization_level", ""),
            "family": m.get("details", {}).get("family", ""),
            "tool_compat": compat,
            "profile_source": source,
        })
    print(json.dumps(result, indent=2))


def cmd_resolve(model_name: str):
    info = resolve(model_name)
    print(json.dumps(asdict(info), indent=2))


def cmd_num_ctx(model_name: str):
    info = resolve(model_name)
    print(info.num_ctx_recommended)


def cmd_compat(model_name: str):
    info = resolve(model_name)
    print(info.tool_compat)


def cmd_issues(model_name: str):
    info = resolve(model_name)
    for issue in info.known_issues:
        print(issue)


def cmd_picker(names_file: str):
    """
    Print the model table to stdout for the user to read.
    Write the JSON array of model names to names_file so bash can index into it
    without any stdout/stderr mixing issues.
    """
    profiles = load_profiles()
    compat_sym = {"native": "✅", "partial": "⚠️ ", "broken": "❌"}

    try:
        raw = list_installed_models()
    except RuntimeError as e:
        print(f"  (Ollama not running: {e})", file=sys.stderr)
        sys.exit(1)

    if not raw:
        print("  (no models installed)", file=sys.stderr)
        sys.exit(1)

    print()
    print(f"  {'#':<4} {'Model':<35} {'Size':>6}  {'Params':<8} {'Quant':<10} Compat")
    print(f"  {'─'*4} {'─'*35} {'─'*6}  {'─'*8} {'─'*10} {'─'*10}")

    names = []
    for i, m in enumerate(raw, 1):
        name = m.get("name", m.get("model", ""))
        names.append(name)
        size_gb = round(m.get("size", 0) / 1e9, 1)
        details = m.get("details", {})
        param_size = details.get("parameter_size", "")
        quant = details.get("quantization_level", "")
        arch = details.get("family", "")
        profile, _ = lookup_profile(name, arch, profiles)
        compat = profile.get("tool_compat", "partial")
        sym = compat_sym.get(compat, "?")
        name_display = name if len(name) <= 35 else name[:32] + "..."
        print(f"  {i:<4} {name_display:<35} {size_gb:>5.1f}G  {param_size:<8} {quant:<10} {sym} {compat}")

    print()

    # Write names to temp file — clean separation from display output
    with open(names_file, "w") as f:
        json.dump(names, f)


# ── Entry point ───────────────────────────────────────────────────────────────

if __name__ == "__main__":
    args = sys.argv[1:]
    if not args:
        print(__doc__)
        sys.exit(0)

    cmd = args[0]
    try:
        if cmd == "list":
            cmd_list()
        elif cmd == "resolve" and len(args) > 1:
            cmd_resolve(args[1])
        elif cmd == "num_ctx" and len(args) > 1:
            cmd_num_ctx(args[1])
        elif cmd == "compat" and len(args) > 1:
            cmd_compat(args[1])
        elif cmd == "issues" and len(args) > 1:
            cmd_issues(args[1])
        elif cmd == "picker":
            if len(args) < 2:
                print("Usage: ollama_resolver.py picker <names_file>", file=sys.stderr)
                sys.exit(1)
            cmd_picker(args[1])
        else:
            print(f"Unknown command: {cmd}", file=sys.stderr)
            print(__doc__)
            sys.exit(1)
    except Exception as e:
        print(json.dumps({"error": str(e)}), file=sys.stderr)
        sys.exit(1)