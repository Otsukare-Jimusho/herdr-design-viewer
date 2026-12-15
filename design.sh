#!/usr/bin/env bash
# design-viewer for macOS / Linux: a port of design.ps1 + start-design.ps1 + worktree.ps1.
#
#   design.sh pick      interactive popup: pick a project (recent list / path) and a mode
#                       (edit in place / new design branch), or finish the running session.
#   design.sh           toggle: running -> stop, stopped -> start (project from current folder)
#   design.sh start|stop|status|switch|sync [--mode direct|branch] [--finish keep|commit|merge|discard]
#                                            [--project DIR] [--label NAME]
#
# Needs: bash 3.2+, git, jq, node, herdr. Written for the stock macOS bash (no bash 4 features).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SCRIPT_PATH="$SCRIPT_DIR/$(basename "${BASH_SOURCE[0]}")"

ACTION=toggle
LABEL=design
PROJECT=''
MODE=direct
FINISH=keep
case "${1:-}" in
    pick|toggle|start|stop|status|switch|sync) ACTION="$1"; shift ;;
esac
while [ $# -gt 0 ]; do
    case "$1" in
        --label|-Label) LABEL="$2"; shift 2 ;;
        --project|-Project) PROJECT="$2"; shift 2 ;;
        --mode|-Mode) MODE="$2"; shift 2 ;;
        --finish|-Finish) FINISH="$2"; shift 2 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done
case "$MODE" in direct|branch) ;; *) echo "bad --mode: $MODE" >&2; exit 2 ;; esac
case "$FINISH" in keep|commit|merge|discard) ;; *) echo "bad --finish: $FINISH" >&2; exit 2 ;; esac

HERDR="${HERDR_BIN_PATH:-herdr}"
# The viewer port. 7000 is the Windows default, but on macOS AirPlay Receiver listens there,
# so start_workspace takes the first free port from DESIGN_VIEWER_PORT (default 7000) up.
VIEWER_PORT="${DESIGN_VIEWER_PORT:-7000}"
LOG="${TMPDIR:-/tmp}"; LOG="${LOG%/}/design-viewer.log"
# Stable path for the Vite/Next integration (survives plugin updates), the recent list
# and the session. The Windows build uses %LOCALAPPDATA%\design-viewer.
STATE_DIR="${DESIGN_VIEWER_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/design-viewer}"
RECENT_FILE="$STATE_DIR/recent.txt"
SESSION_FILE="$STATE_DIR/session.json"
CHROME_PROFILE="$STATE_DIR/chrome-profile"   # name contains "design-viewer": used to find the window

if [ -t 1 ]; then C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_OFF=$'\033[0m'; else C_GREEN=''; C_YELLOW=''; C_OFF=''; fi

log() { printf '[%s] %s\n' "$(date +%Y-%m-%dT%H:%M:%S)" "$*" >> "$LOG"; }

note() {  # title body
    "$HERDR" notification show "$1" --body "$2" --position bottom-right --sound none >/dev/null 2>&1
    echo "$1 - $2"
    log "$1 - $2"
}

sync_lib() {
    local lib="$STATE_DIR/lib" f
    mkdir -p "$lib"
    for f in source-tags-babel.cjs next-plugin.cjs next-source-tags-loader.cjs vite-plugin-source-tags.mjs; do
        cmp -s "$SCRIPT_DIR/$f" "$lib/$f" || cp -f "$SCRIPT_DIR/$f" "$lib/$f"
    done
}

# ---------------- state ----------------
RECENT=()
load_recent() {
    RECENT=()
    [ -f "$RECENT_FILE" ] || return 0
    local line
    while IFS= read -r line || [ -n "$line" ]; do
        [ -n "$line" ] && [ -f "$line/package.json" ] && RECENT+=("$line")
    done < "$RECENT_FILE"
}

add_recent() {
    load_recent
    mkdir -p "$STATE_DIR"
    {
        echo "$1"
        local r n=1
        for r in "${RECENT[@]+"${RECENT[@]}"}"; do
            [ "$r" = "$1" ] && continue
            [ $n -ge 9 ] && break
            echo "$r"; n=$((n + 1))
        done
    } > "$RECENT_FILE.tmp" && mv -f "$RECENT_FILE.tmp" "$RECENT_FILE"
}

has_session() { [ -s "$SESSION_FILE" ]; }
sget() { [ -s "$SESSION_FILE" ] && jq -r "$1 // empty" "$SESSION_FILE" 2>/dev/null; }   # sget .field
clear_session() { rm -f "$SESSION_FILE"; }
write_session() { mkdir -p "$STATE_DIR"; printf '%s\n' "$1" > "$SESSION_FILE"; }
mark_stopped() { local j; j="$(jq '.stopped = true' "$SESSION_FILE")" && write_session "$j"; }

