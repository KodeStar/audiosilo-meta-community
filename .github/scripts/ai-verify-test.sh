#!/usr/bin/env bash
# ai-verify-test.sh - tests of ai-verify.sh's transport, its flag comment and
# the verdict's lists and their render.
#
# Usage: bash .github/scripts/ai-verify-test.sh
#
# The community repository has no Go module, so these are the shell half of core's
# scripts/aiverify_test.go cases for the shared transport (TestAIVerifyPrefersTheAPIKey,
# TestAIVerifyAPIRequestIsNeverAnArgument, TestAIVerifyLeavesNoTempFiles), the
# comment's pass note and flag lead (TestAIVerifyCommentSaysWhatTheVerdictDoes,
# its bot-origin case) and the fallback subscription (TestAIVerifySubscriptionFallback,
# TestAIVerifyFallbackSharesTheTimeLimit, TestAIVerifyFallbackKeepsTheReuseKey),
# plus the community's own chunk cases for it and for the verdict's
# 'needs_author' and 'existing' lists and their render. The claude CLI, curl
# and timeout are stubs on PATH; nothing reaches the network. Needs bash, jq,
# perl and sha256sum, as the scripts themselves do. Runs every case and exits
# non-zero if any failed.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/ai-verify.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

REAL_JQ="$(command -v jq)" || { echo "ai-verify-test: jq is required" >&2; exit 2; }
FAILED=0
fail() { echo "FAIL: $*" >&2; FAILED=1; }

# argLimit refuses what Linux's execve refuses: one argument over MAX_ARG_STRLEN
# (128 KiB with its NUL). macOS has no such limit, so without it a request passed
# as an argument would only fail on the runners.
ARG_LIMIT='#!/usr/bin/env bash
for a in "$@"; do
  if [ "${#a}" -gt 131071 ]; then echo "$0: Argument list too long (${#a} bytes)" >&2; exit 126; fi
done
'

BIN="$WORK/bin"
mkdir -p "$BIN"
# The claude stub records that it ran and its stdin, and answers a pass or, with
# REPLY_FILE set, that file's contents. Given $OUTDIR/reply-1 (a model reply,
# written by 'verdicts' below) it answers its Nth call with $OUTDIR/reply-N,
# wrapped as the CLI's result object, so each chunk can get its own verdict.
cat > "$BIN/claude" <<'EOF'
#!/usr/bin/env bash
cat > "$OUTDIR/stdin.txt"
if [ -e "$OUTDIR/reply-1" ]; then
  n=$(($(cat "$OUTDIR/calls" 2>/dev/null || echo 0) + 1))
  echo "$n" > "$OUTDIR/calls"
  jq -n --rawfile r "$OUTDIR/reply-$n" '{type: "result", subtype: "success", is_error: false, result: $r}'
  exit 0
fi
if [ -n "${REPLY_FILE:-}" ]; then cat "$REPLY_FILE"; exit 0; fi
printf '%s' '{"result":"{\"verdict\":\"pass\",\"findings\":[]}"}'
EOF
# The curl stub notes that it ran, keeps the request body it read on stdin and
# answers the Messages API with a pass.
{
  printf '%s' "$ARG_LIMIT"
  cat <<'EOF'
touch "$OUTDIR/curl-called"
cat > "$OUTDIR/request.json"
printf '%s' '{"content":[{"type":"text","text":"{\"verdict\":\"pass\",\"findings\":[]}"}]}'
EOF
} > "$BIN/curl"
# jq behind the same argument limit.
printf '%sexec "%s" "$@"\n' "$ARG_LIMIT" "$REAL_JQ" > "$BIN/jq"
# The timeout stub stands in for GNU timeout, which older macOS does not ship: it
# appends its first three arguments (the option, the duration and the command)
# as a line, one per call, then drops the options and the duration and runs the
# command, as timeout does when the command answers in time.
cat > "$BIN/timeout" <<'EOF'
#!/usr/bin/env bash
printf '%s %s %s\n' "$1" "$2" "$3" >> "$OUTDIR/timeout-args.txt"
while [ "${1#-}" != "$1" ]; do shift; done
shift
exec "$@"
EOF
chmod +x "$BIN/claude" "$BIN/curl" "$BIN/jq" "$BIN/timeout"

CONTEXT="$WORK/context.txt"
printf '=== ENTRY a-work (ADDED)\n{"characters": {}}\n' > "$CONTEXT"

# invoke <name> <context> [VAR=value ...]: ai-verify.sh over <context> with the stubs
# first on PATH and nothing else inherited, so a key in the caller's environment
# cannot reach it (a VAR given here, PATH and TMPDIR included, replaces the
# default). Leaves its files in $WORK/<name>/ and returns the script's status.
invoke() {
  local out="$WORK/$1" context="$2"
  shift 2
  mkdir -p "$out"
  env -i PATH="$BIN:$PATH" HOME="$out" TMPDIR="$out" OUTDIR="$out" "$@" \
    bash "$SCRIPT" "$context" "$out/verdict.json" "$out/comment.md" > "$out/log.txt" 2>&1
}
# run: invoke, which must exit zero.
run() { invoke "$@" || fail "$1: ai-verify.sh exited non-zero: $(cat "$WORK/$1/log.txt")"; }

# With both credentials the API key is used (billed per pull request, not the
# subscription meta-sync's resolver shares); with the subscription token alone
# the CLI still is.
run both "$CONTEXT" CLAUDE_CODE_OAUTH_TOKEN=test ANTHROPIC_API_KEY=key
[ -e "$WORK/both/curl-called" ] || fail "both credentials: curl was not called"
[ ! -e "$WORK/both/stdin.txt" ] || fail "both credentials: the CLI was called"
grep -q '"verdict":"pass"' "$WORK/both/verdict.json" || fail "both credentials: verdict $(cat "$WORK/both/verdict.json")"

