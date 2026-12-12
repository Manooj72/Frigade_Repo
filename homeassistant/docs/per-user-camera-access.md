# Per-user camera access (revised plan)

VMS (Frigate, backend) + Home Assistant (frontend). Revision of the 11 December 2026 draft, 12 December 2026.

**Setup:** Frigate only runs in the background. People use **Home Assistant's normal screens** (dashboards,
camera cards, the camera pop-up, the media browser, history). The VMS Videos page is a test page only.
So the lock lives **inside Home Assistant**, not in one page.

**Zones** = Home Assistant **areas** (Kitchen, Bedroom, …). One area holds several cameras.

## How the lock works

```
person logs in ──> Home Assistant ──> (1) HA's own permission rules: which camera entities the person
                                          receives at all (states, dashboards, REST API)
                                  ──> (2) gatekeeper: checks every camera route HA itself does not check
                                  ──> Frigate on 127.0.0.1:5000 (never reachable from the network)
```

## Roles

| Role | Who | Cameras | Manages access |
|---|---|---|---|
| Super admin | Home Assistant owner | all | yes, and makes or removes admins |
| Admin | Home Assistant "Administrators" | all | yes |
| User | everyone else (not system accounts) | only assigned | no |

A user sees = their single cameras + every camera in their areas (cameras added to an area later are included).
Many-to-many: a camera can belong to many users.

## The 6 points

1. **Roles and storage as Home Assistant permission rules.** The `vms_access` add-on stores assignments
   (areas, single cameras per user) and turns them into one Home Assistant permission group per user. Home
   Assistant then leaves out other cameras' entities when it sends states, live updates and REST data, so a
   blocked camera, its image token and its Frigate sensors and switches never reach that person.
   - Restricted users are taken out of the built-in "Users" group (which allows everything) and put in their
     own `vms-user-…` group. Everything that is not a Frigate entity stays allowed as before.
   - Rules are re-applied whenever a person, camera, device, area or assignment changes, including after
     someone toggles "Administrator" in Settings > People (which resets a person's groups).
   - Areas: a camera counts as being in an area through its **device** (Settings > Devices > the Frigate
     camera > Area). An area set only on the camera entity is not used by Home Assistant's rules.
2. **Gatekeeper for the routes Home Assistant does not check.** Same rules, checked per request:
   camera image and live video (`/api/camera_proxy…`, MJPEG, camera stream and WebRTC requests), history and
   logbook, the media browser (Frigate clips and recordings), the Frigate integration's links and commands
   (clips, snapshots, thumbnails, recordings, live video, events, the public notification links) and Frigate
   services and the Assist tool (export, create event, PTZ). A separate add-on, not edits in the Frigate
   integration: the installer replaces that integration's folder on every version change.
3. **Screens per user.** Each person's screen shows only their areas: a generated dashboard per user (or one
   dashboard grouped by area where blocked cameras do not appear).
4. **VMS Videos** leaves the plan. It stays as an admin-only test page.
5. **Access screen** for admins in Home Assistant: assign by person (areas + single cameras) and by camera
   (who can see it). People are still created in Settings > People. Changes apply right away.
6. **Close the VMS ports.** Port 5000 (no login) answers only on 127.0.0.1 (done by the server installer).
   Port 8971 (Frigate's own login, every camera) is closed to the network too, since nobody uses Frigate
   directly.

## Steps

| # | Step | Time |
|---|---|---|
| 1 | `vms_access`: roles, storage, permission groups, re-sync | 1½ days |
| 2 | Admin API for the Access screen (people, areas, cameras, assign by person and by camera, "my cameras") | ½ day |
| 3 | Gatekeeper: camera image, live video, stream, WebRTC | 1½ days |
| 4 | Gatekeeper: history, logbook, media browser, Frigate links, commands, services, Assist | 2½ days |
| 5 | Per-user dashboards | 1 day |
| 6 | Access screen (both views) | 1½ days |
| 7 | Close port 8971 to the network | ½ day |
| 8 | Test with an admin and two users sharing one camera; try every route around the lock | 1–2 days |
| | **Total** | **≈ 9–11 days** |

## Risks

- **Home Assistant updates.** Per-entity permission rules are not an officially supported feature and are not
  editable in Home Assistant's screens; the add-on writes them into Home Assistant's user store. The add-on
  checks at startup that the rules still behave as expected and logs an error if not. Test every update first.
- **A copied live-video link** keeps working for a few minutes.
- **Areas must be right.** A camera device in the wrong area means the wrong people see it.
- **Load.** Each person watching live adds load on the PC.

## Status

| Step | Status |
|---|---|
| 1 | done: `custom_components/vms_access`, installed by `install.sh`; checked with `tests/run-access-test.sh` (isolated Home Assistant, fake cameras and users) |
| 2 | written (`vms_access/info`, `set_user`, `set_camera`, `my_cameras`); checked end to end together with step 6 |
| 3 | done: `vms_access/gatekeeper.py` checks `/api/camera_proxy`, `camera_proxy_stream`, `image_proxy`, `image_proxy_stream`, `media_player_proxy` and every `camera/*` and `image/*` websocket command (stream, WebRTC offer and candidates, capabilities, preferences); checked with `tests/run-access-test.sh` and a startup self-check that logs an error if any of them is not covered |
| 4–8 | not started |

Note from step 3: Home Assistant's web server is already running when integrations load, so the
gatekeeper cannot add a web middleware; it wraps the route handlers of those views in place, after every
integration load (views appear when camera, image and media player load).

Note from step 1: Home Assistant policies can only allow, never deny ("most permissive wins", and a
`False` inside a policy is rejected). So a restricted user's group is an allow-list: domains without Frigate
entities as a whole, and in domains that also hold Frigate entities (camera, sensor, switch, …) every other
entity by id. Entities without a registry entry that appear later in those domains are allowed at the next
re-sync (within 10 minutes).
