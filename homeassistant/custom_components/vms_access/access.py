"""Who may see which Frigate camera, enforced through Home Assistant's permission groups.

Home Assistant only sends a user the entities their permission policy allows to read (states, live
updates, REST API). Every restricted user ("user" role) gets one group of their own, the only group
they are in, whose policy allows everything the built-in "Users" group did except the Frigate entities
(camera, sensors, switches, images, ...) of cameras that are not theirs. See _policy_for.

The group API is not public in Home Assistant, so the groups are written into the auth store directly
(hass.auth._store). async_self_check() verifies after every sync that Home Assistant still applies
them as expected.
"""

from __future__ import annotations

from dataclasses import dataclass
import logging
from typing import Any

from homeassistant.auth import models as auth_models
from homeassistant.auth.const import GROUP_ID_READ_ONLY
from homeassistant.auth.permissions.const import POLICY_READ
from homeassistant.core import HomeAssistant, callback
from homeassistant.helpers import (
    area_registry as ar,
    device_registry as dr,
    entity_registry as er,
)
from homeassistant.helpers.storage import Store

from .const import (
    FRIGATE_DOMAIN,
    GROUP_PREFIX,
    ROLE_ADMIN,
    ROLE_SUPER_ADMIN,
    ROLE_SYSTEM,
    ROLE_USER,
    STORAGE_KEY,
    STORAGE_VERSION,
)

_LOGGER = logging.getLogger(__name__)


@dataclass(frozen=True)
class Camera:
    """A Frigate camera as Home Assistant knows it."""

    camera: str  # Frigate camera name, as used in Frigate's URLs
    name: str
    device_id: str
    entity_id: str
    area_id: str | None

    def as_dict(self) -> dict[str, Any]:
        """Return the camera for the websocket API."""
        return {
            "camera": self.camera,
            "name": self.name,
            "device_id": self.device_id,
            "entity_id": self.entity_id,
            "area_id": self.area_id,
        }


def role_of(user: auth_models.User) -> str:
    """Return the VMS role of a Home Assistant user."""
    if user.system_generated:
        return ROLE_SYSTEM
    if user.is_owner:
        return ROLE_SUPER_ADMIN
    if user.is_admin:
        return ROLE_ADMIN
    return ROLE_USER


