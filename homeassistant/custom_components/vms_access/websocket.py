"""Websocket API for the Access screen (admins) and "my cameras" (everyone)."""

from __future__ import annotations

from typing import Any

import voluptuous as vol

from homeassistant.components import websocket_api
from homeassistant.core import HomeAssistant, callback
from homeassistant.helpers import area_registry as ar

from .access import AccessManager, role_of
from .const import DOMAIN, ROLE_SYSTEM, ROLE_USER


@callback
def async_register(hass: HomeAssistant) -> None:
    """Register the commands."""
    websocket_api.async_register_command(hass, ws_info)
    websocket_api.async_register_command(hass, ws_set_user)
    websocket_api.async_register_command(hass, ws_set_camera)
    websocket_api.async_register_command(hass, ws_my_cameras)


def _manager(hass: HomeAssistant) -> AccessManager:
    return hass.data[DOMAIN]


async def _people(hass: HomeAssistant) -> list[dict[str, Any]]:
    manager = _manager(hass)
    people = []
    for user in await hass.auth.async_get_users():
        role = role_of(user)
        if role == ROLE_SYSTEM:
            continue
        people.append(
            {
                "id": user.id,
                "name": user.name,
                "role": role,
                "active": user.is_active,
                **(manager.assignment(user.id) if role == ROLE_USER else {}),
                "can_see": sorted(manager.allowed_cameras(user)),
            }
        )
    return sorted(people, key=lambda p: (p["role"] != "super_admin", p["role"] != "admin", p["name"] or ""))


@websocket_api.websocket_command({vol.Required("type"): "vms_access/info"})
@websocket_api.require_admin
@websocket_api.async_response
async def ws_info(
    hass: HomeAssistant, connection: websocket_api.ActiveConnection, msg: dict[str, Any]
) -> None:
    """Everything the Access screen needs: people, areas, cameras, assignments."""
    connection.send_result(
        msg["id"],
        {
            "people": await _people(hass),
            "areas": [
                {"id": area.id, "name": area.name}
                for area in sorted(ar.async_get(hass).async_list_areas(), key=lambda a: a.name)
            ],
            "cameras": [
                cam.as_dict()
                for cam in sorted(_manager(hass).cameras().values(), key=lambda c: c.name)
            ],
        },
    )


async def _restricted_user(hass: HomeAssistant, connection, msg_id: int, user_id: str):
    user = await hass.auth.async_get_user(user_id)
    if user is None:
        connection.send_error(msg_id, "not_found", "No such person")
        return None
    if role_of(user) != ROLE_USER:
        connection.send_error(
            msg_id, "not_restricted", "Admins and the owner always see every camera"
        )
        return None
    return user


@websocket_api.websocket_command(
    {
        vol.Required("type"): "vms_access/set_user",
        vol.Required("user_id"): str,
        vol.Required("areas"): [str],
        vol.Required("cameras"): [str],
    }
)
@websocket_api.require_admin
@websocket_api.async_response
async def ws_set_user(
    hass: HomeAssistant, connection: websocket_api.ActiveConnection, msg: dict[str, Any]
) -> None:
    """Screen A: set a person's areas and single cameras."""
    manager = _manager(hass)
    if (user := await _restricted_user(hass, connection, msg["id"], msg["user_id"])) is None:
        return
    area_ids = {area.id for area in ar.async_get(hass).async_list_areas()}
    if unknown := [a for a in msg["areas"] if a not in area_ids]:
        connection.send_error(msg["id"], "invalid_area", f"Unknown area(s): {', '.join(unknown)}")
        return
    cameras = manager.cameras()
    if unknown := [c for c in msg["cameras"] if c not in cameras]:
        connection.send_error(msg["id"], "invalid_camera", f"Unknown camera(s): {', '.join(unknown)}")
        return
    manager.async_set_assignment(user.id, areas=msg["areas"], cameras=msg["cameras"])
    await manager.async_sync()
    connection.send_result(msg["id"], {"can_see": sorted(manager.allowed_cameras(user))})


@websocket_api.websocket_command(
    {
        vol.Required("type"): "vms_access/set_camera",
        vol.Required("camera"): str,
        vol.Required("user_ids"): [str],
    }
)
@websocket_api.require_admin
@websocket_api.async_response
async def ws_set_camera(
    hass: HomeAssistant, connection: websocket_api.ActiveConnection, msg: dict[str, Any]
) -> None:
    """Screen B: set which people get this single camera (access through areas is not changed)."""
    manager = _manager(hass)
    camera = msg["camera"]
    if camera not in manager.cameras():
        connection.send_error(msg["id"], "invalid_camera", f"Unknown camera: {camera}")
        return
    wanted = set(msg["user_ids"])
    users = [u for u in await hass.auth.async_get_users() if role_of(u) == ROLE_USER]
    if unknown := wanted - {u.id for u in users}:
        connection.send_error(
            msg["id"], "not_restricted", f"Not a restricted person: {', '.join(sorted(unknown))}"
        )
        return
    for user in users:
        cams = set(manager.assignment(user.id)["cameras"])
        new = cams | {camera} if user.id in wanted else cams - {camera}
        if new != cams:
            manager.async_set_assignment(user.id, cameras=sorted(new))
    await manager.async_sync()
    connection.send_result(
        msg["id"],
        {
            "can_see": sorted(
                u.id
                for u in await hass.auth.async_get_users()
                if role_of(u) != ROLE_SYSTEM and manager.can_view(u, camera)
            )
        },
    )


@websocket_api.websocket_command({vol.Required("type"): "vms_access/my_cameras"})
@websocket_api.async_response
async def ws_my_cameras(
    hass: HomeAssistant, connection: websocket_api.ActiveConnection, msg: dict[str, Any]
) -> None:
    """The caller's own cameras and the areas they are in."""
    manager = _manager(hass)
    user = connection.user
    allowed = manager.allowed_cameras(user)
    connection.send_result(
        msg["id"],
        {
            "role": role_of(user),
            "cameras": [
                cam.as_dict()
                for name, cam in sorted(manager.cameras().items(), key=lambda i: i[1].name)
                if name in allowed
            ],
        },
    )
