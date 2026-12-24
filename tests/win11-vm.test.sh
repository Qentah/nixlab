#!/usr/bin/env bash
# Tests hors ligne : virsh, virt-install, xorriso et curl sont simulés.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/win11-vm.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() {
  echo "ÉCHEC : $*" >&2
  exit 1
}

assert_contains() {
  [[ "$1" == *"$2"* ]] || fail "« $2 » absent de : $1"
}

assert_file() {
  [[ -f "$1" ]] || fail "fichier absent : $1"
}

assert_mode() {
  local got
  got="$(stat -c '%a' "$1")"
  [[ "$got" == "$2" ]] || fail "mode de $1 : $got au lieu de $2"
}

mkdir -p "$TMP/bin"

cat > "$TMP/bin/virsh" <<'EOF'
#!/usr/bin/env bash
printf 'virsh %s\n' "$*" >> "$TEST_LOG"
if [[ "${1:-}" == "-c" && "${2:-}" == "qemu:///system" ]]; then
  shift 2
fi
case "${1:-}" in
  dominfo) [[ -n "${FAKE_VM_EXISTS:-}" ]] ;;
  net-info) [[ -n "${FAKE_NET_EXISTS:-}" ]] ;;
  net-define) cp "$2" "$TEST_CASE/network.xml" ;;
  net-autostart|net-start) ;;
esac
EOF

cat > "$TMP/bin/virt-install" <<'EOF'
#!/usr/bin/env bash
printf 'virt-install\n' >> "$TEST_LOG"
printf '%s\n' "$@" >> "$TEST_LOG"
EOF

cat > "$TMP/bin/xorriso" <<'EOF'
#!/usr/bin/env bash
printf 'xorriso %s\n' "$*" >> "$TEST_LOG"
out=""
prev=""
for arg in "$@"; do
  if [[ "$prev" == "-o" || "$prev" == "--output" ]]; then
    out="$arg"
  fi
  prev="$arg"
done
[[ -n "$out" ]] && printf 'FAKEISO' > "$out"
EOF

cat > "$TMP/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >> "$TEST_LOG"
out=""
prev=""
for arg in "$@"; do
  if [[ "$prev" == "-o" || "$prev" == "--output" ]]; then
    out="$arg"
  fi
  prev="$arg"
done
[[ -n "$out" ]] && printf 'FAKEVIRTIO' > "$out"
EOF

chmod +x "$TMP/bin/virsh" "$TMP/bin/virt-install" "$TMP/bin/xorriso" "$TMP/bin/curl"

new_case() {
  TEST_CASE="$TMP/$1"
  TEST_LOG="$TEST_CASE/calls.log"
  export TEST_CASE TEST_LOG
  mkdir -p "$TEST_CASE/kit" "$TEST_CASE/images" "$TEST_CASE/ovmf/FV"
  : > "$TEST_CASE/win11.iso"
  printf 'virtio' > "$TEST_CASE/kit/virtio-win.iso"
  : > "$TEST_CASE/ovmf/FV/OVMF_CODE.fd"
  : > "$TEST_CASE/ovmf/FV/OVMF_VARS.fd"
  : > "$TEST_LOG"
  export WIN11_OVMF_DIR="$TEST_CASE/ovmf"
  export WIN11_IMAGES_DIR="$TEST_CASE/images"
  export WIN11_USER=testuser
  export WIN11_PASSWORD=TestPass12345
  export WIN11_PRODUCT_KEY=AAAAA-BBBBB-CCCCC-DDDDD-EEEEE
  export WIN11_COMPUTER_NAME=NIXTEST
  unset FAKE_VM_EXISTS FAKE_NET_EXISTS WIN11_VIRTIO_URL
}

run_default() {
  PATH="$TMP/bin:$PATH" bash "$SCRIPT" --kit "$TEST_CASE/kit" --name test-vm "$@"
}

