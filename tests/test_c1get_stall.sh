#!/usr/bin/env bash
# A stalled SFTP connection must fail the attempt and start the next one.
# Fake host and credentials only. No real SFTP server.
set -u

root=$(cd "$(dirname "$0")/.." && pwd)
script="${root}/scripts/c1get.sh"

command -v timeout >/dev/null || { echo "FAIL: coreutils timeout is required" >&2; exit 1; }
command -v lftp >/dev/null || { echo "FAIL: lftp is required" >&2; exit 1; }
command -v flock >/dev/null || { echo "FAIL: flock is required" >&2; exit 1; }
command -v python3 >/dev/null || { echo "FAIL: python3 is required" >&2; exit 1; }

tmpdir=$(mktemp -d)
listener_pid=
sync_pid=
port=
syn_port=
log=

cleanup() {
    local rc=$?
    if [[ -n "${sync_pid}" ]]; then
        kill -TERM "${sync_pid}" 2>/dev/null || true
        wait "${sync_pid}" 2>/dev/null || true
    fi
    if [[ -n "${listener_pid}" ]]; then
        kill -TERM "${listener_pid}" 2>/dev/null || true
        wait "${listener_pid}" 2>/dev/null || true
    fi
    if [[ -n "${port}" ]]; then
        pkill -f "sftp://127.0.0.1:${port}" 2>/dev/null || true
        pkill -f " -p ${port} " 2>/dev/null || true
    fi
    if [[ -n "${syn_port}" ]]; then
        sudo -n iptables -D OUTPUT -p tcp -d 127.0.0.1 --dport "${syn_port}" -j DROP 2>/dev/null || true
        pkill -f "sftp://127.0.0.1:${syn_port}" 2>/dev/null || true
        pkill -f " -p ${syn_port} " 2>/dev/null || true
    fi
    rm -rf "${tmpdir}"
    exit "${rc}"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $*" >&2
    if [[ -n "${log}" && -f "${log}" ]]; then
        echo "----- log -----" >&2
        cat "${log}" >&2
    fi
    exit 1
}

# /proc entries vanish while we scan. Hide the shell's "No such file" race.
read_cmd() {
    local pid=$1
    { tr '\0' ' ' < "/proc/${pid}/cmdline"; } 2>/dev/null || true
}

