#!/bin/bash
# mtun pc-relay (persistent edition): publish a local command as a relay socket.
#
# Modified from relay-5c03356b.bin (mtun pc-relay). The original runs a
# FRESH copy of <cmd> for every incoming connection. This edition runs
# <cmd> ONCE and keeps it alive across connections, so shell state
# (working directory, variables) and the environment (e.g. the same
# docker container via `docker exec`) persist from one command batch
# to the next.
#
# Install this file as ~/bin/relay (or anywhere on PATH) on the PC.
# It is NOT the server-side relay.sh; that one runs on the relay
# server under the relay account. This one runs on the PC, under
# the user's own account, and publishes a command to the server.
#
# Usage:
#   relay [-n <name>] [<cmd> [args...]]
#   relay -n container docker exec -i mycontainer /bin/bash
#   relay adb shell
#   relay bash
#   relay            (no command -> sh)
# With no -n, the socket name is "default". The name is only
# [A-Za-z0-9_-]+, at most 64 chars. With no command, the default
# command is sh.
#
# Prerequisites (on the PC):
#   - bash, socat, ssh (this script assumes all three).
#   - ~/.ssh/config with a Host entry named "relay" that reaches
#     the relay server with the PC key, e.g.:
#       Host relay
#         HostName sooin.ciecet.net
#         User relay
#         IdentityFile ~/.ssh/<pc-relay-key>
#     That key's authorized_keys entry on the server must be:
#       command="/home/relay/bin/register",no-agent-forwarding,no-X11-forwarding,no-pty
#     (the PC key can only register; it cannot connect to sockets,
#     and the Muse key can only connect, never register).
#     Do NOT put restrict / no-port-forwarding on the PC key:
#     restrict implies no-port-forwarding, and this script's -R
#     tunnel is port forwarding, so sshd would refuse it with
#     "remote port forwarding failed" on every retry. The Muse
#     key, by contrast, must keep restrict.
#
# How it works (persistent edition):
#   1. At startup, <cmd> is started ONCE by a supervisor loop,
#      with stdin/stdout connected to persistent FIFOs
#      (persist.in / persist.out in the temp dir). The supervisor
#      restarts <cmd> if it exits (logged). The main script holds
#      the input FIFO open (RDWR) for the whole relay lifetime,
#      so <cmd> never sees EOF on stdin.
#   2. A pump process is the SOLE reader of persist.out. It
#      appends every output line to the shared log. If a
#      connection is attached, it also forwards the line to that
#      connection's output FIFO. If no connection is attached,
#      output goes to the log only (e.g. background-job output).
#   3. Each incoming connection gets a lightweight wrapper (no
#      new <cmd>). The wrapper forwards socket stdin lines to
#      persist.in (logged as << [elapsed], as before). When the
#      connection's input reaches EOF (the caller sent a batch
#      and closed stdin), the wrapper injects a sentinel line
#      into the persistent command's stdin:
#          printf '\n%s\n' '<sentinel>'
#      The sentinel is a per-connection random unique string.
#      The shell executes it after the batch, printing the
#      sentinel on its own line (the leading \n terminates any
#      partial output line first, so no output is lost). The
#      pump watches for a line ending with that sentinel; when
#      it sees it, it closes the connection (creates the done
#      file) WITHOUT killing the command. From the caller's side
#      this looks exactly like the original: send a batch, read
#      output, see EOF when done. Only the shell persists.
#   4. Only ONE connection at a time is supported. A second
#      connection while one is active is refused with a message
#      on its socket. (The original supported concurrent
#      connections, each with its own fresh <cmd>; that model
#      cannot share one persistent command without interleaving
#      input, so it is deliberately not supported here.)
#      The two ports MUST be separate, not the same number: the
#      PC running this script can itself be the relay server
#      (same host, same loopback namespace), in which case a
#      shared number would always collide with the local listener
#      when sshd tries to bind the remote port. Separate numbers
#      also let several relay instances run on one PC, each with
#      its own local and remote port.
#   5. Open one ssh connection to the relay server with a reverse
#      tunnel and the register command in the same connection:
#        ssh -T -R 127.0.0.1:<remote_port>:127.0.0.1:<local_port> \
#            relay "register <name> <remote_port>"
#      Only the remote port is published (that is what relay.sh
#      on the server connects to); the local port never leaves
#      the PC. The tunnel and the registration live and die
#      together: when this ssh connection ends, register.sh
#      removes the info file, and logind removes the runtime
#      directory when the last relay session closes.
#   6. Wait until register.sh prints "registered ..." (read from
#      the ssh session's stdout), then print a banner and wait
#      until the ssh connection ends or the user presses Ctrl-C.
#
# Visibility (in/out on the terminal):
#   Every connection is logged to this terminal, line by line,
#   in order, through a shared log file tailed by this script:
#     << [<elapsed>] <line>  input: every line that arrived
#                       via the relay, each with its own <<
#                       prefix and bracketed elapsed time,
#                       dmesg-style: seconds since this relay
#                       process started, 3 decimal places,
#                       seconds padded to 4 digits, e.g.
#                       << [   0.045] echo hi
#                       The column stays fixed until 9999
#                       seconds (2h46m), which covers a relay
#                       session; relay is not a long-running
#                       daemon, so absolute dates per line
#                       would be waste. The absolute start
#                       time is printed once, at relay start,
#                       so elapsed + start = absolute if needed.
#     <plain>            output: a line the command sent back,
#                       with no prefix, exactly as the command
#                       printed it
#   Relay-generated notes are logged as plain lines starting
#   with "relay: " (command (re)start, sentinel injected/seen,
#   connection refused, etc.), so they are distinguishable
#   from command output.
#   Only input is prefixed, so the command's output stays clean
#   and readable, while relay input still stands out. Prefixing
#   EVERY input line (not just the first) matters because a
#   single relay input need not be one line: a multi-line
#   command would otherwise blend into its own output.
#   << was chosen over a name prefix (e.g. relay>) because it
#   marks direction per line, like socat's < / > markers, and
#   is greppable. Change INPUT_PREFIX below (one place) if a
#   different marker is wanted; it must not contain & or /
#   (it is inside a double-quoted echo argument in the
#   wrapper), and it should stay short.
#   Trade-off, stated plainly: input is line-buffered by the
#   read loop, and forwarding follows the same rule: a partial
#   input line (no trailing newline yet) neither appears in
#   the log nor reaches the command until its newline arrives
#   (or EOF, when it is forwarded with a newline added). The
#   log write happens before the forward, so an input line
#   always precedes its own output in the log. Output is
#   line-buffered in the pump: a prompt with no trailing
#   newline is forwarded when the next newline arrives (the
#   sentinel injection's leading newline guarantees the
#   prompt line is completed before the connection closes).
#   The sentinel injection adds one blank line at the end of
#   each batch's output (its leading newline).
#
# Known limits of the persistent model (read before relying on it):
#   - A batch must be complete shell syntax. An unclosed quote
#     or heredoc swallows the injected sentinel line, so the
#     connection will not close until the closing input arrives
#     (from a later connection, which would be wrong). Send
#     complete commands only.
#   - A hung foreground command stalls the persistent shell for
#     every later connection too (there is only one shell). Use
#     `timeout` for risky commands, and run long jobs in the
#     background with nohup (output to a file), as before.
#   - If the persistent command exits while a batch is running,
#     the supervisor restarts it; the injected sentinel is
#     buffered in the input FIFO and read by the new shell, so
#     the connection still closes normally. If the command
#     cannot be restarted at all, connections will hang; the
#     relay must then be restarted.
#   - Output produced while no connection is attached (e.g. a
#     background job writing to stdout) goes to the log; if a
#     connection attaches before that output is read, it may be
#     forwarded to the new connection.
#
# Simultaneous connections:
#   NOT supported in this edition. One connection at a time.
#   A second connection while one is active is refused with a
#   message. (The original forked a fresh <cmd> per connection;
#   a single persistent command cannot serve two connections
#   without interleaving their input.)
#
# Ctrl-C:
#   Ends this script, kills the persistent command, the pump,
#   the supervisor, the listener and the ssh connection, which
#   ends register.sh on the server and removes the info file.
#   ServerAliveInterval/CountMax also end a dead tunnel (about
#   90s after a network drop) instead of hanging forever.
#
# Exit codes: 2 = bad usage / bad name / missing tool,
#             1 = could not publish (ssh or listener failure),
#             130 = interrupted with Ctrl-C.

