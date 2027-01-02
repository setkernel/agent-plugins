#!/bin/sh
# Tests for bin/generate, the session hook, the git guard, the verify gate, the D1 guard, the transcript-check hook, the settings-change audit, the request-review skill and bin/check-core-paste. POSIX sh; needs jq for the generator tests.
# Usage: tests/run.sh            (set SHELL_UNDER_TEST=dash or "busybox sh" to try other shells)
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
# Runs export the hooks' switches (sk-agent: SETKERNEL_GUARD_NO_PUSH=1 and both SETKERNEL_CHECK_*), and a caller may set
# SETKERNEL_VERIFY_GATE, _CMD or _GATE_MAX. Inherited, they turn hooks on or change them under tests that expect the
# default, so unset every SETKERNEL_* a hook reads; a test that needs one sets it on its own command.
for v in $(cat "$root"/plugins/setkernel/hooks/*.sh | grep -o 'SETKERNEL_[A-Z_]*' | sort -u); do unset "$v"; done
sh_cmd=${SHELL_UNDER_TEST:-sh}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT INT TERM
failures=0
n=0

# expect <exit-code> <output-pattern> <description> -- <command...>
expect() {
  want=$1 pattern=$2 desc=$3
  shift 4
  n=$((n + 1))
  set +e
  out=$("$@" 2>&1)
  got=$?
  set -e
  if [ "$got" -ne "$want" ] || ! printf '%s\n' "$out" | grep -q -- "$pattern"; then
    echo "not ok $n - $desc (exit $got, want $want; output must match: $pattern)"
    printf '%s\n' "$out" | sed 's/^/    /'
    failures=$((failures + 1))
  else
    echo "ok $n - $desc"
  fi
}

run_sh() {
  # shellcheck disable=SC2086 # sh_cmd may be "busybox sh"
  $sh_cmd "$@"
}
# The generator: the committed files are current, and drift is detected.
expect 0 "generated files are current" "committed generated files are current" -- run_sh "$root/bin/generate" --check
cp -R "$root" "$tmp/copy"
rm -rf "$tmp/copy/.git"
printf '\nOne more rule.\n' >>"$tmp/copy/rules/core.md"
expect 1 "stale: managed/settings.json" "a rules edit without regenerating is drift" -- run_sh "$tmp/copy/bin/generate" --check
expect 0 "wrote managed/settings.json" "regenerating writes the settings" -- run_sh "$tmp/copy/bin/generate"
expect 0 "generated files are current" "after regenerating there is no drift" -- run_sh "$tmp/copy/bin/generate" --check
expect 0 "One more rule.\"" "claudeMd carries the new rule" -- jq .claudeMd "$tmp/copy/managed/settings.json"
# One rules release (#81): claudeMd is the core only, org-rules.md is the core plus the index, and its digest checks.
expect 0 "true" "claudeMd is rules/core.md only" -- \
  jq -e --rawfile c "$root/rules/core.md" '.claudeMd == ($c | sub("\n+$"; ""))' "$root/managed/settings.json"
expect 0 "org-rules.md: OK" "rules/org-rules.sha256 is the digest of rules/org-rules.md" -- \
  sh -c "cd '$root/rules' && if command -v sha256sum >/dev/null; then sha256sum -c org-rules.sha256; else shasum -a 256 -c org-rules.sha256; fi"
expect 0 "One more rule." "regenerating carries a core edit into org-rules.md" -- grep -F "One more rule." "$tmp/copy/rules/org-rules.md"
expect 0 "" "the core rules stay within 1.5 KB" -- test "$(wc -c <"$root/rules/core.md")" -le 1536
# A PR that changes the core names an open `owner` issue for the console paste (#81). A stub gh answers for
# issue 7 (open, owner), 8 (open, no owner label) and 9 (closed, owner); git runs in a throwaway repo.
mkdir -p "$tmp/paste/bin" "$tmp/paste/repo/bin" "$tmp/paste/repo/rules" "$tmp/paste/repo/managed"
cat >"$tmp/paste/bin/gh" <<'STUB'
#!/bin/sh
case "$3" in
  7) printf 'OPEN\ttrue\n' ;;
  8) printf 'OPEN\tfalse\n' ;;
  9) printf 'CLOSED\ttrue\n' ;;
  *) echo "Could not resolve to an issue with the number of $3." >&2; exit 1 ;;
esac
STUB
chmod +x "$tmp/paste/bin/gh"
cp "$root/bin/check-core-paste" "$tmp/paste/repo/bin/"
cp "$root/rules/core.md" "$root/rules/index.md" "$tmp/paste/repo/rules/"
cp "$root/managed/settings.json" "$tmp/paste/repo/managed/"
git -C "$tmp/paste/repo" init -q
git -C "$tmp/paste/repo" add -A
git -C "$tmp/paste/repo" -c user.name=t -c user.email=t@example.com commit -qm base
paste_check() { env PATH="$tmp/paste/bin:$PATH" PR_BODY="$1" $sh_cmd "$tmp/paste/repo/bin/check-core-paste" HEAD; }
printf 'More index.\n' >>"$tmp/paste/repo/rules/index.md"
expect 0 "core unchanged" "an index-only change needs no paste issue" -- paste_check ""
printf 'One more rule.\n' >>"$tmp/paste/repo/rules/core.md"
expect 1 "Paste: #N" "a core change without a paste issue fails" -- paste_check "Closes #1"
expect 1 "Paste: #N" "a paste line inside other text does not count" -- paste_check "see Paste: #7 later"
expect 0 "tracked in setkernel/agent-plugins#7" "a core change naming an open owner issue passes" -- paste_check "$(printf 'Closes #1\r\nPaste: #7\r\n')"
expect 0 "tracked in setkernel/agent-plugins#7" "the long form of the issue passes" -- paste_check "Paste: setkernel/agent-plugins#7"
expect 1 "must be an open issue labelled owner" "an issue without the owner label fails" -- paste_check "Paste: #8"
expect 1 "must be an open issue labelled owner" "a closed paste issue fails" -- paste_check "Paste: #9"
expect 1 "could not read" "an issue gh can't find fails" -- paste_check "Paste: #404"
expect 1 "Paste: #N" "an issue in another repo does not count" -- paste_check "Paste: setkernel/hq#7"
# A settings-only change reaches the console by the same paste, so it needs the issue too (#163).
git -C "$tmp/paste/repo" checkout -q -- rules
echo '{"sandbox":{"enabled":false}}' >"$tmp/paste/repo/managed/settings.json"
expect 1 "managed/settings.json changed" "a settings-only change without a paste issue fails" -- paste_check ""
git -C "$tmp/paste/repo" checkout -q -- managed
# What main merged after the event's base sha is not the PR's change (#163): on a merge of an index-only branch into
# a main whose core changed, run the command rules.yml runs, with BASE_SHA set to the older base.
paste_git() { git -C "$tmp/paste/repo" -c user.name=t -c user.email=t@example.com "$@"; }
old_base=$(paste_git rev-parse HEAD)
paste_git checkout -q -b feature
printf 'More index.\n' >>"$tmp/paste/repo/rules/index.md"
paste_git commit -qam feature
paste_git checkout -q -b newer-main "$old_base"
printf 'One more rule.\n' >>"$tmp/paste/repo/rules/core.md"
paste_git commit -qam core
paste_git merge -q --no-ff -m merge feature
ci_paste_cmd=$(sed -n 's/^ *run: \(bin\/check-core-paste .*\)$/\1/p' "$root/.github/workflows/rules.yml")
ci_paste_check() { (cd "$tmp/paste/repo" && env PATH="$tmp/paste/bin:$PATH" PR_BODY="" BASE_SHA="$old_base" $sh_cmd -c "$ci_paste_cmd"); }
expect 0 "core unchanged" "a core change main merged meanwhile needs no paste issue from the PR" -- ci_paste_check
# A forceLoginOrgUUID placeholder never reaches the pasted file; a filled-in UUID does.
expect 1 "" "managed/settings.json holds no REPLACE_WITH_ placeholder" -- grep -q REPLACE_WITH_ "$root/managed/settings.json"
jq '.forceLoginOrgUUID = "00000000-0000-0000-0000-000000000000"' "$root/managed/settings.base.json" >"$tmp/copy/managed/settings.base.json"
expect 0 "wrote managed/settings.json" "a filled-in org UUID regenerates the settings" -- run_sh "$tmp/copy/bin/generate"
expect 0 "00000000-0000-0000-0000-000000000000" "the filled-in org UUID is in the settings" -- jq -r .forceLoginOrgUUID "$tmp/copy/managed/settings.json"

# The rules release: org-rules.md (core and index) and the procedure skills the index names (#81).
skills='tracking filing merging signing version-holds fonts'
all_rules() {
  cat "$root/rules/org-rules.md"
  for s in $skills; do cat "$root/plugins/setkernel/skills/$s/SKILL.md"; done
}
# Since #81 the claudeMd checks below read the whole release (org-rules.md and these skills); claudeMd is the core.
for s in $skills; do
  expect 0 "^name: $s\$" "the $s skill exists under its own name" -- cat "$root/plugins/setkernel/skills/$s/SKILL.md"
  expect 0 "" "the index names the $s skill and when it applies" -- grep -qF -- "- \`$s\`: " "$root/rules/index.md"
done
# The committed org rules give each Claude environment its branch prefix and signature (#16).
for marker in '`raghav-dev/<topic>`, `— raghav-dev`' '`claude/<topic>`, `— Claude Cloud`' '`lead/<topic>`, `— Claude Lead`' '`agent/<issue>-<slug>`'; do
  expect 0 "$marker" "claudeMd's Who did it names $marker" -- all_rules
done

# The committed org rules carry the self-hosted Google Fonts rule (#20).
for marker in '## Fonts' 'self-hosted' '`fonts.googleapis.com`' '`FONTCONFIG_FILE`' 'Arimo for Arial'; do
  expect 0 "$marker" "claudeMd's Fonts names $marker" -- all_rules
done

# Native Apple apps are exempt from the Fonts rule, without naming a private repo (#58).
expect 0 "Native Apple apps are exempt" "claudeMd exempts native Apple apps from the Fonts rule" -- all_rules

# The version pin and console locks from the #23 research amendments.
settings_key() { jq -e "$1" "$root/managed/settings.json"; }
expect 0 '"2.1.345"' "requiredMinimumVersion pins 2.1.345" -- settings_key .requiredMinimumVersion
expect 1 "" "the update-only minimumVersion is gone" -- settings_key 'has("minimumVersion")'
expect 0 '"latest"' "the update channel can reach the required minimum" -- settings_key .autoUpdatesChannel
expect 0 "true" "claude.ai skills do not sync" -- settings_key ".syncClaudeAiSkills == false"
expect 0 "true" "claude.ai plugins do not sync" -- settings_key ".syncClaudeAiPlugins == false"
expect 1 "" "allowManagedModsOnly is left out for now (hq#212)" -- settings_key '[.. | objects | has("allowManagedModsOnly")] | any'
expect 0 '"1"' "managed settings are logged to OTEL" -- settings_key .env.OTEL_LOG_MANAGED_SETTINGS
# The merge, dispatch, tofu and wrangler secret denies are VM-only: they live in hq's
# agents/vm/managed-settings.d/20-vm.json (hq#373), so the console settings leave every form of them out.
for c in "gh pr merge" "tofu apply" "tofu destroy" "gh workflow run" "wrangler secret"; do
  re=$(printf '%s' "$c" | sed 's/ /.*/g')
  expect 0 "true" "$c is not denied here (VM-only)" -- settings_key "[.permissions.deny[] | select(test(\"$re\"))] == []"
done
# The console settings merge with the VMs' policy file (hq#333), and leave strictKnownMarketplaces out (hq#332);
# the marketplace and the enabled plugin stay.
expect 0 '"merge"' "managedSourcesBehavior is merge" -- settings_key .managedSourcesBehavior
expect 1 "" "strictKnownMarketplaces is left out" -- settings_key 'has("strictKnownMarketplaces")'
expect 0 "true" "the setkernel marketplace and plugin stay" -- \
  settings_key '.extraKnownMarketplaces.setkernel.source.repo == "setkernel/agent-plugins" and .enabledPlugins["setkernel@setkernel"] == true'
# The stack's first-party docs tooling (#116): Svelte's and Better Auth's own plugins, from their own repos,
# and the two vendor-hosted docs servers that no vendor plugin ships on its own.
expect 0 "true" "Svelte's official plugin is enabled from sveltejs/ai-tools" -- \
  settings_key '.extraKnownMarketplaces.svelte.source.repo == "sveltejs/ai-tools" and .enabledPlugins["svelte@svelte"] == true'
expect 0 "true" "Better Auth's official skills are enabled from better-auth/skills" -- \
  settings_key '.extraKnownMarketplaces["better-auth-agent-skills"].source.repo == "better-auth/skills" and .enabledPlugins["auth-skills@better-auth-agent-skills"] == true'
# A vendor's new commit reaches no machine until a PR here moves the pin; only our own marketplace follows a branch.
expect 0 "true" "every third-party marketplace is pinned to a full commit SHA" -- \
  settings_key '.extraKnownMarketplaces | del(.setkernel) | all(.[]; (.source.ref // "") | test("^[0-9a-f]{40}$"))'
expect 0 "true" "the plugin serves the Better Auth and Cloudflare docs MCP servers" -- \
  jq -e '.mcpServers["better-auth-docs"].url == "https://mcp.better-auth.com/mcp" and .mcpServers["cloudflare-docs"].url == "https://docs.mcp.cloudflare.com/mcp"' "$root/plugins/setkernel/.mcp.json"
# Hardening (#103: #89, #90): bypass mode off, only listed MCP servers, the OS sandbox with a network
# allowlist, and only managed permission rules. Each plugin docs server stays on the MCP allowlist.
expect 0 '"disable"' "bypass permissions mode is disabled" -- settings_key .permissions.disableBypassPermissionsMode
expect 0 "true" "only managed permission rules apply" -- settings_key '.allowManagedPermissionRulesOnly == true'
expect 0 "true" "the sandbox is on, fails closed and auto-allows sandboxed Bash" -- \
  settings_key '.sandbox | .enabled == true and .failIfUnavailable == true and .autoAllowBashIfSandboxed == true'
expect 0 "true" "the network allowlist names GitHub, npm, Infisical, OTel, Cloudflare and Anthropic" -- \
  settings_key '.sandbox.network.allowedDomains as $d | ["github.com", "registry.npmjs.org", "app.infisical.com", "*.setkernel.net", "*.int.setkernel.net", "api.cloudflare.com", "*.anthropic.com"] | all(. as $x | $d | index($x))'
# A managed true beats a run's own --settings false, so the key stays unset and the default (true) applies.
expect 0 "true" "allowUnsandboxedCommands is left to its default" -- settings_key '.sandbox | has("allowUnsandboxedCommands") | not'
expect 0 "true" "the sandbox denies reading ~/.ssh" -- settings_key '.sandbox.filesystem.denyRead | index("~/.ssh") != null'
expect 0 "true" "the plugin's docs MCP servers are on allowedMcpServers" -- \
  jq -e --slurpfile s "$root/managed/settings.json" '[.mcpServers[].url] | all(. as $u | $s[0].allowedMcpServers | any(.serverUrl as $p | $p and ($u | test("^" + ($p | gsub("[.]"; "\\.") | gsub("[*]"; ".*")) + "$"))))' "$root/plugins/setkernel/.mcp.json"
# setkernel's own services are wildcard entries, so the two allowlists in this public file name no internal host (#138).
expect 0 "true" "the MCP and network allowlists name no internal host" -- \
  settings_key '[.allowedMcpServers[] | (.serverUrl // ""), (.serverName // "")] + .sandbox.network.allowedDomains | all(test("^[a-z0-9-]+[.]int[.]setkernel[.]net$|//[a-z0-9-]+[.]int[.]setkernel[.]net") | not)'
expect 0 "true" "an MCP server on a setkernel service name, two labels deep, is on allowedMcpServers" -- \
  settings_key '"https://one.two.setkernel.net/api/default/mcp" as $u | .allowedMcpServers | any(.serverUrl as $p | $p and ($u | test("^" + ($p | gsub("[.]"; "\\.") | gsub("[*]"; ".*")) + "$")))'
expect 0 "true" "only the managed allowedMcpServers apply" -- settings_key '.allowManagedMcpServersOnly == true'
expect 0 "true" "Svelte's plugin server is on allowedMcpServers" -- settings_key '.allowedMcpServers | any(.serverName == "svelte")'

# The org rules load into every session: keep them to the README's 40–80 lines (#23, #58; 80 since they became the one copy, setkernel/hq#1521).
expect 0 "" "the org rules stay within 80 lines" -- test "$(wc -l <"$root/rules/org-rules.md")" -le 80
# Filing work: what an issue needs before the Lead releases it, and where a cloud session files one (#58).
for marker in '## Filing work' '`agent-ready`' '`## Why`' '`## Acceptance criteria` (`- [ ]` items)' '`## Files likely touched`' \
  '`## Risk class` (normal, or owner when it touches an owner path)' 'setkernel/hq for cross-repo or infra work' 'on board 6' '`owner` when only Raghav can do it' \
  'Cloud sessions (`CLAUDE_CODE_REMOTE=true`)' '`gh api -X POST repos/{o}/{r}/issues`' \
  "intake repository named in the session's environment instructions" 'never push to the default branch'; do
  expect 0 "" "org-rules.md names $marker" -- sh -c 'cat "$@" | grep -qF -- "$0"' "$marker" "$root/rules/org-rules.md" "$root/plugins/setkernel/skills/filing/SKILL.md"
done
# The rules are public: every setkernel/<name> they name is on this list (agent-plugins, and hq, which is private but
# named on purpose), so no other private repo is named (decision 0007, never public). orgs/setkernel/... is the org.
allowed_repos='hq agent-plugins'
unlisted_repos() {
  found=$(grep -ohiE '(orgs/)?setkernel/[a-z0-9._-]+' "$1"/* | grep -viE '^orgs/' | sed 's|^[^/]*/||; s/\.*$//' |
    tr 'A-Z' 'a-z' | sort -u | while read -r name; do
      # (pattern) form: bash 3.2 (macOS /bin/bash) can't parse a bare `pattern)` inside $( ).
      case " $allowed_repos " in (*" $name "*) ;; (*) echo "unlisted: setkernel/$name" ;; esac
    done)
  if [ -n "$found" ]; then printf '%s\n' "$found"; return 1; fi
  echo "none unlisted"
}
expect 0 "^none unlisted$" "the org rules name no setkernel repo outside the allowed list" -- unlisted_repos "$root/rules"
for s in $skills; do
  expect 0 "^none unlisted$" "the $s skill names no setkernel repo outside the allowed list" -- unlisted_repos "$root/plugins/setkernel/skills/$s"
done
# The lines every session needs from hq's docs/ai-way.md (#92).
for marker in 'each acceptance item names its proof: a command and its expected result, a screenshot, or a live check' \
  'A bug fix commits a failing test first, then the fix without changing that test.' \
  "A mistake that reviewers flag twice becomes a line in the repo's \`AGENTS.md\`, which stays under about a page." \
  'How setkernel uses agents and builds AI features: setkernel/hq `docs/ai-way.md`.'; do
  expect 0 "" "the index names: $marker" -- grep -qiF -- "$marker" "$root/rules/index.md"
done
printf 'Apps: setkernel/Example-App, https://github.com/setkernel/hq, setkernel/<repo>#N, lyra-setkernel.\n' >>"$tmp/copy/rules/org-rules.md"
expect 1 "^unlisted: setkernel/example-app$" "a repo name outside the allowed list is caught" -- unlisted_repos "$tmp/copy/rules"
# The committed org rules carry the gate rule: one seat approval, two on an owner path, Raghav's on owner-review paths (decision 0012).
for marker in 'only the gate Worker merges' 'a seat other than the author approved its head' \
  'an owner-path PR needs two such seats' 'workers/gate/src/rule.ts' "also needs Raghav's approving review" 'Never review or merge your own work' \
  'counts as a seat reviewer' 'workers/gate/README.md'; do
  expect 0 "$marker" "claudeMd's Changes names $marker" -- all_rules
done
expect 1 '^0$' "claudeMd drops the old review-before-merge rule" -- \
  sh -c "cat '$root/rules/org-rules.md' '$root'/plugins/setkernel/skills/*/SKILL.md | grep -c 'review before merge'"
# Decision 0008, the allow-test-changes rule and the account rules (#36), and its no-ticking exception (#52).
for marker in 'Every secret lives in Infisical' 'named with its reason (decision 0008)' 'No paid App is ever installed' \
  'A revert is a new forward commit' "made only on Raghav's word" '`allow-test-changes: <reason>`' \
  'Only Raghav$' 'never add, edit or remove it' '(vega-, rigel-, lyra-, orion-setkernel) is a real person' \
  'only they and their own agent use it' "acts on Raghav's login, so it never posts \`/approve <sha>\` or an APPROVE review" \
  'only comment progress: any body edit, a tick too, voids it'; do
  expect 0 "$marker" "claudeMd names $marker" -- all_rules
done
expect 1 '^0$' "claudeMd drops Cloudflare or the vault as the home of secrets" -- \
  sh -c "cat '$root/rules/org-rules.md' '$root'/plugins/setkernel/skills/*/SKILL.md | grep -c 'Cloudflare or the vault'"

expect 1 "stale: plugins/setkernel/policy/holds.md" "a policy edit without regenerating is drift" -- \
  sh -c "jq '.holds[0].summary = \"changed\"' '$tmp/copy/policy/versions.json' >'$tmp/v.json' && mv '$tmp/v.json' '$tmp/copy/policy/versions.json' && sh '$tmp/copy/bin/generate' --check"

# The managed deny list: a secret closed to Read is closed to Edit too, a wrangler denial covers
# `npx wrangler` as well, and the example files stay open (a `!` rule carves only from rules before it).
deny_jq() { jq -er "(.permissions.deny) as \$d | $1" "$root/managed/settings.json"; }
missing='if . == [] then "none missing" else ("missing: " + join(", ")), false end'
expect 0 "none missing" "every Read denial has an Edit twin" -- \
  deny_jq "[\$d[] | select(startswith(\"Read(\")) | \"Edit(\" + .[5:]] - \$d | $missing"
expect 0 "none missing" "remote D1 migrations and remote --file runs are denied" -- \
  deny_jq "[\"Bash(wrangler d1 migrations apply:*)\", \"Bash(wrangler d1 execute *--remote*--file*)\", \"Bash(wrangler d1 execute *--file*--remote*)\"] - \$d | $missing"
expect 0 "none missing" "the wrangler commands that delete or roll back live resources are denied (#101)" -- \
  deny_jq "[\"delete\", \"rollback\", \"triggers deploy\", \"d1 delete\", \"d1 time-travel restore\", \"r2 bucket delete\", \"kv namespace delete\", \"queues delete\", \"pages project delete\"]
    | map(\"Bash(wrangler \" + . + \":*)\") - \$d | $missing"
expect 0 "none missing" "force-push is denied in every spelling, with the flag first or after the remote, and as +refspec" -- \
  deny_jq "[\"Bash(git push --force*)\", \"Bash(git push * --force*)\", \"Bash(git push -f*)\", \"Bash(git push * -f*)\", \"Bash(git push -uf*)\", \"Bash(git push * -uf*)\", \"Bash(git push * +*)\"] - \$d | $missing"
expect 0 "^0$" "the old force-push rules (blind to --force-with-lease) are gone" -- \
  deny_jq "[\$d[] | select(. == \"Bash(git push --force:*)\" or . == \"Bash(git push -f:*)\")] | length"
expect 0 "none missing" "git reset --hard and git clean are denied" -- \
  deny_jq "[\"Bash(git reset --hard*)\", \"Bash(git reset * --hard*)\", \"Bash(git clean:*)\"] - \$d | $missing"
expect 0 "none missing" "forced branch deletes are denied in every spelling" -- \
  deny_jq "[\"Bash(git branch -D:*)\", \"Bash(git branch * -D*)\", \"Bash(git branch --delete*--force*)\", \"Bash(git branch --force*--delete*)\", \"Bash(git branch -d -f*)\", \"Bash(git branch -f -d*)\", \"Bash(git branch -fd*)\", \"Bash(git branch -df*)\"] - \$d | $missing"
expect 0 "^0$" "the safe git branch -d stays open" -- \
  deny_jq "[\$d[] | select(startswith(\"Bash(git branch -d\") and (startswith(\"Bash(git branch -d -f\") or startswith(\"Bash(git branch -df\") | not))] | length"
expect 0 "none missing" "npm publish and gh release create are denied" -- \
  deny_jq "[\"Bash(npm publish:*)\", \"Bash(gh release create:*)\"] - \$d | $missing"
expect 0 "none missing" "every wrangler denial covers any runner (npx, pnpm, yarn, bunx) too" -- \
  deny_jq "[\$d[] | select(startswith(\"Bash(wrangler \") and endswith(\":*)\")) | .[5:-1] | sub(\":\\\\*\$\"; \"\") | \"Bash(* \" + . + \")\", \"Bash(* \" + . + \" *)\"] - \$d | $missing"
expect 0 "none missing" ".dev.vars.* is denied and the example files are carved out" -- \
  deny_jq "[\"Read(**/.dev.vars.*)\", \"Read(!.env.example)\", \"Read(!.dev.vars.example)\"] - \$d | $missing"
expect 0 "none missing" "home-directory credentials are denied, and shell startup files closed to edits" -- \
  deny_jq "[\"~/.ssh/**\", \"~/.config/sk-agent/**\", \"~/.config/setkernel-lead/**\", \"~/.config/ops-alert/**\", \"~/.config/estate-snapshot/**\", \"~/.claude/.credentials.json\", \"~/.git-credentials\", \"~/.npmrc\", \"~/.docker/config.json\"]
    | map(\"Read(\" + . + \")\") + [\"Edit(~/.bashrc)\", \"Edit(~/.zshrc)\", \"Edit(~/.profile)\"] - \$d | $missing"

# Bash deny rules, matched the way Claude Code reads them (permissions doc, "Wildcard patterns"):
# `*` is any text, `:*` at the end is ` *`, and a trailing ` *` as the only `*` also matches the
# bare command. bash_denied <command> prints the rule that denies it, or "allowed" and exits 1.
bash_rules=$(jq -r '.permissions.deny[] | select(startswith("Bash(")) | .[5:-1]' "$root/managed/settings.json")
bash_denied() {
  set -f
  old_ifs=$IFS
  IFS='
'
  for rule in $bash_rules; do
    pat=$rule
    case $pat in *:\*) pat="${pat%:\*} *" ;; esac
    bare=
    case $pat in *" *") case ${pat% \*} in *\**) ;; *) bare=${pat% \*} ;; esac ;; esac
    # shellcheck disable=SC2254 # the rule is the pattern
    case $1 in $pat) IFS=$old_ifs; set +f; echo "denied by $rule"; return 0 ;; esac
    if [ -n "$bare" ] && [ "$1" = "$bare" ]; then IFS=$old_ifs; set +f; echo "denied by $rule"; return 0; fi
  done
  IFS=$old_ifs
  set +f
  echo allowed
  return 1
}
while IFS= read -r c; do
  expect 0 "denied by" "deny: $c" -- bash_denied "$c"
