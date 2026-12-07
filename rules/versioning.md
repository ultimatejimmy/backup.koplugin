---
trigger: always_on
---

# Versioning and releases

Versions are date-based: `YY.M.D` (no zero padding), e.g. `26.12.7` for 7 December 2026.

## Betas

- The first beta of a day is `YY.M.D-beta`, e.g. `26.12.7-beta`.
- Further betas on the same day count up: `YY.M.D-beta2`, `YY.M.D-beta3`, ...
- Never number a beta with an extra dot segment (`26.12.7.1-beta` is wrong).
- The tag must contain `-beta` so the release workflow marks it as a pre-release.

## Stable releases

- A stable release is `YY.M.D`, e.g. `26.11.6`.
- Older same-day stable re-releases used `YY.M.D.1`, `YY.M.D.2`; that style is for stable releases only, never for betas.

## How to cut a release

- Check existing tags first (`git tag --sort=-creatordate`) to pick the next free number.
- Use `python tools/release.py <version>`: it bumps `backup.koplugin/_meta.lua`, commits `Release <version>`, tags, and pushes the commit and tag together.
- Pushing the tag creates a **draft** GitHub release; it is published by hand.