set -u

PROG="relay"
INPUT_PREFIX='<< '

# Start time, captured once at relay start: absolute time is
# printed once below, and input log lines use elapsed time
# since here (shared across connections, so the shared log
# has one timeline). Times are integer milliseconds since
# epoch, computed with bash builtins when available.
if [ -n "${EPOCHREALTIME:-}" ]; then
    _start_now="$EPOCHREALTIME"
    _start_sec="${_start_now%.*}"
    _start_frac="${_start_now#*.}"
    while [ "${#_start_frac}" -lt 3 ]; do _start_frac="${_start_frac}0"; done
    START_MS=$((10#$_start_sec * 1000 + 10#${_start_frac:0:3}))
    printf -v START_STR '%(%Y/%m/%d %H:%M:%S)T' "$_start_sec"
    START_STR="$START_STR.${_start_frac:0:3}"
else
    START_MS=$(date +%s%3N)
    START_STR=$(date '+%Y/%m/%d %H:%M:%S.%3N')
fi
printf '%s: started at %s (persistent edition)\n' "$PROG" "$START_STR"

usage() {
    printf 'usage: %s [-n <name>] [<cmd> [args...]]\n' "$PROG" >&2
    printf '  -n <name>  socket name (default: default)\n' >&2
    printf '  no command defaults to sh\n' >&2
    printf '  -h         show this help\n' >&2
}

die() {
    printf '%s: %s\n' "$PROG" "$*" >&2
    exit "${2:-2}"
}

name="default"
while [ "$#" -gt 0 ]; do
    case "$1" in
        -n)
            [ "$#" -ge 2 ] || die "option -n needs an argument"
            name="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            break
            ;;
        -*)
            die "unknown option: '$1'"
            ;;
        *)
            break
            ;;
    esac