done <<'EOF'
git push --force origin feat
git push -f
git push --force-with-lease
git push --force-with-lease=feat:abc123 origin feat
git push origin main --force
git push origin feat -f
git push origin +main
git -C /srv/repo push -f
git -C . push origin feat --force-with-lease
git -c push.default=current push +HEAD
wrangler deploy
npx wrangler deploy
npx --yes wrangler deploy --env production
pnpm wrangler deploy
pnpm exec wrangler deploy
yarn wrangler deploy
bunx wrangler deploy
wrangler versions deploy
npx wrangler versions deploy --yes
wrangler pages deploy dist
pnpm dlx wrangler pages deploy ./dist
npm run deploy
npm run deploy:prod
pnpm deploy
pnpm run deploy
yarn deploy
bun run deploy
wrangler d1 migrations apply DB --remote
pnpm wrangler d1 migrations apply DB
npx wrangler d1 execute DB --remote --file seed.sql
pnpm wrangler d1 execute DB --file=seed.sql --remote
wrangler delete
npx wrangler delete my-worker
wrangler rollback
pnpm wrangler rollback abc123 --message undo
wrangler triggers deploy
npx wrangler triggers deploy --env production
wrangler d1 delete db
npx wrangler d1 delete db -y
wrangler d1 time-travel restore db --timestamp 1
pnpm exec wrangler d1 time-travel restore db --bookmark x
wrangler r2 bucket delete b
bunx wrangler r2 bucket delete b
wrangler kv namespace delete --namespace-id x
yarn wrangler kv namespace delete x
wrangler queues delete q
npx wrangler queues delete q
wrangler pages project delete p
npx wrangler pages project delete p --yes
EOF
while IFS= read -r c; do
  expect 1 "allowed" "allow: $c" -- bash_denied "$c"
