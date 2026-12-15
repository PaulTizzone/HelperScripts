# HelperScripts

<p align="center">
  <img src="https://img.shields.io/badge/%F0%9F%A4%AC_AI_Assisted-32CD32?style=for-the-badge" alt="AI Assisted">
</p>

> **Disclaimer:** The scripts in this repository were human-written and AI-refactored/optimised. Some AI tools — namely Qwen and Claude — were used for script enhancements and optimisations.

## Quick Installation

### Arch Linux Installation

Run the following command from a live Arch Linux installation ISO media:

```bash
curl -sSL https://raw.githubusercontent.com/PaulTizzone/HelperScripts/main/Linux/ArchLinux/Install-ArchLinux.sh | bash -
```

This fetches and runs the interactive Arch Linux installer with a `dialog` terminal GUI. It guides you through disk selection, LUKS encryption toggle, partitioning options, mirror/locale configuration, and user creation — no hardcoded values.

### Running the Post-Install Script (Local)

After installation, the Post-Install script (`PostInstall-ArchLinux.sh`) configures your system with a second `dialog` GUI: desktop environment selection, AUR helper, zsh plugins, printing, firewall, and more. It runs **on first boot** inside your installed Arch Linux — not from the live ISO.

**Manual execution on first boot:**

```bash
cd ~/HelperScripts/Linux/ArchLinux
chmod +x PostInstall-ArchLinux.sh
./PostInstall-ArchLinux.sh
```

**Or run a specific phase:**

```bash
./PostInstall-ArchLinux.sh --phase 1   # Secure Boot check
./PostInstall-ArchLinux.sh --phase 4   # AUR helper selection
./PostInstall-ArchLinux.sh --phase 9   # CUPS/printing services
```

**Or see help:**

```bash
./PostInstall-ArchLinux.sh --help
```

The script also supports interactive menu mode (default when no flags are given) and a run-all mode. A one-time auto-launch hook is injected into `/root/.profile` during installation so the script runs automatically on your very first root login.
