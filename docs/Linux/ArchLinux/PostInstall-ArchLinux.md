# PostInstall-ArchLinux

> [!NOTE]
> **Designed to follow [Install-ArchLinux](Install-ArchLinux.md).** This script expects a system set up the way that installer sets it up (systemd-boot with Unified Kernel Images, `/efi`, `/etc/cmdline.d/root.conf`, sbctl and the base packages). It can be run standalone, but may run into problems on a system configured differently.

**Summary:** a phase-based post-install wizard (`dialog` GUI) for a system built by [Install-ArchLinux](Install-ArchLinux.md). It sets up Secure Boot (sbctl) with LUKS/TPM2 auto-unlock, KDE Plasma, an AUR helper, zsh + Oh My Zsh, a firewall, printing, shell tweaks and the auto-updater.

- **Script:** [Linux/ArchLinux/PostInstall-ArchLinux.sh](../../../Linux/ArchLinux/PostInstall-ArchLinux.sh)
- **Run as:** root, on the installed system (not the live ISO)
- **Quick start:** it launches by itself on your first root login after the installer. To run it by hand:

```bash
bash /root/PostInstall-ArchLinux.sh              # phase menu
bash /root/PostInstall-ArchLinux.sh --all        # every phase in order
bash /root/PostInstall-ArchLinux.sh --phase 3    # a single phase
```

---

## Details

### Requirements

- A system installed by `Install-ArchLinux.sh`: systemd-boot with mkinitcpio Unified Kernel Images on `/efi`, btrfs or ext4, optionally LUKS2 (`sd-encrypt`, kernel command line in `/etc/cmdline.d/root.conf`). `sbctl`, `git`, `base-devel`, `pacman-contrib` and `sudo` should already be installed.
- Root, and internet access. `dialog` is installed automatically if missing.

### Options

| Option | What it does |
|---|---|
| *(none)* | Offers Secure Boot first (unless it is already done or skipped), then shows the phase menu. |
| `--phase <n>`, `-p <n>` | Runs one phase. |
| `--all`, `-a` | Runs every phase in order, asking Yes/No before each. |
| `--help`, `-h` | Shows usage and the phase list. |

In the menu, choosing a phase moves the default to the next one. `A` runs all phases and `Q` quits.

### Phases

