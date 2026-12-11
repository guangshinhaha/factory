# shellcheck shell=sh
# Shared helpers for the sf-* exit scripts (sf-stop, sf-hold, sf-ship). Sourced, never run.
# The caller sets `me` (its own name, for messages) before sourcing.
# shellcheck disable=SC2154 # me comes from the caller

die() {
  echo "$me: $*" >&2
  exit 1
}

usage_error() {
  echo "$me: $*" >&2
  exit 2
}

# A time bound for gh, for macOS, which has no `timeout` command. Sourced with the rest of lib/factory.sh.
# A hung gh call (a paginated read that never ends) would otherwise hold a foreman fire, and every
# fire behind it, for as long as the hang lasts.
#
# run_bounded <seconds> <command...>: run the command with stdin, stdout and stderr as they are;
# after <seconds> it is sent TERM and run_bounded returns 124 with a line on stderr. Any other exit
# status is the command's own. POSIX sh only: a background watcher, no `timeout`.
run_bounded() {
  rb_s=$1
  shift
  case $rb_s in
    '' | *[!0-9]*)
      "$@"
      return
      ;;
  esac
  # An asynchronous command's stdin is /dev/null (dash applies that after an explicit `<&0`), so the
  # caller's stdin goes through a spare fd, which the fork inherits, for a piped body to arrive. The
  # spare is the first of 9..5 the caller has not opened (sf-act uses 3 and 4), and only it is closed.
  # A closed stdin stays closed: `exec N<&0` on it would kill the script under dash.
  rb_fd=
  for rb_try in 9 8 7 6 5; do
    if ! (eval ": <&$rb_try") 2> /dev/null; then
      rb_fd=$rb_try
      break
    fi
  done
  if [ -n "$rb_fd" ] && (eval "exec $rb_fd<&0") 2> /dev/null; then
    eval "exec $rb_fd<&0"
    eval '"$@" <&'$rb_fd' '$rb_fd'<&- &'
    rb_pid=$!
    eval "exec $rb_fd<&-"
  else
    "$@" < /dev/null &
    rb_pid=$!
  fi
  # The watcher counts the bound in one-second sleeps, each its own background process, so TERM from
  # the caller (the command ended first) kills the sleep in progress and none outlives the call. It
  # also ends within a second if the caller itself is gone. Fired, it TERMs the command and exits 97,
  # which tells a timeout from a command that exits 143 on its own.
  rb_ppid=$$
  {
    rb_term=
    rb_sleep=
    rb_n=0
    trap 'rb_term=1; [ -z "$rb_sleep" ] || kill "$rb_sleep"' TERM
    while [ "$rb_n" -lt "$rb_s" ]; do
      sleep 1 &
      rb_sleep=$!
      [ -z "$rb_term" ] || kill "$rb_sleep"
      wait "$rb_sleep"
      if [ -n "$rb_term" ]; then
        # TERM interrupted the wait before the killed sleep was reaped: reap it, so none outlives the watcher.
        wait "$rb_sleep" > /dev/null 2>&1
        exit 0
      fi
      kill -0 "$rb_ppid" || exit 0
      rb_n=$((rb_n + 1))
    done
    kill "$rb_pid"
    exit 97
  } > /dev/null 2>&1 &
  rb_watch=$!
  rb_rc=0
  wait "$rb_pid" 2> /dev/null || rb_rc=$?
  kill "$rb_watch" > /dev/null 2>&1 || :
  rb_wrc=0
  wait "$rb_watch" > /dev/null 2>&1 || rb_wrc=$?
  if [ "$rb_rc" -eq 143 ] && [ "$rb_wrc" -eq 97 ]; then
    echo "timed out after ${rb_s}s: $*" >&2
    return 124
  fi
  return "$rb_rc"
}

# gh: the real gh, bounded by SF_GH_TIMEOUT seconds (default 120; 0 turns the bound off).
gh() {
  if [ "${SF_GH_TIMEOUT:-120}" = 0 ]; then
    command gh "$@"
  else
    run_bounded "${SF_GH_TIMEOUT:-120}" command gh "$@"
  fi
}

