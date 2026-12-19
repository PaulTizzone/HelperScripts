# Update-ArchLinux

> [!NOTE]
> **Designed to follow [PostInstall-ArchLinux](PostInstall-ArchLinux.md)**, which installs it as the `update` command on a system built by [Install-ArchLinux](Install-ArchLinux.md). It is more flexible than the other two: it detects what is installed (AUR helper, Flatpak, fwupd, CachyOS and so on) and skips what is missing, so it can be used on Arch systems not set up by these scripts. It can't cover every possible configuration, so unusual setups may still run into issues.

**Summary:** a sequential updater for Arch Linux and CachyOS. It updates official repo packages (pacman), AUR packages (paru or yay) and Flatpaks (system and user) one after another, with optional extras: mirror refresh, firmware, orphan removal and package cache maintenance.

- **Script:** [Linux/ArchLinux/Update-ArchLinux.sh](../../../Linux/ArchLinux/Update-ArchLinux.sh)
- **Run as:** a normal user with `sudo` (never root)
- **Quick start:**

```bash
curl -fsSLo Update-ArchLinux.sh https://raw.githubusercontent.com/PaulTizzone/HelperScripts/main/Linux/ArchLinux/Update-ArchLinux.sh
bash Update-ArchLinux.sh --install   # installs the `update` command
update                               # opens the checkbox menu
```

---

## Details

## Requirements

- Arch Linux or CachyOS (not Bazzite or other Fedora Atomic systems)
- A normal user with `sudo` access. The script refuses to run as root, because AUR helpers won't run as root.
- Optional:
  - `paru` or `yay` for AUR updates
  - `flatpak` for Flatpak updates
  - `reflector` for the mirror refresh on Arch (CachyOS uses `cachyos-rate-mirrors`)
  - `fwupd` for firmware updates
  - `pacman-contrib` for cache trimming and `paccache.timer`

If one of these is missing, its step is skipped and the skip is logged.

## Install

```bash
curl -fsSLo Update-ArchLinux.sh https://raw.githubusercontent.com/PaulTizzone/HelperScripts/main/Linux/ArchLinux/Update-ArchLinux.sh
bash Update-ArchLinux.sh --install
```

This installs:

- **`/usr/local/bin/update`**, the command you run from the terminal
- **`/usr/share/applications/full-system-update.desktop`**, a "Full System Update" entry in the KDE menu for all users. It opens your default terminal, runs `update --full`, and waits for Enter at the end so you can read the summary.

To remove both, run `update --uninstall`. Logs are kept.

You can also run the script without installing it: `bash Update-ArchLinux.sh [switches]`.

## Usage

```
update [SOURCES] [EXTRAS] [OPTIONS]
```

With no switches, a checkbox menu opens. Use ↑/↓ (or j/k) to move, Space to toggle, Enter to run, and q or Esc to quit.

The menu lists the sources (all ticked by default) and the extras (all unticked). Whatever you tick in the menu is final: you won't be asked about extras again during the run. Ticking "Full update" selects or clears all three sources at once.

### Sources

| Switch | What it does |
|---|---|
| `-f`, `--full` | System, AUR and Flatpak. It does **not** include the extras. |
| `--system` | Refreshes the keyring (`archlinux-keyring`, plus `cachyos-keyring` on CachyOS), then runs `pacman -Syu`. |
| `--aur` | Updates AUR packages with `paru -Sua` or `yay -Sua`. If both helpers are installed, it pauses and asks which one to use. |
| `--aur:paru` | Same, using paru. If paru isn't installed, the choice is ignored (and logged). |
| `--aur:yay` | Same, using yay. If yay isn't installed, the choice is ignored (and logged). |
| `--flatpak` | Updates both system and user Flatpaks, then removes unused runtimes from both. |

### Extras

Extras are off by default. Each one runs only if you name its switch or tick it in the menu.