done

if [ "$#" -ge 1 ]; then
    cmd=("$@")
else
    cmd=("sh")
fi

case "$name" in
    ''|*[!A-Za-z0-9_-]*)
        die "invalid socket name: '$name'"
        ;;
esac
if [ "${#name}" -gt 64 ]; then
    die "socket name too long"
fi

command -v socat >/dev/null 2>&1 || die "socat is required"
command -v ssh >/dev/null 2>&1 || die "ssh is required"

# --- Temp dir + cleanup ---------------------------------------------------
tmpdir="$(mktemp -d)" || die "cannot create temp dir"
conn_wrapper="$tmpdir/conn-wrapper"
log="$tmpdir/relay.log"
ssh_out="$tmpdir/ssh.out"
ssh_err="$tmpdir/ssh.err"
listener_pid=""
ssh_pid=""
tail_pid=""
pump_pid=""
supervisor_pid=""
local_port=""
remote_port=""

cleanup() {
    # Kill the persistent command first (via its recorded PID).
    if [ -f "$tmpdir/cmd.pid" ]; then
        _cpid="$(cat "$tmpdir/cmd.pid" 2>/dev/null || true)"
        [ -n "${_cpid:-}" ] && kill "$_cpid" 2>/dev/null || true
    fi
    for _p in "${ssh_pid:-}" "${listener_pid:-}" "${tail_pid:-}" "${pump_pid:-}" "${supervisor_pid:-}"; do
        [ -n "$_p" ] && kill "$_p" 2>/dev/null || true
    done
    # Brief grace period for the supervisor's trap to kill the
    # command, then close our hold on the input FIFO.
    sleep 0.3 2>/dev/null || true
    exec 7>&- 2>/dev/null || true
    rm -rf "$tmpdir" 2>/dev/null || true
}
trap 'cleanup; exit 130' INT TERM
trap cleanup EXIT

