#!/usr/bin/env bash
set -euo pipefail

RED='\033[0;31m'
YELLOW='\033[1;33m'
GREEN='\033[0;32m'
NC='\033[0m'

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

usage() {
  cat <<EOF
Usage: $(basename "$0") [--strict] <package> [package2 ...]

Safely test a prospective \`uv add\` in a temporary copy of the current project,
scan the resulting virtual environment, and only then add the package(s) to the
real project.

Options:
  --strict   Treat suspicious filenames and entry points as fatal.
  -h, --help Show this help message.
EOF
}

STRICT_MODE=0
PKGS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --strict)
      STRICT_MODE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      while [[ $# -gt 0 ]]; do
        PKGS+=("$1")
        shift
      done
      break
      ;;
    -*)
      usage >&2
      fail "Unknown option: $1"
      ;;
    *)
      PKGS+=("$1")
      shift
      ;;
  esac
done

if [[ ${#PKGS[@]} -eq 0 ]]; then
  usage >&2
  exit 1
fi

TMP_DIR="$(mktemp -d -t uv-add-safe.XXXXXX)"
PROJECT_DIR="$(pwd)"
TMP_PROJECT_DIR="$TMP_DIR/project"
TMP_BASE_LOCK="$TMP_DIR/base-uv.lock"
TMP_ARTIFACT_DIR="$TMP_DIR/artifacts"
TMP_REAL_PYPROJECT_BACKUP="$TMP_DIR/original-pyproject.toml"
TMP_REAL_LOCK_BACKUP="$TMP_DIR/original-uv.lock"
TMP_REAL_VENV_BACKUP="$TMP_DIR/original-venv"
REAL_VENV_PRESENT=0

cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "Required command not found: $1"
}

require_python_311_plus() {
  python3 - <<'PY' || fail "Python 3.11+ is required (tomllib is used for pre-install artifact inspection)"
import sys

sys.exit(0 if sys.version_info >= (3, 11) else 1)
PY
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

snapshot_base_lockfile() {
  if [[ -f "$TMP_PROJECT_DIR/uv.lock" ]]; then
    cp "$TMP_PROJECT_DIR/uv.lock" "$TMP_BASE_LOCK"
  fi
}

backup_real_project_state() {
  cp "$PROJECT_DIR/pyproject.toml" "$TMP_REAL_PYPROJECT_BACKUP"
  if [[ -f "$PROJECT_DIR/uv.lock" ]]; then
    cp "$PROJECT_DIR/uv.lock" "$TMP_REAL_LOCK_BACKUP"
  fi
  if [[ -d "$PROJECT_DIR/.venv" ]]; then
    REAL_VENV_PRESENT=1
    mkdir -p "$TMP_REAL_VENV_BACKUP"
    rsync -a "$PROJECT_DIR/.venv/" "$TMP_REAL_VENV_BACKUP/"
  else
    REAL_VENV_PRESENT=0
  fi
}

restore_real_project_state() {
  if [[ -f "$TMP_REAL_PYPROJECT_BACKUP" ]]; then
    cp "$TMP_REAL_PYPROJECT_BACKUP" "$PROJECT_DIR/pyproject.toml"
  fi

  if [[ -f "$TMP_REAL_LOCK_BACKUP" ]]; then
    cp "$TMP_REAL_LOCK_BACKUP" "$PROJECT_DIR/uv.lock"
  else
    rm -f "$PROJECT_DIR/uv.lock"
  fi

  if [[ "$REAL_VENV_PRESENT" -eq 1 ]]; then
    rm -rf "$PROJECT_DIR/.venv"
    mkdir -p "$PROJECT_DIR/.venv"
    rsync -a "$TMP_REAL_VENV_BACKUP/" "$PROJECT_DIR/.venv/"
  else
    rm -rf "$PROJECT_DIR/.venv"
  fi
}

apply_verified_resolution() {
  backup_real_project_state

  info "Applying verified pyproject.toml and uv.lock to real project"
  if ! cp "$TMP_PROJECT_DIR/pyproject.toml" "$PROJECT_DIR/pyproject.toml"; then
    warn "Failed to copy verified pyproject.toml; restoring original project state"
    restore_real_project_state
    fail "Failed to apply verified pyproject.toml"
  fi
  if ! cp "$TMP_PROJECT_DIR/uv.lock" "$PROJECT_DIR/uv.lock"; then
    warn "Failed to copy verified uv.lock; restoring original project state"
    restore_real_project_state
    fail "Failed to apply verified uv.lock"
  fi

  info "Syncing real project with verified lockfile"
  if ! uv sync --locked; then
    warn "Real project sync failed; restoring original project state"
    restore_real_project_state
    fail "Failed to sync real project with the verified lockfile"
  fi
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
  local bad=0

  while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    warn "Suspicious filename: $file"
    if [[ "$STRICT_MODE" -eq 1 ]]; then
      bad=1
    fi
  done < <(
    find "$venv_path" -type f 2>/dev/null | \
      grep -Ei '/(bootstrap|payload|dropper|backdoor|beacon|exfil|stealer|inject|autorun|persistence|sitecustomize|usercustomize|startup|hook|shim|patch)\.(py|pth|so|dll|dylib)$' || true
  )

  return "$bad"
}

scan_entry_points() {
  local venv_path="$1"
  local bad=0

  while IFS= read -r file; do
    [[ -n "$file" ]] || continue

    if grep -Eiq '(post.?install|bootstrap|payload|patch|hook|autorun|startup)' "$file"; then
      warn "Suspicious entry_points.txt: $file"
      sed -n '1,120p' "$file"
      if [[ "$STRICT_MODE" -eq 1 ]]; then
        bad=1
      fi
    fi
  done < <(find "$venv_path" -type f -path '*/dist-info/entry_points.txt' 2>/dev/null | sort)

  return "$bad"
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

inspect_locked_artifacts() {
  local old_lock="$1"
  local new_lock="$2"
  local artifact_dir="$3"

  mkdir -p "$artifact_dir"

  python3 - "$old_lock" "$new_lock" "$artifact_dir" "$STRICT_MODE" <<'PY'
import hashlib
import os
import re
import sys
import tarfile
import urllib.parse
import urllib.request
import zipfile
from pathlib import Path

try:
    import tomllib
except ModuleNotFoundError:
    print("[FAIL] Python 3.11+ with tomllib is required for pre-install artifact inspection", file=sys.stderr)
    sys.exit(1)

old_lock_arg, new_lock_arg, artifact_dir_arg, strict_mode_arg = sys.argv[1:5]
strict_mode = strict_mode_arg == "1"
artifact_dir = Path(artifact_dir_arg)
artifact_dir.mkdir(parents=True, exist_ok=True)

SUSPICIOUS_NAME_RE = re.compile(
    r"(^|/)(bootstrap|payload|dropper|backdoor|beacon|exfil|stealer|inject|autorun|"
    r"persistence|sitecustomize|usercustomize|startup|hook|shim|patch)(\.(py|pth|so|dll|dylib))?$",
    re.IGNORECASE,
)
ENTRY_POINT_RE = re.compile(r"(post.?install|bootstrap|payload|patch|hook|autorun|startup)", re.IGNORECASE)
SAFE_IMPORT_LINES = {
    "_virtualenv.pth": {
        "import _virtualenv",
    },
}

def log(level, message):
    print(f"[{level}] {message}")

def normalize_name(name):
    return re.sub(r"[-_.]+", "-", str(name or "").strip()).lower()

def load_lock(path_str):
    path = Path(path_str)
    if not path_str or not path.is_file():
        return []
    with path.open("rb") as fh:
        data = tomllib.load(fh)
    return data.get("package", [])

def canonical_artifact(artifact):
    if not artifact:
        return None
    if isinstance(artifact, str):
        return artifact
    if not isinstance(artifact, dict):
        return repr(artifact)
    interesting = {}
    for key in ("url", "path", "file", "hash", "size"):
        if key in artifact:
            interesting[key] = artifact[key]
    if not interesting:
        return repr(artifact)
    return interesting

def package_signature(pkg):
    source = pkg.get("source")
    wheels = [canonical_artifact(item) for item in pkg.get("wheels", [])]
    sdist = canonical_artifact(pkg.get("sdist"))
    return (
        normalize_name(pkg.get("name")),
        str(pkg.get("version", "")),
        repr(source),
        repr(wheels),
        repr(sdist),
    )

def summarize_source(source):
    if source is None:
        return "unknown"
    if isinstance(source, str):
        return source
    if isinstance(source, dict):
        if not source:
            return "unknown"
        kind = next(iter(source))
        value = source.get(kind)
        if isinstance(value, dict):
            inner = ", ".join(f"{k}={v}" for k, v in sorted(value.items()))
            return f"{kind} ({inner})"
        return f"{kind} ({value})"
    return repr(source)

def collect_artifacts(pkg):
    artifacts = []
    for wheel in pkg.get("wheels", []) or []:
        artifacts.append(("wheel", wheel))
    sdist = pkg.get("sdist")
    if sdist:
        artifacts.append(("sdist", sdist))
    return artifacts

def artifact_location(artifact):
    if isinstance(artifact, str):
        return artifact
    if not isinstance(artifact, dict):
        return None
    for key in ("url", "path", "file"):
        value = artifact.get(key)
        if value:
            return value
    return None

def artifact_filename(kind, artifact):
    location = artifact_location(artifact)
    if location:
        parsed = urllib.parse.urlparse(location)
        candidate = os.path.basename(parsed.path) or os.path.basename(location)
        if candidate:
            return candidate
    return f"unknown-{kind}"

def verify_hash(data, artifact):
    if not isinstance(artifact, dict):
        return
    digest = artifact.get("hash")
    if not digest or ":" not in digest:
        return
    algo, expected = digest.split(":", 1)
    try:
        h = hashlib.new(algo)
    except ValueError:
        log("WARN", f"Unsupported hash algorithm for verification: {algo}")
        return
    h.update(data)
    actual = h.hexdigest()
    if actual != expected:
        log("FAIL", f"Artifact hash mismatch: expected {digest}, got {algo}:{actual}")
        sys.exit(1)

def artifact_cache_key(kind, artifact):
    location = artifact_location(artifact) or ""
    digest = artifact.get("hash", "") if isinstance(artifact, dict) else ""
    fingerprint = hashlib.sha256(f"{kind}\0{location}\0{digest}".encode("utf-8")).hexdigest()
    return fingerprint

def fetch_artifact(pkg_name, kind, artifact):
    location = artifact_location(artifact)
    if not location:
      log("FAIL", f"{pkg_name}: missing artifact location for {kind}")
      sys.exit(1)

    filename = artifact_filename(kind, artifact)
    target = artifact_dir / f"{artifact_cache_key(kind, artifact)}-{filename}"
    if target.exists():
        return target

    parsed = urllib.parse.urlparse(location)
    if parsed.scheme in ("", "file"):
        local_path = Path(urllib.request.url2pathname(parsed.path) if parsed.scheme == "file" else location)
        if not local_path.exists():
            log("FAIL", f"{pkg_name}: artifact path does not exist: {location}")
            sys.exit(1)
        data = local_path.read_bytes()
    else:
        try:
            with urllib.request.urlopen(location) as response:
                data = response.read()
        except Exception as exc:
            log("FAIL", f"{pkg_name}: failed to download artifact {location}: {exc}")
            sys.exit(1)

    verify_hash(data, artifact)
    target.write_bytes(data)
    return target

def list_archive_members(path):
    suffixes = path.suffixes
    if path.suffix == ".whl" or path.suffix == ".zip":
        with zipfile.ZipFile(path) as zf:
            names = zf.namelist()
            contents = {}
            for name in names:
                if name.endswith(".pth") or name.endswith("entry_points.txt"):
                    try:
                        contents[name] = zf.read(name).decode("utf-8", errors="ignore")
                    except Exception:
                        contents[name] = ""
            return names, contents
    if suffixes[-2:] == [".tar", ".gz"] or path.suffix in {".tgz", ".tar", ".gz", ".bz2", ".xz"} or ".tar" in suffixes:
        with tarfile.open(path, "r:*") as tf:
            names = []
            contents = {}
            for member in tf.getmembers():
                if not member.isfile():
                    continue
                names.append(member.name)
                if member.name.endswith(".pth") or member.name.endswith("entry_points.txt"):
                    extracted = tf.extractfile(member)
                    if extracted is None:
                        contents[member.name] = ""
                    else:
                        contents[member.name] = extracted.read().decode("utf-8", errors="ignore")
            return names, contents
    log("WARN", f"Unknown archive format for inspection: {path.name}")
    return [], {}

def scan_pth_text(member_name, text):
    findings = []
    allowed_for_file = SAFE_IMPORT_LINES.get(Path(member_name).name, set())
    for line_no, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line in allowed_for_file:
            continue
        if line.startswith("import "):
            findings.append(f"{member_name}:{line_no}: executable import in .pth -> {line}")
            continue
        if "/" in line or "\\" in line or line.startswith(".") or line.startswith("~") or line.startswith("$"):
            continue
        findings.append(f"{member_name}:{line_no}: suspicious non-path line in .pth -> {line}")
    return findings

def scan_entry_points_text(member_name, text):
    if ENTRY_POINT_RE.search(text):
        return [f"{member_name}: suspicious entry_points.txt content"]
    return []

old_packages = {package_signature(pkg) for pkg in load_lock(old_lock_arg)}
new_packages = load_lock(new_lock_arg)
packages_to_inspect = [pkg for pkg in new_packages if package_signature(pkg) not in old_packages]

if not packages_to_inspect:
    log("INFO", "No new or changed locked artifacts to inspect before install")
    sys.exit(0)

bad = False

for pkg in packages_to_inspect:
    pkg_name = normalize_name(pkg.get("name"))
    version = pkg.get("version", "?")
    source_summary = summarize_source(pkg.get("source"))
    log("INFO", f"Pre-install inspect: {pkg_name}=={version} from {source_summary}")

    artifacts = collect_artifacts(pkg)
    if not artifacts:
        log("INFO", f"{pkg_name}=={version}: no wheel/sdist artifacts listed in lockfile")
        continue

    for kind, artifact in artifacts:
        location = artifact_location(artifact) or "unknown"
        filename = artifact_filename(kind, artifact)
        log("INFO", f"Inspecting {kind}: {filename}")
        log("INFO", f"  origin: {location}")

        artifact_path = fetch_artifact(pkg_name, kind, artifact)
        names, contents = list_archive_members(artifact_path)

        log("INFO", f"  archive members: {len(names)}")
        for member_name in names[:20]:
            log("INFO", f"    member: {member_name}")
        if len(names) > 20:
            log("INFO", f"    ... {len(names) - 20} more")

        for member_name in names:
            lowered = member_name.lower()
            if lowered.endswith("/sitecustomize.py") or lowered == "sitecustomize.py":
                log("ALERT", f"Startup hook in archive: {member_name}")
                bad = True
            elif lowered.endswith("/usercustomize.py") or lowered == "usercustomize.py":
                log("ALERT", f"Startup hook in archive: {member_name}")
                bad = True
            elif SUSPICIOUS_NAME_RE.search(lowered):
                if strict_mode:
                    log("ALERT", f"Suspicious filename in archive: {member_name}")
                    bad = True
                else:
                    log("WARN", f"Suspicious filename in archive: {member_name}")

        for member_name, text in contents.items():
            if member_name.endswith(".pth"):
                for finding in scan_pth_text(member_name, text):
                    log("ALERT", finding)
                    bad = True
            if member_name.endswith("entry_points.txt"):
                findings = scan_entry_points_text(member_name, text)
                for finding in findings:
                    if strict_mode:
                        log("ALERT", finding)
                        bad = True
                    else:
                        log("WARN", finding)

if bad:
    sys.exit(1)
PY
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
  if ! scan_suspicious_names "$venv_path"; then
    bad=1
  fi

  info "Scanning entry points"
  if ! scan_entry_points "$venv_path"; then
    bad=1
  fi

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
  local lockfile="$1"

  if ! command -v osv-scanner >/dev/null 2>&1; then
    warn "osv-scanner not found, skipping"
    return 0
  fi

  [[ -f "$lockfile" ]] || fail "Lockfile not found for osv-scanner: $lockfile"

  info "Running osv-scanner on lockfile"
  if ! osv-scanner scan source \
    --experimental-no-default-plugins \
    --experimental-plugins lockfile \
    -L "$lockfile"; then
    fail "osv-scanner found known vulnerabilities or failed"
  fi
}

main() {
  require_cmd uv
  require_cmd python3
  require_cmd rsync
  require_python_311_plus
  ensure_project_context

  if [[ "$STRICT_MODE" -eq 1 ]]; then
    info "Strict mode enabled: suspicious filenames and entry points are fatal"
  else
    info "Default mode enabled: suspicious filenames and entry points warn only"
  fi

  info "Mirroring project into $TMP_PROJECT_DIR"
  mirror_project
  snapshot_base_lockfile

  cd "$TMP_PROJECT_DIR"

  info "Resolving package(s) in mirrored project with uv add --no-sync"
  uv add --no-sync "${PKGS[@]}"

  info "Inspecting locked wheel/sdist artifacts before install"
  if ! inspect_locked_artifacts "$TMP_BASE_LOCK" "$TMP_PROJECT_DIR/uv.lock" "$TMP_ARTIFACT_DIR"; then
    fail "Suspicious or unreadable package artifacts detected before install"
  fi

  info "Installing mirrored environment with uv sync"
  uv sync

  if ! scan_venv ".venv"; then
    fail "Suspicious files detected in temp environment"
  fi

  run_pip_audit ".venv"
  run_osv_scanner "$TMP_PROJECT_DIR/uv.lock"

  ok "Temp scan passed"

  cd "$PROJECT_DIR"

  apply_verified_resolution

  ok "Done"
}

main