run oauth "$CONTEXT" CLAUDE_CODE_OAUTH_TOKEN=test
[ ! -e "$WORK/oauth/curl-called" ] || fail "subscription token alone: curl was called"
[ -s "$WORK/oauth/stdin.txt" ] || fail "subscription token alone: the CLI was not called"
# The CLI runs under timeout with the script's bound and the KILL that follows it:
# the stub drops both, so without this neither could go missing and be noticed.
# The bound is what is left of the chunk's 900 seconds, so a second SECONDS
# ticked over between the deadline and the call makes it 899.
case "$(cat "$WORK/oauth/timeout-args.txt" 2>/dev/null)" in
'--kill-after=30 900 claude' | '--kill-after=30 899 claude') ;;
*) fail "subscription token alone: timeout was given '$(cat "$WORK/oauth/timeout-args.txt" 2>/dev/null)', want '--kill-after=30 900 claude'" ;;
esac

# ai-verify.yml installs no CLI when the key is set, so the key must reach a
# verdict on a PATH with no `claude` at all: the curl and jq stubs alone, ahead
# of the caller's PATH less every directory that holds one.
NOCLI_BIN="$WORK/bin-nocli"
mkdir -p "$NOCLI_BIN"
cp "$BIN/curl" "$BIN/jq" "$NOCLI_BIN/"
NOCLI_PATH="$NOCLI_BIN"
while IFS= read -r -d : dir; do
  if [ -n "$dir" ] && [ ! -x "$dir/claude" ]; then NOCLI_PATH="$NOCLI_PATH:$dir"; fi
done <<< "$PATH:"
run nocli "$CONTEXT" ANTHROPIC_API_KEY=key PATH="$NOCLI_PATH"
[ -e "$WORK/nocli/curl-called" ] || fail "the key with no CLI installed: curl was not called"
grep -q '"verdict":"pass"' "$WORK/nocli/verdict.json" || fail "the key with no CLI installed: verdict $(cat "$WORK/nocli/verdict.json" 2>/dev/null)"

# On the API key transport the prompt and the message reach jq as files and the
# request reaches curl on stdin. One entry can run to MAX_INPUT_BYTES (200 kB),
# past the 128 KiB Linux allows one argument, where jq or curl handed it as one
# does not start and the run is a skip.
BIG="$WORK/big.txt"
{
  echo '=== ENTRY a-long-work (ADDED)'
  "$REAL_JQ" -n '{characters: [range(0; 1200) | {id: "c\(.)", name: "A character named \(.)", description: "Somebody the reader meets early on, described at length."}]}'
} > "$BIG"
[ "$(wc -c < "$BIG")" -gt 140000 ] && [ "$(wc -c < "$BIG")" -lt 200000 ] || fail "the large context is $(wc -c < "$BIG") bytes, want 140-200 kB"
run big "$BIG" ANTHROPIC_API_KEY=key
REQ="$WORK/big/request.json"
if ! "$REAL_JQ" -e . "$REQ" > /dev/null 2>&1; then
  fail "the request curl read on stdin is not JSON: $(head -c 200 "$REQ" 2>/dev/null)"
else
  MAX_TOKENS="$("$REAL_JQ" -r '.max_tokens' "$REQ")"
  [ "$MAX_TOKENS" = 16000 ] || fail "max_tokens = $MAX_TOKENS, want 16000"
  "$REAL_JQ" -e '.model != "" and (.system | contains("You are a careful reviewer for the COMMUNITY layer"))' "$REQ" > /dev/null \
    || fail "the request's model or system prompt is wrong"
  "$REAL_JQ" -e '(.messages | length) == 1 and .messages[0].role == "user"' "$REQ" > /dev/null \
    || fail "the request does not carry the one user message"
  # The whole entry, byte for byte (the script's $(cat chunk) drops its final
  # newline), not a line of it: a message cut short still holds any one line.
  "$REAL_JQ" -e --rawfile big "$BIG" '.messages[0].content | contains($big | rtrimstr("\n"))' "$REQ" > /dev/null \
    || fail "the message does not carry the whole $(wc -c < "$BIG")-byte entry"
fi

# audiosilo-meta-sync's steward reads a flag that lists no findings by its prose
# lines, dropping the lead as the one that ends in a colon (watcher.FindingOf). A
# lead ending otherwise would be the same "finding" on every such flag.
printf '%s' '{"result":"{\"verdict\":\"flag\",\"findings\":[\"a-work characters: a finding\"]}"}' > "$WORK/flag.json"
run flag "$CONTEXT" CLAUDE_CODE_OAUTH_TOKEN=test REPLY_FILE="$WORK/flag.json"
grep -qF -- '- a-work characters: a finding' "$WORK/flag/comment.md" || fail "the flag's finding is missing: $(cat "$WORK/flag/comment.md")"
# The comment says what the verdict DOES (core's TestAIVerifyCommentSaysWhatTheVerdictDoes,
# its bot-origin case): the steward merges a community data-only pull request on a
# pass and never on a flag, so neither comment may call the verdict advisory.
grep -qF 'does not merge a pull request while it is flagged' "$WORK/flag/comment.md" \
  && ! grep -qF 'not a merge block' "$WORK/flag/comment.md" \
  || fail "the flag comment does not say the steward holds the merge: $(cat "$WORK/flag/comment.md")"
