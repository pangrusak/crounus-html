# AGENTS.md

## What this repo is
- Small patcher toolkit for an external Cronus/Crouns HTML+PAK bundle; **not** the game/app source. (`readme.txt`)
- Expects target artifacts (`index.html`, `cronus.pak`) alongside these scripts when run.

## Key files
- `build-offline-nothreads.sh`: main Bash+embedded-Python workflow (extract/patch/repack WASM inside the PAK and update index JSON).
- `patch_loader.py`: patches an on-disk `cronus_boot.js` and/or `index.html` for a single-threaded/no-threads runtime shim.
- `readme.txt`: only user-facing usage notes; trust scripts over it when they disagree.

## Commands (from `readme.txt` / script usage)
```bash
sudo apt install wabt nodejs npm python3-brotli
chmod +x build-offline-nothreads.sh
./build-offline-nothreads.sh nothreads        # extract -> force best-effort de-thread -> pack
python3 patch_loader.py                        # patch index.html/cronus_boot.js in cwd (creates .bak)
```
Script modes (`build-offline-nothreads.sh <mode> [index.html] [cronus.pak] [output-folder]`):
- `extract` — decode all indexed `.wasm` entries to `wasm-extracted/` (also writes `WASM-FILES.txt`).
- `autopatch` — conservative wasm2wat/wat2wasm round-trip for modules with no detected thread primitives; writes `wasm-autopatch-report.txt`.
- `force` / `nothreads` / `force-all` — best-effort atomic/thread downgrades via WAT rewrite, then auto-packs; writes `wasm-force-report.txt` and `*.threaded-backup`.
- `build` / `pack` — repack changed extracted WASM into `cronus.pak.new` and `index.html.new` (originals untouched).

## Important behavior / gotchas
- `pack` only rewrites changed WASM payloads (recompressed as Brotli flag 1); unchanged entries keep original bytes. It verifies indexed WASM records after build.
- PAK/index SHA-256 version prefix must match; mixed builds fail early with a mismatch error.
- Cronus compression flag 2 (dictionary Brotli) requires Node.js + the embedded `cronus-decoder` in `index.html` and the `cold/dictionary` index entry.
- `force` mode is unsafe/best-effort: it removes shared-memory markers, downgrades atomic load/store/fence/wait/notify patterns it understands, but skips modules with unsupported atomic RMW/cmpxchg or pthread runtime symbols. Successful compile != correct runtime.
- `patch_loader.py` does in-place text/regex patching and creates `.bak` backups; it assumes specific memory sizes/symbol names (`20480/65536`, `cronus_boot.wasm`). Review before running on a new build.
- `readme.txt` mentions `python3 build_loader.py`; no `build_loader.py` exists in this repo (do not assume it is present).

## Verification
- No automated tests/lint/typecheck configured. For script changes, sanity-check with `bash -n build-offline-nothreads.sh` and `python3 -m py_compile patch_loader.py` (and run against a matching real `index.html`+`cronus.pak` when available).
