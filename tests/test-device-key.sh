#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
SANDBOX=$(mktemp -d "${TMPDIR:-/tmp}/device-key-test.XXXXXX")
trap 'rm -rf "$SANDBOX"' EXIT HUP INT TERM

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

assert_file_mode() {
	actual=$(stat -c '%a' "$1")
	[ "$actual" = "$2" ] || fail "expected mode $2 on $1, got $actual"
}

mkdir -p "$SANDBOX/bin" "$SANDBOX/etc/dropbear" "$SANDBOX/tmp"
sed \
	-e "s|^KEYDIR=.*$|KEYDIR=$SANDBOX/tmp/device-key|" \
	-e "s|^STATEDIR=.*$|STATEDIR=$SANDBOX/etc/device-key|" \
	-e "s|^AUTH=.*$|AUTH=$SANDBOX/etc/dropbear/authorized_keys|" \
	-e "s|/etc/shadow|$SANDBOX/etc/shadow|g" \
	"$ROOT/root/usr/sbin/device-key" > "$SANDBOX/device-key"
chmod 755 "$SANDBOX/device-key"

# The CLI must use exclusive creation for password files (so an existing
# symlink cannot be followed by the privileged LuCI process).
grep -Fq 'nixio.open_flags("wronly", "creat", "excl")' "$ROOT/luasrc/controller/device_key.lua" \
	|| fail "controller does not use exclusive password-file creation"

cat > "$SANDBOX/bin/ssh-keygen" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-q" ]; then
	shift
	keyfile=
	while [ "$#" -gt 0 ]; do
		if [ "$1" = "-f" ]; then
			shift
			keyfile=$1
		fi
		shift
	done
	[ -n "$keyfile" ] || exit 1
	printf '%s\n' '-----BEGIN OPENSSH PRIVATE KEY-----' 'fixture-key' '-----END OPENSSH PRIVATE KEY-----' > "$keyfile"
	printf '%s\n' 'ssh-ed25519 AAAATEST device-key@test-router' > "$keyfile.pub"
	exit 0
fi
if [ "${1:-}" = "-lf" ]; then
	echo '256 SHA256:test-fingerprint fixture (ED25519)'
	exit 0
fi
exit 1
EOF
chmod 755 "$SANDBOX/bin/ssh-keygen"
PATH="$SANDBOX/bin:$PATH"
export PATH

# setkeys replaces atomically and preserves the requested content and mode.
printf '%s\n' 'ssh-ed25519 AAAAMANUAL manual@test-router' > "$SANDBOX/keys.txt"
result=$("$SANDBOX/device-key" setkeys < "$SANDBOX/keys.txt")
[ "$result" = "saved" ] || fail "setkeys did not report success"
cmp -s "$SANDBOX/keys.txt" "$SANDBOX/etc/dropbear/authorized_keys" || fail "setkeys changed key content"
assert_file_mode "$SANDBOX/etc/dropbear/authorized_keys" 600
printf '%s\n' 'ssh-ed25519 AAAANOTE manual note device-key@mentioned-in-comment' >> "$SANDBOX/etc/dropbear/authorized_keys"

# Generation preserves manual keys, replaces only its own marker, and writes
# a pending private key plus public metadata.
printf '%s\n' 'ssh-ed25519 AAAAOLD device-key@old-router' >> "$SANDBOX/etc/dropbear/authorized_keys"
result=$("$SANDBOX/device-key" gen)
[ "$result" = "generated" ] || fail "gen did not report success"
grep -q 'AAAAMANUAL' "$SANDBOX/etc/dropbear/authorized_keys" || fail "gen removed a manual key"
grep -q 'AAAANOTE' "$SANDBOX/etc/dropbear/authorized_keys" || fail "gen removed a manual key whose comment mentions the marker"
grep -q 'AAAATEST device-key@test-router' "$SANDBOX/etc/dropbear/authorized_keys" || fail "gen omitted the new key"
if grep -q 'AAAAOLD' "$SANDBOX/etc/dropbear/authorized_keys"; then fail "gen kept the previous device key"; fi
[ -s "$SANDBOX/tmp/device-key/id_ed25519" ] || fail "gen did not create a pending private key"
[ -s "$SANDBOX/etc/device-key/pub" ] || fail "gen did not save the public key"
grep -q '^fingerprint=SHA256:test-fingerprint$' "$SANDBOX/etc/device-key/meta" || fail "gen did not save fingerprint metadata"
assert_file_mode "$SANDBOX/etc/device-key/pub" 600
assert_file_mode "$SANDBOX/etc/device-key/meta" 600