grep -qF 'merges a data-only pull request on this verdict' "$WORK/oauth/comment.md" \
  && ! grep -qF 'a maintainer still reviews before merge' "$WORK/oauth/comment.md" \
  || fail "the pass comment does not say the steward merges on it: $(cat "$WORK/oauth/comment.md")"
# A fork's pull request (judged on a maintainer's dispatch) carries this comment
# too, and the steward only lists that one, so the pass note leaves it to a
# maintainer rather than promise a merge that never comes.
grep -qF "a pull request from a fork is a maintainer's to merge" "$WORK/oauth/comment.md" \
  || fail "the pass comment does not leave a fork's pull request to a maintainer: $(cat "$WORK/oauth/comment.md")"
while IFS= read -r line; do
  line="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  case "$line" in "" | "#"* | "- "*) continue ;; esac
  case "$line" in *:) ;; *) fail "the flag comment's lead does not end in a colon: $line" ;; esac
done < "$WORK/flag/comment.md"

# Temp files: the chunks, the API request and the CLI's stderr live in one
# directory the script removes on every exit, a skip's included (core's
# TestAIVerifyLeavesNoTempFiles). Each case has its own TMPDIR, which the script's
# mktemp template puts every temp path under on every platform, and its transport
# stub lists TMPDIR while it runs, so a script that stopped making its directory
# there cannot pass on an empty TMPDIR. The rows also pin the skip reasons of
# their own, on both transports: a timeout (curl's exit 28, timeout's 124 around
# the CLI) apart from other transport errors, and a refusal, whose partial text is
# never read as a verdict even when it holds a pass, and which is named as one
# even when the CLI ends it as an error.
# no_leak <name> <stub curl|claude|timeout> <stub body, or "" for the default stub>
#   <want exit 0|1> <want in comment> [VAR=value ...]
no_leak() {
  local name="$1" tool="$2" body="$3" want_exit="$4" want="$5" out="$WORK/leak-$1" status=0
  shift 5
  mkdir -p "$out/bin" "$out/tmp"
  [ -n "$body" ] || body="$(cat "$BIN/$tool")"
  {
    printf '%s\n' "${body%%$'\n'*}"
    printf '%s\n' 'ls -A "$TMPDIR" > "$DURING"'
    printf '%s\n' "${body#*$'\n'}"
  } > "$out/bin/$tool"
  chmod +x "$out/bin/$tool"
  invoke "leak-$name" "$CONTEXT" PATH="$out/bin:$BIN:$PATH" TMPDIR="$out/tmp" DURING="$out/during.txt" "$@" || status=1
  [ "$status" = "$want_exit" ] || fail "$name: exit $status, want $want_exit: $(cat "$out/log.txt")"
  # A run that wrote no comment died before skip() could, and its log says why.
  if [ ! -e "$out/comment.md" ]; then
    fail "$name: no comment was written: $(cat "$out/log.txt")"
  else
    grep -qF -- "$want" "$out/comment.md" || fail "$name: comment lacks '$want': $(cat "$out/comment.md")"
  fi
  # The one directory and nothing beside it (a case pattern's * matches a line
  # break, so a second entry is refused first).
  case "$(cat "$out/during.txt" 2>/dev/null)" in
  *$'\n'*) fail "$name: TMPDIR held more than the script's directory while the transport ran: $(cat "$out/during.txt")" ;;
  ai-verify.*) ;;
  *) fail "$name: TMPDIR held '$(cat "$out/during.txt" 2>/dev/null)' while the transport ran, want the script's ai-verify.* directory" ;;
  esac
  [ -z "$(ls -A "$out/tmp")" ] || fail "$name: TMPDIR still holds $(ls -A "$out/tmp")"
}
# answers <reply> [<status>]: a transport stub that reads its stdin, prints
# <reply> and exits with <status> (0 when not given).
answers() { printf '#!/usr/bin/env bash\ncat > /dev/null\nprintf "%%s" %q\nexit %s\n' "$1" "${2:-0}"; }
PASS='{\"verdict\":\"pass\",\"findings\":[]}'
no_leak curl-fails curl "$(answers '' 7)" 1 'transport error, curl exit 7' ANTHROPIC_API_KEY=key
no_leak curl-times-out curl "$(answers '' 28)" 1 'timed out (no answer within 300 seconds)' ANTHROPIC_API_KEY=key
no_leak refusal curl "$(answers '{"stop_reason":"refusal","stop_details":{"type":"refusal","category":"cyber"},"content":[{"type":"text","text":"'"$PASS"'"}]}')" \
  1 '(stop_reason refusal, category cyber)' ANTHROPIC_API_KEY=key
no_leak api-pass curl "" 0 'AI verification: passed' ANTHROPIC_API_KEY=key
no_leak cli-pass claude "" 0 'AI verification: passed' CLAUDE_CODE_OAUTH_TOKEN=test
no_leak cli-times-out timeout "$(answers '' 124)" 1 'The Claude Code CLI timed out (no answer within 900 seconds).' CLAUDE_CODE_OAUTH_TOKEN=test
no_leak cli-refuses claude "$(answers '{"type":"result","subtype":"success","is_error":false,"stop_reason":"refusal","result":"'"$PASS"'"}')" \
  1 'declined to review this change (stop_reason refusal).' CLAUDE_CODE_OAUTH_TOKEN=test
no_leak cli-refusal-error claude "$(answers '{"type":"result","subtype":"success","is_error":true,"stop_reason":"refusal","result":"API Error: declined"}' 1)" \
  1 'declined to review this change (stop_reason refusal).' CLAUDE_CODE_OAUTH_TOKEN=test

