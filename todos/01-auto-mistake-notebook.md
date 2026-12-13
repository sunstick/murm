# Task 01 · Mistake notebook and regression evaluation

**V1 capture implemented. Native replay tested with synthetic data. Independent audio review on personal recordings remains unverified.**

[Design](../docs/mistake-notebook-design.md) · [Commands and tests](../bench/README.md) · [Codex review instructions](../.agents/skills/sotto-refine/SKILL.md)

- [x] Record submitted WAVs, raw text, pre-snippet and final text, context, glossary, timings, versions and stage failures. Exclude cancellations.
- [x] Offer opt-out, rolling limits, low-space protection and rolling WAV deletion in the menu bar. Defaults are 180 days, 2 GB of recordings and 2 GB of free disk reserve.
- [x] Provide aggregate preview, transcript-free listing and per-ID review for on-demand Codex assessment.
- [x] Preserve approved reviews and verified audio outside rolling retention. Test duplicate reviews, revisions, missing and corrupted audio.
- [x] Run ASR, cleanup and combined file replay with local native models. Keep command rewrites in the synthetic suite.
- [ ] Validate blind listening, attribution and downstream repairs with an authorized audio reviewer and representative personal cases.
- [ ] Add archive storage management in the app and compare upgrades against an independent control set.
