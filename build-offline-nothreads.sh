#!/usr/bin/env bash
set -Eeuo pipefail

# Cronus offline WASM extraction/repack helper.
# Keep this script beside index.html and cronus.pak.
# Requirements: Python 3, Python brotli, and Node.js for flag-2 entries.
# Conservative automatic WASM -> WAT -> WASM pass.
# Threaded modules are detected and skipped rather than dangerously rewritten.

MODE="${1:-}"
# Friendly aliases.
[[ "$MODE" == "build" ]] && MODE="pack"
# One-command workflow: extract every indexed WASM, attempt safe best-effort
# de-threading, then automatically create the replacement PAK and index.
[[ "$MODE" == "nothreads" || "$MODE" == "force-all" ]] && MODE="force"
INDEX="${2:-index.html}"
PAK="${3:-cronus.pak}"
OUT="${4:-wasm-extracted}"

usage() {
  cat <<'EOF'
Usage:
  ./build-offline.sh extract [index.html] [cronus.pak] [output-folder]
  ./build-offline.sh build   [index.html] [cronus.pak] [output-folder]
  ./build-offline.sh pack    [index.html] [cronus.pak] [output-folder]
  ./build-offline.sh autopatch [index.html] [cronus.pak] [output-folder]
  ./build-offline.sh force     [index.html] [cronus.pak] [output-folder]
  ./build-offline.sh nothreads [index.html] [cronus.pak] [output-folder]

Examples:
  ./build-offline.sh extract
  ./build-offline.sh build
  ./build-offline.sh extract index_nothreads.html cronus.pak my-wasm
  ./build-offline.sh build index_nothreads.html cronus.pak my-wasm

"extract" writes every .wasm entry into the output folder, preserving
its path from the PAK index.

"autopatch" conservatively round-trips modules with no detected thread features.

"force" attempts a best-effort WAT rewrite: it removes shared-memory markers,
converts atomic loads/stores to ordinary loads/stores, removes atomic fences,
and replaces wait/notify with non-blocking stubs. Atomic read-modify-write
operations and pthread runtime dependencies are not safely translatable by
this generic rewrite; affected modules are left unchanged and reported.
The force pass can change synchronization behavior and may break the client.

"nothreads" (or "force-all") performs force + pack in one command.

"build" (or "pack") reads the extracted files back, replaces changed WASM entries, and creates:
  cronus.pak.new
  index.html.new

Back up your original files before replacing them.
EOF
}

if [[ "$MODE" != "extract" && "$MODE" != "pack" && "$MODE" != "autopatch" && "$MODE" != "force" ]]; then
  usage
  exit 2
fi

if [[ ! -f "$INDEX" ]]; then
  echo "ERROR: index file not found: $INDEX" >&2
  exit 1
fi
if [[ ! -f "$PAK" ]]; then
  echo "ERROR: PAK file not found: $PAK" >&2
  exit 1
fi

python3 - "$MODE" "$INDEX" "$PAK" "$OUT" "$0" <<'PY'
import sys, re, json, hashlib, struct, base64, tempfile, subprocess, shutil
from pathlib import Path

mode, index_name, pak_name, out_name, script_name = sys.argv[1:]
index_path = Path(index_name)
pak_path = Path(pak_name)
out_dir = Path(out_name)

try:
    import brotli
except ImportError:
    raise SystemExit(
        "Missing Python Brotli module.\n"
        "Install it with: python3 -m pip install --user brotli\n"
        "On Debian/Ubuntu you can also try: sudo apt install python3-brotli"
    )

html = index_path.read_text(encoding="utf-8")
pak = pak_path.read_bytes()

def get_script_json(source, element_id):
    pattern = (
        r'(<script\b(?=[^>]*\bid=["\']' + re.escape(element_id) +
        r'["\'])[^>]*>)(.*?)(</script\s*>)'
    )
    m = re.search(pattern, source, re.S | re.I)
    if not m:
        raise SystemExit(f"Could not find <script id='{element_id}'> in {index_path}")
    try:
        data = json.loads(m.group(2))
    except Exception as e:
        raise SystemExit(f"Invalid JSON inside script id='{element_id}': {e}")
    return m, data

index_match, file_index = get_script_json(html, "cronus-index")
package_match, layout = get_script_json(html, "cronus-package")

if not isinstance(file_index, dict):
    raise SystemExit("The Cronus file index is not a JSON object.")
