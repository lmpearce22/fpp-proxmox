# FPP Master on Proxmox VE

One-line setup script that creates a Debian 13 (Trixie) VM on Proxmox VE and installs
[Falcon Player (FPP)](https://github.com/FalconChristmas/fpp) 10.6 on it automatically,
ready to act as an FPP **Master**, with optional **USB audio passthrough**
(USB sound card / FM transmitter).

## Install

Run this as **root** in the Proxmox VE host shell:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/lmpearce22/fpp-proxmox/main/proxmox-fpp-master.sh)"
```

The script asks for the VM ID, name, storage, bridge/VLAN, DHCP or static IP, CPU, RAM,
disk, timezone and which USB device to pass through, then shows a summary before creating
anything. Press Enter to accept each default (2 cores, 2048 MB RAM, 32 GB disk,
`Australia/Adelaide`, DHCP).

For an FPP Master, a static IP (or a DHCP reservation on your router) is recommended so
the remotes can always find it.

## Attach a USB sound card later

If the USB sound card wasn't plugged in when the VM was created:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/lmpearce22/fpp-proxmox/main/proxmox-fpp-master.sh)" -- --attach-usb <VMID>
```

The `--` before `--attach-usb` is required so the option reaches the script.

## Non-interactive use

Add `-y` and any options after `--`, for example:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/lmpearce22/fpp-proxmox/main/proxmox-fpp-master.sh)" -- -y --static 192.168.1.50/24 --gateway 192.168.1.1 --usb 0d8c:0014
```

Run with `-- --help` to see all options.

## After the VM starts

1. First boot downloads, compiles and installs FPP 10.6. Allow roughly 10-30 minutes.
   The VM reboots itself when the install finishes.
2. Watch progress from the Proxmox console, or inside the VM with
   `sudo tail -f /var/log/fpp-install.log`.
3. Open the FPP web UI at `http://<VM-IP>/`.
   - Master: check the **FPP Mode** drop-up at the bottom of the page says **Player**, then
     open **Status/Control > MultiSync** and tick **Send MultiSync Packets**.
   - USB audio: **gear menu > FPP Settings > Audio/Video > Audio Output Device**.

## Notes

- Uses the Debian 13 **generic** cloud image (not genericcloud), because only the generic
  kernel includes `snd-usb-audio` and the USB drivers.
- FPP is installed with the official `FPP_Install.sh` in its default side-install mode, so
  it does not overwrite the hostname or the cloud-init network settings.
- The FPP project only officially supports its own OS images on Raspberry Pi and BeagleBone.
