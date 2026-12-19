# HelperScripts

A collection of interactive sysadmin helper scripts (Bash, `dialog` TUIs), organised by platform then distribution, e.g. `Linux/ArchLinux/`.

## Documentation rules

Documentation is kept in three places. Update all of them whenever a script is added, changed, renamed or removed.

### Keep docs current

- Every commit that changes a script's behaviour, options, prompts, command names, file paths or output also updates its docs page (and the README row if the summary changed), in the same commit. The docs must always describe the latest version of each script.
- No changelog: describe what the script does now. Replace or remove outdated text instead of adding "changed in" notes (a short migration note is fine when users of an older version need to act or will see something happen, e.g. a renamed command).
- When a change touches another script's behaviour (e.g. PostInstall installs Update-ArchLinux), check and update that script's messages and docs too.

### `docs/` mirrors the script tree

- Every script has exactly one `.md` file at the same relative path under `docs/`, named after the script without the extension.
  Example: `Linux/ArchLinux/Update-ArchLinux.sh` → `docs/Linux/ArchLinux/Update-ArchLinux.md`.
- Each page has this structure:
  1. `# <Script name>`
  2. A short **summary** at the top: a one-paragraph description, a link to the script, who/what to run it as, and a quick-start command.
  3. A `---` rule, then `## Details` with everything else (requirements, options, phases, logs, notes).
- Link between pages and to the script with relative paths.
- Document behaviour that was verified in the script. Do not guess.

### `README.md` is an index only

- Badges and the AI disclaimer at the top.
- Then a `## Documentation` section: heading per parent folder (`### Linux`), subheading per subfolder (`#### ArchLinux`), and under each a table with columns `Document` and `Summary`.
- Each row links to the page in `docs/` and has a one-line summary of a few words. No instructions or usage live in the README.

### Script headers

- Each script's header comment points to its docs page.
- `Update-ArchLinux.sh` has self-update markers: keep line 2 (`# HelperScripts:Update-ArchLinux`) as is and bump the version on line 3 with every change to that script.

## Git workflow

Do not commit work in progress to `main`.

1. Create a branch per script, or per set of scripts that work together (e.g. `Install-ArchLinux` and `PostInstall-ArchLinux`), while the work is in progress. Name it after the script or group, e.g. `update-archlinux`, `arch-installer`, or `docs/<topic>` for documentation-only work.
2. Commit to that branch as the work progresses.
3. Once the script is tested and complete, merge the branch into `main`.
4. Only commit, push or merge when the user asks.

Include the matching `docs/` and `README.md` changes on the same branch as the script change.

## Checks

CI (`.github/workflows/lint.yml`) runs `bash -n` and ShellCheck (errors fail the build) on every `*.sh`. Run `bash -n <script>` and `shellcheck --severity=error <script>` before finishing.

## Script conventions

- `set -uo pipefail`; `set -e` is intentionally not used because `dialog` returns non-zero on Back/Esc. Check failures explicitly.
- Configuration variables go at the top of each script.