done <<'EOF'
git push
git push origin feat
git push -u origin agent/23-harden-fix
git push origin my-feature-fix --follow-tags
git status
git commit -m "fix: force the lease"
tofu plan
tofu -chdir=infra plan
tofu apply
tofu -chdir=infra apply
tofu -chdir=infra destroy -auto-approve
gh workflow list
gh workflow run x.yml
gh -R o/r workflow run x.yml
gh pr merge 36 --squash
npx wrangler secret put X
wrangler dev
wrangler deployments list
npx wrangler d1 execute DB --local --file seed.sql
wrangler d1 time-travel info db
wrangler r2 bucket list
wrangler r2 object delete b/key
wrangler kv namespace list
wrangler queues list
wrangler versions upload
npm run build
pnpm install
EOF

# Read and Edit rules use gitignore syntax (permissions doc, "Read and Edit"), so git check-ignore
# stands in for the matcher: project rules depth-independent with the example files open, home
# rules matched from the home directory with ~/.config/gh left open for the agents.
gi=$tmp/gitignore
mkdir -p "$gi/project" "$gi/home" && git -C "$gi/project" init -q && git -C "$gi/home" init -q
jq -r '.permissions.deny[] | select(startswith("Read(")) | .[5:-1] | select(startswith("~/") or startswith("//") | not) | sub("^\\./"; "")' \
  "$root/managed/settings.json" >"$gi/project/.gitignore"
jq -r '.permissions.deny[] | select(startswith("Read(~/")) | .[7:-1]' "$root/managed/settings.json" >"$gi/home/.gitignore"
for p in .env apps/api/.env .env.production apps/web/.env.local .dev.vars workers/x/.dev.vars.staging certs/site.pem keys/AuthKey.p8 deep/id_ed25519; do
  expect 0 "" "Read denies $p" -- git -C "$gi/project" check-ignore -q --no-index "$p"
done
for p in .env.example apps/api/.env.example .dev.vars.example workers/x/.dev.vars.example src/env.ts README.md; do
  expect 1 "" "Read allows $p" -- git -C "$gi/project" check-ignore -q --no-index "$p"
done
for p in .ssh/id_ed25519 .ssh/config .config/sk-agent/env .claude/.credentials.json .git-credentials .npmrc .docker/config.json; do
  expect 0 "" "Read denies ~/$p" -- git -C "$gi/home" check-ignore -q --no-index "$p"
done
for p in .config/gh/hosts.yml .claude/settings.json .bashrc .gitconfig; do
  expect 1 "" "Read allows ~/$p" -- git -C "$gi/home" check-ignore -q --no-index "$p"
done
expect 0 "none missing" "keys and certificates are denied at any depth" -- \
  deny_jq "[\"*.pem\", \"*.key\", \"*.p8\", \"*.p12\", \"*.jks\", \"*.keystore\", \"*.mobileprovision\", \"id_rsa\", \"id_ed25519\"] | map(\"Read(**/\" + . + \")\") - \$d | $missing"
expect 0 "carve-outs last" "each carve-out follows the denials it opens" -- \
  deny_jq '[$d | to_entries[] | select(.value | test("^(Read|Edit)\\(")) | {key, carve: (.value | test("^(Read|Edit)\\(!"))}]
    | ([.[] | select(.carve) | .key] | min) as $first | ([.[] | select(.carve | not) | .key] | max) as $last
    | if $first > $last then "carve-outs last" else "a carve-out at \($first) comes before a denial at \($last)", false end'

# The reviewer blocks PR bodies that ask the owner to hand-create tokens or paste secrets (#27).
# A static check: the prompt names the triggers and pointers, the bad fixture hits a trigger, the good one hits none.
reviewer=$root/plugins/setkernel/agents/reviewer.md
for marker in 'create an API token' 'paste a value into Infisical' 'dashboard → API Tokens' 'Credentials for a repo' \
  'infisical/admin/infisical-repo-projects.py' 'infisical/admin/infisical-put.py' 'stacks/services/api_tokens.tf' 'gh pr view'; do
  expect 0 "$marker" "the reviewer prompt names $marker" -- cat "$reviewer"
done
expect 0 "gh pr view" "review-blockers passes the PR body to the reviewer" -- cat "$root/plugins/setkernel/skills/review-blockers/SKILL.md"
ask='create an? (Cloudflare )?API token|paste.* into Infisical|dashboard → API Tokens'
expect 0 "API Tokens" "the bad fixture asks the owner to create and paste a token" -- grep -E "$ask" "$root/tests/fixtures/pr-bad.md"
expect 1 "" "the good fixture (token as code, piped by script) triggers nothing" -- grep -E "$ask" "$root/tests/fixtures/pr-good.md"

# The session hook prints the git state and the version holds.
hookrepo=$tmp/hookrepo
mkdir -p "$hookrepo" && git -C "$hookrepo" init -q
expect 0 "Version holds (setkernel org policy)" "the session hook prints the holds" -- \
  env CLAUDE_PROJECT_DIR="$hookrepo" sh "$root/plugins/setkernel/hooks/session-context.sh"
expect 0 "phpcs-3" "the printed holds name each hold" -- \
  env CLAUDE_PROJECT_DIR="$hookrepo" sh "$root/plugins/setkernel/hooks/session-context.sh"
expect 0 "^- Working tree: clean" "inside a work tree the hook prints the branch and working tree" -- \
  env CLAUDE_PROJECT_DIR="$hookrepo" sh "$root/plugins/setkernel/hooks/session-context.sh"
# Outside a work tree (a fleet run folder, #80): the heading, the org-rules line and the holds, no git lines.
# GIT_CEILING_DIRECTORIES keeps git from finding a repository above $tmp.
hookdir=$tmp/hooknotrepo
mkdir -p "$hookdir"
hook_out() {
  env GIT_CEILING_DIRECTORIES="$tmp" CLAUDE_PROJECT_DIR="$hookdir" sh "$1/plugins/setkernel/hooks/session-context.sh"
}
for pattern in "^# Session context (setkernel plugin)" "^- Follow the setkernel org rules" "phpcs-3"; do
  expect 0 "$pattern" "outside a work tree the hook prints: $pattern" -- hook_out "$root"
done
expect 1 "" "outside a work tree the hook leaves out the branch and working-tree lines" -- \
  sh -c "env GIT_CEILING_DIRECTORIES='$tmp' CLAUDE_PROJECT_DIR='$hookdir' sh '$root/plugins/setkernel/hooks/session-context.sh' | grep -E '^- (Branch|Working tree)'"
expect 0 "^## Tracking work (mandatory)" "the session hook prints the org rules index" -- hook_out "$root"
# The hook's output reaches the session only under Claude Code's 10,000-character cap (#81): try a busy work
# tree (more changed paths than the hook lists, long names, a long branch and subject). wc -c counts bytes, >= chars.
busy=$tmp/busyrepo
mkdir -p "$busy" && git -C "$busy" init -q
long=$(printf 'a-long-directory-name-%s/' 1 2 3)
mkdir -p "$busy/$long"
i=0
while [ "$i" -lt 30 ]; do i=$((i + 1)); : >"$busy/$long/a-long-file-name-for-the-cap-check-number-$i.txt"; done
git -C "$busy" checkout -q -b "agent/110-$(printf 'x%.0s' $(seq 1 120))"
git -C "$busy" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m "$(printf 'subject %.0s' $(seq 1 30))"
# Staged, so git status lists 30 paths, not one untracked directory.
git -C "$busy" add -A
busy_out() { env CLAUDE_PROJECT_DIR="$busy" sh "$root/plugins/setkernel/hooks/session-context.sh"; }
expect 0 "Working tree: 30 changed path" "the busy work tree has 30 changed paths" -- busy_out
expect 0 "15 more (git status --short)" "the hook lists 15 paths and the more line in the busy work tree" -- busy_out
hook_bytes() { env CLAUDE_PROJECT_DIR="$busy" sh "$root/plugins/setkernel/hooks/session-context.sh" | wc -c | tr -d ' '; }
expect 0 "" "the session hook's output stays under 10,000 characters in a busy work tree" -- test "$(hook_bytes)" -lt 10000
rm "$tmp/copy/plugins/setkernel/policy/holds.md"
expect 0 "Follow the setkernel org rules" "without holds.md the hook still exits 0" -- hook_out "$tmp/copy"
expect 1 "" "without holds.md the hook prints nothing after the org-rules line" -- \
  sh -c "env GIT_CEILING_DIRECTORIES='$tmp' CLAUDE_PROJECT_DIR='$hookdir' sh '$tmp/copy/plugins/setkernel/hooks/session-context.sh' | sed '1,/Follow the setkernel org rules/d' | grep ."

# The git guard (PreToolUse on Bash): blocks the forms a deny rule misses, lets ordinary work through.
hooks=$root/plugins/setkernel/hooks
expect 0 "git-guard.sh" "the plugin registers the git guard on Bash" -- \
  jq -er '.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[].command' "$hooks/hooks.json"
# The guards fail closed (#36): a guard that can't start, crashes or times out blocks the call. Claude Code
# counts any exit but 0 and 2 as a failure there, so a guard must exit 0 on input it doesn't care about.
for g in git-guard d1-guard; do
  expect 0 '^block$' "hooks.json blocks the call when $g.sh fails" -- \
    jq -er ".hooks.PreToolUse[].hooks[] | select(.command | contains(\"hooks/$g.sh\")) | .onFailure" "$hooks/hooks.json"
  for inp in '' 'not json' '{}' '{"tool_name":"Read","tool_input":{"file_path":"x"}}'; do
    expect 0 "" "$g.sh exits 0 on input: ${inp:-empty}" -- sh -c 'printf "%s" "$1" | '"$sh_cmd"' "$2"' _ "$inp" "$hooks/$g.sh"
  done
done
expect 0 '^\[\]$' "every PreToolUse hook fails closed" -- jq -c '[.hooks.PreToolUse[].hooks[] | select(.onFailure != "block")]' "$hooks/hooks.json"
grepo=$tmp/guardrepo
mkdir -p "$grepo" && git -C "$grepo" init -q -b feat && git -C "$grepo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m init
git -C "$grepo" config alias.yolo 'push --force'
git -C "$grepo" config alias.nuke '!git reset --hard'
git -C "$grepo" config alias.st status
mrepo=$tmp/mainrepo
mkdir -p "$mrepo" && git -C "$mrepo" init -q -b main
# guard <dir> <command>: run the hook on a Bash call as Claude Code sends it.
guard() {
  jq -n --arg c "$2" --arg d "$1" '{hook_event_name: "PreToolUse", tool_name: "Bash", tool_input: {command: $c}, cwd: $d}' |
    run_sh "$hooks/git-guard.sh"
}
while IFS= read -r c; do
  expect 2 "setkernel git guard: blocked" "guard blocks: $c" -- guard "$grepo" "$c"
done <<'EOF'
git push --force-with-lease
git push origin feat --force
git push -uf origin feat
git push origin +feat
git -C . push -f origin feat
git -c push.default=current --no-pager push --force
env GIT_TRACE=0 git push --force
sh -c "git push -f origin feat"
sudo -u root git push -f origin feat
env -u VAR git push -f origin feat
sudo -u root git push origin main
nice -n 5 git reset --hard
timeout -s KILL 5 git push --force
cd sub && git push origin feat -f
echo "$(git push --mirror)"
git push origin main
git push origin HEAD:refs/heads/main
git push origin feat:master
git push --all origin
git push origin --delete old-branch
git push origin -d old-branch
git push origin :old-branch
git push --prune origin
git reset --hard
git reset --hard origin/feat
git -C /srv/repo reset --hard HEAD~1
git clean -f
git clean -fdx
git clean -d --force
timeout 30 git clean -xdf
git -c alias.up=push up -f
git -c "alias.x=!git push -f" x
git yolo
git nuke
git st; git st; git st; git yolo
git push --force-w origin feat
git push --force-with=feat:abc origin feat
git push --forc origin feat
git push --mirr
git push --mi origin
git push --del origin feat
git push origin --de feat
git push --prun origin
git push --pru origin
git push --al origin
git push --br origin
git reset --har HEAD
git reset --ha
git clean --forc
git clean -d --fo
EOF
while IFS= read -r c; do
  expect 0 "" "guard allows: $c" -- guard "$grepo" "$c"
