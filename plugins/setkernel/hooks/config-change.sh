#!/bin/sh
# config-change: log every change to a Claude Code settings file as an OTel log event (#91).
#   sh config-change.sh         ConfigChange: the hook JSON on stdin names the source and file_path.
#   sh config-change.sh start   SessionStart: check the user, project and local settings files for
#                               changes made while no session was running. Prints nothing.
# The event carries the settings file, the names of the keys that were added, removed or changed,
# the user and the host. Never a value: settings can hold tokens in `env`. A key is a path of object
# keys (`permissions.allow`, `env.GH_TOKEN`); an array is one key, so any edit to it changes that key.
# To tell what changed, it keeps a snapshot per settings file in CLAUDE_PLUGIN_DATA: each key's name
# and a 32-bit hash of its value, never the value. A file seen for the first time at SessionStart only
# gets a snapshot; one seen first on ConfigChange logs all its keys as added. No key changed (a second
# session seeing the same change, a whitespace edit): nothing is logged.
# The snapshot moves on only after the collector accepted the event, so a change made while the
# collector was unreachable is logged with the next one.
# Sends OTLP/HTTP JSON to the endpoint Claude Code's own telemetry uses (OTEL_EXPORTER_OTLP_LOGS_ENDPOINT,
# else OTEL_EXPORTER_OTLP_ENDPOINT + /v1/logs), only while CLAUDE_CODE_ENABLE_TELEMETRY=1 and
# OTEL_LOGS_EXPORTER is otlp. It sends no OTEL_EXPORTER_OTLP_HEADERS: the org collector takes none.
# Claude Code removes the OTEL_* variables from a hook's environment, so without OTEL_LOGS_EXPORTER they come
# from the `env` block of the cached server-managed settings (remote-settings.json), else of the user's
# settings.json (agent VMs).
# Blocks nothing: every path exits 0, and it prints nothing. POSIX sh; needs jq and curl, else does nothing.
mode=${1:-change}
exec >/dev/null 2>&1

[ "${CLAUDE_CODE_ENABLE_TELEMETRY:-}" = 1 ] || exit 0
command -v jq && command -v curl || exit 0
if [ -z "${OTEL_LOGS_EXPORTER:-}" ]; then
  # One file's block, never a mix: a user's per-signal endpoint must not override the org's collector.
  for f in "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/remote-settings.json" "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json"; do
    vars=$(jq -r '.env // {} | select(.OTEL_LOGS_EXPORTER) | to_entries[]
      | select(.key | test("^OTEL_[A-Z_]+$")) | "\(.key)=\(.value | tostring | @sh)"' "$f") && [ -n "$vars" ] &&
      { eval "$vars"; break; }
  done
fi
case ,${OTEL_LOGS_EXPORTER:-}, in *,otlp,*) ;; *) exit 0 ;; esac
case ${OTEL_EXPORTER_OTLP_LOGS_PROTOCOL:-${OTEL_EXPORTER_OTLP_PROTOCOL:-http/protobuf}} in grpc) exit 0 ;; esac
url=${OTEL_EXPORTER_OTLP_LOGS_ENDPOINT:-}
if [ -z "$url" ]; then
  [ -n "${OTEL_EXPORTER_OTLP_ENDPOINT:-}" ] || exit 0
  url=${OTEL_EXPORTER_OTLP_ENDPOINT%/}/v1/logs
fi

state=${CLAUDE_PLUGIN_DATA:-${TMPDIR:-/tmp}/setkernel}/config-change
mkdir -p "$state" || exit 0
input=$(cat)
sid=$(printf '%s' "$input" | jq -r '.session_id // "" | strings') || sid=
user=$(id -un) || user=unknown
host=$(uname -n) || host=unknown

# keys <file>: the file's keys as {"a.b": hash}. A missing file has none. Fails on a file that isn't JSON.
keys() {
  if [ -f "$1" ]; then
    jq -c 'def h: tojson | explode | reduce .[] as $c (5381; (. * 33 + $c) % 4294967296);
      . as $root | if type != "object" then error("not an object") else . end
      | reduce (paths(type != "object" or length == 0) | select(all(.[]; type == "string"))) as $p
          ({}; .[$p | join(".")] = ($root | getpath($p) | h))' "$1"
  else
    echo '{}'
  fi
}