if "groups" not in layout:
    raise SystemExit("The Cronus package layout has no groups section.")

# Cronus stores the first 16 hex characters of the PAK SHA-256 in the
# package metadata. Check this before trying to decompress anything; using
# an index.html from another build commonly produces a misleading Brotli error.
expected_version = layout.get("version")
actual_version = hashlib.sha256(pak).hexdigest()[:16]
if isinstance(expected_version, str) and re.fullmatch(r"[0-9a-fA-F]{16}", expected_version):
    if actual_version.lower() != expected_version.lower():
        raise SystemExit(
            "PAK/index mismatch detected before extraction.\n"
            f"  index.html expects PAK version: {expected_version}\n"
            f"  supplied PAK version:          {actual_version}\n"
            f"  supplied PAK size:             {len(pak):,} bytes\n"
            "Use the cronus.pak that came with this exact index.html.\n"
            "Do not mix index.html / index_nothreads.html from one build with a PAK from another."
        )

group_layout = layout["groups"]
entries = {}
for name, value in file_index.items():
    if not isinstance(value, list) or len(value) < 5:
        continue
    group, offset, packed_len, compressed, raw_len = value[:5]
    if group not in group_layout:
        continue
    entries[name] = {
        "group": group,
        "offset": int(offset),
        "packed_len": int(packed_len),
        "compressed": int(compressed),
        "raw_len": int(raw_len),
    }

wasm_names = sorted(n for n in entries if n.lower().endswith(".wasm"))
if not wasm_names:
    raise SystemExit("No .wasm entries were found in the Cronus index.")

# Cronus compression flag 2 is Brotli with its custom cold/dictionary table.
# Decode it with the exact decoder WASM embedded in index.html.
flag2_names = [n for n in wasm_names if entries[n]["compressed"] == 2]
flag2_cache = {}
if flag2_names:
    node = shutil.which("node")
    if not node:
        raise SystemExit("Cronus has dictionary-compressed WASM (flag 2). Install Node.js and retry.")
    decoder_match = re.search(
        r'<script\b(?=[^>]*\bid=["\']cronus-decoder["\'])[^>]*>(.*?)</script\s*>',
        html, re.S | re.I
    )
    if not decoder_match:
        raise SystemExit("Could not find embedded script id='cronus-decoder' in the index HTML.")
    try:
        decoder_bytes = base64.b64decode(decoder_match.group(1).strip())
    except Exception as exc:
        raise SystemExit(f"Could not decode embedded Cronus decoder: {exc}")
    if "cold/dictionary" not in entries:
        raise SystemExit("Flag-2 entries exist but cold/dictionary is missing from the index.")
    de = entries["cold/dictionary"]
    db, ds = group_layout[de["group"]]
    db, ds = int(db), int(ds)
    if de["offset"] + de["packed_len"] > ds:
        raise SystemExit("cold/dictionary points outside its package group.")
    dictionary_packed = pak[db + de["offset"]:db + de["offset"] + de["packed_len"]]
    if de["compressed"] == 0:
        dictionary_bytes = dictionary_packed
    elif de["compressed"] == 1:
        try:
            dictionary_bytes = brotli.decompress(dictionary_packed)
        except Exception as exc:
            raise SystemExit(
                "Brotli failed while decoding cold/dictionary.\n"
                f"  PAK/index version check: passed ({actual_version})\n"
                f"  group: {de['group']}\n"
                f"  absolute byte offset: {db + de['offset']:,}\n"
                f"  compressed length: {de['packed_len']:,}\n"
                f"  expected decoded length: {de['raw_len']:,}\n"
                f"  first 16 bytes: {dictionary_packed[:16].hex()}\n"
                f"  Brotli error: {exc}\n"
                "The PAK may be truncated/corrupted, or this Cronus build may use a different dictionary format."
            )
    else:
        raise SystemExit("Unsupported compression format for cold/dictionary.")
    if len(dictionary_bytes) != de["raw_len"]:
        raise SystemExit("cold/dictionary decoded size does not match the index.")

