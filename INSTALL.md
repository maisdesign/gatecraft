# Installation — Gatecraft

Contents of the archive:

- `gatecraft/` — the skill itself (SKILL.md + references/). The copyable unit is the **whole folder**, not SKILL.md alone. The slash command is always the folder name — `/gatecraft` needs nothing else installed.

## Single-profile machine (no CLAUDE_CONFIG_DIR / multi-CLI wrapper)

1. Copy `gatecraft/` into `~/.claude/skills/`
2. Restart any open Claude Code sessions (skills load at startup)

## Multi-profile machine (wrapper with a per-profile CLAUDE_CONFIG_DIR)

Each profile loads skills from its OWN `<config-dir>/skills` — a per-profile copy diverges
silently (lived lesson: one profile ran a stale 14k-word version for days).

1. Install the canonical copy as above in `~/.claude/skills/`
2. For EACH profile, create a junction instead of copying (no admin rights needed):

   ```powershell
   New-Item -ItemType Junction -Path "<config-dir>\skills\gatecraft" -Target "$HOME\.claude\skills\gatecraft"
   ```

3. If a profile already holds an old real copy of the skill, DELETE it before creating the junction.

## Developing the skill itself (editing in a separate git checkout)

If you're editing this skill's own source in a git clone that lives somewhere other than
`~/.claude/skills/gatecraft` (e.g. `C:\src\gatecraft\gatecraft`), step 1 above — "copy
into `~/.claude/skills/`" — creates a **second, silently divergent copy**: every edit lands in the
git checkout, but every session loads the plain copy, which never updates (lived: a full session
ran against a copy missing several same-day commits, discovered only when a diff was checked by
hand). Make `~/.claude/skills/gatecraft` itself a junction straight to the git checkout instead of
a real directory:

```powershell
Remove-Item -Recurse -Force "$HOME\.claude\skills\gatecraft"   # only if it's a real copy, not already a junction
New-Item -ItemType Junction -Path "$HOME\.claude\skills\gatecraft" -Target "<path-to-git-checkout>\gatecraft"
```

Per-profile junctions (step 2 above) then resolve straight through to the git checkout with no
extra step — a junction chain works the same as a direct one. Verify with
`Get-Item ~/.claude/skills/gatecraft | Select-Object LinkType,Target` before trusting that a
session is running current instructions, especially right after cloning fresh or moving the repo.

## Verify

- `/gatecraft` appears among the commands → skill loaded
- First invocation on a project: Step 0 (bootstrap discovery) runs; it assumes nothing from a
  previous machine — profiles, paths, and roles are rediscovered and reconfirmed.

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
  a junction to a clone, see above;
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

To update, run this between sessions, in the git clone the junctions point at:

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

## Prerequisites on the new machine

git, at least one CLI coding agent, a real shell. `bd` (beads) and the multi-profile tooling are
NOT needed in advance: Step 0 detects them and asks permission before installing.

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