done <<'EOF'
git push
git push origin feat
git push -u origin agent/23-harden
git push origin HEAD
git push --follow-tags origin feat
git push --foll origin feat
git push -o
git push --no-force-with-lease origin feat
git push --dry-run --porcelain origin feat
git push --repo origin feat
git push --push-o ci.skip origin feat
git status
git reset --soft HEAD~1
git reset --so HEAD~1
git clean --dry-run -d
git reset HEAD file.txt
git clean -n
git clean -nd
git stash push -m wip
git commit -m "docs: explain the push guard"
grep -rn "git push" docs
git -c alias.st=status st
echo done
EOF
expect 2 "default branch (main)" "on main, a bare git push is a push to the default branch" -- guard "$mrepo" "git push"
expect 2 "default branch (main)" "on main, git push origin HEAD is too" -- guard "$mrepo" "git push origin HEAD"
# A redirect's file descriptor number (the 2 in 2>&1) is not a branch name.
expect 2 "default branch (main)" "on main, git push origin 2>&1" -- guard "$mrepo" "git push origin 2>&1"
expect 2 "default branch (main)" "on main, git push -u origin 2>/dev/null" -- guard "$mrepo" "git push -u origin 2>/dev/null"
expect 2 "default branch (main)" "on main, git push origin 2>>log" -- guard "$mrepo" "git push origin 2>>log"
expect 0 "" "on main, git push origin feature 2>&1 names a branch" -- guard "$mrepo" "git push origin feature 2>&1"
# A cd earlier in the command line moves the repo the guard reads the branch from.
expect 2 "default branch (main)" "cd into a repo on main, then a bare git push" -- guard "$tmp" "cd mainrepo && git push"
expect 2 "default branch (main)" "cd into a repo on main, then git push origin HEAD" -- guard "$tmp" "cd $mrepo; git push origin HEAD"
expect 0 "" "cd from main into a feature checkout, then a bare git push" -- guard "$mrepo" "cd ../guardrepo && git push"
# An alias run with -C is expanded and checked in that repository, not the session's cwd.
git -C "$mrepo" config alias.pub 'push origin HEAD'
git -C "$grepo" config alias.pub 'push origin HEAD'
expect 2 "default branch (main)" "git -C <repo on main> pub, an alias for push origin HEAD" -- guard "$grepo" "git -C $mrepo pub"
expect 0 "" "git -C <feature checkout> pub from a repo on main" -- guard "$mrepo" "git -C $grepo pub"
expect 2 "git reset --hard" "git -C <repo> nuke, an alias only that repo has" -- guard "$tmp" "git -C guardrepo nuke"
# The hook sees the session's environment: sk-agent's runs set SETKERNEL_GUARD_NO_PUSH=1.
jq -n --arg d "$grepo" '{tool_input: {command: "git push origin feat"}, cwd: $d}' >"$tmp/feat.json"
jq -n --arg d "$grepo" '{tool_input: {command: "git -C . push \"--force\"", description: "a \"quoted\" push"}, cwd: $d}' >"$tmp/force.json"
echo '{}' >"$tmp/nocmd.json"
# hook_on <input-file> [VAR=value…]: run the guard with that input and environment.
hook_on() {
  f=$1
  shift
  # shellcheck disable=SC2086 # sh_cmd may be "busybox sh"
  env "$@" $sh_cmd "$hooks/git-guard.sh" <"$f"
}
expect 2 "the worker pushes" "SETKERNEL_GUARD_NO_PUSH=1 blocks every push" -- hook_on "$tmp/feat.json" SETKERNEL_GUARD_NO_PUSH=1
expect 0 "" "an input without a command passes" -- hook_on "$tmp/nocmd.json"
# With SETKERNEL_GUARD_NO_PUSH=1 the guard reads the command line as the shell does (#43): text that only
# mentions a push passes, and a push in any spelling sk-push-guard blocks is blocked. Each line gives the
# exit code with the variable, the exit code without it (unchanged by #43), then the command, where \n
# is a newline. They run in a repo on a feature branch, as in the issue's repros.
nprepo=$tmp/nprepo
mkdir -p "$nprepo" && git -C "$nprepo" init -q -b agent/1-demo
# guard_env <dir> <command> [VAR=value…]: run the hook on a Bash call with that environment.
guard_env() {
  d=$1 c=$2
  shift 2
  # shellcheck disable=SC2086 # sh_cmd may be "busybox sh"
  jq -n --arg c "$c" --arg d "$d" '{tool_input: {command: $c}, cwd: $d}' | env "$@" $sh_cmd "$hooks/git-guard.sh"
}
while IFS='|' read -r codes c; do
  case $codes in '#'*) continue ;; esac
  expect "${codes% *}" "" "with SETKERNEL_GUARD_NO_PUSH=1, exit ${codes% *}: $c" -- \
    guard_env "$nprepo" "$(printf '%b' "$c")" SETKERNEL_GUARD_NO_PUSH=1
  expect "${codes#* }" "" "without it, exit ${codes#* }: $c" -- guard_env "$nprepo" "$(printf '%b' "$c")"