# True when any lftp/ssh child still has the flock fd open.
child_holds_lock() {
    local lock_real=$1 pid fd target cmd
    lock_real=$(realpath "${lock_real}")
    for pid_dir in /proc/[0-9]*; do
        pid=${pid_dir#/proc/}
        cmd=$(read_cmd "${pid}")
        case "${cmd}" in
            *lftp*|*timeout*|*'sh -c ssh'*|*'ssh -a'*) ;;
            *) continue ;;
        esac
        for fd in "/proc/${pid}/fd"/*; do
            target=$(readlink "${fd}" 2>/dev/null || true)
            [[ -z "${target}" ]] && continue
            if [[ "${target}" == "${lock_real}" ]]; then
                echo "${pid} ${cmd}"
                return 0
            fi
        done
    done
    return 1
}

# lftp, its sh -c wrapper, ssh, or timeout, still tied to this port.
transport_for_port() {
    local want=$1 pid cmd found=1
    for pid_dir in /proc/[0-9]*; do
        pid=${pid_dir#/proc/}
        cmd=$(read_cmd "${pid}")
        case "${cmd}" in
            *" -p ${want} "*|*"sftp://127.0.0.1:${want}"*)
                echo "${pid} ${cmd}"
                found=0
                ;;
        esac
    done
    return "${found}"
}

# The ssh lftp exec'd, not the same text buried in lftp's -e argument.
real_ssh_for_port() {
    local want=$1 pid cmd
    for pid_dir in /proc/[0-9]*; do
        pid=${pid_dir#/proc/}
        cmd=$(read_cmd "${pid}")
        case "${cmd}" in
            "ssh "*" -p ${want} "*)
                echo "${pid} ${cmd}"
                return 0
                ;;
        esac
    done
    return 1
}

# Run c1get.sh against a black hole. Prints seconds from start until attempt 2.
# $1 is a label, $2 is SFTP_PORT. Caller sets up the network failure.
run_attempt() {
    local label=$1 sftp_port=$2
    local log_dir="${tmpdir}/${label}/log"
    local lock_file="${tmpdir}/${label}/c1get.lock"
    local start now elapsed found_fail
    mkdir -p "${log_dir}" "${tmpdir}/${label}/files" "${tmpdir}/${label}/staging"

    SFTP_HOST=127.0.0.1 \
    SFTP_PORT="${sftp_port}" \
    SFTP_USER=fakeuser \
    SFTP_PASS=fakepass \
    SFTP_REMOTE_DIR=/incoming \
    LOG_DIR="${log_dir}" \
    LOCAL_DIR="${tmpdir}/${label}/files" \
    STAGING_DIR="${tmpdir}/${label}/staging" \
    LOCK_FILE="${lock_file}" \
    SYNC_ATTEMPT_TIMEOUT=3s \
        bash "${script}" >"${tmpdir}/${label}/stdout" 2>"${tmpdir}/${label}/stderr" &
    sync_pid=$!
    start=$(date +%s.%N)
    log=
    found_fail=0
    saw_ssh=0

    while true; do
        now=$(date +%s.%N)
        elapsed=$(awk -v s="${start}" -v n="${now}" 'BEGIN { printf "%.2f", n - s }')
        log=$(find "${log_dir}" -maxdepth 1 -name 'sftp_sync_*.log' -type f | head -1)
        if [[ "${saw_ssh}" -eq 0 ]]; then
            ssh_line=$(real_ssh_for_port "${sftp_port}" || true)
            if [[ "${ssh_line}" == "ssh -a -x -o ConnectTimeout=20"* || "${ssh_line}" == *" ssh -a -x -o ConnectTimeout=20"* ]]; then
                saw_ssh=1
                if held=$(child_holds_lock "${lock_file}"); then
                    echo "${held}" >&2
                    fail "${label}: child inherited the lock fd"
                fi
            fi
        fi
        if [[ -n "${log}" && "${found_fail}" -eq 0 ]] && grep -q "failed with exit code" "${log}"; then
            found_fail=1
            # lftp's ssh is in its own session. Give the pty hangup a moment,
            # then the retry sleep (5s) is still running, so attempt 2 has not started.
            sleep 0.4
            if transport_for_port "${sftp_port}" >/dev/null; then
                echo "transport still running after the failed attempt:" >&2
                transport_for_port "${sftp_port}" >&2 || true
                fail "${label}: ssh survived the failed attempt"
            fi
            if held=$(child_holds_lock "${lock_file}"); then
                echo "${held}" >&2
                fail "${label}: a child still holds the lock fd"
            fi
        fi
        if [[ -n "${log}" ]] && grep -q "Attempt 2 of 3" "${log}"; then
            break
        fi
        if ! kill -0 "${sync_pid}" 2>/dev/null; then
            fail "${label}: sync exited before attempt 2 (${elapsed}s)"
        fi
        if awk -v e="${elapsed}" 'BEGIN { exit !(e > 20) }'; then
            fail "${label}: did not reach attempt 2 within 20s (waited ${elapsed}s)"
        fi
        sleep 0.2
    done

    now=$(date +%s.%N)
    elapsed=$(awk -v s="${start}" -v n="${now}" 'BEGIN { printf "%.2f", n - s }')
    [[ "${saw_ssh}" -eq 1 ]] || fail "${label}: never saw ssh -a -x -o ConnectTimeout=20 (stall was not exercised)"
    grep -q "Attempt 1 of 3" "${log}" || fail "${label}: missing Attempt 1 of 3"
    grep -q "failed with exit code 124" "${log}" || fail "${label}: expected exit code 124"
    grep -q "124 means the attempt hit the SYNC_ATTEMPT_TIMEOUT deadline" "${log}" || fail "${label}: missing explanation of exit code 124"
    grep -q "net:timeout 30" "${log}" || fail "${label}: net:timeout was not logged"
    grep -q "net:max-retries 2" "${log}" || fail "${label}: net:max-retries was not logged"
    grep -q "ConnectTimeout=20" "${log}" || fail "${label}: ConnectTimeout was not logged"
    grep -q -- "--only-newer --delete" "${log}" || fail "${label}: mirror flags changed"
    if grep -q "fakepass" "${log}"; then
        fail "${label}: password leaked into the log"
    fi
    if awk -v e="${elapsed}" 'BEGIN { exit !(e < 6) }'; then
        fail "${label}: reached attempt 2 in ${elapsed}s, which is too fast for a real stall"
    fi

    echo "${label}: reached attempt 2 in ${elapsed}s"
    echo "----- ${label} log -----"
    cat "${log}"

    # Attempt 2 is in flight. timeout is its own process group, so stopping
    # the script does not signal it. The lock must already be free of children.
    kill -TERM "${sync_pid}" 2>/dev/null || true
    wait "${sync_pid}" 2>/dev/null || true
    sync_pid=
    sleep 0.3
    if held=$(child_holds_lock "${lock_file}"); then
        echo "${held}" >&2
        fail "${label}: a child held the lock after the script exited"
    fi
    if ! flock -n "${lock_file}" -c true; then
        fail "${label}: lock still held after the sync stopped"
    fi
    while read -r pid _rest; do
        [[ -n "${pid}" ]] && kill -TERM "${pid}" 2>/dev/null || true
    done < <(transport_for_port "${sftp_port}" || true)
    sleep 0.4
    while read -r pid _rest; do
        [[ -n "${pid}" ]] && kill -KILL "${pid}" 2>/dev/null || true
    done < <(transport_for_port "${sftp_port}" || true)
    sleep 0.2
    if transport_for_port "${sftp_port}" >/dev/null; then
        fail "${label}: transport could not be stopped"
    fi
    echo "${label}: lock released, no ssh left"
}

echo "=== stalled handshake (accept, no SSH banner) ==="
python3 - "${tmpdir}/port" << 'PY' &
import socket
import sys
path = sys.argv[1]
server = socket.socket()
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind(("127.0.0.1", 0))
server.listen(64)
with open(path, "w", encoding="ascii") as handle:
    handle.write(str(server.getsockname()[1]))
held = []
while True:
    conn, _addr = server.accept()
    held.append(conn)
PY
listener_pid=$!
for _ in $(seq 1 50); do
    [[ -s "${tmpdir}/port" ]] && break
    sleep 0.05
done
port=$(cat "${tmpdir}/port")
[[ -n "${port}" ]] || fail "listener did not bind"
run_attempt "stall" "${port}"
kill -TERM "${listener_pid}" 2>/dev/null || true
wait "${listener_pid}" 2>/dev/null || true
listener_pid=

echo "=== SYN drop ==="
if ! sudo -n iptables -L OUTPUT >/dev/null 2>&1; then
    echo "SKIP syn-drop: iptables OUTPUT is not available"
else
    syn_port=$(python3 - << 'PY'
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
)
    if ! sudo -n iptables -I OUTPUT -p tcp -d 127.0.0.1 --dport "${syn_port}" -j DROP; then
        echo "SKIP syn-drop: could not install an iptables DROP rule"
        syn_port=
    else
        run_attempt "syn-drop" "${syn_port}"
        sudo -n iptables -D OUTPUT -p tcp -d 127.0.0.1 --dport "${syn_port}" -j DROP
        syn_port=
    fi
fi

echo "PASS"