def _find_wabt(name):
    import os, shutil
    for pth in [r"C:\msys64\ucrt64\bin" + "\\" + name + ".exe", r"C:\msys64\mingw64\bin" + "\\" + name + ".exe"]:
        if os.path.isfile(pth):
            return pth
    for cand in [shutil.which(name + ".exe"), shutil.which(name)]:
        if cand and os.path.isfile(cand) and not str(cand).lower().endswith((".cmd", ".bat")):
            return cand
    for cand in [shutil.which(name + ".exe"), shutil.which(name)]:
        if cand and os.path.isfile(cand):
            return cand
    return shutil.which(name)

def _run_cmd(cmd, **kw):
    import os, time, subprocess
    last = None
    for attempt in range(3):
        try:
            if os.name == "nt" and cmd and str(cmd[0]).lower().endswith((".cmd", ".bat")):
                r = subprocess.run(cmd, shell=True, **kw)
            else:
                r = subprocess.run(cmd, **kw)
        except Exception as e:
            last = e
            time.sleep(0.5)
            continue
        if r.returncode in (3221225794, -1073741810) and attempt < 2:
            time.sleep(0.5)
            continue
        return r
    if last:
        raise last
    return r

    def _find_wabt(name):
        import os
        # Prefer native .exe (MSYS2/standalone) over npm .cmd shims; .cmd + shell/list is flaky on Windows Python.
        for pth in [r"C:\msys64\ucrt64\bin" + "\\" + name + ".exe", r"C:\msys64\mingw64\bin" + "\\" + name + ".exe"]:
            if os.path.isfile(pth):
                return pth
        for cand in [shutil.which(name + ".exe"), shutil.which(name)]:
            if cand and os.path.isfile(cand) and not str(cand).lower().endswith((".cmd", ".bat")):
                return cand
        for cand in [shutil.which(name + ".exe"), shutil.which(name)]:
            if cand and os.path.isfile(cand):
                return cand
        return shutil.which(name)
    def _run_cmd(cmd, **kw):
        import os, time
        last = None
        for attempt in range(3):
            try:
                if os.name == "nt" and cmd and str(cmd[0]).lower().endswith((".cmd", ".bat")):
                    r = subprocess.run(cmd, shell=True, **kw)
                else:
                    r = subprocess.run(cmd, **kw)
            except Exception as e:
                last = e
                time.sleep(0.5)
                continue
            # 3221225794 (0xC0000006) = transient in-page/DLL init error on Windows
            if r.returncode in (3221225794, -1073741810) and attempt < 2:
                time.sleep(0.5)
                continue
            return r
        if last:
            raise last
        return r

    node_helper = r'''const fs = require('fs');
(async () => {
  const [decoderPath, dictPath, manifestPath] = process.argv.slice(2);
  const { instance } = await WebAssembly.instantiate(fs.readFileSync(decoderPath), {
    env: { emscripten_notify_memory_growth() {} }
  });
  const d = instance.exports;
  d._initialize();
  const dict = fs.readFileSync(dictPath);
  const dictPtr = d.dec_malloc(dict.length);
  if (!dictPtr) throw new Error('out of memory allocating Cronus dictionary');
  new Uint8Array(d.memory.buffer).set(dict, dictPtr);
  const jobs = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
  for (const job of jobs) {
    const src = fs.readFileSync(job.input);
    const state = d.dec_create();
    if (!state) throw new Error('out of memory creating decoder for ' + job.name);
    if (!d.dec_attach(state, dictPtr, dict.length)) {
      d.dec_destroy(state);
      throw new Error('Cronus dictionary rejected for ' + job.name);
    }
    const input = d.dec_malloc(65536), output = d.dec_malloc(65536), done = d.dec_malloc(8);
    if (!input || !output || !done) throw new Error('out of memory decoding ' + job.name);
    let pos = 0, slice = 0, used = 0, total = 0;
    const chunks = [];
    try {
      for (;;) {
        if (used === slice && pos < src.length) {
          slice = Math.min(65536, src.length - pos);
          new Uint8Array(d.memory.buffer).set(src.subarray(pos, pos + slice), input);
          pos += slice; used = 0;
        }
        const result = d.dec_run(state, input + used, slice - used, output, 65536, done);
        const values = new Uint32Array(d.memory.buffer, done, 2);
        const took = values[0], made = values[1];
        used += took;
        if (made) {
          chunks.push(Buffer.from(new Uint8Array(d.memory.buffer, output, made)));
          total += made;
          if (total > job.size) throw new Error('decoded data exceeds expected size for ' + job.name);
        }
        if (result === 1) break;
        if (result === 2 && used === slice && pos >= src.length)
          throw new Error('compressed data ended early for ' + job.name);
        if (result !== 2 && result !== 3)
          throw new Error('invalid decoder result ' + result + ' for ' + job.name);
      }
    } finally {
      d.dec_destroy(state); d.dec_free(input); d.dec_free(output); d.dec_free(done);
    }
    if (total !== job.size) throw new Error(job.name + ': decoded ' + total + ', expected ' + job.size);
    fs.writeFileSync(job.output, Buffer.concat(chunks));
  }
  d.dec_free(dictPtr);
})().catch(e => { console.error('Cronus flag-2 decoder:', e.message || e); process.exit(1); });
'''
    flag2_temp = tempfile.TemporaryDirectory(prefix="cronus-wasm-")
    td = Path(flag2_temp.name)
    decoder_path, dict_path = td / "decoder.wasm", td / "dictionary.bin"
    manifest_path, helper_path = td / "jobs.json", td / "decode.js"
    decoder_path.write_bytes(decoder_bytes)
    dict_path.write_bytes(dictionary_bytes)
    jobs = []
    for i, name in enumerate(flag2_names):
        e = entries[name]
        base = int(group_layout[e["group"]][0])
        inp, out = td / f"{i}.br", td / f"{i}.wasm"
        inp.write_bytes(pak[base + e["offset"]:base + e["offset"] + e["packed_len"]])
        jobs.append({"name": name, "input": str(inp), "output": str(out), "size": e["raw_len"]})
    manifest_path.write_text(json.dumps(jobs), encoding="utf-8")
    helper_path.write_text(node_helper, encoding="utf-8")
    run = _run_cmd([node, str(helper_path), str(decoder_path), str(dict_path), str(manifest_path)], text=True, capture_output=True, encoding="utf-8", errors="replace")
    if run.returncode:
        raise SystemExit(run.stderr.strip() or "Node.js failed to decode dictionary-compressed WASM.")
    for job in jobs:
        flag2_cache[job["name"]] = job["output"]