# --- Persistent FIFOs -----------------------------------------------------
# persist.in  : input to the persistent command. The main script
#               holds a writer open (fd 7, RDWR) for the whole
#               relay lifetime, so the command never sees EOF.
# persist.out : output from the persistent command. The pump is
#               the sole reader; it holds the FIFO open RDWR so
#               it never sees EOF when the command restarts.
# current     : "<wrapper-pid> <out-fifo> <sentinel>" for the one
#               attached connection, or absent when none is.
mkfifo "$tmpdir/persist.in" "$tmpdir/persist.out" || die "cannot create persistent FIFOs"
exec 7<>"$tmpdir/persist.in"

# --- Persistent output pump ----------------------------------------------
# The SOLE reader of persist.out. Appends every output line to
# the shared log. If a connection is attached, also forwards the
# line to that connection's output FIFO. Watches for the attached
# connection's sentinel (a line ending with it); on sight, it
# detaches (creates the connection's done file, clears the
# current record) WITHOUT killing the command. If no connection
# is attached, output goes to the log only. Ignores SIGPIPE so a
# dead connection's FIFO cannot kill it; checks the wrapper's
# liveness before each write.
pump() {
    trap '' PIPE
    local line cur_pid="" cur_fifo="" cur_sentinel=""
    # Open persist.out RDWR: never blocks on open, and never sees
    # EOF when the command restarts (we are our own writer).
    exec 3<>"$tmpdir/persist.out"
    while IFS= read -r line <&3 || [ -n "$line" ]; do
        if [ -z "$cur_fifo" ]; then
            if [ -f "$tmpdir/current" ]; then
                read -r cur_pid cur_fifo cur_sentinel < "$tmpdir/current" 2>/dev/null || { cur_pid=""; cur_fifo=""; cur_sentinel=""; }
                if [ -n "$cur_pid" ] && kill -0 "$cur_pid" 2>/dev/null; then
                    if exec 6>"$cur_fifo" 2>/dev/null; then
                        : # attached; the wrapper holds the FIFO RDWR, so a reader exists
                    else
                        cur_pid=""; cur_fifo=""; cur_sentinel=""
                    fi
                else
                    rm -f "$tmpdir/current"
                    cur_pid=""; cur_fifo=""; cur_sentinel=""
                fi
            fi
        fi
        if [ -n "$cur_fifo" ]; then
            if kill -0 "$cur_pid" 2>/dev/null; then
                case "$line" in
                    *"$cur_sentinel")
                        printf 'relay: batch done (sentinel), closing connection %s\n' "$cur_pid" >> "$log"
                        exec 6>&- 2>/dev/null || true
                        touch "$tmpdir/conn-$cur_pid.done"
                        rm -f "$tmpdir/current"
                        cur_pid=""; cur_fifo=""; cur_sentinel=""
                        continue
                        ;;
                    *)
                        printf '%s\n' "$line" >&6 2>/dev/null || {
                            exec 6>&- 2>/dev/null || true
                            rm -f "$tmpdir/current"
                            cur_pid=""; cur_fifo=""; cur_sentinel=""
                        }
                        ;;
                esac
            else
                exec 6>&- 2>/dev/null || true
                rm -f "$tmpdir/current"
                cur_pid=""; cur_fifo=""; cur_sentinel=""
            fi
        fi
        printf '%s\n' "$line" >> "$log"
    done
    exec 3>&- 2>/dev/null || true
}

# --- Persistent command supervisor ---------------------------------------
# Starts <cmd> ONCE (stdin/stdout on the persistent FIFOs) and
# restarts it if it exits. Logs each (re)start. The command is
# run in the background and waited on, so the TERM/INT trap can
# kill it while waiting. Its PID is recorded for cleanup.
supervisor() {
    trap 'kill ${cmd_pid:-} 2>/dev/null; exit 0' TERM INT
    trap '' PIPE
    local _st
    while true; do
        printf 'relay: starting command: %s\n' "${cmd[*]}" >> "$log"
        "${cmd[@]}" < "$tmpdir/persist.in" > "$tmpdir/persist.out" 2>&1 7<&- &
        cmd_pid=$!
        printf '%s\n' "$cmd_pid" > "$tmpdir/cmd.pid"
        wait "$cmd_pid"
        _st=$?
        printf 'relay: command exited (status %s), restarting in 1s\n' "$_st" >> "$log"
        sleep 1
    done
}

