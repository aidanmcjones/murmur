#!/usr/bin/env python3
"""Vocab-dense ASR boost eval (synthetic, macOS `say`).

  build  -> eval/data/vocab/{id}.wav + set.jsonl from eval/data/vocab/spec.json: sentences using the user's
            dictionary terms, spoken the way a person says them (e.g. "collab tree"); 2 voices per sentence.
  score  -> reads the JSONL from `Murmur --asr-boost-eval eval/data/vocab` and reports term accuracy
            (raw ASR and det-final = basicClean + Post.finalize with the dictionary), boost off vs on, WER, latency.

  python3 eval/vocab_eval.py build
  MURMUR_SUPPORT_DIR=<scratch copy> build/Murmur.app/Contents/MacOS/Murmur --asr-boost-eval eval/data/vocab > eval/out/x.jsonl
  python3 eval/vocab_eval.py score eval/out/x.jsonl

spec.json is git-ignored because it holds the user's own dictionary terms:
  {"spoken": {"<term as in dictionary.json>": "<how a person says it, fed to say>", ...},
   "sentences": ["... {<term>} ...", ...]}
"""
import json, os, re, statistics, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.environ.get("MURMUR_VOCAB_DATA") or os.path.join(HERE, "data", "vocab")
DICT = os.path.expanduser("~/Library/Application Support/Murmur/dictionary.json")

VOICES = ["Samantha", "Daniel", "Karen", "Moira", "Rishi", "Tessa", "Fred", "Reed (English (US))",
          "Flo (English (US))", "Eddy (English (UK))"]

SLOT = re.compile(r"\{([^}]+)\}")


def spec():
    return json.load(open(os.path.join(DATA, "spec.json")))


def build():
    sp = spec()
    spoken_of, sentences = sp["spoken"], sp["sentences"]
    terms = {e["phrase"] for e in json.load(open(DICT)) if not e.get("replacement")}
    missing = [t for t in spoken_of if t not in terms]
    if missing:
        print("not in dictionary (still used):", missing, file=sys.stderr)
    rows = []
    for i, s in enumerate(sentences):
        ref = SLOT.sub(lambda m: m.group(1), s)
        spoken = SLOT.sub(lambda m: spoken_of[m.group(1)], s)
        tl = SLOT.findall(s)
        for k in range(2):
            voice = VOICES[(2 * i + k) % len(VOICES)]
            cid = f"v{i:02d}{'ab'[k]}"
            aiff, wav = f"/tmp/murmur_vocab_{cid}.aiff", os.path.join(DATA, cid + ".wav")
            subprocess.run(["say", "-v", voice, "-o", aiff, spoken], check=True)
            subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff, wav], check=True)
            os.remove(aiff)
            rows.append({"id": cid, "ref": ref, "spoken": spoken, "voice": voice, "terms": tl})
    with open(os.path.join(DATA, "set.jsonl"), "w") as f:
        for r in rows:
            f.write(json.dumps(r) + "\n")
    print(f"{len(rows)} clips, {sum(len(r['terms']) for r in rows)} term occurrences, {len(set(t for r in rows for t in r['terms']))} terms")


def toks(s):
    return [w for w in (re.sub(r"[^\w]", "", w.lower()) for w in s.split()) if w]


def count(term, text):
    t, h = toks(term), toks(text)
    return sum(1 for i in range(len(h) - len(t) + 1) if h[i:i + len(t)] == t)


def count_case(term, text):
    return len(re.findall(r"(?<![\w])" + re.escape(term) + r"(?![\w])", text))


def wer(ref, hyp):
    r, h = toks(ref), toks(hyp)
    d = list(range(len(h) + 1))
    for i in range(1, len(r) + 1):
        prev, d[0] = d[0], i
        for j in range(1, len(h) + 1):
            cur = min(d[j] + 1, d[j - 1] + 1, prev + (r[i - 1] != h[j - 1]))
            prev, d[j] = d[j], cur
    return d[len(h)], len(r)


def pct(xs, p):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(round(p * (len(xs) - 1))))]