def group_bounds(group):
    base, size = group_layout[group]
    base, size = int(base), int(size)
    if base < 0 or size < 0 or base + size > len(pak):
        raise SystemExit(
            f"Invalid group bounds for {group}: base={base}, size={size}, "
            f"PAK size={len(pak)}"
        )
    return base, size

def get_packed_bytes(name):
    e = entries[name]
    base, size = group_bounds(e["group"])
    off, length = e["offset"], e["packed_len"]
    if off < 0 or length < 0 or off + length > size:
        raise SystemExit(f"Invalid entry range for {name}")
    start = base + off
    return pak[start:start + length]

def decode_entry(name, packed=None):
    e = entries[name]
    if packed is None:
        packed = get_packed_bytes(name)
    if e["compressed"] == 0:
        raw = packed
    elif e["compressed"] == 1:
        try:
            raw = brotli.decompress(packed)
        except Exception as exc:
            raise SystemExit(
                f"Brotli decompression failed for {name}: {exc}\n"
                f"This usually means the index.html and PAK do not belong to the same Cronus build, "
                f"or the PAK/group offset is wrong.\n"
                f"Entry metadata: group={e['group']}, offset={e['offset']}, "
                f"packed={e['packed_len']}, raw={e['raw_len']}, flag={e['compressed']}.\n"
                f"Check that you are using the matching index.html and cronus.pak from the same ZIP."
            )
    elif e["compressed"] == 2:
        raw = Path(flag2_cache[name]).read_bytes()
    else:
        raise SystemExit(
            f"Unsupported compression flag {e['compressed']} for {name}"
        )
    if len(raw) != e["raw_len"]:
        raise SystemExit(
            f"Size check failed for {name}: index says {e['raw_len']} bytes, "
            f"decoded {len(raw)}"
        )
    return raw

def safe_target(name):
    # Prevent absolute paths and ../ path traversal from the index.
    p = Path(name)
    if p.is_absolute() or ".." in p.parts:
        raise SystemExit(f"Unsafe filename in PAK index: {name}")
    return out_dir / p

