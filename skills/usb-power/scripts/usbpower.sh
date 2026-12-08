#!/usr/bin/env bash
#
# usbpower.sh - Control the USB power switch (VID 07F7 / PID 0032) over its serial port.
# macOS / Linux version (Windows uses usbpower.ps1). Needs only bash (3.2+), stty, awk.
#
# Usage:
#   bash usbpower.sh <command> [options]
#
#   Commands:
#     status              Print current state: PW=0 (off) / PW=1 (on)
#     on                  Power on, then print state
#     off                 Power off, then print state
#     cycle               Power off -> wait -OffSeconds -> power on, then print state
#     port                Print the detected serial port
#
#   Options (same names as usbpower.ps1; --kebab-case also accepted):
#     -Port <dev>         Use this port instead of auto-detect (/dev/ttyACM0, /dev/cu.usbmodem1101, ...)
#     -OffSeconds <sec>   Off duration for 'cycle' (default 2, decimals allowed)
#     -WaitFor <id>       After on/cycle: wait until the USB device appears. After off: until it disappears.
#                         <id> is 'VID_1234&PID_5678' (same form as usbpower.ps1) or '1234:5678'.
#     -Timeout <sec>      Timeout for -WaitFor (default 15)
#
#   Exit codes:
#     0 success
#     1 switch replied ERROR
#     2 switch not found
#     3 serial communication error / no reply / cannot open port
#     4 -WaitFor timed out
#     5 invalid arguments

SWITCH_VID=07f7
SWITCH_PID=0032
USAGE="Usage: usbpower.sh <status|on|off|cycle|port> [-Port dev] [-OffSeconds n] [-WaitFor 'VID_xxxx&PID_yyyy'] [-Timeout n]"

fail() { echo "ERROR: $2" >&2; exit "$1"; }
lower() { printf '%s' "$1" | tr 'A-Z' 'a-z'; }

OS=$(uname -s)
case "$OS" in
    Linux|Darwin) ;;
    *) fail 5 "usbpower.sh supports macOS and Linux only. On Windows use usbpower.ps1." ;;
esac

# ------------------------------------------------------------------ arguments

COMMAND=""; PORT=""; OFF_SECONDS=2; WAIT_FOR=""; TIMEOUT=15
while [ $# -gt 0 ]; do
    opt=$(lower "$1")
    case "$opt" in
        -port|--port|-offseconds|--off-seconds|-waitfor|--wait-for|-timeout|--timeout)
            [ $# -ge 2 ] || fail 5 "Missing value for $1. $USAGE"
            case "$opt" in
                *port)                  PORT=$2 ;;
                -offseconds|--off-seconds) OFF_SECONDS=$2 ;;
                -waitfor|--wait-for)    WAIT_FOR=$2 ;;
                *timeout)               TIMEOUT=$2 ;;
            esac
            shift 2 ;;
        -*) fail 5 "Unknown option: $1. $USAGE" ;;
        *)  [ -z "$COMMAND" ] || fail 5 "$USAGE"; COMMAND=$opt; shift ;;
    esac
done
case "$COMMAND" in status|on|off|cycle|port) ;; *) fail 5 "$USAGE" ;; esac

re_num='^[0-9]+(\.[0-9]+)?$'
re_int='^[0-9]+$'
[[ $OFF_SECONDS =~ $re_num ]] || fail 5 "-OffSeconds must be a number"
[[ $TIMEOUT =~ $re_int ]] || fail 5 "-Timeout must be an integer"

WAIT_VID=""; WAIT_PID=""
if [ -n "$WAIT_FOR" ]; then
    re_colon='^([0-9A-Fa-f]{4}):([0-9A-Fa-f]{4})$'
    re_win='^[Vv][Ii][Dd]_([0-9A-Fa-f]{4})&[Pp][Ii][Dd]_([0-9A-Fa-f]{4})$'
    if [[ $WAIT_FOR =~ $re_colon ]] || [[ $WAIT_FOR =~ $re_win ]]; then
        WAIT_VID=$(lower "${BASH_REMATCH[1]}"); WAIT_PID=$(lower "${BASH_REMATCH[2]}")
    else
        fail 5 "-WaitFor must be 'VID_1234&PID_5678' or '1234:5678'"
    fi
fi

# ------------------------------------------------------------- USB discovery

# macOS: dump USB devices (with their child nodes, incl. serial clients) from the I/O Registry.
ioreg_usb() {
    local out
    out=$(ioreg -r -c IOUSBHostDevice -l -w0 2>/dev/null)
    [ -n "$out" ] || out=$(ioreg -r -c IOUSBDevice -l -w0 2>/dev/null)
    printf '%s\n' "$out"
}

