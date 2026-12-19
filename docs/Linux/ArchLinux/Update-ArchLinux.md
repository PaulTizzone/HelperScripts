# Update-ArchLinux

> [!NOTE]
> **Designed to follow [PostInstall-ArchLinux](PostInstall-ArchLinux.md)**, which installs it as the `update-archlinux` command on a system built by [Install-ArchLinux](Install-ArchLinux.md). It is more flexible than the other two: it detects what is installed (AUR helper, Flatpak, Oh My Zsh, rustup, pipx, uv, Distrobox, fwupd, Podman/Docker, CachyOS and so on) and skips what is missing, so it can be used on Arch systems not set up by these scripts. It can't cover every possible configuration, so unusual setups may still run into issues.

**Summary:** a sequential updater for Arch Linux and CachyOS. It updates official repo packages (pacman), AUR packages (paru or yay), Flatpaks (system and user), Oh My Zsh with its custom plugins, Rust toolchains (rustup), pipx apps, uv tools and Distrobox containers one after another (whichever are installed), with optional extras: mirror refresh, container updates (Podman and Docker Compose), firmware, orphan removal and package cache maintenance. Its checkbox menu remembers your choices.

- **Script:** [Linux/ArchLinux/Update-ArchLinux.sh](../../../Linux/ArchLinux/Update-ArchLinux.sh)
- **Run as:** a normal user with `sudo` (never root)
- **Quick start:**

```bash
curl -fsSLo Update-ArchLinux.sh https://raw.githubusercontent.com/PaulTizzone/HelperScripts/main/Linux/ArchLinux/Update-ArchLinux.sh
bash Update-ArchLinux.sh --install   # installs the `update-archlinux` command
update-archlinux                     # opens the checkbox menu (remembers your choices)
```

---

## Details

## Requirements

- Arch Linux or CachyOS (not Bazzite or other Fedora Atomic systems)
- A normal user with `sudo` access. The script refuses to run as root, because AUR helpers won't run as root.
- Optional:
  - `paru` or `yay` for AUR updates
  - `flatpak` for Flatpak updates
  - Oh My Zsh (and `zsh`), `rustup`, `pipx`, `uv` and `distrobox` for those updates
  - `reflector` for the mirror refresh on Arch (CachyOS uses `cachyos-rate-mirrors`)
  - `fwupd` for firmware updates
  - `podman` and/or `docker` (with the `docker-compose` plugin) for container updates
  - `pacman-contrib` for cache trimming and `paccache.timer`

If one of these is missing, its step is skipped and the skip is logged.

## Install

```bash
curl -fsSLo Update-ArchLinux.sh https://raw.githubusercontent.com/PaulTizzone/HelperScripts/main/Linux/ArchLinux/Update-ArchLinux.sh
bash Update-ArchLinux.sh --install
```

This installs:

- **`/usr/local/bin/update-archlinux`**, the command you run from the terminal
- **`/usr/share/applications/full-system-update.desktop`**, a "Full System Update" entry in the KDE menu for all users. It opens your default terminal with the checkbox menu, the same as running `update-archlinux` yourself (it runs `update-archlinux --pause`), and waits for Enter at the end so you can read the summary. If you quit the menu with q or Esc, the window closes straight away.

To remove both, run `update-archlinux --uninstall`. Logs are kept.

> [!NOTE]
> Versions before 1.2.0 installed the command as `/usr/local/bin/update`. It is renamed automatically by `--install` (which [PostInstall-ArchLinux](PostInstall-ArchLinux.md) phase 8 runs), or straight after the old command updates itself with `update --self-update`. The old file is only removed if line 2 shows it is this script, and the KDE entry is rewritten for the new name (and to open the menu). `--uninstall` removes the old name too.

You can also run the script without installing it: `bash Update-ArchLinux.sh [switches]`.

## Usage

```
update-archlinux [SOURCES] [EXTRAS] [OPTIONS]
```

With no switches (or only `--pause`), a checkbox menu opens. Use ↑/↓ (or j/k) to move, Space to toggle, Enter to run, and q or Esc to quit.

The menu lists the sources and then the extras. Items whose tool isn't installed are marked, for example "- not installed". Ticking "Full update" ticks every installed source, and unticking it clears every source. Whatever you tick is final for that run: you won't be asked about extras again during it.

**The menu remembers your choices.** Each tick starts from the saved choice in `/etc/update-archlinux.conf`: `always` is ticked and `never` is unticked. With nothing saved, installed sources are ticked and extras are unticked. When you press Enter, every item is saved, ticked as `always` and unticked as `never`, so the next menu opens the same way. Items whose tool isn't installed are only saved if you changed them, so installing a tool later still ticks it by default. Quitting with q, or pressing Enter with nothing ticked, saves nothing.

