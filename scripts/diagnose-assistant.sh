#!/usr/bin/env bash
# Vireo assistant diagnostic — run on the affected Mac (Matt's wife's).
# Read-only: it only reads Vireo's own data + queries notmuch. Nothing is modified.
# Goal: disambiguate the "all Error / no badges / some summaries" report by
# comparing the THREE stores that should agree on a message's identity + verdict.

set -uo pipefail
SUP="$HOME/Library/Application Support/Vireo"
VERDICTS="$SUP/llm-verdicts.json"
CALLS="$SUP/llm-calls.jsonl"
CONFIG="$SUP/config.json"
NM_CONFIG="$SUP/notmuch-config"
# Use the system notmuch if present, else the copy bundled inside Vireo.app —
# the affected Mac almost certainly only has the bundled one.
NM_BIN="$(command -v notmuch || echo /Applications/Vireo.app/Contents/Helpers/notmuch)"
NOTMUCH() { NOTMUCH_CONFIG="$NM_CONFIG" "$NM_BIN" "$@"; }

echo "=================================================================="
echo "VIREO ASSISTANT DIAGNOSTIC   ($(date))"
echo "support dir: $SUP"
echo "=================================================================="

echo
echo "----- [1] Assistant settings (config.json) -----------------------"
if [[ -f "$CONFIG" ]]; then
  python3 - "$CONFIG" <<'PY'
import json,sys
c=json.load(open(sys.argv[1]))
llm=c.get("llm",{}) or {}
for k in ("enabled","backend","baseURL","model","summaryModel","spamDetection","summaries","mode"):
    print(f"  llm.{k:14} = {llm.get(k)}")
PY
else
  echo "  (no config.json)"
fi
# List-preview mode lives in the standard defaults domain, not config.json.
echo "  pmListPreview (Appearance) = $(defaults read com.mattblum.Vireo pmListPreview 2>/dev/null || echo '<unset → summary>')"

echo
echo "----- [2] Verdict store: key shape + verdict tally ---------------"
if [[ -f "$VERDICTS" ]]; then
  python3 - "$VERDICTS" <<'PY'
import json,sys,collections
d=json.load(open(sys.argv[1]))
# LLMActivityLog.persist() encodes byMessage AS the top-level dict — there is
# no "byMessage" wrapper key. (An earlier version of this script looked for
# one and reported every store as empty.)
bm=d if not isinstance(d,dict) or "byMessage" not in d else d["byMessage"]
print(f"  byMessage entries: {len(bm)}")
verd=collections.Counter(v.get("verdict") for v in bm.values())
print(f"  verdict tally:     {dict(verd)}")
sha1=sum(1 for k in bm if k.startswith('notmuch-sha1-'))
print(f"  keys that are sha1-fallback ids: {sha1} / {len(bm)}")
withsum=sum(1 for v in bm.values() if v.get('summary'))
print(f"  entries carrying a summary:      {withsum}")
print("  --- 8 sample keys ---")
for k in list(bm)[:8]:
    v=bm[k]
    print(f"    {v.get('verdict'):8} sum={'Y' if v.get('summary') else 'n'}  {k[:80]}")
PY
else
  echo "  (no llm-verdicts.json — store never written!)"
fi

echo
echo "----- [3] notmuch canonical ids for recent inbox ----------------"
echo "  (bare canonical ids — the 'id:' text-format prefix is stripped, since"
echo "   Vireo stores the JSON-format bare id)"
NOTMUCH() { NOTMUCH_CONFIG="$NM_CONFIG" notmuch "$@" 2>/dev/null; }
NOTMUCH search --output=messages --limit=8 --sort=newest-first tag:inbox \
  | sed -e 's/^id://' -e 's/^/    /' || echo "    (notmuch query failed)"

echo
echo "----- [4] KEY CROSS-CHECK: does the verdict store contain the ----"
echo "-----     notmuch ids the list looks up?  (the crux) ------------"
python3 - "$VERDICTS" <<PY
import json,subprocess,os,sys
env=dict(os.environ, NOTMUCH_CONFIG="$NM_CONFIG")
try:
    raw=subprocess.check_output(["$NM_BIN","search","--output=messages",
        "--limit=15","--sort=newest-first","tag:inbox"],env=env,text=True).split()
    # text format prefixes "id:"; Vireo stores the bare id (JSON format). Strip it.
    ids=[i[3:] if i.startswith("id:") else i for i in raw]
except Exception as e:
    print("  notmuch failed:",e); sys.exit(0)
try:
    d=json.load(open("$VERDICTS"))
    bm=d if "byMessage" not in d else d["byMessage"]   # store IS the top-level dict
except Exception:
    bm={}
hit=miss=0
for i in ids:
    e=bm.get(i)
    tag="HIT  "+e.get("verdict","?") if e else "MISS (no entry under this id)"
    print(f"    {tag:36} {i[:70]}")
    hit+= bool(e); miss+= (not e)
print(f"\n  => {hit} of {len(ids)} recent inbox ids resolve in the verdict store; {miss} miss.")
print("     Many MISSES = the divergence is real: verdicts are filed under a")
print("     different id than the row reads. That is the no-badge cause.")
PY

echo
echo "----- [5] Raw LLM responses (last 5 calls) — did they PARSE? -----"
echo "  (Logs tab reads this file; shows the model DID answer)"
if [[ -f "$CALLS" ]]; then
  tail -5 "$CALLS" | python3 - <<'PY'
import json,sys,re
def firstobj(s):
    a=s.find('{'); b=s.rfind('}')
    if a<0 or b<0 or a>=b: return None
    try: return json.loads(s[a:b+1])
    except Exception: return None
for ln in sys.stdin:
    ln=ln.strip()
    if not ln: continue
    try: e=json.loads(ln)
    except Exception: continue
    resp=e.get("response","")
    parsed=firstobj(resp) if isinstance(resp,str) else None
    spam_key = parsed and any(k in parsed for k in ("spam","is_spam","isSpam"))
    print(f"  verdict_logged={e.get('verdict'):7} latency={e.get('latencyMs')}ms  "
          f"parses={'Y' if parsed else 'N'}  has_spam_key={'Y' if spam_key else 'n'}")
    print(f"    subject: {str(e.get('subject'))[:70]}")
    print(f"    raw response (first 240): {resp[:240]!r}")
    print()
PY
else
  echo "  (no llm-calls.jsonl)"
fi

echo "=================================================================="
echo "WHAT THE OUTPUT MEANS"
echo "  [4] many MISS  -> id-keying divergence (verdicts vanish from rows)"
echo "  [5] parses=N   -> Ollama output isn't conforming -> genuine 'error'"
echo "  [1] summaries/spamDetection tell us which passes even run"
echo "  Send sections [1][2][4][5] back to decide the exact fix + test."
echo "=================================================================="
