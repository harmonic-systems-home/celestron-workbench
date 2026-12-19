# Celestron Workbench

The build spec is [docs/plan.md](docs/plan.md). Work through its prompts in order and stop after each one for review. Automated or unattended mount motion stays disabled until the simulator safety suite and the operator checklist pass. **Attended, operator-present Moon acquisition** (the camera-closed-loop spiral search and tracking of [ADR 0022](docs/adr/0022-attended-moon-acquisition.md)) runs under its minimal motion profile, with the operator within reach of the clutches and the power switch.

## Public repo: privacy rules

This repo is public. Follow [docs/privacy.md](docs/privacy.md):

- Never commit real session data, observing site coordinates, device or mount serials, UDIDs, network details, Apple Team IDs or photos with location metadata.
- Real data lives in the private `harmonic-systems-home/celestron-workbench-data` repo or a local data folder that config points to. Never hard-code its path.
- Keep personal settings in git-ignored `*.local.*` / `Local.xcconfig` files, with a committed `*.example` template beside each.
- Commit only synthetic or sanitized data under `fixtures/`.
- Run `scripts/privacy-check.sh` before committing; the pre-commit hook needs `git config core.hooksPath .githooks`.

## Roadmap

The roadmap for Moon Mosaic work is `~/Library/Mobile Documents/com~apple~CloudDocs/Claude Roadmaps/moon-mosaic/tasks.toml` (schema and rules: `~/Library/Mobile Documents/com~apple~CloudDocs/Claude Roadmaps/README.md`);
your tasks there have owner `main`. Update it when a task starts, finishes, slips
or blocks; add a line to `worklog.jsonl` beside it when something finishes; then run
`~/bin/rusty-gantt`. Name PRs as `cw #N`. Questions and approvals for Rick go
in `[[hold]]` entries. The Stop hook `~/bin/roadmap-check --hook` lists drift and
blocks a stop once per new finding: fix what it lists before finishing.
