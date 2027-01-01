# Speech model benchmark, 31 December 2026

Questions: is any model released in December better than the ones Dictari offers, and can the wait
after a long dictation with Cohere Nano be shorter?

Answers:

- **Wait:** yes. Nano's full windows can be decoded while the user speaks. After two minutes of
  speech the wait goes from 2.5 s to 0.6 s, with the same text.
- **TranscribePsy2 0.6B:** not worth adding. It is level with Parakeet Ultra.
- **Cohere Transcribe 2, full size, on MLX:** the most accurate model measured so far, at a cost of
  2.6 GB on disk and 2.7 GB of memory. Not added: Dictari has no MLX engine.

## Method

The 244 clips, the scoring and the calls of the
[25 December benchmark](2026-12-25-model-benchmark.md), on the same M5 Mac, with FluidAudio 0.18.8.
The language is named in every run. New models:

- TranscribePsy2 0.6B, Core ML conversion `Landgrafchik/transcribepsy2-0.6b-coreml`, revision
  `be00a1bf`, loaded as Parakeet Ultra.
- `mlx-community/cohere-transcribe-2.0-nano-8bit` (`a672c2ff`) and
  `mlx-community/cohere-transcribe-2.0-8bit` (`062c60e1`), with mlx-audio 0.6.13 and mlx 0.33.0.

## Accuracy

Word error rate, lower is better.

| | Parakeet v3 | Parakeet Ultra | TranscribePsy2 | Cohere Nano | Nano, MLX | Cohere 2, MLX |
|---|---:|---:|---:|---:|---:|---:|
| All speech | 8.8 % | 8.3 % | 8.0 % | 6.1 % | 6.2 % | **4.7 %** |
| Italian | 11.3 % | 10.0 % | 9.9 % | 7.1 % | 7.1 % | **5.4 %** |
| Italian with many English terms | 22.7 % | 21.8 % | 22.4 % | 14.8 % | 14.8 % | **12.2 %** |
| German | 7.9 % | 8.6 % | 7.2 % | 6.7 % | 6.9 % | **4.5 %** |
| English | 3.0 % | 3.6 % | 3.6 % | 3.1 % | 3.1 % | **2.8 %** |
| Clips under 4 s | 9.1 % | 9.3 % | 9.5 % | 6.2 % | 6.2 % | **6.0 %** |
| Clips without speech that got text, of 18 | 5 | **2** | **2** | 3 | 4 | 5 |

- TranscribePsy2 against v3: −9 % word errors, 95 % interval −20 to +2, so possibly chance.
- Cohere 2 against Nano, both on MLX: −24 %, interval −34 to −14.

## Time

Median per clip. The first group ran together on a busy Mac, so compare inside a group only.

| Busy Mac, order rotated | | Quieter Mac, one model after the other | |
|---|---:|---|---:|
| Parakeet v3 | 118 ms | Cohere Nano, Core ML | 146 ms |
| Parakeet Ultra | 117 ms | Cohere Nano, MLX | 111 ms |
| TranscribePsy2 | 119 ms | Cohere 2, MLX | 270 ms |
| Cohere Nano, Core ML | 260 ms | | |

## The wait after a long dictation

Nano reads 35 s windows that start every 30 s. "Early" decodes each window as soon as it is full,
through FluidAudio's `CohereWindowReuseContext`, and leaves the last one for stop. Italian clips
joined together, median of three, on a Mac with other work running.

| Speech | At stop, before | At stop, early | Same text |
|---:|---:|---:|---|
| 20 s | 0.35 s | 0.36 s | yes |
| 45 s | 0.93 s | 0.36 s | yes |
| 60 s | 1.21 s | 0.60 s | yes |
| 120 s | 2.54 s | 0.58 s | yes |
| 300 s | 7.04 s | 0.57 s | yes |
| 600 s | 19.8 s | 0.85 s | yes |

- Up to 35 s nothing changes: there is no full window to decode early.
- Each early step took 0.6 to 1.1 s of work for every 30 s of speech.
- Decoding up to three windows at once at stop, instead, saved 20 % at best.

## Limits

- The limits of the 25 December benchmark hold: mostly synthetic voices, one fast Mac.
- Cohere 2 was run from Python, not from Swift. Its memory and first load inside Dictari are unknown.