| Switch | What it does |
|---|---|
| `--mirrors` | Refreshes the mirror list first. On CachyOS this runs `cachyos-rate-mirrors`. On Arch it runs `reflector`, using `/etc/xdg/reflector/reflector.conf` if that exists; otherwise it picks the 20 most recent HTTPS mirrors worldwide, sorted by speed. The old list is backed up to `mirrorlist.bak`. Works on its own (`update --mirrors`). |
| `--firmware` | Runs `fwupdmgr refresh` then `fwupdmgr update`. It never reboots by itself. |
| `--orphans` | Lists orphaned packages and removes them with `pacman -Rns`. |
| `--clean-cache` | Runs `paccache -rk2`, keeping the last 2 versions of each package. |
| `--paccache-timer` | Enables `paccache.timer` (weekly cache trim) if it's disabled. |
| `--self-update` | Updates the installed `update` command from GitHub before anything else. See [Self-update](#self-update). |

If you run `update` with switches but without `-y`, you're asked about each relevant extra you didn't name, at the point in the run where it applies:

| Key | Meaning |
|---|---|
| `y` | Yes, this time only. |
| `n` or Enter | No, this time only. |
| `a` | Always: yes now, and every future run without asking. |
| `v` | Never: no now, and every future run without asking (ne**v**er, since `n` is taken). |

Always and Never are saved to `/etc/update-archlinux.conf` as plain `key=always` / `key=never` lines (keys: `mirrors`, `firmware`, `orphans`, `cache`, `timer`). The file is read as data, never executed. Saved answers also apply with `-y`. A switch or a menu choice overrides a saved answer for that run. Use `--reconfigure` to re-answer the questions (Yes/No there means "ask me each time") and `--reset-config` to delete the file.

- Mirrors are offered when system packages are selected.
- Firmware is offered when any source is selected and fwupd is installed.
- Orphans, cache trim and the timer are offered when system or AUR packages are selected (the timer only if it's currently disabled).
- Self-update is never offered. It only runs when you use the switch or tick it in the menu.

### Options

| Switch | What it does |
|---|---|
| `-y`, `--y`, `--noconfirm` | No prompts at all. pacman, the AUR helper and flatpak run non-interactively, and extras run only if you named their switches or saved them as Always. If both paru and yay are installed, paru is used. |
| `--pause` | Waits for Enter before closing. The KDE entry uses this. |
| `--reconfigure` | Asks every extras question again and updates the saved answers, then exits without updating anything. |
| `--reset-config` | Deletes `/etc/update-archlinux.conf`, so you're asked about extras again. |
| `--install` / `--uninstall` | Installs or removes the command and the KDE entry. |
| `-h`, `--help` | Shows the switch list. |
| `--version` | Shows the version. |

### Examples

```bash
update                          # checkbox menu
update --full                   # everything, with prompts
update --full -y                # everything, hands-free, no extras
update --system --aur           # repo + AUR
update --system --aur:paru      # repo + AUR via paru
update --flatpak -y             # Flatpaks only, silently
update --mirrors                # just refresh the mirror list
update --full --orphans --clean-cache --paccache-timer -y
update --self-update --full     # update this tool first, then everything
```

## Run order

Steps always run in this order, whatever order you type the switches in. Steps you didn't select are left out.

1. Self-update
2. Mirror refresh
3. System packages
4. AUR packages
5. Flatpak
6. Firmware
7. Orphans
8. Package cache trim
9. paccache.timer
10. Summary

Your sudo password is asked for once at the start, and kept fresh in the background so long AUR builds don't ask again. If one step fails, the rest still run. The summary shows each step as:

- ✔ done
- – nothing to do
- ↷ skipped
- ✘ failed

A reboot is recommended if the kernel, firmware packages, systemd, glibc, mesa, nvidia or microcode were updated. The command exits with status 1 if any step failed.

## Logs

Each run writes a log to `/var/log/update/update-<date>-<time>-<pid>.log`, and the last 10 logs are kept. Logs are readable without sudo. Each one records:

- who ran it and with which switches
- every command run
- warnings, errors and skipped steps, with the reason (e.g. `--firmware` requested but fwupd isn't installed)
- your answers to `[y/N]` prompts
- every package that changed, as old version → new version
- the final result of each step

Full pacman transaction detail is also in `/var/log/pacman.log`, as usual.

## Self-update

`--self-update` only works on the installed copy (`/usr/local/bin/update`). It does nothing when you run the script file directly. When it runs, it:

1. Downloads the latest script from `main` on GitHub (30-second timeout).
2. Checks that the download is genuinely this script and isn't broken: line 2 must be `# HelperScripts:Update-ArchLinux`, line 3 must be `# Version: x.y.z`, and the file must pass `bash -n`.
3. If the file differs from the installed copy, replaces it, refreshes the KDE entry, and restarts with the same choices. The run continues in the same log.

If anything fails (no network, validation failure), it logs a warning and carries on with the current version.

> [!WARNING]
> The checks confirm the download is the right file. They don't prove it's trustworthy. Signature verification is planned in [#6](https://github.com/PaulTizzone/HelperScripts/issues/6).

**For maintainers:** keep lines 2 and 3 of the script as they are, and bump the version on line 3 with every change.