done <<'EOF'
# Issue part 1: text that only mentions a push.
0 0|git commit -F - <<'EOM'\ndocs: the guard\n\ngit push is the worker's job\nEOM
0 0|git commit -m "docs: the worker pushes; git push is never run by Claude"
0 0|cat > notes.md <<'EOM'\ngit push origin agent/1-demo\nEOM
0 0|rg -n "; git push" docs/
0 0|echo "run tests | git push later"
0 0|grep -n "git push" file
0 0|git commit -m "docs: the worker runs git push, Claude never does"
0 0|gh pr comment 1 --body "Do not run git push; the worker does"
0 0|git commit -m "$(cat <<'EOM'\nfix: say why\n\nThe worker runs git push; Claude doesn't.\nEOM\n)"
0 0|cat <<EOM\nan unquoted body: git push origin x, $HOME\nEOM
0 0|git status # git push origin x
0 0|printf '%s\\n' 'git push origin x' "it's; git push" $'git push\\n'
0 2|git commit -m "fix: a commit message that holds ; git push -f"
# A real push stays blocked: plain, in sh -c, eval, $(…), backticks, a heredoc or here-string a shell runs.
2 0|git push origin HEAD:refs/heads/x
2 0|"git" push origin x
2 0|sh -c "git push origin x"
2 0|bash -lc 'cd /tmp && git push origin x'
2 0|bash -o pipefail -c 'git push origin x'
2 0|xargs sh -c 'git push origin x'
2 0|sh -c 'sh -c "sh -c \\"sh -c git\\\\ push\\""'
2 0|eval "git push origin x"
2 0|env -S 'git push origin x'
2 0|sh -c 'git push origin "${B:-x}"'
2 0|bash -lc 'git push -u origin "${1:-HEAD}"'
2 0|sudo -u bob sh -c 'git push origin ${B:+x}'
2 0|bash -c -x 'git push origin ${B:-x}'
2 0|bash -c 'git push ${xsh:-c}'
2 0|env -S 'git push origin ${B:-x}'
2 0|env -S 'git -c push.default=current push'
2 0|env -S 'git push ${xsh:-c}'
2 0|env -S '-i git push origin x'
2 0|flock -w 5 /tmp/l -c 'git push ${B:+x}'
2 2|sh -c 'git reset --hard "${R:-HEAD}"'
0 0|sh -c 'echo ${x:-a}; ls'
0 0|env -S 'echo ${x:-push}'
2 0|echo "$(git push origin x)"
2 0|echo `git push origin x`
2 0|echo "`git push origin x`"
2 0|x=$(git push origin x)
2 0|echo $((1 + $(git push origin x | wc -l)))
2 0|out=$((git push origin x) 2>&1)
2 0|echo $((git push origin x) | cat)
0 0|echo $(( 1 + 2 ))
0 0|echo $((x << 2)); git status
2 0|git -C "$(git rev-parse --show-toplevel)" push origin x
2 0|bash <<'EOM'\ngit push origin x\nEOM
2 0|cat <<'EOM' | sh\ngit push origin x\nEOM
2 0|cat <<EOM\n$(git push origin x)\nEOM
2 0|bash <<<'git push origin x'
2 0|cat <<'EOM'; git push origin x\nbody\nEOM
2 0|git commit -m 'msg' # a comment\ngit push origin x
2 0|echo a\\ #x; git push origin x
2 0|git commit -m "an unclosed quote; git push origin x
2 0|cat <<'EOM' |\ngit push origin x\nEOM\nbash
2 0|bash -c "$(cat <<'EOM'\ngit push origin x\nEOM\n)"
2 0|source /dev/stdin <<'EOM'\ngit push origin x\nEOM
0 0|git add . && git commit -F - <<'EOM'\nthe worker's git push\nEOM
0 0|gh pr create --title "Fix bash completion" --body-file - <<'EOM'\nthe worker's git push\nEOM
# Like sk-push-guard: text piped into a shell, and a git word anywhere in a command, not only first.
2 0|echo 'git push origin x' | bash
2 0|printf 'git push origin x\\n' | env FOO=1 sh -s
0 0|echo "git push" | grep push
2 0|chrt 5 git push origin x
2 0|echo git push origin x
2 0|git $(echo -C .) push origin x
0 0|which git && git --version
2 0|find . -maxdepth 0 -exec sh -c 'git push origin x' \\;
0 0|psql -c "select 'git push'"
2 0|echo 'git push origin x' |\nbash
2 0|echo 'git push origin x' | /usr/bin/env bash
# A case pattern's ) inside $(…) does not end the $(.
2 0|echo "$(case a in a) git push origin x;; esac)"
0 0|case "$(uname)" in Linux) echo ok;; esac
# A # inside ${…} is text, not a comment, so the push after it runs; the first } outside quotes ends it.
2 0|echo ${x:-a #b}; git push origin x
2 2|echo ${x:-a #b}; git push -f origin x
2 0|echo ${x:+ #}; git push origin x
2 0|echo ${x#a #}; git push origin x
2 0|echo ${x//a/ #}; git push origin x
2 0|echo "${x:-"a #b"}"; git push origin x
2 0|echo ${x:-'}' #b}; git push origin x
2 0|echo ${x:-a\\} #b}; git push origin x
2 0|echo ${x:-$(git push origin x)}
0 0|echo ${x:-a} #b; git push origin x
0 0|git commit -m "fix: ${HOME}, not ~; the worker runs git push"
# A backtick (or \\$) nested in a backtick runs: the raw text is checked.
2 0|echo `echo \\`git push origin x\\``
2 0|echo "`echo \\`git push origin x\\``"
2 0|echo `echo \\$(git push origin x)`
0 0|git commit -m "fix \\`foo\\`; the worker runs git push"
# A segment of blanks only passes under every shell (dash exits 2 on a shift too many).
0 0|true && (ls)
0 0|{ ls; }
# Everyday commands where a segment runs out of words (round 2, item A): they pass under dash too.
0 0|x=1; echo "$x"
0 0|branch=$(git branch --show-current); echo "$branch"
0 0|if [ -f README.md ]; then\n  echo yes\nfi
0 0|for f in *.md; do\n  wc -l "$f"\ndone
0 0|{ echo a; echo b; } > out.txt
0 0|git -c user.name=bot -c user.email=bot@example.com commit -m "fix: x"
0 0|out=$(npm test 2>&1); echo "$out" | tail -20
# A git word after the command word that runs reset or clean without blocking is not a hook failure (B).
0 0|git submodule foreach git reset -q HEAD
0 0|find . -name '*.orig' -exec git reset -q -- {} \\;
0 0|git submodule foreach git clean -d --dry-run
2 0|git submodule foreach git reset --hard
# A heredoc body is commands only if the command that reads it (or a later one in its pipeline, or a
# command it is a $(…) in) runs a shell, not when a shell word is elsewhere on the line (C).
0 0|source .venv/bin/activate && pytest -q && git commit -F - <<'EOM'\nfix: x\n\nThe worker runs git push after the run.\nEOM
0 0|cat > docs/source/deploy.rst <<'EOM'\nThen run git push origin feat to publish\nEOM
0 0|. .venv/bin/activate && cat > notes.md <<'EOM'\nthe worker runs git push\nEOM
0 0|source .venv/bin/activate && gh pr create --title t --body "$(cat <<'EOM'\nthe worker runs git push\nEOM\n)"
2 0|sudo -u root bash <<'EOM'\ngit push origin x\nEOM
2 0|<<'EOM' bash\ngit push origin x\nEOM
2 0|cat <<'EOM' | sudo bash\ngit push origin x\nEOM
2 0|. /dev/stdin <<'EOM'\ngit push origin x\nEOM
2 0|eval "$(cat <<'EOM'\ngit push origin x\nEOM\n)"
# A redirection glued to the shell word (sh<<EOF) is not part of it, and the & of a redirection
# (2>&1, >&2, &>f) or of |& does not end the command (round 5).
2 0|sh<<'EOM'\ngit push origin x\nEOM
2 0|bash<<EOM\ngit push origin x\nEOM
2 0|bash<<-EOM\n\tgit push origin x\n\tEOM
2 0|echo x|sh<<'EOM'\ngit push origin x\nEOM
2 0|true && sh<<'EOM'\ngit push origin x\nEOM
2 0|(sh<<'EOM'\ngit push origin x\nEOM\n)
2 0|{ sh<<'EOM'\ngit push origin x\nEOM\n}
2 0|x=$(sh<<'EOM'\ngit push origin x\nEOM\n)
2 0|sudo -u x sh<<'EOM'\ngit push origin x\nEOM
2 0|sh 2>&1 <<'EOM'\ngit push origin x\nEOM
2 0|bash >&2 <<'EOM'\ngit push origin x\nEOM
2 0|bash &>/dev/null <<'EOM'\ngit push origin x\nEOM
2 0|cat <<'EOM' 2>&1 | sh\ngit push origin x\nEOM
2 0|cat <<'EOM' >&2 | sh\ngit push origin x\nEOM
2 0|cat <<'EOM' |& bash\ngit push origin x\nEOM
2 0|cat <<'EOM' |&\ngit push origin x\nEOM\nbash
2 0|sh 2>&1 <<< 'git push origin x'
2 0|echo 'git push origin x' 2>&1 | sh
0 0|cat<<'EOM'\nthe worker runs git push\nEOM
0 0|cat <<'EOM' 2>&1 | tee f\nthe worker runs git push\nEOM
0 0|cat <<'EOM' >&2\nthe worker runs git push\nEOM
0 0|cat >/tmp/sh <<'EOM'\nthe worker runs git push\nEOM
0 0|git commit -F - 2>&1 <<'EOM'\nthe worker runs git push\nEOM
0 0|bash -x tests/run.sh 2>&1 | tail; git commit -F - <<'EOM'\nthe worker runs git push\nEOM
# Likewise a here-string, and only up to the end of the command that reads it (D).
0 0|read -r owner repo <<< "$pair"; bash tests/run.sh && git commit -m "test: cover git push spellings"
0 0|bash <<< 'echo hi'; git commit -m "docs: the worker runs git push"
2 0|bash <<<"$(true); git push origin x"
2 0|<<<'git push origin x' bash
# An escaped blank in a here-string a shell reads is decoded too; elsewhere it stays text.
2 0|bash <<< git\\ push origin x
2 0|sh <<< git\\ push origin x
0 0|grep -c foo <<< git\\ push
0 0|echo git\\ push
# { and } split words only as reserved words, so ${…} and {} stay in their word (E). Without the
# variable the old split still misses these, as on main.
2 0|git -C ${PWD} push --force origin HEAD:refs/heads/x
2 0|find . -maxdepth 0 -exec git -C {} push origin HEAD:refs/heads/y \\;
2 0|git -C ${dir} push origin x
2 0|parallel git -C {} push ::: a b
2 0|{ git push origin x; }
2 0|echo {}; git push origin x
0 0|echo {a,b} && git commit -m "git push later"
# Issue part 2: spellings sk-push-guard blocks.
2 0|git subtree push --prefix=d origin x
2 0|git send-pack origin HEAD:refs/heads/x
2 0|setsid git push origin x
2 0|flock /tmp/l git push origin x
2 0|flock /tmp/l -c 'git push origin x'
2 0|ionice -c3 git push origin x
2 0|ionice -c idle git push origin x
2 0|exec -a x git push origin x
2 0|git --attr-source HEAD push origin x
2 0|git config alias.q push && git q origin x
2 0|git config alias.q '!git push' && git q origin x
2 2|git -c ALIAS.q=push q origin x
2 0|git -C "dir with spaces" push origin x
# The wrappers are read without the variable too, so a force push through them is blocked there as well.
2 2|setsid git push -f origin x
2 2|flock -w 5 /tmp/l git push -f origin x
2 2|exec -a x git push -f origin x
2 2|git --attr-source HEAD push -f origin x
# Other git commands still pass.
0 0|git config alias.st status
0 0|git config user.name pusher
0 0|git subtree split --prefix=d
0 0|git log --oneline | grep push
EOF
# The no-push reading needs awk; without it the guard checks the raw text, as it does without the variable.
noawk=$tmp/noawk
mkdir -p "$noawk"
for t in "${sh_cmd%% *}" jq sed tr git cat env; do ln -s "$(command -v "$t")" "$noawk/$t"; done
expect 2 "the worker pushes" "without awk, SETKERNEL_GUARD_NO_PUSH=1 still blocks a push" -- \
  guard_env "$nprepo" "git push origin x" PATH="$noawk" SETKERNEL_GUARD_NO_PUSH=1
# busybox sh finds its own awk applet without PATH, so there is nothing to take away.
if ! env PATH="$noawk" $sh_cmd -c 'command -v awk' >/dev/null 2>&1; then
  expect 2 "the worker pushes" "without awk, a quoted mention is blocked, as before #43" -- \
    guard_env "$nprepo" 'git commit -m "docs; git push later"' PATH="$noawk" SETKERNEL_GUARD_NO_PUSH=1
fi
# The guard hides awk's errors and falls back to the raw text, so a scrub that doesn't compile on one awk
# (BSD awk on macOS rejects some regexes gawk takes) shows only as refusals. Run scrub's program on its
# own under each awk here, so a compile error fails loudly. The input reaches every regex, including
# the ones awk compiles only when used.
cp "$hooks/lib/scrub.awk" "$tmp/scrub.awk"
cat >"$tmp/scrub.in" <<'EOF'
{ echo ${x:-a #b} "q" $(git status) `pwd` $((1 + 2)) $'a\tb' {}; } | /usr/bin/env bash <<<"$y" # c
x=1 . ./a && cat <<'EOM' | sh
body
EOM
read -r a <<< "$b"; echo done
EOF
for a in awk original-awk nawk mawk gawk 'busybox awk'; do
  # shellcheck disable=SC2086 # "busybox awk" is two words
  command -v ${a%% *} >/dev/null 2>&1 || continue
  # shellcheck disable=SC2086
  expect 0 "echo done" "scrub compiles and reads a command line under $a" -- \
    env LC_ALL=C $a -f "$tmp/scrub.awk" "$tmp/scrub.in"
done
# The guard finds lib/scrub.awk from its own path, so it works from any working directory: scrub reads
# the quoted mention as text (0); a failed lookup would fall back to the raw text and refuse it (2).
guard_from_root() { (cd / && guard_env "$@"); }
expect 0 "" "git-guard.sh finds scrub.awk from another working directory" -- \
  guard_from_root "$nprepo" 'git commit -m "docs; git push later"' SETKERNEL_GUARD_NO_PUSH=1
# Without jq the guard still reads the command (macOS before 15 ships no jq).
nojq=$tmp/nojq
mkdir -p "$nojq"
for t in "${sh_cmd%% *}" sed tr git cat; do ln -s "$(command -v "$t")" "$nojq/$t"; done
expect 2 "blocked a force push" "without jq: a quoted force push is blocked" -- hook_on "$tmp/force.json" PATH="$nojq"
expect 0 "" "without jq: a feature-branch push passes" -- hook_on "$tmp/feat.json" PATH="$nojq"
# Input jq can't parse (a lone surrogate escape, #42) is read with sed, as without jq, not taken for an
# empty command: the force push after it is still blocked.
printf '%s\n' '{"tool_input":{"command":"echo \ud800 x; git push --force origin feat"},"cwd":"'"$grepo"'"}' >"$tmp/surrogate.json"
printf '%s\n' '{"tool_input":{"command":"echo \ud800 x; git push origin feat"},"cwd":"'"$grepo"'"}' >"$tmp/surrogate-ok.json"
expect 2 "blocked a force push" "jq can't parse the input: a force push after a lone surrogate is blocked" -- hook_on "$tmp/surrogate.json"
expect 0 "" "jq can't parse the input: a feature-branch push after a lone surrogate passes" -- hook_on "$tmp/surrogate-ok.json"
# A launcher that exports SHELLOPTS=errexit, with bash as sh (#42): a check that doesn't block still exits 0.
if command -v bash >/dev/null 2>&1; then
  guard_errexit() { jq -n --arg c "$2" --arg d "$1" '{tool_input: {command: $c}, cwd: $d}' | env SHELLOPTS=errexit bash "$hooks/git-guard.sh"; }
  for c in "git reset --soft HEAD~1" "git reset --mixed" "git reset HEAD file.txt" "git clean --dry-run" "git push origin feat"; do
    expect 0 "" "with SHELLOPTS=errexit under bash, guard allows: $c" -- guard_errexit "$grepo" "$c"
  done
  expect 2 "git reset --hard" "with SHELLOPTS=errexit under bash, guard still blocks git reset --hard" -- guard_errexit "$grepo" "git reset --hard"
fi
# A 1 MB command of many short segments finishes well inside the hook's 10 s timeout (#42: bash 3.2 copied
# the whole command into every function call, so the time grew with size times segments).
awk 'BEGIN { for (i = 0; i < 100000; i++) printf "echo ab; " }' >"$tmp/big.txt"
jq -n --rawfile c "$tmp/big.txt" --arg d "$grepo" '{tool_input: {command: $c}, cwd: $d}' >"$tmp/big.json"
timed() { s=$(date +%s); "$@" >/dev/null 2>&1; r=$?; e=$(($(date +%s) - s)); echo "exit $r in ${e}s"; [ "$r" -le 2 ] && [ "$e" -lt 8 ]; }
expect 0 "exit 0" "git-guard.sh reads a 1 MB command in under 8 s" -- timed hook_on "$tmp/big.json"
# The D1 guard (PreToolUse) denies remote D1 writes and remote --file runs; everything else passes (#18).
d1guard=$root/plugins/setkernel/hooks/d1-guard.sh
# hook <stdin-text>: feed the text to the guard on stdin.
hook() { printf '%s' "$1" | run_sh "$d1guard"; }
# bash_in <command>: the PreToolUse JSON for a Bash command.
bash_in() { jq -nc --arg c "$1" '{tool_name: "Bash", tool_input: {command: $c}}'; }
deny='"permissionDecision":"deny"'
wr='a remote wrangler d1 execute statement that writes'
cm='spread over lines with a -- comment'
nl='
'
deny_cmd() { expect 0 "$deny" "the guard denies: $1" -- hook "$(bash_in "$1")"; }
allow_cmd() { expect 0 '^$' "the guard allows: $1" -- hook "$(bash_in "$1")"; }
for stmt in "INSERT INTO t VALUES (1)" "insert into t values (1)" "Insert  Into t values (1)" "INSERT OR REPLACE INTO t VALUES (1)" \
  "REPLACE INTO t VALUES (1)" "UPDATE t SET a = 1" "update  t${nl}set a = 1" "DELETE FROM t" "delete${nl}from t" \
  "DROP TABLE t" "drop  index i" "ALTER TABLE t ADD COLUMN c" "CREATE TABLE t (a)" "create unique index i on t(a)" \
  "CREATE TEMP TABLE t (a)" "PRAGMA writable_schema = 1" "pragma  foreign_keys=off" "INSERT/**/INTO t VALUES (1)" \
  "SELECT 1; DROP TABLE t" "delete /* a*b */ from t" "delete /* a ** b */ from t" "delete -- x${nl}from t" \
  "delete --remote${nl}from t" "insert into t values (1) -- ok" "select 1 -- x${nl}; select 2" \
  "delete \\${nl}from t" "drop \\${nl}table t" "insert \\${nl}into t values (1)" \
  "VACUUM INTO 'x.db'" "vacuum main into 'x.db'" "ATTACH DATABASE 'x.db' AS x" "attach 'x.db' as x"; do
  deny_cmd "wrangler d1 execute db --remote --command \"$stmt\""
done
deny_cmd 'wrangler d1 execute db --command "DELETE FROM t" --remote'
deny_cmd "wrangler d1 execute db --remote --command \"select 1 -- done${nl}\"${nl}echo ok"
deny_cmd "wrangler d1 execute db --remote --command 'select 1 -- done${nl}; select 2'"
deny_cmd "wrangler d1 execute db --remote --command 'select 1 /* c */'"
expect 0 "$wr" "the guard denies a write whose line breaks are escaped in a malformed payload" -- hook 'not json: wrangler d1 execute db --remote --command "select 1\nupdate t set a = 1"'
expect 0 "$wr" "the guard denies a remote write after an escaped line break in a malformed payload" -- hook 'not json: wrangler d1 execute db --remote --command "x\ndelete\nfrom t"'
expect 0 "$cm" "the guard denies a -- comment that splits a write in a malformed payload" -- hook 'not json: wrangler d1 execute db --remote --command "delete -- x\nfrom t"'
# Without jq the command is read with sed: a read passes, a write is denied for its own reason.
d1nojq=$tmp/d1nojq
mkdir -p "$d1nojq"
for t in "${sh_cmd%% *}" sed tr awk cat grep; do ln -s "$(command -v "$t")" "$d1nojq/$t"; done
hook_nojq() { printf '%s' "$1" | env PATH="$d1nojq" $sh_cmd "$d1guard"; }
expect 0 '^$' "without jq: a remote read is allowed" -- hook_nojq "$(bash_in 'wrangler d1 execute db --remote --command "SELECT * FROM users"')"
expect 0 '^$' "without jq: a remote read with an escaped quote and a flag after it is allowed" -- hook_nojq "$(bash_in 'wrangler d1 execute db --remote --command "select \"a\" from t" --json')"
expect 0 "$wr" "without jq: a remote DROP TABLE is denied as a write" -- hook_nojq "$(bash_in 'wrangler d1 execute db --remote --command "DROP TABLE t"')"
expect 0 "$wr" "without jq: a write after a line break is denied as a write" -- hook_nojq "$(bash_in "wrangler d1 execute db --remote --command \"select 1${nl}update t set a = 1\"")"
expect 0 "$cm" "without jq: a -- comment that splits a write is denied for the comment" -- hook_nojq "$(bash_in "wrangler d1 execute db --remote --command \"delete -- x${nl}from t\"")"
expect 0 '^$' "without jq: a non-Bash tool is allowed" -- hook_nojq '{"tool_name":"Edit","tool_input":{"command":"wrangler d1 execute db --remote --command \"DROP TABLE t\""}}'
expect 0 '^$' "without jq: a local write is allowed" -- hook_nojq "$(bash_in 'wrangler d1 execute db --local --command "DROP TABLE t"')"
# Known gaps, pinned so a change shows up: indirection hides the SQL from a text match.
allow_cmd 'wrangler d1 execute db --remote --command "$SQL"'
allow_cmd 'wrangler d1 execute db --remote --command "$(echo ZGVsZXRlIGZyb20gdA== | base64 -d)"'
deny_cmd "wrangler d1 execute db --remote --command='DELETE FROM t'"
deny_cmd 'npx wrangler d1 execute db --remote --command "drop table t"'
deny_cmd 'pnpm exec wrangler d1 execute db --remote --command "drop table t"'
deny_cmd 'cd app && npx wrangler --config wrangler.toml d1 execute db --remote --command "drop table t"'
deny_cmd 'wrangler d1 execute db --remote --file schema.sql'
deny_cmd 'wrangler d1 execute db --file=./q.sql --remote'
deny_cmd 'npx wrangler d1 execute db --remote --file schema.sql'
expect 0 "$wr" "the guard denies a remote D1 write inside a malformed payload" -- hook 'not json: wrangler d1 execute db --remote --command "DROP TABLE t"'
expect 0 '"hookEventName":"PreToolUse"' "the deny output names the PreToolUse event" -- hook "$(bash_in 'wrangler d1 execute db --remote --command "DROP TABLE t"')"
allow_cmd 'wrangler d1 execute db --remote --command "SELECT * FROM users"'
allow_cmd "wrangler d1 execute db --remote --command \"SELECT a,${nl}  b${nl}FROM t\""
allow_cmd "wrangler d1 execute db --remote --command \"select 1\"${nl}echo -- done${nl}echo ok"
allow_cmd "wrangler d1 execute db --remote \\${nl}  --command \"select 1\""
allow_cmd 'wrangler d1 execute db --command "select * from t" --remote'
allow_cmd 'wrangler d1 execute db --remote --command "SELECT updated_at, created_at FROM updates"'
allow_cmd 'wrangler d1 execute db --remote --command "PRAGMA table_info(users)"'
allow_cmd 'wrangler d1 execute db --remote --command "SELECT name FROM sqlite_master"'
allow_cmd 'wrangler d1 execute update-db --remote --command "SELECT 1"'
allow_cmd 'wrangler d1 execute db --local --command "DROP TABLE t"'
allow_cmd 'wrangler d1 execute db --local --file schema.sql'
allow_cmd 'wrangler d1 execute db --no-remote --command "DELETE FROM t"'
allow_cmd "wrangler d1 execute db --remote \\${nl}  --command \"select 1\""
allow_cmd 'wrangler d1 execute db --remote --command "select 1 -- just a read"'
allow_cmd 'wrangler d1 list'
allow_cmd 'wrangler d1 migrations apply db --local'
allow_cmd 'git status'
# The wrangler commands that delete or roll back a live resource are denied in any spelling a rule misses
# too: wrangler flags before the subcommand, extra spaces, upper case, a line break (#101).
lv='deletes or rolls back a live Cloudflare resource'
for c in 'wrangler d1 delete db' 'npx wrangler d1 delete db -y' 'wrangler --config wrangler.toml d1 delete db' \
  'wrangler d1  time-travel restore db --timestamp 1' 'pnpm exec wrangler d1 time-travel restore db --bookmark x' \
  'wrangler delete' 'wrangler delete my-worker' 'npx wrangler -e production delete' 'wrangler rollback abc123' \
  'wrangler triggers deploy' 'wrangler r2 bucket delete b' 'Wrangler R2 Bucket Delete b' 'wrangler kv namespace delete x' \
  'wrangler queues delete q' 'wrangler pages project delete p' "cd app &&${nl}./node_modules/.bin/wrangler queues delete q"; do
  expect 0 "$lv" "the guard denies: $c" -- hook "$(bash_in "$c")"
done
expect 0 "$lv" "the guard denies d1 delete in a malformed payload" -- hook 'not json: wrangler d1 delete db'
expect 0 "$lv" "without jq: d1 time-travel restore is denied" -- hook_nojq "$(bash_in 'wrangler d1 time-travel restore db --timestamp 1')"
allow_cmd 'wrangler d1 time-travel info db'
allow_cmd 'wrangler r2 object delete b/key'
allow_cmd 'wrangler r2 bucket list'
allow_cmd 'wrangler kv key delete k --namespace-id x'
allow_cmd 'wrangler versions deploy'
allow_cmd 'wrangler deployments list'
allow_cmd 'wrangler-tools delete x'
# A 1 MB remote d1 execute read finishes well inside the hook's 10 s timeout (#42: the comment scan was
# quadratic in BSD awk).
awk 'BEGIN { printf "wrangler d1 execute db --remote --command \"select 1\"; "; for (i = 0; i < 50000; i++) printf "echo \"a -- b\" x; " }' >"$tmp/d1big.txt"
jq -n --rawfile c "$tmp/d1big.txt" '{tool_name: "Bash", tool_input: {command: $c}}' >"$tmp/d1big.json"
d1_file() { run_sh "$d1guard" <"$1"; }
expect 0 "exit 0" "d1-guard.sh reads a 1 MB remote d1 execute in under 8 s" -- timed d1_file "$tmp/d1big.json"
expect 0 '^$' "the guard allows a non-Bash tool" -- hook '{"tool_name":"Edit","tool_input":{"command":"wrangler d1 execute db --remote --command \"DROP TABLE t\""}}'
expect 0 '^$' "the guard allows a payload with no command" -- hook '{"tool_name":"Bash","tool_input":{}}'
expect 0 '^$' "the guard allows empty input" -- hook ''
expect 0 '^$' "the guard allows unrelated malformed input" -- hook 'not json'

# The verify gate (#31): a Stop hook that blocks while the repo's `make check` fails.
gate=$root/plugins/setkernel/hooks/verify-gate.sh
gaterepo=$tmp/gaterepo
mkdir -p "$gaterepo/tools" && git -C "$gaterepo" init -q
# A Makefile in the shape of setkernel/hq's template: STEPS, PASS/FAIL per step, a summary line.
# The test step fails while the file `red` exists; every run is counted in $tmp/gate-runs.
cat >"$gaterepo/Makefile" <<'EOF'
STEPS = lint test
check:
	@sh tools/check.sh $(STEPS)
lint:
	@echo lint is fine
test:
	@echo 'assertion "x" \ failed'; test ! -f red
EOF
cat >"$gaterepo/tools/check.sh" <<EOF
echo run >>"$tmp/gate-runs"
pass=0; fail=0; failed=""
for step in "\$@"; do
  echo "== \$step"
  if make --no-print-directory "\$step"; then echo "PASS \$step"; pass=\$((pass + 1)); else echo "FAIL \$step"; fail=\$((fail + 1)); failed="\$failed \$step"; fi
done
echo "== \$pass passed, \$fail failed\${failed:+:\$failed}"
[ "\$fail" -eq 0 ]
EOF
printf 'red\n' >"$gaterepo/.gitignore"
git -C "$gaterepo" add -A && git -C "$gaterepo" -c user.name=t -c user.email=t@example.com commit -qm init
gstate=$tmp/gate-state
# gate <mode> <hook-input-json> [VAR=value...]: run the hook as Claude Code would.
gate() {
  m=$1 j=$2
  shift 2
  printf '%s' "$j" | env CLAUDE_PROJECT_DIR="$gaterepo" CLAUDE_PLUGIN_DATA="$gstate" SETKERNEL_VERIFY_GATE=1 "$@" $sh_cmd "$gate" "$m"
}
runs() { if [ -f "$tmp/gate-runs" ]; then wc -l <"$tmp/gate-runs" | tr -d ' '; else echo 0; fi; }
in_stop='{"session_id":"s1","hook_event_name":"Stop","permission_mode":"bypassPermissions","stop_hook_active":false,"last_assistant_message":"done, \"agent_type\": \"reviewer\""}'

expect 0 "hooks/verify-gate.sh\\\\\" stop" "hooks.json runs the gate on Stop" -- jq -r '.hooks.Stop[0].hooks[0].command | @json' "$root/plugins/setkernel/hooks/hooks.json"
expect 0 "hooks/verify-gate.sh\\\\\" start" "hooks.json records the baseline on SessionStart" -- jq -r '[.hooks.SessionStart[0].hooks[].command] | @json' "$root/plugins/setkernel/hooks/hooks.json"
expect 0 '^$' "SessionStart: the gate prints nothing into the context" -- sh -c "printf '%s' '{\"session_id\":\"s1\"}' | env CLAUDE_PROJECT_DIR='$gaterepo' CLAUDE_PLUGIN_DATA='$gstate' SETKERNEL_VERIFY_GATE=1 $sh_cmd '$gate' start; echo"
touch "$gaterepo/red"
expect 0 '^$' "a session that changed nothing is not gated (read-only run)" -- gate stop "$in_stop"
expect 0 "^0$" "and its check did not run" -- runs
printf 'change\n' >"$gaterepo/new.txt"
expect 0 '^$' "off unless SETKERNEL_VERIFY_GATE=1" -- gate stop "$in_stop" SETKERNEL_VERIFY_GATE=
expect 0 '^$' "plan mode is not gated" -- gate stop '{"session_id":"s1","permission_mode":"plan"}'
for a in reviewer setkernel:reviewer setkernel:explorer Explore Plan; do
  expect 0 '^$' "a $a run is not gated" -- gate stop "{\"session_id\":\"s1\",\"agent_type\":\"$a\"}"
done
expect 0 "^0$" "none of those ran the check" -- runs
# These cases run the real `make check`; a host without make (some agent runners) skips them by name (#113).
if command -v make >/dev/null 2>&1; then
expect 0 '"decision":"block"' "an edited tree with make check red is blocked" -- gate stop "$in_stop"
gate stop "$in_stop" >"$tmp/gate-out" || true
expect 0 "failing: test" "the reason names the failing step" -- jq -er .reason "$tmp/gate-out"
expect 0 'assertion "x" \\ failed' "the reason carries the step's output, quotes and backslashes intact" -- jq -er .reason "$tmp/gate-out"
expect 1 "" "and leaves out the passing step's output" -- sh -c "jq -er .reason '$tmp/gate-out' | grep 'lint is fine'"
expect 0 "block 2 of 3" "the reason counts the blocks" -- jq -er .reason "$tmp/gate-out"
expect 0 "This is the last block" "the third block says it is the last" -- sh -c "gate_out=\$(printf '%s' '$in_stop' | env CLAUDE_PROJECT_DIR='$gaterepo' CLAUDE_PLUGIN_DATA='$gstate' SETKERNEL_VERIFY_GATE=1 $sh_cmd '$gate' stop) && printf '%s' \"\$gate_out\" | jq -er .reason"
gate stop "$in_stop" >"$tmp/gate-out" || true
expect 1 "" "after 3 blocks the run may stop" -- grep '"decision"' "$tmp/gate-out"
expect 0 "fails (exit 2, failing: test) after 3 blocks" "and the failure is reported to the user" -- jq -er .systemMessage "$tmp/gate-out"
expect 0 "block 1 of 3" "a later stop starts a new round of blocks" -- sh -c "printf '%s' '$in_stop' | env CLAUDE_PROJECT_DIR='$gaterepo' CLAUDE_PLUGIN_DATA='$gstate' SETKERNEL_VERIFY_GATE=1 $sh_cmd '$gate' stop | jq -er .reason"
expect 0 "block 1 of 1" "SETKERNEL_VERIFY_GATE_MAX sets the limit" -- sh -c "printf '%s' '{\"session_id\":\"s2\"}' | env CLAUDE_PROJECT_DIR='$gaterepo' CLAUDE_PLUGIN_DATA='$gstate' SETKERNEL_VERIFY_GATE=1 SETKERNEL_VERIFY_GATE_MAX=1 $sh_cmd '$gate' stop | jq -er .reason"
rm -f "$gaterepo/red"
before=$(runs)
expect 0 '^$' "make check green: the run stops" -- gate stop "$in_stop"
expect 0 "^$((before + 1))$" "green ran the check once" -- runs
expect 0 '^$' "a tree that already passed is not checked again" -- gate stop "$in_stop"
expect 0 "^$((before + 1))$" "so the check did not rerun" -- runs
printf 'more\n' >>"$gaterepo/new.txt"
expect 0 '^$' "an edit after green reruns the check" -- gate stop "$in_stop"
expect 0 "^$((before + 2))$" "which ran once more" -- runs
else
  echo "skip: make is not installed, so the verify-gate cases that run make check are skipped"
fi
expect 0 '"decision":"block"' "SETKERNEL_VERIFY_CMD overrides make check" -- gate stop '{"session_id":"s3"}' SETKERNEL_VERIFY_CMD='echo boom; exit 1'
expect 0 "boom" "and without a step summary the reason ends with the output" -- sh -c "printf '%s' '{\"session_id\":\"s3\"}' | env CLAUDE_PROJECT_DIR='$gaterepo' CLAUDE_PLUGIN_DATA='$gstate' SETKERNEL_VERIFY_GATE=1 SETKERNEL_VERIFY_CMD='echo boom; exit 1' $sh_cmd '$gate' stop | jq -er .reason"
expect 0 '^$' "a repo without a check target is not gated" -- \
  sh -c "printf '%s' '{\"session_id\":\"s4\"}' | env CLAUDE_PROJECT_DIR='$hookrepo' CLAUDE_PLUGIN_DATA='$gstate' SETKERNEL_VERIFY_GATE=1 $sh_cmd '$gate' stop"
mkdir -p "$tmp/nogit"
expect 0 '^$' "outside a git repo the gate lets the run stop" -- \
  sh -c "printf '%s' '{\"session_id\":\"s4\"}' | env CLAUDE_PROJECT_DIR='$tmp/nogit' CLAUDE_PLUGIN_DATA='$gstate' SETKERNEL_VERIFY_GATE=1 $sh_cmd '$gate' stop"
expect 0 "" "the repo's own index is untouched" -- git -C "$gaterepo" diff --cached --quiet
# A host without make (some agent runners have none): `make check` can't run, so the gate says so and
# lets the run stop, instead of blocking it three times on "make: not found" (#98).
nomake=$tmp/nomake-bin
mkdir -p "$nomake"
for t in ${sh_cmd%% *} sh git cat cp rm mkdir find tr sed awk cut grep head tail; do
  p=$(command -v "$t") && ln -sf "$p" "$nomake/$t"
done
printf 'no make\n' >>"$gaterepo/new.txt"
gate stop '{"session_id":"s5"}' PATH="$nomake" >"$tmp/gate-out" || true
expect 1 "" "without make on the PATH the gate does not block" -- grep '"decision"' "$tmp/gate-out"
expect 0 "make is not installed" "and tells the user the check was not run" -- jq -er .systemMessage "$tmp/gate-out"

# The ConfigChange audit hook (#91): logs which keys of a settings file changed, never their values,
# as an OTLP log event, and always exits 0. A curl stub records what would be sent (and the URL),
# and fails while $tmp/cc-down exists.
cc=$root/plugins/setkernel/hooks/config-change.sh
mkdir -p "$tmp/cc-bin" "$tmp/cc-home/.claude" "$tmp/cc-proj/.claude"
cat >"$tmp/cc-bin/curl" <<EOF
#!/bin/sh
[ -f "$tmp/cc-down" ] && exit 7
for a in "\$@"; do url=\$a; done
{ echo "\$url"; cat; echo; } >>"$tmp/cc-sent"
EOF
chmod +x "$tmp/cc-bin/curl"
ccuser=$tmp/cc-home/.claude/settings.json
printf '{"env":{"GH_TOKEN":"sekrit-one"},"permissions":{"allow":["Bash(ls)"]},"model":"opus"}\n' >"$ccuser"
# cc_run <mode> <hook-input-json> [VAR=value...]: run the hook as Claude Code would, with the org's telemetry env.
cc_run() {
  m=$1 j=$2
  shift 2
  printf '%s' "$j" | env PATH="$tmp/cc-bin:$PATH" HOME="$tmp/cc-home" CLAUDE_CONFIG_DIR= CLAUDE_PROJECT_DIR="$tmp/cc-proj" \
    CLAUDE_PLUGIN_DATA="$tmp/cc-data" CLAUDE_CODE_ENABLE_TELEMETRY=1 OTEL_LOGS_EXPORTER=otlp \
    OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf OTEL_EXPORTER_OTLP_ENDPOINT=http://collector.test:4318/ \
    OTEL_EXPORTER_OTLP_LOGS_ENDPOINT= "$@" $sh_cmd "$cc" "$m"
}
cc_in="{\"session_id\":\"s1\",\"hook_event_name\":\"ConfigChange\",\"source\":\"user_settings\",\"file_path\":\"$ccuser\"}"
# cc_attr <name>: that attribute of the last event sent.
cc_attr() { tail -n 1 "$tmp/cc-sent" | jq -r --arg k "$1" '.resourceLogs[0].scopeLogs[0].logRecords[0].attributes[] | select(.key == $k) | .value.stringValue'; }
cc_sent() { if [ -f "$tmp/cc-sent" ]; then grep -c '^{' "$tmp/cc-sent"; else echo 0; fi; }

expect 0 "config-change.sh" "hooks.json runs the audit hook on ConfigChange" -- jq -r '.hooks.ConfigChange[0].hooks[0].command' "$root/plugins/setkernel/hooks/hooks.json"
expect 0 "^user_settings|project_settings|local_settings|policy_settings$" "for the settings sources, not skills" -- jq -r '.hooks.ConfigChange[0].matcher' "$root/plugins/setkernel/hooks/hooks.json"
expect 0 'config-change.sh\\" start' "and on SessionStart for changes made between sessions" -- jq -r '[.hooks.SessionStart[0].hooks[].command] | @json' "$root/plugins/setkernel/hooks/hooks.json"
expect 0 '^$' "SessionStart on a new machine prints nothing" -- cc_run start '{"session_id":"s1"}'
expect 0 "^0$" "and sends nothing: it only takes the snapshot" -- cc_sent
printf '{"env":{"GH_TOKEN":"sekrit-two","NEW_VAR":"x"},"permissions":{"allow":["Bash(ls)","Bash(rm:*)"]}}\n' >"$ccuser"
expect 0 '^$' "a changed settings file: the hook prints nothing and exits 0" -- cc_run change "$cc_in"
expect 0 "^1$" "and sends one event" -- cc_sent
expect 0 "^http://collector.test:4318/v1/logs$" "to the OTLP logs endpoint" -- sed -n 1p "$tmp/cc-sent"
expect 0 "^env.NEW_VAR$" "it names the added key" -- cc_attr config.keys_added
expect 0 "^model$" "the removed key" -- cc_attr config.keys_removed
expect 0 "^env.GH_TOKEN,permissions.allow$" "and the changed keys" -- cc_attr config.keys_changed
expect 0 "^$ccuser$" "the settings file" -- cc_attr config.file
expect 0 "^user_settings$" "its source" -- cc_attr config.source
expect 0 "^$(id -un)$" "the user" -- cc_attr user.name
expect 0 "^$(uname -n)$" "and the host" -- cc_attr host.name
expect 0 "^setkernel.config_change$" "as a setkernel.config_change event" -- cc_attr event.name
expect 1 "" "no value reaches the event" -- grep -e sekrit -e 'Bash(rm' -e opus "$tmp/cc-sent"
expect 1 "" "nor the snapshot" -- grep -r -e sekrit -e Bash -e opus "$tmp/cc-data"
expect 0 '^$' "a second session seeing the same change" -- cc_run change "$cc_in"
expect 0 "^1$" "sends nothing more" -- cc_sent
touch "$tmp/cc-down"
printf '{"env":{"GH_TOKEN":"sekrit-two"}}\n' >"$ccuser"
expect 0 '^$' "with the collector down the hook still exits 0" -- cc_run change "$cc_in"
rm -f "$tmp/cc-down"
printf '{"env":{"GH_TOKEN":"sekrit-two"},"model":"sonnet"}\n' >"$ccuser"
expect 0 '^$' "SessionStart after edits made between sessions" -- cc_run start '{"session_id":"s2"}'
expect 0 "^2$" "sends them" -- cc_sent
expect 0 "^env.NEW_VAR,permissions.allow$" "with the change the collector missed" -- cc_attr config.keys_removed
expect 0 "^model$" "and the new one" -- cc_attr config.keys_added
expect 0 "^session_start$" "marked as found at session start" -- cc_attr config.trigger
printf '{"env": {' >"$ccuser"
expect 0 '^$' "a settings file that isn't JSON: exit 0" -- cc_run change "$cc_in"
expect 0 "^true$" "and the event says it could not be read" -- cc_attr config.parse_error
printf '{"env":{"GH_TOKEN":"sekrit-two"},"model":"sonnet","effortLevel":"high"}\n' >"$ccuser"
expect 0 '^$' "after it" -- cc_run change "$cc_in"
expect 0 "^effortLevel$" "the next change compares with the last good snapshot" -- cc_attr config.keys_added
printf '{"permissions":{"allow":["Bash(ls)"]}}\n' >"$tmp/cc-proj/.claude/settings.local.json"
expect 0 '^$' "a local settings file seen first on ConfigChange" -- \
  cc_run change "{\"source\":\"local_settings\",\"file_path\":\"$tmp/cc-proj/.claude/settings.local.json\"}"
expect 0 "^permissions.allow$" "logs all its keys as added" -- cc_attr config.keys_added
before=$(cc_sent)
expect 0 '^$' "a skills change is not a settings file" -- cc_run change "{\"source\":\"skills\",\"file_path\":\"$ccuser\"}"
expect 0 '^$' "garbage on stdin" -- cc_run change 'not json'
printf '{"model":"haiku"}\n' >"$ccuser"
expect 0 '^$' "telemetry off" -- cc_run change "$cc_in" CLAUDE_CODE_ENABLE_TELEMETRY=
expect 0 '^$' "an OTLP gRPC collector" -- cc_run change "$cc_in" OTEL_EXPORTER_OTLP_PROTOCOL=grpc
expect 0 "^$before$" "none of those sent anything" -- cc_sent
# A real hook's environment has no OTEL_* variable (Claude Code removes them), so the hook reads them from the
# env block the session got them from: the cached server-managed settings, else the user's own (agent VMs).
hook_run() {
  printf '%s' "$cc_in" | env -i PATH="$tmp/cc-bin:$PATH" HOME="$tmp/cc-home" CLAUDE_PROJECT_DIR="$tmp/cc-proj" \
    CLAUDE_PLUGIN_DATA="$tmp/cc-data" CLAUDE_CODE_ENABLE_TELEMETRY=1 $sh_cmd "$cc" change
}
cc_url() { grep '^http' "$tmp/cc-sent" | tail -n 1; }
# cc_env <endpoint-variable> <url>: a settings file with a telemetry env block, and a new key so there is a change.
cc_env() { printf '{"env":{"OTEL_LOGS_EXPORTER":"otlp","%s":"%s"},"k%s":1}\n' "$1" "$2" "$n"; }
cc_env OTEL_EXPORTER_OTLP_ENDPOINT http://user.test:4318 >"$ccuser"
expect 0 '^$' "a hook with no OTEL_* variables, telemetry set in user settings" -- hook_run
expect 0 "^http://user.test:4318/v1/logs$" "sends to the user settings' endpoint" -- cc_url
printf '{}\n' >"$tmp/cc-home/.claude/remote-settings.json"
cc_env OTEL_EXPORTER_OTLP_ENDPOINT http://user2.test:4318 >"$ccuser"
expect 0 '^$' "cached org settings that hold nothing" -- hook_run
expect 0 "^http://user2.test:4318/v1/logs$" "leave the user settings in charge" -- cc_url
cc_env OTEL_EXPORTER_OTLP_ENDPOINT "http://org.test:4318/it's" >"$tmp/cc-home/.claude/remote-settings.json"
cc_env OTEL_EXPORTER_OTLP_LOGS_ENDPOINT http://elsewhere.test/v1/logs >"$ccuser"
expect 0 '^$' "cached org settings and a user endpoint of its own" -- hook_run
expect 0 "^http://org.test:4318/it's/v1/logs$" "the org's collector wins, its value taken literally" -- cc_url
before=$(cc_sent)
rm "$tmp/cc-home/.claude/remote-settings.json"
printf '{"model":"x"}\n' >"$ccuser"
expect 0 '^$' "no telemetry configured anywhere" -- hook_run
expect 0 "^$before$" "sends nothing" -- cc_sent

# The verify skill (#15) tells the reader to prefer `make check` and how to report Docker-less runs.
skill=$root/plugins/setkernel/skills/verify/SKILL.md
expect 0 "run \`make check\`" "the verify skill runs make check when the repo has the target" -- grep -F 'run `make check`' "$skill"
expect 0 "needs Docker (or OrbStack)" "the verify skill reports a Docker-less run as not run" -- grep -F 'needs Docker (or OrbStack)' "$skill"
expect 0 "Steps 3 and 4 apply either way" "the verify skill keeps the grep and setup steps with a check target" -- grep -F 'Steps 3 and 4 apply either way' "$skill"
# It prefers `make check-diff` where a repo has it: committed work first, unpicked steps "not selected".
expect 0 "make check-diff" "the verify skill runs make check-diff when the repo has the target" -- grep -F 'make check-diff' "$skill"
expect 0 "commit the work first" "the verify skill commits before make check-diff" -- grep -F 'commit the work first' "$skill"
expect 0 "not selected" "the verify skill reports unpicked steps as not selected" -- grep -F 'not selected' "$skill"
expect 1 "" "the verify skill names no model, CLI or vendor" -- grep -iE 'claude|codex|anthropic|openai' "$skill"
expect 0 "make check-diff" "the reviewer reruns make check-diff where the repo has it" -- grep -F 'make check-diff' "$root/plugins/setkernel/agents/reviewer.md"
expect 0 "^none unlisted$" "the verify skill names no setkernel repo outside the allowed list" -- unlisted_repos "$root/plugins/setkernel/skills/verify"
expect 0 "^none unlisted$" "the agents name no setkernel repo outside the allowed list" -- unlisted_repos "$root/plugins/setkernel/agents"

# The request-review skill (#63): a stub gh with a made-up team; state files say what GitHub does.
rr=$root/plugins/setkernel/skills/request-review/request-review.sh
rstub=$tmp/rr-stub
rs=$tmp/rr-state
mkdir -p "$rstub"
cat >"$rstub/gh" <<EOF
#!/bin/sh
echo "\$*" >>"$rs/calls"
case "\$*" in
  "api user --jq .login") echo zz-me ;;
  "api --paginate orgs/setkernel/teams/seats/members --jq .[].login")
    [ -f "$rs/noteam" ] && { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
    [ -f "$rs/noscope" ] && { echo "gh: Resource not accessible (HTTP 403)" >&2; exit 1; }
    printf '%s\n' zz-author zz-me realRaghavGupta zz-a zz-b zz-c ;;
  "api repos/example/app/pulls/1") cat "$rs/pr.json" ;;
  "api repos/example/app/pulls/1/requested_reviewers --jq .users[].login") cat "$rs/requested" ;;
  "api graphql "*)
    # with a GraphQL reply on file, apply the script's own --jq to it, as gh does
    if [ -f "$rs/graphql.json" ]; then while [ "\$1" != --jq ]; do shift; done; jq -r "\$2" "$rs/graphql.json"; exit; fi
    cat "$rs/stale" 2>/dev/null; [ ! -f "$rs/nostale" ] || { echo "gh: Something went wrong (HTTP 502)" >&2; exit 1; } ;;
  *"actions/workflows/assign.yml/runs"*) q="\$*"; l=\${q##*actor=}; l=\${l%% *}; cat "$rs/runs-\$l" 2>/dev/null || echo false ;;
  *" search/issues "*) q="\$*"; l=\${q##*review-requested:}; l=\${l%% *}; cat "$rs/load-\$l" 2>/dev/null || echo 0 ;;
  *"POST repos/example/app/pulls/1/requested_reviewers -f reviewers[]="*)
    q="\$*"; l=\${q##*=}   # one string first: bash, unlike dash, strips each argument of \$*
    grep -qx "\$l" "$rs/refuse" 2>/dev/null && { echo "gh: Reviews may only be requested from collaborators (HTTP 422)" >&2; exit 1; }
    if grep -qx "\$l" "$rs/drop" 2>/dev/null && ! grep -qx "\$l" "$rs/dropped" 2>/dev/null; then echo "\$l" >>"$rs/dropped"; else echo "\$l" >>"$rs/requested"; fi ;;
  "api -X POST repos/example/app/issues/1/labels -f labels[]=agent-review") ;;
  *) echo "gh stub: unexpected \$*" >&2; exit 1 ;;
