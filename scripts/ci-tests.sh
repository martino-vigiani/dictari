#!/bin/bash
# Runs the deterministic part of the test suite: the classes below download no model, open no
# microphone, synthesize no speech and post no keyboard events, so they run anywhere in minutes.
# CI runs exactly this. The rest (transcription, streaming, latency and ASR quality benchmarks,
# audio capture) needs real models or a microphone and runs locally only; see CONTRIBUTING.md.
#
# Usage: ./scripts/ci-tests.sh [extra xcodebuild arguments]

set -euo pipefail
cd "$(dirname "$0")/.."

CLASSES=(
  AccidentalSessionTests AgentProposalStoreTests AppFeedbackPresentationTests AppWritingRuleTests
  ConversationAudioSegmentTests ConversationHotkeyTests ConversationPolicyTests
  CorrectionDiffTests CorrectionVocabularyLearningTests HistoryCorrectionTests
  CustomDictationProfileTests DashboardTimelineTests DictationProfileTests
  DictationRecoveryRetentionPolicyTests DictationRecoveryStoreTests
  BeforeInsertionRevisionTests DictationRevisionPolicyTests
  EnergyVoiceActivityDetectorTests HistoryFailureDescriptionTests HistorySearchTests
  HistoryTimelineTests IdleInputDecisionTests InjectionTests InsertedTranscriptPolicyTests LiveTypingTests LocalDiagnosticsStoreTests
  LocalMCPAuthPolicyTests LocalMCPServerTests MediaArchiveTests MediaLibraryTests MeetingApplicationSelectionTests
  MeetingCaptureTimingTests MeetingSpeakerRuntimeTests MenuBarPresentationTests ModelIntegrityTests
  HotkeyRoutingTests HotkeyManagerBoundaryTests ShortcutRegistrabilityTests PhoneticVocabularyScanTests PillCursorFollowTests PillGeometryTests PillHostingViewTests
  PillWindowRecoveryTests PinnedModelDownloaderTests RealtimeInputProbeTests SettingsPersistenceTests
  SettingsSearchTests SilentInputDecisionTests
  SoundClassesTests SpokenFormattingTests SpokenLanguagesTests TeamPackageTests TextRefinementTests
  TranscriptionDeadlineTests UncertainSpanRenderingTests VocabularySuggestionsTests VocabularyTests
  VocabularyTransferTests WritingPromptPolicyTests
)

only=()
for class in "${CLASSES[@]}"; do
  only+=("-only-testing:DictariTests/$class")
done

xcodebuild -project Dictari.xcodeproj -scheme Dictari \
  -destination 'platform=macOS,arch=arm64' \
  test "${only[@]}" "$@"
