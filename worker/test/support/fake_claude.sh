#!/usr/bin/env bash
# forge-stand-in: claude
# A stand-in for `claude -p --output-format stream-json`. Reads the prompt from stdin, emits a
# realistic line stream, and writes outputs under $FORGE_JOB/out according to $FAKE_SCENARIO.
#
# The `chat` scenario stands in for `--input-format stream-json` instead: it reads messages from
# stdin for as long as stdin is open, answers each with one turn, and reproduces the three
# behaviours the spike measured on the real harness (measure/lib/streaming.sh) — the message is
# echoed back when it is taken, num_turns counts one turn, and total_cost_usd is cumulative
# across the session.
#
# What a resume carries is what the real harness carries (docs/measurements.md § Session resume,
# "What a resume carries, and what lets a version read another's file"): the `totalCostUSD` of the last `cost-state` record in the
# restored file that names the resumed session, 0 when the file holds none, and this process's own
# spend on top. A process appends such a record when it ends (the `session` scenario) or when its
# stdin closes (`chat`), and not before — which is why a file copied while it runs carries nothing
# for that process. The scenarios that keep no session file (the default and the rest) take
# what the restored session carries from $FAKE_CARRY instead.
set -u

# Answered before anything else and without a job directory, because that is how the real binary
# answers it: the probe at join runs the harness with no job at all (docs/design/worker-channel.md
# § What a worker offers).
if [ "${1:-}" = "--version" ]; then
  echo "9.9.9 (Fake Claude)"
  exit 0
fi

# What `systemd-run` does when PID 1 does not answer: it never reads its stdin, says why on stderr
# and exits (docs/design/worker-tier.md § A machine whose systemd stops answering). After a moment,
# so that a streaming runner has already written its prompt into the pipe, which is what left the
# relay waiting for a line that never came. The process group is written down first, so a test
# can see that nothing of the run is left in it afterwards.
# The signals it was started ignoring are written down too: the wrapper ignores `USR1` itself, and
# a harness has to be started with the default back.
if [ "${FAKE_SCENARIO:-}" = "exits_unread" ]; then
  ps -o pgid= -p $$ | tr -d ' ' > "$FORGE_JOB/fake-pgid.txt"
  sed -n 's/^SigIgn:[[:space:]]*//p' /proc/self/status > "$FORGE_JOB/fake-sigign.txt"
  sleep "${FAKE_EXIT_AFTER:-0.5}"
  echo "Failed to start transient service unit: Connection timed out" >&2
  exit 1
fi

out="$FORGE_JOB/out"
doc="$out/${FAKE_DOC:-plan.md}"
emit() { printf '%s\n' "$1"; }

# Enough of a JSON string encoder for the text these tests send.
json_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

# The session a run resumes, kept as Claude Code keeps one (docs/measurements.md § Session
# resume): under $HOME/.claude/projects/<cwd, each character not a letter or digit a dash>/<id>.jsonl,
# found on `--resume` under any project directory, and forked under a new id. Sets `resume` (the
# id asked for, or empty), `here` (this working directory's), `found` (the file, or empty when a
# resume finds nothing) and `sid` (the id this run goes on under).
open_session() {
  resume=""
  fork=""
  prev=""
  for a in "$@"; do
    [ "$prev" = "--resume" ] && resume="$a"
    [ "$a" = "--fork-session" ] && fork=1
    prev="$a"
  done
  projects="$HOME/.claude/projects"
  here="$projects/$(pwd | sed 's/[^A-Za-z0-9]/-/g')"
  mkdir -p "$here"
  sid="sess-42"
  found=""
  if [ -n "$resume" ]; then
    found="$(find "$projects" -name "$resume.jsonl" 2> /dev/null | head -n 1)"
    if [ -n "$found" ]; then
      sid="$resume"
      [ -n "$fork" ] && sid="$resume-fork"
      [ "$found" = "$here/$sid.jsonl" ] || cp "$found" "$here/$sid.jsonl"
    fi
  fi
}

# The `totalCostUSD` of the last `cost-state` in file $1 that names session $2, or 0.
carried_by() {
  local t
  t="$(grep -F '"type":"cost-state"' "$1" 2> /dev/null | grep -F "\"sessionId\":\"$2\"" |
    tail -n 1 | sed -n 's/.*"totalCostUSD":\([0-9.]*\).*/\1/p')"
  printf '%s' "${t:-0}"
}

# What a process writes at its end: its session's running total.
write_cost_state() {
  printf '%s\n' "{\"type\":\"cost-state\",\"sessionId\":\"$2\",\"totalCostUSD\":$3}" >> "$1"
}

if [ "${FAKE_SCENARIO:-success}" != "chat" ] && [ "${FAKE_SCENARIO:-success}" != "chat_limited" ]; then
  prompt="$(cat)"
  printf '%s' "$prompt" > "$FORGE_JOB/fake-prompt.txt"
fi