# ---------------- herdr ----------------
running_project() { "$HERDR" agent get "$LABEL" 2>/dev/null | jq -r '.result.agent.cwd // empty' 2>/dev/null; }

design_workspaces() {  # prints workspace ids
    "$HERDR" workspace list 2>/dev/null |
        jq -r --arg l "$LABEL" '.result.workspaces[]? | select(.label == $l) | .workspace_id' 2>/dev/null
}

is_running() { [ -n "$(design_workspaces)" ]; }

start_folder() {
    if [ -n "${HERDR_PANE_ID:-}" ]; then pwd -P; return; fi
    local cwd
    cwd="$("$HERDR" pane current 2>/dev/null | jq -r '.result.pane.cwd // empty' 2>/dev/null)"
    if [ -n "$cwd" ] && [ -d "$cwd" ]; then echo "$cwd"; else pwd -P; fi
}

find_project_root() {  # dir -> nearest folder with package.json (physical path)
    local dir
    dir="$(cd "$1" 2>/dev/null && pwd -P)" || return 1
    while [ -n "$dir" ]; do
        [ -f "$dir/package.json" ] && { echo "$dir"; return 0; }
        [ "$dir" = / ] && break
        dir="$(dirname "$dir")"
    done
    return 1
}

# ---------------- git / design branch ----------------
git_top() { git -C "$1" rev-parse --show-toplevel 2>/dev/null; }

add_design_exclude() {  # keep .design-notes/ out of git for every worktree of the repo
    local common exclude
    common="$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || return 0
    [ -n "$common" ] || return 0
    exclude="$common/info/exclude"
    mkdir -p "$(dirname "$exclude")"
    grep -qxF '.design-notes/' "$exclude" 2>/dev/null || echo '.design-notes/' >> "$exclude"
}

# Creates a worktree + design/<MMdd-HHmm> branch beside the repo; prints the session JSON.
new_design_worktree() {
    local project="$1" top sub base stamp branch wt wt_project dst f name rel_path
    local hidden=()
    top="$(git_top "$project")"
    [ -n "$top" ] || { echo "Not a git repository, so branch mode is unavailable: $project" >&2; return 1; }
    case "$project/" in
        "$top/"*) sub="${project#"$top"}"; sub="${sub#/}" ;;
        *) echo "The project is outside its repository: $project" >&2; return 1 ;;
    esac
    base="$(git -C "$top" branch --show-current)"
    stamp="$(date +%m%d-%H%M)"
    branch="design/$stamp"
    wt="$(dirname "$top")/$(basename "$top").design/$stamp"
    local err
    err="$(git -C "$top" worktree add -b "$branch" "$wt" HEAD 2>&1)" || { echo "Could not create the worktree: $err" >&2; return 1; }
    if [ -n "$sub" ]; then wt_project="$wt/$sub"; else wt_project="$wt"; fi

    # node_modules is not linked from the original: install_design_deps installs it.

    # .env files (gitignored, so not in the worktree): private copies.
    for f in "$project"/.env*; do
        [ -f "$f" ] || continue
        [ -e "$wt_project/$(basename "$f")" ] || cp "$f" "$wt_project/"
    done

    # design-viewer wiring that only exists as an uncommitted change: copy it over and
    # hide it from git in the worktree so it never lands in a design commit.
    for f in "$project"/vite.config.* "$project"/next.config.*; do
        [ -f "$f" ] || continue
        grep -q 'design-viewer' "$f" || continue
        name="$(basename "$f")"
        dst="$wt_project/$name"
        if ! { [ -f "$dst" ] && grep -q 'design-viewer' "$dst"; }; then
            cp -f "$f" "$dst"
            if [ -n "$sub" ]; then rel_path="$sub/$name"; else rel_path="$name"; fi
            git -C "$wt" update-index --skip-worktree -- "$rel_path" >/dev/null 2>&1
            hidden+=("$rel_path")
        fi
    done

    add_design_exclude "$top"
    jq -n --arg original "$project" --arg top "$top" --arg base "$base" --arg worktree "$wt" \
        --arg project "$wt_project" --arg branch "$branch" \
        --argjson hidden "$(printf '%s\n' "${hidden[@]+"${hidden[@]}"}" | jq -R . | jq -s 'map(select(. != ""))')" \
        '{mode: "branch", original: $original, top: $top, base: $base, worktree: $worktree,
          project: $project, branch: $branch, hidden: $hidden}'
}