# A runner with no `timeout` skips rather than run the CLI with no time limit. The
# PATH is the claude and jq stubs and links to the other commands the script runs
# and nothing else: a recent macOS ships a timeout in /usr/bin beside them, so no
# PATH of whole directories can leave it out.
NOTIMEOUT_BIN="$WORK/bin-notimeout"
mkdir -p "$NOTIMEOUT_BIN"
cp "$BIN/claude" "$BIN/jq" "$NOTIMEOUT_BIN/"
for tool in bash awk cat find head mkdir mktemp perl rm tr wc; do
  ln -s "$(command -v "$tool")" "$NOTIMEOUT_BIN/$tool" || fail "no timeout installed: $tool is not on PATH"
done
if invoke notimeout "$CONTEXT" CLAUDE_CODE_OAUTH_TOKEN=test PATH="$NOTIMEOUT_BIN"; then
  fail "no timeout installed: ai-verify.sh exited zero: $(cat "$WORK/notimeout/log.txt")"
fi
[ ! -e "$WORK/notimeout/stdin.txt" ] || fail "no timeout installed: the CLI ran with no time limit"
grep -qF 'cannot be given a time limit' "$WORK/notimeout/comment.md" 2>/dev/null \
  || fail "no timeout installed: comment $(cat "$WORK/notimeout/comment.md" 2>/dev/null)"

# The fallback subscription (core's TestAIVerifySubscriptionFallback): on the CLI
# transport a usage-limit refusal on the primary is tried once more on the
# fallback, and nothing else fails over. The CLI sees only the token it runs on,
# the comment says when the fallback answered, and no token text reaches the
# comment, the verdict or the log.
#
# The claude stub here answers by the token it runs on: MODE_<token> is `pass`
# (the default), `limited` (the CLI's weekly-limit result, exit 1),
# `slowlimited` (that result after 2 seconds), `passonce` (a pass on this
# token's first call and `limited` after it, for the chunk cases), `stderr429`
# (a 429 on stderr and nothing on stdout, exit 1), `broken` (a server error,
# exit 1), `warnpass` (a rate-limit warning on stderr, then a pass), `killed` (a
# rate-limit warning on stderr, then exit 137, timeout's KILL after the time
# limit), `echo` (an error on stderr quoting the token it ran on, exit 1),
# `longecho` (that error after 270 bytes of padding, so the token straddles the
# 300-byte cut of the skip's detail), `contextlimit` (the CLI's "Context limit
# reached" error result, exit 1), `trace429` (a stack trace's ":429:" on stderr,
# exit 1), `api429` (the CLI's "API Error: 429 {...}" with no other limit words,
# exit 1), `usagereached` (the CLI's "Claude AI usage limit reached|<epoch>"
# error result, exit 1), `status429` (an error result whose only 429 is its
# api_error_status, exit 1), `hourlimit` (the CLI's "5-hour limit reached ∙
# resets 3pm" error result, exit 1) or `weeklyreached` (the CLI's "Weekly limit
# reached" error result, exit 1). It appends one `<token>|<fallback variable>` line
# per call to $OUTDIR/tokens.txt, so a case reads which token reached the CLI
# and that the fallback variable did not.
TOKEN_BIN="$WORK/bin-token"
mkdir -p "$TOKEN_BIN"
cat > "$TOKEN_BIN/claude" <<'EOF'
#!/usr/bin/env bash
cat > "$OUTDIR/stdin.txt"
printf '%s|%s\n' "$CLAUDE_CODE_OAUTH_TOKEN" "${CLAUDE_CODE_OAUTH_TOKEN_FALLBACK-unset}" >> "$OUTDIR/tokens.txt"
mode_var="MODE_$CLAUDE_CODE_OAUTH_TOKEN"
mode="${!mode_var:-pass}"
if [ "$mode" = passonce ]; then
  calls="$OUTDIR/calls-$CLAUDE_CODE_OAUTH_TOKEN"
  if [ -e "$calls" ]; then mode=limited; else mode=pass; touch "$calls"; fi
fi
pass='{"type":"result","subtype":"success","is_error":false,"result":"{\"verdict\":\"pass\",\"findings\":[]}"}'
case "$mode" in
limited|slowlimited)
  [ "$mode" = limited ] || sleep 2
  printf '%s' '{"type":"result","subtype":"success","is_error":true,"result":"You'"'"'ve hit your weekly limit · resets Dec 21, 7pm (UTC)"}'
  exit 1 ;;
stderr429) echo "API Error: 429 Too Many Requests" >&2; exit 1 ;;
broken)
  printf '%s' '{"type":"result","subtype":"success","is_error":true,"result":"API Error: 500 Internal server error"}'
  exit 1 ;;
warnpass) echo "rate limit reached, retrying in 2s" >&2; printf '%s' "$pass" ;;
killed) echo "rate limit reached, retrying in 2s" >&2; exit 137 ;;
echo) echo "Invalid OAuth token: $CLAUDE_CODE_OAUTH_TOKEN" >&2; exit 1 ;;
longecho)
  head -c 270 /dev/zero | tr '\0' x >&2
  echo "Invalid OAuth token: $CLAUDE_CODE_OAUTH_TOKEN" >&2; exit 1 ;;
contextlimit)
  printf '%s' '{"type":"result","subtype":"error_during_execution","is_error":true,"result":"Context limit reached"}'
  exit 1 ;;
trace429)
  printf '%s\n' "TypeError: boom" "    at Zx (/usr/lib/node_modules/@anthropic-ai/claude-code/cli.js:429:17)" >&2
  exit 1 ;;
api429) echo 'API Error: 429 {"type":"error","error":{"type":"overloaded","message":"try later"}}' >&2; exit 1 ;;
usagereached)
  printf '%s' '{"type":"result","subtype":"success","is_error":true,"result":"Claude AI usage limit reached|1766343600"}'
  exit 1 ;;
