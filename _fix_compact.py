import os, subprocess, time, sys
from pathlib import Path
base=Path(r"C:\Users\sriha.ranimwk\Desktop\crounus-html")
wasm2wat=r"C:\msys64\ucrt64\bin\wasm2wat.exe"
wat2wasm=r"C:\Users\sriha.ranimwk\Desktop\crounus-html\_wabt37\wabt-1.0.37\bin\wat2wasm.exe"
out_dir=base/"wasm-extracted"
names=sorted([l.strip() for l in open(out_dir/"WASM-FILES.txt") if l.strip()])
progress=base/"_repack_progress.txt"
done=set()
if progress.exists():
    done=set(progress.read_text().splitlines())
def run(cmd):
    for attempt in range(4):
        r=subprocess.run(cmd, capture_output=True)
        if r.returncode in (3221225794,-1073741810,3221225477,-1073741819) and attempt<3:
            time.sleep(1); continue
        return r
    return r
ok=bad=skip=0
for i,name in enumerate(names,1):
    if name in done:
        skip+=1; continue
    src=out_dir/name
    wat=out_dir/(name+'.wat.tmp')
    fixed=out_dir/(name+'.fixed.tmp')
    r=run([wasm2wat,'--enable-all',str(src),'-o',str(wat)])
    if r.returncode!=0:
        bad+=1
        if bad<10: print('disasm fail',name,flush=True)
        try: wat.unlink(missing_ok=True)
        except: pass
        continue
    r=run([wat2wasm,'--enable-all','--enable-threads','--enable-exceptions','--enable-function-references','--enable-tail-call','--enable-memory64','--enable-multi-memory','--enable-extended-const','--enable-relaxed-simd','--enable-annotations','--enable-code-metadata','--enable-gc','--enable-custom-page-sizes',str(wat),'-o',str(fixed)])
    try: wat.unlink(missing_ok=True)
    except: pass
    if r.returncode!=0:
        bad+=1
        if bad<10: print('asm fail',name, (r.stderr or b'')[:120],flush=True)
        try: fixed.unlink(missing_ok=True)
        except: pass
        continue
    os.replace(str(fixed), str(src))
    ok+=1
    with open(progress,'a') as f: f.write(name+'\n')
    if ok%100==0: print('progress',i,'ok',ok,'bad',bad,'skip',skip,flush=True)
print('DONE ok',ok,'bad',bad,'skip',skip,'total',len(names),flush=True)