if mode in ("extract", "autopatch", "force"):
    out_dir.mkdir(parents=True, exist_ok=True)
    count = 0
    for name in wasm_names:
        target = safe_target(name)
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(decode_entry(name))
        count += 1
        if count % 100 == 0:
            print(f"Extracted {count}/{len(wasm_names)} WASM files...")
    (out_dir / "WASM-FILES.txt").write_text(
        "\n".join(wasm_names) + "\n", encoding="utf-8"
    )
    print(f"\nDone. Extracted {count} WASM files to: {out_dir.resolve()}")
    if mode == "extract":
        print("Edit/replace the extracted .wasm files, then run: ./build-offline.sh build")
        raise SystemExit(0)

    # WABT provides wasm2wat and wat2wasm.

    if mode == "force":
        wasm2wat = _find_wabt("wasm2wat")
        wat2wasm = _find_wabt("wat2wasm")
        if not wasm2wat or not wat2wasm:
            raise SystemExit("WABT tools not found. Install them with: sudo apt install wabt")
        report = []
        converted_count = skipped_count = failed_count = 0
        wat_root = out_dir.parent / (out_dir.name + "-wat")
        for i, name in enumerate(wasm_names, 1):
            source = safe_target(name)
            wat_file = wat_root / (name + ".wat")
            rebuilt = source.with_name(source.name + ".force-rebuilt")
            backup = source.with_name(source.name + ".threaded-backup")
            wat_file.parent.mkdir(parents=True, exist_ok=True)
            probe = _run_cmd([wasm2wat, "--enable-all", str(source), "-o", str(wat_file)], text=True, capture_output=True, encoding="utf-8", errors="replace")
            if probe.returncode:
                failed_count += 1
                detail = (probe.stderr or probe.stdout).strip()
                report.append(f"FAILED\t{name}\trc={probe.returncode} cmd={wasm2wat} {detail[:120]}")
                continue

            wat = wat_file.read_text(encoding="utf-8", errors="replace")
            edits = []
            # A shared memory declaration can be changed to an ordinary memory
            # type, but this alone does not make code using atomics safe.
            wat, n_shared = re.subn(r"\bshared\b", "", wat)
            if n_shared:
                edits.append(f"removed {n_shared} shared marker(s)")

            # Atomic loads/stores have the same stack signature as ordinary
            # loads/stores. They lose atomicity, so this is an unsafe best effort.
            wat, n_load = re.subn(r"\b(i32|i64)\.atomic\.(load(?:8_u|8_s|16_u|16_s|32_u|32_s)?)(?=\s|$)", r"\1.\2", wat)
            wat, n_store = re.subn(r"\b(i32|i64)\.atomic\.(store(?:8|16|32)?)(?=\s|$)", r"\1.\2", wat)
            if n_load or n_store:
                edits.append(f"downgraded {n_load} atomic load(s), {n_store} atomic store(s)")

            # Fences have no result/operand stack effect; dropping them removes
            # ordering guarantees, but permits a best-effort single-thread build.
            wat, n_fence = re.subn(r"\batomic\.fence\b", "nop", wat)
            if n_fence:
                edits.append(f"replaced {n_fence} atomic fence(s) with nop")

            # Wait/notify are stubbed to avoid blocking in a single-thread runtime.
            # wait32/wait64 return 2 (timed out); notify returns 0 (woken count).
            wat, n_wait32 = re.subn(r"\bmemory\.atomic\.wait32\b", "drop drop drop i32.const 2", wat)
            wat, n_wait64 = re.subn(r"\bmemory\.atomic\.wait64\b", "drop drop drop i32.const 2", wat)
            wat, n_notify = re.subn(r"\bmemory\.atomic\.notify\b", "drop drop i32.const 0", wat)
            if n_wait32 or n_wait64 or n_notify:
                edits.append(f"stubbed wait32={n_wait32}, wait64={n_wait64}, notify={n_notify}")

            # RMW and cmpxchg need per-function temporary locals and carefully
            # preserved return values. Do not guess: leave these modules intact.
            unsupported = sorted(set(re.findall(
                r"\b(?:i32|i64)\.atomic\.(?:rmw\.[A-Za-z0-9_.]+|cmpxchg)\b|\bmemory\.atomic\.[A-Za-z0-9_.]+\b",
                wat
            )))
            remaining_atomic = bool(re.search(r"\batomic\.", wat))
            pthread_refs = sorted(set(re.findall(
                r"(?i)\b(?:__emscripten_thread[A-Za-z0-9_]*|emscripten_tls[A-Za-z0-9_]*|pthread_[A-Za-z0-9_]+)\b",
                wat
            )))
            if unsupported or remaining_atomic or pthread_refs:
                skipped_count += 1
                details = []
                if unsupported:
                    details.append("unsupported atomic ops: " + ", ".join(unsupported[:12]))
                if remaining_atomic and not unsupported:
                    details.append("remaining atomic instructions")
                if pthread_refs:
                    details.append("pthread/runtime symbols: " + ", ".join(pthread_refs[:8]))
                report.append(f"SKIPPED\t{name}\t" + "; ".join(details) + ("; attempted: " + ", ".join(edits) if edits else "; no supported edits found"))
                continue

            # Keep the modified WAT for inspection. Compile with all WABT
            # features enabled, then disassemble again and reject any result
            # that still declares shared memory or contains atomic operations.
            wat_file.write_text(wat, encoding="utf-8")
            compile_result = _run_cmd([wat2wasm, "--enable-all", str(wat_file), "-o", str(rebuilt)], text=True, capture_output=True, encoding="utf-8", errors="replace")
            if compile_result.returncode:
                failed_count += 1
                report.append(f"FAILED\t{name}\twat2wasm: {(compile_result.stderr or compile_result.stdout).strip()}")
                rebuilt.unlink(missing_ok=True)
                continue
            verify_wat = wat_file.with_name(wat_file.name + ".verify")
            verify = _run_cmd([wasm2wat, "--enable-all", str(rebuilt), "-o", str(verify_wat)], text=True, capture_output=True, encoding="utf-8", errors="replace")
            if verify.returncode:
                failed_count += 1
                report.append(f"FAILED\t{name}\tvalidation after forced rewrite")
                rebuilt.unlink(missing_ok=True)
                continue
            verified_text = verify_wat.read_text(encoding="utf-8", errors="replace")
            if re.search(r"\bshared\b|\batomic\.", verified_text):
                skipped_count += 1
                report.append(f"SKIPPED\t{name}\tcompiled module still has shared/atomic features")
                rebuilt.unlink(missing_ok=True)
                continue
            if not backup.exists():
                shutil.copy2(source, backup)
            rebuilt.replace(source)
            converted_count += 1
            report.append(f"FORCE-CONVERTED\t{name}\t" + (", ".join(edits) if edits else "round-tripped; no supported thread markers found"))
            if i % 100 == 0:
                print(f"Force-attempted {i}/{len(wasm_names)} WASM files...")

        report_path = Path("wasm-force-report.txt")
        report_path.write_text("\n".join(report) + "\n", encoding="utf-8")
        print(f"\nForce-attempt complete: {converted_count} converted, {skipped_count} skipped, {failed_count} failed.")
        print(f"Report: {report_path.resolve()}")
        print("Backups of replaced modules use the .threaded-backup suffix.")
        print("WARNING: forced downgrades remove atomicity; wait/notify are stubbed. A successful compile does not guarantee correct runtime behavior or remove JavaScript pthread/worker dependencies.")
        print("NOTE: No fake Worker or forced shared-to-unshared Memory shim is injected: those shortcuts commonly make Emscripten clients hang or fail. All indexed WASM entries are instead attempted and repacked.")
        if mode == "force":
            print("\n[auto-pack] Starting package rebuild with the converted files...")
            script_path = str(Path(script_name).resolve())
            rpk = subprocess.run(["bash", script_path, "pack", index_name, pak_name, out_name])
            if rpk.returncode != 0:
                # fallback: try with git bash explicitly on Windows
                gitbash = r"C:\Program Files\Gitinash.exe"
                if os.name == "nt" and os.path.exists(gitbash):
                    subprocess.run([gitbash, script_path, "pack", index_name, pak_name, out_name], check=True)
                else:
                    raise SystemExit(rpk.returncode)
            raise SystemExit(0)

    # Conservative autopatch: round-trip only modules with no detectable thread primitives.
    wasm2wat = _find_wabt("wasm2wat")
    wat2wasm = _find_wabt("wat2wasm")
    if not wasm2wat or not wat2wasm:
        raise SystemExit("WABT tools not found. Install them with: sudo apt install wabt")

    report = []
    safe_count = skipped_count = failed_count = 0
    wat_root = out_dir.parent / (out_dir.name + "-wat")
    for i, name in enumerate(wasm_names, 1):
        source = safe_target(name)
        wat_file = wat_root / (name + ".wat")
        rebuilt = source.with_name(source.name + ".rebuilt")
        wat_file.parent.mkdir(parents=True, exist_ok=True)
        probe = _run_cmd([wasm2wat, "--enable-all", str(source), "-o", str(wat_file)], text=True, capture_output=True, encoding="utf-8", errors="replace")
        if probe.returncode:
            failed_count += 1
            detail = (probe.stderr or probe.stdout).strip()
            report.append(f"FAILED	{name}	rc={probe.returncode} cmd={wasm2wat} {detail[:120]}")
            continue
        wat = wat_file.read_text(encoding="utf-8", errors="replace")
        reasons = []
        if re.search(r"\bshared\b", wat):
            reasons.append("shared memory")
        if re.search(r"\b(?:i32|i64|f32|f64|memory)\.atomic\b|\batomic\.", wat):
            reasons.append("atomic instructions")
        if re.search(r"(?i)pthread|__emscripten_thread|emscripten_tls|shared.?memory", wat):
            reasons.append("pthread/thread runtime symbol")
        if reasons:
            skipped_count += 1
            report.append(f"SKIPPED	{name}	" + ", ".join(reasons))
            continue
        compile_result = _run_cmd([wat2wasm, "--enable-all", str(wat_file), "-o", str(rebuilt)], text=True, capture_output=True, encoding="utf-8", errors="replace")
        if compile_result.returncode:
            failed_count += 1
            report.append(f"FAILED	{name}	wat2wasm: {(compile_result.stderr or compile_result.stdout).strip()}")
            continue
        # Validate that the generated module can be parsed again before replacing.
        verify = _run_cmd([wasm2wat, "--enable-all", str(rebuilt), "-o", str(wat_file) + ".verify"], text=True, capture_output=True, encoding="utf-8", errors="replace")
        if verify.returncode:
            failed_count += 1
            report.append(f"FAILED	{name}	validation after rebuild")
            rebuilt.unlink(missing_ok=True)
            continue
        rebuilt.replace(source)
        safe_count += 1
        report.append(f"ROUNDTRIPPED	{name}	no thread primitives detected")
        if i % 100 == 0:
            print(f"Checked {i}/{len(wasm_names)} WASM files...")

    report_path = Path("wasm-autopatch-report.txt")
    report_path.write_text("\n".join(report) + "\n", encoding="utf-8")
    print(f"\nAutomatic WAT pass complete: {safe_count} round-tripped, {skipped_count} skipped, {failed_count} failed.")
    print(f"Report: {report_path.resolve()}")
    print("NOTE: ROUNDTRIPPED means no common thread primitives were detected; it does not prove the full client is thread-free.")
    print("Run ./build-offline.sh build to package the extracted WASM files.")
    raise SystemExit(0)