class AccessManager:
    """Keeps the assignments and turns them into permission groups."""

    def __init__(self, hass: HomeAssistant) -> None:
        """Initialize."""
        self.hass = hass
        self._store: Store[dict[str, Any]] = Store(hass, STORAGE_VERSION, STORAGE_KEY)
        # user id -> {"areas": [area ids], "cameras": [Frigate camera names], "read_only": bool}
        self._users: dict[str, dict[str, Any]] = {}

    # ------------------------------------------------------------------ storage
    async def async_load(self) -> None:
        """Load the assignments."""
        data = await self._store.async_load() or {}
        self._users = data.get("users", {})

    @callback
    def _async_save(self) -> None:
        self._store.async_delay_save(lambda: {"users": self._users}, 1)

    def assignment(self, user_id: str) -> dict[str, Any]:
        """Return a user's assignment (empty if none)."""
        entry = self._users.get(user_id, {})
        return {
            "areas": list(entry.get("areas", [])),
            "cameras": list(entry.get("cameras", [])),
            "read_only": bool(entry.get("read_only", False)),
        }

    @callback
    def async_set_assignment(
        self, user_id: str, areas: list[str] | None = None, cameras: list[str] | None = None
    ) -> None:
        """Replace a user's areas and/or single cameras."""
        entry = self._users.setdefault(user_id, {"areas": [], "cameras": []})
        if areas is not None:
            entry["areas"] = sorted(set(areas))
        if cameras is not None:
            entry["cameras"] = sorted(set(cameras))
        self._async_save()

    # ------------------------------------------------------------------ cameras
    @callback
    def cameras(self) -> dict[str, Camera]:
        """Return the Frigate cameras by Frigate camera name."""
        dev_reg = dr.async_get(self.hass)
        ent_reg = er.async_get(self.hass)
        cameras: dict[str, Camera] = {}
        for entity in ent_reg.entities.values():
            if (
                entity.platform != FRIGATE_DOMAIN
                or entity.domain != "camera"
                or entity.device_id is None
                or (device := dev_reg.async_get(entity.device_id)) is None
            ):
                continue
            # Camera devices are identified as (frigate, "<config entry id>:<camera name>")
            name = next(
                (
                    ident.split(":", 1)[1]
                    for domain, ident in device.identifiers
                    if domain == FRIGATE_DOMAIN and ":" in ident
                ),
                None,
            )
            if name is None or name in cameras:
                continue
            cameras[name] = Camera(
                camera=name,
                name=device.name_by_user or device.name or name,
                device_id=device.id,
                entity_id=entity.entity_id,
                area_id=device.area_id,
            )
        return cameras

    @callback
    def allowed_cameras(self, user: auth_models.User) -> set[str]:
        """Return the Frigate camera names a user may see."""
        cameras = self.cameras()
        if role_of(user) in (ROLE_SUPER_ADMIN, ROLE_ADMIN):
            return set(cameras)
        if role_of(user) != ROLE_USER:
            return set()
        entry = self.assignment(user.id)
        areas = set(entry["areas"])
        return {
            name
            for name, cam in cameras.items()
            if name in entry["cameras"] or (cam.area_id is not None and cam.area_id in areas)
        }

    @callback
    def can_view(self, user: auth_models.User | None, camera: str) -> bool:
        """Return whether a user may see a Frigate camera (by Frigate camera name)."""
        return user is not None and camera in self.allowed_cameras(user)

    # ------------------------------------------------------------------ policies
    @callback
    def _policy_for(self, user: auth_models.User, read_only: bool) -> dict[str, Any]:
        """Allow-list policy: Home Assistant merges policies with "most permissive wins" and does
        not accept False anywhere in a policy, so nothing can be denied explicitly - only left out.

        - domains without any Frigate entity (light, climate, ...): allowed as a whole
        - domains with Frigate entities (camera, sensor, switch, ...): every non-Frigate entity by
          entity id, plus the Frigate entities of the user's own cameras
        Anything not listed is refused.
        """
        ent_reg = er.async_get(self.hass)
        allowed_devices = {
            cam.device_id
            for name, cam in self.cameras().items()
            if name in self.allowed_cameras(user)
        }
        grant: Any = {POLICY_READ: True} if read_only else True

        frigate_entities = {
            e.entity_id: e for e in ent_reg.entities.values() if e.platform == FRIGATE_DOMAIN
        }
        frigate_domains = {e.domain for e in frigate_entities.values()}
        all_entity_ids = {s.entity_id for s in self.hass.states.async_all()} | set(
            ent_reg.entities.keys()
        )

        entity_ids: dict[str, Any] = {}
        domains: set[str] = set()
        for entity_id in all_entity_ids:
            domain = entity_id.split(".", 1)[0]
            if (frigate := frigate_entities.get(entity_id)) is not None:
                if frigate.device_id in allowed_devices:
                    entity_ids[entity_id] = grant
            elif domain in frigate_domains:
                entity_ids[entity_id] = grant
            else:
                domains.add(domain)
        return {
            "entities": {
                "entity_ids": dict(sorted(entity_ids.items())),
                "domains": {domain: grant for domain in sorted(domains)},
            }
        }

    async def async_sync(self) -> None:
        """Bring every user's permission group in line with the assignments."""
        store = self.hass.auth._store  # noqa: SLF001 - no public API for groups
        groups: dict[str, auth_models.Group] = store._groups  # noqa: SLF001
        users = await self.hass.auth.async_get_users()
        changed = False
        managed: set[str] = set()

        for user in users:
            group_id = f"{GROUP_PREFIX}{user.id}"
            if role_of(user) != ROLE_USER:
                continue
            managed.add(group_id)

            entry = self._users.setdefault(user.id, {"areas": [], "cameras": []})
            if "read_only" not in entry:
                # Remember once whether this person was "read only" before we took them over
                entry["read_only"] = any(g.id == GROUP_ID_READ_ONLY for g in user.groups)
                self._async_save()
            policy = self._policy_for(user, entry["read_only"])

            group = groups.get(group_id)
            if group is None:
                group = auth_models.Group(
                    name=f"VMS access: {user.name}", policy=policy, id=group_id
                )
                groups[group_id] = group
                changed = True
            elif group.policy != policy:
                group.policy = policy
                changed = True

            if [g.id for g in user.groups] != [group_id]:
                # Out of "Users" (allows everything) and into the user's own group only
                await store.async_update_user(user, group_ids=[group_id])
                _LOGGER.info("%s now gets cameras through group %s", user.name, group_id)
            else:
                user.invalidate_cache()

        # Groups of people who are now admins, system users or removed
        for group_id in [g for g in groups if g.startswith(GROUP_PREFIX) and g not in managed]:
            if not any(g.id == group_id for u in users for g in u.groups):
                del groups[group_id]
                changed = True
        user_ids = {u.id for u in users}
        for user_id in [u for u in self._users if u not in user_ids]:
            del self._users[user_id]
            self._async_save()

        if changed:
            store._async_schedule_save()  # noqa: SLF001
        self.async_self_check(users)

    @callback
    def async_self_check(self, users: list[auth_models.User]) -> bool:
        """Check that Home Assistant applies the groups as intended; log an error if not."""
        cameras = self.cameras()
        ok = True
        for user in users:
            if role_of(user) != ROLE_USER:
                continue
            allowed = self.allowed_cameras(user)
            for name, cam in cameras.items():
                can_read = user.permissions.check_entity(cam.entity_id, POLICY_READ)
                if can_read != (name in allowed):
                    ok = False
                    _LOGGER.error(
                        "Camera access is NOT enforced: %s %s read %s. A Home Assistant update"
                        " may have changed how permission groups work - check before use",
                        user.name,
                        "can" if can_read else "cannot",
                        cam.entity_id,
                    )
        return ok