arg_after() {
  grep -A1 -Fx -- "$1" "$TEST_LOG" | sed -n '2p'
}

echo 'Test : --help'
help_output="$(bash "$SCRIPT" --help)"
assert_contains "$help_output" "Usage:"

echo 'Test : ISO absente'
new_case missing-iso
if run_default "$TEST_CASE/absente.iso" > "$TEST_CASE/out" 2>&1; then
  fail "le script aurait dû refuser une ISO absente"
fi
assert_contains "$(cat "$TEST_CASE/out")" "ISO"
[[ ! -s "$TEST_LOG" ]] || fail "aucune commande ne devait être appelée"

echo 'Test : création nominale'
new_case nominal
output="$(run_default --vcpus 3 --memory 3072 "$TEST_CASE/win11.iso")"
assert_contains "$output" "test-vm"
assert_file "$TEST_CASE/kit/autounattend.xml"
assert_file "$TEST_CASE/kit/autounattend.iso"
assert_file "$TEST_CASE/kit/.winpass"
assert_mode "$TEST_CASE/kit/autounattend.xml" 600
assert_mode "$TEST_CASE/kit/.winpass" 600
[[ "$(cat "$TEST_CASE/kit/.winpass")" == "TestPass12345" ]] || fail "mot de passe non enregistré"

xml="$(cat "$TEST_CASE/kit/autounattend.xml")"
assert_contains "$xml" '<settings pass="windowsPE">'
assert_contains "$xml" '<settings pass="specialize">'
assert_contains "$xml" '<settings pass="oobeSystem">'
assert_contains "$xml" '<Name>testuser</Name>'
assert_contains "$xml" '<ComputerName>NIXTEST</ComputerName>'
assert_contains "$xml" '<Value>TestPass12345</Value>'
assert_contains "$xml" '<Key>AAAAA-BBBBB-CCCCC-DDDDD-EEEEE</Key>'
[[ "$xml" != *"__PASSWORD__"* && "$xml" != *"__USERNAME__"* && "$xml" != *"__PRODUCT_KEY__"* ]] || fail "placeholder restant"
[[ "$xml" != *'pass="***"'* ]] || fail "passes de configuration non résolues"

log="$(cat "$TEST_LOG")"
assert_contains "$log" "-as mkisofs -J -r -V AUTOUNATTEND"
assert_contains "$log" "virsh -c qemu:///system net-define"
assert_contains "$log" "virsh -c qemu:///system net-autostart default"
assert_contains "$log" "virsh -c qemu:///system net-start default"
assert_contains "$(cat "$TEST_CASE/network.xml")" "<name>default</name>"
assert_contains "$(cat "$TEST_CASE/network.xml")" "<ip address='192.168.122.1'"
assert_contains "$log" "loader=$TEST_CASE/ovmf/FV/OVMF_CODE.fd,loader_ro=yes,loader_type=pflash,nvram_template=$TEST_CASE/ovmf/FV/OVMF_VARS.fd"
[[ "$(arg_after --tpm)" == "backend.type=emulator,backend.version=2.0,model=tpm-crb" ]] || fail "--tpm non transmis"
assert_contains "$log" "path=$TEST_CASE/images/test-vm.qcow2,size=64,format=qcow2,bus=sata,cache=writeback"
assert_contains "$log" "path=$TEST_CASE/kit/virtio-win.iso,device=cdrom"
assert_contains "$log" "path=$TEST_CASE/kit/autounattend.iso,device=cdrom"
[[ "$(arg_after --network)" == "network=default,model=e1000e" ]] || fail "--network non transmis"
[[ "$(arg_after --osinfo)" == "win11" ]] || fail "--osinfo non transmis"
[[ "$(arg_after --machine)" == "q35" ]] || fail "--machine non transmis"
assert_contains "$log" "--noautoconsole"
[[ "$(arg_after --vcpus)" == "3" ]] || fail "--vcpus non transmis"
[[ "$(arg_after --memory)" == "3072" ]] || fail "--memory non transmis"
[[ "$(grep -c '^--cdrom$' "$TEST_LOG")" == "1" ]] || fail "une seule ISO Windows attendue"
[[ "$(grep -c 'device=cdrom$' "$TEST_LOG")" == "2" ]] || fail "deux CD-ROM attendus en plus de l'ISO"

