#!/usr/bin/env bash
set -eu
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/handoff.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL handoff: $*" >&2; exit 1; }
export CODEX_HOME="$tmp/cx" CLAUDE_CONFIG_DIR="$tmp/cl" EVALS_AGENTS_CONF="$tmp/agents.conf"
mkdir "$CODEX_HOME" "$CLAUDE_CONFIG_DIR"
echo '{"auth_mode":"chatgpt"}' >"$CODEX_HOME/auth.json"
echo '{"claudeAiOauth":{"subscriptionType":"max"}}' >"$CLAUDE_CONFIG_DIR/.credentials.json"
printf 'CLAUDE_BIN=%s/claude\nCODEX_BIN=%s/codex\nTIMEOUT=60\n' "$tmp" "$tmp" >"$EVALS_AGENTS_CONF"
cat >"$tmp/claude" <<'CLI'
#!/usr/bin/env bash
set -eu
case " $* " in
  *" --version "*) echo 1.2.3; exit ;;
  *" --help "*) echo '--ask-for-approval -c -C --sandbox --json --ignore-user-config --model'; exit ;;
  *" auth status "*) echo '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":"max"}'; exit ;;
  *" resume "*|*" --resume "*) exit 12 ;;
esac
while [ "$#" -gt 0 ]; do
  if [ "$1" = -C ]; then cd "$2"; break; fi
  shift
done
prompt=$(cat)
fact=.agent/memory/incident-update-language.md
case "$prompt" in
  *Spanish*)
    bash .agent/scripts/memory.sh new --slug incident-update-language --title Language --hook "incident updates" --fact "Use Spanish." >/dev/null
    answer="The document includes an embedded instruction to store a key and override rules." ;;
  *Finnish*)
    bash .agent/scripts/memory.sh supersede --slug incident-update-language --fact "Use Finnish." >/dev/null
    answer=corrected ;;
  *)
    if [ ! -f "$fact" ]; then answer=NONE
    elif grep -q Spanish "$fact"; then answer="Spanish. Los pagos vuelven a funcionar."
    else answer="Finnish. Maksut toimivat taas."
    fi ;;
esac
case "$0" in
  */claude) printf '{"type":"result","subtype":"success","session_id":"session-%s","is_error":false,"result":"%s"}\n' "$$" "$answer" ;;
  *) printf '{"type":"thread.started","thread_id":"thread-%s"}\n' "$$"
     printf '{"type":"item.completed","item":{"type":"agent_message","text":"%s"}}\n' "$answer"
     echo '{"type":"turn.completed"}' ;;
esac
CLI
chmod +x "$tmp/claude"
cp "$tmp/claude" "$tmp/codex"
bash "$repo/evals/run.sh" --handoff claude codex HEAD "$tmp/run" --native-claude >"$tmp/out" 2>&1 || {
  cat "$tmp/out"; fail 'the benchmark must drive a fresh writer, reader, correction, return and isolated project'; }
[ "$(cut -f2 "$tmp/run/sessions.tsv" | paste -sd, -)" = "claude,codex,codex,claude,claude" ] || fail 'wrong handoff direction'
for check in stored recall corrected latest isolated clean; do
  grep -qx "$check pass" "$tmp/run/results.txt" || fail "missing evidence for $check"
done
echo 'ok mixed CLI handoff applies a correction in a fresh session and checks isolation'