# Dependencies, like Orca: every worktree runs a setup command and gets a real node_modules
# of its own. A link to the original's breaks tools that refuse files outside the project
# (Turbopack: "Could not find the Next.js package"), so none is made.
# The command is per repository: git config design-viewer.setup "<command>" (run at the
# worktree root). Otherwise it follows the lockfile nearest to the project.
find_design_setup() {  # sets SETUP_CMD, SETUP_DIR from the session
    local wt dir
    wt="$(sget .worktree)"; dir="$(sget .project)"
    SETUP_CMD="$(git -C "$(sget .top)" config --get design-viewer.setup 2>/dev/null)"
    if [ -n "$SETUP_CMD" ]; then SETUP_DIR="$wt"; return 0; fi
    while :; do
        if [ -f "$dir/pnpm-lock.yaml" ]; then SETUP_CMD='pnpm install --frozen-lockfile'
        elif [ -f "$dir/bun.lock" ] || [ -f "$dir/bun.lockb" ]; then SETUP_CMD='bun install --frozen-lockfile'
        elif [ -f "$dir/yarn.lock" ]; then SETUP_CMD='yarn install'
        elif [ -f "$dir/package-lock.json" ]; then SETUP_CMD='npm ci'
        fi
        if [ -n "$SETUP_CMD" ]; then SETUP_DIR="$dir"; return 0; fi
        case "$dir" in "$wt"/*) dir="$(dirname "$dir")" ;; *) break ;; esac
    done
    # No lockfile: install without writing one, so it never shows up as a design change.
    SETUP_CMD='npm install --no-package-lock'; SETUP_DIR="$(sget .project)"
}

# Runs the setup command in the new worktree, its output shown in the popup.
# On failure sets SETUP_ERR and returns 1.
install_design_deps() {
    find_design_setup
    echo "  Installing dependencies: $SETUP_CMD  ($SETUP_DIR)"
    log "setup: $SETUP_CMD in $SETUP_DIR"
    (cd "$SETUP_DIR" && eval "$SETUP_CMD") && return 0
    SETUP_ERR="Setup failed ($SETUP_CMD) in $SETUP_DIR. Set your own command with: git config design-viewer.setup \"<command>\""
    return 1
}

design_change_count() { git -C "$(sget .worktree)" status --porcelain 2>/dev/null | grep -c .; }

# Commits everything in the worktree. Returns 0 if a commit was made, 1 if nothing to commit, 2 on error.
save_design_commit() {
    local wt project h titles subject body count err
    wt="$(sget .worktree)"; project="$(sget .project)"
    [ "$(design_change_count)" -gt 0 ] || return 1
    git -C "$wt" add -A >/dev/null 2>&1
    while IFS= read -r h; do
        [ -n "$h" ] && git -C "$wt" reset -q -- "$h" >/dev/null 2>&1
    done < <(jq -r '.hidden[]?' "$SESSION_FILE")
    git -C "$wt" diff --cached --quiet && return 1

    titles=''
    if [ -d "$project/.design-notes" ]; then
        titles="$(find "$project/.design-notes" -maxdepth 1 -name '*.md' -type f 2>/dev/null | sort |
            while IFS= read -r f; do sed -n -E 's/^## [0-9]+\. (.+)$/\1/p' "$f"; done |
            sed -E 's/[[:space:]]+$//')"
    fi
    if [ -n "$titles" ]; then
        count="$(printf '%s\n' "$titles" | grep -c .)"
        subject="design: $(printf '%s\n' "$titles" | head -n 1)"
        [ "$count" -gt 1 ] && subject="$subject (+$((count - 1)) more)"
        body="$(printf '%s\n' "$titles" | sed 's/^/- /')"
        err="$(git -C "$wt" commit -m "$subject" -m "$body" 2>&1)" || { echo "Commit failed: $err" >&2; return 2; }
    else
        err="$(git -C "$wt" commit -m "design: $(sget .branch)" 2>&1)" || { echo "Commit failed: $err" >&2; return 2; }
    fi
    return 0
}

# Merges the design branch into whatever is checked out in the original repo.
# Prints merged / nothing; returns non-zero with a message on stderr on failure.
merge_design_branch() {
    local top branch ahead changed dirty clash err
    top="$(sget .top)"; branch="$(sget .branch)"
    ahead="$(git -C "$top" rev-list --count "HEAD..$branch" 2>/dev/null)"
    if [ -z "$ahead" ] || [ "$ahead" -eq 0 ]; then echo nothing; return 0; fi
    changed="$(git -C "$top" diff --name-only "HEAD...$branch")"
    dirty="$(git -C "$top" status --porcelain | cut -c4- | sed -E 's/^.* -> //; s/^"//; s/"$//')"
    clash="$(comm -12 <(printf '%s\n' "$changed" | sort -u) <(printf '%s\n' "$dirty" | sort -u) | grep . | paste -sd ',' - | sed 's/,/, /g')"
    if [ -n "$clash" ]; then
        echo "Not merged: $clash also has uncommitted changes in $top. Commit or discard them there, then press prefix+d and choose m again. Your design work is committed on $branch." >&2
        return 1
    fi
    if err="$(git -C "$top" merge --no-ff --no-edit "$branch" 2>&1)"; then echo merged; return 0; fi
    git -C "$top" merge --abort >/dev/null 2>&1
    echo "Merge failed (rolled back): $err" >&2
    return 1
}

# Removes the worktree (its node_modules with it) and, with "delete", the branch. Worktrees made
# by versions before 0.5 may have a node_modules symlink: that is removed first (never the
# original folder). Request notes are kept in the original project's .design-notes/<stamp>.
remove_design_worktree() {
    local top wt project original branch notes keep j parent i err=''
    top="$(sget .top)"; wt="$(sget .worktree)"; project="$(sget .project)"
    original="$(sget .original)"; branch="$(sget .branch)"
    notes="$project/.design-notes"
    if [ -d "$notes" ] && [ -n "$(ls -A "$notes" 2>/dev/null)" ]; then
        keep="$original/.design-notes/${branch##*/}"
        mkdir -p "$keep" && cp -R "$notes"/. "$keep"/
    fi
    while IFS= read -r j; do
        [ -n "$j" ] && [ -L "$j" ] && rm -f "$j"
    done < <(jq -r '.junctions[]?' "$SESSION_FILE")
    for i in 1 2 3 4 5; do
        err="$(git -C "$top" worktree remove --force "$wt" 2>&1)" && break
        [ -e "$wt" ] || break
        # git may delete the files yet not the folder; it then no longer knows the worktree,
        # so a retry would fail. Finish the folder here instead.
        if ! git -C "$top" worktree list --porcelain | grep -qxF "worktree $wt"; then rm -rf "$wt"; break; fi
        sleep 2   # dev server / editor may still hold files
    done
    if [ -e "$wt" ]; then echo "Could not remove the worktree: $err" >&2; return 1; fi
    git -C "$top" worktree prune >/dev/null 2>&1
    [ "$1" = delete ] && git -C "$top" branch -D "$branch" >/dev/null 2>&1
    parent="$(dirname "$wt")"
    [ -d "$parent" ] && [ -z "$(ls -A "$parent")" ] && rmdir "$parent"
    return 0
}