# The scenarios a swap of credentials runs (`limited_until_swapped`, `chat_limited`) start several
# processes in one job directory, and each one's argv, stdin and credentials are what the test reads:
# `fake-run-<n>.args`, `.prompt`, `.env`, in the order they began (docs/design/credentials.md
# § Swapping a credential in place).
run_n=0
if [ "${FAKE_SCENARIO:-success}" = "limited_until_swapped" ] || [ "${FAKE_SCENARIO:-success}" = "chat_limited" ] || [ "${FAKE_SCENARIO:-success}" = "compacts" ] || [ "${FAKE_SCENARIO:-success}" = "compact_fails" ] || [ "${FAKE_SCENARIO:-success}" = "compact_limited" ] || [ "${FAKE_SCENARIO:-success}" = "compact_no_boundary" ] || [ "${FAKE_SCENARIO:-success}" = "compact_error_subtype" ] || [ "${FAKE_SCENARIO:-success}" = "compact_is_error" ]; then
  run_n=$(($(find "$FORGE_JOB" -maxdepth 1 -name 'fake-run-*.args' | wc -l) + 1))
  printf '%s\n' "$*" > "$FORGE_JOB/fake-run-$run_n.args"
  [ -n "${prompt+x}" ] && printf '%s' "$prompt" > "$FORGE_JOB/fake-run-$run_n.prompt"
  printf 'ANTHROPIC_API_KEY=%s\nCLAUDE_CODE_OAUTH_TOKEN=%s\n' "${ANTHROPIC_API_KEY-unset}" "${CLAUDE_CODE_OAUTH_TOKEN-unset}" > "$FORGE_JOB/fake-run-$run_n.env"
  # With FAKE_AUTH the first process leaves that login in `$HOME/.codex/auth.json`, as Codex does when
  # it refreshes one, and the ones after it find none: a swap to a credential with no login.
  if [ -n "${FAKE_AUTH-}" ]; then
    if [ "$run_n" -eq 1 ]; then
      mkdir -p "$HOME/.codex"
      printf '%s' "$FAKE_AUTH" > "$HOME/.codex/auth.json"
    else
      rm -f "$HOME/.codex/auth.json"
    fi
  fi
fi

printf 'args: %s\n' "$*" > "$FORGE_JOB/fake-args.txt"
printf 'ANTHROPIC_API_KEY=%s\nCLAUDE_CODE_OAUTH_TOKEN=%s\n' "${ANTHROPIC_API_KEY-unset}" "${CLAUDE_CODE_OAUTH_TOKEN-unset}" > "$FORGE_JOB/fake-env.txt"
env | sort > "$FORGE_JOB/fake-env-all.txt"
echo "some diagnostics on stderr" >&2

# `chat_limited` is `chat` whose first processes the account's limit stops (below).
first="${FAKE_SCENARIO:-success}"
[ "$first" = "chat_limited" ] && first="chat"
# What the first process of a run told to compact does (below); the run's own goes on past it.
compact_process() {
  if [ "$prompt" = "/compact" ]; then
    emit '{"type":"system","subtype":"status","status":"compacting","session_id":"sess-compacted"}'
    emit '{"type":"system","subtype":"init","session_id":"sess-compacted","model":"fake-model","claude_code_version":"9.9.9","tools":[]}'
    if [ "$first" = "compact_fails" ]; then
      emit '{"type":"result","subtype":"error_during_execution","is_error":true,"num_turns":0,"duration_ms":1,"total_cost_usd":0,"result":"compaction refused","session_id":"sess-compacted"}'
      exit 1
    fi
    if [ "$first" = "compact_limited" ]; then
      emit '{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":4102444800,"rateLimitType":"five_hour"},"session_id":"sess-compacted"}'
      emit '{"type":"result","subtype":"success","is_error":true,"num_turns":0,"duration_ms":1,"total_cost_usd":0,"result":"You have hit your session limit","session_id":"sess-compacted"}'
      exit 1
    fi
    # A compaction that ends without a boundary (`compact_no_boundary`), or with one and a result that
    # is not a success: its subtype (`compact_error_subtype`) or its `is_error` (`compact_is_error`).
    if [ "$first" = "compact_no_boundary" ]; then
      emit '{"type":"result","subtype":"success","is_error":false,"num_turns":0,"duration_ms":1,"total_cost_usd":0,"result":"","local_command":"compact","session_id":"sess-compacted"}'
      exit 0
    fi
    emit '{"type":"system","subtype":"compact_boundary","session_id":"sess-compacted","compact_metadata":{"trigger":"manual","pre_tokens":412000,"post_tokens":31000}}'
    emit '{"type":"user","message":{"role":"user","content":"This session is being continued from a previous conversation."},"session_id":"sess-compacted","isSynthetic":true}'
    emit '{"type":"user","message":{"role":"user","content":"<local-command-stdout>Compacted </local-command-stdout>"},"session_id":"sess-compacted","isReplay":true,"local_command_run":{"command":"compact","args":""}}'
    compact_subtype=success
    compact_is_error=false
    [ "$first" = "compact_error_subtype" ] && compact_subtype=error_during_execution
    [ "$first" = "compact_is_error" ] && compact_is_error=true
    emit '{"type":"result","subtype":"'"$compact_subtype"'","is_error":'"$compact_is_error"',"num_turns":0,"duration_ms":1,"total_cost_usd":0.5,"usage":{"input_tokens":0,"output_tokens":0},"result":"","local_command":"compact","session_id":"sess-compacted","model_usage_since_last_result":{"fake-model":{"inputTokens":400000,"outputTokens":3000,"cacheReadInputTokens":0,"cacheCreationInputTokens":0}}}'
    exit 0
  fi
}