# PACK MODE
if not out_dir.is_dir():
    raise SystemExit(f"WASM folder not found: {out_dir}. Run extract first.")

# Make replacement payloads. Unchanged files retain their original compressed
# bytes, avoiding needless recompression and preserving exact original content.
replacement = {}
changed = 0
for name in wasm_names:
    target = safe_target(name)
    if not target.is_file():
        raise SystemExit(f"Missing extracted WASM file: {target}")
    new_raw = target.read_bytes()
    old_raw = decode_entry(name)
    if new_raw == old_raw:
        replacement[name] = get_packed_bytes(name)
        continue
    packed = brotli.compress(new_raw, quality=9)
    replacement[name] = packed
    e = entries[name]
    e["packed_len"] = len(packed)
    e["raw_len"] = len(new_raw)
    e["compressed"] = 1
    changed += 1

if changed == 0:
    print("No WASM files changed; the output package will be identical.")

# Rebuild each package group in its original order. Gaps and trailing bytes
# are copied unchanged, while entry offsets are recalculated.
new_group_blobs = {}
new_group_layout = {}
for group, bounds in group_layout.items():
    base, old_size = int(bounds[0]), int(bounds[1])
    if base < 0 or old_size < 0 or base + old_size > len(pak):
        raise SystemExit(f"Invalid group bounds for {group}")
    group_entries = [
        (name, e) for name, e in entries.items() if e["group"] == group
    ]
    group_entries.sort(key=lambda item: (item[1]["offset"], item[0]))
    cursor = 0
    out = bytearray()
    for name, e in group_entries:
        old_off = int(e["offset"])
        old_len = int(file_index[name][2])
        if old_off < cursor:
            raise SystemExit(
                f"Overlapping index entries detected in group {group} near {name}"
            )
        # Preserve any bytes between indexed records.
        out.extend(pak[base + cursor:base + old_off])
        e["offset"] = len(out)
        if name in replacement:
            payload = replacement[name]
        else:
            payload = pak[base + old_off:base + old_off + old_len]
        out.extend(payload)
        cursor = old_off + old_len
    out.extend(pak[base + cursor:base + old_size])
    new_group_blobs[group] = bytes(out)
    new_group_layout[group] = [0, len(out)]