# ---------------- viewer window ----------------
find_chrome() {
    local c
    for c in "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" \
             "$HOME/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" \
             "$(command -v google-chrome 2>/dev/null)" "$(command -v chromium 2>/dev/null)"; do
        [ -n "$c" ] && [ -x "$c" ] && { echo "$c"; return 0; }
    done
    return 1
}

open_viewer() {
    local url="$1" chrome
    local app
    # macOS: let LaunchServices start Chrome, so it is not a process left behind by this script.
    for app in "/Applications/Google Chrome.app" "$HOME/Applications/Google Chrome.app"; do
        [ "$(uname -s)" = Darwin ] && [ -d "$app" ] || continue
        mkdir -p "$CHROME_PROFILE"
        open -na "$app" --args "--app=$url" "--user-data-dir=$CHROME_PROFILE" --window-size=1280,900 \
            --no-first-run --no-default-browser-check
        return
    done
    if chrome="$(find_chrome)"; then
        mkdir -p "$CHROME_PROFILE"
        nohup "$chrome" "--app=$url" "--user-data-dir=$CHROME_PROFILE" --window-size=1280,900 \
            --no-first-run --no-default-browser-check >/dev/null 2>&1 &
        disown 2>/dev/null
    elif command -v open >/dev/null; then open "$url"
    else xdg-open "$url" >/dev/null 2>&1 &
    fi
}

close_viewer() { pkill -f -- "--user-data-dir=$CHROME_PROFILE" 2>/dev/null; }

# Every process started under the given workspaces' panes (shells and their descendants: npm,
# next / vite, the bridge), one "pid<TAB>start time" per line, so a reused PID is never taken
# for one of them. This script and its parents are left out.
workspace_processes() {  # workspace ids...
    local id pane shells='' table
    for id in "$@"; do
        for pane in $("$HERDR" pane list --workspace "$id" 2>/dev/null | jq -r '.result.panes[]?.pane_id' 2>/dev/null); do
            shells="$shells $("$HERDR" pane process-info --pane "$pane" 2>/dev/null | jq -r '.result.process_info.shell_pid // empty' 2>/dev/null)"
        done
    done
    [ -n "${shells// /}" ] || return 0
    table="$(ps -A -o pid= -o ppid= 2>/dev/null)" || return 0
    awk -v roots="$shells" -v self="$$" -v parent="$PPID" '
        { kids[$2] = kids[$2] " " $1 }
        END {
            n = split(roots, todo, " ")
            for (i = 1; i <= n; i++) {
                p = todo[i]
                if (p == "" || (p in seen)) continue
                seen[p] = 1
                if (p != self && p != parent) print p
                m = split(kids[p], c, " ")
                for (j = 1; j <= m; j++) todo[++n] = c[j]
            }
        }' <<<"$table" |
    while read -r pid; do
        printf '%s\t%s\n' "$pid" "$(ps -o lstart= -p "$pid" 2>/dev/null)"
    done
}