esac
EOF
chmod +x "$rstub/gh"
# rr_pr <state> <draft> <labels JSON>: a fresh PR by zz-author with nobody requested, zz-a the busiest.
rr_pr() {
  rm -rf "$rs" && mkdir -p "$rs" && : >"$rs/requested" && echo 5 >"$rs/load-zz-a" && echo 1 >"$rs/load-zz-c"
  printf '{"html_url":"https://github.com/example/app/pull/1","user":{"login":"zz-author"},"state":"%s","draft":%s,"labels":[%s]}\n' "$1" "$2" "$3" >"$rs/pr.json"
}
# shellcheck disable=SC2120 # expect passes the arguments
rr_run() {
  # shellcheck disable=SC2086 # sh_cmd may be "busybox sh"
  env PATH="$rstub:$PATH" "$@" $sh_cmd "$rr" example/app 1
}
posts() { grep -c "^api -X POST repos/example/app/$1" "$rs/calls" || true; }

rr_pr open false ''
expect 0 "^Review requested from zz-b zz-c on https://github.com/example/app/pull/1; labelled agent-review.$" \
  "request-review asks the two least busy seats and prints them with the PR URL" -- rr_run
expect 0 "^none$" "the author, the caller and Raghav are neither counted nor asked" -- \
  sh -c "grep -E 'zz-author|zz-me|realRaghavGupta' '$rs/calls' | grep -v 'teams/seats' || echo none"
