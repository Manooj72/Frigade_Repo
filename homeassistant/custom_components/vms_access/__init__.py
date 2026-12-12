"""VMS camera access: which Home Assistant user may see which Frigate camera.

Enable with one line in configuration.yaml:

    vms_access:
"""

from __future__ import annotations

from datetime import timedelta
import logging

from homeassistant.auth import EVENT_USER_ADDED, EVENT_USER_REMOVED, EVENT_USER_UPDATED
from homeassistant.const import EVENT_COMPONENT_LOADED, EVENT_HOMEASSISTANT_STARTED
from homeassistant.core import Event, HomeAssistant, callback
from homeassistant.helpers import (
    area_registry as ar,
    config_validation as cv,
    device_registry as dr,
    entity_registry as er,
)
from homeassistant.helpers.debounce import Debouncer
from homeassistant.helpers.event import async_track_time_interval
from homeassistant.helpers.typing import ConfigType

from . import gatekeeper, services, websocket
from .access import AccessManager
from .const import DOMAIN

_LOGGER = logging.getLogger(__name__)

CONFIG_SCHEMA = cv.empty_config_schema(DOMAIN)

_RESYNC_EVENTS = (
    EVENT_USER_ADDED,
    EVENT_USER_UPDATED,  # also fired when "Administrator" is toggled, which resets a user's groups
    EVENT_USER_REMOVED,
    er.EVENT_ENTITY_REGISTRY_UPDATED,
    dr.EVENT_DEVICE_REGISTRY_UPDATED,  # a camera device moved to another area
    ar.EVENT_AREA_REGISTRY_UPDATED,
)


async def async_setup(hass: HomeAssistant, config: ConfigType) -> bool:
    """Set up VMS camera access."""
    manager = AccessManager(hass)
    await manager.async_load()
    hass.data[DOMAIN] = manager

    debouncer = Debouncer(
        hass, _LOGGER, cooldown=1, immediate=False, function=manager.async_sync
    )

    @callback
    def _resync(_event: Event) -> None:
        hass.async_create_task(debouncer.async_call())

    # Gatekeeper (step 3): camera/image links and camera websocket commands
    gatekeeper.async_gate_http(hass)
    gatekeeper.async_gate_websocket(hass)

    @callback
    def _component_loaded(event: Event) -> None:
        # camera/image views and commands are registered when those integrations load
        gatekeeper.async_gate_http(hass)
        gatekeeper.async_gate_websocket(hass)
        _resync(event)

    @callback
    def _started(event: Event) -> None:
        gatekeeper.async_gate_http(hass)
        gatekeeper.async_gate_websocket(hass)
        gatekeeper.async_self_check(hass)
        _resync(event)

    for event_type in _RESYNC_EVENTS:
        hass.bus.async_listen(event_type, _resync)
    hass.bus.async_listen(EVENT_COMPONENT_LOADED, _component_loaded)
    hass.bus.async_listen_once(EVENT_HOMEASSISTANT_STARTED, _started)
    # Entities without a registry entry (YAML sensors without unique_id) fire no registry event; in
    # domains that also hold Frigate entities they stay hidden from restricted users until this runs
    async_track_time_interval(hass, _resync, timedelta(minutes=10))

    # Lock down right away (before the first dashboard loads), then again once everything has started
    await manager.async_sync()

    websocket.async_register(hass)
    services.async_register(hass)
    return True
