#!/usr/bin/env bash
W=/var/tmp/nm-daemon-tmp/tmp.UqlU3IGnqa
WT={run-worktree}
E=~/.no-mistakes/evidence/01M8Q1C31PB473RRFPTTZ1FNTA
rm -f $W/em/port $W/em/requests.log; node $W/em/emu.js & EMU=$!
trap 'kill $EMU; wait $EMU' EXIT
for _ in $(seq 100); do [ -s $W/em/port ] && break; read -t 0.1 <> <(:); done
PORT=$(cat $W/em/port)
mk() { # name profiles...
  H=$W/$1; rm -rf $H; mkdir -p $H/fm/{config,data,state}; shift
  local p
  for p in "$@"; do mkdir -p $H/$p
    tok=fake-primary; [ $p = .claude-secondary ] && tok=fake-secondary
    printf '{"claudeAiOauth":{"accessToken":"%s","expiresAt":4102444800000,"subscriptionType":"max","scopes":["user:profile"]}}' $tok > $H/$p/.credentials.json
  done
}
accounts() { local n=1 p; : > $H/fm/config/claude-accounts; for p in "$@"; do echo "a$n:$H/$p" >> $H/fm/config/claude-accounts; n=$((n+1)); done; }
run() { # script-root selected-profile-or-empty args...
  local root=$1 sel=$2; shift 2
  env -i HOME=$H PATH=$W/stub:/usr/bin:/bin TZ=America/New_York HTTPS_PROXY=http://127.0.0.1:$PORT NODE_TLS_REJECT_UNAUTHORIZED=0 \
    ${sel:+CLAUDE_CONFIG_DIR=$H/$sel} FM_HOME=$H/fm FM_RESOURCE_QUOTA_TIMEOUT=30 bash $root/bin/fm-resource-snapshot.sh "$@" 2>/dev/null
}
quota() { awk '/^quota\[/{f=1;print;next} f&&/^  /{print;next} f{exit}' | sed "s#$H#~#g"; }
nocache() { rm -rf $H/.cache $H/.local; }
json() { jq -c '.quota[]|select(.lane|startswith("claude"))|[.lane,.account,.window,.pct_remaining,.resets_et,.state,.reason]' | sed "s#$H#~#g"; }

echo "Synthetic truth: ~/.claude = 10% left, resets Mon Dec 7; ~/.claude-secondary = 100% left, resets Thu Dec 3"
mk two .claude .claude-secondary; accounts .claude .claude-secondary
for sel in "" .claude-secondary; do
  for v in base:$W/base target:$WT; do
    nocache; echo; echo "== ${v%%:*}: two accounts, session CLAUDE_CONFIG_DIR=${sel:-<unset>} (TOON, as /fleet reads it)"
    run ${v#*:} "$sel" | quota
  done
done
echo; echo "== target: reversed claude-accounts order, session on secondary"
accounts .claude-secondary .claude; nocache; run $WT .claude-secondary --json | json
echo; echo "== target: second read within 60s (cached)"
accounts .claude .claude-secondary; nocache; run $WT .claude-secondary --json >/dev/null; : > $W/em/requests.log; run $WT .claude-secondary --json | json; echo "vendor requests on second read: $(wc -l < $W/em/requests.log)"
echo; echo "== target: secondary rate limited (429)"
nocache; touch $W/em/limit-fake-secondary; run $WT .claude-secondary --json | json; rm $W/em/limit-fake-secondary
echo; echo "== target: claude-roles only (no claude-accounts)"
rm $H/fm/config/claude-accounts; printf 'orchestrator=%s\nworkers=%s\n' $H/.claude-secondary $H/.claude > $H/fm/config/claude-roles; nocache; run $WT .claude-secondary --json | json
echo; echo "== target: single account home (only .claude-secondary), one configured profile"
mk one .claude-secondary; accounts .claude-secondary; run $WT .claude-secondary --json | json
echo; echo "== target: single account, nothing configured"
mk none .claude; run $WT "" --json | json
echo; echo "== raw quota-axi, one listed profile: locator present?"
mk raw .claude-secondary
env -i HOME=$H PATH=$W/stub:/usr/bin:/bin HTTPS_PROXY=http://127.0.0.1:$PORT NODE_TLS_REJECT_UNAUTHORIZED=0 CLAUDE_CONFIG_DIR=$H/.claude-secondary QUOTA_AXI_CLAUDE_PROFILES=$H/.claude-secondary quota-axi --json --full --no-credential-refresh --provider claude 2>/dev/null | jq -c '.providers[]|{accountKey,accountLocator,s:.state.status}' | sed "s#$H#~#g"