def score(path, show_misses):
    all_terms = spec()["spoken"]
    refs = {json.loads(l)["id"]: json.loads(l) for l in open(os.path.join(DATA, "set.jsonl"))}
    recs = [json.loads(l) for l in open(path) if l.strip().startswith("{")]
    keys = [k for k in ["off", "on", "offFinal", "onFinal"] if k in recs[0]]
    out = {}
    for k in keys:
        hit = hitc = total = extra = errs = words = 0
        misses = []
        for r in recs:
            ref = refs[r["id"]]
            for t in set(ref["terms"]):
                n = ref["terms"].count(t)
                got = count(t, r[k])
                hit += min(n, got); total += n
                hitc += min(n, count_case(t, r[k]))
                if got < n:
                    misses.append(f"{t} -> {r[k]!r}")
            # over-boost: a dictionary term absent from the reference that shows up in the output
            for t in all_terms:
                if not any(t in x or x in t for x in ref["terms"]):
                    extra += count(t, r[k]) > count(t, ref["ref"])
            e, n = wer(ref["ref"], r[k]); errs += e; words += n
        out[k] = dict(acc=hit / total, accCase=hitc / total, hit=hit, total=total, extra=extra, wer=errs / words, misses=misses)
    ms = {k: [r[k + "Ms"] for r in recs] for k in ["off", "on"]}
    delta = [r["onMs"] - r["offMs"] for r in recs]
    print(f"clips={len(recs)} term occurrences={out['off']['total']}")
    print("| output | term acc (case-insens.) | term acc (exact case) | false term insertions | WER |")
    print("|---|---|---|---|---|")
    for k in keys:
        o = out[k]
        print(f"| {k} | {o['acc']:.1%} ({o['hit']}/{o['total']}) | {o['accCase']:.1%} | {o['extra']} | {o['wer']:.2%} |")
    print()
    print("| ASR latency | p50 ms | p90 ms |")
    print("|---|---|---|")
    for k in ["off", "on"]:
        print(f"| boost {k} | {statistics.median(ms[k]):.0f} | {pct(ms[k], 0.9):.0f} |")
    print(f"| paired on - off | {statistics.median(delta):.0f} | {pct(delta, 0.9):.0f} |")
    if show_misses:
        for k in keys:
            print(f"\nmisses[{k}] ({len(out[k]['misses'])}):")
            for m in out[k]["misses"]:
                print("  " + m)


def general(path, set_path, dict_path):
    """General-speech regression: `--asr-boost-eval` output on a WF clip set (ref = `wf`). WER/FER per output and
    every dictionary term that appears in an output more often than in the reference (a false insertion),
    attributed to boost (on vs off) or to the final pass (final vs raw: dictionary + Snap)."""
    sys.path.insert(0, HERE)
    from wer import wer as wer2, fer
    refs = {r["id"]: r for r in map(json.loads, open(set_path))}
    recs = [json.loads(l) for l in open(path) if l.strip().startswith("{")]
    d = json.load(open(dict_path))
    vocab = sorted({(e.get("replacement") or e["phrase"]).strip() for e in d} - {""})
    vocab = [v for v in vocab if len(v) <= 40]
    keys = ["off", "on", "offFinal", "onFinal"]
    print(f"clips={len(recs)}")
    print("| output | WER vs WF | FER vs WF | clips with a false term insertion |")
    print("|---|---|---|---|")
    ins = {k: [] for k in keys}
    for k in keys:
        we = wn = fe = fn = 0
        for r in recs:
            ref = refs[r["id"]]["wf"]
            a, b = wer2(ref, r[k]); we += a; wn += b
            a, b = fer(ref, r[k]); fe += a; fn += b
            extra = [v for v in vocab if count(v, r[k]) > count(v, ref)]
            if extra:
                ins[k].append((r["id"], extra, r[k]))
        print(f"| {k} | {we / wn:.2%} | {fe / fn:.2%} | {len(ins[k])} |")
    for k in keys:
        for cid, extra, text in ins[k]:
            print(f"insert[{k}] {cid[:8]} {extra}: {text!r}")


if __name__ == "__main__":
    if sys.argv[1:2] == ["build"]:
        build()
    elif sys.argv[1:2] == ["score"]:
        score(sys.argv[2], "--misses" in sys.argv)
    elif sys.argv[1:2] == ["general"]:
        general(*sys.argv[2:5])
    else:
        sys.exit(__doc__)
