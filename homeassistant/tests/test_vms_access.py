"""Throwaway check of vms_access in an isolated Home Assistant (temp config dir, fake cameras/users)."""

import asyncio
import shutil
import sys
import tempfile

sys.path.insert(0, "/tmp/vmstest")  # holds custom_components/vms_access

from homeassistant import auth as ha_auth, loader
from homeassistant.auth.permissions.const import POLICY_CONTROL, POLICY_READ
from homeassistant.core import HomeAssistant
from homeassistant.helpers import (
    area_registry as ar,
    device_registry as dr,
    entity_registry as er,
    floor_registry as fr,
    label_registry as lr,
)

from custom_components.vms_access.access import AccessManager

FAILS = []


def check(label, got, want):
    ok = got == want
    print(f"  {'OK  ' if ok else 'FAIL'} {label}: {got}")
    if not ok:
        FAILS.append(label)


async def main():
    tmp = tempfile.mkdtemp()
    hass = HomeAssistant(tmp)
    hass.config.config_dir = tmp
    loader.async_setup(hass)
    from homeassistant import bootstrap
    from homeassistant.config_entries import ConfigEntries, ConfigEntry
    hass.config_entries = ConfigEntries(hass, {})
    assert await bootstrap.async_load_base_functionality(hass)
    hass.auth = await ha_auth.auth_manager_from_config(hass, [{"type": "homeassistant"}], [])

    # A fake Frigate config entry is not needed: devices only need identifiers, entities a platform
    entry = ConfigEntry(
        version=1, minor_version=1, domain="frigate", title="Frigate", data={}, source="user",
        options={}, unique_id=None, discovery_keys={}, subentries_data=None,
    )
    await hass.config_entries.async_add(entry)

    areas = ar.async_get(hass)
    kitchen = areas.async_create("Kitchen")
    bedroom = areas.async_create("Bedroom")
    devs, ents = dr.async_get(hass), er.async_get(hass)

    def camera(name, area):
        dev = devs.async_get_or_create(
            config_entry_id=entry.entry_id, identifiers={("frigate", f"{entry.entry_id}:{name}")}, name=name
        )
        devs.async_update_device(dev.id, area_id=area.id if area else None)
        cam = ents.async_get_or_create("camera", "frigate", f"{entry.entry_id}:camera:{name}",
                                       suggested_object_id=name, device_id=dev.id, config_entry=entry)
        sw = ents.async_get_or_create("switch", "frigate", f"{entry.entry_id}:switch:{name}_detect",
                                      suggested_object_id=f"{name}_detect", device_id=dev.id, config_entry=entry)
        return cam.entity_id, sw.entity_id

    cam1, sw1 = camera("cam1", kitchen)
    cam2, sw2 = camera("cam2", kitchen)
    cam3, sw3 = camera("cam3", bedroom)
    cam4, sw4 = camera("cam4", None)
    hass.states.async_set("light.hall", "on")
    hass.states.async_set("switch.coffee_machine", "on")  # non-Frigate entity in a Frigate domain
    hass.states.async_set("camera.doorbell_other_brand", "idle")

    owner = await hass.auth.async_create_user("Owner", group_ids=["system-admin"])
    owner.is_owner = True
    admin = await hass.auth.async_create_user("Ravi", group_ids=["system-admin"])
    kumar = await hass.auth.async_create_user("Kumar", group_ids=["system-users"])
    priya = await hass.auth.async_create_user("Priya", group_ids=["system-read-only"])

    print("Before vms_access: Kumar (normal user) reads cam3 ->", kumar.permissions.check_entity(cam3, POLICY_READ))

    m = AccessManager(hass)
    await m.async_load()
    m.async_set_assignment(kumar.id, areas=[kitchen.id], cameras=["cam3"])
    m.async_set_assignment(priya.id, cameras=["cam3"])
    await m.async_sync()

    print("Kumar: area Kitchen + single cam3")
    check("cam1 (Kitchen)", kumar.permissions.check_entity(cam1, POLICY_READ), True)
    check("cam2 (Kitchen)", kumar.permissions.check_entity(cam2, POLICY_READ), True)
    check("cam3 (single)", kumar.permissions.check_entity(cam3, POLICY_READ), True)
    check("cam4 (none)", kumar.permissions.check_entity(cam4, POLICY_READ), False)
    check("cam4 detect switch", kumar.permissions.check_entity(sw4, POLICY_CONTROL), False)
    check("cam1 detect switch control", kumar.permissions.check_entity(sw1, POLICY_CONTROL), True)
    check("light.hall control", kumar.permissions.check_entity("light.hall", POLICY_CONTROL), True)
    check("switch.coffee_machine control", kumar.permissions.check_entity("switch.coffee_machine", POLICY_CONTROL), True)
    check("other-brand camera", kumar.permissions.check_entity("camera.doorbell_other_brand", POLICY_READ), True)
    check("is_admin", kumar.is_admin, False)
    check("groups", [g.id for g in kumar.groups], [f"vms-user-{kumar.id}"])

    print("Priya: was Read only, single cam3")
    check("cam3 read", priya.permissions.check_entity(cam3, POLICY_READ), True)
    check("cam1 read", priya.permissions.check_entity(cam1, POLICY_READ), False)
    check("light.hall control (stays read only)", priya.permissions.check_entity("light.hall", POLICY_CONTROL), False)
    check("light.hall read", priya.permissions.check_entity("light.hall", POLICY_READ), True)

    print("Admin and owner see everything")
    check("admin cam4", admin.permissions.check_entity(cam4, POLICY_READ), True)
    check("owner cam4", owner.permissions.check_entity(cam4, POLICY_READ), True)

    print("Future camera added to Kitchen is included after re-sync")
    cam5, _ = camera("cam5", kitchen)
    await m.async_sync()
    check("Kumar cam5", kumar.permissions.check_entity(cam5, POLICY_READ), True)
    check("Priya cam5", priya.permissions.check_entity(cam5, POLICY_READ), False)

    print("Moving cam1's device out of Kitchen removes it")
    devs.async_update_device(ents.async_get(cam1).device_id, area_id=bedroom.id)
    await m.async_sync()
    check("Kumar cam1", kumar.permissions.check_entity(cam1, POLICY_READ), False)

    print("'Administrator' toggled off for Ravi in Settings > People -> managed, sees nothing assigned")
    await hass.auth.async_update_user(admin, group_ids=["system-users"])
    await m.async_sync()
    check("Ravi cam4", admin.permissions.check_entity(cam4, POLICY_READ), False)
    check("Ravi groups", [g.id for g in admin.groups], [f"vms-user-{admin.id}"])

    print("Ravi made admin again -> his VMS group is removed")
    await hass.auth.async_update_user(admin, group_ids=["system-admin"])
    await m.async_sync()
    check("Ravi cam4", admin.permissions.check_entity(cam4, POLICY_READ), True)
    check("group gone", f"vms-user-{admin.id}" in hass.auth._store._groups, False)

    check("self-check", m.async_self_check(await hass.auth.async_get_users()), True)

    print("Admin action vms_access.set_access")
    from homeassistant.core import Context
    from homeassistant.exceptions import Unauthorized
    from custom_components.vms_access import services
    from custom_components.vms_access.const import DOMAIN
    hass.data[DOMAIN] = m
    services.async_register(hass)
    res = await hass.services.async_call(
        DOMAIN, "set_access", {"person": "kumar", "areas": ["Bedroom"], "cameras": [cam4]},
        blocking=True, return_response=True, context=Context(user_id=owner.id),
    )
    check("owner sets Kumar to Bedroom + cam4", res["can_see"], ["cam1", "cam3", "cam4"])
    check("Kumar cam2 now", kumar.permissions.check_entity(cam2, POLICY_READ), False)
    try:
        await hass.services.async_call(
            DOMAIN, "set_access", {"person": "Kumar", "cameras": ["cam2"]},
            blocking=True, return_response=True, context=Context(user_id=kumar.id),
        )
        check("non-admin refused", False, True)
    except Unauthorized:
        check("non-admin refused", True, True)

    print("Gatekeeper: camera/image links (Kumar now: cam1, cam3, cam4; not cam2)")
    from aiohttp import web
    from aiohttp.test_utils import make_mocked_request
    from homeassistant.components.http import KEY_HASS_USER
    from custom_components.vms_access import gatekeeper

    async def ok_handler(request):
        return web.Response(text="image")

    # The real views' routes, on an already running (frozen) app like Home Assistant's
    from types import SimpleNamespace
    app = web.Application()
    for url in ("/api/camera_proxy/{entity_id}", "/api/camera_proxy_stream/{entity_id}",
                "/api/image_proxy/{entity_id}", "/api/states"):
        app.router.add_get(url, ok_handler)
    app.freeze()
    hass.http = SimpleNamespace(app=app)
    wrapped = gatekeeper.async_gate_http(hass)
    check("routes wrapped on frozen app", len(wrapped), 6)  # GET + HEAD for the 3 proxy URLs
    check("wrapping again is a no-op", gatekeeper.async_gate_http(hass), [])

    async def fetch(path, user):
        req = make_mocked_request("GET", path, app=app)
        if user is not None:
            req[KEY_HASS_USER] = user
        match = await app.router.resolve(req)
        try:
            return (await match.handler(req)).status
        except web.HTTPException as ex:
            return ex.status

    check("Kumar camera_proxy cam2", await fetch(f"/api/camera_proxy/{cam2}", kumar), 404)
    check("Kumar camera_proxy_stream cam2", await fetch(f"/api/camera_proxy_stream/{cam2}?interval=1", kumar), 404)
    check("Kumar image_proxy of cam2's device entity", await fetch(f"/api/image_proxy/{sw2}", kumar), 404)
    check("Kumar camera_proxy cam1", await fetch(f"/api/camera_proxy/{cam1}", kumar), 200)
    check("owner camera_proxy cam2", await fetch(f"/api/camera_proxy/{cam2}", owner), 200)
    check("access-token request (no user)", await fetch(f"/api/camera_proxy/{cam2}?token=abc", None), 200)
    check("other path untouched", await fetch("/api/states", kumar), 200)

    print("Gatekeeper: camera websocket commands")
    from homeassistant.components.websocket_api import const as ws_const
    calls = []

    def fake_stream(hass_, connection, msg):
        calls.append(msg["entity_id"])
        connection.send_result(msg["id"], {"url": "/api/hls/x/master_playlist.m3u8"})

    hass.data.setdefault(ws_const.DOMAIN, {})
    hass.data[ws_const.DOMAIN]["camera/stream"] = (fake_stream, None)
    hass.data[ws_const.DOMAIN]["camera/webrtc/offer"] = (fake_stream, None)
    hass.data[ws_const.DOMAIN]["frigate/events/get"] = (fake_stream, None)
    gatekeeper.async_gate_websocket(hass)
    gatekeeper.async_gate_websocket(hass)  # idempotent

    class Conn:
        def __init__(self, user):
            self.user, self.results, self.errors = user, [], []
        def send_result(self, msg_id, result=None):
            self.results.append(msg_id)
        def send_error(self, msg_id, code, message):
            self.errors.append(code)

    def ws(command, entity_id, user):
        conn = Conn(user)
        hass.data[ws_const.DOMAIN][command][0](hass, conn, {"id": 1, "type": command, "entity_id": entity_id})
        return "refused" if conn.errors else "allowed"

    check("Kumar camera/stream cam2", ws("camera/stream", cam2, kumar), "refused")
    check("Kumar camera/webrtc/offer cam2", ws("camera/webrtc/offer", cam2, kumar), "refused")
    check("Kumar camera/stream cam1", ws("camera/stream", cam1, kumar), "allowed")
    check("owner camera/stream cam2", ws("camera/stream", cam2, owner), "allowed")
    check("cam2 handler never ran for Kumar", calls.count(cam2), 1)  # only the owner's call
    check("non-camera command not wrapped here", getattr(hass.data[ws_const.DOMAIN]["frigate/events/get"][0], "_vms_access_gated", False), False)

    await hass.async_stop(force=True)
    shutil.rmtree(tmp, ignore_errors=True)
    print("\nRESULT:", "ALL PASSED" if not FAILS else f"FAILED: {FAILS}")


asyncio.run(main())
