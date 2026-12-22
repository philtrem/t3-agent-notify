#!/usr/bin/env bash
set -euo pipefail

# T3 Code-only native macOS notification hook for Antigravity, Claude, and Codex.
# - Antigravity: PreInvocation, PreToolUse (ask/secret), PostToolUse, Stop
# - Claude:      UserPromptSubmit, PermissionRequest, PreToolUse (ask/secret),
#                PostToolUse, Elicitation, ElicitationResult, Stop, StopFailure, SessionEnd
# - Codex:       UserPromptSubmit, PermissionRequest, PreToolUse (ask/secret),
#                PostToolUse, Stop, Interrupt

BUNDLE_ID="com.t3tools.t3code"
NOTIFY_BIN="${AGENT_NOTIFY_BIN:-${HOME}/.local/bin/agent-notify}"
T3_CLI="${T3CODE_CLI_PATH:-${HOME}/.t3/bin/t3}"
DEBOUNCE_SECONDS="${AGENT_NOTIFY_DEBOUNCE:-2}"

PROVIDER="auto"
while [ $# -gt 0 ]; do
  case "$1" in
    --provider)
      PROVIDER="${2:-auto}"
      shift 2
      ;;
    --provider=*)
      PROVIDER="${1#*=}"
      shift
      ;;
    *)
      shift
      ;;
  esac
done

# Drain stdin (hook payload JSON).
INPUT=""
if [ ! -t 0 ]; then
  INPUT="$(cat || true)"
fi

