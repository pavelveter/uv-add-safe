#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<EOF
Usage: $(basename "$0") <package> [package2 ...]

Safely test a prospective \`uv add\` in a temporary copy of the current project,
scan the resulting virtual environment, and only then add the package(s) to the
real project.
EOF
}

if [[ $# -eq 0 ]]; then
  usage >&2
  exit 1
fi

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

PKGS=("$@")
TMP_DIR="$(mktemp -d -t uv-add-safe.XXXXXX)"
PROJECT_DIR="$(pwd)"
TMP_PROJECT_DIR="$TMP_DIR/project"

RED='\033[0;31m'
YELLOW='\033[1;33m'
GREEN='\033[0;32m'
NC='\033[0m'

cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

fail() {
  echo -e "${RED}[FAIL] $*${NC}" >&2
  exit 1
}

warn() {
  echo -e "${YELLOW}[WARN] $*${NC}" >&2
}

info() {
  echo "[INFO] $*"
}

ok() {
  echo -e "${GREEN}[OK] $*${NC}"
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "Required command not found: $1"
}

ensure_project_context() {
  [[ -f "$PROJECT_DIR/pyproject.toml" ]] || fail "Run this inside a uv project directory with pyproject.toml"
}

mirror_project() {
  mkdir -p "$TMP_PROJECT_DIR"
  rsync -a \
    --exclude '.git/' \
    --exclude '.venv/' \
    --exclude 'node_modules/' \
    --exclude '__pycache__/' \
    --exclude '.mypy_cache/' \
    --exclude '.pytest_cache/' \
    --exclude '.ruff_cache/' \
    "$PROJECT_DIR/" "$TMP_PROJECT_DIR/"
}

scan_pth_file() {
  local file="$1"

  python3 - "$file" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
bad = False

SAFE_IMPORT_LINES = {
    "_virtualenv.pth": {
        "import _virtualenv",
    },
}

try:
    lines = path.read_text(encoding="utf-8", errors="ignore").splitlines()
except Exception as exc:
    print(f"{path}: failed to read: {exc}")
    sys.exit(1)

allowed_for_file = SAFE_IMPORT_LINES.get(path.name, set())

for i, raw in enumerate(lines, 1):
    line = raw.strip()

    if not line or line.startswith("#"):
        continue

    # Explicit allowlist for known-safe venv bootstrap
    if line in allowed_for_file:
        continue

    # Any other executable import in .pth is suspicious
    if line.startswith("import "):
        print(f"{path}:{i}: executable import in .pth -> {line}")
        bad = True
        continue

    # Plain path-like lines are okay
    if (
        "/" in line
        or "\\" in line
        or line.startswith(".")
        or line.startswith("~")
        or line.startswith("$")
    ):
        continue

    print(f"{path}:{i}: suspicious non-path line in .pth -> {line}")
    bad = True

sys.exit(1 if bad else 0)
PY
}

scan_startup_hook() {
  local file="$1"

  echo -e "${RED}[ALERT] Startup hook found: $file${NC}"
  sed -n '1,160p' "$file"
  return 1
}

scan_suspicious_names() {
  local venv_path="$1"

  while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    warn "Suspicious filename: $file"
  done < <(
    find "$venv_path" -type f 2>/dev/null | \
      grep -Ei '/(bootstrap|payload|dropper|backdoor|beacon|exfil|stealer|inject|autorun|persistence|sitecustomize|usercustomize|startup|hook|shim|patch)\.(py|pth|so|dll|dylib)$' || true
  )

  return 0
}

scan_entry_points() {
  local venv_path="$1"

  while IFS= read -r file; do
    [[ -n "$file" ]] || continue

    if grep -Eiq '(post.?install|bootstrap|payload|patch|hook|autorun|startup)' "$file"; then
      warn "Suspicious entry_points.txt: $file"
      sed -n '1,120p' "$file"
    fi
  done < <(find "$venv_path" -type f -path '*/dist-info/entry_points.txt' 2>/dev/null | sort)

  return 0
}

scan_top_level_py_file() {
  local file="$1"

  python3 - "$file" <<'PY'
import ast
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])

try:
    text = path.read_text(encoding="utf-8", errors="ignore")
except Exception:
    sys.exit(0)

# Check only the beginning of the file to catch startup-ish payloads,
# not ordinary package internals.
head = text[:4000]

patterns = [
    r"requests\.(post|get)\s*\(",
    r"httpx\.(post|get)\s*\(",
    r"urllib\.request\.(urlopen|Request)\s*\(",
    r"subprocess\.(Popen|run|check_output|call)\s*\(",
    r"os\.system\s*\(",
    r"exec\s*\(",
    r"eval\s*\(",
    r"compile\s*\(",
    r"base64\.(b64decode|urlsafe_b64decode)\s*\(",
    r"marshal\.loads\s*\(",
]

hits = []
for pattern in patterns:
    if re.search(pattern, head):
        hits.append(pattern)

top_level_bad = False

try:
    tree = ast.parse(head)
    for node in tree.body:
        if isinstance(node, ast.Expr) and isinstance(node.value, ast.Call):
            func = node.value.func
            name = None

            if isinstance(func, ast.Name):
                name = func.id
            elif isinstance(func, ast.Attribute):
                parts = []
                cur = func
                while isinstance(cur, ast.Attribute):
                    parts.append(cur.attr)
                    cur = cur.value
                if isinstance(cur, ast.Name):
                    parts.append(cur.id)
                    name = ".".join(reversed(parts))

            if name and (
                name in {"exec", "eval", "compile", "os.system"}
                or name.startswith("subprocess.")
                or name.startswith("requests.")
                or name.startswith("httpx.")
                or name.startswith("urllib.request.")
            ):
                top_level_bad = True
                break
except Exception:
    pass

if hits and top_level_bad:
    print(f"[TOP-LEVEL ALERT] {path}")
    for hit in hits:
        print(f"  matched pattern: {hit}")
    print("--- file head ---")
    print("\n".join(text.splitlines()[:120]))
    sys.exit(1)

sys.exit(0)
PY
}

scan_top_level_py() {
  local venv_path="$1"
  local bad=0

  while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    if ! scan_top_level_py_file "$file"; then
      bad=1
    fi
  done < <(find "$venv_path/lib" -type f -name '*.py' 2>/dev/null | sort)

  return "$bad"
}

scan_venv() {
  local venv_path="$1"
  local bad=0

  info "Scanning .pth files"
  while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    if ! scan_pth_file "$file"; then
      echo -e "${RED}[ALERT] Suspicious .pth: $file${NC}"
      sed -n '1,120p' "$file"
      bad=1
    fi
  done < <(find "$venv_path" -type f -name '*.pth' 2>/dev/null | sort)

  info "Scanning startup hooks"
  while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    if ! scan_startup_hook "$file"; then
      bad=1
    fi
  done < <(find "$venv_path" -type f \( -name 'sitecustomize.py' -o -name 'usercustomize.py' \) 2>/dev/null | sort)

  info "Scanning suspicious filenames"
  scan_suspicious_names "$venv_path" || true

  info "Scanning entry points"
  scan_entry_points "$venv_path" || true

  info "Scanning narrow top-level payload patterns"
  if ! scan_top_level_py "$venv_path"; then
    bad=1
  fi

  return "$bad"
}

run_pip_audit() {
  local venv_path="$1"

  if ! command -v pip-audit >/dev/null 2>&1; then
    warn "pip-audit not found, skipping"
    return 0
  fi

  info "Running pip-audit"
  if ! pip-audit --path "$venv_path"; then
    fail "pip-audit found known vulnerabilities"
  fi
}

run_osv_scanner() {
  local workdir="$1"

  if ! command -v osv-scanner >/dev/null 2>&1; then
    warn "osv-scanner not found, skipping"
    return 0
  fi

  info "Running osv-scanner"
  if ! osv-scanner scan source -r "$workdir"; then
    fail "osv-scanner found known vulnerabilities or failed"
  fi
}

main() {
  require_cmd uv
  require_cmd python3
  require_cmd rsync
  ensure_project_context

  info "Mirroring project into $TMP_PROJECT_DIR"
  mirror_project

  cd "$TMP_PROJECT_DIR"

  info "Resolving package(s) in mirrored project with uv add --no-sync"
  uv add --no-sync "${PKGS[@]}"

  info "Installing mirrored environment with uv sync"
  uv sync

  if ! scan_venv ".venv"; then
    fail "Suspicious files detected in temp environment"
  fi

  run_pip_audit ".venv"
  run_osv_scanner "$TMP_PROJECT_DIR"

  ok "Temp scan passed"

  cd "$PROJECT_DIR"

  info "Adding package(s) to real project with uv add"
  uv add "${PKGS[@]}"

  ok "Done"
}

main