case "$first" in
  no_start) exit 1 ;;
  # A run told to compact starts two processes in one job directory: the first is given `/compact`
  # and writes what Claude Code 2.1.348 does for it (`docs/measurements.md` § Compaction and
  # account switch) — a status, `init` under the fork's id, a `compact_boundary` with both sizes, the
  # summary as a synthetic user message, and a result that has no usage of its own and says what the
  # summarising call used. The second is the run's own, and goes on below as `success` does. With
  # `compact_fails` the first is refused and ends in an error with no boundary.
  compacts) compact_process ;;
  compact_fails) compact_process ;;
  compact_limited) compact_process ;;
  compact_no_boundary) compact_process ;;
  compact_error_subtype) compact_process ;;
  compact_is_error) compact_process ;;
  # Never says it started: what a `nix develop` still building, or a harness stuck before its
  # first line, looks like from the worker. Two chats sat like this for 38 minutes in production.
  # More stderr than the tail a report carries, so the head and the tail differ.
  long_stderr)
    for i in $(seq 1 400); do echo "early line $i of a long nix develop" >&2; done
    echo "the last thing it said" >&2
    sleep 60
    ;;
  # Round one writes a document that does not parse (below). Resumed to correct it, it works on
  # and never finishes — or, with FAKE_SILENT_RESUME, never says it started either.
  hangs_when_resumed)
    case " $* " in
      *" --resume "*)
        [ -n "${FAKE_SILENT_RESUME-}" ] ||
          emit '{"type":"system","subtype":"init","session_id":"sess-43","model":"fake-model","tools":[]}'
        sleep 60
        ;;
    esac
    ;;
  never_starts)
    echo "copying path '/nix/store/abc-android-sdk' from 'https://cache.nixos.org'..." >&2
    sleep 60
    ;;
  # A first run writes a session that remembers a word. A resume with nothing to find exits
  # before `init` the way the real harness does; found, it says what it remembers in its
  # document (`open_session` above).
  session)
    open_session "$@"
    if [ -z "$resume" ]; then
      printf '%s\n' "{\"type\":\"user\",\"sessionId\":\"$sid\",\"parentUuid\":null,\"uuid\":\"u1\",\"message\":{\"content\":\"remember ${FAKE_WORD:-PELICAN}\"}}" > "$here/$sid.jsonl"
      remembered="nothing"
    elif [ -z "$found" ]; then
      echo "No conversation found with session ID: $resume" >&2
      emit "{\"type\":\"result\",\"subtype\":\"error_during_execution\",\"is_error\":true,\"num_turns\":0,\"duration_ms\":1,\"total_cost_usd\":0,\"session_id\":\"$resume\"}"
      exit 1
    else
      remembered="$(sed -n 's/.*remember \([A-Z]*\).*/\1/p' "$found" | head -n 1)"
    fi
    printf 'args: %s\n' "$*" > "$FORGE_JOB/fake-args.txt"
    emit "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"$sid\",\"model\":\"fake-model\",\"claude_code_version\":\"9.9.9\",\"tools\":[]}"
    printf -- '---\noutcome: done\n---\n# Plan\n\nRemembered %s.\n' "$remembered" > "$doc"
    carried=0
    [ -n "$found" ] && carried="$(carried_by "$found" "$resume")"
    total="$(awk -v a="$carried" 'BEGIN { printf "%.4f", a + 0.01 }')"
    emit "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"num_turns\":1,\"duration_ms\":5,\"total_cost_usd\":$total,\"result\":\"Done.\",\"session_id\":\"$sid\"}"
    write_cost_state "$here/$sid.jsonl" "$sid" "$total"
    exit 0
    ;;
  chat)
    turns=0
    cost=0
    # Its session (`open_session` above): a resume with nothing to find ends before it reads a
    # message. What the restored file remembered is written where a test can read it.
    open_session "$@"
    if [ -n "$resume" ]; then
      if [ -z "$found" ]; then
        echo "No conversation found with session ID: $resume" >&2
        exit 1
      fi
      sed -n 's/.*remember \([A-Z]*\).*/\1/p' "$found" | head -n 1 > "$FORGE_JOB/fake-remembered.txt"
      # The running total starts from what the restored file carries, as the real one's does.
      cost="$(carried_by "$found" "$resume")"
    fi
    # Every message the runner writes arrives here as one JSON line. Reading until stdin closes
    # is what makes this a conversation: the process outlives each turn and ends on EOF.
    while IFS= read -r line; do
      case "$line" in
        *'"control_request"'*)
          id="$(printf '%s' "$line" | sed -n 's/.*"request_id":"\([^"]*\)".*/\1/p')"
          emit "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_id\":\"$id\",\"response\":{\"still_queued\":[]}}}"
          # What a cut turn really reports: an execution error with no result. Only the runner
          # knows it asked for this, which is the point of the test that reads it.
          turns=$((turns + 1))
          emit "{\"type\":\"result\",\"subtype\":\"error_during_execution\",\"is_error\":true,\"num_turns\":1,\"duration_ms\":20,\"total_cost_usd\":$cost,\"result\":null,\"session_id\":\"$sid\"}"
          continue
          ;;
      esac

      text="$(printf '%s' "$line" | sed -n 's/.*"text":"\([^"]*\)".*/\1/p')"
      turns=$((turns + 1))
      printf '%s\n' "$text" >> "$FORGE_JOB/fake-messages.txt"
      # The whole line as well, because `text` above stops at the first escaped quote — and a
      # composed prompt is full of them. A test about what one message carried reads this.
      printf '%s\n' "$line" >> "$FORGE_JOB/fake-lines.jsonl"

      emit "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"$sid\",\"model\":\"fake-model\",\"claude_code_version\":\"9.9.9\",\"tools\":[\"Read\"]}"
      printf '%s\n' "{\"type\":\"user\",\"sessionId\":\"$sid\",\"parentUuid\":null,\"uuid\":\"u$turns\",\"message\":{\"content\":\"remember ${FAKE_WORD:-PELICAN}\"}}" >> "$here/$sid.jsonl"
      # The echo, which the real harness writes only when it takes the message.
      emit "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"$(json_escape "$text")\"}]}}"

      # A process the account's limit stops: it says it was refused, ends the turn in error and —
      # with FAKE_LIMIT_EXITS — is gone, as a harness that gives up is; otherwise it waits for the
      # next message like one that stays up. The first FAKE_LIMITED_RUNS processes are limited, the
      # ones after them are not. What it spent is written down first, as a process that ends does.
      if [ "${FAKE_SCENARIO:-}" = "chat_limited" ] && [ "$run_n" -le "${FAKE_LIMITED_RUNS:-1}" ]; then
        printf '%s\n' "$text" >> "$FORGE_JOB/fake-run-$run_n.messages"
        cost=$(awk -v c="$cost" 'BEGIN { printf "%.4f", c + 0.01 }')
        emit '{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":4102444800,"rateLimitType":"five_hour"},"session_id":"'"$sid"'"}'
        # With FAKE_LIMIT_OK the turn still ends well while the report blocks (a window that closed on
        # the answer it was giving): nothing stopped it, so nothing is swapped.
        limited_error=true
        [ -n "${FAKE_LIMIT_OK-}" ] && limited_error=false
        emit "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":$limited_error,\"num_turns\":1,\"duration_ms\":9,\"total_cost_usd\":$cost,\"result\":\"You have hit your session limit\",\"session_id\":\"$sid\"}"
        write_cost_state "$here/$sid.jsonl" "$sid" "$cost"
        [ -n "${FAKE_LIMIT_EXITS-}" ] && exit 1
        continue
      fi
      [ "${FAKE_SCENARIO:-}" = "chat_limited" ] && printf '%s\n' "$text" >> "$FORGE_JOB/fake-run-$run_n.messages"

      # A request written before the turn could end, for the interrupted case: the file is on
      # disk and the turn never finished (`docs/design/conversations.md` § Taking a transition).
      case "$text" in
        *PREMOVE*)
          printf '{"to": "implementing", "comment": "cut off mid-thought"}\n' \
            > "$FORGE_JOB/transition.json"
          ;;
      esac

      # A request written and then a turn that ends badly: `ERRMOVE` on an error subtype,
      # `BUDGETMOVE` on a success subtype that is still an error. Both must have the file
      # removed unread (`docs/design/conversations.md` § Taking a transition).
      case "$text" in
        *ERRMOVE*)
          printf '{"to": "implementing"}\n' > "$FORGE_JOB/transition.json"
          emit "{\"type\":\"result\",\"subtype\":\"error_during_execution\",\"is_error\":true,\"num_turns\":1,\"duration_ms\":9,\"total_cost_usd\":$cost,\"result\":null,\"session_id\":\"$sid\"}"
          continue
          ;;
        *BUDGETMOVE*)
          printf '{"to": "implementing"}\n' > "$FORGE_JOB/transition.json"
          emit "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":true,\"num_turns\":1,\"duration_ms\":9,\"total_cost_usd\":$cost,\"result\":\"stopped\",\"session_id\":\"$sid\"}"
          continue
          ;;
      esac

      # A turn that takes time and can be cut while it does. Sleeping outright would make the
      # interrupt land after the turn had already ended, which proves nothing — the same trap
      # the spike fell into against the real harness.
      case "$text" in
        *SLOW*)
          remaining="${FAKE_TURN_SECONDS:-5}"
          cut=0
          while [ "$remaining" -gt 0 ]; do
            if IFS= read -r -t 1 ctl; then
              case "$ctl" in
                *'"control_request"'*)
                  id="$(printf '%s' "$ctl" | sed -n 's/.*"request_id":"\([^"]*\)".*/\1/p')"
                  emit "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_id\":\"$id\",\"response\":{\"still_queued\":[]}}}"
                  cut=1
                  break
                  ;;
              esac
            fi
            remaining=$((remaining - 1))
          done

          if [ "$cut" = 1 ]; then
            emit "{\"type\":\"result\",\"subtype\":\"error_during_execution\",\"is_error\":true,\"num_turns\":1,\"duration_ms\":20,\"total_cost_usd\":$cost,\"result\":null,\"session_id\":\"$sid\"}"
            continue
          fi
          ;;
      esac

      if [ -n "${FAKE_COMMIT-}" ]; then
        printf '%s\n' "turn $turns" > "turn-$turns.md"
        git add "turn-$turns.md" >&2
        git commit --quiet -m "turn $turns" >&2
      fi

      # A conversation merging the default branch itself, which is the one job kind whose agent
      # does that on its own initiative (`docs/design/conversations.md` § Commits). The merge
      # conflicts; RESOLVE stages the resolution and stops short of committing it, which is where
      # a turn that ran out of things to say leaves the tree.
      case "$text" in
        *MERGE*)
          git merge --quiet origin/main >&2 || true
          case "$text" in
            *RESOLVE*)
              printf '# Game, both\n' > README.md
              git add README.md >&2
              ;;
          esac
          ;;
      esac

      # A conversation writing a document, which it means to keep by leaving it in `out/`.
      case "$text" in
        *WRITE*)
          printf -- '# Notes\n\nWhat the conversation found.\n' > "$out/notes.md"
          ;;
      esac

      # A conversation writing a page: a folder of `out/` with an `index.html`. `PAGEEDIT` changes
      # one file of it, `PAGELIB` adds the name the platform reserves, `PAGEGONE` removes a file
      # and `BADPAGE` leaves a folder that is not a page.
      case "$text" in
        *PAGEEDIT*)
          printf 'edited();\n' > "$out/form/app.js"
          ;;
        *PAGELIB*)
          printf 'evil();\n' > "$out/form/forge-page.js"
          ;;
        *PAGEGONE*)
          rm -f "$out/form/app.js"
          ;;
        *BADPAGE*)
          mkdir -p "$out/draft"
          printf 'no entry\n' > "$out/draft/notes.txt"
          ;;
        *PAGE*)
          mkdir -p "$out/form"
          printf '<p>the form</p>\n' > "$out/form/index.html"
          printf 'start();\n' > "$out/form/app.js"
          ;;
      esac

      # A conversation filing a ticket. Written once and left there, because `out/` is not
      # cleared between turns — which is the case the platform's record-by-content rule is for.
      case "$text" in
        *PROPOSE*)
          mkdir -p "$out/proposals"
          printf -- '# Extract the score table\n\nThe person asked for this to be filed.\n' \
            > "$out/proposals/score-table.md"
          ;;
      esac

      # A conversation asking the platform to move its ticket, and one writing a file that is
      # not a request at all (`docs/design/conversations.md` § Taking a transition).
      # `BADMOVE` first: `*MOVE*` matches it too, and `case` takes the first pattern that fits.
      case "$text" in
        *BADMOVE*)
          printf 'not a request\n' > "$FORGE_JOB/transition.json"
          ;;
        *MOVE*)
          printf '{"to": "implementing", "comment": "the tests were the problem"}\n' \
            > "$FORGE_JOB/transition.json"
          ;;
      esac

      turn_calls=$((${turn_calls:-0} + 1))
      emit "{\"type\":\"assistant\",\"message\":{\"id\":\"c$turn_calls\",\"usage\":{\"input_tokens\":100,\"output_tokens\":3},\"content\":[{\"type\":\"text\",\"text\":\"reply to $(json_escape "$text")\"}]}}"
      # Cumulative, as measured. A platform that adds this per turn over-counts every turn but
      # the first, and the number stays plausible while it does.
      cost=$(awk -v c="$cost" 'BEGIN { printf "%.4f", c + 0.01 }')
      emit "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"num_turns\":1,\"duration_ms\":12,\"total_cost_usd\":$cost,\"usage\":{\"input_tokens\":1,\"output_tokens\":2},\"model_usage_since_last_result\":{\"fake-model\":{\"inputTokens\":100,\"outputTokens\":40}},\"modelUsage\":{\"fake-model\":{\"inputTokens\":9100,\"outputTokens\":99999}},\"result\":\"reply to $(json_escape "$text")\",\"session_id\":\"$sid\"}"
    done
    # Stdin closed: the one moment the real process writes its total down.
    [ -f "$here/$sid.jsonl" ] && write_cost_state "$here/$sid.jsonl" "$sid" "$cost"
    exit 0
    ;;