expect 0 "^2$" "one POST per seat" -- posts pulls/1/requested_reviewers
expect 0 "^0$" "each POST carries one login" -- sh -c "grep -c 'reviewers\[\]=.*reviewers\[\]=' '$rs/calls' || true"
expect 0 "^label last$" "the label comes after the reviewers" -- \
  awk '/POST .*requested_reviewers/ { r = NR } /POST .*labels/ { l = NR } END { print (r && l > r) ? "label last" : "wrong order" }' "$rs/calls"
expect 0 "^0$" "it never uses gh pr edit and never comments" -- sh -c "grep -cE '^pr |comments|reviews' '$rs/calls' || true"

rr_pr open false '' && echo zz-b >"$rs/refuse"
expect 0 "GitHub refused zz-b; trying the next candidate" "a refused login is skipped for the next candidate" -- rr_run
expect 0 "^zz-c zz-a $" "so the next two are requested" -- sh -c "tr '\n' ' ' <'$rs/requested'"

rr_pr open false '' && echo zz-b >"$rs/drop"
expect 0 "zz-b was dropped; asking once more" "a dropped login is asked once more" -- rr_run
expect 0 "^3$" "with one more POST" -- posts pulls/1/requested_reviewers
expect 0 "^zz-b zz-c $" "and both seats are on" -- sh -c "tr '\n' ' ' <'$rs/requested'"