| # | Phase | What it does |
|---|---|---|
| 1 | Secure Boot (sbctl) + LUKS/TPM2 auto-unlock | See [Phase 1](#phase-1-secure-boot-and-luks-tpm2). |
| 2 | KDE Plasma desktop | Checklist of packages: `plasma-meta`, `sddm`, `sddm-kcm`, `konsole`, `dolphin`, `ark`, `kate` and `kcalc` (on by default), plus `print-manager` and `firefox` (off). Enables `sddm.service` if SDDM is installed. |
| 3 | AUR helper | Builds `paru-bin` or `yay-bin` as your normal user (makepkg refuses root). Sudo is granted temporarily through `/etc/sudoers.d/99-postinstall-tmp` for the build, then removed. Then configures the helper, see [Phase 3](#phase-3-aur-helper). |
| 4 | zsh + Oh My Zsh | Installs zsh, clones Oh My Zsh and the plugins you choose, edits `~/.zshrc` and sets zsh as the user's default shell. |
| 5 | Firewall | Installs UFW (optionally with the GUFW front-end), sets deny incoming / allow outgoing, and enables it at boot. |
| 6 | Printing | Installs CUPS and optional extras, and enables the services. |
| 7 | Shell tweaks & paccache.timer | Enables `paccache.timer` and adds colour aliases to shell rc files. |
| 8 | Auto-updater | Downloads and installs [Update-ArchLinux](Update-ArchLinux.md) as the `update-archlinux` command. |
| 9 | Summary & reboot | Shows what is configured and offers to reboot. |

Phases that need a regular user (3, 4, 7 and 8) ask which one to use.

### Phase 1: Secure Boot and LUKS/TPM2

Secure Boot setup needs a reboot into firmware setup and another reboot to activate it, so this phase is a small state machine. Its state is stored between runs, and the script re-launches itself on the next root login (see [Auto-launch](#auto-launch)).

**Skipped automatically** if the system was not booted in UEFI mode or the firmware doesn't report Secure Boot support.

The flow depends on what the firmware reports:

1. **Firmware not in Setup Mode.** You're offered a reboot into firmware setup. There you clear or erase the Platform Key (often "Erase all Secure Boot keys" or "Reset to Setup Mode"), then boot back in.
2. **Setup Mode on, first-time setup.** The script:
   1. creates keys (`sbctl create-keys`) and enrols them with the Microsoft keys kept (`sbctl enroll-keys -m`)
   2. signs every EFI binary reported by `sbctl verify`
   3. reinstalls the kernel to prove the sbctl pacman hook signs the new UKI by itself
   4. runs `sbctl verify`, and refuses to reboot if anything is still unsigned
   5. offers to reboot, so the settings take effect
3. **After the reboot.** The script checks for all three of: sbctl installed with our keys enrolled, Setup Mode disabled, Secure Boot enabled. If they hold, it reports success and moves on to TPM2. If not, it offers retry, skip or back. If Secure Boot is still switched off in firmware, it asks you to enable it there.

You can choose **skip** at any prompt; it won't ask again (re-run phase 1 to set it up later).

**LUKS + TPM2 auto-unlock** runs only once Secure Boot is verified, and only when there is a LUKS device and a TPM 2.0 device (`/dev/tpmrm0`). Otherwise the reason is shown and it's skipped. If you decline the Secure Boot reboot, TPM2 is deferred, because binding the TPM before Secure Boot is active would have to be redone. To finish it later, reboot, log in as root and run phase 1 on its own: `bash /root/PostInstall-ArchLinux.sh --phase 1`. It verifies Secure Boot and then sets up TPM2. The reboot prompt and the message shown when the script exits both give this command.

It then:

1. installs `tpm2-tss` and `tpm2-tools`
2. asks which PCRs to bind:
   - `0+7`: firmware code and Secure Boot state (default; stricter, re-enrol after firmware updates)
   - `7`: Secure Boot state only (survives kernel and firmware updates)
3. offers to replace an existing TPM2 slot
4. asks for an existing LUKS passphrase and runs `systemd-cryptenroll`. The passphrase stays as a fallback.
5. adds `rd.luks.options=<uuid>=tpm2-device=auto` to `/etc/cmdline.d/root.conf`
6. rebuilds the UKIs (`mkinitcpio -P`) and re-signs them, but only if they are out of date: older than `/etc/cmdline.d/root.conf` (each UKI embeds the kernel command line) or older than the `tpm2-tss` install (`sd-encrypt` only adds the TPM2 libraries if `tpm2-tss` was installed when the image was built). If neither changed, for example when re-enrolling the TPM, the UKIs are left as they are. The kernel is not reinstalled here; that only happens once, as the signing test in Secure Boot setup.

If you later change Secure Boot keys or firmware, re-run phase 1 (`bash /root/PostInstall-ArchLinux.sh --phase 1`).

### Phase 3: AUR helper

After installing the helper you choose (or if it is already installed), the script:

- records the installed `-git` packages so their updates can be detected (`paru --gendb` or `yay -Y --gendb`)
- for yay, saves `--devel` as a default, so `-git` packages are checked for new commits on every update. paru's packaged config already does this.
- turns on `Color` in `/etc/pacman.conf`, which pacman, paru and yay all follow

If you choose "Skip", none of this is changed.

The helper also updates itself and every other AUR package, either directly or through [Update-ArchLinux](Update-ArchLinux.md).

### Phase 4: zsh plugins

| Choice | Default | Notes |
|---|---|---|
| `zsh-autosuggestions` | on | Suggests commands as you type |
| `zsh-syntax-highlighting` | on | Always placed last in the plugin list |
| `z` | on | Jump to frequent directories |
| `history-substring-search` | off | |
| `fzf` | off | Installs `fzf` |
| `powerlevel11k` | off | Prompt theme, see [Powerlevel11k](#powerlevel11k). |

Existing clones are left alone, so re-running is safe. The new shell takes effect at next login.

#### Powerlevel11k

[Powerlevel11k](https://github.com/Qaaxaap/powerlevel11k) is a Rust continuation of Powerlevel10k by a different author. It is alpha software and its config format can still change. Choosing it:

1. installs `ttf-meslo-nerd`. Set your terminal to a Nerd Font.
2. installs the AUR package `powerlevel11k` with your AUR helper (paru if both are installed), which compiles it from source and keeps it up to date afterwards. It runs as your normal user with the same temporary sudo access as phase 3. Build dependencies that weren't already installed (such as Rust) are removed afterwards. This step is skipped if `/usr/bin/p11k` exists. To follow the latest fixes instead, set `P11K_PKG` at the top of the script to `powerlevel11k-git`.
3. sets `ZSH_THEME=""` in `~/.zshrc` and adds a line at the top that starts `p11k`. Keep that line at the top. It does nothing if `p11k` is not installed, so zsh still starts.
4. offers to run `p11k configure`, which writes `~/.config/p11k/p11k.kdl`. Without it, the built-in `lean` theme is used.

If no AUR helper is installed, the phase 3 menu opens first. Choosing "Skip" there skips only Powerlevel11k. If the build fails, zsh stays set up with its current theme.

**Moving from Powerlevel10k:** its lines in `~/.zshrc` are commented out. `~/.p10k.zsh` and the theme clone are left in place but not used, and the old settings are not converted.

### Phase 5 to 7: other options

- **Firewall:** `gufw` (UFW + GUI), `ufw` (CLI only) or skip.
- **Printing** (checklist): `cups` (on), `cups-pdf` (off), `nss-mdns` (on; also installs and enables avahi and adds `mdns_minimal` to `/etc/nsswitch.conf`), `system-config-printer` (off). Add printers via `system-config-printer` or `http://localhost:631/`.
- **Shell tweaks** (checklist, all on by default): `paccache.timer`; colour aliases (`ls`, `diff`, `grep`, `ip`, `less`) appended once to root's and your user's `.bashrc`; the same in `.zshrc` if zsh is set up. The block is marked `# === Arch Shell Flavours ===`, so it is never added twice.

### Phase 8: auto-updater

Downloads `Update-ArchLinux.sh` from GitHub as your normal user and checks that line 2 is the expected marker and that it passes `bash -n`. It then runs `--install`, which adds the `update-archlinux` command (`/usr/local/bin/update-archlinux`) and a "Full System Update" KDE menu entry that opens its checkbox menu. If it's already installed, the latest version is reinstalled, and an install under the old name `update` is renamed.

### Auto-launch

The installer adds a login hook to `/root/.profile`. The hook runs the script on interactive root logins until it has finished successfully. It's tagged `ARCH-INSTALLER POSTINSTALL HOOK`.

- Completion is recorded by `/root/.postinstall_done`. The hook only runs while that file is absent.
- When a step needs a reboot part-way (Secure Boot), the script restores the hook, keeps a copy of itself at `/root/PostInstall-ArchLinux.sh` and removes the done file, so it resumes on the next login. The hook goes in whichever file a bash login shell actually reads first (`.bash_profile`, `.bash_login` or `.profile`), plus `.zprofile` if root uses zsh.
- Finishing with a reboot in phase 9 creates the done file, so it stops launching.

### Files and logs

| Path | Purpose |
|---|---|
| `/root/arch-postinstall.log` | Log of everything the script did |
| `/root/.postinstall_done` | Marks the wizard as finished |
| `/root/PostInstall-ArchLinux.sh` | The copy the login hook runs |
| `/var/lib/sbctl/keys` | sbctl Secure Boot keys |

### Notes

- `set -e` is deliberately not used. `dialog` returns non-zero on Back/Esc, which is normal flow here, so failures are checked explicitly.
- The temporary sudoers file used for AUR builds and the updater install is always removed afterwards. It grants your user passwordless sudo and sets `verifypw=any` for that user. Without that, `sudo -v` (used by AUR helpers and the updater) would still ask for your password, because your normal `wheel` rule needs one, and the prompt would be drawn over the progress window.
