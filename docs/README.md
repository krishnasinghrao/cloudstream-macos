# CloudStream macOS documentation

Start with the [project README](../README.md) for building and running. This
page says which document answers which question. Everything listed here
describes the app as it is now. Finished plans and audit reports are not kept
here; those written until December 2026 are under `docs/archive/` at the tag
`v1.5.0`.

## Reference

| Document | Read it for |
| --- | --- |
| [Context](Context.md) | What the app is and why it exists |
| [Maintenance](Maintenance.md) | Code layout, compatibility boundaries and local checks |
| [Architecture](Architecture.md) | The three tiers (client, engine, workers), process lifetimes, data flow |
| [Design](Design.md) | Visual and interaction design system |
| [Security](Security.md) | Assets, trust boundaries, threat model |
| [AGENTS](../AGENTS.md) | The rules for every change, for people and AI tools: setup, commands, branches, commits, names |
| [Rules](Rules.md) | Engineering rules, security invariants and performance budgets |
| [Dependency-Review](Dependency-Review.md) | Licence and advisory decisions for the engine's packed dependencies |

## Contracts

| Document | Read it for |
| --- | --- |
| [ipc-api](ipc-api.md) | The client ↔ engine HTTP/NDJSON contract (`ipcVersion`) |
| [repository-signing](repository-signing.md) | `cloudstream-json-v1` signing profile |
| [repository-transport](repository-transport.md) | How repositories are fetched and ingested |
| [help/extensions](help/extensions.md) | User-facing extension help |
| [help/live-playback](help/live-playback.md) | User-facing help for live channels |
| [qa-ui-checklist](qa-ui-checklist.md) | Manual regression pass before a release |

## Decisions

Architecture decision records live in [adr/](adr/), numbered in the order they
were taken. Add a new record rather than editing an accepted one.

## Open work

[Remaining-Work](Remaining-Work.md) is the single list of what is left to do.
