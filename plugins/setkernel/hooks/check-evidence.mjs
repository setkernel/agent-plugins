// check-evidence (setkernel/hq#2678), run by check-evidence.sh on Stop with the hook input on stdin.
// Reads the transcript: a run that used Edit or Write may stop only when a Bash command that runs
// a repo's checks passed after the last of them. Exit 2 sends the stderr line back to Claude, which
// goes on; after TRIES blocks in a row it lets the run stop with a line, so a check that can't pass
// never loops. CI still decides the merge: this only saves a review round on a red PR.
import { readFileSync, writeFileSync } from "node:fs";

export const TRIES = 3;
// `make check` and its variants, the scripts behind it, and the test runners the setkernel repos use
export const CHECK = /(^|[\s;&|(])(make\s+(-\S+\s+(\S+\s+)?)*check\S*|(sh|bash)\s+\S*tools\/(check|run-tests)\.sh|(bash|sh)\s+\S*tests?\/\S+\.sh|(npm|pnpm|yarn)\s+(run\s+)?(test|check|typecheck|lint)\S*|node\s+--test|npx\s+(vitest|tsc)|pytest|python3?\s+-m\s+(pytest|unittest)|composer\s+(run\s+)?(test|check|lint)\S*|vendor\/bin\/(phpunit|phpcs|phpstan)|cargo\s+(test|check|clippy)|go\s+(test|vet)|tofu\s+(validate|fmt)|ansible-lint|shellcheck)\b/;
const EDITS = new Set(["Edit", "Write", "MultiEdit", "NotebookEdit"]);

// why the run may not stop yet, or null. lines: the transcript, one JSON event a line.
export function refusal(lines) {
  let edit = -1, passed = -1, n = 0;
  const checks = new Map(); // a check command's tool_use id -> its place
  for (const l of lines) {
    let e;
    try { e = JSON.parse(l); } catch { continue; }
    for (const c of Array.isArray(e?.message?.content) ? e.message.content : []) {
      n++;
      if (c?.type === "tool_use" && EDITS.has(c.name)) edit = n;
      else if (c?.type === "tool_use" && c.name === "Bash" && CHECK.test(String(c.input?.command ?? ""))) checks.set(String(c.id), n);
      else if (c?.type === "tool_result" && checks.has(String(c.tool_use_id)) && c.is_error !== true) passed = checks.get(String(c.tool_use_id));
    }
  }
  if (edit < 0 || passed > edit) return null;
  return passed < 0 ? "You changed files and ran none of the repo's checks. Run the checks its AGENTS.md names for this change, fix what fails, then finish."
    : "You changed files after the last check that passed. Run the repo's checks again, fix what fails, then finish.";
}

// -> the exit code, the new count of blocks, and what to print
export function decide(lines, tries) {
  const why = refusal(lines);
  if (why === null) return { code: 0, tries: 0, say: "" };
  if (tries >= TRIES) return { code: 0, tries, say: JSON.stringify({ systemMessage: `check-evidence let the run end after ${TRIES} blocks with no passing check since the last edit (setkernel/hq#2678)` }) };
  return { code: 2, tries: tries + 1, say: `${why} If no check can run here, say which and why in your report. (check-evidence, block ${tries + 1} of ${TRIES})` };
}

// import.meta.main: Node 24.2 and later; on an older Node the hook does nothing, and the run stops
if (import.meta.main) {
  // any fault of the hook itself lets the run stop: exit 0, never another code
  let code = 0;
  try {
    const file = process.argv[2] ?? "";
    const input = JSON.parse(readFileSync(0, "utf8"));
    let tries = 0;
    try { tries = Number(readFileSync(file, "utf8")) || 0; } catch { /* the first block */ }
    const d = decide(readFileSync(String(input.transcript_path), "utf8").split("\n"), tries);
    if (file) writeFileSync(file, `${d.tries}\n`);
    code = d.code;
    if (code === 2) console.error(d.say); else if (d.say) console.log(d.say);
  } catch (e) { console.log(JSON.stringify({ systemMessage: `check-evidence could not read the run: ${String(e).slice(0, 200)}` })); }
  process.exit(code);
}
