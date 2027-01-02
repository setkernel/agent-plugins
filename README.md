# setkernel agent-plugins

The org-wide layer for setkernel's AI agents. Public on purpose, so sessions and CI can read it
without credentials. **Never put secrets, personal data or personas here.**

Plan and decisions: [setkernel/hq PR #41](https://github.com/setkernel/hq/pull/41) (discussion
setkernel/hq#40); its "Amendments accepted by Raghav" section overrides the rest. Releases ship
from `main`; every merge needs Raghav's code-owner approval.

## What is here

| Path | What it is |
| --- | --- |
| `.claude-plugin/marketplace.json` | The `setkernel` marketplace. It lists one plugin. |
| `plugins/setkernel/` | The org plugin: skills `verify`, `review-blockers`, `ship-pr`, `request-review`, and the procedure skills `tracking`, `filing`, `merging`, `signing`, `version-holds`, `fonts`; subagents `explorer`, `reviewer`; POSIX-shell hooks: `session-context.sh` (`SessionStart` session context), `git-guard.sh` (the git guard, `PreToolUse` on Bash, see below), `d1-guard.sh` (a `PreToolUse` guard that denies remote D1 writes; always on: it has no env switch), `verify-gate.sh` (the opt-in `Stop` verify gate), the opt-in `Stop` transcript check (see below) and `config-change.sh` (the `ConfigChange` settings-change audit); `.mcp.json`: the vendor-hosted, account-free docs MCP servers no vendor plugin ships alone, Better Auth's and Cloudflare's (#116; servers that act on an account stay out). `plugin.json` has no `version`, so every commit on `main` is a release. |
| `rules/core.md`, `rules/index.md` | **The sources of the org rules** (#81). The core (at most 1.5 KB) is `claudeMd` in the managed settings; the index is printed into every session by the plugin's SessionStart hook and names the procedure skills (`tracking`, `filing`, `merging`, `signing`, `version-holds`, `fonts`). A repo's `AGENTS.md` header links to setkernel/hq's `docs/repo-standard.md`, not to these files. |
| `rules/org-rules.md`, `rules/org-rules.sha256` | Generated. The core plus the index, the rules seat runs and the Lead read, and its content digest (`sha256sum -c` in `rules/`). |
| `managed/settings.base.json` | Hand-edited part of the server-managed settings: the org `permissions.deny` list, the marketplaces and enabled plugins (ours, plus Svelte's official plugin from `sveltejs/ai-tools` and Better Auth's official skills from `better-auth/skills`, #116; both pinned to a reviewed commit), org-only hooks (`allowManagedHooksOnly`), merging with the VMs' policy file (`managedSourcesBehavior: "merge"`), login, update and retention policy, and the Claude Code telemetry `env` (metrics, events and traces by OTLP to sk-obs02's collector, which feeds OpenObserve; content redacted; setkernel/hq#90). |
| `managed/settings.json` | Generated. The draft JSON Raghav pastes into the Claude org console (server-managed settings). |
| `bin/generate` | The generator (POSIX sh + `jq`). |
| `bin/check-core-paste`, `.github/workflows/rules.yml` | The rules release (#81). On a PR, a change to `rules/core.md` fails unless the body names an open `owner` issue for the console paste (`Paste: #N`). On `main`, each new `rules/org-rules.md` gets an annotated tag `rules-<first 12 hex of its sha256>` whose message holds the full digest; hq's runs pin a tag and its digest. |
| `policy/versions.json` | **The one source of the org version holds** (today one: `phpcs-3`, PHP_CodeSniffer stays on 3.x). |
| `plugins/setkernel/policy/holds.md`, `plugins/setkernel/policy/index.md` | Generated. The holds as text and a copy of the rules index; the plugin's SessionStart hook prints both into every Claude session. |
| `tests/run.sh` | Tests for the generator, the session hook, the git guard, the verify gate, the D1 guard, the transcript-check hook, the settings-change audit, the request-review skill and `bin/check-core-paste`. |

In Claude Code the plugin's components are namespaced: `/setkernel:verify`, `setkernel:reviewer`.

## Change the org rules, the deny list or the plugin

1. Edit `rules/core.md` (at most 1.5 KB; a change to it needs Raghav's console paste: file an `owner` issue for it and put `Paste: #N` in the PR body), `rules/index.md`
   (the hook's whole output stays under 10,000 characters), a procedure skill,
   `managed/settings.base.json`, or the files under `plugins/setkernel/`.
2. Run `bin/generate`, then `tests/run.sh`. Commit the generated files with the change;
   `bin/generate --check` must print "generated files are current".
3. Validate the plugin: `claude plugin validate .` (the only expected warning is the missing
   `version`, which is deliberate).
4. After merge, plugin changes reach every seat through auto-update. A change to
   `managed/settings.json` only takes effect when Raghav pastes it into the org console.

Hooks stay POSIX shell: the agent VMs have no Node. Org-wide denials go in `permissions.deny`; the
git guard covers only the git commands a text rule can't pin down. The other hook, `hooks/d1-guard.sh`, denies remote `wrangler d1 execute` statements that write or change the schema, which permission rules can't match (SQL keywords are case-insensitive and spacing varies). Remote `--file` runs are denied in both places; `d1 migrations apply` is denied only by `permissions.deny`, which matches the `wrangler` and `npx wrangler` prefixes. The D1 guard also denies the wrangler commands that delete or roll back a live resource (`d1 delete`, `d1 time-travel restore` and the others in `permissions.deny`), including spellings a rule misses (`wrangler --config x d1 delete`). Unlike the verify gate, the D1 guard has no env switch: once merged it applies to Bash on every seat with the plugin.

## Guardrails, and their limits

- **`permissions.deny`** in the managed settings: force-push, deploy and remote-D1 commands, and the
  wrangler commands that delete or roll back a live resource (`delete`, `rollback`, `triggers deploy`,
  `d1 delete`, `d1 time-travel restore`, and `delete` for an R2 bucket, KV namespace, queue or Pages
  project), in the forms people type (any runner: `npx`, `pnpm`, `yarn`, `bunx`), secret files at any depth with the
  example files left open, home-directory credentials, and edits to shell startup files.
  A deny rule can't be carved out with `!`: the Bash sandbox reads `!.env.example` as a file of that name (#112). So the
  `.env.*` and `.dev.vars.*` rules are spelled to miss `example`: one pattern per letter that differs (not `e`, then
  not `x`, then not `a`) and one for anything after `example`. They use plain ranges, because `[!e]` and `[^e]` don't
  negate in the sandbox. Not denied either: a suffix that is just `e` or `ex`, or that starts `exa` without being
  `example` plus more (`.env.exam`), so don't name a secret file that way.
- **The git guard** (`plugins/setkernel/hooks/git-guard.sh`, `PreToolUse` on Bash) splits the
  command line and blocks a force push, a push to the default branch, deleting a remote branch,
  `git reset --hard` and `git clean -f`, however they are spelled (`git -C dir`, `sh -c`, aliases).
  With `SETKERNEL_GUARD_NO_PUSH=1` in the environment (sk-agent's runs) it blocks every push, in
  the spellings hq's `sk-push-guard` blocks too (`git send-pack`, `git subtree push`, an alias set
  in the same command line, a `git` word after any wrapper), and reads quotes and heredocs the way
  the shell does: a commit message, heredoc body or search pattern that only mentions a push
  passes, while `sh -c`, `eval`, `$(…)` and backticks are still read as commands (#43). The
  text that `bash <<<`, `eval`, `sh -c` and `env -S` run is read with its quotes and escapes
  decoded. Like `sk-push-guard`, it doesn't read a push inside another program's code
  (`python3 -c`, `perl -e`, `node -e`).
- **Guards fail closed**: the git guard and the D1 guard carry `"onFailure": "block"` in `hooks.json`
  (Claude Code 2.1.295 or later), so a guard that can't start, crashes, exits other than 0 or 2, or
  times out blocks the Bash call instead of letting it through (setkernel/hq#214, hq#332). A guard
  must therefore exit 0 on input it doesn't care about. The field has no effect on `Stop` hooks, so
  the verify gate doesn't carry it, and the `SessionStart` hooks can't block anything.
- **`allowManagedHooksOnly`**: only hooks from the managed settings and this plugin run, so the
  guard can't be switched off by a repo or user hook, and a repo's own hooks don't run.
  Side effects: it also blocks `/goal`, hooks in agent frontmatter and in a project's settings, and
  narrows `statusLine` to the managed settings. This plugin's hooks still run; a hook from a
  GitHub-sourced mod does not, nor does a user-scope hook.
- **Vendor marketplaces are pinned**: the Svelte and Better Auth entries set `ref` to a full commit SHA (needs
  2.1.324 or later), so a vendor's new commit reaches nobody until a PR here moves the SHA. Both list their plugin
  by relative path, so the pin covers the plugin's files; check that again when moving it. It does not cover what a
  plugin runs from elsewhere: Svelte's MCP server is `npx -y @sveltejs/mcp`, unpinned. Svelte's plugin sets a
  `version`, so a new pin reaches an installed copy only if that version changed too.
- **Version pin**: `requiredMinimumVersion` 2.1.345 stops an older Claude Code from starting
  (`minimumVersion` only limits updates). `autoUpdatesChannel` is `latest`, because `stable` still
  resolved to 2.1.292, below the minimum. A seat below 2.1.345 has to update by hand once. 2.1.345 is what auto
  mode needs from 16 February 2027. The
  Homebrew `claude-code` cask tracks stable and ignores `autoUpdatesChannel`, so it can't reach
  2.1.345 until stable does, and a Mac on it stops starting: before pasting the settings, switch
  those Macs to the `claude-code@latest` cask (`brew uninstall --cask claude-code && brew install
  --cask claude-code@latest`). There is no `requiredMaximumVersion` yet: no Claude Code hold
  exists, so Raghav sets one if he wants it.
- **`gh pr merge`, `gh workflow run`, `tofu apply`, `tofu destroy` and `wrangler secret`** are not
  denied here: the console settings bind the humans' Macs and Claude Lead too, and those keep merge
  and dispatch (Raghav, 2026-10-21, hq#332). The denies are VM-only and live in setkernel/hq's
  `agents/vm/managed-settings.d/20-vm.json` (hq#373), which applies alongside these settings because
  of `managedSourcesBehavior: "merge"`.
- **`pnpm deploy*`** is denied, which also blocks pnpm's built-in `pnpm deploy` (copying a workspace
  package, used in Docker builds).
- **To verify that policy reached a seat**, `OTEL_LOG_MANAGED_SETTINGS=1` (set in `env`) makes Claude
  Code log the managed settings it loaded; check that log. A denied command run in a session is the
  second check. This is the way to verify delivery on a VM (see the tracking issue for the result).
- The git guard splits command lines on newlines too, so a multi-line commit message, PR body or
  heredoc with a line that starts `git reset --hard` or `git clean -f` is blocked: reword the line.

### The OS sandbox, bypass mode and MCP servers (#103)
Rules that match command text are a speed bump. The OS sandbox is a wall, so every interactive session runs in it
(Raghav, 2026-12-03, setkernel/hq#2193; #89, #90):
- **`sandbox`**: Bash commands run in the OS sandbox (Seatbelt on macOS, bubblewrap and socat on Linux).
  `failIfUnavailable` stops the session instead of running unsandboxed when the sandbox can't start.
  `autoAllowBashIfSandboxed` runs sandboxed commands without a prompt, because the sandbox bounds them.
  `allowUnsandboxedCommands` is left at its default, `true`: Claude can ask to retry a command outside the sandbox,
  which goes through permissions (a prompt in Manual mode; auto mode's classifier can approve it). Don't write the
  default here: a managed `true` can't be turned off by a run's `--settings`, and unattended runs pass `false`.
- **`sandbox.network.allowedDomains`**: sandboxed commands reach only GitHub, the package registries (npm, Yarn,
  PyPI, crates.io, Go, Packagist), Infisical, the OTel collector, Cloudflare's API, Anthropic and the two docs MCP hosts.
  A command that needs another host prompts for it.
- **`sandbox.filesystem.denyRead`**: sandboxed commands can't read SSH keys or the cloud CLIs' credentials (`~/.ssh`,
  `~/.aws`, `~/.azure`, `~/.config/gcloud`, `~/.kube`, `~/.gnupg`, `~/.docker/config.json`). `gh` keeps `~/.config/gh`, so git's `gh` credential helper
  still works over HTTPS. Git over SSH from inside the sandbox doesn't: use HTTPS, or answer the prompt.
- **`allowManagedPermissionRulesOnly`**: only the allow, ask and deny rules here apply. A person's or a repo's own
  `permissions.allow` is ignored, so nobody widens the policy for themselves. The managed `permissions.allow` covers
  the safe inner loop so sessions don't drown in prompts: read-only git, `gh issue` and `gh pr` `view` and `list`,
  `make check`, `make check-diff` and the common test commands.
- **`permissions.disableBypassPermissionsMode: "disable"`**: `--dangerously-skip-permissions` and bypass mode are
  refused. Bypass mode turns off every prompt and deny rule. Unattended runs use auto mode instead (below).
- **`allowedMcpServers`**: only the listed MCP servers load: Svelte's plugin server (`svelte`) and the plugin's
  Better Auth and Cloudflare docs servers, by URL. A server someone adds with `claude mcp add` or a repo's
  `.mcp.json` does not load. This guards against a poisoned or swapped tool server.
  `allowManagedMcpServersOnly` reads the allowlist only from these managed settings, so a person's or a repo's own
  `allowedMcpServers` can't add a server to it.

**What changes for people:** Bash commands that stay in the repo and on the hosts above no longer prompt. A command
that reaches another host, or a file outside the sandbox's reach, prompts or fails. Your own allow rules and
MCP servers stop applying. To ask for an addition (a host, a command, an MCP server), open an issue in this repo:
name it, say what needs it, and add it to `managed/settings.base.json` in the PR. It takes effect once Raghav
repastes the console settings.

### Locks that belong in the VM policy file, not here
The console can't target groups, so anything placed there also binds the humans' Macs. These go in
the VM-only policy file (setkernel/hq#186); `managedSourcesBehavior: "merge"` in these settings makes
both apply (hq#333):
`strictPluginOnlyCustomization: ["hooks","mcp"]`, `crossSessionInbound: "refuse"`, model pinning
(`availableModels`, `availableModelsMatch: "exact"`, `deniedModels`, `maxEffortLevel`), unattended
mode as `--permission-mode auto --permission-prompts none` in place of
`--dangerously-skip-permissions`, and `autoMode.environment` plus a deny on pushing to `main`
(auto mode otherwise allows a push to any branch of the working repo).

### What this guards on a push to `main`, and what it can't
Platform probes (setkernel/hq#220, 2026-10-16 and 10-17; decision 0007's amendment, hq#259) show
that managed deny rules do not guard pushes to `main`, and that Claude's cloud sessions (Anthropic-
hosted and the self-hosted runner) push to `main` as the GitHub user `claude` through the platform's
git proxy, with the creator's access and no branch restriction. So:
- **Guarded here:** a push to the default branch from a local session or agent VM where this plugin's
  hook runs (the git guard) and `permissions.deny` applies. Both are speed bumps (below).
- **Not guarded here:** cloud sessions, and anything that doesn't run this plugin's `PreToolUse`
  hook. Keeping `main` safe there takes GitHub branch protection or rulesets on `main`, which don't
  depend on the client, not this repo. agent-plugins#23 therefore promises no main-branch guard
  beyond the local one.

### Do these settings reach the agent VMs?
Yes, confirmed on 2026-10-26 in the tracking issue: a managed deny rule blocked a command on a
VM, and all four VMs resolve the org's settings. So `managed/settings.json` (deny rules,
`allowManagedHooksOnly`, the version pin) reaches the VMs.

Earlier, on 2026-10-20, the VMs' `~/.claude/remote-settings.json` was 0 bytes (2 on one VM) and none
had `/etc/claude-code/managed-settings.json`; the 2026-10-26 result supersedes that.

Still open: whether the telemetry `env` keys apply at managed scope on the VMs. The 2026-10-26 check
covered deny rules and the resolved org settings, not those keys; verify with the
`OTEL_LOG_MANAGED_SETTINGS=1` log (above).

These are a speed bump against mistakes, not the security boundary. Bash rules and the guard match
command text, so a script, `/usr/bin/git`, a variable or `python -c` still gets past them, and
`Read` rules don't stop a program that opens the file itself
([Bash rule limits](https://code.claude.com/docs/en/permissions#bash-rule-limits)). The boundary
is the OS sandbox and keeping credentials out of the agent's reach: setkernel/hq#186.

The guard is a speed bump. In v4c the boundary for pushes is setkernel/hq#209, where agents get
triage access and push through the broker.

## Version holds

Some versions are held back org-wide until Raghav has tested the next one: PHPCS stays on 3.x for
WPCS. Each hold in `policy/versions.json` says what is held, why (with evidence) and what lifts it.
Repo-specific pins (for example an Expo-pinned set) stay in that repo's own config. There is no
Dependabot (2026-12-11, setkernel/hq#2440): a dependency is raised on purpose, in one PR, never past a hold.

`bin/generate` renders `plugins/setkernel/policy/holds.md`, which the SessionStart hook prints into
every session. The plugin auto-updates from `main`, so a merged change shows up in the next session.

Add, change or lift a hold: Raghav tests the new version (or the reason for a new hold is verified);
edit `policy/versions.json`, run `bin/generate` and `tests/run.sh`, open a PR; Raghav merges.

## The verify gate (Stop hook)

`hooks/verify-gate.sh` keeps a run from finishing while the repo's check fails (setkernel/agent-plugins#31).
It is off unless `SETKERNEL_VERIFY_GATE=1` is set in the session's environment, so it can be
canaried on one VM before it reaches every seat.

- On Stop it runs `make check` (or `SETKERNEL_VERIFY_CMD`) and, while it fails, blocks with the
  failing steps and their last output lines as the reason. No `check` target: nothing to gate.
  No `make` on the machine and no `SETKERNEL_VERIFY_CMD`: the check is not run, and the run
  stops with a note saying so.
- It blocks at most `SETKERNEL_VERIFY_GATE_MAX` times (3) in a row, then lets the run stop and
  shows the failure; a green check resets the count.
- It skips read-only runs: plan mode, the `explorer`, `reviewer`, `Explore` and `Plan` agents, and a
  session whose tree (untracked files included) is unchanged since SessionStart. A tree that
  already passed is not checked again.
- State (baseline, last green tree, block count, last log) lives in `CLAUDE_PLUGIN_DATA`.

## Check evidence (Stop hook)

`hooks/check-evidence.sh` keeps a run that changed files from finishing before a check passed
(setkernel/hq#2678). It is off unless `SETKERNEL_CHECK_EVIDENCE` names a file for its count of
blocks; hq's `assign.yml` sets it for issue and changes runs.

- A hook runs outside the sandbox, so this one runs none of the repo's code. It reads the
  transcript: after the last `Edit` or `Write`, a Bash command that runs a repo's checks
  (`make check`, `npm test`, `node --test`, a `tests/*.sh` file and the like) must have passed.
- While none has, it blocks with one line saying so, at most 3 times in a row; then the run stops
  with a note. A pass sets the count back.
- A run that edited nothing is never blocked. No `node`, or a transcript it can't read: the run stops.
- It saves a review round on a red PR; CI and the gate still decide the merge.

## The settings-change audit (ConfigChange hook)

`hooks/config-change.sh` records every change to a Claude Code settings file as an OTel log event
(setkernel/agent-plugins#91, setkernel/hq#2193). It blocks nothing: every path exits 0.

- **When**: on `ConfigChange` for the `user_settings`, `project_settings`, `local_settings` and
  `policy_settings` sources (not `skills`), and on `SessionStart` for the user, project and local
  files, to catch edits made while no session ran.
- **What**: the settings file, its source, the names of the keys added, removed and changed, the
  user (`id -un`), the host and the session. Never a value: `env` can hold tokens. A key is a path
  of object keys, such as `env.GH_TOKEN` or `permissions.allow`; an array counts as one key.
- **How it knows**: a snapshot per settings file in `CLAUDE_PLUGIN_DATA` holds each key's name and a
  32-bit hash of its value, never the value. The first time SessionStart sees a file it only takes
  the snapshot. Nothing is logged when no key changed, so two open sessions log a change once.
- **Where to**: OTLP/HTTP JSON to the endpoint Claude Code's own telemetry uses (`/v1/logs` under
  `OTEL_EXPORTER_OTLP_ENDPOINT`, the collector `managed/settings.base.json` names), with `service.name` `claude-code`. It sends only while
  `CLAUDE_CODE_ENABLE_TELEMETRY=1` and `OTEL_LOGS_EXPORTER=otlp`, as the managed `env` sets them.
  Claude Code removes `OTEL_*` variables from a hook's environment, so the hook reads them from the
  `env` block of the cached server-managed settings (`remote-settings.json`), else of the user's
  `settings.json`.
  The snapshot moves on only once the collector accepts the event, so a change made off the network
  is sent with the next one. Needs `jq` and `curl`; without them it does nothing.

To list the events, in Grafana Explore pick the Loki data source and run:

```logql
{service_name="claude-code"} | event_name = `setkernel.config_change`
  | line_format `{{.user_name}}@{{.host_name}} {{.config_source}} {{.config_file}} added=[{{.config_keys_added}}] removed=[{{.config_keys_removed}}] changed=[{{.config_keys_changed}}]`
```

Loki's OTLP ingestion turns the dots in attribute names into underscores (`config.keys_added` is
`config_keys_added`). `config_trigger` is `session_start` for an edit found when a session started,
and `config_parse_error` is `true` when the file was not valid JSON (no keys are listed then).

## Try the plugin locally

```sh
claude --plugin-dir ./plugins/setkernel
```

On a seat with the managed settings, that copy is ignored (`--plugin-dir copy of "setkernel" ignored:
plugin is locked by managed settings` in the debug log) and the published plugin loads instead. Load a
renamed copy:

```sh
d=$(mktemp -d) && cp -R plugins/setkernel "$d/"
jq '.name = "setkernel-try"' plugins/setkernel/.claude-plugin/plugin.json >"$d/setkernel/.claude-plugin/plugin.json"
claude --plugin-dir "$d/setkernel"
```

Or install it from the marketplace: `/plugin marketplace add setkernel/agent-plugins`, then
`/plugin install setkernel@setkernel`. Interactive org seats get it from the server-managed settings.
Headless runs (the dev-VM agents' `claude -p`) don't install it from there: `sk-agent` installs it
itself (setkernel/hq#95). Check a machine with `claude plugin list`.