# macOS: $1 vid(hex) $2 pid(hex) $3 mode
#   mode=port    -> print the /dev/cu.* of that device
#   mode=present -> print FOUND if that device exists
ioreg_scan() {
    ioreg_usb | awk -v vid="$((16#$1))" -v pid="$((16#$2))" -v mode="$3" '
        function val(s, key) { sub(".*\"" key "\" = ", "", s); return s }
        index($0, "+-o") {
            col = index($0, "+-o")
            if (inmatch && col <= mcol) inmatch = 0   # left the matched device subtree
            curcol = col; v = ""; p = ""
            next
        }
        /"idVendor" = /  { v = val($0, "idVendor") + 0 }
        /"idProduct" = / { p = val($0, "idProduct") + 0 }
        !inmatch && v != "" && p != "" && v == vid && p == pid {
            if (mode == "present") { print "FOUND"; exit }
            inmatch = 1; mcol = curcol
        }
        inmatch && /"IOCalloutDevice" = / {
            s = val($0, "IOCalloutDevice"); gsub(/"/, "", s); print s; exit
        }'
}

find_switch_port() {
    if [ "$OS" = Darwin ]; then
        ioreg_scan "$SWITCH_VID" "$SWITCH_PID" port
        return
    fi
    local t d
    for t in /sys/class/tty/*; do           # glob is sorted: first one wins
        [ -e "$t/device" ] || continue
        d=$(readlink -f "$t/device") || continue
        while [ -n "$d" ] && [ "$d" != "/" ]; do
            if [ -f "$d/idVendor" ]; then
                if [ "$(cat "$d/idVendor")" = "$SWITCH_VID" ] && [ "$(cat "$d/idProduct")" = "$SWITCH_PID" ]; then
                    echo "/dev/${t##*/}"
                    return
                fi
                break
            fi
            d=${d%/*}
        done
    done
}

usb_present() {   # uses WAIT_VID / WAIT_PID
    if [ "$OS" = Darwin ]; then
        [ "$(ioreg_scan "$WAIT_VID" "$WAIT_PID" present)" = FOUND ]
        return
    fi
    local f d
    for f in /sys/bus/usb/devices/*/idVendor; do
        d=${f%/*}
        [ "$(cat "$f" 2>/dev/null)" = "$WAIT_VID" ] && [ "$(cat "$d/idProduct" 2>/dev/null)" = "$WAIT_PID" ] && return 0
    done
    return 1
}

wait_device() {   # $1: 1 = wait until present, 0 = wait until gone
    local start=$SECONDS now label="VID_${WAIT_VID}&PID_${WAIT_PID}"
    while [ $((SECONDS - start)) -lt "$TIMEOUT" ]; do
        if usb_present; then now=1; else now=0; fi
        if [ "$now" -eq "$1" ]; then
            if [ "$1" -eq 1 ]; then echo "WAIT: '$label' appeared after $((SECONDS - start))s"
            else echo "WAIT: '$label' disappeared after $((SECONDS - start))s"; fi
            return
        fi
        sleep 0.5
    done
    if [ "$1" -eq 1 ]; then fail 4 "Timed out after ${TIMEOUT}s waiting for '$label' to appear"
    else fail 4 "Timed out after ${TIMEOUT}s waiting for '$label' to disappear"; fi
}

# --------------------------------------------------------------- serial I/O

open_port() {
    [ -e "$PORT" ] || fail 3 "Cannot open $PORT: no such device"
    if [ ! -r "$PORT" ] || [ ! -w "$PORT" ]; then
        local msg="Cannot open $PORT: Permission denied"
        [ "$OS" = Linux ] && msg="$msg (add the user to the 'dialout' group, or 'uucp' on Arch, then log in again)"
        fail 3 "$msg"
    fi
    # Linux: set CLOCAL first so the blocking open below never waits for carrier detect.
    [ "$OS" = Linux ] && stty -F "$PORT" clocal 2>/dev/null
    local i
    for i in 1 2 3; do   # the port can be briefly busy; retry a few times
        { exec 3<>"$PORT"; } 2>/dev/null && break
        [ "$i" -eq 3 ] && fail 3 "Cannot open $PORT"
        sleep 0.5
    done
    # Configure through the open fd (macOS resets port settings when the last fd closes).
    if ! stty 9600 cs8 -cstopb -parenb -crtscts -ixon -ixoff raw -echo clocal <&3 2>/dev/null; then
        exec 3<&-
        fail 3 "Cannot configure $PORT"
    fi
}

RESP=()
transact() {   # $1: command. Fills RESP with reply lines.
    local cmd=$1 line="" start
    open_port
    if ! printf '%s\r\n' "$cmd" >&3; then exec 3<&-; fail 3 "Write failed on $PORT"; fi
    RESP=(); start=$SECONDS
    while :; do
        if ! IFS= read -r -t 2 -u 3 line; then
            exec 3<&-
            fail 3 "No reply from switch on $PORT for '$cmd'"
        fi
        line=$(printf '%s' "$line" | tr -d '\r\t ')
        if [ -n "$line" ] && [ "$line" != "$cmd" ]; then   # tolerate blank lines / local echo
            RESP+=("$line")
            if [ "$line" = OK ] || [ "$line" = ERROR ]; then break; fi
        fi
        if [ $((SECONDS - start)) -ge 5 ]; then
            exec 3<&-
            fail 3 "Unterminated reply to '$cmd': ${RESP[*]}"
        fi
    done
    exec 3<&-
    [ "$line" = ERROR ] && fail 1 "Switch returned ERROR for '$cmd'"
    return 0
}

get_state() {
    local l
    transact 'PW=?'
    for l in "${RESP[@]}"; do
        case "$l" in PW=0|PW=1) echo "$l"; return ;; esac
    done
    fail 3 "Unexpected reply to 'PW=?': ${RESP[*]}"
}

# ---------------------------------------------------------------------- main

if [ -z "$PORT" ]; then
    PORT=$(find_switch_port)
    [ -n "$PORT" ] || fail 2 "USB power switch (VID_07F7 PID_0032) not found"
fi

case "$COMMAND" in
    port)   echo "$PORT" ;;
    status) get_state ;;
    on)
        transact 'PW=1'; get_state
        [ -n "$WAIT_VID" ] && wait_device 1 ;;
    off)
        transact 'PW=0'; get_state
        [ -n "$WAIT_VID" ] && wait_device 0 ;;
    cycle)
        transact 'PW=0'
        [ -n "$WAIT_VID" ] && wait_device 0
        sleep "$OFF_SECONDS"
        transact 'PW=1'; get_state
        [ -n "$WAIT_VID" ] && wait_device 1 ;;
esac
exit 0
