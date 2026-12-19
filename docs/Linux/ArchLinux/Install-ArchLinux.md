# Install-ArchLinux

**Summary:** an interactive Arch Linux installer with a `dialog` terminal GUI. It walks you through disk selection, optional LUKS2 encryption, filesystem choice, partitioning, mirrors, locale, user creation and boot setup. Nothing is hardcoded. The result is a UEFI system booting a Unified Kernel Image through systemd-boot.

- **Script:** [Linux/ArchLinux/Install-ArchLinux.sh](../../../Linux/ArchLinux/Install-ArchLinux.sh)
- **Run as:** root, from the Arch Linux live ISO, booted in UEFI mode, with a working internet connection
- **Quick start:**

```bash
curl -sSL https://raw.githubusercontent.com/PaulTizzone/HelperScripts/main/Linux/ArchLinux/Install-ArchLinux.sh | bash -
```

> [!WARNING]
> The chosen disk is wiped completely. Check the disk selection carefully.

After the reboot, log in as root and [PostInstall-ArchLinux](PostInstall-ArchLinux.md) launches automatically.

---

## Details

### Requirements

- Booted from the Arch ISO in **UEFI** mode (the script refuses to continue otherwise)
- Internet access (checked by pinging archlinux.org)
- Root. `dialog` is installed automatically if it is missing.

### Resulting layout

| Part | Details |
|---|---|
| Partition 1 | 1 GB EFI System Partition, FAT32, mounted at `/efi` |
| Partition 2 | Root filesystem: the rest of the disk, or a size (in GB) you choose |
| LUKS (optional) | Partition 2 is formatted as LUKS2 and the filesystem sits inside it |
| btrfs (default) | Subvolumes `@`, `@home`, `@log`, `@cache`, mounted with `noatime,compress=zstd` |
| ext4 | A single partition mounted as `/`, with `noatime` |
| Bootloader | systemd-boot, with Unified Kernel Images built by mkinitcpio into `/efi/EFI/Linux/` |
| Swap | zram (half of RAM, zstd) via `zram-generator` |

NVMe and MMC disks get `p1`/`p2` partition names automatically.

### How it works

The installer is a list of phases. It runs them in order, and any Back or failure drops you into a phase menu. The menu marks phases `[x]` done, `[>]` next and `[ ]` not yet reached. You can redo any finished phase, but you can't skip ahead of the next one. Changing the disk, LUKS or filesystem choice marks later phases as not done, since their results would be stale.

Everything is logged to `/tmp/arch-installer.log`, which is copied to `/mnt/root` at the end.

### Phases

| # | Phase | What it does |
|---|---|---|
| 1 | Prerequisites | Checks for UEFI (and 64-bit firmware) and internet access, and enables NTP. |
| 2 | Select Main Disk | Lists the disks and records your choice. |
| 3 | LUKS Encryption | Toggles LUKS2 and asks for the passphrase (entered twice). |
| 4 | Filesystem | Chooses btrfs (default) or ext4. |
| 5 | Partitioning | Wipes the disk, then creates the EFI and root partitions. Asks for an optional root size in GB. |
| 6 | Format & Mount | Formats the partitions, opens LUKS if used, creates the btrfs subvolumes and mounts everything under `/mnt`. |
| 7 | Mirrors | Picks a country (or any 2-letter code) and ranks the 20 fastest HTTPS mirrors with `reflector`. |
| 8 | Pacstrap | Installs the base system (see below). |
| 9 | fstab | Generates `/etc/fstab`. |
| 10 | Locale | Chooses locales (the first becomes the system language), extra locales, and the timezone. The console keymap comes from the `KEYMAP` setting in the script (default `us`). |
| 11 | Hostname + User | Sets the hostname and the root password, then creates a user in `wheel` (plus `users`, `storage`, `power`, `video`, `audio` and `render` where they exist). `wheel` has sudo with a password. |
| 12 | Initramfs + Kernel cmdline | Writes the mkinitcpio `HOOKS` (adds `sd-encrypt` for LUKS), the UKI preset and `/etc/cmdline.d/root.conf`. |
| 13 | Chroot | Inside the new system: sets the clock, enables `[multilib]`, runs `pacman -Syu`, enables services (NetworkManager, systemd-timesyncd, bluetooth, `fstrim.timer`), builds the UKIs and runs `bootctl install`. |
| 14 | Bootloader timeout | Writes `/efi/loader/loader.conf` (editor disabled). |
| 15 | Fetch Post-Install Script | Downloads [PostInstall-ArchLinux.sh](PostInstall-ArchLinux.md) to `/root` and adds a one-time login hook to `/root/.profile`. A failed download is a warning, not an error. |
| 16 | Review & Reboot | Shows a summary of your choices and offers to reboot. |

### Packages installed by pacstrap

`base linux linux-firmware cryptsetup base-devel pacman-contrib nano git unzip sbctl systemd-ukify networkmanager sudo openssh bluez bluez-utils dialog zram-generator`

Detected automatically:

- `intel-ucode` or `amd-ucode`, depending on the CPU
- `mesa` if an AMD GPU is present
- `btrfs-progs` if you chose btrfs

### Kernel command line and hooks

- **With LUKS:** `rd.luks.name=<uuid>=linux root=/dev/mapper/linux … rw quiet`, and the `sd-encrypt` hook.
- **Without LUKS:** `root=UUID=<uuid> … rw quiet`.
- **btrfs:** adds `rootflags=subvol=@`.

### Configuration

Defaults are variables at the top of the script: dialog size, hostname (`archlinux`), mirror country (`AU`), timezone (`Australia/Sydney`), keymap (`us`), mount options and the post-install URL.

### Notes

- `set -e` is deliberately not used. `dialog` returns non-zero on Back/Esc, which is normal flow here, so failures are checked explicitly.
- The LUKS passphrase is kept only in memory for the session.
