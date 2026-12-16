#!/bin/bash

# dashboard.sh - live mirrors of tmux panes, in a separate "dashboard" session
#
# Press the dashboard key on a pane (see the binding in .tmux.conf.local) and a pane
# that mirrors it appears in the "dashboard" session. Every pane you add lands next to
# the others, in the same dashboard window. Press the key again on the same pane, or on
# its mirror, and the mirror goes away. A mirror also closes by itself when its source
# pane is closed. A mirror is titled with the key its session has in the session list, the
# one to press there when the list has one for it, then what it shows, as in [2] tenet:2.3.
#
# A mirror is an ordinary pane running this script. It captures the source pane about
# once a second and redraws the result, colours kept; what does not fit is left out,
# starting from the top right. It always shows the live screen, not the scrolled view of
# copy mode. Keys typed in the dashboard do not reach the mirrored program. Enter in a mirror
# that is in no mode opens a line in which a message to the mirrored pane can be typed; when
# that pane is closed or in copy mode, a note says so instead. Enter sends the message to
# that pane, as if it had been typed there followed by Enter; Escape closes the line without
# sending anything. A message is a single line. g then d in a mirror that is in no mode moves
# the client to the pane the mirror shows, its session, window and pane; a zoomed window
# stays zoomed, and when the pane it shows is gone a note says so and the client stays. In a
# mode of the mirror, copy mode or the session list for instance, Enter and g d go to that
# mode, as in any other pane. In a pane of the dashboard session that is not a mirror, a
# window or a pane opened there, Enter, g and d go to that pane, as in any other session.
#
# Needs tmux 3.4 or newer and bash 3 or newer.
#
# Subcommands:
#   toggle <pane-id> [<client-tty>]   add or remove one mirror (what the key runs)
#   mirror <pane-id> <interval>        runs as the command of a dashboard pane
#   keys                               sets the keys of the dashboard session (see .tmux.conf.local)
#   prompt <pane-number> <client-tty>  opens the line a message is typed in (Enter in a mirror)
#   send <pane-number> <client-tty>    sends that message (run when the line is sent with Enter)
#   go <pane-number> <client-tty>      moves the client to the pane a mirror shows (g d in a mirror)
#   resurrect <save-file>              tmux-resurrect hook, see below
#
# Option:
#   @dashboard_interval   seconds between two redraws (default 1), for instance:
#                          set -g @dashboard_interval 0.5
#
# tmux-resurrect saves the dashboard session like any other, but restores its panes as
# plain shells. The @resurrect-hook-post-save-layout setting in .tmux.conf.local keeps
# the dashboard out of the saved state, so it is not restored after a restart.

SESSION=dashboard
# tmux targets that only match the dashboard by its exact name.
SESSION_ID="=$SESSION:"
WINDOW="=$SESSION:$SESSION"
# The key table of the dashboard session: Enter in a mirror that is in no mode opens the message
# line, and g switches the client to KEYS_G, where d moves it to the pane the mirror shows, see
# keys.
KEYS=dashboard
KEYS_G=dashboard-g
# The tmux option in which keys keeps the path of this script, for the commands tmux runs.
SCRIPT=@dashboard_script

# How a mirror is titled: session and window of the source pane, plus its pane number
# when the window has more than one pane (tenet:2, hermes:2.3). label_of puts in front of
# it the key the session list gives the line of its session (see list_number).
LABEL='#S:#I#{?#{>:#{window_panes},1},.#P,}'

command -v tmux >/dev/null 2>&1 || tmux() { "$TMUX_PROGRAM" "$@"; }

SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
# The command a mirror pane runs, quoted for the shell that tmux starts it with.
MIRROR="$(printf '%q' "$SELF") mirror"
# Two presses close together must not both add a mirror: this directory exists while a
# toggle runs. It is a global variable on purpose: the EXIT trap cannot see a local one.
LOCK="${TMPDIR:-/tmp}/dashboard-$UID.lock"

# Prints the pane that mirrors $1, if there is one (it may sit in any session).
find_mirror() {
    tmux list-panes -a -F '#{pane_id} #{@dashboard_source}' 2>/dev/null \
        | LC_ALL=C awk -v src="$1" '$2 == src { print $1; exit }'
}

# Shows a message as it is, on the client that pressed the key.
note() {
    tmux display-message ${2:+-c "$2"} -l "$1"
}

# Spreads the mirrors over the dashboard window: side by side when there are two, in a
# grid otherwise.
spread() {
    case $(tmux list-panes -t "$WINDOW" -F x 2>/dev/null | grep -c x) in
        2) tmux select-layout -t "$WINDOW" even-horizontal >/dev/null 2>&1 ;;
        *) tmux select-layout -t "$WINDOW" tiled >/dev/null 2>&1 ;;
    esac
}

# Prints one line per session, as list_number reads them: the id of the session and its
# group, tab separated.
session_lines() {
    tmux list-sessions -F $'#{session_id}\t#{session_group}' 2>/dev/null
}