esac

# An agent that actually changes the repository. The harness runs in the checkout, so this is
# what a real one does: ordinary commits on the current branch, which the platform then pushes.
if [ -n "${FAKE_COMMIT-}" ]; then
  printf '%s\n' "$FAKE_COMMIT" > "$FAKE_COMMIT"
  git add "$FAKE_COMMIT" >&2
  git commit --quiet -m "add $FAKE_COMMIT" >&2
fi

emit '{"type":"system","subtype":"init","session_id":"sess-42","model":"fake-model","tools":["Read","Edit"]}'
# One model call repeated across two lines, as the real stream does, and the output on both lines
# the placeholder the real stream carries (a few tokens; the call's real output reaches only the
# result). The subagent's call beside it carries `parent_tool_use_id` and a placeholder of its own.
# The result below says what the process really used: 1100 input, 400 cache write, 5000 cache read
# and 600 output, which weigh 1100 + 500 + 500 + 3000 = 5100, and a run's usage is that.
emit '{"type":"assistant","message":{"id":"m1","usage":{"input_tokens":1000,"cache_creation_input_tokens":400,"cache_read_input_tokens":5000,"output_tokens":8},"content":[{"type":"text","text":"Reading the plan."}]}}'
emit '{"type":"assistant","message":{"id":"m1","usage":{"input_tokens":1000,"cache_creation_input_tokens":400,"cache_read_input_tokens":5000,"output_tokens":8},"content":[{"type":"tool_use","id":"t1","name":"Read","input":{"path":"plan.md"}}]}}'
emit '{"type":"assistant","parent_tool_use_id":"t0","message":{"id":"s1","usage":{"input_tokens":100,"output_tokens":3},"content":[{"type":"text","text":"A subagent looks."}]}}'
emit '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"contents of plan.md"}]}}'
emit '{"type":"stream_event","event":{"type":"message_start"}}'

