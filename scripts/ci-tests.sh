#!/bin/bash
# Runs the deterministic part of the test suite: every test class except the ones below, which need
# a speech model, a microphone, a recording of your own, or minutes of real time. The rest runs
# anywhere, so a new class is covered without being listed. CI runs exactly this; see
# CONTRIBUTING.md for the others.
#
# Usage: ./scripts/ci-tests.sh [extra xcodebuild arguments]

set -euo pipefail
cd "$(dirname "$0")/.."

# AudioCaptureTests speaks through the speakers when the microphone is allowed.
LOCAL_ONLY=(
  ASRQualityBenchmarkTests AudioCaptureTests BackgroundTranscriptionRuntimeTests
  ClipboardPerformanceBenchmarks CohereEngineTests LiveStreamingBudgetTests MeetingSpeakerRuntimeTests
  RealModelConfidenceTests RecoveredDictationReplayTests StreamingTranscriptionTests
  TranscriptionEngineTests TranscriptionLatencyBenchmarkTests
)

skip=()
for class in "${LOCAL_ONLY[@]}"; do
  skip+=("-skip-testing:DictariTests/$class")
done

xcodebuild -project Dictari.xcodeproj -scheme Dictari \
  -destination 'platform=macOS,arch=arm64' \
  test "${skip[@]}" "$@"
