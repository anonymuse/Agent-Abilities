# Agent Abilities

*Abilities* are stateful infrastructure for a personal agent: supervised
daemons, databases, and archives living outside the agent loop on a
persistent VM, surviving reconstitution, that the agent reads deterministic
reports from. They pair with *skills* — stateless know-how — the way a
running service pairs with its runbook.

Each ability is a folder under `abilities/` with an `ABILITY.md` manifest
(frontmatter + contract), an install/repair script, and a placeholder-only
example config. State, media, and secrets never travel with the folder:
installing an ability means staging its code and then supplying your own
credentials and configuration locally.

## Index

| Ability | Status | What it does |
|---|---|---|
| [Ring Security](abilities/ring-security/) | Running (reference deployment); alerting in shadow | Ring camera ingest: local MP4 for every motion event via Home Assistant polling, deterministic classification, cross-camera person-event stitching, tiered retention, digests, shadow-mode alerting. MQTT motion delivery via the optional ring-mqtt bridge is currently broken in the reference deployment — see its ABILITY.md for honest status. |
| Signal Graph | Planned / prototype | Not shipped. |
| Cyber Watch | Planned / prototype | Not shipped. |
| Recall | Planned / prototype | Not shipped. |

Only Ring Security is running. The planned entries are named here so the
shape of the collection is visible; do not treat them as available.

## Conventions

- **Honest status.** Every ability labels what is verified, shadow,
  broken, and unproven, with dates. No capability is claimed on the basis
  of a successful login or a staged binary — event delivery, capture, and
  alerting are claimed only when observed end-to-end.
- **Observe -> suggest -> approve.** Abilities observe by default.
  Anything that acts on the world — pushes, device settings, writes to
  other systems, wider network binds — needs explicit owner approval, and
  an approval covers only itself.
- **Sanitized by construction.** No site, device, or person names or ids,
  addresses, IPs/hostnames, tokens, signed URLs, imagery, or audit
  excerpts in this repo. Reference deployments are described in counts
  and classes only. Example configs contain placeholders only.
- **Secrets stay local.** Credentials live in mode-600 files outside git,
  entered through each service's own auth flow or a secure vault — never
  in chat, docs, or commits.
- **Idempotent repair.** Reconstitution after VM replacement is a normal
  event: install scripts re-stage pinned dependencies, re-apply local
  patches deterministically, and must never wipe a populated credential
  or state file. A repair that destroys credentials is a failed repair.
- **Localhost by default.** Services bind 127.0.0.1 unless the owner
  explicitly decides otherwise; install scripts assert binds.

## License

MIT. See [LICENSE](LICENSE).