# What the harness reports as its cost, as the real one does (docs/measurements.md § Session
# resume): the session's running total, which a resume starts from what the session had already
# spent. FAKE_CARRY is what a restored session holds when this process resumes it; a round of the
# same job that resumes carries the total the round before it wrote down; a cold run starts at 0.
total=0.0421
case " $* " in
  *" --resume "*)
    carried="${FAKE_CARRY:-0}"
    [ -f "$FORGE_JOB/fake-total.txt" ] && carried="$(cat "$FORGE_JOB/fake-total.txt")"
    total="$(awk -v a="$carried" 'BEGIN { printf "%.4f", a + 0.0421 }')"
    ;;
esac
printf '%s' "$total" > "$FORGE_JOB/fake-total.txt"

# `modelUsage` is the session's own total, which a resume carries and this process's figure does
# not (`docs/measurements.md` § Session resume), so it is larger than what was used here.
result_success='{"type":"result","subtype":"success","is_error":false,"num_turns":3,"duration_ms":1234,"total_cost_usd":'"$total"',"usage":{"input_tokens":10,"output_tokens":20},"model_usage_since_last_result":{"fake-model":{"inputTokens":1100,"cacheCreationInputTokens":400,"cacheReadInputTokens":5000,"outputTokens":600}},"modelUsage":{"fake-model":{"inputTokens":9100,"cacheCreationInputTokens":9400,"cacheReadInputTokens":95000,"outputTokens":99999}},"result":"Done.","session_id":"sess-42"}'

