# fn-shell stage-3 hand edits (execute with a Rust toolchain + CI available)

State after strip_meetily.py --apply + the safe edits below: the tree does
NOT compile yet. Do not push or CI until this stage is done and verified.

## Applied and verified by inspection (2026-11-15)
- Deleted dead/replaced Rust files: lib_old_complex.rs, audio/retranscription.rs,
  audio/import.rs, audio/transcription/{whisper_provider,parakeet_provider}.rs.
- tauri.conf.json: productName "Field Notes", identifier ai.arena.fieldnotes.
- package.json: name field-notes.
- Removed AnalyticsConsentSwitch component + its imports/usages in About.tsx
  and PreferenceSettings.tsx (no analytics UI anywhere).
- feedback/page.tsx: all Meetily external links (GitHub/Discord/socials/PRO/
  enterprise upsells) replaced with one mailto:arenaai.inofficial@gmail.com card.

## Remaining, line-targeted (inspected, NOT applied - needs a compiler)

### frontend/src-tauri/src/lib.rs (47 refs)
1. Remove module decls: `pub mod analytics;` (L39), `pub mod ollama;` (L47),
   `pub mod openai;` (L49), `pub mod anthropic;` (L50), `pub mod groq;` (L51),
   `pub mod openrouter;` (L52), `pub mod parakeet_engine;` (L53),
   `pub mod whisper_engine;` (L58).
2. Remove `.plugin(tauri_plugin_updater::Builder::new().build())` (~L574) and
   `.manage(whisper_engine::parallel_commands::ParallelProcessorState::new())` (~L576).
3. Remove the whisper+parakeet startup blocks (~L660-679): set_models_directory
   and whisper_init/parakeet_init spawns. Keep the ModelManager block only if
   summary/ survives (see open question below).
4. Remove all 15 `analytics::commands::*` entries from invoke_handler (~L740-754).
5. Then fix the cascade: track_* call sites in tray.rs (4), audio/common.rs (4),
   recording_commands.rs (2), audio/transcription/{engine,worker}.rs (19+4),
   post_processor.rs (1) - remove the calls, keep behavior.

### Open questions for the next session
- summary/: the map says summary providers -> POST /v1/notes/draft on the
  Worker. summary/ itself may import the deleted provider modules; either
  excise its provider coupling or replace the module with the Worker client
  before compile. Decide with compiler errors in hand.
- audio/transcription/{engine,mod,provider,worker}.rs: replaced by the
  fn-client cloud path; likely wholesale deletion plus call-site rewiring in
  audio core. Map REPLACE section is the authority.
- Frontend onboarding SetupOverviewStep.tsx (1 ref) and any updater UI.
- README/CONTRIBUTING/docs branding (99 refs): rewrite as Field Notes docs;
  keep Meetily attribution pointers per ATTRIBUTION.md.

### Verify after edits
cargo check --manifest-path frontend/src-tauri/Cargo.toml (local or CI),
then cargo test, then the residual grep from strip_meetily.py must return
only intentional attribution mentions.
