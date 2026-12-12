"""Admin action to assign cameras until the Access screen exists (Developer tools > Actions)."""

from __future__ import annotations

import voluptuous as vol

from homeassistant.core import HomeAssistant, ServiceCall, ServiceResponse, SupportsResponse, callback
from homeassistant.exceptions import ServiceValidationError
from homeassistant.helpers import area_registry as ar, config_validation as cv
from homeassistant.helpers.service import async_register_admin_service

from .access import AccessManager, role_of
from .const import DOMAIN, ROLE_USER

SERVICE_SET_ACCESS = "set_access"

SET_ACCESS_SCHEMA = vol.Schema(
    {
        vol.Required("person"): cv.string,
        vol.Optional("areas", default=[]): vol.All(cv.ensure_list, [cv.string]),
        vol.Optional("cameras", default=[]): vol.All(cv.ensure_list, [cv.string]),
    }
)


@callback
def async_register(hass: HomeAssistant) -> None:
    """Register the admin-only actions."""

    async def set_access(call: ServiceCall) -> ServiceResponse:
        manager: AccessManager = hass.data[DOMAIN]
        wanted = call.data["person"].strip().casefold()
        users = [
            u
            for u in await hass.auth.async_get_users()
            if not u.system_generated and wanted in (u.id.casefold(), (u.name or "").casefold())
        ]
        if len(users) != 1:
            raise ServiceValidationError(
                f"No single person called '{call.data['person']}' (use the name shown in Settings > People)"
            )
        user = users[0]
        if role_of(user) != ROLE_USER:
            raise ServiceValidationError(
                f"{user.name} is an admin or the owner and always sees every camera"
            )

        areas = ar.async_get(hass)
        area_ids = []
        for value in call.data["areas"]:
            area = areas.async_get_area(value) or areas.async_get_area_by_name(value)
            if area is None:
                raise ServiceValidationError(f"Unknown area '{value}'")
            area_ids.append(area.id)

        cameras = manager.cameras()
        by_entity = {cam.entity_id: name for name, cam in cameras.items()}
        camera_names = []
        for value in call.data["cameras"]:
            name = value if value in cameras else by_entity.get(value)
            if name is None:
                raise ServiceValidationError(
                    f"Unknown camera '{value}' (known: {', '.join(sorted(cameras))})"
                )
            camera_names.append(name)

        manager.async_set_assignment(user.id, areas=area_ids, cameras=camera_names)
        await manager.async_sync()
        return {"person": user.name, "can_see": sorted(manager.allowed_cameras(user))}

    async_register_admin_service(
        hass,
        DOMAIN,
        SERVICE_SET_ACCESS,
        set_access,
        schema=SET_ACCESS_SCHEMA,
        supports_response=SupportsResponse.OPTIONAL,
    )