# On Windows git-bash jq ends every output line with CRLF. cr and nl serve the readers below;
# strip_cr <var> turns CRLF into LF in the variable (and drops one CR left at its end, where
# $(...) took the LF), with parameter expansion only: no fork. A CR that jq printed before a
# line end is indistinguishable from its CRLF, so it goes too; a CR elsewhere in a value stays.
cr=$(printf '\r')
nl='
'
strip_cr() {
  eval "_sc=\${$1}"
  while :; do
    case $_sc in
      *"$cr$nl"*) _sc=${_sc%%"$cr$nl"*}$nl${_sc#*"$cr$nl"} ;;
      *) break ;;
    esac
  done
  eval "$1=\${_sc%\"\$cr\"}"
}

# jq_lf <jq args>: jq with LF line ends, same output and exit status otherwise (one capture,
# no extra process). Reads the caller's stdin.
jq_lf() {
  if _jo=$(jq "$@" && printf x); then _jr=0; else _jr=$?; fi
  strip_cr _jo
  if [ "$_jr" = 0 ]; then _jo=${_jo%x}; fi
  printf '%s' "$_jo"
  return "$_jr"
}

need_jq() {
  command -v jq > /dev/null 2>&1 || usage_error "jq not found on PATH"
}

# resolve_repo [owner/repo]: print owner/repo, from the argument or the current directory's repo.
resolve_repo() {
  r=${1:-}
  if [ -z "$r" ]; then
    r=$(gh repo view --json nameWithOwner -q .nameWithOwner) || usage_error "repo not found for the current directory (gh repo view failed)"
  fi
  case "$r" in
    */*) printf '%s\n' "$r" ;;
    *) usage_error "repo [$r] is not owner/repo" ;;
  esac
}

# act_log <owner/repo>: the path of the file where sf-act leaves why it last failed (one line,
# replaced by each failure, removed by a clean run). FACTORY_ACT_LOG overrides.
act_log() {
  printf '%s\n' "${FACTORY_ACT_LOG:-/tmp/factory-act-$(id -u)-${1%%/*}-${1#*/}.log}"
}

