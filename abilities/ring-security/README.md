# Ring Security

Standing Ring camera ingest for an agent VM: every motion event as a local
MP4, deterministic classification, cross-camera person-event stitching,
tiered retention, digests, and shadow-mode alerting.

**Start with [ABILITY.md](ABILITY.md)** — manifest, architecture, safety
ladder, secrets handling, and honest status.

## Status at a glance (2027-01-02)

| Piece | State |
|---|---|
| Path A: Home Assistant polling stills + history-download MP4 clips | **Working** — the source of truth |
| Deterministic YOLO detection (float32; A/B vs float16 identical on 96 frames) | **Working** |
| Cross-camera person-event stitching (202 events backfilled) | **Working** |
| Shadow alerting (log-only would-push decisions) | **Running in shadow** — graduation criteria in ABILITY.md, not yet met |
| Path B: ring-mqtt auth + device discovery over localhost MQTT | **Working** |
| Path B: MQTT motion/ding delivery | **Broken** — FCM egress blocked in the reference VM; no near-real-time claim |
| Path B: RTSP capture / event->MP4 automation | **Unproven** — blocked on motion delivery |
| go2rtc bind lockdown (8554/1984) | **Open, P0** |
| Ingest/broker source code in this repo | **Not yet** — needs a site-sanitization pass; docs/manifest first |

## Files

- `ABILITY.md` — the contract: architecture, state, retention, interfaces,
  approval ladder, secrets, status.
- `install.sh` — idempotent staging/repair for the ring-mqtt bridge
  component (pinned upstream, go2rtc, proxy patches, token guard, bind
  checks). It is not by itself a complete install of Path A.
- `config.example.json` — placeholder-only configuration shape. Copy to a
  private location, fill in locally, never commit the filled version.
- `.gitignore` — keeps state, media, databases, tokens, and audit data out
  of git.

## Ground rules

- No site, camera, or device names or ids, addresses, IPs/hostnames,
  tokens, signed URLs, imagery, or audit excerpts in this repo. The
  reference deployment is described in counts and classes only.
- Observe -> suggest -> approve. Alerting sends nothing until the owner
  graduates it explicitly. Camera settings and Home Assistant writes
  always need explicit approval.
- The Ring refresh token is password-equivalent: mode-600 file only,
  entered by the owner into ring-mqtt's own auth flow, never in chat or
  in this repo.