# Parse hook payload metadata in a single jq invocation (supports camelCase & snake_case).
EVENT=""
HAS_CAMEL_EVENT=""
REASON=""
TOOL_NAME=""
CONV_ID=""
HOOK_CWD=""
LAST_INPUT=""
NOTIF_TYPE=""
TRANSCRIPT_PATH=""
WAITING_FOR=""
FULLY_IDLE=""
if [ -n "$INPUT" ] && [ -x /usr/bin/jq ]; then
  IFS=$'\x1f' read -r EVENT HAS_CAMEL_EVENT REASON TOOL_NAME CONV_ID HOOK_CWD LAST_INPUT NOTIF_TYPE TRANSCRIPT_PATH WAITING_FOR FULLY_IDLE < <(
    printf '%s' "$INPUT" | /usr/bin/jq -r '
      def clean: tostring | gsub("[\\r\\n\\t]+"; " ") | gsub("  +"; " ") | sub("^ "; "") | sub(" $"; "");
      def args: (.toolCall.args // .tool_input // .toolInput // {});
      def tname: (.toolCall.name // .toolName // .tool_name // "");
      def waiting:
        if (.hookEventName // .hook_event_name // "") == "Elicitation" then
          if (.message // "") != "" then (.message | clean)
          elif (.mcp_server_name // "") != "" then ("Input requested by " + (.mcp_server_name | clean))
          else "" end
        elif (tname | test("request_secret"; "i")) then
          if (args.label // "") != "" then ("Credential: " + (args.label | clean))
          elif (args.reason // "") != "" then ("Credential: " + (args.reason | clean))
          else "Credential requested" end
        elif (tname | test("ask_question|ask_user_question|AskUserQuestion|request_user_input"; "i")) then
          if ((args.questions // null) | type) == "array" and ((args.questions | length) > 0) and ((args.questions[0].question // "") != "") then
            (args.questions[0].question | clean)
          elif (args.question // "") != "" then (args.question | clean)
          elif (args.prompt // "") != "" then (args.prompt | clean)
          else "Question awaiting your answer" end
        elif (.hookEventName // .hook_event_name // "") == "PermissionRequest" then
          if (tname | test("^(Bash|shell|run_command|exec_command)$"; "i")) then
            if (args.command // args.CommandLine // args.cmd // "") != "" then
              ("Run: " + ((args.command // args.CommandLine // args.cmd) | clean))
            else "Run command" end
          elif (tname | test("^(Edit|MultiEdit|Write|NotebookEdit|edit_file|write_file)$"; "i")) then
            if (args.file_path // args.path // args.Path // args.notebook_path // "") != "" then
              ("Edit " + ((args.file_path // args.path // args.Path // args.notebook_path) | clean))
            else "Edit file" end
          elif (tname | test("^(Read|read_file)$"; "i")) then
            if (args.file_path // args.path // args.Path // "") != "" then
              ("Read " + ((args.file_path // args.path // args.Path) | clean))
            else "Read file" end
          elif tname != "" then
            if (args.description // args.toolSummary // args.url // args.query // "") != "" then
              (tname + ": " + ((args.description // args.toolSummary // args.url // args.query) | clean))
            else ("Approve " + tname) end
          else "" end
        else "" end;
      [
        (.hookEventName // .hook_event_name // ""),
        (if .hookEventName != null then "1" else "0" end),
        (.terminationReason // .stop_reason // .reason // ""),
        tname,
        (.conversationId // .session_id // .thread_id // ""),
        (.cwd // .workspacePaths[0] // ""),
        ((.lastUserInput // .prompt // .message // "") | clean),
        (.notification_type // ""),
        (.transcriptPath // .transcript_path // ""),
        waiting,
        (if has("fullyIdle") then (.fullyIdle | tostring) else "" end)
      ] | join("\u001f")
    ' 2>/dev/null || true
  )
fi

if [ "$PROVIDER" = "auto" ]; then
  if [ "$HAS_CAMEL_EVENT" = "1" ] || [ -n "${ANTIGRAVITY_AGENT:-}" ]; then
    PROVIDER="antigravity"
  else
    PROVIDER="claude"
  fi
fi

emit_response() {
  case "$PROVIDER" in
    antigravity)
      case "$EVENT" in
        PostToolUse|PreInvocation)
          printf '{}\n'
          ;;
        *)
          printf '{"decision":"allow"}\n'
          ;;
      esac
      ;;
    codex)
      # Codex hooks exit 0 with empty stdout when not altering execution.
      ;;
    *)
      # Claude hooks expect {} when not modifying behavior (never auto-allow permissions).
      printf '{}\n'
      ;;
  esac
}

# Only handle sessions running inside T3 Code (never native Antigravity, Claude, Codex, or Orca).
IS_T3=0
if [ -n "${T3CODE_THREAD_ID:-}" ] || [ -n "${T3CODE_CLI_PATH:-}" ] || [ -n "${T3_ACP_MCP_ENDPOINT:-}" ] || [ -n "${T3CODE_DESKTOP_HOST_SCOPE:-}" ]; then
  IS_T3=1
elif [ "${__CFBundleIdentifier:-}" = "$BUNDLE_ID" ] && [ -z "${ORCA_PANE_KEY:-}" ] && [ -z "${TERM_PROGRAM:-}" ]; then
  IS_T3=1
fi
if [ "$IS_T3" -ne 1 ]; then
  emit_response
  exit 0
fi

THREAD_ID="${T3CODE_THREAD_ID:-$CONV_ID}"

# Extract a clean project folder name (omit home dir and T3 scratch folders).
PROJECT=""
if [ -n "$HOOK_CWD" ] && [ "$HOOK_CWD" != "$HOME" ] && [ "$HOOK_CWD" != "/" ]; then
  case "$HOOK_CWD" in
    *"/.t3/scratch/"*|"/tmp"*)
      PROJECT=""
      ;;
    *)
      PROJECT="$(/usr/bin/basename "$HOOK_CWD")"
      ;;
  esac
fi

# Turn start: clear stale alert & watch for T3 Approvals (pendingRequestCount > 0).
if [ "$EVENT" = "PreInvocation" ] || [ "$EVENT" = "UserPromptSubmit" ]; then
  if [ -n "$THREAD_ID" ] && [ -x "$NOTIFY_BIN" ]; then
    CMD=("$NOTIFY_BIN" --watch-thread "$THREAD_ID" --t3-cli "$T3_CLI")
    if [ -n "$PROJECT" ]; then
      CMD+=(--project "$PROJECT")
    fi
    if [ -n "$LAST_INPUT" ]; then
      CMD+=(--snippet "$LAST_INPUT")
    fi
    if [ -n "$TRANSCRIPT_PATH" ]; then
      CMD+=(--transcript-path "$TRANSCRIPT_PATH")
    fi
    if [ -n "${AGENT_NOTIFY_SOUND:-}" ]; then
      CMD+=(--sound "$AGENT_NOTIFY_SOUND")
    fi
    if [ -n "${AGENT_NOTIFY_IDLE_MINUTES:-}" ]; then
      CMD+=(--idle-minutes "$AGENT_NOTIFY_IDLE_MINUTES")
    fi
    "${CMD[@]}" >/dev/null 2>&1 </dev/null || true
  fi
  emit_response
  exit 0
fi

# Prompt / question answered or failed: clear pending alert for this thread.
if [ "$EVENT" = "PostToolUse" ] || [ "$EVENT" = "PostToolUseFailure" ] || [ "$EVENT" = "ElicitationResult" ]; then
  if [ -n "$THREAD_ID" ] && [ -x "$NOTIFY_BIN" ]; then
    "$NOTIFY_BIN" --clear-thread "$THREAD_ID" >/dev/null 2>&1 </dev/null || true
  fi
  emit_response
  exit 0
fi

# Cancelled / interrupted / ended session: stop watching & clear without notifying.
if [ "$EVENT" = "Interrupt" ] || [ "$EVENT" = "SessionEnd" ] || { [ "$EVENT" = "Stop" ] && [ "$REASON" = "USER_CANCELED" ]; }; then
  if [ -n "$THREAD_ID" ] && [ -x "$NOTIFY_BIN" ]; then
    "$NOTIFY_BIN" --unwatch-thread "$THREAD_ID" --clear-thread "$THREAD_ID" >/dev/null 2>&1 </dev/null || true
  fi
  emit_response
  exit 0
fi

# Antigravity Stop fires while waiting on background tasks / subagents with fullyIdle=false.
# Keep watching for approvals and do not notify yet.
if [ "$EVENT" = "Stop" ] && [ "$FULLY_IDLE" = "false" ]; then
  emit_response
  exit 0
fi

# Note: Do NOT eagerly --unwatch-thread on Stop / StopFailure here; a subagent Stop or
# intermediate yield (where proto3 omits fullyIdle=false) can fire while the parent T3 thread
# is still running. agent-notify verifies the real T3 thread state asynchronously and unwatches
# once the thread has actually stopped.

# Determine alert kind (skip non-interactive PreToolUse tools or irrelevant notifications).
KIND=""
case "$EVENT" in
  Stop|StopFailure)
    KIND="ready"
    ;;
  PermissionRequest)
    KIND="approval"
    ;;
  Elicitation)
    KIND="input"
    ;;
  Notification)
    case "$NOTIF_TYPE" in
      permission_prompt) KIND="approval" ;;
      elicitation_dialog) KIND="input" ;;
      *) emit_response; exit 0 ;;
    esac
    ;;
  PreToolUse)
    case "$TOOL_NAME" in
      *request_secret*)
        KIND="secret"
        ;;
      ask_question|ask_user_question|AskUserQuestion|request_user_input|*ask_question*|*ask_user_question*)
        KIND="input"
        ;;
      *)
        emit_response
        exit 0
        ;;
    esac
    ;;
  *)
    emit_response
    exit 0
    ;;
esac

# Only notify if T3 Code is currently running.
APP_ASN="$(/usr/bin/lsappinfo find "bundleid=${BUNDLE_ID}" 2>/dev/null || true)"
if [ -z "$APP_ASN" ]; then
  emit_response
  exit 0
fi

# Per-thread debounce (keyed by thread + kind so approval -> ready or vice versa isn't dropped).
SAFE_TID="$(printf '%s' "${THREAD_ID:-default}_${KIND}" | /usr/bin/tr -c 'A-Za-z0-9._-' '_')"
DEBOUNCE_FILE="/tmp/t3-notify-debounce-${SAFE_TID}.last"
NOW="$(/bin/date +%s)"
LAST="$(cat "$DEBOUNCE_FILE" 2>/dev/null || echo 0)"
if ! [[ "$LAST" =~ ^[0-9]+$ ]]; then
  LAST=0
fi
if [ $((NOW - LAST)) -lt "$DEBOUNCE_SECONDS" ]; then
  emit_response
  exit 0
fi
printf '%s\n' "$NOW" > "$DEBOUNCE_FILE" 2>/dev/null || true

# Enqueue and display/update the centered T3 Code dialog detached.
# Frontmost + idle-time checks (including deferring events that happen before the idle threshold
# elapses) are handled inside agent-notify.
if [ -x "$NOTIFY_BIN" ]; then
  CMD=("$NOTIFY_BIN" --detach --kind "$KIND" --t3-cli "$T3_CLI")
  if [ -n "$THREAD_ID" ]; then
    CMD+=(--thread-id "$THREAD_ID")
  fi
  if [ -n "$PROJECT" ]; then
    CMD+=(--project "$PROJECT")
  fi
  if [ -n "$LAST_INPUT" ]; then
    CMD+=(--snippet "$LAST_INPUT")
  fi
  if [ -n "$WAITING_FOR" ] && [ "$KIND" != "ready" ]; then
    CMD+=(--waiting-for "$WAITING_FOR")
  fi
  if [ -n "${AGENT_NOTIFY_SOUND:-}" ]; then
    CMD+=(--sound "$AGENT_NOTIFY_SOUND")
  fi
  if [ -n "${AGENT_NOTIFY_IDLE_MINUTES:-}" ]; then
    CMD+=(--idle-minutes "$AGENT_NOTIFY_IDLE_MINUTES")
  fi
  "${CMD[@]}" >/dev/null 2>&1 </dev/null || true
else
  FRONT_ASN="$(/usr/bin/lsappinfo front 2>/dev/null || true)"
  FRONT_BUNDLE="$(/usr/bin/lsappinfo info -only bundleid "$FRONT_ASN" 2>/dev/null || true)"
  if [[ "$FRONT_BUNDLE" != *"\"${BUNDLE_ID}\""* ]]; then
    /usr/bin/open -b "$BUNDLE_ID" >/dev/null 2>&1 || true
  fi
fi

emit_response