# Closing a pane hangs up its shell, but a dev server or bridge that left the shell's process
# group can outlive it and keep its port. Stop whichever recorded processes are still the same
# process: wait a moment, then TERM, then KILL.
stop_leftovers() {  # output of workspace_processes
    [ -n "$1" ] || return 0
    local i pid started left
    for i in 1 2 3 4 5 6 7 8 9 10; do
        left=''
        while IFS="$(printf '\t')" read -r pid started; do
            [ -n "$pid" ] && [ -n "$started" ] || continue
            [ "$(ps -o lstart= -p "$pid" 2>/dev/null)" = "$started" ] && left="$left $pid"
        done <<<"$1"
        [ -n "$left" ] || return 0
        if [ $i -eq 4 ]; then log "stopping leftover process(es):$left"; kill $left 2>/dev/null; fi
        if [ $i -eq 8 ]; then kill -9 $left 2>/dev/null; fi
        sleep 0.5
    done
}

port_busy() {
    if command -v lsof >/dev/null; then lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1
    else (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; fi
}

viewer_url() { echo "http://localhost:$(sget .port | grep . || echo "$VIEWER_PORT")/"; }

# Claude Code asks before working in a folder it has not seen (always so for a new design
# worktree). That is the user's call, so point them at the pane instead of answering it.
watch_trust_prompt() {  # pane
    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do
        if "$HERDR" pane read "$1" --source visible 2>/dev/null | grep -qi 'trust this folder'; then
            note 'Design viewer: Claude needs your OK' "Claude asks to trust this project folder. Answer it in the design workspace's agent pane ($1)."
            return
        fi
        "$HERDR" agent get "$LABEL" 2>/dev/null | grep -q '"idle"' && return
        sleep 1
    done
}

# ---------------- workspace (port of start-design.ps1) ----------------
start_workspace() {  # project
    local project="$1" bridge="$SCRIPT_DIR/bridge.mjs" ws dev_pane agent_pane bridge_pane dev_port out role ws_id
    local url_re='https?://(localhost|127\.0\.0\.1):[0-9]+'
    "$HERDR" workspace list >/dev/null 2>&1 || { echo 'Cannot reach the herdr server. Start herdr first.'; return 1; }
    if "$HERDR" agent get "$LABEL" >/dev/null 2>&1; then
        echo "An agent named '$LABEL' already exists."; return 1
    fi

    while port_busy "$VIEWER_PORT"; do VIEWER_PORT=$((VIEWER_PORT + 1)); done
    write_session "$(jq --argjson p "$VIEWER_PORT" '.port = $p' "$SESSION_FILE")"

    # 1. Workspace; its first pane runs the dev server with DESIGN_VIEWER=1.
    ws="$("$HERDR" workspace create --cwd "$project" --label "$LABEL" --env DESIGN_VIEWER=1 --no-focus)" || { echo 'workspace create failed'; return 1; }
    ws_id="$(jq -r '.result.workspace.workspace_id' <<<"$ws")"
    dev_pane="$(jq -r '.result.root_pane.pane_id' <<<"$ws")"
    "$HERDR" pane run "$dev_pane" "export DESIGN_VIEWER=1; npm run dev" >/dev/null || { echo 'pane run (dev) failed'; return 1; }

    # 2. Agent pane on the right.
    agent_pane="$("$HERDR" pane split "$dev_pane" --direction right --ratio 0.55 --cwd "$project" --no-focus | jq -r '.result.pane.pane_id')"
    role='You are the design agent. You only receive requests from the design viewer as .design-notes markdown files. '
    role+='Each request gives the absolute path of its notes file: open that path directly with Read and never search for it. '
    role+='Each item names a source file:line:col, the element, its computed styles and the requested change. '
    role+='Change only presentation code (markup, classes, styles) unless a request clearly needs more. '
    role+='Make every file change with the Edit or Write tool, never with shell commands (cat, sed, echo, heredocs): shell commands may stop and wait for the user. '
    role+='The dev server is already running with hot reload, so never start or restart it. Reply with a one or two line summary.'
    # A fresh pane's shell may still be loading (zsh + nvm takes a moment): herdr then answers
    # agent_pane_busy, so retry for a while before giving up.
    local try res
    for try in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        res="$("$HERDR" agent start "$LABEL" --kind claude --pane "$agent_pane" --timeout 60000 -- \
            --permission-mode auto --append-system-prompt "$role" 2>&1)" && break
        grep -q agent_pane_busy <<<"$res" || break
        sleep 1
    done
    grep -q '"error"' <<<"$res" && { echo "$res"; echo "warning: could not confirm the agent started. Check pane $agent_pane."; }
    watch_trust_prompt "$agent_pane"

    # 3. Wait for the dev server and learn its port from the URL it prints.
    "$HERDR" pane wait-output "$dev_pane" --regex 'https?://(?:localhost|127\.0\.0\.1):(\d+)' --timeout 90000 >/dev/null
    out="$("$HERDR" pane read "$dev_pane" --source recent-unwrapped --lines 200 2>/dev/null)"
    dev_port="$(grep -oE "$url_re" <<<"$out" | head -n 1 | sed -E 's/.*:([0-9]+)$/\1/')"
    [ -n "$dev_port" ] || { echo "Could not find the dev server URL. Check pane $dev_pane."; return 1; }

    # 4. Bridge pane under the dev server.
    bridge_pane="$("$HERDR" pane split "$dev_pane" --direction down --cwd "$project" --no-focus | jq -r '.result.pane.pane_id')"
    "$HERDR" pane run "$bridge_pane" "node $(printf '%q' "$bridge") --project $(printf '%q' "$project") --target http://localhost:$dev_port --port $VIEWER_PORT --agent $(printf '%q' "$LABEL")" >/dev/null
    "$HERDR" pane wait-output "$bridge_pane" --match "agent: $LABEL" --timeout 15000 >/dev/null

    # 5. Open the viewer.
    open_viewer "$(viewer_url)"
    echo "workspace : $ws_id ($LABEL)"
    echo "dev       : $dev_pane (port $dev_port)   agent: $agent_pane   bridge: $bridge_pane"
    echo "viewer    : $(viewer_url)"
}

# ---------------- start / stop ----------------
stop_design() {  # finish
    local how="$1" ids n=0 id mode branch msg into r err procs
    ids="$(design_workspaces)"
    procs="$(workspace_processes $ids)"
    for id in $ids; do "$HERDR" workspace close "$id" >/dev/null 2>&1; n=$((n + 1)); done
    close_viewer
    stop_leftovers "$procs"
    mode="$(sget .mode)"
    if [ "$mode" != branch ]; then
        clear_session
        note 'Design viewer stopped' "closed $n workspace(s) and the viewer window"
        return
    fi
    branch="$(sget .branch)"
    sleep 2  # let the dev server release files before touching the worktree
    case "$how" in
        keep)
            note 'Design viewer stopped' "kept branch $branch · $(sget .worktree)" ;;
        commit)
            save_design_commit 2>"$STATE_DIR/err"; r=$?
            if [ $r -eq 2 ]; then err="$(cat "$STATE_DIR/err")"; mark_stopped; note 'Design viewer: finish failed' "$err"; return 1; fi
            if [ $r -eq 0 ]; then msg="committed to $branch · worktree kept"; else msg="no changes · kept $branch"; fi
            note 'Design viewer stopped' "$msg" ;;
        merge)
            save_design_commit 2>"$STATE_DIR/err"
            if [ $? -eq 2 ]; then err="$(cat "$STATE_DIR/err")"; mark_stopped; note 'Design viewer: finish failed' "$err"; return 1; fi
            if ! r="$(merge_design_branch 2>"$STATE_DIR/err")"; then
                err="$(cat "$STATE_DIR/err")"; mark_stopped; note 'Design viewer: finish failed' "$err"; return 1
            fi
            if ! remove_design_worktree delete 2>"$STATE_DIR/err"; then
                err="$(cat "$STATE_DIR/err")"; mark_stopped; note 'Design viewer: finish failed' "$err"; return 1
            fi
            if [ "$r" = merged ]; then
                into="$(git -C "$(sget .top)" branch --show-current)"
                note 'Design viewer: merged' "$branch → $into · worktree and branch removed"
            else
                note 'Design viewer stopped' 'nothing to merge; branch removed'
            fi
            clear_session; return ;;
        discard)
            if ! remove_design_worktree delete 2>"$STATE_DIR/err"; then
                err="$(cat "$STATE_DIR/err")"; mark_stopped; note 'Design viewer: finish failed' "$err"; return 1
            fi
            note 'Design viewer: discarded' "deleted $branch and its worktree"
            clear_session; return ;;
    esac
    # A kept branch stays on offer: the next prefix+d can still merge or discard it.
    mark_stopped
}

