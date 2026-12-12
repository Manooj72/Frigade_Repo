"""Gatekeeper for the camera routes Home Assistant itself does not check per entity.

Home Assistant only checks that a request is logged in for these, not whether the user may read the
entity. The gatekeeper adds that check with the user's permission policy (the same rules as step 1:
see access.py), so a person can only fetch images and live video of entities they can see.

- HTTP: camera/image/media player proxies (snapshot, MJPEG, image entity, artwork)
- Websocket: camera/* and image/* commands that take an entity_id (HLS stream URL, WebRTC offer and
  candidates, capabilities, preferences)

Requests authenticated with an entity's own access token (?token=...) carry no user. Those tokens are
part of the entity's state, which Home Assistant only sends to users allowed to read it, and they rotate
every few minutes - the "copied link keeps working for a few minutes" risk of the plan.
"""

from __future__ import annotations

from collections.abc import Awaitable, Callable
import functools
import logging
import re
from typing import Any

from aiohttp import web

from homeassistant.auth.models import User
from homeassistant.auth.permissions.const import POLICY_READ
from homeassistant.components.http import KEY_HASS_USER
from homeassistant.components.websocket_api import const as ws_const
from homeassistant.core import HomeAssistant, callback

_LOGGER = logging.getLogger(__name__)

PROXY_PATH = re.compile(
    r"^/api/(?:camera_proxy|camera_proxy_stream|image_proxy|image_proxy_stream|media_player_proxy)"
    r"/(?P<entity_id>[a-z0-9_]+\.[a-z0-9_]+)"
)
GATED_WS_PREFIXES = ("camera/", "image/")
_GATED = "_vms_access_gated"


def may_read(user: User | None, entity_id: str) -> bool:
    """Return whether a logged-in user may read an entity (admins always)."""
    if user is None:
        return True  # entity access token: see module docstring
    return user.is_admin or user.permissions.check_entity(entity_id, POLICY_READ)


async def check_proxy_request(request: web.Request) -> None:
    """Raise 404 for a camera, image or media player proxy request the user may not read."""
    if (match := PROXY_PATH.match(request.path)) is not None and not may_read(
        request.get(KEY_HASS_USER), match["entity_id"]
    ):
        _LOGGER.warning(
            "Refused %s for %s: no access", request.path, request[KEY_HASS_USER].name
        )
        # Same answer as for an entity that does not exist: says nothing about other cameras
        raise web.HTTPNotFound


def _gate_route_handler(
    handler: Callable[[web.Request], Awaitable[web.StreamResponse]],
) -> Callable[[web.Request], Awaitable[web.StreamResponse]]:
    @functools.wraps(handler)
    async def gated(request: web.Request) -> web.StreamResponse:
        await check_proxy_request(request)
        return await handler(request)

    setattr(gated, _GATED, True)
    return gated


def _proxy_routes(hass: HomeAssistant) -> list[Any]:
    """The routes of the camera/image/media player proxy views."""
    return [
        route
        for resource in hass.http.app.router.resources()
        if PROXY_PATH.match(resource.canonical.replace("{entity_id}", "x.y"))
        for route in resource
    ]


@callback
def async_gate_http(hass: HomeAssistant) -> list[str]:
    """Wrap the proxy views' route handlers; safe to call again (idempotent).

    The web server is already running when integrations load, so a middleware can no longer be
    added; the views are registered when their integration loads, so this runs after every load.
    """
    wrapped = []
    for route in _proxy_routes(hass):
        if not getattr(route.handler, _GATED, False):
            route._handler = _gate_route_handler(route.handler)  # noqa: SLF001
            wrapped.append(f"{route.method} {route.resource.canonical}")
    return wrapped


def _gate(handler: Callable[..., Any]) -> Callable[..., Any]:
    @functools.wraps(handler)
    def gated(hass: HomeAssistant, connection: Any, msg: dict[str, Any]) -> Any:
        entity_id = msg.get("entity_id")
        if isinstance(entity_id, str) and not may_read(connection.user, entity_id):
            _LOGGER.warning(
                "Refused %s for %s on %s: no access", msg.get("type"), connection.user.name, entity_id
            )
            connection.send_error(msg["id"], "not_found", f"{entity_id} not found")
            return None
        return handler(hass, connection, msg)

    setattr(gated, _GATED, True)
    return gated


@callback
def async_gate_websocket(hass: HomeAssistant) -> list[str]:
    """Wrap every registered camera/image websocket command; safe to call again (idempotent).

    Commands are registered when their integration loads, so this runs after every component load.
    Open connections use the same handler table, so they are covered too.
    """
    handlers: dict[str, tuple[Callable[..., Any], Any]] = hass.data.get(ws_const.DOMAIN, {})
    wrapped = []
    for command, (handler, schema) in list(handlers.items()):
        if command.startswith(GATED_WS_PREFIXES) and not getattr(handler, _GATED, False):
            handlers[command] = (_gate(handler), schema)
            wrapped.append(command)
    return wrapped


@callback
def async_self_check(hass: HomeAssistant) -> bool:
    """Log an error if a part of the gatekeeper is not in place."""
    ok = True
    routes = _proxy_routes(hass)
    if open_routes := [
        f"{r.method} {r.resource.canonical}" for r in routes if not getattr(r.handler, _GATED, False)
    ]:
        _LOGGER.error("Camera access is NOT enforced for: %s", ", ".join(open_routes))
        ok = False
    if not any("camera_proxy" in r.resource.canonical for r in routes):
        _LOGGER.error("Camera access check: /api/camera_proxy route not found - Home Assistant changed?")
        ok = False
    handlers = hass.data.get(ws_const.DOMAIN, {})
    open_cmds = [
        c
        for c, (h, _) in handlers.items()
        if c.startswith(GATED_WS_PREFIXES) and not getattr(h, _GATED, False)
    ]
    if open_cmds:
        _LOGGER.error("Camera access is NOT enforced for: %s", ", ".join(sorted(open_cmds)))
        ok = False
    if "camera/stream" not in handlers:
        _LOGGER.warning("camera/stream is not registered yet - nothing to gate")
    return ok
