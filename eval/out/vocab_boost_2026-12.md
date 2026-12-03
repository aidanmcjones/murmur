# Parakeet vocabulary boost, vocab-dense eval (2026-12-03)

Set: 84 synthetic clips (42 sentences x 2 macOS `say` voices out of 10, en-US/GB/AU/IE/IN/ZA), 16 kHz mono,
132 occurrences of 30 of the user's dictionary terms, spoken the way a person says them ("collab tree",
acronyms letter by letter). Generator and scorer: `eval/vocab_eval.py`; clips and the term spec stay in the ignored
`eval/data/vocab/` (they hold personal dictionary terms, so only aggregates are reported here).
Run: `MURMUR_SUPPORT_DIR=<scratch copy of dictionary.json> Murmur --asr-boost-eval eval/data/vocab`, under the shared
build lock, Ultra model, conservative thresholds (cbw 0, minSimilarity 0.7). Off/on order alternates per clip; latency
is ASR only (transcribe + rescore). "final" = `Cleanup.basicClean` + `Post.finalize` with the dictionary
(deterministic path). LLM-cleaned output is excluded: the eval must not touch the live llama-server.

Term accuracy: an expected term counts when its tokens appear in the output (case-insensitive, punctuation ignored);
"exact case" requires the dictionary spelling. False insertions: a dictionary term in the output that is not in the
reference.

Decision rule (fixed before the re-measure): boost ON by default only if final term accuracy (boost on) beats final
(boost off) by at least 5 points (7 of 132), WER and false insertions are no worse, and the paired per-clip
on-minus-off ASR latency is under 40 ms at p50.

## Baseline (current code: no aliases, no cap, substring splice)

| output | term acc | term acc (exact case) | false term insertions | WER |
|---|---|---|---|---|
| raw, boost off | 47.7% (63/132) | 38.6% | 0 | 16.05% |
| raw, boost on | 57.6% (76/132) | 48.5% | 0 | 14.04% |
| final, boost off | 50.8% (67/132) | 41.7% | 0 | 15.33% |
| final, boost on | 59.1% (78/132) | 50.0% | 0 | 13.61% |

| ASR latency | p50 ms | p90 ms |
|---|---|---|
| boost off | 40 | 42 |
| boost on | 60 | 65 |
| paired on - off | 20 | 22 |

## After: aliases + whole-word splice + top-100 cap

| output | term acc | term acc (exact case) | false term insertions | WER |
|---|---|---|---|---|
| raw, boost off | 47.7% (63/132) | 38.6% | 0 | 16.05% |
| raw, boost on | 57.6% (76/132) | 48.5% | 0 | 14.04% |
| final, boost off | 50.8% (67/132) | 41.7% | 0 | 15.33% |
| final, boost on | 59.1% (78/132) | 50.0% | 0 | 13.61% |

| ASR latency | p50 ms | p90 ms |
|---|---|---|
| boost off | 39 | 42 |
| boost on | 58 | 63 |
| paired on - off | 19 | 22 |

Every boost-on transcript is identical to the baseline run. The aliases (the heard side of replacements: 7 forms on
6 terms) never match what Ultra produced on this set (its mishearings differ from the ones the user corrected), and the dictionary has
30 boost terms, so the cap and the splice fix do not change any output here. They are correctness fixes: the old
splice could land inside a longer word, and it ran after spelled-acronym joining, so a spelled-out span could miss. Neither case occurred on this set.

## Decision: boost ON by default

Final term accuracy +8.3 points (11 of 132, threshold 7), WER 15.33% -> 13.61%, false insertions 0 -> 0, paired p50
+19 ms (< 40 ms). Caveats: synthetic TTS speech only. On the earlier 80 real-speech clips (8 term occurrences) boost
was neutral, so real speech may gain less. First use downloads the CTC 110M model (98 MB on disk in
`~/Library/Application Support/FluidAudio/Models/parakeet-ctc-110m-coreml`), and it stays loaded alongside Ultra.
Opt out: `defaults write com.aidanjones.murmur parakeetBoost -bool false`.

Remaining misses (both modes) are mostly names Ultra splits or respells beyond the 0.7 similarity floor, spelled
acronyms spoken letter by letter, and short terms that sound like common words.

## Merged build (a1bb247: boost + Snap + VocabStats), 2026-12-03

Same harness, fresh scratch copy of the live dictionary (`MURMUR_SUPPORT_DIR`), final now includes Snap.

Vocab-dense set (84 clips, 132 term occurrences):

| output | term acc | term acc (exact case) | false term insertions | WER |
|---|---|---|---|---|
| raw, boost off | 47.7% (63/132) | 38.6% | 0 | 16.05% |
| raw, boost on | 57.6% (76/132) | 48.5% | 0 | 14.04% |
| final, boost off | 53.0% (70/132) | 43.9% | 0 | 14.90% |
| final, boost on | 59.1% (78/132) | 50.0% | 0 | 13.61% |

Snap adds 3 term hits with boost off (50.8% -> 53.0% final) and none with boost on (boost already fixed those).
ASR latency p50 off 38 / on 56 ms, paired on-off p50 +18 ms, p90 +20 ms.

General speech: the 80 Wispr Flow clips of `eval/data/set.jsonl` (reference = WF output), user's real dictionary loaded:

| output | WER vs WF | FER vs WF | clips with a dictionary term not in the reference |
|---|---|---|---|
| raw, boost off | 5.62% | 12.46% | 0 |
| raw, boost on | 5.54% | 12.38% | 1 |
| final, boost off | 5.46% | 12.10% | 0 |
| final, boost on | 5.38% | 12.02% | 1 |

Boost: WER -0.08 pt, FER -0.08 pt. Final pass (dictionary + Snap): WER -0.16 pt, FER -0.36 pt in both modes.
The single flagged clip is a true correction, not a false insertion: the speaker said the brand name, boost-off
transcribed it as two unrelated words, and boost wrote the dictionary's spelling, which differs by one letter from the
spelling WF used. Snap flagged no clip. No false insertion from boost or Snap on general speech, so no threshold change
is proposed. (Side note: that dictionary entry's spelling may itself be a typo of the brand name.)
Scorer: `eval/vocab_eval.py general <boost-eval jsonl> <set.jsonl> <dictionary.json>`.