# Claim prints the key and deletes the only device-side private-key copy.
claimed=$("$SANDBOX/device-key" claim 2> "$SANDBOX/claim.stderr")
printf '%s\n' "$claimed" | grep -q '^-----BEGIN OPENSSH PRIVATE KEY-----$' || fail "claim did not return the private key"
[ ! -e "$SANDBOX/tmp/device-key/id_ed25519" ] || fail "claim left the private key on disk"
grep -q '^claimed$' "$SANDBOX/claim.stderr" || fail "claim did not signal completion"

# Revoke removes only plugin-managed keys and leaves manual authorization.
result=$("$SANDBOX/device-key" revoke)
[ "$result" = "revoked" ] || fail "revoke did not report success"
printf '%s\n' 'ssh-ed25519 AAAAMANUAL manual@test-router' > "$SANDBOX/expected-keys"
printf '%s\n' 'ssh-ed25519 AAAANOTE manual note device-key@mentioned-in-comment' >> "$SANDBOX/expected-keys"
cmp -s "$SANDBOX/expected-keys" "$SANDBOX/etc/dropbear/authorized_keys" || fail "revoke did not preserve only the manual key"
[ ! -e "$SANDBOX/etc/device-key/pub" ] || fail "revoke left public-key metadata"
status=$("$SANDBOX/device-key" status)
printf '%s\n' "$status" | grep -q '^state=fresh$' || fail "status mistook a manual comment for a plugin key"

# Password validation accepts all documented crypt formats (including SHA
# rounds), rejects a wrong password and fails closed for unsupported/empty
# shadow hashes. All files are sandboxed by the temporary helper copy.
password='correct horse battery staple'
check_password_hash() {
	algorithm=$1
	salt=$2
	label=$3
	hash=$(printf '%s\n' "$password" | openssl passwd "$algorithm" -salt "$salt" -stdin)
	printf 'root:%s:20000:0:99999:7:::\n' "$hash" > "$SANDBOX/etc/shadow"
	printf '%s' "$password" > "$SANDBOX/password"
	result=$("$SANDBOX/device-key" checkpw "$SANDBOX/password")
	[ "$result" = "ok" ] || fail "checkpw rejected $label hash"
	[ ! -e "$SANDBOX/password" ] || fail "checkpw did not remove the supplied password file"
}
check_password_hash -1 test-salt 'MD5'
check_password_hash -5 'rounds=12000$test-salt' 'SHA-256 rounds'
check_password_hash -6 'rounds=12000$test-salt' 'SHA-512 rounds'

hash=$(printf '%s\n' "$password" | openssl passwd -6 -salt 'rounds=12000$test-salt' -stdin)
printf 'root:%s:20000:0:99999:7:::\n' "$hash" > "$SANDBOX/etc/shadow"
printf '%s' 'incorrect password' > "$SANDBOX/password"
if "$SANDBOX/device-key" checkpw "$SANDBOX/password" >/dev/null 2>&1; then fail "checkpw accepted an incorrect password"; fi
[ ! -e "$SANDBOX/password" ] || fail "checkpw did not remove a failed password file"
printf 'root:$y$j9T$unsupported-hash:20000:0:99999:7:::\n' > "$SANDBOX/etc/shadow"
printf '%s' "$password" > "$SANDBOX/password"
if "$SANDBOX/device-key" checkpw "$SANDBOX/password" >/dev/null 2>&1; then fail "checkpw accepted an unsupported hash"; fi
printf 'root::20000:0:99999:7:::\n' > "$SANDBOX/etc/shadow"
printf '%s' "$password" > "$SANDBOX/password"
if "$SANDBOX/device-key" checkpw "$SANDBOX/password" >/dev/null 2>&1; then fail "checkpw accepted an empty root hash"; fi

echo "PASS: device-key helper regression tests"
