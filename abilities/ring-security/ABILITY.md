---
name: ring-security
description: >
  Standing Ring camera ingest on the agent's VM: periodic stills and motion
  clips downloaded locally via Home Assistant polling, deterministic YOLO
  classification, cross-camera person-event stitching, tiered retention with
  append-only audit, hourly/daily digests, and shadow-mode (log-only)
  alerting that graduates only on owner approval. An optional ring-mqtt
  bridge is staged for near-real-time motion and on-demand RTSP, but in the
  reference deployment MQTT motion delivery is currently broken (see
  Status), so polling is the working path. Install when the owner has Ring
  cameras and wants every motion event as a local MP4, analyzed outside the
  Ring subscription.
version: 0.2.0
license: MIT
status: running (reference deployment); polling path working; MQTT motion delivery broken; alerting in shadow
requires:
  compute: persistent-vm (ephemeral container/VM ok if state root persists)
  disk_gb: 120   # hard cap; eviction from 100
  network: localhost-only services; outbound to Ring/HA only
  credentials:
    - home-assistant read access        # Path A, required
    - ring-refresh-token                # Path B (ring-mqtt), optional
---

# Ring Security

An *ability*, not a skill: skills are stateless know-how; this is stateful
infrastructure — supervised daemons, a database, and a media archive living
outside the agent loop, persisting across VM reconstitution, that the agent
reads deterministic reports from. Tradable as this repo folder + install
script; state and secrets never travel with it.

Goal: every motion event becomes an MP4 downloaded locally, with the owner's
own analysis on top — not dependent on Ring's subscription UI for retention,
search, or classification.

Reference deployment (generalized): 9 Ring devices at one home — wired
floodlights, battery spotlights, 1 doorbell — plus 1 chime. Statuses below
are labeled verified / shadow / broken / unproven honestly. This folder
describes the reference deployment in counts and classes only: no site,
camera, or device names or ids appear here, and none should be committed.

## Architecture — two ingest paths, independently adoptable

**Path A — Home Assistant polling (official integration, no extra
credentials). This is the working path.**
- Live-view stills for 8 of 9 cameras (the doorbell has no HA camera entity:
  motion/ding metadata only). 1920x1080 JPEG, frame refresh ~60s — poll
  slower and hash-dedupe.
- Motion clips: poll last-recording / history state every 2 min; download
  the MP4 only on a new video id, inside the signed-URL window (~900s).
  Signed URL is used and discarded — never logged or stored. This polling
  history-download pipeline is what actually delivers local MP4s today;
  it is minutes-scale, not real-time, and clip timestamps are
  poll/download time — approximate, and labeled so wherever they surface.
- Cadence: stills 5 min mains / 10 min battery (live pulls wake battery
  cams), jittered ±20%, staggered, per-camera exponential backoff, hourly
  request budget with counts in the audit log. Rate-limit discipline is a
  safety property: the ability must never get the owner's account throttled.
- Verified limitation: HA `camera.record` does not work on Ring live_view.
  There is no official on-demand live-clip route — that is what Path B
  would be for, once it works.

**Path B — ring-mqtt (unofficial bridge, credentialed). Staged, partially
working, motion delivery broken.**
- tsightler/ring-mqtt pinned (reference: v5.9.3) + go2rtc (v1.9.14) for
  RTSP; a localhost-only MQTT broker (127.0.0.1:1883, bind enforced).
- Verified working: authentication with a refresh token, discovery of all
  9 cameras + chime, retained MQTT state/snapshot/battery/info topics,
  Home Assistant MQTT-discovery config topics published to the local
  broker, token persistence across restarts.
- **Broken as of 2027-01-02: MQTT motion-event delivery.** Motion/ding
  events are not delivered over MQTT in the reference deployment. The
  bridge's push channel depends on FCM (Firebase Cloud Messaging) egress,
  which is blocked in the reference VM's proxy-only network, and the
  bridge logs a recurring ~30s "lost subscription / resubscribe" churn
  for motion events. Until FCM egress works (or an alternative event
  channel is proven with a controlled trigger test), do not claim
  near-real-time coverage, do not build alerting on MQTT motion, and keep
  Path A polling as the source of truth. A watchdog should flag, at
  digest level, any long window where Path A sees clips but MQTT sees no
  motion.
- Consequently unproven: the intended event pipeline (MQTT motion -> RTSP
  capture to local MP4 -> YOLO -> stitch -> alert) and a first RTSP
  capture test. On-demand RTSP is not yet a delivered feature.
- Caveats declared up front: unofficial API (breaks when Ring changes
  things; degrade to Path A, never die), live streaming disables that
  camera's motion detection while streaming, sessions are short (~10 min
  cap) so on-demand clips only, battery cameras excluded from frequent
  pulls.