start_design() {
    sync_lib
    local from root name session where
    if [ -n "$PROJECT" ]; then from="$PROJECT"; else from="$(start_folder)"; fi
    if ! root="$(find_project_root "$from")"; then
        note 'Design viewer not started' "no project with a package.json found from: $from"; return 1
    fi
    name="$(basename "$root")"
    if [ "$MODE" = branch ]; then
        note "Design viewer: $name" 'creating a design branch (worktree)'
        if ! session="$(new_design_worktree "$root" 2>"$STATE_DIR/err")"; then
            note 'Design viewer failed to start' "$(cat "$STATE_DIR/err")"; return 1
        fi
        where="branch $(jq -r .branch <<<"$session")"
        write_session "$session"
        note "Design viewer: $name" "installing dependencies in ${where#branch }"
        if ! install_design_deps; then
            # Nothing was done in it yet: take the half-made worktree and branch away again.
            remove_design_worktree delete >>"$LOG" 2>&1
            clear_session
            note 'Design viewer failed to start' "$SETUP_ERR"; return 1
        fi
    else
        add_design_exclude "$root"
        session="$(jq -n --arg r "$root" '{mode: "direct", original: $r, project: $r}')"
        where='editing in place'
    fi
    write_session "$session"
    note "Design viewer starting: $name" "$where · dev server · agent · bridge"
    log "project: $(sget .project) ($where)"
    start_workspace "$(sget .project)" >> "$LOG" 2>&1
    if is_running; then
        add_recent "$root"
        note "Design viewer ready: $name" "$where · $(viewer_url) · Option+D for pick mode"
    else
        note 'Design viewer failed to start' "log: $LOG"; return 1
    fi
}

