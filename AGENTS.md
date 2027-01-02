# AGENTS.md

What anyone, person or coding agent, needs to know to work in **this** repository.
`CLAUDE.md` only points here. Org-wide rules (tracking work on the board, when to stop and ask,
secrets, branches and commits, the end-of-run report) come from setkernel's central agent setup
(https://github.com/setkernel/hq/blob/main/docs/repo-standard.md); don't repeat them here.

## What this repo is
The centre of setkernel's agent setup: the `setkernel` Claude Code plugin and its marketplace, the
org rules (`rules/core.md` and `rules/index.md`), and the source of the server-managed settings.
Public on purpose so sessions and CI read it without credentials.

## Commands
```sh
# install:  nothing to install; needs POSIX sh, jq, diff; the tests also need git and make
#           (without make the verify-gate cases that run make check are skipped, with one "skip:" line); shellcheck for lint
# test:     bash tests/run.sh          (SHELL_UNDER_TEST=dash or "busybox sh" to try other shells)
# generate: bin/generate               (rewrites the generated files; commit them with the change)
# lint:     bin/generate --check
#           shellcheck -S warning bin/generate bin/check-core-paste plugins/setkernel/hooks/*.sh plugins/setkernel/skills/request-review/*.sh tests/run.sh
#           for f in .claude-plugin/marketplace.json plugins/setkernel/.claude-plugin/plugin.json plugins/setkernel/hooks/hooks.json plugins/setkernel/.mcp.json managed/*.json policy/versions.json; do jq empty "$f"; done
# plugin:   claude plugin validate . && claude plugin validate plugins/setkernel
#           (the root checks only the marketplace manifest, the plugin path its skills, agents and hooks;
#           the only expected warning is the missing `version`)
# try it:   a renamed copy (managed seats ignore --plugin-dir ./plugins/setkernel: the plugin is locked)
#           d=$(mktemp -d) && cp -R plugins/setkernel "$d/" && jq '.name = "setkernel-try"' plugins/setkernel/.claude-plugin/plugin.json >"$d/setkernel/.claude-plugin/plugin.json" && claude --plugin-dir "$d/setkernel"
```
CI (`.github/workflows/check.yml`) runs the tests, the drift check, ShellCheck, the JSON check and both plugin validations
on every PR and push to `main`. It runs the tests on both systems: `ubuntu-latest` (dash, GNU tools) and
`macos-latest` (its `/bin/sh` is bash 3.2, BSD tools), so a hook that breaks on a Mac fails CI.

## Deploy
No deploy workflow. Merging to `main` is the release: `plugin.json` has no `version`, so every
commit on `main` reaches every seat that has the plugin installed, through plugin auto-update. `managed/settings.json` only takes effect when Raghav pastes it into
the Claude org console. No secrets or Infisical values are involved.

## Layout
- `plugins/setkernel/`: the plugin: `skills/` (`verify`, `review-blockers`, `ship-pr`,
  `request-review` with its POSIX-sh helper, and the procedure skills `tracking`, `filing`, `merging`,
  `signing`, `version-holds`, `fonts`), `agents/` (`explorer`, `reviewer`), `hooks/` (POSIX sh:
  `session-context.sh`, the `SessionStart` context hook; `git-guard.sh`, the `PreToolUse` git guard;
  `d1-guard.sh`, the always-on `PreToolUse` D1 guard; `config-change.sh`, the `ConfigChange`
  settings-change audit; `verify-gate.sh`, the opt-in `Stop` verify gate; and the opt-in `Stop`
  check-evidence hook, with its `check-evidence.mjs`).
- `plugins/setkernel/.mcp.json`: vendor-hosted docs MCP servers only (Better Auth, Cloudflare Docs), no account, no
  write access (#116). On the VMs `strictPluginOnlyCustomization` loads MCP servers only from plugins, so a repo's
  `.mcp.json` doesn't reach them: an org-wide server belongs here.
- `.claude-plugin/marketplace.json`: the `setkernel` marketplace; lists the one plugin.
- `rules/core.md`: the core org rules (becomes `claudeMd` in managed settings); `rules/index.md`: the index the
  SessionStart hook prints, naming the procedure skills (`tracking`, `filing`, `merging`, `signing`, `version-holds`, `fonts`).
- `managed/settings.base.json`: hand-edited part of the managed settings (`permissions.deny`,
  marketplaces, enabled plugins: ours plus the vendors' own Svelte and Better Auth plugins, first-party only).
- `bin/generate`: builds the generated files below from those sources.
- `bin/check-core-paste` and `.github/workflows/rules.yml`: a PR that changes `rules/core.md` or `managed/settings.json`
  names its `owner` paste issue (`Paste: #N`); each new rules release on `main` is tagged `rules-<12 hex of its sha256>` with the digest in the message.
- `tests/run.sh`: tests for the generator, the session hook, the git guard, the verify gate, the D1
  guard, the transcript-check hook, the settings-change audit, the request-review helper and
  `bin/check-core-paste`.

## Traps and don't-touch
- Generated, never edit by hand: `managed/settings.json`, `rules/org-rules.md` (core plus index, which hq's runs fetch),
  `rules/org-rules.sha256`, `plugins/setkernel/policy/holds.md` and `plugins/setkernel/policy/index.md`.
  Edit the source, run `bin/generate`, commit both.
- This repo is public: no secrets, personal data or personas, ever. `rules/` names no private repo
  but hq: `tests/run.sh` fails on a `setkernel/<name>` outside its `allowed_repos` list (decision 0007).
- Hooks and scripts stay POSIX sh: the agent VMs have no Node. `bin/generate` avoids
  `$(cat <<HEREDOC)` because bash 3.2 (macOS `/bin/sh`) mis-parses it when the text holds an
  apostrophe.
- Org-wide denials go in `permissions.deny` in `managed/settings.base.json`. The git guard hook
  covers only git commands a text rule can't match; both are a speed bump, not a boundary (README).
  The other hook exception is `hooks/d1-guard.sh` (#18, Raghav's call): rules match literal case-sensitive text and can't
  see SQL, so remote D1 writes are denied by a `PreToolUse` hook. It has no env switch, so it applies to Bash on
  every seat with the plugin; keep the `d1 migrations apply` and `--file` denials in `permissions.deny` too.
  Denials only the agent VMs need (`gh pr merge`, `gh workflow run`, `tofu apply`/`destroy`, `wrangler secret`)
  go in setkernel/hq's `agents/vm/managed-settings.d/20-vm.json` instead (hq#373): the console binds the Macs too.
- The `PreToolUse` guards carry `"onFailure": "block"`: any exit but 0 (allow) or 2 (block) blocks every Bash
  call, so a guard must exit 0 on input it doesn't care about (`tests/run.sh` checks it).
- `allowManagedHooksOnly` is on: only managed and this plugin's hooks run, so a hook belongs here.
- Never put `forceLoginOrgUUID` in `managed/settings.base.json`. The agent VMs sign in with a
  `claude setup-token` token, which can only make model requests, so Claude can't check its org and refuses
  every run ("token could not be validated"). Pasted on 2026-11-01, it stopped every VM within minutes.
  Pin a person's own machine to the Team org with a device file instead. If the key is ever a
  `REPLACE_WITH_` placeholder, `bin/generate` leaves it out of `managed/settings.json` and prints a note.
- Keep `rules/core.md` within 1.5 KB and the SessionStart hook's output under 10,000 characters, and `rules/org-rules.md` within 80 lines
  (`tests/run.sh` fails past each; setkernel/hq#1521, #81): they load into every Claude session. A procedure goes in a skill the index names.
- Don't add a `version` to `plugin.json`; without it every commit on `main` is a release.
- A change to the plugin hits every seat on merge; test it here first.