The same file holds the answers for switch runs (see [Extras](#extras)). Your menu choices for extras therefore also apply to switch runs such as `update-archlinux --full`: an extra you ticked runs without asking, and one you unticked is not offered. Saved choices for sources and self-update only set the menu's defaults; switch runs ignore them.

### Sources

| Switch | What it does |
|---|---|
| `-f`, `--full` | Every source below. System, AUR and Flatpak are always included (a missing AUR helper or Flatpak shows as skipped); the others are only included if they're installed. It does **not** include the extras. |
| `--system` | Refreshes the keyring (`archlinux-keyring`, plus `cachyos-keyring` on CachyOS), then runs `pacman -Syu`. |
| `--aur` | Updates AUR packages with `paru -Sua` or `yay -Sua`. If both helpers are installed, it pauses and asks which one to use. |
| `--aur:paru` | Same, using paru. If paru isn't installed, the choice is ignored (and logged). |
| `--aur:yay` | Same, using yay. If yay isn't installed, the choice is ignored (and logged). |
| `--flatpak` | Updates both system and user Flatpaks, then removes unused runtimes from both. |
| `--omz` | Updates Oh My Zsh (`$ZSH`, default `~/.oh-my-zsh`) with its own `tools/upgrade.sh`, then runs `git pull --ff-only` in every git-cloned plugin and theme under `$ZSH_CUSTOM/plugins` and `$ZSH_CUSTOM/themes` (default `~/.oh-my-zsh/custom`), such as `zsh-autosuggestions` or `powerlevel10k`. Oh My Zsh's own updater doesn't update those. A clone with local changes fails to fast-forward and is reported as failed. |
| `--rustup` | Runs `rustup update` (every installed toolchain). |
| `--pipx` | Runs `pipx upgrade-all`. |
| `--uv` | Runs `uv tool upgrade --all`. |
| `--distrobox` | Runs `distrobox upgrade --all`, which upgrades the packages inside every Distrobox container with that container's own package manager. Stopped containers are started for this. |

The Oh My Zsh, rustup, pipx, uv and Distrobox steps run as you (no `sudo`) and only touch your own user's installs. Each one checks that its tool is installed first; if you name its switch or tick it and it isn't installed, the step is skipped and the summary says why.

### Extras

Extras are off by default. Each one runs only if you name its switch or tick it in the menu.

| Switch | What it does |
|---|---|
| `--mirrors` | Refreshes the mirror list first. On CachyOS this runs `cachyos-rate-mirrors`. On Arch it runs `reflector`, using `/etc/xdg/reflector/reflector.conf` if that exists; otherwise it picks the 20 most recent HTTPS mirrors worldwide, sorted by speed. The old list is backed up to `mirrorlist.bak`. Works on its own (`update-archlinux --mirrors`). |
| `--containers` | Updates Podman containers and running Docker Compose projects. See [Containers](#containers). Works on its own (`update-archlinux --containers`). |
| `--firmware` | Runs `fwupdmgr refresh` then `fwupdmgr update`. It never reboots by itself. |
| `--orphans` | Lists orphaned packages and removes them with `pacman -Rns`. |
| `--clean-cache` | Runs `paccache -rk2`, keeping the last 2 versions of each package. |
| `--paccache-timer` | Enables `paccache.timer` (weekly cache trim) if it's disabled. |
| `--self-update` | Updates the installed `update-archlinux` command from GitHub before anything else. See [Self-update](#self-update). |

If you run `update-archlinux` with switches but without `-y`, you're asked about each relevant extra you didn't name, at the point in the run where it applies:

| Key | Meaning |
|---|---|
| `y` | Yes, this time only. |
| `n` or Enter | No, this time only. |
| `a` | Always: yes now, and every future run without asking. |
| `v` | Never: no now, and every future run without asking (ne**v**er, since `n` is taken). |

Always and Never are saved to `/etc/update-archlinux.conf` as plain `key=always` / `key=never` lines (keys: `mirrors`, `containers`, `firmware`, `orphans`, `cache`, `timer`). The file is read as data, never executed. Saved answers also apply with `-y`. A switch overrides a saved answer for that run. The menu also saves to this file (see [Usage](#usage)), and adds keys for the sources and self-update (`system`, `aur`, `flatpak`, `omz`, `rustup`, `pipx`, `uv`, `distrobox`, `selfupdate`). Use `--reconfigure` to re-answer the extras questions (Yes/No there means "ask me each time"), and `--reset-config` to delete the file. That also resets the menu to its defaults.

- Mirrors are offered when system packages are selected.
- Firmware is offered when any source is selected and fwupd is installed.
- Containers are offered when any source is selected and `podman` or `docker` is installed.
- Orphans, cache trim and the timer are offered when system or AUR packages are selected (the timer only if it's currently disabled).
- Self-update is never offered. It only runs when you use the switch or tick it in the menu.

### Options

| Switch | What it does |
|---|---|
| `-y`, `--y`, `--noconfirm` | No prompts at all. pacman, the AUR helper and flatpak run non-interactively, and extras run only if you named their switches or saved them as Always. If both paru and yay are installed, paru is used. |
| `--pause` | Waits for Enter before closing. The KDE entry uses it on its own, which opens the menu. |
| `--reconfigure` | Asks every extras question again and updates the saved answers, then exits without updating anything. |
| `--reset-config` | Deletes `/etc/update-archlinux.conf`, so you're asked about extras again and the menu goes back to its defaults. |
| `--install` / `--uninstall` | Installs or removes the command and the KDE entry. |
| `-h`, `--help` | Shows the switch list. |
| `--version` | Shows the version. |

### Examples

```bash
update-archlinux                          # checkbox menu (remembers your choices)
update-archlinux --full                   # every installed source, with prompts
update-archlinux --full -y                # every installed source, hands-free, no extras
update-archlinux --omz --rustup --pipx --uv   # just the user-level tools
update-archlinux --system --aur           # repo + AUR
update-archlinux --system --aur:paru      # repo + AUR via paru
update-archlinux --flatpak -y             # Flatpaks only, silently
update-archlinux --mirrors                # just refresh the mirror list
update-archlinux --containers             # just update containers
update-archlinux --full --containers -y   # everything plus containers, hands-free
update-archlinux --full --orphans --clean-cache --paccache-timer -y
update-archlinux --self-update --full     # update this tool first, then everything
```

## Run order

Steps always run in this order, whatever order you type the switches in. Steps you didn't select are left out.

1. Self-update
2. Mirror refresh
3. System packages
4. AUR packages
5. Flatpak
6. Oh My Zsh
7. rustup
8. pipx
9. uv tools
10. Distrobox
11. Containers
12. Firmware
13. Orphans
14. Package cache trim
15. paccache.timer
16. Summary

Your sudo password is asked for once at the start, unless sudo doesn't need one at that moment (cached credentials or a `NOPASSWD` rule). The credentials are kept fresh in the background so long AUR builds don't ask again. If one step fails, the rest still run. The summary shows each step as:

- ✔ done
- – nothing to do
- ↷ skipped
- ✘ failed

A reboot is recommended if the kernel, firmware packages, systemd, glibc, mesa, nvidia or microcode were updated. The command exits with status 1 if any step failed.

## Containers

Containers are never changed in place: a newer image is pulled and the container is recreated from it. The step only touches containers whose recreation is fully described somewhere, so nothing is guessed:

| Engine | What runs | What it covers |
|---|---|---|
| Podman | `podman auto-update`, for system containers (with `sudo`) and for your user's containers | Containers with the `io.containers.autoupdate` label, normally Quadlet or other systemd-managed containers. Podman restarts the systemd unit and rolls back to the old image if the unit fails to start. |
| Docker | `docker compose pull --ignore-buildable` then `docker compose up -d --no-deps`, per Compose project | Compose projects with at least one running container. Only the running services are pulled and recreated, so stopped services stay stopped. The project's directory, compose files and env files are read from the labels Compose puts on its containers. |

After updating, dangling (old, untagged) images are removed with `image prune -f` for each engine that was updated.

Left alone, and reported in the summary:

- Podman containers without the `io.containers.autoupdate` label. To opt one in, add `AutoUpdate=registry` to its Quadlet `.container` file, or `--label io.containers.autoupdate=registry` when it is created for a systemd unit.
- Standalone Docker containers started with `docker run`. Their run options aren't stored anywhere reusable, so they can't be recreated safely. Move them to a Compose file to have them updated.

Docker is used without `sudo` if your user can reach the daemon (the `docker` group), otherwise with `sudo`. If the daemon isn't running, or the Compose plugin (`docker-compose` package) isn't installed, Docker is skipped. A `docker` command provided by `podman-docker` is treated as Podman. The summary counts recreated containers (new container IDs).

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

`--self-update` only works on the installed copy (`/usr/local/bin/update-archlinux`). It does nothing when you run the script file directly. When it runs, it:

1. Downloads the latest script from `main` on GitHub (30-second timeout).
2. Checks that the download is genuinely this script and isn't broken: line 2 must be `# HelperScripts:Update-ArchLinux`, line 3 must be `# Version: x.y.z`, and the file must pass `bash -n`.
3. If the file differs from the installed copy, replaces it, refreshes the KDE entry, and restarts with the same choices. The run continues in the same log.

If anything fails (no network, validation failure), it logs a warning and carries on with the current version.

> [!WARNING]
> The checks confirm the download is the right file. They don't prove it's trustworthy. Signature verification is planned in [#6](https://github.com/PaulTizzone/HelperScripts/issues/6).

**For maintainers:** keep lines 2 and 3 of the script as they are, and bump the version on line 3 with every change.