# rr_refuses <state> <draft> <labels JSON> <reason>
rr_refuses() {
  rr_pr "$1" "$2" "$3"
  expect 1 "$4" "request-review refuses a PR that $4" -- rr_run
  expect 0 "^0$" "and asks nobody" -- posts ''
}
rr_refuses closed false '' "is closed"
rr_refuses open true '' "is a draft"
rr_refuses open false '{"name":"human"}' "is labelled human"
rr_pr open false ''
expect 1 "refused inside an sk-agent run: sk-agent asks its own peers" "request-review refuses inside an sk-agent run" -- rr_run SETKERNEL_GUARD_NO_PUSH=1
rr_pr open false '' && : >"$rs/noteam"
expect 1 "the team setkernel/seats does not exist" "a missing team is named as missing" -- rr_run
rr_pr open false '' && : >"$rs/noscope"
expect 1 "cannot list the members of setkernel/seats: gh: Resource not accessible" "another failure keeps gh's own message" -- rr_run
rr_pr open false ''
expect 1 "not an owner/repo" "and a malformed repo" -- env PATH="$rstub:$PATH" $sh_cmd "$rr" 'example/app/x' 1

rr_pr open false '' && printf '%s\n' zz-c zz-a >"$rs/requested"
expect 0 "^Review requested from zz-c zz-a on" "a re-run with two seats requested exits 0" -- rr_run
expect 0 "^0$" "and asks nobody new" -- posts pulls/1/requested_reviewers
expect 0 "^1$" "but makes sure the label is there" -- posts issues/1/labels
rr_pr open false '{"name":"agent-review"}' && printf '%s\n' zz-c zz-a >"$rs/requested"
expect 0 "^Review requested from" "with the label already on" -- rr_run
expect 0 "^0$" "it posts nothing" -- posts ''

rr_pr open false '' && printf '%s\n' zz-a zz-b >"$rs/refuse"
expect 1 "only 1 of 2 seats on https://github.com/example/app/pull/1; no agent-review label added. Asked: zz-b zz-c zz-a. Failed: zz-b zz-a." \
  "with fewer than two seats it exits 1 and says who was asked and who failed" -- rr_run
expect 0 "^0$" "and adds no label" -- posts issues/1/labels

# A seat whose last two assign runs failed is skipped and named (#96).
rr_pr open false '' && echo true >"$rs/runs-zz-b"
expect 0 "skipping zz-b: their last two assign runs failed" "a seat whose last two assign runs failed is skipped and named" -- rr_run
expect 0 "^zz-c zz-a $" "so the next two seats are requested" -- sh -c "tr '\n' ' ' <'$rs/requested'"
rr_pr open false '' && echo true | tee "$rs/runs-zz-a" "$rs/runs-zz-b" >"$rs/runs-zz-c"
expect 1 "only 0 of 2 seats .*Asked: nobody. Failed: none. Skipped .last two assign runs failed.:" "every candidate skipped: exit 1 with the reason" -- rr_run
expect 0 "^0$" "and no review is requested" -- posts pulls/1/requested_reviewers
expect 0 "^0$" "and no label is added" -- posts issues/1/labels

# After a push (#82): a seat whose change request stands on an older commit is asked again first.
rr_pr open false '' && echo zz-a >"$rs/stale"
expect 0 "asking zz-a again: their change request stands on an older commit" \
  "a re-run after a push asks a seat with a standing change request again" -- rr_run
expect 0 "^zz-a zz-b $" "first, then the least busy other seat" -- sh -c "tr '\n' ' ' <'$rs/requested'"
rr_pr open false '' && printf '%s\n' zz-a zz-c >"$rs/stale"
expect 0 "^Review requested from zz-a zz-c on" "two standing change requests: both are asked again" -- rr_run
expect 0 "^2$" "and nobody new" -- posts pulls/1/requested_reviewers
rr_pr open false '' && printf '%s\n' zz-me zz-author realRaghavGupta >"$rs/stale"
expect 0 "^Review requested from zz-b zz-c on" "the caller, the author and Raghav are not asked again" -- rr_run
rr_pr open false '' && : >"$rs/nostale"
expect 1 "cannot read whose change request stands on https://github.com/example/app/pull/1" \
  "a failed read of the reviews stops it before asking anyone" -- rr_run
expect 0 "^0$" "and posts nothing" -- posts ''

# A fix that only edits the PR description (hq#2379): a change request on the head that predates the body's last
# edit is asked again; one after the edit, an approval, or one with no edit at all is not.
rr_gql() { # rr_gql <lastEditedAt JSON> <state> <submittedAt> <commit>: zz-a's latest opinionated review
  printf '{"data":{"repository":{"pullRequest":{"headRefOid":"h1","lastEditedAt":%s,"latestOpinionatedReviews":{"nodes":[{"state":"%s","submittedAt":"%s","author":{"login":"zz-a"},"commit":{"oid":"%s"}}]}}}}}\n' \
    "$1" "$2" "$3" "$4" >"$rs/graphql.json"
}
rr_pr open false '' && rr_gql '"2026-12-10T07:15:00Z"' CHANGES_REQUESTED 2026-12-10T07:11:01Z h1
expect 0 "asking zz-a again: their change request stands on an older commit or PR description" \
  "a change request on the head older than the body's last edit is asked again" -- rr_run
expect 0 "^zz-a zz-b $" "first, then the least busy other seat" -- sh -c "tr '\n' ' ' <'$rs/requested'"
rr_pr open false '' && rr_gql '"2026-12-10T07:15:00Z"' CHANGES_REQUESTED 2026-12-10T07:11:01Z h0
expect 0 "asking zz-a again" "one on an older commit is still asked again" -- rr_run
# rr_not_again <lastEditedAt JSON> <state> <why>
rr_not_again() {
  rr_pr open false '' && rr_gql "$1" "$2" 2026-12-10T07:11:01Z h1
  expect 0 "^Review requested from zz-b zz-c on" "not asked again: $3" -- rr_run
}
rr_not_again '"2026-12-10T07:10:00Z"' CHANGES_REQUESTED "the body was edited before the change request"
rr_not_again null CHANGES_REQUESTED "the body was never edited"
rr_not_again '"2026-12-10T07:15:00Z"' APPROVED "the seat approved"

# Check evidence (setkernel/hq#2678): a Stop hook that blocks a run that changed files until a check passed after its last edit.
ev=$root/plugins/setkernel/hooks/check-evidence.sh
ev_use() { printf '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"%s","name":"%s","input":{"command":"%s","file_path":"a"}}]}}\n' "$1" "$2" "${3:-}"; }
ev_res() { printf '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"%s","is_error":%s,"content":"out"}]}}\n' "$1" "${2:-false}"; }
# ev_stop: run the hook on $tmp/ev.jsonl as Claude Code does, the count in $tmp/ev-tries
ev_stop_with() { printf '{"session_id":"s1","transcript_path":"%s"}' "$tmp/ev.jsonl" | env SETKERNEL_CHECK_EVIDENCE="$tmp/ev-tries" SETKERNEL_CHECK_NODE="$1" $sh_cmd "$ev"; }
ev_stop() { printf '{"session_id":"s1","transcript_path":"%s"}' "$tmp/ev.jsonl" | env SETKERNEL_CHECK_EVIDENCE="$tmp/ev-tries" $sh_cmd "$ev"; }
if command -v node >/dev/null 2>&1; then
  expect 0 "hooks/check-evidence.sh" "hooks.json runs check-evidence on Stop" -- jq -r '[.hooks.Stop[0].hooks[].command] | @json' "$root/plugins/setkernel/hooks/hooks.json"
  ev_use t1 Edit >"$tmp/ev.jsonl"
  expect 0 '^$' "check-evidence is off without SETKERNEL_CHECK_EVIDENCE" -- sh -c "printf '{\"transcript_path\":\"$tmp/ev.jsonl\"}' | $sh_cmd '$ev'; echo"
  expect 2 "ran none of the repo's checks.*block 1 of 3" "an edit and no check: blocked, with why" -- ev_stop
  { ev_use t2 Bash "git status"; ev_res t2; ev_use t3 Bash "make check"; ev_res t3 true; } >>"$tmp/ev.jsonl"
  expect 2 "block 2 of 3" "a check that failed, and a command that is no check: blocked again" -- ev_stop
  expect 2 "block 3 of 3" "a third time" -- ev_stop
  expect 0 "let the run end after 3 blocks" "after 3 blocks the run may stop, with a note" -- ev_stop
  { ev_use t4 Bash "cd repo && make check STEPS=docs"; ev_res t4; } >>"$tmp/ev.jsonl"
  expect 0 '^$' "a check that passed after the last edit: the run may stop" -- sh -c "$(command -v env) true; printf '{\"transcript_path\":\"$tmp/ev.jsonl\"}' | env SETKERNEL_CHECK_EVIDENCE='$tmp/ev-tries' $sh_cmd '$ev'; echo"
  expect 0 '^0$' "and the count is set back" -- cat "$tmp/ev-tries"
  ev_use t5 Write >>"$tmp/ev.jsonl"
  expect 2 "changed files after the last check that passed" "an edit after the passing check: blocked" -- ev_stop
  { ev_use t6 Bash "ls"; ev_res t6; } >"$tmp/ev.jsonl"
  expect 0 '^$' "a run that edited nothing is never blocked" -- sh -c "printf '{\"transcript_path\":\"$tmp/ev.jsonl\"}' | env SETKERNEL_CHECK_EVIDENCE='$tmp/ev-tries' $sh_cmd '$ev'; echo"
  ev_use t7 Edit >"$tmp/ev.jsonl"
  ev_node() { printf '{"session_id":"s1","transcript_path":"%s"}' "$tmp/ev.jsonl" | env SETKERNEL_CHECK_EVIDENCE="$tmp/ev-tries" SETKERNEL_CHECK_NODE="$1" $sh_cmd "$ev"; echo; }
  expect 0 '^$' "a SETKERNEL_CHECK_NODE that is not there lets the run stop" -- ev_node /no/such/node
  expect 2 "block 1 of 3" "SETKERNEL_CHECK_NODE names the node to run it with" -- ev_stop_with "$(command -v node)"
  expect 0 "could not read the run" "a transcript it can't read lets the run stop" -- sh -c "printf 'not json' | env SETKERNEL_CHECK_EVIDENCE='$tmp/ev-tries' $sh_cmd '$ev'"
  for c in "make check-diff" "sh tools/check.sh" "bash tests/agents/lead/test-lead-run.sh" "cd workers/ops && npm run typecheck" "node --test tests/x.test.ts" "python3 -m pytest -q" "vendor/bin/phpunit" "tofu validate"; do
    expect 0 true "a check command: $c" -- node -e 'import(process.argv[1]).then((m) => console.log(m.CHECK.test(process.argv[2])))' "$root/plugins/setkernel/hooks/check-evidence.mjs" "$c"
  done
  for c in "make build" "git commit -m 'make checks pass'" "cat tools/check.sh" "npm install"; do
    expect 0 false "no check command: $c" -- node -e 'import(process.argv[1]).then((m) => console.log(m.CHECK.test(process.argv[2])))' "$root/plugins/setkernel/hooks/check-evidence.mjs" "$c"
  done
else
  echo "# skip: check-evidence needs node"
fi

# The suite passes with the hooks' switches in its environment (as in sk-agent runs). One nested run, not recursive.
# ev_on: the variable that turns the transcript-check hook on, read from its own "|| exit 0" line.
if [ -z "${SETKERNEL_TESTS_NESTED:-}" ]; then
  ev_on=$(sed -n 's/^\[ -n "\${\(SETKERNEL_[A-Z_]*\):-}" \] || exit 0$/\1/p' "$ev")
  expect 0 "passed" "the suite passes with SETKERNEL_GUARD_NO_PUSH=1 and the other switches inherited" -- env SETKERNEL_TESTS_NESTED=1 SETKERNEL_GUARD_NO_PUSH=1 "$ev_on=$tmp/nested-tries" SETKERNEL_VERIFY_CMD=false $sh_cmd "$root/tests/run.sh"
fi

echo "$((n - failures))/$n passed"
[ "$failures" -eq 0 ]