# auto_ready_settings: CLAUDE.md text on stdin; print the lines that count as an attempt at the
# auto-ready opt-in (#159), CR stripped: lines starting like `factory-auto-ready` in any case,
# outside ``` or ~~~ fences and outside <!-- --> comments, single- or multi-line. sf-autoready
# reads the setting from these lines, and sf-ship holds a PR that changes them, so what counts is
# defined once.
# shellcheck disable=SC2016 # awk program, not shell
auto_ready_settings() {
  tr -d '\r' | awk '
    { line = $0; out = "" }
    !c && line ~ /^[[:space:]]*(```|~~~)/ { f = !f; next }
    f { next }
    {
      while (length(line) > 0) {
        if (c) {
          i = index(line, "-->")
          if (!i) { line = ""; break }
          line = substr(line, i + 3); c = 0
        } else {
          i = index(line, "<!--")
          if (!i) { out = out line; line = "" }
          else { out = out substr(line, 1, i - 1); line = substr(line, i + 4); c = 1 }
        }
      }
      print out
    }' | grep -Ei '^[[:space:]]*factory[-_ ]?auto[-_ ]?ready' || :
}

is_number() {
  case "${1:-}" in
    '' | *[!0-9]*) return 1 ;;
  esac
}

# Only a comment's final non-empty line is read as a marker: every factory comment ends with its
# marker, so a marker copied into the middle of a comment's text never counts.
# markers_since_ready <repo> <issue>: print a JSON array of the issue's factory marker objects
# (<!-- factory:{"kind":...} -->) from OWNER/MEMBER/COLLABORATOR comments made after the last
# `ready` label or `reopened` event, oldest first. sf-state reads markers the same way.
# A third argument `all` counts every comment, whenever it was made.
# Returns 1, printing nothing, when the timeline can't be read.
markers_since_ready() {
  tl=$(gh api "repos/$1/issues/$2/timeline" --paginate) || return 1
  printf '%s\n' "$tl" | jq -cs --arg all "${3:-}" '
    if length > 0 and all(.[]; type == "array") then add else error("no JSON array") end
    | (if $all == "all" then "" else ([.[] | select((.event == "labeled" and .label.name == "ready") or .event == "reopened") | .created_at] | max // "") end) as $since
    | [.[] | select(.event == "commented" and .created_at > $since
          and ((.author_association // "") as $a | ["OWNER", "MEMBER", "COLLABORATOR"] | index($a)))
        | (.body // "" | split("\n") | map(rtrimstr("\r") | select(test("\\S"))) | last // "")
        | scan("^<!-- factory:(\\{.*\\}) -->$") | .[0] | (try fromjson catch empty)]
  ' 2> /dev/null || return 1
}

# ask_body <owner/repo> <pr|""> <headline> <why a human> [action]: print the comment body for a
# human ask: the headline, why a human is needed, then four parts built only from GitHub data
# (PR files, risk label, station comments that name the head, head SHA), then one recommended
# action. Every gh read is best effort: a part whose data can't be read says so, it is never
# guessed. Used by sf-stop (every stop) and sf-ship (the merge ask). Never fails.
#
# The comment is public and posted under the owner's account, and the PR may come from a fork, so
# every string copied from GitHub is untrusted: file names and station lines are cut down to
# [A-Za-z0-9._/+=,:~ -] (anything else becomes ?), truncated, and shown in a code span; a fork PR
# shows a file count, no names. Whatever else is in the text, `<!--` never leaves this function, so
# markers_since_ready can never read a marker out of it. Callers append their own marker after it.
ask_body() {
  ab_h=$(defuse "$3")
  ab_w=$(defuse "$4")
  ask_body_text "$1" "$2" "$ab_h" "$ab_w" "${5:-}" | sed 's/<!--/\&lt;!--/g'
}

# defuse <text>: one line of untrusted text made inert in a comment: newlines become spaces, `<`
# becomes &lt; (no HTML, no `<!--`, no autolink), `@` becomes &#64; (no mention) and `[` becomes
# \[ (no Markdown link; `]` too). The text still reads the same when rendered.
defuse() {
  printf '%s' "$1" | tr '\n\r' '  ' | sed -e 's/</\&lt;/g' -e 's/@/\&#64;/g' -e 's/\[/\\[/g' -e 's/\]/\&#93;/g'
}

# ask_body_text: ask_body before the `<!--` guard.
# shellcheck disable=SC2016 # backticks in the printed text are Markdown, not command substitution
ask_body_text() {
  ab_repo=$1 ab_pr=$2 ab_headline=$3 ab_why=$4 ab_action=${5:-}
  ab_files='' ab_nfiles='' ab_fork=unknown ab_labels='' ab_head='' ab_seen='' ab_other=''
  if [ -n "$ab_pr" ]; then
    ab_json=$(gh pr view "$ab_pr" -R "$ab_repo" --json files,labels,headRefOid 2> /dev/null) || ab_json=
    if [ -n "$ab_json" ]; then
      ab_head=$(printf '%s\n' "$ab_json" | jq -r '.headRefOid // empty' 2> /dev/null | tr -cd 'A-Za-z0-9')
      ab_labels=$(printf '%s\n' "$ab_json" | jq -r '[.labels[]?.name] | join(",")' 2> /dev/null | tr -cd 'A-Za-z0-9:_.,-')
      ab_nfiles=$(printf '%s\n' "$ab_json" | jq -r '[.files[]?.path] | length' 2> /dev/null)
      ab_nfiles=${ab_nfiles%"$cr"}
      # Names are untrusted: sanitised and capped in jq so a newline in a name cannot split the output.
      ab_files=$(printf '%s\n' "$ab_json" | jq -r '[.files[]?.path
          | tostring | gsub("[^A-Za-z0-9._/+=,:~ -]"; "?") | gsub("(?i)factory:"; "factory_") | .[0:60] + (if length > 60 then "..." else "" end) | "`" + . + "`"]
        | if length == 0 then "" else (.[0:8] | join(", ")) + (if length > 8 then ", and \(length - 8) more" else "" end) end' 2> /dev/null)
      ab_files=${ab_files%"$cr"}
      ab_x=$(gh pr view "$ab_pr" -R "$ab_repo" --json isCrossRepository 2> /dev/null | jq -r '.isCrossRepository' 2> /dev/null)
      case ${ab_x%"$cr"} in
        false) ab_fork=no ;;
        true) ab_fork=yes ;;
      esac
    fi
    ab_cm=$(gh api "repos/$ab_repo/issues/$ab_pr/comments" --paginate 2> /dev/null) || ab_cm=
    if [ -n "$ab_cm" ] && [ -n "$ab_head" ]; then
      # Trusted comments with a Findings: line are the stations' reports; those naming the head saw it.
      ab_all=$(printf '%s\n' "$ab_cm" | jq -rs --arg h "$ab_head" '
        if all(.[]; type == "array") then add else empty end
        | [.[] | select((.author_association // "") as $a | ["OWNER", "MEMBER", "COLLABORATOR"] | index($a))
            | select((.body // "") | test("(^|\n)Findings:") or contains("Codex review not run: "))]
        | {at: [.[] | select(.body | contains($h)) | (.body | split("\n") | map(select(test("^(factory |Findings:|Codex review not run)"))) | map(gsub("[^A-Za-z0-9._/+=,:~ -]"; "?") | gsub("(?i)factory:"; "factory_") | .[0:140]) | join(" / ") | "`" + . + "`")],
           n: length}
        | (.at[] | "S:" + .), (if (.at | length) == 0 and .n > 0 then "O:" else empty end)' 2> /dev/null) || ab_all=
      strip_cr ab_all
      ab_seen=$(printf '%s\n' "$ab_all" | sed -n 's/^S://p')
      ab_other=$(printf '%s\n' "$ab_all" | sed -n '/^O:/p')
    fi
  fi

  printf '%s\n\n' "$ab_headline"
  printf '**Why a human is needed:** %s' "$ab_why"
  if [ -n "$ab_other" ]; then
    printf ' A fix landed after the last review, so no station has seen this head.'
  fi
  printf '\n\n'
  if [ -z "$ab_pr" ]; then
    printf '**What this changes:** unknown: there is no PR yet.\n'
  elif [ "$ab_fork" != no ] && [ -n "$ab_nfiles" ]; then
    if [ "$ab_fork" = yes ]; then ab_from='is from a fork'; else ab_from='is not confirmed to be from this repo'; fi
    printf '**What this changes:** PR #%s %s and changes %s files; read them with `gh pr diff %s -R %s`. The factory never pushes to a fork branch, so a human must make any change to it. Whether anything runs it yet is not known to the factory.\n' "$ab_pr" "$ab_from" "$ab_nfiles" "$ab_pr" "$ab_repo"
  elif [ -n "$ab_files" ]; then
    printf '**What this changes:** PR #%s touches: %s. Whether anything runs it yet is not known to the factory.\n' "$ab_pr" "$ab_files"
  else
    printf '**What this changes:** PR #%s files not read from GitHub.\n' "$ab_pr"
  fi
  case ",$ab_labels," in
    *,risk:high,*) printf '**Why it is risky:** labelled risk:high (skills, gate scripts or automation setup, per .github/gantry-risky-paths). The factory records the tier, not which line is risky: open the files above.\n' ;;
    *,risk:*) printf '**Why it is risky:** labelled %s. The factory records the tier, not which line is risky.\n' "$(printf '%s\n' "$ab_labels" | tr ',' '\n' | grep '^risk:' | head -n 1)" ;;
    *) printf '**Why it is risky:** unknown: no risk label read%s.\n' "${ab_pr:+ on PR #$ab_pr}" ;;
  esac
  if [ -z "$ab_head" ]; then
    printf '**Already checked:** unknown: no PR head SHA read.\n'
  elif [ -n "$ab_seen" ]; then
    printf '**Already checked** (head %s): %s\n' "$ab_head" "$(printf '%s\n' "$ab_seen" | paste -sd ';' - | sed 's/;/; /g')"
  else
    printf '**Already checked** (head %s): no station comment names this head.\n' "$ab_head"
  fi
  if [ -n "$ab_pr" ]; then
    printf '**Check it yourself:**\n'
    printf -- '- `gh pr diff %s -R %s`: the diff reads as the files above say.\n' "$ab_pr" "$ab_repo"
    printf -- '- `gh pr checks %s -R %s`: every check passes.\n' "$ab_pr" "$ab_repo"
    printf -- '- `gh pr view %s -R %s --json headRefOid -q .headRefOid`: prints the head above; a different SHA means the head moved.\n' "$ab_pr" "$ab_repo"
  else
    printf '**Check it yourself:** `gh issue view` the issue and its Run'"'"'s comments; there is no PR to diff yet.\n'
  fi
  if [ -z "$ab_action" ]; then
    if [ -n "$ab_other" ]; then
      ab_action="Label the issue ready again so review and verify rerun on this head, rather than merging unseen."
    else
      ab_action="Read the reason, fix or re-scope the issue, then label it ready again."
    fi
  fi
  printf '\n**Recommended:** %s\n' "$ab_action"
}
