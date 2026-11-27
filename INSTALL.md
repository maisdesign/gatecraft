# Installation — Gatecraft

Gatecraft is a folder of instructions and scripts that a coding agent loads as a skill. Installing it
means two things: keeping a Git clone of this repository somewhere, and making the agent's skills
folder point at the `gatecraft/` folder inside that clone.

## Requirements

- **Git**.
- **PowerShell 7** (`pwsh`), on every system: the skill's scripts are PowerShell, and the `.sh` files
  next to them only hand over to `pwsh`.
- **A coding agent with a real shell** that loads skills from a folder. These instructions use
  Claude Code's layout (`~/.claude/skills`).

Nothing else is needed in advance. `bd` (beads) and any multi-profile tooling are detected on first
use, and Gatecraft asks before installing anything.

What has actually been exercised: Windows 11 with PowerShell 7 and Git for Windows. The Linux and
macOS commands below are the direct equivalents and have **not** been run by the maintainers yet;
if one fails for you, that is a bug worth reporting.

## Let your agent do it

Paste this into your coding agent:

```text
Install the Gatecraft skill for me from https://github.com/maisdesign/gatecraft .
Rules: link, never copy; never overwrite or delete anything that already exists; install nothing
without asking me first; stop and tell me whenever a step does not go as described.
1. Check that `git` and PowerShell 7 (`pwsh`) are available. If one is missing, stop and tell me
   how to install it for my system.
2. Clone the repository into a folder I can keep (ask me where; suggest `src/gatecraft` in my home
   folder). If that folder already exists, stop and tell me what is in it.
3. Find the skills folder my agent loads: for Claude Code it is `.claude/skills` in my home folder,
   or `skills` inside the folder named by CLAUDE_CONFIG_DIR when that variable is set. If it
   already contains an entry called `gatecraft`, show me what it is and stop.
4. Create a link called `gatecraft` in that skills folder that points to the `gatecraft` folder
   inside the clone: a directory junction on Windows, a symbolic link on Linux and macOS.
5. Run `pwsh -NoLogo -NoProfile -File <link>/scripts/check-update.ps1` and show me its `status`.
   `up-to-date` is the expected answer.
6. Tell me to restart my agent sessions and then type /gatecraft inside a project. Do not run
   /gatecraft yourself and do not change any other setting.
```

## Do it by hand