status429)
  printf '%s' '{"type":"result","subtype":"success","is_error":true,"result":"API Error: request rejected","api_error_status":429}'
  exit 1 ;;
hourlimit)
  printf '%s' '{"type":"result","subtype":"success","is_error":true,"result":"5-hour limit reached ∙ resets 3pm"}'
  exit 1 ;;
weeklyreached)
  printf '%s' '{"type":"result","subtype":"success","is_error":true,"result":"Weekly limit reached"}'
  exit 1 ;;
*) printf '%s' "$pass" ;;
esac
EOF
chmod +x "$TOKEN_BIN/claude"

P=primarysecret F=fallbacksecret
LIMIT="You've hit your weekly limit · resets Dec 21, 7pm (UTC)"
RETRIED="_The primary Claude subscription hit a usage limit, so this ran on the fallback subscription._"

# TWO is a context of two entries too large to share one request, so ai-verify.sh
# judges it in two chunks, one CLI call each.
TWO="$WORK/two.txt"
{ cat "$BIG"; sed 's/^=== ENTRY a-long-work /=== ENTRY b-long-work /' "$BIG"; } > "$TWO"

# fb <name> <context> <want exit 0|1> <want tokens, space-separated> <want>... -- [VAR=value ...]
#   A <want> is text the comment must hold, `!text` text it must not, and
#   `log:text` text the log must hold.
fb() {
  local name="fb-$1" context="$2" want_exit="$3" want_tokens="$4" out status=0 w ran="" line comment
  local wants=()
  shift 4
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do wants+=("$1"); shift; done
  shift
  out="$WORK/$name"
  invoke "$name" "$context" PATH="$TOKEN_BIN:$BIN:$PATH" "$@" || status=1
  [ "$status" = "$want_exit" ] || fail "$name: exit $status, want $want_exit: $(cat "$out/log.txt")"
  while IFS= read -r line; do
    ran="${ran:+$ran }${line%%|*}"
    [ "${line#*|}" = unset ] || fail "$name: the CLI on ${line%%|*} saw CLAUDE_CODE_OAUTH_TOKEN_FALLBACK=${line#*|}, want it unset"
  done < <(cat "$out/tokens.txt" 2>/dev/null)
  [ "$ran" = "$want_tokens" ] || fail "$name: the CLI ran on '$ran', want '$want_tokens'"
  comment="$(cat "$out/comment.md" 2>/dev/null)"
  for w in "${wants[@]}"; do
    case "$w" in
    log:*) grep -qF -- "${w#log:}" "$out/log.txt" || fail "$name: log lacks '${w#log:}': $(cat "$out/log.txt")" ;;
    !*) [[ "$comment" != *"${w#!}"* ]] || fail "$name: comment holds '${w#!}': $comment" ;;
    *) [[ "$comment" == *"$w"* ]] || fail "$name: comment lacks '$w': $comment" ;;
    esac
  done
  for w in "$P" "$F"; do
    ! cat "$out/comment.md" "$out/verdict.json" "$out/log.txt" 2>/dev/null | grep -qF -- "$w" \
      || fail "$name: token text '$w' reached the comment, verdict or log"
  done
}

fb limited-then-fallback "$CONTEXT" 0 "$P $F" 'AI verification: passed' "$RETRIED" \
  'log:the fallback Claude subscription answered' -- \
  CLAUDE_CODE_OAUTH_TOKEN=$P CLAUDE_CODE_OAUTH_TOKEN_FALLBACK=$F MODE_$P=limited
for mode in stderr429 api429 usagereached status429 hourlimit weeklyreached; do
  fb "$mode-is-a-limit" "$CONTEXT" 0 "$P $F" 'AI verification: passed' "$RETRIED" -- \
    CLAUDE_CODE_OAUTH_TOKEN=$P CLAUDE_CODE_OAUTH_TOKEN_FALLBACK=$F MODE_$P=$mode
done
fb primary-answers "$CONTEXT" 0 "$P" 'AI verification: passed' '!fallback' \
  'log:the primary Claude subscription answered' -- \
  CLAUDE_CODE_OAUTH_TOKEN=$P CLAUDE_CODE_OAUTH_TOKEN_FALLBACK=$F
fb warning-on-an-answer "$CONTEXT" 0 "$P" 'AI verification: passed' '!fallback' -- \
  CLAUDE_CODE_OAUTH_TOKEN=$P CLAUDE_CODE_OAUTH_TOKEN_FALLBACK=$F MODE_$P=warnpass
fb limited-no-fallback "$CONTEXT" 1 "$P" "The Claude subscription hit a usage limit (primary: $LIMIT)." \
  '`CLAUDE_CODE_OAUTH_TOKEN_FALLBACK` is unset or the same token' -- \
  CLAUDE_CODE_OAUTH_TOKEN=$P MODE_$P=limited
fb fallback-same-as-primary "$CONTEXT" 1 "$P" "The Claude subscription hit a usage limit (primary: $LIMIT)." -- \
  CLAUDE_CODE_OAUTH_TOKEN=$P CLAUDE_CODE_OAUTH_TOKEN_FALLBACK=$P MODE_$P=limited
fb both-limited "$CONTEXT" 1 "$P $F" "Both Claude subscriptions hit a usage limit (primary: $LIMIT; fallback: $LIMIT)." \
  '!ran on the fallback' -- \
  CLAUDE_CODE_OAUTH_TOKEN=$P CLAUDE_CODE_OAUTH_TOKEN_FALLBACK=$F MODE_$P=limited MODE_$F=limited
