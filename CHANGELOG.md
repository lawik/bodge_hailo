# Changelog

## v0.1.0

Initial release as a fork of [`nx_hailo`](https://github.com/vittoriabitton/nx_hailo)
by Paulo Valente and Vittoria Bitton.

- Rename the `NxHailo` namespace and `:nx_hailo` app to `BodgeHailo` / `:bodge_hailo`.
- Runtime Hailo-8 / Hailo-10H backend selection (one `.so` per configured chip).
- GenAI LLM and Speech2Text (Whisper) support.
- Host builds skip the NIF (no HailoRT SDK required) so linters and tests run.
- nstandard tooling (credo, dialyzer, spellweaver, ex_doc).
