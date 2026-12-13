#!/bin/bash
cd /c/Users/sriha.ranimwk/Desktop/crounus-html
curl -s --max-time 30 https://api.github.com/repos/WebAssembly/wabt/releases -o gh.json
echo "=== tags ==="
grep -o '"tag_name": *"[^"]*"' gh.json
echo "=== download urls ==="
grep -o 'https://[^"]*download[^"]*' gh.json | head -50
curl -s --max-time 30 https://pypi.org/pypi/wabt/json -o pypi.json
echo "=== pypi versions ==="
grep -o '"version": *"[^"]*"' pypi.json | head -20