fb other-failure "$CONTEXT" 1 "$P" 'The Claude Code CLI invocation failed (exit 1): API Error: 500 Internal server error' '!fallback' -- \
  CLAUDE_CODE_OAUTH_TOKEN=$P CLAUDE_CODE_OAUTH_TOKEN_FALLBACK=$F MODE_$P=broken
fb killed "$CONTEXT" 1 "$P" 'The Claude Code CLI invocation failed (exit 137)' '!fallback' -- \
  CLAUDE_CODE_OAUTH_TOKEN=$P CLAUDE_CODE_OAUTH_TOKEN_FALLBACK=$F MODE_$P=killed
fb echoed-token "$CONTEXT" 1 "$P" 'invocation failed (exit 1): Invalid OAuth token: [redacted]' -- \
  CLAUDE_CODE_OAUTH_TOKEN=$P CLAUDE_CODE_OAUTH_TOKEN_FALLBACK=$F MODE_$P=echo
fb cut-token "$CONTEXT" 1 "$P" 'Invalid OAuth token: [redacted' "!${P:0:8}" -- \
  CLAUDE_CODE_OAUTH_TOKEN=$P CLAUDE_CODE_OAUTH_TOKEN_FALLBACK=$F MODE_$P=longecho
fb context-limit "$CONTEXT" 1 "$P" 'The Claude Code CLI invocation failed (exit 1): Context limit reached' \
  '!fallback' '!usage limit' -- \
  CLAUDE_CODE_OAUTH_TOKEN=$P CLAUDE_CODE_OAUTH_TOKEN_FALLBACK=$F MODE_$P=contextlimit
fb trace-429 "$CONTEXT" 1 "$P" 'The Claude Code CLI invocation failed (exit 1): TypeError: boom' \
  '!fallback' '!usage limit' -- \
  CLAUDE_CODE_OAUTH_TOKEN=$P CLAUDE_CODE_OAUTH_TOKEN_FALLBACK=$F MODE_$P=trace429
fb fallback-fails "$CONTEXT" 1 "$P $F" $'invocation failed (exit 1): API Error: 500 Internal server error\n\n'"$RETRIED" -- \
  CLAUDE_CODE_OAUTH_TOKEN=$P CLAUDE_CODE_OAUTH_TOKEN_FALLBACK=$F MODE_$P=limited MODE_$F=broken
fb fallback-alone "$CONTEXT" 0 "$F" 'AI verification: passed' '(no primary token is configured)' \
  'log:the fallback Claude subscription answered' -- \
  CLAUDE_CODE_OAUTH_TOKEN_FALLBACK=$F
fb fallback-alone-limited "$CONTEXT" 1 "$F" "The Claude subscription hit a usage limit (fallback: $LIMIT)." \
  '!There is no second subscription' -- \
  CLAUDE_CODE_OAUTH_TOKEN_FALLBACK=$F MODE_$F=limited
# The community's chunks: once the primary is refused for a limit, the later
# chunks go straight to the fallback, a limit on any chunk counts, and a limit on
# the fallback after one on the primary is both, whichever chunk met each.
fb chunks-stay-on-fallback "$TWO" 0 "$P $F $F" 'AI verification: passed' "$RETRIED" -- \
  CLAUDE_CODE_OAUTH_TOKEN=$P CLAUDE_CODE_OAUTH_TOKEN_FALLBACK=$F MODE_$P=limited
fb chunks-later-limit "$TWO" 0 "$P $P $F" 'AI verification: passed' "$RETRIED" -- \
  CLAUDE_CODE_OAUTH_TOKEN=$P CLAUDE_CODE_OAUTH_TOKEN_FALLBACK=$F MODE_$P=passonce
fb chunks-both-limited "$TWO" 1 "$P $F $F" "Both Claude subscriptions hit a usage limit (primary: $LIMIT; fallback: $LIMIT)." \
  '!ran on the fallback' -- \
  CLAUDE_CODE_OAUTH_TOKEN=$P CLAUDE_CODE_OAUTH_TOKEN_FALLBACK=$F MODE_$P=limited MODE_$F=passonce

# The fallback's attempt gets the time the primary's left of the chunk's 900
# seconds, not a fresh 900 (core's TestAIVerifyFallbackSharesTheTimeLimit).
run fb-time "$CONTEXT" PATH="$TOKEN_BIN:$BIN:$PATH" CLAUDE_CODE_OAUTH_TOKEN=p CLAUDE_CODE_OAUTH_TOKEN_FALLBACK=f MODE_p=slowlimited
LIMITS=()
while read -r _ limit _; do LIMITS+=("$limit"); done < "$WORK/fb-time/timeout-args.txt"
# The first is 900 less any second SECONDS ticked over between the deadline and
# the call; the second is at least 2 seconds below the first.
if [ "${#LIMITS[@]}" -ne 2 ] || [ "${LIMITS[0]}" -lt 899 ] || [ "${LIMITS[0]}" -gt 900 ] \
  || [ "${LIMITS[1]}" -gt $((LIMITS[0] - 2)) ] || [ "${LIMITS[1]}" -lt 1 ]; then
  fail "fb-time: the CLI ran under time limits '${LIMITS[*]}', want about 900 then at least 2 seconds less"
