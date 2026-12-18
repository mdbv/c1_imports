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
proxy_pid=
sshd_pidfile=
chroot_dir=
sftp_user=
created_sftp_user=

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
    if [[ -n "${proxy_pid}" ]]; then
        kill -TERM "${proxy_pid}" 2>/dev/null || true
        wait "${proxy_pid}" 2>/dev/null || true
    fi
    if [[ -n "${sshd_pidfile}" && -f "${sshd_pidfile}" ]]; then
        sudo -n kill "$(cat "${sshd_pidfile}")" 2>/dev/null || true
    fi
    if [[ -n "${created_sftp_user}" ]]; then
        sudo -n userdel -f "${created_sftp_user}" 2>/dev/null || true
    fi
    if [[ -n "${chroot_dir}" ]]; then
        sudo -n rm -rf "${chroot_dir}"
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
    grep -q "xfer:use-temp-file yes" "${log}" || fail "${label}: xfer:use-temp-file was not logged"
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

# A bad deadline must exit before the lock and before any attempt.
reject_timeout() {
    local value=$1
    local slug log_dir lock_file staging start now elapsed rc logfile
    slug=$(printf '%s' "${value}" | tr -c 'A-Za-z0-9._-' _)
    log_dir="${tmpdir}/bad-${slug}/log"
    lock_file="${tmpdir}/bad-${slug}/c1get.lock"
    staging="${tmpdir}/bad-${slug}/staging"
    mkdir -p "${log_dir}"
    start=$(date +%s.%N)
    SFTP_HOST=127.0.0.1 \
    SFTP_PORT=1 \
    SFTP_USER=fakeuser \
    SFTP_PASS=fakepass \
    LOG_DIR="${log_dir}" \
    LOCAL_DIR="${tmpdir}/bad-${slug}/files" \
    STAGING_DIR="${staging}" \
    LOCK_FILE="${lock_file}" \
    SYNC_ATTEMPT_TIMEOUT="${value}" \
        bash "${script}" >"${tmpdir}/bad-${slug}/stdout" 2>"${tmpdir}/bad-${slug}/stderr" || rc=$?
    rc=${rc:-0}
    now=$(date +%s.%N)
    elapsed=$(awk -v s="${start}" -v n="${now}" 'BEGIN { printf "%.2f", n - s }')
    [[ "${rc}" -ne 0 ]] || fail "timeout '${value}' exited 0"
    if awk -v e="${elapsed}" 'BEGIN { exit !(e > 2) }'; then
        fail "timeout '${value}' took ${elapsed}s; validation should be immediate"
    fi
    logfile=$(find "${log_dir}" -maxdepth 1 -name 'sftp_sync_*.log' -type f | head -1)
    [[ -n "${logfile}" ]] || fail "timeout '${value}' wrote no log"
    grep -q "\[ERROR\] SYNC_ATTEMPT_TIMEOUT='${value}'" "${logfile}" || fail "timeout '${value}' log missing ERROR"
    if grep -q "Attempt 1 of 3" "${logfile}"; then
        fail "timeout '${value}' started an attempt"
    fi
    if grep -q "Starting SFTP" "${logfile}"; then
        fail "timeout '${value}' started the sync"
    fi
    [[ ! -e "${lock_file}" ]] || fail "timeout '${value}' took the lock"
    [[ ! -d "${staging}" ]] || fail "timeout '${value}' created the staging directory"
    echo "reject '${value}': exit ${rc} in ${elapsed}s"
}

echo "=== reject SYNC_ATTEMPT_TIMEOUT before any attempt ==="
reject_timeout 0
reject_timeout 0s
reject_timeout 0m
reject_timeout 0.0
reject_timeout bogus
reject_timeout -1

echo "=== timeout exit 127 (lftp not on PATH) ==="
nolftp="${tmpdir}/nolftp-bin"
mkdir -p "${nolftp}"
for cmd in timeout flock date mkdir dirname ln sleep grep find awk; do
    src=$(command -v "${cmd}") || fail "missing ${cmd} on PATH"
    ln -s "${src}" "${nolftp}/${cmd}"
done
[[ ! -e "${nolftp}/lftp" ]] || fail "limited PATH still contains lftp"
miss_log="${tmpdir}/miss/log"
miss_lock="${tmpdir}/miss/c1get.lock"
mkdir -p "${miss_log}"
start=$(date +%s.%N)
rc=0
PATH="${nolftp}" \
SFTP_HOST=127.0.0.1 \
SFTP_PORT=1 \
SFTP_USER=fakeuser \
SFTP_PASS=fakepass \
LOG_DIR="${miss_log}" \
LOCAL_DIR="${tmpdir}/miss/files" \
STAGING_DIR="${tmpdir}/miss/staging" \
LOCK_FILE="${miss_lock}" \
SYNC_ATTEMPT_TIMEOUT=3s \
    /usr/bin/bash "${script}" >"${tmpdir}/miss/stdout" 2>"${tmpdir}/miss/stderr" || rc=$?