# Prints the key the session list shows before session $1, of group $2, the lines of
# session_lines being on stdin: the number of the line, 0, 1, ..., 9, then M-a, M-b, ...
# (window_tree_get_key in tmux). The list orders the sessions by id, and shows a session
# group as one session only, the first of the group, which has the smallest id
# (window_tree_build in tmux). A session of a group that is not that first one has no line
# of its own; the key is the key of its group's line, the one the list gives when it is
# opened outside the group, as in the dashboard. $1 is a session id as tmux writes it, a
# dollar sign and a number. Prints nothing when the lines do not have that session, or when
# the list has no key for the line (it has keys for 36 lines only).
list_number() {
    LC_ALL=C ID="${1#\$}" GROUP="$2" awk -F'\t' '
        BEGIN {
            id = ENVIRON["ID"] + 0
            group = ENVIRON["GROUP"]
            rank = 0
        }
        {
            n += 1
            ids[n] = substr($1, 2) + 0
            groups[n] = substr($0, index($0, "\t") + 1)     # a group name can hold tabs
            if (ids[n] == id) { found = 1 }
        }
        END {
            if (!found) { exit }
            for (i = 1; i <= n; i++) {
                g = groups[i]
                if (g != "" && (!(g in first) || ids[i] < first[g])) { first[g] = ids[i] }
            }
            line = id
            if (group != "" && (group in first)) { line = first[group] }
            for (i = 1; i <= n; i++) {
                if (ids[i] >= line) { continue }
                g = groups[i]
                if (g != "" && first[g] != ids[i]) { continue }
                rank += 1
            }
            if (rank < 10) { print rank }
            else if (rank < 36) { printf "M-%c\n", 97 + rank - 10 }
        }'
}