fi
# The shared limit is one chunk's: the next chunk's call starts a fresh 900,
# not what the first chunk's two attempts left of theirs.
run fb-chunk-time "$TWO" PATH="$TOKEN_BIN:$BIN:$PATH" CLAUDE_CODE_OAUTH_TOKEN=p CLAUDE_CODE_OAUTH_TOKEN_FALLBACK=f MODE_p=slowlimited
LIMITS=()
while read -r _ limit _; do LIMITS+=("$limit"); done < "$WORK/fb-chunk-time/timeout-args.txt"
if [ "${#LIMITS[@]}" -ne 3 ] || [ "${LIMITS[1]}" -gt $((LIMITS[0] - 2)) ] || [ "${LIMITS[2]}" -lt 899 ]; then
  fail "fb-chunk-time: the CLI ran under time limits '${LIMITS[*]}', want about 900, then at least 2 seconds less, then about 900 again"
fi

# Which subscription answered is not part of the reuse key (core's
# TestAIVerifyFallbackKeepsTheReuseKey): the reuse step is handed no secret, its
# key is the same whatever tokens are in the environment, and a verdict the
# fallback answered, once the post step has added its key line, is reused on the
# next run over the same content.
YML="$HERE/../workflows/ai-verify.yml"
REUSE_STEP="$(sed -n '/id: reuse/,/run:/p' "$YML")"
[ -n "$REUSE_STEP" ] || fail "ai-verify.yml: no reuse step"
case "$REUSE_STEP" in *secrets.*) fail "the reuse step is handed a secret: $REUSE_STEP" ;; esac
grep -qF 'CLAUDE_CODE_OAUTH_TOKEN_FALLBACK: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN_FALLBACK }}' "$YML" \
  && grep -qF "secrets.CLAUDE_CODE_OAUTH_TOKEN_FALLBACK != ''" "$YML" \
  || fail "ai-verify.yml does not hand the fallback secret to the run step, or HAS_OAUTH ignores it"
# reuse <name> <comments.json> [VAR=value ...]: ai-verify-reuse.sh over CONTEXT
# with ai-verify.sh as the judging file; leaves its outputs in $WORK/<name>.out.
reuse() {
  local name="$1" comments="$2"
  shift 2
  env -i PATH="$PATH" COMMENTS_FILE="$comments" GITHUB_OUTPUT="$WORK/$name.out" "$@" \
    bash "$HERE/ai-verify-reuse.sh" "$CONTEXT" 3189 "$SCRIPT" > /dev/null 2>&1 \
    || fail "$name: ai-verify-reuse.sh exited non-zero"
}
printf '[]' > "$WORK/none.json"
reuse reuse-a "$WORK/none.json" CLAUDE_CODE_OAUTH_TOKEN=a
reuse reuse-b "$WORK/none.json" CLAUDE_CODE_OAUTH_TOKEN_FALLBACK=b
KEY="$(sed -n 's/^key=//p' "$WORK/reuse-a.out")"
[ -n "$KEY" ] && [ "$KEY" = "$(sed -n 's/^key=//p' "$WORK/reuse-b.out")" ] \
  || fail "the reuse key moved with the tokens: $(cat "$WORK/reuse-a.out" "$WORK/reuse-b.out")"
# fb-limited-then-fallback's comment, as the post step's own key line leaves it.
POST_LINE="$(grep -F "printf '\\n<!-- ai-verify-key:" "$YML" | sed 's/^[[:space:]]*//')"
[ -n "$POST_LINE" ] || fail "ai-verify.yml: no key line in the post step"
cp "$WORK/fb-limited-then-fallback/comment.md" "$WORK/posted.md"
(cd "$WORK" && KEY="$KEY" verdict=pass bash -c "${POST_LINE//comment.md/posted.md}") || fail "the post step's key line failed"
"$REAL_JQ" -n --rawfile body "$WORK/posted.md" \
  '[{user: {login: "github-actions[bot]"}, created_at: "2026-01-01T00:00:00Z", body: $body}]' > "$WORK/posted.json"
reuse reuse-posted "$WORK/posted.json"
grep -qx 'reuse=true' "$WORK/reuse-posted.out" && grep -qx 'verdict=pass' "$WORK/reuse-posted.out" \
  || fail "a verdict the fallback answered was not reused on the same content: $(cat "$WORK/reuse-posted.out")"

# The verdict's lists and their render, the community's own (core has neither
# 'needs_author' nor 'existing'). A concern only an author can answer by ADDING
# text goes under 'needs_author': it flags, and the comment quotes it under
# "#### Needs an author", the heading audiosilo-meta-sync's steward parks on, as
# `> ` lines, so the steward's reading of the findings list is untouched. A
# verdict with no needs_author entry renders byte for byte as it did before the
# list existed.
# verdicts <name> <context> <reply>...: ai-verify.sh over <context> with each
# chunk answered by the next <reply>, which must exit zero.
verdicts() {
  local name="$1" context="$2" i=0 reply
  shift 2
  mkdir -p "$WORK/$name"
  for reply in "$@"; do
    i=$((i + 1))
    printf '%s' "$reply" > "$WORK/$name/reply-$i"
  done
  run "$name" "$context" CLAUDE_CODE_OAUTH_TOKEN=test
}
# want_comment <name> <expected comment>: the comment, byte for byte.
want_comment() {
  printf '%s\n' "$2" > "$WORK/$1/want.md"
  diff -u "$WORK/$1/want.md" "$WORK/$1/comment.md" > "$WORK/$1/diff.txt" \
    || fail "$1: the comment is not what was wanted: $(cat "$WORK/$1/diff.txt")"
}
# want_verdict <name> <jq filter>: the verdict file satisfies the filter.
want_verdict() {
  "$REAL_JQ" -e "$2" "$WORK/$1/verdict.json" > /dev/null \
    || fail "$1: the verdict $(cat "$WORK/$1/verdict.json") does not satisfy $2"
}
LEAD="The steward (audiosilo-meta-sync) does not merge a pull request while it is flagged: it answers the flag or leaves the pull request for a maintainer. Claude flagged the following:"
NOTE="None of these concerns can be fixed by cutting text; each needs an author to add what is missing (see Needs an author below)."
MAIN_HEAD="#### Already on main (not changed by this pull request; not part of the verdict)"