# --- Connection wrapper: one caller connection. socat EXEC takes a
# single file, so the variable values are embedded here (quoted
# with %q, so paths with spaces stay intact), and the rest of the
# wrapper is appended as a literal heredoc below.
# stdin/stdout of this wrapper are the socket (via socat).
# This wrapper does NOT start <cmd>. It attaches to the persistent
# command:
#   socket stdin -> a serialized read loop: for EVERY line, it
#     first appends "<< [<elapsed>] <line>" to the shared log,
#     and only then forwards the line to the persistent command's
#     stdin via a FIFO writer held open (fd 4, RDWR). Logging
#     before forwarding is what guarantees input-before-output
#     order in the log.
#   On socket EOF (batch complete), it injects the sentinel line
#     "printf '\n%s\n' '<sentinel>'" into the persistent
#     command's stdin. The shell executes it after the batch.
#   persistent command output -> the pump -> this connection's
#     output FIFO -> the foreground poll loop below, which
#     forwards lines to the socket (stdout) and exits when the
#     pump creates the done file (sentinel seen) AND the FIFO
#     is drained.
# Socket stdin is saved to fd 3 first (exec 3<&0): a background
# job in a non-interactive bash gets /dev/null as stdin (job
# control off), so the input loop MUST take its stdin from fd 3
# explicitly, or it reads EOF at once and the command sees
# nothing. The output loop closes fd 3 (3<&-) so it does not
# hold the socket open.
# Time uses bash builtins only (EPOCHREALTIME), no per-line
# date fork, so the serialized loop costs well under 1ms per
# line. Elapsed time is computed from start_ms, which is set
# once per relay process (see top of this script), not per
# connection, so the shared log has one timeline.
# Trade-off, stated plainly: forwarding is line-buffered, like
# the log already was. A partial line (no newline yet) reaches
# the command only at newline or EOF, and a final partial line
# gains a trailing newline when forwarded. That is fine for
# shell commands, which are the intended use; single-character
# interactive programs were already out of scope (no PTY).
# The output poll loop uses a short read timeout (0.2s) to
# notice the done file; a slowly-streamed single line could in
# principle be split if no byte arrives for 0.2s, but shell
# output arrives line-at-a-time, and the sentinel's leading
# newline terminates any partial line before the connection
# closes, so no output is lost in practice.
{
    printf '#!/bin/bash\n'
    printf 'log=%q\n' "$log"
    printf 'prefix=%q\n' "$INPUT_PREFIX"
    printf 'start_ms=%q\n' "$START_MS"
    printf 'tmpdir=%q\n' "$tmpdir"
    printf 'persist_in=%q\n' "$tmpdir/persist.in"
} > "$conn_wrapper" || die "cannot write connection wrapper"
cat >> "$conn_wrapper" <<'WRAPPER_BODY'
base="$tmpdir/conn-$$"
mkfifo "$base.out" || exit 1
done_file="$tmpdir/conn-$$.done"
current="$tmpdir/current"
# Per-connection unique sentinel. PID + time + random make it
# unique; the shell only ever prints it via the injected printf,
# so it cannot appear in normal command output.
sentinel="__RELAY_SENTINEL_$$_${EPOCHREALTIME:-$(date +%s)}_$RANDOM$RANDOM__"

# Release the current slot if it is still ours, kill the input
# forwarder, and remove per-connection files.
cleanup_wrapper() {
    if [ -f "$current" ]; then
        read -r _c_pid _c_fifo _c_sentinel < "$current" 2>/dev/null || true
        if [ "${_c_pid:-}" = "$$" ]; then
            rm -f "$current"
        fi
    fi
    [ -n "${input_pid:-}" ] && kill "$input_pid" 2>/dev/null
    rm -f "$base.out" "$done_file" "$tmpdir/.current.$$"
}
trap cleanup_wrapper EXIT
trap "exit 0" HUP TERM INT
trap '' PIPE