# The label that names a mirror of pane $1: the key of its session in the session list,
# then the label (see LABEL). A pane that is gone gives an empty label, as display-message
# does: the key pressed on the mirror of a closed pane still has to remove the mirror.
label_of() {
    local info rest label number
    info=$(tmux display-message -p -t "$1" $'#{session_id}\t#{session_group}\t'"$LABEL" 2>/dev/null) \
        || return 1
    label=${info##*$'\t'}                                 # the label comes last; a group can hold tabs
    rest=${info%$'\t'*}                                   # session id and group
    number=
    if [ -n "${info%%$'\t'*}" ]; then
        number=$(session_lines | list_number "${info%%$'\t'*}" "${rest#*$'\t'}")
    fi
    if [ -z "$number" ]; then
        printf '%s\n' "$label"
    else
        printf '[%s] %s\n' "$number" "$label"
    fi
}

# Gives the dashboard session its own key table, in which Enter in a mirror that is in no mode
# opens the line for a message to the mirrored pane, and g starts the sequence g d that moves
# the client to the pane the mirror shows; in every other pane of the session these keys go to
# the pane, as in any other session. A session looks keys up in its key table only, not in the
# root table as well, so the root table is copied first: without the copy, a click would no
# longer select a pane in the dashboard. The copy is fresh when a mirror is added and when the
# configuration is loaded; keys of the root table that change in between wait for the next of
# the two.
keys() {
    tmux unbind -T "$KEYS" -a >/dev/null 2>&1            # also drops copies of keys since unbound
    tmux unbind -T "$KEYS_G" -a >/dev/null 2>&1
    # The key table is printed before the key and the command, so the first -T root is the one.
    # Only that name is replaced in the line as it is printed: to rebuild the line from its
    # fields would squeeze the spaces inside a quoted argument.
    tmux list-keys -T root 2>/dev/null \
        | LC_ALL=C awk -v keys="$KEYS" '$1 == "bind-key" { sub(/-T root /, "-T " keys " ") } { print }' \
        | tmux source-file -
    # The bindings keep the path of this script. A copy of an older script put in its place
    # would answer the subcommands they run with its usage text.
    # The line opens only in a mirror that is in no mode. In any other session Enter is not
    # bound, and a pane that is in no mode gets the key. The key table counts for every pane
    # of the session, so the same must hold for a pane of the dashboard session that is not a
    # mirror, such as a window or a pane opened there: Enter and g d go to that pane. A mirror
    # is known by @dashboard_source, which toggle sets on each mirror (see can_send).
    # A pane in a mode gets its keys from the key table of the session when the mode has no
    # table of its own (the session list, the buffer list, the clock) or has none for the key
    # (Enter in emacs copy mode). Enter is bound here, so in a mode it must act as it does in
    # a pane of any other session, where it is not bound: tmux gives such a key to a mode
    # without a table of its own and drops it when the table of the mode lacks it. send-keys
    # does the same, and without this Enter chose nothing in the session list of a mirror.
    # It addresses the pane the key was pressed in, so it needs no target (a target given as
    # a format is not expanded in a binding). It gives a key to a mode without a table of its
    # own only when run for the client that pressed the key, as it is from here; from the
    # command line or from run-shell that key would be dropped.
    # g d, to go to the pane the mirror shows (see go): g moves the client to the table KEYS_G and
    # d there runs go. tmux returns the client to its session table before a binding runs, so g
    # sets it to KEYS_G; a key not bound there is looked up in the dashboard table, and dropped
    # if not bound there either. Both keys are guarded like Enter: they act only in a mirror that
    # is in no mode, and go to the pane with send-keys anywhere else. d is guarded again, since
    # the active pane can have changed while the client waited for the second key. go is waited
    # for, as prompt and send are: a key typed right after d waits in tmux's queue and reaches
    # the pane switched to instead of the mirror.
    tmux set-option -g "$SCRIPT" "$SELF" \; \
        bind -T "$KEYS" Enter "if -F '#{?@dashboard_source,#{?pane_in_mode,0,1},0}' { run-shell \"#{q:$SCRIPT} prompt #{pane_id} #{client_tty}\" } { send-keys Enter }" \; \
        bind -T "$KEYS" g "if -F '#{?@dashboard_source,#{?pane_in_mode,0,1},0}' { switch-client -T $KEYS_G } { send-keys g }" \; \
        bind -T "$KEYS_G" d "if -F '#{?@dashboard_source,#{?pane_in_mode,0,1},0}' { run-shell \"#{q:$SCRIPT} go #{pane_id} #{client_tty}\" } { send-keys d }"
    # Only the session the dashboard made: a session of the same name that it did not make is left alone.
    if [ "$(tmux show-options -qv -t "$SESSION_ID" @dashboard 2>/dev/null)" = 1 ]; then
        tmux set-option -q -t "$SESSION_ID" key-table "$KEYS"
    fi
}

# Checks that a message can be sent to the pane mirrored by $1, a pane id: it must be a mirror
# of a pane that still runs and is not in copy mode. SOURCE then holds that pane and
# SOURCE_LABEL its label. Otherwise the reason is shown on client $2 and 1 is returned.
can_send() {
    local info state rest dead inmode sid group number
    # Closed panes are not errors here: display-message prints empty values for them.
    info=$(tmux display-message -p -t "$1" $'#{pane_id}\t#{@dashboard_source}' 2>/dev/null) || info=
    if [ -z "${info%%$'\t'*}" ]; then
        note "Dashboard: this mirror is closed." "$2"
        return 1
    fi
    SOURCE=${info#*$'\t'}
    if [ -z "$SOURCE" ]; then
        note "Dashboard: this pane is not a mirror." "$2"
        return 1
    fi
    state=$(tmux display-message -p -t "$SOURCE" \
        $'#{pane_dead}\t#{pane_in_mode}\t#{session_id}\t#{session_group}\t'"$LABEL" 2>/dev/null) || state=
    SOURCE_LABEL=${state##*$'\t'}                          # the label comes last; a group can hold tabs
    rest=${state%$'\t'*}                                   # dead, in mode, session and group
    dead=${rest%%$'\t'*}; rest=${rest#*$'\t'}              # in mode, session and group
    inmode=${rest%%$'\t'*}; rest=${rest#*$'\t'}            # session and group
    sid=${rest%%$'\t'*}; group=${rest#*$'\t'}
    if [ -n "$sid" ]; then
        number=$(session_lines | list_number "$sid" "$group")
        [ -z "$number" ] || SOURCE_LABEL="[$number] $SOURCE_LABEL"
    fi
    # An empty dead value is a pane that is gone, 1 a pane whose program has exited.
    if [ "$dead" != 0 ]; then
        note "Dashboard: the pane this mirror showed is closed." "$2"
        return 1
    fi
    if [ "$inmode" = 1 ]; then
        note "Dashboard: $SOURCE_LABEL is in copy mode; leave copy mode there first." "$2"
        return 1
    fi
}

# Name of the buffer in which tmux keeps the message typed on client $2 for the mirror pane
# number $1, from the moment Enter closes the message line until send has read it.
message_buffer() {
    local name="dashboard-$1-$2"
    printf '%s\n' "${name//\//-}"
}

# Opens, on client $2, the line in which a message to the pane mirrored by $1, a pane id, is
# typed. Enter in a mirror that is in no mode runs this.
prompt() {
    local pane="${1#%}" client="$2" label
    can_send "%$pane" "$client" || return 1
    # The line shows the label as it is, except that a comma in it becomes a space: a comma would
    # split the text of the line. tmux expands that text as a format and runs strftime on it, so
    # # and % are doubled.
    label=${SOURCE_LABEL//,/ }
    label=${label//#/##}
    label=${label//%/%%}
    # The message is kept in a buffer until send reads it. Put straight into the command that
    # runs send, it would be cut apart by quotes in it, and any "#{" or "#(" in it would be run
    # as a tmux format. The pane goes in as a number: tmux would take "%1" or "%12" in this
    # command for the place of the message. "--" ends the flags of set-buffer, so that a
    # message that starts with a dash is not read as one of them.
    # The call is not waited for: tmux answers it only when the line is closed, and never when
    # the terminal goes away with the line open. Waiting would keep this script, and behind it
    # the keys of the terminal, waiting for good.
    tmux command-prompt -b -t "$client" -T target -p "message to $label:" \
        "set-buffer -b $(message_buffer "$pane" "$client") -- \"%%%\" ; run-shell \"#{q:$SCRIPT} send $pane $client\""
}

# Sends to the pane mirrored by pane %$1 the message typed on client $2 (see prompt), as if it
# had been typed in that pane followed by Enter. The message is pasted from the buffer, since a
# long one would not fit in a single tmux command.
send() {
    local client="$2" buffer
    buffer=$(message_buffer "$1" "$client")
    tmux show-buffer -b "$buffer" >/dev/null 2>&1 || return 0   # the line was closed without a message
    if ! can_send "%$1" "$client"; then
        tmux delete-buffer -b "$buffer" >/dev/null 2>&1       # not in the list of buffers to paste
        return 1
    fi
    # The Enter goes into the buffer with the message and is pasted with it, so that the whole
    # message is written to this one pane: sent as a key, Enter would also reach the other panes
    # of the window when synchronize-panes is on there. The paste turns the line feed into
    # Enter. It fails when the program of the pane has exited in the meantime: then the buffer
    # is not deleted and nothing is sent.
    if ! tmux set-buffer -a -b "$buffer" $'\n' \; paste-buffer -d -b "$buffer" -t "$SOURCE"; then
        tmux delete-buffer -b "$buffer" >/dev/null 2>&1
        note "Dashboard: could not send to $SOURCE_LABEL" "$client"
        return 1
    fi
    note "Dashboard: sent to $SOURCE_LABEL" "$client"
}

# Moves the client behind $2 to the pane a mirror shows: for the mirror pane %$1, the session,
# window and pane of the pane it mirrors, keeping a zoomed window zoomed. g then d in a mirror
# that is in no mode runs this (see keys). When the mirrored pane is gone, a note says so on that
# client and 1 is returned.
go() {
    local pane="${1#%}" client="$2" info source
    info=$(tmux display-message -p -t "%$pane" $'#{pane_id}\t#{@dashboard_source}' 2>/dev/null) || info=
    if [ -z "${info%%$'\t'*}" ]; then
        note "Dashboard: this mirror is closed." "$client"
        return 1
    fi
    source=${info#*$'\t'}
    if [ -z "$source" ]; then
        note "Dashboard: this pane is not a mirror." "$client"
        return 1
    fi
    # A closed pane is not an error here: display-message prints empty values for it.
    if [ -z "$(tmux display-message -p -t "$source" '#{pane_id}' 2>/dev/null)" ]; then
        note "Dashboard: the pane this mirror showed is closed." "$client"
        return 1
    fi
    if ! tmux switch-client -Z -c "$client" -t "$source"; then
        note "Dashboard: could not go to the pane this mirror shows." "$client"
        return 1
    fi
}

toggle() {
    local target="$1" client="$2" info session source label mirror pane interval first
    local waited=0

    # One toggle at a time. A lock older than two seconds was left behind by a run that
    # was killed and is removed.
    until mkdir "$LOCK" 2>/dev/null; do
        if [ "$((waited += 1))" -ge 100 ]; then
            waited=0
            rmdir "$LOCK" 2>/dev/null
        fi
        sleep 0.02
    done
    trap 'rmdir "$LOCK" 2>/dev/null' EXIT

    # A press inside the dashboard itself toggles the pane that the mirror shows.
    info=$(tmux display-message -p -t "$target" $'#{session_name}\t#{@dashboard_source}' 2>/dev/null) || return 1
    IFS=$'\t' read -r session source <<<"$info"
    [ -n "$session" ] || return 1                          # the pane no longer exists
    if [ -n "$source" ]; then
        target="$source"
    elif [ "$session" = "$SESSION" ]; then
        note "Dashboard: this pane is not a mirror. Press the key on the pane to show, or on its mirror to remove it." "$client"
        return 0
    fi
    label=$(label_of "$target") || return 1

    mirror=$(find_mirror "$target")
    if [ -n "$mirror" ]; then
        tmux kill-pane -t "$mirror"
        spread
        note "Dashboard: no longer showing $label" "$client"
        return 0
    fi

    # Seconds between two redraws: a number from 0.1 to 3600, otherwise 1.
    interval=$(LC_ALL=C awk -v v="$(tmux show-options -gqv '@dashboard_interval')" 'BEGIN {
        if (sprintf("%.6g", v + 0) == v && v >= 0.1 && v <= 3600) print v + 0; else print 1 }')

    if tmux has-session -t "$SESSION_ID" 2>/dev/null; then
        # A session with this name that the dashboard did not create is left alone.
        if [ "$(tmux show-options -qv -t "$SESSION_ID" @dashboard 2>/dev/null)" != 1 ]; then
            note "Dashboard: a session named '$SESSION' exists that the dashboard did not create." "$client"
            return 1
        fi
        if tmux list-windows -t "$SESSION_ID" -F '#{window_name}' 2>/dev/null | grep -qx -- "$SESSION"; then
            pane=$(tmux split-window -d -h -f -t "$WINDOW" -P -F '#{pane_id}' "$MIRROR $target $interval")
        else
            # The dashboard window was closed or renamed by hand: make a new one.
            pane=$(tmux new-window -d -P -F '#{pane_id}' -t "$SESSION_ID" -n "$SESSION" \
                "$MIRROR $target $interval") && tmux \
                set-window-option -t "$WINDOW" history-limit 0 \; \
                set-window-option -t "$WINDOW" pane-border-status top \; \
                set-window-option -t "$WINDOW" pane-border-format ' #{pane_title} '
        fi
    else
        # With window-size latest, the default in tmux, a new session is as large as the
        # most recently active client; -x and -y only count while no client is attached.
        # A pane takes the history limit in force when it is created, so the session starts
        # with a first mirror that is replaced straight away by one made after the limit
        # was set to 0: a mirror never needs to look back, and resizing it must not leave
        # old rows behind.
        first=$(tmux new-session -d -s "$SESSION" -n "$SESSION" -x "${3:-200}" -y "${4:-50}" \
            -P -F '#{pane_id}' "$MIRROR $target $interval") && pane=$(tmux \
            set-option -t "$SESSION_ID" @dashboard 1 \; \
            set-option -t "$SESSION_ID" detach-on-destroy off \; \
            set-option -t "$SESSION_ID" monitor-activity off \; \
            set-window-option -t "$WINDOW" history-limit 0 \; \
            set-window-option -t "$WINDOW" pane-border-status top \; \
            set-window-option -t "$WINDOW" pane-border-format ' #{pane_title} ' \; \
            split-window -d -h -f -t "$WINDOW" -P -F '#{pane_id}' "$MIRROR $target $interval" \; \
            kill-pane -t "$first")
    fi
    if [ -z "$pane" ]; then
        [ -z "$first" ] || tmux kill-session -t "$SESSION_ID" 2>/dev/null
        note "Dashboard: could not add $label" "$client"
        return 1
    fi
    keys
    # select-pane ignores -T when -d is in the same command, so they are two commands.
    tmux set-option -p -t "$pane" @dashboard_source "$target" \; \
        select-pane -t "$pane" -T "$label" \; \
        select-pane -t "$pane" -d
    spread
    note "Dashboard: now showing $label" "$client"
}

mirror() {
    local src="$1" tick="$2" self="${TMUX_PANE:-}"
    local out label meta sessions line group number inmode rest cap last="" lastlabel="" size
    # Not local: the SIGWINCH handler below must see them.
    W=0; H=0; winsig=0; lastwin=-1; sleeper=""; clear=1; settle=0; force=1

    # The pane is resized whenever the dashboard window changes. Each SIGWINCH counts
    # up "winsig", so that no resize is missed, and ends the pause in between two
    # captures, so that the next capture and redraw come at once.
    trap 'winsig=$((winsig + 1)); [ -n "$sleeper" ] && kill "$sleeper" 2>/dev/null' WINCH
    read_size() {
        size=$(stty size </dev/tty 2>/dev/null) && [ -n "$size" ] || return 1
        H=${size%% *}; W=${size##* }
    }
    stty -echo </dev/tty 2>/dev/null

    # One tmux call returns the source's session, group and title line, the sessions the
    # session list numbers, whether this pane is in a mode such as copy-mode, then the source
    # rows. The trailing "x" keeps bash from stripping the empty rows at the end of the
    # capture.
    while :; do
        if [ "$winsig" = "$lastwin" ]; then
            if [ "$settle" = 1 ]; then
                settle=0
                sleep 0.3
            else
                sleep "$tick" &
                sleeper=$!
                wait "$sleeper" || [ "$winsig" != "$lastwin" ] || sleep 1
                sleeper=""
            fi
        fi
        out=$(tmux display-message -p -t "$src" $'#{session_id}\t#{session_group}\t'"$LABEL" \
            \; list-sessions -F $'#{session_id}\t#{session_group}' \
            \; display-message -p -t "$self" '#{pane_in_mode}' \
            \; capture-pane -p -e -N -t "$src" 2>/dev/null && printf x) || exit 0
        out=${out%x}
        if [ "$out" = "$last" ] && [ "$winsig" = "$lastwin" ] && [ "$force" != 1 ]; then
            continue
        fi
        force=0
        meta=${out%%$'\n'*}                                 # session id, group and label of the source
        rest=${out#*$'\n'}                                  # the session list, then the in-mode line and the rows
        sessions=""
        while :; do
            line=${rest%%$'\n'*}
            case $line in
                \$[0-9]*) sessions=$sessions$line$'\n'; rest=${rest#*$'\n'} ;;
                *) break ;;
            esac
        done
        inmode=${rest%%$'\n'*}                               # 1 while this pane is in a mode
        case $inmode in
            0|1) ;;
            # A session group name can hold a newline (new-session -t with a name that is no
            # session makes the group's name from it as it is), and then the session list
            # cannot be told apart from the rows: keep the last frame rather than draw it.
            *) continue ;;
        esac
        if [ "$winsig" != "$lastwin" ]; then
            read_size
            lastwin=$winsig
            clear=1                                     # start the next frame on an empty screen
            # tmux re-lays the pane out right after it sends the signal, so whatever is
            # written at that moment can land on cells that are still about to change:
            # draw once more a moment later, whether or not the source changed.
            settle=1
            force=1
            # When a pane gets narrower tmux re-breaks its lines, which pushes old rows
            # into the history and past the history limit of the pane: drop them, unless
            # someone is scrolling in this pane (that would leave copy-mode).
            if [ "$inmode" != 1 ]; then
                tmux clear-history -t "$self" >/dev/null 2>&1
            fi
        fi
        label=${meta##*$'\t'}                                # the label comes last; a group can hold tabs
        group=${meta%$'\t'*}; group=${group#*$'\t'}
        number=$(printf '%s' "$sessions" | list_number "${meta%%$'\t'*}" "$group")
        [ -z "$number" ] || label="[$number] $label"
        if [ "$label" != "$lastlabel" ]; then
            lastlabel=$label
            tmux select-pane -t "$self" -T "$label"
        fi
        if [ "$W" -gt 0 ] && [ "$H" -gt 0 ]; then
            cap=${rest#*$'\n'}
            printf '%s' "$cap" | LC_ALL=C awk -v W="$W" -v H="$H" -v WIDE="$WIDE" -v ZERO="$ZERO" -v CLEAR="$clear" "$FRAME"
        fi
        last=$out
        clear=0
    done
}

# tmux-resurrect hook. A mirror cannot be brought back after a restart, and resurrect
# would restore each one as a plain shell, so drop the dashboard from the save file.
resurrect() {
    local file="$1" tmp
    [ -f "$file" ] && [ "$(tmux show-options -qv -t "$SESSION_ID" @dashboard 2>/dev/null)" = 1 ] || return 0
    tmp="$file.dashboard.$$"
    LC_ALL=C awk -v s="$SESSION" '
        $1 == "pane" || $1 == "window" { if ($2 == s) next }
        $1 == "state" && ($2 == s || $3 == s) { next }
        { print }' "$file" >"$tmp" && mv -f "$tmp" "$file"
}

# Display widths tmux gives to characters, as inclusive ranges of code points:
# zero width (combining marks) and width 2 (hangul, CJK, most emoji). Everything else
# counts as one column.
ZERO='768-879,1155-1161,1425-1469,1471,1473-1474,1476-1477,1479,1536-1541,1552-1562,1564,1611-1631,1648,1750-1757,1759-1764,1767-1768,1770-1773,1807,1809,1840-1866,1958-1968,2027-2035,2045,2070-2073,2075-2083,2085-2087,2089-2093,2137-2139,2192-2193,2199-2207,2250-2307,2362-2364,2366-2383,2385-2391,2402-2403,2433-2435,2492,2494-2500,2503-2504,2507-2509,2519,2530-2531,2558,2561-2563,2620,2622-2626,2631-2632,2635-2637,2641,2672-2673,2677,2689-2691,2748,2750-2757,2759-2761,2763-2765,2786-2787,2810-2815,2817-2819,2876,2878-2884,2887-2888,2891-2893,2901-2903,2914-2915,2946,3006-3010,3014-3016,3018-3021,3031,3072-3076,3132,3134-3140,3142-3144,3146-3149,3157-3158,3170-3171,3201-3203,3260,3262-3268,3270-3272,3274-3277,3285-3286,3298-3299,3315,3328-3331,3387-3388,3390-3396,3398-3400,3402-3405,3415,3426-3427,3457-3459,3530,3535-3540,3542,3544-3551,3570-3571,3633,3636-3642,3655-3662,3761,3764-3772,3784-3790,3864-3865,3893,3895,3897,3902-3903,3953-3972,3974-3975,3981-3991,3993-4028,4038,4139-4158,4182-4185,4190-4192,4194-4196,4199-4205,4209-4212,4226-4237,4239,4250-4253,4957-4959,5906-5909,5938-5940,5970-5971,6002-6003,6068-6099,6109,6155-6159,6277-6278,6313,6432-6443,6448-6459,6679-6683,6741-6750,6752-6780,6783,6832-6862,6912-6916,6964-6980,7019-7027,7040-7042,7073-7085,7142-7155,7204-7223,7376-7378,7380-7400,7405,7412,7415-7417,7616-7679,8203-8207,8232-8238,8288-8292,8294-8303,8400-8432,11503-11505,11647,11744-11775,12330-12333,12441-12442,42607-42610,42612-42621,42654-42655,42736-42737,43010,43014,43019,43043-43047,43052,43136-43137,43188-43205,43232-43249,43263,43302-43309,43335-43347,43392-43395,43443-43456,43493,43561-43574,43587,43596-43597,43643-43645,43696,43698-43700,43703-43704,43710-43711,43713,43755-43759,43765-43766,44003-44010,44012-44013,55296-57343,64286,65024-65039,65056-65071,65279,65529-65531,66045,66272,66422-66426,68097-68099,68101-68102,68108-68111,68152-68154,68159,68325-68326,68900-68903,68969-68973,69291-69292,69372-69375,69446-69456,69506-69509,69632-69634,69688-69702,69744,69747-69748,69759-69762,69808-69818,69821,69826,69837,69888-69890,69927-69940,69957-69958,70003,70016-70018,70067-70080,70089-70092,70094-70095,70188-70199,70206,70209,70367-70378,70400-70403,70459-70460,70462-70468,70471-70472,70475-70477,70487,70498-70499,70502-70508,70512-70516,70584-70592,70594,70597,70599-70602,70604-70608,70610,70625-70626,70709-70726,70750,70832-70851,71087-71093,71096-71104,71132-71133,71216-71232,71339-71351,71453-71467,71724-71738,71984-71989,71991-71992,71995-71998,72000,72002-72003,72145-72151,72154-72160,72164,72193-72202,72243-72249,72251-72254,72263,72273-72283,72330-72345,72751-72758,72760-72767,72850-72871,72873-72886,73009-73014,73018,73020-73021,73023-73029,73031,73098-73102,73104-73105,73107-73111,73459-73462,73472-73473,73475,73524-73530,73534-73538,73562,78896-78912,78919-78933,90398-90415,92912-92916,92976-92982,94031,94033-94087,94095-94098,94180,113821-113822,113824-113827,118528-118573,118576-118598,119141-119145,119149-119170,119173-119179,119210-119213,119362-119364,121344-121398,121403-121452,121461,121476,121499-121503,121505-121519,122880-122886,122888-122904,122907-122913,122915-122916,122918-122922,123023,123184-123190,123566,123628-123631,124140-124143,124398-124399,125136-125142,125252-125258,917505,917536-917631,917760-917999'
WIDE='4352-4447,8986-8987,9001-9002,9193-9196,9200,9203,9725-9726,9748-9749,9757,9776-9783,9800-9811,9855,9866-9871,9875,9889,9898-9899,9917-9918,9924-9925,9934,9940,9962,9970-9971,9973,9977-9978,9981,9989,9994-9997,10024,10060,10062,10067-10069,10071,10133-10135,10160,10175,11035-11036,11088,11093,11904-11929,11931-12019,12032-12245,12272-12329,12334-12350,12353-12438,12443-12543,12549-12591,12593-12686,12688-12773,12783-12830,12832-12871,12880-42124,42128-42182,43360-43388,44032-55203,63744-64109,64112-64217,65040-65049,65072-65106,65108-65126,65128-65131,65281-65376,65504-65510,94176-94179,94192-94193,94208-100343,100352-101589,101631-101640,110576-110579,110581-110587,110589-110590,110592-110882,110898,110928-110930,110933,110948-110951,110960-111355,119552-119638,119648-119670,126980,127183,127374,127377-127386,127462-127490,127504-127547,127552-127560,127568-127569,127584-127589,127744-127776,127789-127797,127799-127868,127870-127891,127904-127948,127951-127955,127968-127984,127988,127992-128062,128064,128066-128252,128255-128317,128331-128334,128336-128359,128372-128373,128378,128400,128405-128406,128420,128507-128591,128640-128709,128716,128720-128722,128725-128727,128732-128735,128747-128748,128756-128764,128992-129003,129008,129292-129338,129340-129349,129351-129535,129648-129660,129664-129673,129679-129734,129742-129756,129759-129769,129776-129784,131072-173791,173824-177977,177984-178205,178208-183969,183984-191456,191472-192093,194560-195101,196608-201546,201552-205743'

FRAME='# One redraw for a mirror pane of W columns by H rows, built from the captured source
# rows on stdin (captured with -e -N):
#  - each row is written at an absolute cursor address (ESC r;1H), so a row that is cut
#    or left out does not shift the others;
#  - a row longer than W columns is cut at W columns before it is written, so that no
#    row wraps onto the next one;
#  - the rest of a row is erased (ESC K) unless the row fills the whole width.
# When the mirror is smaller than the source, the rows at the top and the columns at the
# right are left out.
# The capture describes colours as changes from the previous cell. Every escape sequence
# is passed on in its original order, also in rows that are cut or left out, so that the
# mirror is always in the same colour state as the capture. The colour sequences seen
# since the last reset are also kept in "cur": after the rest of a row is erased in the
# default colours, which is what the source shows there, the state is set back from it.
# Byte oriented: run with LC_ALL=C.

function load(list, lo, hi,   n, i, p, q) {
    n = split(list, p, ",")
    for (i = 1; i <= n; i++) {
        if (index(p[i], "-") > 0) {
            split(p[i], q, "-"); lo[i] = q[1] + 0; hi[i] = q[2] + 0
        } else {
            lo[i] = hi[i] = p[i] + 0
        }
    }
    return n
}

function inlist(cp, lo, hi, n,   a, b, m) {
    a = 1; b = n
    while (a <= b) {
        m = int((a + b) / 2)
        if (cp < lo[m]) { b = m - 1 } else if (cp > hi[m]) { a = m + 1 } else { return 1 }
    }
    return 0
}

# Columns a character takes up on its own. Code points are written in decimal: the awk of
# some systems does not read hexadecimal numbers.
function cwidth(cp) {
    if (cp < 768) { return 1 }            # below the first combining mark
    if (inlist(cp, zlo, zhi, nz)) { return 0 }
    if (inlist(cp, wlo, whi, nw)) { return 2 }
    return 1
}

# A regional indicator or an emoji skin tone: tmux joins these to the character before.
function ismod(cp) { return (cp >= 127462 && cp <= 127487) || (cp >= 127995 && cp <= 127999) }

function byte(line, i) { return index(T, substr(line, i, 1)) }

function is_sgr(line, i, n) { return substr(line, i + 1, 1) == "[" && substr(line, i + n - 1, 1) == "m" }

# Length of the escape sequence starting at position i of line.
function esc_len(line, i, len,   j, b) {
    if (substr(line, i + 1, 1) == "[") {                  # ESC [ ... final byte
        for (j = i + 2; j <= len; j++) {
            b = byte(line, j)
            if (b >= 64 && b <= 126) { return j - i + 1 }
        }
        return len - i + 1
    }
    if (substr(line, i + 1, 1) == "]") {                  # ESC ] ... BEL or ESC backslash
        for (j = i + 2; j <= len; j++) {
            b = byte(line, j)
            if (b == 7) { return j - i + 1 }
            if (b == 27 && substr(line, j + 1, 1) == "\\") { return j - i + 2 }
        }
        return len - i + 1
    }
    return 2
}

# A colour sequence (SGR). Returns the sequence to write: tmux writes an overline as
# "5:3" but only reads "53", so that one is rewritten. A reset makes earlier sequences
# meaningless, otherwise the sequence is added to those that make up the current colours
# ("cur"). "bgset" tells whether a background colour is in effect.
function sgr(seq,   n, i, p, reset, out, t, v) {
    n = split(substr(seq, 3, length(seq) - 3), p, ";")
    reset = (n == 0)                                      # an empty sequence is a reset too
    out = seq
    for (i = 1; i <= n; i++) {
        t = p[i]
        v = t + 0
        if (t == "0" || t == "") {
            reset = 1
            bgset = 0
        } else if (v == 49) {
            bgset = 0
        } else if ((v >= 40 && v <= 47) || (v >= 100 && v <= 107) || v == 48) {
            bgset = 1
            if (t == "48" && p[i + 1] == "5") { i += 2 } else if (t == "48" && p[i + 1] == "2") { i += 4 }
        } else if (t == "38" || t == "58") {
            if (p[i + 1] == "5") { i += 2 } else if (p[i + 1] == "2") { i += 4 }
        } else if (t == "5:3") {
            p[i] = "53"
            out = "changed"
        }
    }
    if (out == "changed") {
        out = ESC "["
        for (i = 1; i <= n; i++) { out = out (i > 1 ? ";" : "") p[i] }
        out = out "m"
    }
    if (reset) { cur = out } else { cur = cur out }
    return out
}

# Writes the cell being collected (P) unless the row is already full or the cell does
# not fit in the last column. A wide character that starts in the last column leaves
# the colours of the cell there, as in the source.
function emit() {                                   # uses the row variables OUT, cols and full
    if (!PE) { return }
    if (!full && cols + PW > W) {
        if (cols == W - 1 && PW == 2) { OUT = OUT " "; cols++ }
        full = 1
    } else if (!full) {
        OUT = OUT P
        cols += PW
        if (cols >= W) { full = 1 }
    }
    PE = 0
    P = ""
    PW = 0
    PN = 0
    PA = 0
    PZ = 0
}

# Adds to OUT the text of line, up to W columns, and its escape sequences. Characters
# are grouped into cells the way tmux does it: a zero-width character, a variation
# selector (FE0F), a regional indicator or a skin tone joins the cell before it, and a
# character after a zero-width joiner joins that cell; a variation selector or a skin
# tone after a single-width character makes the cell double width.
# With show set to 0 nothing of the row is visible: only the colour sequences are
# kept, in "cur". Returns the number of columns used.
function clip(line, show,   len, i, c, b, n, w, cp, rest, after, seq, zero, join) {
    len = length(line)
    cols = 0
    full = !show
    if (!show) {                                          # the row is not shown: keep only its colour sequences
        i = 1
        while (i <= len) {
            rest = substr(line, i)
            if (match(rest, ctl) == 0) { break }
            i += RSTART - 1
            if (substr(line, i, 1) == ESC) {
                n = esc_len(line, i, len)
                if (is_sgr(line, i, n)) { sgr(substr(line, i, n)) }
                i += n
            } else {
                i++
            }
        }
        return 0
    }
    if (len < W && index(line, ESC) == 0) {                # short row without escapes: it fits as it is
        OUT = OUT line
        return len
    }
    i = 1
    while (i <= len) {
        c = substr(line, i, 1)
        if (c == ESC) {
            emit()
            n = esc_len(line, i, len)
            seq = substr(line, i, n)
            if (is_sgr(line, i, n)) { seq = sgr(seq) }
            OUT = OUT seq
            i += n
            continue
        }
        if (c == SO || c == SI) {                         # a charset shift takes no space
            emit()
            OUT = OUT c
            i++
            continue
        }
        after = substr(line, i + 1, 1)
        n = 1
        if (c < "\200") {                                 # an ASCII character: one column
            w = 1
            cp = 0                                       # never a joiner or a modifier
            if (after < "\200" || after == "") {          # nothing after it can join it
                emit()
                if (!full) { OUT = OUT c; cols++ }
                if (cols >= W) { full = 1 }
                i++
                continue
            }
        } else {
            b = byte(line, i)
            if (b >= 194 && b <= 223) {
                cp = (b - 192) * 64 + byte(line, i + 1) - 128
                n = 2
            } else if (b >= 224 && b <= 239) {
                cp = (b - 224) * 4096 + (byte(line, i + 1) - 128) * 64 + byte(line, i + 2) - 128
                n = 3
            } else if (b >= 240 && b <= 244) {
                cp = (b - 240) * 262144 + (byte(line, i + 1) - 128) * 4096 + (byte(line, i + 2) - 128) * 64 + byte(line, i + 3) - 128
                n = 4
            } else {
                cp = 63
                n = 1
            }
            w = cwidth(cp)
        }
        if (full) {                                      # the row is full: only escapes are left to pass on
            i += n
            continue
        }
        # Does the character join the cell being collected, as tmux would join it?
        zero = (w == 0 || cp == 8205 || cp == 65039)
        if (!PE) {
            if (zero) { i += n; continue }                # nothing before it to join: dropped
            join = 0
        } else if (zero) {
            join = 1
        } else if (ismod(cp)) {
            join = !PA                                   # a modifier does not join plain ASCII
        } else {
            join = PZ                                    # joins only after a zero-width joiner
        }
        if (PN + n > 21) { join = 0 }                     # tmux keeps at most 21 bytes in a cell
        if (join) {
            P = P substr(line, i, n)
            PN += n
            if (PW == 1 && (cp == 65039 || ismod(cp))) { PW = 2 }
        } else {
            emit()                                       # write the cell collected so far
            P = substr(line, i, n)
            PW = w
            PN = n
            PA = (n == 1)
        }
        PE = 1
        PZ = (cp == 8205)
        i += n
    }
    emit()
    return cols
}

# Writes source row i at mirror row r.
function draw(i, r,   c) {
    OUT = ""
    c = clip(lines[i], 1)
    out = out ESC "[" r ";1H" OUT
    if (c < W) {                                         # erase the rest of the row in the default colours
        if (bgset) { out = out ESC "[0m" }
        out = out EL
        if (bgset) { out = out cur }
    }
}

BEGIN {
    for (i = 1; i <= 255; i++) { T = T sprintf("%c", i) }
    ESC = sprintf("%c", 27)
    SO = sprintf("%c", 14)
    SI = sprintf("%c", 15)
    EL = ESC "[K"
    ctl = "[" ESC SO SI "]"
    nw = load(WIDE, wlo, whi)
    nz = load(ZERO, zlo, zhi)
}

{ lines[++n] = $0 }

END {
    first = n - H + 1                                     # the rows above do not fit when the source is taller
    if (first < 1) { first = 1 }
    out = ESC "[?25l" ESC "[?7h" ESC "[0m"
    if (CLEAR) { out = out ESC "[2J" }                  # after a resize: not over what tmux re-broke
    for (i = 1; i < first; i++) { clip(lines[i], 0) }
    if (cur != "") { out = out cur }
    for (i = first; i <= n; i++) {                        # in the order of the capture: its colour
        draw(i, i - first + 1)                            # changes depend on the cells before them
    }
    bgset = 0
    out = out ESC "[0m"                                   # the rows below the source, in the default colours
    for (r = n - first + 2; r <= H; r++) { out = out ESC "[" r ";1H" EL }
    printf "%s", out ESC "[" H ";" W "H"
}

'

# tmux runs toggle, prompt, send and go from a key, keys when the configuration is loaded, and
# resurrect from a hook of tmux-resurrect; all through run-shell. run-shell shows whatever such a
# command prints, and the fact that it failed, in a pane: it puts that pane in view mode with the
# text. A mirror is the command of its pane instead: whatever it prints is written into the pane,
# between two frames. So all of them keep errors to themselves and report only through notes,
# and always end with success.
cmd=${1:-}
case "$cmd" in
    toggle|mirror|keys|prompt|send|go|resurrect)
        exec 2>/dev/null
        shift
        "$cmd" "$@"
        exit 0 ;;
    *) printf 'usage: %s toggle|mirror|keys|prompt|send|go|resurrect ...\n' "$0" >&2; exit 2 ;;
esac