# None: a flag with findings and an existing note and no needs_author renders as
# the script did before the list existed (this text is that script's output).
verdicts na-none "$CONTEXT" '{"verdict":"flag","findings":["a-work characters: a spoiler"],"existing":["a-work description: no ref"]}'
want_comment na-none "### AI verification: flagged

$LEAD

- a-work characters: a spoiler

$MAIN_HEAD

> a-work description: no ref"
want_verdict na-none '.verdict == "flag" and .needs_author == []'

# Needs an author only: the findings list is a one-line note pointing at the
# section, never an empty list, and the section quotes each entry on one line.
verdicts na-only "$CONTEXT" '{"verdict":"flag","findings":[],"needs_author":["a-work recaps: the ending never says\nwho survives"]}'
want_comment na-only "### AI verification: flagged

$LEAD

$NOTE

#### Needs an author

> a-work recaps: the ending never says who survives"
want_verdict na-only '.verdict == "flag" and .findings == [] and .needs_author == ["a-work recaps: the ending never says\nwho survives"]'

# Mixed: the findings stay the bullet list, the needs_author entries go to their
# own section between it and the existing notes.
verdicts na-mixed "$CONTEXT" '{"verdict":"flag","findings":["a-work characters: marketing language"],"needs_author":["a-work recaps 30: stops before the outcome","a-work ending: teases the outcome"],"existing":["a-work description: no ref"]}'
want_comment na-mixed "### AI verification: flagged

$LEAD

- a-work characters: marketing language

#### Needs an author

> a-work recaps 30: stops before the outcome
> a-work ending: teases the outcome

$MAIN_HEAD

> a-work description: no ref"

# A needs_author entry flags whatever the verdict word says, and beside an
# existing note it is no "existing-only" flag; that rule is unchanged, so a flag
# whose every concern is an existing note still passes.
verdicts na-on-pass "$CONTEXT" '{"verdict":"pass","findings":[],"needs_author":["a-work in_short: never states the outcome"]}'
want_verdict na-on-pass '.verdict == "flag"'
verdicts na-with-existing "$CONTEXT" '{"verdict":"flag","findings":[],"needs_author":["a-work ending: never states the outcome"],"existing":["a-work description: no ref"]}'
want_verdict na-with-existing '.verdict == "flag"'
verdicts na-existing-only "$CONTEXT" '{"verdict":"flag","findings":[],"needs_author":[],"existing":["a-work description: no ref"]}'
want_verdict na-existing-only '.verdict == "pass"'
! grep -qF 'Needs an author' "$WORK/na-existing-only/comment.md" || fail "na-existing-only: a Needs an author section on a pass: $(cat "$WORK/na-existing-only/comment.md")"
# A bare string is a list of one, and an entry that is not a string is kept as
# JSON text, as findings are: no shape of reply empties the verdict.
verdicts na-shapes "$CONTEXT" '{"verdict":"flag","needs_author":[{"a-work":"ending"}]}'
want_verdict na-shapes '.verdict == "flag" and .needs_author == ["{\"a-work\":\"ending\"}"]'
verdicts na-string "$CONTEXT" '{"verdict":"flag","needs_author":"a-work ending: never states the outcome"}'
want_verdict na-string '.needs_author == ["a-work ending: never states the outcome"]'
# A whole object is its JSON text too: dropped, it left a flag with an existing
# note passing on a concern the model gave.
verdicts na-object "$CONTEXT" '{"verdict":"flag","findings":[],"needs_author":{"a-work ending":"never states the outcome"},"existing":["a-work description: no ref"]}'
want_verdict na-object '.verdict == "flag" and .needs_author == ["{\"a-work ending\":\"never states the outcome\"}"]'
# A blank or null entry is no concern: it does not turn the model's pass into a
# flag with an empty quote the steward finds nothing in.
verdicts na-blank "$CONTEXT" '{"verdict":"pass","findings":[],"needs_author":["", " ", null]}'
want_verdict na-blank '.verdict == "pass" and .needs_author == []'
verdicts na-blank-string "$CONTEXT" '{"verdict":"pass","findings":[],"needs_author":""}'
want_verdict na-blank-string '.verdict == "pass" and .needs_author == []'

# Across chunks: one chunk's needs_author flags the run though the other
# passed, and the lists gather in chunk order.
verdicts na-chunks-flag "$TWO" '{"verdict":"pass","findings":[]}' '{"verdict":"flag","findings":[],"needs_author":["b-long-work ending: never states the outcome"]}'
want_verdict na-chunks-flag '.verdict == "flag" and .findings == [] and .needs_author == ["b-long-work ending: never states the outcome"]'
verdicts na-chunks-mixed "$TWO" '{"verdict":"flag","findings":["a-long-work characters: a spoiler"],"needs_author":["a-long-work recaps: stops early"]}' '{"verdict":"flag","findings":[],"needs_author":["b-long-work ending: never states the outcome"]}'
want_verdict na-chunks-mixed '.findings == ["a-long-work characters: a spoiler"] and .needs_author == ["a-long-work recaps: stops early", "b-long-work ending: never states the outcome"]'
! grep -qxF "$NOTE" "$WORK/na-chunks-mixed/comment.md" || fail "na-chunks-mixed: the note stands beside a finding: $(cat "$WORK/na-chunks-mixed/comment.md")"

if [ "$FAILED" -ne 0 ]; then
  exit 1
fi
echo "ai-verify-test: ok"