# ---------------- popup ----------------
# Run the chosen action right here in the popup, which closes when it is done. herdr's plugin
# rules say a plugin must stop its detached processes before its command or pane exits, so the
# job is not handed to a background process. Closing the popup early cancels the job.
run_job() {  # action project mode finish
    local a=("$1" --label "$LABEL" --mode "${3:-direct}" --finish "${4:-keep}") r
    [ -n "$2" ] && a+=(--project "$2")
    echo '  (this popup closes when it is done; closing it early cancels)'
    echo
    bash "$SCRIPT_PATH" "${a[@]}"; r=$?
    echo
    if [ $r -eq 0 ]; then sleep 1.5; else printf '  Press Enter to close. '; IFS= read -r _; fi
    return $r
}

# Sets REPLY_PROJECT to a project root, '' for Enter, '!x' for an allowed letter. Returns 1 to cancel.
read_project() {  # prompt letters
    local prompt="$1" letters="$2" in i root lower
    while true; do
        printf '%s' "$prompt"
        IFS= read -r in || return 1
        in="$(printf '%s' "$in" | sed -E "s/^[[:space:]]+//; s/[[:space:]]+\$//; s/^[\"']//; s/[\"']\$//")"
        if [ -z "$in" ]; then REPLY_PROJECT=''; return 0; fi
        case "$in" in q|Q) return 1 ;; esac
        lower="$(printf '%s' "$in" | tr 'A-Z' 'a-z')"
        if [ -n "$letters" ] && [ ${#in} -eq 1 ] && [[ "$letters" == *"$lower"* ]]; then REPLY_PROJECT="!$lower"; return 0; fi
        if [[ "$in" =~ ^[0-9]+$ ]]; then
            i=$((in - 1))
            if [ $i -ge 0 ] && [ $i -lt ${#RECENT[@]} ]; then REPLY_PROJECT="${RECENT[$i]}"; return 0; fi
            echo '  That number is not in the list.'; continue
        fi
        case "$in" in "~"*) in="$HOME${in#\~}" ;; esac
        [ -e "$in" ] || { echo "  No such path: $in"; continue; }
        if root="$(find_project_root "$in")"; then REPLY_PROJECT="$root"; return 0; fi
        echo "  No project with a package.json found from: $in"
    done
}

read_mode() {  # root -> sets REPLY_MODE; returns 1 to cancel
    local in
    if [ -z "$(git_top "$1")" ]; then
        echo '  (not a git repository: starting in edit-in-place mode)'; REPLY_MODE=direct; return 0
    fi
    while true; do
        printf '  Mode · Enter = edit in place (current branch) · b = new design branch · q = cancel > '
        IFS= read -r in || return 1
        case "$(printf '%s' "$in" | tr -d '[:space:]' | tr 'A-Z' 'a-z')" in
            '') REPLY_MODE=direct; return 0 ;;
            b) REPLY_MODE=branch; return 0 ;;
            q) return 1 ;;
        esac
    done
}

