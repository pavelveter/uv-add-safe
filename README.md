# uv-add-safe

`uv-add-safe.sh` is a small wrapper around `uv add` for safer dependency installation in Python projects.

Instead of adding a package directly to the current project, the script first:

1. creates a temporary copy of the project,
2. resolves the requested package there,
3. inspects locked wheel/sdist artifacts before installation,
4. installs the resolved environment in the mirror,
5. scans the generated virtual environment for suspicious startup behavior and known vulnerabilities,
6. applies the verified `pyproject.toml` and `uv.lock` back to the real project only if the temporary check passes.

## Why

This is useful when you want a quick guardrail before introducing a new dependency into a `uv`-managed project.

The script is aimed at catching a few practical risk categories:

- artifact origin and distribution type (`wheel` vs `sdist`) before install,
- suspicious files already present inside locked archives,
- suspicious executable lines in `.pth` files,
- `sitecustomize.py` and `usercustomize.py` startup hooks,
- suspicious filenames associated with bootstrap or persistence behavior,
- suspicious entry points,
- narrow top-level Python payload patterns,
- known vulnerabilities via `pip-audit` and lockfile-based `osv-scanner` checks when available.

## Requirements

- `uv`
- `python3` 3.11+
- `rsync`

Optional but recommended:

- `pip-audit`
- `osv-scanner`

The script must be run from a `uv` project directory containing `pyproject.toml`.

## Usage

```bash
./uv-add-safe.sh [--strict] <package> [package2 ...]
```

Examples:

```bash
./uv-add-safe.sh requests
./uv-add-safe.sh fastapi uvicorn
./uv-add-safe.sh "httpx>=0.28"
./uv-add-safe.sh --strict requests
```

Help:

```bash
./uv-add-safe.sh --help
```

Modes:

- default: suspicious filenames and entry points produce warnings, but do not fail the run on their own.
- `--strict`: suspicious filenames and entry points are treated as fatal and stop before the real `uv add`.

## How It Works

1. Mirrors the current project into a temporary directory.
2. Runs `uv add --no-sync` there to update metadata without touching the real project.
3. Diffs the updated `uv.lock` against the previous lockfile and inspects new or changed wheel/sdist artifacts before install.
4. Reports where each artifact came from, whether it is a `wheel` or `sdist`, and scans archive members for `.pth`, `sitecustomize.py`, `usercustomize.py`, suspicious filenames, and suspicious entry points.
5. Runs `uv sync` in the mirrored project to build a temporary `.venv`.
6. Scans the installed environment for suspicious files and startup execution paths.
7. Runs vulnerability scanners if they are installed, including `osv-scanner` against the mirrored `uv.lock`.
8. Copies the verified `pyproject.toml` and `uv.lock` back to the real project and runs `uv sync --locked`.

## Behavior Notes

- If a required command is missing, the script exits with an error.
- Python 3.11+ is required because pre-install artifact inspection uses `tomllib`.
- If `pip-audit` or `osv-scanner` are not installed, the script prints a warning and continues.
- Pre-install artifact inspection downloads and inspects the locked archives for new or changed packages before `uv sync`.
- The real project is updated from the verified mirrored `pyproject.toml` and `uv.lock`, then synced with `uv sync --locked` to avoid a second independent resolve.
- If applying the verified lockfile to the real project fails, the script restores the original `pyproject.toml`, `uv.lock`, and `.venv`.
- If an artifact cannot be downloaded or inspected during pre-install checks, the script fails closed.
- In default mode, suspicious filenames and entry points are warnings; executable `.pth`, startup hooks, top-level payload patterns, and vulnerability findings remain fatal.
- In `--strict` mode, suspicious filenames and entry points are also fatal.
- If fatal findings or known vulnerabilities are found, the real project is not modified.
- Temporary files are cleaned up automatically on exit.

## Example Output

```text
[INFO] Mirroring project into /tmp/uv-add-safe.xxxxxx/project
[INFO] Resolving package(s) in mirrored project with uv add --no-sync
[INFO] Inspecting locked wheel/sdist artifacts before install
[INFO] Pre-install inspect: requests==2.32.3 from registry (https://pypi.org/simple)
[INFO] Installing mirrored environment with uv sync
[INFO] Scanning .pth files
[INFO] Scanning startup hooks
[INFO] Running pip-audit
[OK] Temp scan passed
[INFO] Applying verified pyproject.toml and uv.lock to real project
[INFO] Syncing real project with verified lockfile
[OK] Done
```

## Repository Contents

```text
.
├── .gitignore
├── README.md
├── tests/
│   └── test_regressions.py
└── uv-add-safe.sh
```

## License

Licensed under the `WTFPL`:
`DO WHAT THE FUCK YOU WANT TO PUBLIC LICENSE`, Version 2.

See [LICENSE](LICENSE).