# Concatenate groups and recalculate their absolute bases.
new_pak = bytearray()
for group in group_layout:
    new_group_layout[group][0] = len(new_pak)
    new_pak.extend(new_group_blobs[group])

# Rebuild the JSON index arrays with the recalculated entry offsets and sizes.
for name, e in entries.items():
    file_index[name] = [
        e["group"], e["offset"], e["packed_len"],
        e["compressed"], e["raw_len"]
    ]

new_layout = dict(layout)
new_layout["size"] = len(new_pak)
new_layout["version"] = hashlib.sha256(new_pak).hexdigest()[:16]
new_layout["groups"] = new_group_layout

# Replace only the two JSON script contents, retaining the rest of the HTML.
html = html[:index_match.start(2)] + json.dumps(
    file_index, separators=(",", ":"), ensure_ascii=False
) + html[index_match.end(2):]

# Re-find the package tag because the index JSON replacement changes offsets.
package_match, _ = get_script_json(html, "cronus-package")
html = html[:package_match.start(2)] + json.dumps(
    new_layout, separators=(",", ":"), ensure_ascii=False
) + html[package_match.end(2):]

pak_out = pak_path.with_name(pak_path.name + ".new")
html_out = index_path.with_name(index_path.name + ".new")
pak_out.write_bytes(new_pak)
html_out.write_text(html, encoding="utf-8")

