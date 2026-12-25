# Speech model benchmark, 25 December 2026

Question: is Cohere Transcribe 2.0 Nano worth offering next to Parakeet v3 (the default) and
Parakeet Ultra, and does moving from FluidAudio 0.17.7 to 0.18.8 change what the Parakeet models
write?

Answer: Nano is offered as an option. It makes about a third fewer word errors than v3, nearly all
of the gain in Italian, and takes about 0.1 s longer on short dictations. It is not the default: it
knows no Russian or Ukrainian, has no live preview, makes you wait after a long dictation, and the
evidence comes from mostly synthetic voices on one Mac. FluidAudio 0.18.8 is safe to take.

## Method

- **Clips.** 244 clips, 22 minutes in all: 132 Italian, 54 German, 58 English. 226 contain speech
  (3,139 reference words) and 18 contain none (real background sounds). Nearly all the speech is
  made with the macOS `say` voices, clean, sped up or with noise added; two clips are a real
  Italian voice. Half of the clips last less than 4.8 s, the longest 27.6 s.
- **Models.** Parakeet TDT 0.6B v3 and Parakeet Ultra at the revisions in
  `ModelIntegrityManifest.json`. Cohere Nano from
  `FluidInference/cohere-transcribe-2.0-nano-coreml`, revision `e7abe352`, folder `q8`, with
  `cohere_encoder_v3` and `cohere_decoder_cache_external_v5_int8`, verbatim transcripts.
- **Calls.** The same FluidAudio calls the app makes, in a release build. "Auto" is what the app
  does with several spoken languages: an English hint for Parakeet (it only rejects the wrong
  script), language detection for Nano.
- **Machine.** One M5 Mac, otherwise idle. Each clip ran three times with the order of the models
  rotated; the time is the median of the three and excludes the app's own work.
- **Word error rate (WER).** Substitutions, insertions and deletions over reference words, after
  lowercasing and removing punctuation. The intervals are 95 % paired bootstraps over clips.

## Results

| | Parakeet v3 | Parakeet Ultra | Cohere Nano |
|---|---:|---:|---:|
| WER, all speech | 8.8 % | 8.3 % | **6.1 %** |
| Italian | 11.3 % | 10.0 % | **7.0 %** |
| Italian with many English terms | 22.7 % | 21.8 % | **14.5 %** |
| German | 7.9 % | 8.6 % | **6.7 %** |
| English | **3.0 %** | 3.6 % | 3.1 % |
| Clips under 4 s | 9.1 % | 9.3 % | **6.9 %** |
| Clips with noise | 11.8 % | 10.3 % | **7.2 %** |
| Names from a vocabulary written correctly, of 28 | 6 | 5 | **16** |
| Clips without speech that got text, of 18 | 5 | **2** | 7 (3 with the language named) |
| Time per clip, median | 94 ms | 92 ms | 211 ms |
| Time per clip, 95th percentile | 159 ms | 164 ms | 396 ms |

Nano against the others, relative change in word errors:

| | against v3 | against Ultra |
|---|---:|---:|
| All speech | −31 % (−41 to −19) | −27 % (−37 to −15) |
| Italian | −38 % (−50 to −25) | −30 % (−43 to −14) |
| German | −15 % (−38 to +22) | −22 % (−41 to +4) |
| English | +5 % (−19 to +40) | −12 % (−38 to +17) |

- **Only the Italian gain is settled by these clips.** German points the same way but the interval
  includes zero. English is level with v3.
- **Naming the language** leaves Nano's WER at 6.1 % and lowers the clips with invented text from
  7 to 3. `CohereEngine.languageHint` therefore names it whenever only one is possible.
- **The extra time grows with length.** Nano adds about 0.1 s up to 15 s of speech and about 0.3 s
  between 15 and 28 s (six clips).
- **Long dictations.** Measured afterwards on a Mac under load, so only the scale counts: 2 minutes
  took Nano 3.0 s and Parakeet v3 0.9 s, 10 minutes 15.6 s and 4.6 s. The gap in the app is wider,
  because Parakeet decodes while you speak and Nano starts when you stop. `CohereEngine` therefore
  gets more than the usual 30 s before a long decode counts as stuck.
- **The output limit is real** (251 tokens per 35 s window). None of the 244 clips reached it, but 2
  of 6 clips made to provoke it did (35 s of fast speech full of numbers), and lost their end.
  `CohereEngine` then reads the recording again in pieces of at most 15 s.
- **FluidAudio 0.17.7 → 0.18.8** changed one transcript of 244 for v3 and one for Ultra, with the
  same WER.

## Rejected: vocabulary inside the decoder

FluidAudio can push Parakeet towards a list of words while it decodes. Tried on v3:

| | v3 | with the 9 names spoken in the clips | with 15 names never spoken |
|---|---:|---:|---:|
| WER, all speech | 8.8 % | 8.9 % | 9.3 % |
| Transcripts changed, of 244 | | 36 | 46 |
| Changed for the worse / for the better | | 14 / 8 | 26 / 4 |
| Clips without speech that got text, of 18 | 5 | 7 | 15 |
| Names written correctly, of 28 | 6 | 11 | 7 |

A vocabulary mostly holds words that are not in the current sentence, so the last column is the
ordinary case, and there it writes listed names nobody said. Dictari keeps correcting names after
the transcript.

## Limits

- Synthetic voices are clearer and more regular than people. They say little about accents,
  hesitation, distance from the microphone or a bad headset.
- One Mac, a fast one. Slower Neural Engines may widen the gap in time.
- The set is small and mostly Italian. Spanish, French and Portuguese were not measured at all.
  Cohere publishes FLEURS results where Nano is ahead of v3 in all six languages Dictari shares
  with it; those are the vendor's numbers, not ours.
- Nobody with a stake in the models took part, but the clips were made for this test and were not reviewed by
  anyone else.

## Still to measure

1. Real voices, several speakers per language, before changing the default for anyone.
2. An M1 and an M2: time per dictation, first load, memory.
3. Spanish, French and Portuguese.
4. Dictations over 35 s, which Nano reads in overlapping windows. Only one is covered, by
   `Tests/CohereEngineTests.swift`.