- Proxy-only egress (reference VM): outbound fetch must be routed through
  the egress proxy and direct network probes skipped, all as idempotent
  patches re-applied by `install.sh` on every stage. Generalized lessons:
  any reconstitution must re-apply local patches deterministically; a
  repair step must never touch a populated token/state file (token guard:
  back up before staging, restore if emptied); and a push channel that
  needs direct egress will silently fail behind a proxy — prove event
  delivery end-to-end, never infer it from a successful login.

## Deterministic analysis (no LLM in the loop)

- YOLOv5n ONNX on CPU, single-thread, OpenCV headless, vendored.
  Reference runs float32 (converted locally from float16 on 2027-01-02;
  A/B on 96 stored frames: **identical detections**, ~0.06s/frame either
  dtype — the earlier float16-degradation suspicion did not reproduce;
  low counts on two cameras look like scene/coverage, to be reviewed by
  aim/zone/IR before any model change). Classes: person, car, truck, dog,
  cat, bicycle, motorcycle, bus. Clips sampled 1fps, aggregated per clip
  (max confidence, first/last offset, dwell).
- Package is not a COCO class: porch-zone change detection, observe-only,
  honestly labeled "zone change", never "package".
- **Cross-camera stitching:** `person_events` rebuilt deterministically
  from still + clip person sightings; merge if gap <=600s on same/adjacent
  cameras (adjacency in config) or <=120s any camera; direction labeled
  (arrival_approach / departure / backyard_activity / single_camera /
  movement). Reference backfill: **202 person events** since 2026-12-19.
- Notable rules -> escalation queue + digest, never direct push:
  person at night (23:00-05:00), dwell >=60s, dog alone, vehicle in clip,
  porch-zone change.
- Hourly digest + daily report (counts by class/camera, person events with
  direction, shadow-alert decisions, clip/keyframe paths). The agent reads
  these and decides what interrupts the owner; the pipeline never pushes.

## Shadow alerting and graduation criteria

Alerting is **shadow / log-only**: the pipeline records would-push
decisions (reference rule: person event 23:00-05:00, or presence
probability below a threshold; 30-min cooldown) and sends nothing.
Known noise so far: occasional night exterior false positives, and a
presence estimate that can stick high enough that the away-rule rarely
fires — both must be understood and tuned before any real push.

Graduation requires **all** of the following, then explicit owner
sign-off on zones and thresholds:

1. At least 14 days of shadow operation, including at least 2 away
   periods.
2. Would-push rate at or below ~1/day on average over that window.
3. Zero unexplained night would-pushes in the final 7 days (every one
   labeled: real, animal, IR artifact, other).
4. Every would-push backed by clip + keyframe evidence the owner can
   inspect.
5. Zones defined (e.g. front approach vs. exterior) with per-zone
   thresholds for confidence, dwell, sightings, and direction
   (arrival_approach weighted over backyard_activity); presence estimate
   recalibrated or replaced; quiet hours, cooldown, and a daily cap set.

Graduate in tiers — digest-highlight, then daytime push, then night
push — and any tier can be demoted back to shadow. No real pushes on
shadow evidence alone.

## State

Everything under one configurable storage root (NAS move = path change):
- `ring.db` (SQLite): snapshots, clips, detections, notable_events,
  zone_events, person_events, alert_shadow_log.
- `snapshots/<cam>/<date>/`, `clips/<cam>/<date>/<video_id>.mp4`,
  `reports/` (hourly-latest + daily), `audit.log` (append-only JSON lines:
  every ingest, notable, prune/eviction with hash+reason, daemon starts
  with model+dtype, backoffs, hourly request counts).
- ring-mqtt state separate: `data/config.json` + `data/ring-state.json`
  (both mode 600), captures/, broker + bridge logs.
- Registry entry (abilities-installed/registry.json): name, version,
  status, path, state_path, service, cadence, health — the agent's
  inventory of what is actually running. First registered 2026-12-22.

## Retention (tiered, ~120GB hard cap)

| Tier | Contents | Retention |
|---|---|---|
| 0 audit | db index, detections, notable, reports, audit.log | forever |
| 1 notable | notable clips + keyframes | 365d |
| 2 motion | all motion clips | 60d |
| 3 routine | unique stills 21d rotating; 1/hr heartbeat stills 180d | rotating |

Prune only after the derived record exists (index + detections + audit);
every deletion audit-logged. Eviction from 100GB, lowest tier/oldest
first. Reference scale 2027-01-02: clips ~11GB, snapshots ~147MB, db
~2.6MB — well inside cap; pressure eviction is a backstop, not the norm.
Archive/export policy beyond the VM is an open decision.

## Interfaces