rc=${rc:-0}
now=$(date +%s.%N)
elapsed=$(awk -v s="${start}" -v n="${now}" 'BEGIN { printf "%.2f", n - s }')
[[ "${rc}" -ne 0 ]] || fail "missing lftp exited 0"
if awk -v e="${elapsed}" 'BEGIN { exit !(e > 3) }'; then
    fail "missing lftp took ${elapsed}s; expected no retry sleep"
fi
log=$(find "${miss_log}" -maxdepth 1 -name 'sftp_sync_*.log' -type f | head -1)
[[ -n "${log}" ]] || fail "missing lftp wrote no log"
grep -q "Attempt 1 of 3" "${log}" || fail "missing lftp did not log attempt 1"
grep -q "exit code 127" "${log}" || fail "missing lftp did not log exit code 127"
grep -q "not retrying" "${log}" || fail "missing lftp did not say it would not retry"
if grep -q "Attempt 2 of 3" "${log}"; then
    fail "missing lftp started attempt 2"
fi
if grep -q "retrying in" "${log}"; then
    fail "missing lftp slept and retried"
fi
echo "missing lftp: exit ${rc} in ${elapsed}s"
echo "----- missing lftp log -----"
cat "${log}"
log=

# publish_files must copy real files and leave lftp's .in.* partials behind.
echo "=== publish_files skips .in.* partials ==="
pub_stage="${tmpdir}/publish/staging"
pub_dest="${tmpdir}/publish/files"
pub_log="${tmpdir}/publish/publish.log"
mkdir -p "${pub_stage}/sub" "${pub_dest}"
printf 'hello\n' > "${pub_stage}/notes.txt"
printf 'partial\n' > "${pub_stage}/.in.notes.txt"
printf 'keep\n' > "${pub_stage}/sub/keep.txt"
printf 'partial\n' > "${pub_stage}/sub/.in.other.dat"
printf 'stale\n' > "${pub_dest}/.in.already.dat"
: > "${pub_log}"
bash --noprofile --norc -c '
set -u
eval "$(awk "
  /^log\(\)/ || /^publish_files\(\)/ {capture=1}
  capture {print}
  capture && /^}$/ {capture=0}
" "$1")"
LOG_FILE=$3
publish_files "$2" "$4"
' _ "${script}" "${pub_stage}" "${pub_log}" "${pub_dest}" || fail "publish_files failed"
[[ -f "${pub_dest}/notes.txt" ]] || fail "publish_files did not publish notes.txt"
[[ -f "${pub_dest}/sub/keep.txt" ]] || fail "publish_files did not publish sub/keep.txt"
cmp -s "${pub_stage}/notes.txt" "${pub_dest}/notes.txt" || fail "published notes.txt differs"
cmp -s "${pub_stage}/sub/keep.txt" "${pub_dest}/sub/keep.txt" || fail "published keep.txt differs"
if find "${pub_dest}" -name '.in.*' | grep -q .; then
    find "${pub_dest}" -name '.in.*' >&2
    fail "publish_files published a .in.* partial"
fi
echo "publish_files: published notes.txt and sub/keep.txt, ignored .in.*"

# A killed mirror must not leave the final name. lftp writes .in.<basename>
# and renames it only when the transfer finishes. Opt in: this creates a
# local user and starts sshd.
echo "=== killed transfer leaves no final file ==="
if [[ "${C1_TEST_PRIVILEGED:-}" != 1 ]]; then
    echo "SKIP temp-file: set C1_TEST_PRIVILEGED=1 to run the sshd/c1sftp case"
elif [[ ! -x /usr/sbin/sshd ]] || ! sudo -n true 2>/dev/null; then
    echo "SKIP temp-file: sshd or passwordless sudo is not available"
elif id -u c1sftp >/dev/null 2>&1; then
    echo "FAIL: user c1sftp already exists; refusing to delete or reuse it" >&2
    exit 1
else
    chroot_dir=$(sudo -n mktemp -d /home/c1sftp-root.XXXXXX) || fail "could not create a root-owned chroot"
    sudo -n mkdir -p "${chroot_dir}/incoming" /run/sshd
    sudo -n chown root:root "${chroot_dir}"
    sudo -n chmod 755 "${chroot_dir}"
    sudo -n dd if=/dev/urandom of="${chroot_dir}/incoming/payload.dat" bs=1024 count=2048 status=none
    sudo -n useradd -M -d /incoming -s /usr/sbin/nologin c1sftp || fail "could not create user c1sftp"
    created_sftp_user=c1sftp
    sftp_user=c1sftp
    sudo -n chown -R "${sftp_user}:${sftp_user}" "${chroot_dir}/incoming"
    echo "${sftp_user}:fakepass" | sudo -n chpasswd
    ssh-keygen -t ed25519 -f "${tmpdir}/hostkey" -N '' -q
    sshd_port=$(python3 - << 'PY'
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
)
    sshd_pidfile="${tmpdir}/sshd.pid"
    cat > "${tmpdir}/sshd_config" << EOF