# check <source> <file> <trigger>: log the keys of <file> that differ from its snapshot, then move the snapshot on.
check() {
  src=$1 file=$2 trigger=$3
  # One snapshot per source and settings folder: a staged change is shown to the hook as a copy beside
  # the settings file, and that copy must compare with the file it stands for.
  dir=$(cd "$(dirname "$file")" 2>/dev/null && pwd -P) || dir=$(dirname "$file")
  snap=$state/$(printf '%s %s' "$src" "$dir" | cksum | cut -d' ' -f1).json
  [ "$trigger" = session_start ] && [ ! -f "$snap" ] && first=1 || first=
  now=$state/now.$$
  if keys "$file" >"$now"; then
    parse_error=false
  else
    parse_error=true
    cp "$snap" "$now" 2>/dev/null || echo '{}' >"$now"
  fi
  if [ -n "$first" ]; then
    [ "$parse_error" = false ] && mv "$now" "$snap"
    rm -f "$now"
    return 0
  fi
  [ -f "$snap" ] || echo '{}' >"$snap"
  body=$(jq -n -c --slurpfile old "$snap" --slurpfile new "$now" \
    --arg src "$src" --arg file "$file" --arg trigger "$trigger" --argjson parse_error "$parse_error" \
    --arg user "$user" --arg host "$host" --arg sid "$sid" --arg ns "$(date +%s)000000000" '
    $old[0] as $o | $new[0] as $n
    | [$n | keys[] | select($o[.] == null)] as $added
    | [$o | keys[] | select($n[.] == null)] as $removed
    | [$n | keys[] | select($o[.] != null and $o[.] != $n[.])] as $changed
    | if ($added + $removed + $changed | length) == 0 and ($parse_error | not) then empty else
      def s($k; $v): {key: $k, value: {stringValue: $v}};
      {resourceLogs: [{
        resource: {attributes: [s("service.name"; "claude-code"), s("host.name"; $host)]},
        scopeLogs: [{scope: {name: "setkernel.config_change"}, logRecords: [{
          timeUnixNano: $ns, observedTimeUnixNano: $ns, severityNumber: 9, severityText: "INFO",
          body: {stringValue: "setkernel.config_change"},
          attributes: ([
            s("event.name"; "setkernel.config_change"), s("config.source"; $src), s("config.file"; $file),
            s("config.trigger"; $trigger), s("config.keys_added"; $added | join(",")),
            s("config.keys_removed"; $removed | join(",")), s("config.keys_changed"; $changed | join(",")),
            s("config.parse_error"; $parse_error | tostring), s("user.name"; $user), s("host.name"; $host)
          ] + if $sid == "" then [] else [s("session.id"; $sid)] end)
        }]}]
      }]} end')
  if [ -n "$body" ]; then
    printf '%s' "$body" | curl -sf --connect-timeout 2 -m 4 -o /dev/null \
      -H 'Content-Type: application/json' --data-binary @- "$url" || { rm -f "$now"; return 0; }
  fi
  mv "$now" "$snap"
  rm -f "$now"
}

if [ "$mode" = start ]; then
  user_dir=${CLAUDE_CONFIG_DIR:-$HOME/.claude}
  project=${CLAUDE_PROJECT_DIR:-$(pwd)}
  check user_settings "$user_dir/settings.json" session_start
  check project_settings "$project/.claude/settings.json" session_start
  check local_settings "$project/.claude/settings.local.json" session_start
  exit 0
fi

src=$(printf '%s' "$input" | jq -r '.source // "" | strings') || exit 0
file=$(printf '%s' "$input" | jq -r '.file_path // "" | strings') || exit 0
case $src in user_settings | project_settings | local_settings | policy_settings) ;; *) exit 0 ;; esac
[ -n "$file" ] || exit 0
check "$src" "$file" config_change
exit 0