# Claim the current-connection slot. Refuse if another live
# connection holds it. (One connection at a time.)
if [ -f "$current" ]; then
    read -r _old_pid _old_fifo _old_sentinel < "$current" 2>/dev/null || true
    if [ -n "${_old_pid:-}" ] && kill -0 "$_old_pid" 2>/dev/null; then
        printf 'relay: another connection (pid %s) is active; try again later\n' "$_old_pid"
        rm -f "$base.out"
        exit 1
    fi
    rm -f "$current"
fi
printf '%s %s %s\n' "$$" "$base.out" "$sentinel" > "$tmpdir/.current.$$"
mv "$tmpdir/.current.$$" "$current"
read -r _chk_pid _chk_fifo _chk_sentinel < "$current" 2>/dev/null || true
if [ "${_chk_pid:-}" != "$$" ]; then
    printf 'relay: another connection claimed the slot; try again later\n'
    rm -f "$base.out"
    exit 1
fi

# save socket stdin: background jobs get /dev/null stdin
exec 3<&0
# Input forwarder (background subshell, stdin from fd 3).
# Opens persist.in RDWR (never blocks on open) and holds it open.
# Logs each line, then forwards it to the persistent command.
# On socket EOF, injects the sentinel and exits.
# Lines below are emitted literally, so % signs in them are data.
( exec 4<>"$persist_in"
  while IFS= read -r _line <&3 || [ -n "$_line" ]; do
      if [ -n "${EPOCHREALTIME:-}" ]; then
          _now="${EPOCHREALTIME}"; _now_sec="${_now%.*}"; _now_frac="${_now#*.}"
          while [ ${#_now_frac} -lt 3 ]; do _now_frac="${_now_frac}0"; done
          _now_ms=$((10#$_now_sec * 1000 + 10#${_now_frac:0:3}))
      else
          _now_ms=$(date +%s%3N)
      fi
      _elapsed=$(( _now_ms - start_ms ))
      _esec=$(( _elapsed / 1000 )); _ems=$(( _elapsed % 1000 ))
      printf "%s[%4d.%03d] %s\n" "$prefix" "$_esec" "$_ems" "$_line" >> "$log"
      printf '%s\n' "$_line" >&4
  done
  printf 'relay: injected sentinel for connection %s\n' "$$" >> "$log"
  printf '%s\n' "printf '\\n%s\\n' '$sentinel'" >&4
  exec 4>&- ) &
input_pid=$!

# Output forwarder (foreground poll loop).
# The output FIFO is opened RDWR (never blocks on open) and held
# open; lines are read with a short timeout and forwarded to the
# socket (stdout). The loop exits when the done file exists AND
# the FIFO is drained (a read times out).
exec 5<>"$base.out"
while true; do
    if IFS= read -r -t 0.2 _oline <&5; then
        printf '%s\n' "$_oline"
    else
        [ -f "$done_file" ] && break
    fi
done
exec 5>&-
# cleanup_wrapper runs via the EXIT trap.
exit 0
WRAPPER_BODY
chmod 700 "$conn_wrapper" || die "cannot chmod connection wrapper"

# Shared log + tail: tail prints log appends to this terminal.
# Started before the listener, so no connection is missed.
: > "$log" || die "cannot create log"
tail -n 0 -f "$log" &
tail_pid=$!

# Start the pump and the supervisor before the listener, so the
# persistent command is already running when the first connection
# arrives (its open of persist.out for write then returns at once).
pump &
pump_pid=$!
supervisor &
supervisor_pid=$!

# --- Publish, with port retries ------------------------------------------
# Local port first, on its own retry loop: the tunnel must never
# forward to a port with nothing listening on it, and a local
# bind failure has nothing to do with the remote port.
for _ in $(seq 1 20); do
    local_port=$((20000 + RANDOM % 20000))
    socat "TCP-LISTEN:$local_port,bind=127.0.0.1,reuseaddr,fork" \
        "EXEC:$conn_wrapper" </dev/null &
    listener_pid=$!
    sleep 0.3
    if kill -0 "$listener_pid" 2>/dev/null; then
        break
    fi
    listener_pid=""
done
[ -n "$listener_pid" ] || die "could not bind a local port" 1

# Remote port on its own retry loop: a remote bind failure only
# restarts ssh with a new remote port. The listener stays up the
# whole time, so its local port does not change across retries.
published=""
for attempt in 1 2 3 4 5; do
    remote_port=$((20000 + RANDOM % 20000))

    ssh -T -o BatchMode=yes -o ExitOnForwardFailure=yes \
        -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \
        -R "127.0.0.1:$remote_port:127.0.0.1:$local_port" \
        relay "register $name $remote_port" \
        >"$ssh_out" 2>"$ssh_err" </dev/null &
    ssh_pid=$!

    # Wait up to 10s for register.sh's confirmation line, or for
    # ssh to exit early (e.g. remote port already in use).
    registered=""
    for _ in $(seq 1 100); do
        if grep -q "^registered $name " "$ssh_out" 2>/dev/null; then
            registered="yes"
            break
        fi
        if ! kill -0 "$ssh_pid" 2>/dev/null; then
            break
        fi
        sleep 0.1
    done

    if [ -n "$registered" ]; then
        published="yes"
        break
    fi

    # Failed attempt: show the ssh error, then decide whether a
    # different remote port could help. Auth / host-key failures
    # never will, so abort instead of retrying into a lockout.
    # "already in use" also never will: the name is live, not
    # the port, so another remote port would fail the same way.
    if grep -q 'already in use' "$ssh_err" 2>/dev/null; then
        printf '%s: socket %s already in use, not retrying:\n' "$PROG" "$name" >&2
        cat "$ssh_err" >&2
        exit 1
    fi
    if grep -Eq 'Permission denied|Host key verification failed|Authentication failed|publickey' "$ssh_err" 2>/dev/null; then
        printf '%s: ssh failed (not retrying):\n' "$PROG" >&2
        cat "$ssh_err" >&2
        exit 1
    fi
    if [ -s "$ssh_err" ]; then
        printf '%s: ssh attempt %s failed, retrying with another remote port:\n' "$PROG" "$attempt" >&2
        cat "$ssh_err" >&2
    fi
    kill "$ssh_pid" 2>/dev/null || true
    ssh_pid=""
    : >"$ssh_out"
    : >"$ssh_err"
done

[ -n "$published" ] || die "could not publish socket '$name'" 1

printf '%s: published socket %s (remote port %s, local port %s)\n' "$PROG" "$name" "$remote_port" "$local_port"
printf '%s: command: %s (persistent, one connection at a time)\n' "$PROG" "${cmd[*]}"
printf '%s: log: input lines are << [<elapsed>] <line>, output is plain\n' "$PROG"
printf '%s: press Ctrl-C to stop\n' "$PROG"

# --- Wait until ssh, the listener, the pump or the supervisor ends -------
while kill -0 "$ssh_pid" 2>/dev/null && kill -0 "$listener_pid" 2>/dev/null \
      && kill -0 "$pump_pid" 2>/dev/null && kill -0 "$supervisor_pid" 2>/dev/null; do
    sleep 1
done

if ! kill -0 "$listener_pid" 2>/dev/null; then
    printf '%s: local listener ended\n' "$PROG" >&2
fi
if ! kill -0 "$ssh_pid" 2>/dev/null; then
    printf '%s: register connection ended\n' "$PROG" >&2
    if [ -s "$ssh_err" ]; then
        cat "$ssh_err" >&2
    fi
fi
if ! kill -0 "$pump_pid" 2>/dev/null; then
    printf '%s: output pump ended (relay is broken, exiting)\n' "$PROG" >&2
fi
if ! kill -0 "$supervisor_pid" 2>/dev/null; then
    printf '%s: command supervisor ended (relay is broken, exiting)\n' "$PROG" >&2
fi
# cleanup runs via the EXIT trap.
exit 0