# Verify all indexed WASM records in the newly built package.
# Compression flag 2 is Cronus dictionary-Brotli. These entries are preserved
# byte-for-byte when unchanged; their decoded bytes were already validated
# during extraction by the embedded Cronus decoder above. Do not mistake their
# compressed payload for raw WASM during post-build verification.
for name in wasm_names:
    e = entries[name]
    base, size = new_group_layout[e["group"]]
    start = base + e["offset"]
    end = start + e["packed_len"]
    if start < base or end > base + size or end > len(new_pak):
        raise SystemExit(
            f"Post-build verification failed for {name}: payload range is outside its package group"
        )
    payload = new_pak[start:end]
    if e["compressed"] == 0:
        raw = payload
    elif e["compressed"] == 1:
        try:
            raw = brotli.decompress(payload)
        except Exception as exc:
            raise SystemExit(
                f"Post-build verification failed for {name}: Brotli decompression error: {exc}"
            )
    elif e["compressed"] == 2:
        # Changed entries are recompressed as flag 1 above. A remaining flag-2
        # entry must therefore be the original dictionary-compressed payload.
        original_payload = replacement.get(name)
        if original_payload is None or payload != original_payload:
            raise SystemExit(
                f"Post-build verification failed for {name}: dictionary-compressed payload changed unexpectedly"
            )
        if name not in flag2_cache:
            raise SystemExit(
                f"Post-build verification failed for {name}: decoded dictionary cache is unavailable"
            )
        raw = Path(flag2_cache[name]).read_bytes()
    else:
        raise SystemExit(
            f"Post-build verification failed for {name}: unsupported compression flag {e['compressed']}"
        )
    if len(raw) != e["raw_len"]:
        raise SystemExit(
            f"Post-build verification failed for {name}: decoded size {len(raw)} does not match index size {e['raw_len']}"
        )

print(f"\nDone. Changed {changed} of {len(wasm_names)} WASM files.")
print(f"New PAK:   {pak_out.resolve()} ({len(new_pak):,} bytes)")
print(f"New index: {html_out.resolve()}")
print(f"New package version: {new_layout['version']}")
print("\nAfter checking the new files, back up the originals and rename:")
print(f"  {pak_out.name} -> {pak_path.name}")
print(f"  {html_out.name} -> {index_path.name}")
PY
