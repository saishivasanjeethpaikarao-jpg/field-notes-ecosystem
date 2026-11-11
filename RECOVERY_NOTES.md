# Field Notes source recovery (2026-11-11 ~21:10 IST)

Reconstructed from the agent transcript (chat-01M751BBPZT475HF7PRN7D52N4) after the
second workspace factory reset destroyed ~/field-notes-ecosystem and the v5 source zip
was unrecoverable from both workspaces (attachment bytes are not retained anywhere).

## Method
Replayed, in timestamp order: every `write` tool call, every successful `edit` tool call
(edits that failed originally were skipped, verified against their result rows), bash
heredoc file creates, and bash python/sed mutations (OPENSETTINGS debug insert, wav/
whisper model renames, ui_golden/widget test edits, pubspec edits).
pubspec.yaml comes from a verbatim `cat` snapshot at 6:02:37 PM + the recorded
6:02:55 dependency add (file_picker, url_launcher) + version bump to 1.3.0+4.

## Recovered (21 files, all mutations applied)
- field_notes/lib/: main.dart (23,832 B, v1.3.0 integration incl. review screen,
  import/export, settings sheet), note.dart, review_screen.dart, date_suggestions.dart,
  transfer.dart, transcription.dart, local_whisper.dart, whisper_models.dart, wav.dart
- field_notes/test/: widget_test, ui_golden_test, wav_test, transcription_test,
  local_inference_test, date_suggestions_test, transfer_test, debug_sheet_test, det_test
- field_notes/pubspec.yaml (v1.3.0+4, full deps incl. sherpa_onnx, archive,
  file_picker, url_launcher, flutter_launcher_icons config)

## NOT recovered (regenerate, do not hand-write)
- Android scaffolding (build.gradle.kts, AndroidManifest.xml, MainActivity.kt,
  gradle.properties, settings.gradle.kts): recreate with
  `flutter create . --platforms=android --org ai.arena --project-name field_notes`
  (Flutter 3.47.9, JDK 17.0.21+9, SDK 34), then apply android_patches.json
  (9 recorded patch entries, exact old/new text, chronological).
- assets/icon/icon.png (regenerate), test goldens (regenerate with
  flutter test --update-goldens), android/debug keystore (MUST keep cert
  SHA-256 98c827b6... continuity for in-place upgrades - if keystore is lost,
  existing installs cannot upgrade in place).
- sherpa model files (re-download from k2-fsa/sherpa-onnx releases).

## Known unapplied review points from main (apply during v1.3 rework)
Narrow int8 wording; download-vs-storage size labels; "before Friday" deadline nuance;
import hardening (traversal, size caps, malformed skip, extension whitelist, add-only).
