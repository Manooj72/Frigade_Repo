# MindZen VMS + Home Assistant on a Windows PC

Frigate is Linux software, so on Windows it runs inside **WSL2** (Ubuntu in Windows, free, from Microsoft).
One script does everything: it installs WSL and Ubuntu, pulls the code from Git, installs Frigate and Home
Assistant, and starts them when Windows signs in.

## What each PC needs

| | Minimum | Better |
|---|---|---|
| Windows | 10 version 2004 (pages open on that PC only) | 11 version 22H2 or newer (other devices can open them too) |
| RAM | 8 GB | 16 GB |
| Free disk on C: | 40 GB + recordings | 200 GB, SSD |
| Processor | 64-bit Intel or AMD with virtualization switched on in the BIOS | Intel Core i5 8th generation or newer |
| Network | internet during the install, and the NVR reachable on port 554 | cable instead of Wi-Fi |

No NVIDIA card is needed. Without one, detection runs on the processor.

## Install

1. Sign in to Windows with the account that will stay signed in on this PC.
2. Right-click Start > **Terminal (Admin)** or **PowerShell (Admin)**, and paste:

   ```powershell
   Invoke-WebRequest https://raw.githubusercontent.com/Manooj72/Frigade_Repo/main/deploy/windows/setup.ps1 -OutFile "$env:USERPROFILE\vms-setup.ps1"
   ```

3. Test whether the PC is suitable (changes nothing):

   ```powershell
   powershell -ExecutionPolicy Bypass -File "$env:USERPROFILE\vms-setup.ps1" -Check
   ```

4. Install:

   ```powershell
   powershell -ExecutionPolicy Bypass -File "$env:USERPROFILE\vms-setup.ps1"
   ```

   - If it asks for a **restart**, restart and run the same command again.
   - Ubuntu asks for a new **user name and password**: choose them and write them down.
   - An editor opens for the **NVR address, user and password**. Keep the single quotes. Save with
     `Ctrl+O`, `Enter`; close with `Ctrl+X`.
   - The rest takes 30 to 60 minutes. Note the Frigate **admin password** printed near the end.

5. Open http://localhost:8971 (cameras) and http://localhost:8123 (Home Assistant).

## Connect Home Assistant to Frigate (once per PC)

1. Open http://localhost:8123 and create the owner account.
2. Show the MQTT password:

   ```powershell
   wsl -d Ubuntu-24.04 -u root -- cat /config/.mqtt_password
   ```

3. Settings > Devices & services > Add integration > **MQTT**: broker `127.0.0.1`, port `1883`, user
   `frigate`, and that password.
4. Add integration > **Frigate**: URL `http://127.0.0.1:5000`, user and password empty.
5. Reload the page. **VMS Videos** in the sidebar shows the camera events.

## Open it from other devices (Windows 11 22H2 or newer)

Create the Home Assistant owner account first, then:

```powershell
powershell -ExecutionPolicy Bypass -File "$env:USERPROFILE\vms-setup.ps1" -AllowNetwork
```

Other devices then use `http://<IP of this PC>:8971` and `:8123`. Both ask for a login. Do not forward these
ports on the internet router.

## Update a PC after a change in Git

Run the install command from step 4 again. It pulls from Git and keeps the settings, users and recordings.

## Different cameras on this PC

The config that gets installed is for **the 4 channels of the CP Plus NVR**. For another NVR or other
cameras, change the `cameras:` and `go2rtc:` parts in Settings > Configuration editor, and the same stream
addresses in `/opt/go2rtc/go2rtc.yaml` (live view). An update keeps the Frigate config, but writes
`/opt/go2rtc/go2rtc.yaml` again from `deploy/server/go2rtc.template.yaml`, so keep a copy of your version.

## Slow PC

Change these in Settings > Configuration editor, most effective first, and restart Frigate:

1. `semantic_search:` `enabled: false`
2. `cpplus_cam3:` `detect:` `width: 1280`, `height: 720` (number plates are then read less often)
3. `face_recognition:` `enabled: false`, and `lpr:` `enabled: false` where they are not needed
4. Turn off cameras this PC does not need (`enabled: false`)

## Good to know

- Everything starts when the Windows account **signs in**. After a power cut nothing records until then.
- Each PC starts fresh: users, recordings, faces and trained `Door` models are not in Git.
- Git is public. Passwords belong only in `server.env`, which Git ignores.

## If something does not work

| Problem | Try |
|---|---|
| Pages do not open | `wsl -d Ubuntu-24.04 -- systemctl status frigate frigate-nginx --no-pager` |
| Frigate log | `wsl -d Ubuntu-24.04 -u root -- journalctl -u frigate -n 100 --no-pager` |
| Home Assistant log | `wsl -d Ubuntu-24.04 -u root -- docker logs --tail 100 homeassistant` |
| "virtualization is off" | Turn on Intel VT-x or AMD SVM in the BIOS/UEFI |
| Cameras show 401 | Wrong NVR password. Too many tries lock the NVR account for a while |
| Forgotten admin password | Add `auth:` with `reset_admin_password: true` to `/config/config.yml`, restart Frigate, read the new one in the Frigate log, then remove it again |