Port ${sshd_port}
ListenAddress 127.0.0.1
HostKey ${tmpdir}/hostkey
PidFile ${sshd_pidfile}
PasswordAuthentication yes
KbdInteractiveAuthentication no
UsePAM yes
PermitRootLogin no
AllowUsers ${sftp_user}
ChrootDirectory ${chroot_dir}
Subsystem sftp internal-sftp
StrictModes no
PubkeyAuthentication no
PrintMotd no
EOF
    sudo -n /usr/sbin/sshd -f "${tmpdir}/sshd_config" || fail "sshd did not start"
    python3 - "${tmpdir}/proxyport" "${sshd_port}" << 'PY' &
import socket, sys, threading, time
listen = socket.socket()
listen.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
listen.bind(("127.0.0.1", 0))
listen.listen(8)
with open(sys.argv[1], "w", encoding="ascii") as handle:
    handle.write(str(listen.getsockname()[1]))
upstream_port = int(sys.argv[2])

def relay(src, dst, slow):
    sent = 0
    try:
        while True:
            data = src.recv(512)
            if not data:
                break
            dst.sendall(data)
            sent += len(data)
            if slow and sent > 8000:
                time.sleep(0.02)
    except Exception:
        pass

def handle(client):
    upstream = socket.create_connection(("127.0.0.1", upstream_port))
    threading.Thread(target=relay, args=(client, upstream, False), daemon=True).start()
    relay(upstream, client, True)

while True:
    client, _addr = listen.accept()
    threading.Thread(target=handle, args=(client,), daemon=True).start()
PY
    proxy_pid=$!
    for _ in $(seq 1 50); do
        [[ -s "${tmpdir}/proxyport" ]] && break
        sleep 0.05
    done
    proxy_port=$(cat "${tmpdir}/proxyport")
    [[ -n "${proxy_port}" ]] || fail "throttle proxy did not bind"
    tf_log="${tmpdir}/tempfile/log"
    tf_stage="${tmpdir}/tempfile/staging"
    mkdir -p "${tf_log}" "${tmpdir}/tempfile/files" "${tf_stage}"
    SFTP_HOST=127.0.0.1 \
    SFTP_PORT="${proxy_port}" \
    SFTP_USER="${sftp_user}" \
    SFTP_PASS=fakepass \
    SFTP_REMOTE_DIR=. \
    LOG_DIR="${tf_log}" \
    LOCAL_DIR="${tmpdir}/tempfile/files" \
    STAGING_DIR="${tf_stage}" \
    LOCK_FILE="${tmpdir}/tempfile/c1get.lock" \
    SYNC_ATTEMPT_TIMEOUT=4s \
        bash "${script}" >"${tmpdir}/tempfile/stdout" 2>"${tmpdir}/tempfile/stderr" &
    sync_pid=$!
    start=$(date +%s.%N)
    saw_temp=0
    saw_124=0
    while true; do
        now=$(date +%s.%N)
        elapsed=$(awk -v s="${start}" -v n="${now}" 'BEGIN { printf "%.2f", n - s }')
        if [[ "${saw_temp}" -eq 0 ]] && find "${tf_stage}" -name '.in.payload.dat' | grep -q .; then
            saw_temp=1
        fi
        log=$(find "${tf_log}" -maxdepth 1 -name 'sftp_sync_*.log' -type f | head -1)
        if [[ -n "${log}" ]] && grep -q "failed with exit code 124" "${log}"; then
            saw_124=1
        fi
        if [[ "${saw_temp}" -eq 1 && "${saw_124}" -eq 1 ]]; then
            break
        fi
        if ! kill -0 "${sync_pid}" 2>/dev/null; then
            fail "temp-file: sync exited before a killed transfer (${elapsed}s)"
        fi
        if awk -v e="${elapsed}" 'BEGIN { exit !(e > 20) }'; then
            echo "staging:" >&2
            find "${tf_stage}" -printf '%s %f\n' >&2 || true
            fail "temp-file: no killed partial within 20s (temp=${saw_temp} exit124=${saw_124})"
        fi
        sleep 0.05
    done
    if find "${tf_stage}" -name 'payload.dat' | grep -q .; then
        find "${tf_stage}" -printf '%s %f\n' >&2
        fail "temp-file: killed transfer left payload.dat under its final name"
    fi
    grep -q "xfer:use-temp-file yes" "${log}" || fail "temp-file: setting was not logged"
    echo "temp-file: .in.payload.dat present, payload.dat absent, exit 124 in ${elapsed}s"
    echo "----- temp-file staging -----"
    find "${tf_stage}" -printf '%s %f\n' | sort
    kill -TERM "${sync_pid}" 2>/dev/null || true
    wait "${sync_pid}" 2>/dev/null || true
    sync_pid=
    kill -TERM "${proxy_pid}" 2>/dev/null || true
    wait "${proxy_pid}" 2>/dev/null || true
    proxy_pid=
    pkill -f "sftp://127.0.0.1:${proxy_port}" 2>/dev/null || true
    sudo -n kill "$(cat "${sshd_pidfile}")" 2>/dev/null || true
    sshd_pidfile=
    sudo -n userdel -f "${created_sftp_user}" 2>/dev/null || true
    created_sftp_user=
    sftp_user=
    sudo -n rm -rf "${chroot_dir}"
    chroot_dir=
    log=
fi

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