invoke_pick() {
    local current='' mode i finish default='' from hint a n wt
    load_recent
    if is_running; then
        current="$(sget .project)"; [ -n "$current" ] || current="$(running_project)"
        [ -n "$current" ] || current='(unknown project)'
        # The numbers switch projects, so leave out the one that is already running.
        local kept=() r orig
        orig="$(sget .original)"
        for r in "${RECENT[@]+"${RECENT[@]}"}"; do
            if [ "${r%/}" = "${current%/}" ]; then continue; fi
            if [ -n "$orig" ] && [ "${r%/}" = "${orig%/}" ]; then continue; fi
            kept+=("$r")
        done
        RECENT=("${kept[@]+"${kept[@]}"}")
    fi
    mode="$(sget .mode)"

    echo; echo '  🎯 Design viewer'; echo
    if [ -n "$current" ]; then
        echo "  ${C_GREEN}Running: $current${C_OFF}"
        if [ "$mode" = branch ]; then
            echo "  ${C_GREEN}Branch $(sget .branch) (from $(sget .base)) · $(design_change_count) uncommitted change(s)${C_OFF}"
        fi
        echo
    fi
    if [ ${#RECENT[@]} -gt 0 ]; then
        echo '  Recent projects'
        for i in "${!RECENT[@]}"; do printf '   %d) %s\n' $((i + 1)) "${RECENT[$i]}"; done
        echo
    fi

    if [ -n "$current" ]; then
        if [ "$mode" = branch ]; then
            echo "  Stop · Enter = keep branch · c = commit · m = commit + merge into $(sget .base) · x = discard"
            read_project '  or number/path = switch project · q = cancel > ' 'cmx' || return
        else
            read_project '  number/path = switch project · Enter = stop · q = cancel > ' '' || return
        fi
        case "$REPLY_PROJECT" in
            '') finish=keep ;; '!c') finish=commit ;; '!m') finish=merge ;; '!x') finish=discard ;; *) finish='' ;;
        esac
        if [ -n "$finish" ]; then
            echo '  Stopping…'
            run_job stop '' direct "$finish"; return
        fi
        read_mode "$REPLY_PROJECT" || return
        echo "  Switching to: $REPLY_PROJECT"
        run_job switch "$REPLY_PROJECT" "$REPLY_MODE" keep; return
    fi

    # A design branch from an earlier session that was kept, or whose merge failed.
    if [ "$mode" = branch ] && [ "$(sget .stopped)" = true ]; then
        wt="$(sget .worktree)"
        if [ ! -d "$wt" ]; then clear_session
        else
            n="$(design_change_count)"
            echo "  ${C_YELLOW}Unfinished design branch: $(sget .branch) (from $(sget .base))${C_OFF}"
            if [ "$n" -gt 0 ]; then echo "  ${C_YELLOW}$wt · $n uncommitted change(s)${C_OFF}"; else echo "  ${C_YELLOW}$wt${C_OFF}"; fi
            echo
            printf '  m = commit + merge into %s · x = discard · Enter = leave it · q = cancel: ' "$(sget .base)"
            IFS= read -r a || return
            a="$(printf '%s' "$a" | tr -d '[:space:]' | tr 'A-Z' 'a-z')"
            [ "$a" = q ] && return
            if [ "$a" = m ] || [ "$a" = x ]; then
                if [ "$a" = m ]; then finish=merge; else finish=discard; fi
                echo '  Finishing…'
                run_job stop '' direct "$finish"; return
            fi
            echo
        fi
    fi

    unset HERDR_PANE_ID   # ask herdr for the pane the user is looking at, not this popup
    from="$(start_folder)"
    [ -n "$from" ] && default="$(find_project_root "$from")"
    [ -z "$default" ] && [ ${#RECENT[@]} -gt 0 ] && default="${RECENT[0]}"
    if [ -n "$default" ]; then hint="Enter = $default"; else hint='type a path'; fi
    read_project "  number/path · $hint · q = cancel > " '' || return
    if [ -z "$REPLY_PROJECT" ]; then [ -n "$default" ] || return; REPLY_PROJECT="$default"; fi
    read_mode "$REPLY_PROJECT" || return
    echo "  Starting: $REPLY_PROJECT"
    run_job start "$REPLY_PROJECT" "$REPLY_MODE"
}

# ---------------- main ----------------
mkdir -p "$STATE_DIR"
log "$ACTION $MODE $FINISH"
sync_lib
case "$ACTION" in
    start)  if is_running; then note 'Design viewer' 'already running'; else start_design; fi ;;
    stop)   stop_design "$FINISH" ;;
    status) if is_running; then note 'Design viewer' "running · $(viewer_url)"; else note 'Design viewer' 'stopped'; fi ;;
    toggle) if is_running; then stop_design keep; else start_design; fi ;;
    switch) if is_running; then stop_design keep; sleep 2; fi; start_design ;;
    pick)   invoke_pick ;;
    sync)   : ;;
esac