- CLI: `ring_ingest.py status|once|clips|hourly|report [date]|prune
  [--dry-run]|detect <jpg>|stitch|alerts`; `install.sh
  install|repair|status|stop|enable-ring|check-binds`. The enable step
  refuses to start ring-mqtt without a populated token file and a
  placeholder-free config.
- Services (systemd, Restart=always, resource-capped): ingest daemon,
  MQTT broker, ring-mqtt bridge. Health: watermark-checked hook (300s) —
  newest ingest/audit row, not just process-alive.
- MQTT topics (localhost): `ring/<location>/camera/<id>/...` motion/ding/
  state/snapshot/stream/battery/info; `homeassistant/.../config`
  discovery. Whether HA consumes discovery is an explicit owner decision,
  not a default (duplicate entities vs. official integration; control
  entities are HA writes waiting to happen). Default: do not integrate.
- RTSP: `rtsp://127.0.0.1:8554/<device_id>_live` (locally generated
  credentials in mode-600 config). **Known gap:** go2rtc currently binds
  all interfaces on 8554/1984 in the reference deployment — lockdown to
  localhost (config or firewall, asserted by `install.sh check-binds`)
  is P0 before Path B is called done. Auth web UI (55123) binds all
  interfaces while running: only during the owner's auth window, never
  left up, never public, and only on a page verified reachable by the
  owner before they are sent to it.

## Install / reconstitution

Home/workspace persists; system unit directories may not. So: canonical
code, units, models, and vendor deps live in the workspace; `install.sh`
is idempotent and re-stages the ring-mqtt bridge after VM replacement
(re-clone pinned ring-mqtt, npm install, re-fetch go2rtc, re-apply proxy
patches, reinstall user units, restore token file if staging emptied it).
Verify after repair: services active, broker bound to 127.0.0.1 only
(`ss`), discovery messages flowing, a new clip ingested + classified via
Path A, healthcheck green. A repair that wipes credentials is a failed
repair — prove token preservation before asking the owner to
re-authenticate.

Publication note: this folder ships the manifest, docs, example config,
and the sanitized bridge staging script. The ingest daemon, broker, and
capture code still need a site-sanitization pass (names/ids/paths out)
before they belong in a public repo — docs/manifest first, code second.
Do not present `install.sh` alone as a complete install of Path A.

## Safety / approval ladder

Observe -> suggest -> approve, per change; an approval covers only itself.
- **Observe (default, running):** ingest, classify, stitch, digest,
  shadow alerting (log would-push decisions, send nothing).
- **Alerting graduation:** separate owner approval after the criteria
  above are met and reviewed. No real pushes on shadow evidence alone.
- **Approve every time:** camera settings (motion, lights, siren, modes),
  HA writes of any kind, enabling HA MQTT discovery, widening any network
  bind, retention changes that delete Tier 0/1.
- Cameras are sensors, not oracles: never report a person/package/vehicle
  the deterministic layer didn't detect; "no detection" != "nothing
  there". No face-recognition templates, no third-party upload of imagery.

## Secrets handling

- Ring refresh token = password-equivalent (full account access until
  revoked). Lives only in mode-600 `data/ring-state.json`, written by
  ring-mqtt's own auth flow; owner enters password + authenticator-app
  2FA only into that flow — never chat, memory, repo, or shared docs.
  Secure vault / secure entry first; never a transient paste-in-chat
  workaround.
- RTSP credentials locally generated, mode-600 config, never printed.
  Signed clip URLs never logged/stored/repeated.
- Revocation: Ring Control Center -> Authorized Client Devices -> remove
  the ring-mqtt session; then delete the token file. Teardown verifies:
  no processes, no listening ports, no token on disk, no unknown
  authorized device. A written rotation/revocation runbook is an open
  item.

## Status (2027-01-02, honest)

Verified working:
- Path A polling stills + history-download MP4 clips since 2026-12-19
  (8/9 cameras; doorbell metadata-only). This is the working ingest path.
- Float32 detection; float16/float32 A/B on 96 frames identical.
- Cross-camera stitching; 202-event backfill since 2026-12-19.
- Shadow (log-only) alerting; graduation criteria defined, not yet met.
- ring-mqtt authentication + discovery (9 cameras + chime, 346 retained
  MQTT messages), localhost broker, token persistence across restarts.

Broken:
- MQTT motion/ding delivery over ring-mqtt — FCM egress blocked in the
  reference VM's proxy-only network; resubscribe churn every ~30s. No
  near-real-time claim until a controlled trigger test passes end-to-end.

Unproven / open:
- First RTSP capture and event->MP4 automation (blocked on the above).
- go2rtc bind lockdown (8554/1984 currently all-interfaces; P0).
- HA MQTT discovery decision (default: not integrated).
- Alerting graduation, archive policy, token rotation runbook,
  ingest/broker code sanitization for public release.