echo 'Test : VM déjà existante'
new_case existing
export FAKE_VM_EXISTS=1
printf 'sentinel' > "$TEST_CASE/kit/autounattend.xml"
if run_default "$TEST_CASE/win11.iso" > "$TEST_CASE/out" 2>&1; then
  fail "le script aurait dû refuser une VM existante"
fi
assert_contains "$(cat "$TEST_CASE/out")" "existe déjà"
[[ "$(cat "$TEST_CASE/kit/autounattend.xml")" == "sentinel" ]] || fail "le kit a été modifié"
[[ "$(cat "$TEST_LOG")" != *"virt-install"* ]] || fail "virt-install ne devait pas être appelé"

echo 'Test : réseau déjà existant'
new_case existing-net
export FAKE_NET_EXISTS=1
run_default "$TEST_CASE/win11.iso" > /dev/null
[[ "$(cat "$TEST_LOG")" != *"net-define"* ]] || fail "le réseau ne devait pas être redéfini"
assert_contains "$(cat "$TEST_LOG")" "virsh -c qemu:///system net-start default"

echo 'Test : mot de passe généré et virtio-win téléchargé'
new_case defaults
unset WIN11_PASSWORD WIN11_USER WIN11_PRODUCT_KEY WIN11_COMPUTER_NAME
rm "$TEST_CASE/kit/virtio-win.iso"
run_default "$TEST_CASE/win11.iso" > /dev/null
pw="$(cat "$TEST_CASE/kit/.winpass")"
[[ "$pw" =~ ^[0-9a-f]{48}$ ]] || fail "mot de passe généré inattendu : $pw"
assert_contains "$(cat "$TEST_CASE/kit/autounattend.xml")" "<Value>$pw</Value>"
assert_contains "$(cat "$TEST_LOG")" "curl --fail --location --retry 3 --output $TEST_CASE/kit/virtio-win.iso.part https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso"
assert_file "$TEST_CASE/kit/virtio-win.iso"
assert_contains "$(cat "$TEST_CASE/kit/autounattend.xml")" '<Name>qenta</Name>'
assert_contains "$(cat "$TEST_CASE/kit/autounattend.xml")" '<ComputerName>NIXWIN</ComputerName>'
[[ "$(arg_after --vcpus)" == "4" ]] || fail "4 vCPU attendus par défaut"
[[ "$(arg_after --memory)" == "4096" ]] || fail "4096 Mio attendus par défaut"

echo 'Test : mot de passe invalide refusé'
new_case invalid-password
export WIN11_PASSWORD='bad&password'
if run_default "$TEST_CASE/win11.iso" > "$TEST_CASE/out" 2>&1; then
  fail "un mot de passe avec des caractères spéciaux aurait dû être refusé"
fi
assert_contains "$(cat "$TEST_CASE/out")" "WIN11_PASSWORD"
[[ ! -e "$TEST_CASE/kit/autounattend.xml" ]] || fail "le kit n'aurait pas dû être généré"

echo 'Test : mot de passe existant réutilisé'
new_case existing-password
unset WIN11_PASSWORD
printf 'SavedPass123' > "$TEST_CASE/kit/.winpass"
run_default "$TEST_CASE/win11.iso" > /dev/null
assert_contains "$(cat "$TEST_CASE/kit/autounattend.xml")" '<Value>SavedPass123</Value>'
[[ "$(cat "$TEST_CASE/kit/.winpass")" == "SavedPass123" ]] || fail "le fichier .winpass a été modifié"

echo 'OK — tous les tests win11-vm passent.'