# The run's own process of a run told to compact goes on as `success` does.
scenario="${FAKE_SCENARIO:-success}"
[ "$scenario" = "compacts" ] && scenario="success"
case "$scenario" in
  success)
    printf -- '---\noutcome: done\n---\n# Plan\n\nDo the thing.\n' > "$doc"
    # In the worktree, which is where the agent's actual work goes: the job directory is the
    # interface, the worktree is the change.
    printf 'edited by the agent\n' > CHANGED.md
    emit "$result_success"
    ;;
  # Somebody else pushes to the ticket's branch while the run goes (ticket 79): the run's own push
  # then finds the branch moved from the commit it fetched, and must not overwrite it.
  moves_branch)
    origin_url=$(git remote get-url origin)
    other=$(mktemp -d)
    git clone --quiet "$origin_url" "$other/clone" >&2
    (
      cd "$other/clone" &&
        git checkout --quiet ticket/1 &&
        printf 'from a person\n' > THEIRS.md &&
        git add THEIRS.md &&
        git -c user.name=person -c user.email=person@example.org commit --quiet -m "A person's commit" &&
        git push --quiet origin HEAD:ticket/1
    ) >&2
    rm -rf "$other"
    printf -- '---\noutcome: done\n---\n# Plan\n\nDo the thing.\n' > "$doc"
    printf 'edited by the agent\n' > CHANGED.md
    emit "$result_success"
    ;;
  # A run told to integrate that merges and stops with the conflict open: the ending that used to
  # die on `reset --soft` and leave the ticket in `error` with a bare git error (ticket 11).
  conflicted_merge)
    printf -- '---\noutcome: done\n---\n# Report\n\nMerged.\n' > "$doc"
    git merge --quiet origin/main >&2 || true
    emit "$result_success"
    ;;
  # A run that ends with work in the tree it never committed: the mutation lens of ticket 1,
  # killed between breaking the code and restoring it. A tracked file modified and an untracked
  # one written, which is both halves of what `git add -A` would sweep into a commit.
  leaves_dirty)
    printf -- '---\noutcome: done\n---\n# Report\n\nReviewed.\n' > "$doc"
    printf 'mutated by the reviewer\n' >> README.md
    printf 'scratch\n' > SCRATCH.md
    emit "$result_success"
    ;;
  plan_invalid)
    printf -- '---\noutcome: plan_invalid\n---\n# Plan\n\nThe plan cannot work.\n' > "$doc"
    emit "$result_success"
    ;;
  blocking)
    # shellcheck disable=SC2016 # the fenced question block is literal; nothing here expands
    printf -- '---\noutcome: done\n---\n# Plan\n\n```question\nkey: backend\ntext: Which backend?\noptions:\n  - {label: A, detail: The first., recommended: true}\n  - {label: B, detail: The second.}\nblocking: true\n```\n' > "$doc"
    emit "$result_success"
    ;;
  max_turns)
    emit '{"type":"result","subtype":"error_max_turns","is_error":true,"num_turns":40,"duration_ms":99,"total_cost_usd":1.5,"session_id":"sess-42"}'
    exit 1
    ;;
  # A run that spends past a budget and then never reaches its result, so only forge's own count
  # can end it: each call weighs 50,000, and it makes exactly three — the third is the first to
  # pass the 120,000 the test gives it — and then waits to be stopped. **It does not go on
  # spending while the stop is on its way**: a fake that made a call every 50 ms for as long as it
  # lived made the test's exact usage figure depend on how late the kill landed, and on a busy
  # machine it landed ten calls late. The figure the test reads is now the calls made up to the one
  # that passed the budget, which the fake decides and the machine does not. The 50 ms between the
  # first calls stays, so that a stop that came too early still lands before the third call on a
  # machine that is not busy; on one that is, such a stop goes unseen, and nothing fails that
  # should not.
  runaway)
    for i in 1 2 3; do
      emit "{\"type\":\"assistant\",\"message\":{\"id\":\"r$i\",\"usage\":{\"output_tokens\":10000},\"content\":[{\"type\":\"text\",\"text\":\"call $i\"}]}}"
      [ "$i" = 3 ] || sleep 0.05
    done
    sleep 60
    ;;
  max_budget)
    # A runaway: it spends up to whatever budget it was handed and the harness stops it there.
    emit '{"type":"result","subtype":"error_max_budget_usd","is_error":true,"num_turns":7,"duration_ms":99,"total_cost_usd":30.0,"session_id":"sess-42"}'
    exit 1
    ;;
  unauthenticated)
    # Verbatim from a machine whose credential never arrived: `is_error` set, exit 1, one turn,
    # not a token spent — and it still calls itself a success. The cause is only ever in
    # `result`. See docs/design/claude-code-events.md § Naming the failure.
    emit '{"type":"result","subtype":"success","is_error":true,"num_turns":1,"duration_ms":103,"total_cost_usd":0,"usage":{"input_tokens":0,"output_tokens":0},"result":"Not logged in · Please run /login","session_id":"sess-42"}'
    exit 1
    ;;
  rate_limited)
    # Stopped by the account's limit mid-run. Nothing recorded in this repository shows the
    # shape; this is the one third-party reports give: a `rejected` report, then the process ends
    # with an error result naming the limit. See docs/design/credentials.md § A limit reached
    # mid-run.
    emit '{"type":"rate_limit_event","rate_limit_info":{"status":"allowed_warning","resetsAt":4102444800,"rateLimitType":"five_hour","utilization":0.97},"session_id":"sess-42"}'
    emit '{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":4102444800,"rateLimitType":"five_hour"},"session_id":"sess-42"}'
    emit '{"type":"result","subtype":"success","is_error":true,"num_turns":2,"duration_ms":99,"total_cost_usd":0.2,"result":"You have hit your session limit","session_id":"sess-42"}'
    exit 1
    ;;
  limited_until_swapped)
    # The first FAKE_LIMITED_RUNS processes are stopped by the account's limit, as `rate_limited` is;
    # one started after them — which is what a swap of credentials does, resuming the session — goes
    # on and finishes. What each process was given is in `fake-run-<n>.*` (above).
    # FAKE_LIMITED_AFTER processes go on before the limit begins, and with FAKE_INVALID_DOC the ones
    # that do write a document that does not parse (a run that is corrected, then limited).
    if [ "$run_n" -gt "${FAKE_LIMITED_AFTER:-0}" ] && [ "$run_n" -le $((${FAKE_LIMITED_AFTER:-0} + ${FAKE_LIMITED_RUNS:-1})) ]; then
      # An agent that printed the login it was given (FAKE_AUTH) before the limit stopped it.
      [ -n "${FAKE_AUTH-}" ] && emit "{\"type\":\"assistant\",\"message\":{\"id\":\"login\",\"content\":[{\"type\":\"text\",\"text\":\"the login is $(json_escape "$FAKE_AUTH")\"}]}}"
      emit '{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":4102444800,"rateLimitType":"five_hour"},"session_id":"sess-42"}'
      emit "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":true,\"num_turns\":2,\"duration_ms\":99,\"total_cost_usd\":$total,\"model_usage_since_last_result\":{\"fake-model\":{\"inputTokens\":1100,\"cacheCreationInputTokens\":400,\"cacheReadInputTokens\":5000,\"outputTokens\":600}},\"result\":\"You have hit your session limit\",\"session_id\":\"sess-42\"}"
      # With FAKE_LINGER it waits to be stopped after its result, the window in which an operator's
      # cancel arrives before the process has ended.
      [ -n "${FAKE_LINGER-}" ] && sleep 30
      exit 1
    fi
    if [ -n "${FAKE_INVALID_DOC-}" ]; then
      printf -- '---\noutcome: done\n' > "$doc"
    else
      printf -- '---\noutcome: done\n---\n# Plan\n\nDone on the next credential.\n' > "$doc"
    fi
    # It says what it was given, as an agent that prints its environment would.
    emit "{\"type\":\"assistant\",\"message\":{\"id\":\"says\",\"content\":[{\"type\":\"text\",\"text\":\"the key is $(json_escape "${ANTHROPIC_API_KEY-}")\"}]}}"
    emit "$result_success"
    ;;
  leaks_secret)
    # An agent that prints what it holds, two ways: into a document, and in an assistant message
    # as the harness writes it — JSON-escaped (`docs/design/secrets.md` § Masking).
    printf -- '---\noutcome: done\n---\n# Plan\n\nThe key is %s.\n' "$STRIPE_TEST_KEY" > "$doc"
    emit "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"the key is $(json_escape "$STRIPE_TEST_KEY")\"}]}}"
    emit "$result_success"
    ;;
  crash)
    emit 'this is not json'
    emit '{"type":"weird_thing","x":1}'
    exit 1
    ;;
  proposes)
    # A job that did its own work and also said a ticket should exist. One proposal that reads
    # and one that does not, because the malformed one must not cost the job its outcome.
    printf -- '---\noutcome: done\n---\n# Plan\n\nDo the thing.\n' > "$doc"
    mkdir -p "$out/proposals"
    printf -- '# Extract the score table\n\nThe plan assumes a module that is not there.\n' \
      > "$out/proposals/score-table.md"
    printf -- 'no heading, so this one cannot be read\n' > "$out/proposals/half.md"
    # Proof the agent could read the backlog it was handed, recorded where a test can see it.
    cat "$FORGE_JOB/tickets/index.md" > "$FORGE_JOB/fake-backlog.txt" 2> /dev/null || true
    emit "$result_success"
    ;;
  undeclared)
    printf -- '---\noutcome: done\n---\n# Plan\n' > "$doc"
    printf 'scratch' > "$out/notes.md"
    emit "$result_success"
    ;;
  invalid_document)
    printf -- '---\noutcome: done\n' > "$doc"
    emit "$result_success"
    ;;
  fixes_when_resumed)
    # The production failure and its remedy: a question block whose unquoted text holds `: `,
    # which is not YAML — and, told so on the resumed session, the same document with the text
    # quoted. Each run's prompt is kept, numbered, for the test to read.
    n=$(find "$FORGE_JOB" -maxdepth 1 -name 'fake-prompt-*.txt' | wc -l)
    printf '%s' "$prompt" > "$FORGE_JOB/fake-prompt-$((n + 1)).txt"
    case " $* " in
      *" --resume "*) text='"Split by region, e.g. Lesson 1: open strings?"' ;;
      *) text='Split by region, e.g. Lesson 1: open strings?' ;;
    esac
    # shellcheck disable=SC2016 # the fenced question block is literal; nothing here expands
    printf -- '---\noutcome: done\n---\n# Plan\n\n```question\nkey: split\ntext: %s\noptions:\n  - {label: By region, detail: One lesson per region.}\n  - {label: By string, detail: One lesson per string.}\nblocking: true\n```\n' "$text" > "$doc"
    emit "$result_success"
    ;;
  hangs_when_resumed)
    printf -- '---\noutcome: done\n' > "$doc"
    emit "$result_success"
    ;;
  result_then_linger)
    # Its result says success, its document does not parse, and it takes a moment to exit — the
    # window in which an operator's cancel arrives after the result and before the end.
    printf -- '---\noutcome: done\n' > "$doc"
    emit "$result_success"
    sleep 2
    ;;
  noeol)
    printf -- '---\noutcome: done\n---\n# Plan\n' > "$doc"
    printf '%s' "$result_success"
    ;;
  invokes)
    # Asks for a build and a test run and stops, as docs/design/commands.md § How an agent
    # invokes describes: the file, then a clean end. What it wrote to out/ is kept for the resume.
    printf -- '---\noutcome: done\n---\n# Plan\n\nHalf done.\n' > "$doc"
    printf '[{"command": "build", "args": ["--release", "a b"]}, {"command": "test"}]' \
      > "$FORGE_JOB/invoke.json"
    emit "$result_success"
    ;;
  # An agent that pushes its own commit to the ticket's branch with the job's token, as Claude
  # Code does when it is left to, and then parks (ticket 88). FAKE_COMMIT made the commit.
  pushes_then_invokes)
    printf -- '---\noutcome: done\n---\n# Plan\n\nHalf done.\n' > "$doc"
    git push --quiet origin HEAD:refs/heads/ticket/1 >&2
    printf '[{"command": "build"}]' > "$FORGE_JOB/invoke.json"
    emit "$result_success"
    ;;
  invokes_badly)
    printf '{"command": "build"}' > "$FORGE_JOB/invoke.json"
    emit "$result_success"
    ;;
  invokes_over_budget)
    printf '[{"command": "build"}]' > "$FORGE_JOB/invoke.json"
    emit '{"type":"result","subtype":"error_max_turns","is_error":true,"num_turns":40,"duration_ms":99,"total_cost_usd":1.5,"session_id":"sess-42"}'
    exit 1
    ;;
  invokes_with_shots)
    # Parks having written into a group: the files are kept for the resume, not staged now.
    printf -- '---\noutcome: done\n---\n# Plan\n' > "$doc"
    mkdir -p "$out/shots"
    printf 'first' > "$out/shots/home.png"
    printf '[{"command": "build"}]' > "$FORGE_JOB/invoke.json"
    emit "$result_success"
    ;;
  invokes_is_error)
    # A success subtype that is still an error: the run did not end cleanly.
    printf '[{"command": "build"}]' > "$FORGE_JOB/invoke.json"
    emit '{"type":"result","subtype":"success","is_error":true,"num_turns":1,"duration_ms":9,"total_cost_usd":0.1,"result":"failed","session_id":"sess-42"}'
    ;;
  invokes_error_subtype)
    # An error subtype that does not say is_error: not clean either.
    printf '[{"command": "build"}]' > "$FORGE_JOB/invoke.json"
    emit '{"type":"result","subtype":"error_during_execution","is_error":false,"num_turns":1,"duration_ms":9,"total_cost_usd":0.1,"session_id":"sess-42"}'
    ;;
  reads_logs)
    # A resumed run proving it can read what its commands left it.
    printf -- '---\noutcome: done\n---\n# Plan\n\n' > "$doc"
    cat "$FORGE_JOB"/commands/*.log >> "$doc"
    emit "$result_success"
    ;;
  shots)
    # A group of files beside the document: bytes that are not text, and a name that is not one.
    printf -- '---\noutcome: done\n---\n# Plan\n' > "$doc"
    mkdir -p "$out/shots"
    printf '\211PNG\r\n\032\n\000\001' > "$out/shots/home.png"
    printf 'second' > "$out/shots/menu.png"
    printf 'hidden' > "$out/shots/.hidden"
    emit "$result_success"
    ;;
  hang)
    sleep 60
    ;;
  # The mutation lens of ticket 1 as it really ended: the tree broken, and then the process
  # stopped from outside before anything restored it. `leaves_dirty` proves the converged
  # ending; this one proves the killed-partway ending the acceptance criteria also name.
  dirties_then_hangs)
    printf 'mutated by the reviewer\n' >> README.md
    printf 'scratch\n' > SCRATCH.md
    # Written last, and the only thing that says the tree is now dirty. A test that cancels on
    # a channel event instead is racing a timer: this scenario emits nothing, so the first event
    # to arrive is the runner's own and says nothing about what this script has done.
    printf 'yes\n' > "$FORGE_JOB/fake-dirtied.txt"
    sleep 60
    ;;
  # And the third ending the criteria name: the tree broken and the run then failing on its own.
  # No document, so the job cannot converge however the commit went.
  dirties_then_fails)
    printf 'mutated by the reviewer\n' >> README.md
    printf 'scratch\n' > SCRATCH.md
    emit '{"type":"result","subtype":"error_during_execution","is_error":true,"num_turns":2,"duration_ms":9,"total_cost_usd":0.02,"session_id":"sess-42"}'
    exit 1
    ;;
esac