Clone, link, check. The link is what lets the skill tell you when a newer version exists; a copied
folder cannot (see [Plain copy](#plain-copy-not-recommended)).

**Windows (PowerShell 7):**

```powershell
git clone https://github.com/maisdesign/gatecraft.git "$HOME\src\gatecraft"
New-Item -ItemType Directory -Force "$HOME\.claude\skills" | Out-Null
New-Item -ItemType Junction -Path "$HOME\.claude\skills\gatecraft" -Target "$HOME\src\gatecraft\gatecraft"
pwsh -NoLogo -NoProfile -File "$HOME\.claude\skills\gatecraft\scripts\check-update.ps1"
```

A junction needs no administrator rights.

**Linux and macOS:**

```sh
git clone https://github.com/maisdesign/gatecraft.git "$HOME/src/gatecraft"
mkdir -p "$HOME/.claude/skills"
ln -s "$HOME/src/gatecraft/gatecraft" "$HOME/.claude/skills/gatecraft"
pwsh -NoLogo -NoProfile -File "$HOME/.claude/skills/gatecraft/scripts/check-update.ps1"
```

The last command prints one JSON line; `"status":"up-to-date"` means the link works and the clone is
current. Then restart any open agent session (skills are loaded at startup) and type `/gatecraft`
inside a project.

To make the skill available to one project only, link it into `<project>/.claude/skills/` instead.

### Several agent profiles on one machine

Each profile loads skills from its own `<config-dir>/skills`. Give every profile its own link **to
the same clone**; do not give each one a copy, because copies drift apart without any signal (one
profile once ran a version several weeks old for days).

```powershell
New-Item -ItemType Junction -Path "<config-dir>\skills\gatecraft" -Target "$HOME\src\gatecraft\gatecraft"
```

```sh
ln -s "$HOME/src/gatecraft/gatecraft" "<config-dir>/skills/gatecraft"
```

If a profile already holds a real copy of the skill, remove that copy before creating the link.

### Plain copy (not recommended)

Copying the whole `gatecraft/` folder (not `SKILL.md` alone) into the skills folder also works, and
is the only option where Git is not available. A copy cannot know it is old: the update check
answers `not-a-checkout`, and `tests/Test-All.ps1` is meant to run inside a clone, not inside a
copy. Replace a copy with a link as soon as you can.

### Working on the skill itself

Edit in the clone, never in the skills folder: with a link they are the same files, with a copy
every edit lands in one place while sessions load the other. Check what a session really loads with
`Get-Item ~/.claude/skills/gatecraft | Select-Object LinkType,Target` on Windows or
`ls -l ~/.claude/skills/gatecraft` elsewhere.

## Verify

- `/gatecraft` appears among the commands: the skill is loaded.
- The first invocation in a project runs Step 0 (bootstrap discovery). It assumes nothing from
  another machine: profiles, paths and roles are discovered and confirmed again, and you are asked
  for the autonomy, hand-over and push policies before any work is dispatched.

## Updating

Nothing updates the skill automatically, and a plain copy can never tell it is stale. To see where
an installed skill stands, run the read-only check from the folder the profile actually loads:

```powershell
pwsh -NoLogo -NoProfile -File "$HOME\.claude\skills\gatecraft\scripts\check-update.ps1"
```

It prints one JSON line. `status` is one of:

- `up-to-date`;
- `behind` — with the missing commit subjects, the new dated changelog entries and the exact
  `update_command`;
- `ahead` or `diverged` — the checkout has local commits, so no fast-forward is offered;
- `not-a-checkout` — a plain copy, or a copy committed inside another repository: replace it with
  a link to a clone, see above;
- `no-upstream`, `git-missing`, `incomplete-history` (a shallow clone, or no shared history) or
  `fetch-failed` (offline, or the remote did not answer) — the check could not tell.

It writes nothing into the checkout — no pull, no ref, no index refresh: the upstream branch is
downloaded into a temporary folder and compared there. Hooks, fsmonitor, filters, credential
helpers and fetch settings configured in the checkout itself are not used; your own global Git and
SSH setup is used as it is, so a remote that needs checkout-local credentials reports
`fetch-failed`. Only the https, http, ssh, git and file transports are used, whatever the
environment allows. It does not look at uncommitted work in the checkout: a fast-forward-only pull
normally stops by itself if local changes are in the way (unless your Git is configured to
autostash). `update_command` is written for PowerShell or a POSIX shell, not `cmd.exe`. Removing
the temporary folder is best effort: a killed check, or a file still locked on Windows, can leave
a `gatecraft-update-check-*` folder in the temp directory, safe to delete.
Gatecraft runs the same check at the start of every orchestration session (Step 0.2) and reports
the result; it does not update itself.

To update, run this between sessions, in the clone the links point at:

```powershell
git -C "<path-to-git-checkout>" pull --ff-only
```

Sessions already running keep the text they loaded; restart them to pick up the new version. Read
the new entries in `gatecraft/references/changelog.md` to see what changed and why.

`tools/update-skill.ps1` is an optional unattended alternative for a clone you do not edit by hand.
Scheduled by you (for example a daily Windows scheduled task running it with `pwsh`), it
fast-forwards the checkout only when it is on branch `main` tracking `origin/main`, has no local
commits and no local or untracked files; anything else is logged as skipped. It logs to
`.gatecraft/update-skill.log` in the clone and exits 1 when a Git step fails. Nothing schedules it
for you, and it pulls without asking — use it only where a silent update between sessions is what
you want.

## Optional OmniRoute gateway on a new machine

Nothing about OmniRoute has to exist before installing this skill. On the first `/gatecraft`
invocation Step 0.2 observes whether a gateway is present and, when it is not, offers a pinned
official npm installation — only after showing the exact plan, and never from silence in unattended
mode. Declining is a first-class answer: Gatecraft stays fully usable on direct CLI profiles.

Installing is not the same as being usable. A fresh instance has no provider connected, so its
catalog is empty and every route through it fails. Run

```powershell
pwsh -NoLogo -NoProfile -File <gatecraft-root>/scripts/omniroute-session.ps1 onboarding
```

and follow the ordered `next_actions` it projects — typically change the default password, open the
local dashboard, connect at least one provider, create an API key, then retry readiness. Gatecraft
reports those steps and stops there: connecting providers, completing consent screens, and handling
API keys stay with you by design, and no key is ever written to the repository, a bead, or a
receipt. See [gatecraft/references/omniroute.md](gatecraft/references/omniroute.md) for the full
contract, including which providers are worth connecting (the dashboard's own list is the
authority; the upstream free-tier documentation has been observed to disagree with it).
