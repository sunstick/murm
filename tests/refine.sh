#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export MURM_HOME="$work"
refine() { bash bench/run.sh refine "$@"; }
wav="$work/recordings/2026-12-12/1.wav"
mkdir -p "$(dirname "$wav")"
say -v Tingting --file-format=WAVE --data-format=LEI16@16000 -o "$wav" '写成一个 design 文档。'
sqlite3 "$work/murm.db" <<SQL
CREATE TABLE history(id INTEGER, created_at REAL, audio_path TEXT, audio_status TEXT,
duration_s REAL, failure_stage TEXT, raw_text TEXT, pre_snippet_text TEXT, clean_text TEXT,
mode TEXT, style TEXT, context TEXT, dictionary_json TEXT);
INSERT INTO history VALUES(1,unixepoch(),'$wav','Saved',2,NULL,'第三文档','第三文档','第三文档','clean','default','','[]');
INSERT INTO history VALUES(2,unixepoch(),NULL,'Expired',3,NULL,'test','test','test','clean','default','','[]');
SQL
refine preview | grep 'Total 2, available 1'
refine list > "$work/list"
if grep -q '第三' "$work/list"; then exit 1; fi
refine show 1 | grep '第三'
echo '{"reviewer":"fixture","silver_expected":"写成一个 design 文档","asr":"design","llm":null,"terms":["design"],"confidence":"high"}' > "$work/review"
if refine archive 2 "$work/review" 2>/dev/null; then exit 1; fi
refine archive 1 "$work/review"
refine archive 1 "$work/review" | grep 'Already archived'
sed -i '' 's/fixture/revised/' "$work/review"
refine archive 1 "$work/review"
grep -q '"reviews":' "$work/mistakes.jsonl"
test "$(wc -l < "$work/mistakes.jsonl")" -eq 1
cmp "$wav" "$work"/mistakes/audio/*.wav
rm "$wav"
if [[ "$*" == "--models" ]]; then
  gguf="$HOME/.murm/models/gguf/gemma-4-E4B-it-Q4_K_M.gguf"
  if [ ! -f "$gguf" ]; then
    gguf="$HOME/.murm/models/gguf/Qwen3-4B-Instruct-2507-Q4_K_M.gguf"
  fi
  for mode in asr llm e2e; do
    refine replay "$mode" --id 1 --gguf "$gguf" | tee "$work/report"
    grep -q 'Compared 1, skipped 0' "$work/report"
  done
fi
echo corrupt >> "$work"/mistakes/audio/*.wav
refine replay asr | grep 'Compared 0, skipped 1'
