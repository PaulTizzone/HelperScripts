# HelperScripts

<p align="center">
  <a href="https://github.com/PaulTizzone/HelperScripts/actions/workflows/lint.yml"><img src="https://img.shields.io/github/actions/workflow/status/PaulTizzone/HelperScripts/lint.yml?branch=main&label=checks" alt="checks"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/PaulTizzone/HelperScripts" alt="GPL-3.0 licence"></a>
  <a href="https://github.com/PaulTizzone/HelperScripts/commits/main"><img src="https://img.shields.io/github/last-commit/PaulTizzone/HelperScripts" alt="Last commit"></a>
  <a href="#ai-disclaimer"><img src="https://img.shields.io/badge/code-AI--assisted-blueviolet" alt="AI-assisted code"></a>
</p>

> [!WARNING]
> Scripts in the WIP folder are a work in progress and should not be executed directly.

<a id="ai-disclaimer"></a>

> [!IMPORTANT]
> **AI Disclaimer.** The scripts in this collection (repository) were human-written (mostly by myself) and AI-refactored/optimised. Some AI tools — namely Qwen and Claude — were used for script enhancements and optimisations. All the original code and logic was human-written for sysadmin use and re-factored by AI for public and widespread ease-of-use.
> 
> All of the original scripts were typically human written as automations or in files intended to be run line-by-line depending on situation. AI Tools have enhanced and refactored this code to include checks and further automations to them all entirely with runnable wizards / guidance.

## Quick Installation

### Arch Linux Installation

Run the following command from a live Arch Linux installation ISO media:

```bash
curl -sSL https://raw.githubusercontent.com/PaulTizzone/HelperScripts/main/Linux/ArchLinux/Install-ArchLinux.sh | bash -
```

This fetches and runs the interactive Arch Linux installer with a `dialog` terminal GUI. It guides you through disk selection, LUKS encryption toggle, partitioning options, mirror/locale configuration, and user creation — no hardcoded values.

#### Running the Post-Install Script (Local)

After installation, the Post-Install script (`PostInstall-ArchLinux.sh`) configures your system with a second `dialog` GUI: desktop environment selection, AUR helper, zsh plugins, printing, firewall, and more. It runs **on first boot** inside your installed Arch Linux — not from the live ISO.

The script also supports interactive menu mode (default when no flags are given) and a run-all mode. A one-time auto-launch hook is injected into `/root/.profile` during installation so the script runs automatically on your very first root login.
