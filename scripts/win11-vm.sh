#!/usr/bin/env bash
# Prépare le kit et crée la VM Windows 11 IoT Enterprise LTSC 2024 sur NixLab.
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE="$SCRIPT_DIR/win11-autounattend.xml"

die() {
  echo "Erreur : $*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: win11-vm.sh [options] <iso-windows>

Crée le kit d'installation puis la VM Windows 11 IoT Enterprise LTSC 2024.
ISO attendue : fr-fr Windows 11 Enterprise LTSC 2024 x64.

Options :
  --kit DIR       Dossier du kit (défaut : $HOME/win11)
  --name NAME     Nom libvirt de la VM (défaut : win11-iot)
  --vcpus N       Nombre de vCPU (défaut : 4)
  --memory MIB    Mémoire en Mio (défaut : 4096)
  -h, --help      Afficher cette aide

Variables :
  WIN11_USER          Compte Windows local (défaut : qenta)
  WIN11_PASSWORD      Mot de passe (défaut : généré dans <kit>/.winpass)
  WIN11_PRODUCT_KEY   Clé produit (défaut : clé générique IoT LTSC)
  WIN11_COMPUTER_NAME Nom NetBIOS (défaut : WINIX)
  WIN11_OVMF_DIR      Dossier contenant FV/OVMF_{CODE,VARS}.fd (défaut :
                      liens stables /run/libvirt/nix-ovmf/edk2-*)
  WIN11_IMAGES_DIR    Dossier des disques (défaut : /var/lib/libvirt/images)
  WIN11_MAC           Adresse MAC de la carte réseau (défaut : 52:54:00:35:51:10,
                      celle réservée côté DHCP libvirt pour win11RdpHost)
  COCKPIT_NET_IP        IP du bridge du réseau « default » (défaut : 192.168.100.1)
  COCKPIT_NET_IP_HOST   IP réservée à la VM dans ce réseau (défaut : 192.168.100.100)
  WIN11_VIRTIO_URL    URL de téléchargement de virtio-win.iso

Le disque est un qcow2 SATA de 64 Gio, le réseau NAT « default », le TPM 2.0
et le firmware OVMF sont fournis par libvirt. virtio-win.iso est téléchargé
dans le kit s'il est absent.

Après création :
  virsh -c qemu:///system send-key <vm> KEY_ENTER
Envoyer Entrée pendant l'invite OVMF, puis sur l'écran « Sélectionner
l'emplacement d'installation ». La capture se fait avec :
  virsh -c qemu:///system screenshot <vm> /tmp/<vm>.png

ISO et clé : à fournir par l'utilisateur (source et licence sous sa responsabilité).
EOF
}

WINISO=""
KIT="${WIN11_KIT_DIR:-$HOME/win11}"
VM="${WIN11_VM_NAME:-win11-iot}"
VCPUS="${WIN11_VCPUS:-4}"
MEMORY="${WIN11_MEMORY:-4096}"
IMAGES_DIR="${WIN11_IMAGES_DIR:-/var/lib/libvirt/images}"
WIN11_MAC="${WIN11_MAC:-52:54:00:35:51:10}"
COCKPIT_NET_IP="${COCKPIT_NET_IP:-192.168.100.1}"
COCKPIT_NET_IP_HOST="${COCKPIT_NET_IP_HOST:-192.168.100.100}"
VIRTIO_URL="${WIN11_VIRTIO_URL:-https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso}"

while (($#)); do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --kit)
      (($# >= 2)) || die "--kit attend un dossier"
      KIT="$2"
      shift 2
      ;;
    --name)
      (($# >= 2)) || die "--name attend un nom"
      VM="$2"
      shift 2
      ;;
    --vcpus)
      (($# >= 2)) || die "--vcpus attend un entier"
      VCPUS="$2"
      shift 2
      ;;
    --memory)
      (($# >= 2)) || die "--memory attend un entier (Mio)"
      MEMORY="$2"
      shift 2
      ;;
    --)
      shift
      (($# == 1)) || die "un seul chemin d'ISO Windows attendu"
      WINISO="$1"
      shift
      break
      ;;
    -*)
      die "option inconnue : $1 (voir --help)"
      ;;
    *)
      [[ -z "$WINISO" ]] || die "un seul chemin d'ISO Windows attendu"
      WINISO="$1"
      shift
      ;;
  esac
done

[[ -n "$WINISO" ]] || die "chemin de l'ISO Windows requis (voir --help)"
[[ -f "$WINISO" && -r "$WINISO" ]] || die "ISO Windows introuvable ou illisible : $WINISO"
[[ -r "$TEMPLATE" ]] || die "gabarit introuvable : $TEMPLATE"
[[ "$VCPUS" =~ ^[1-9][0-9]*$ ]] || die "--vcpus doit être un entier positif"
[[ "$MEMORY" =~ ^[1-9][0-9]*$ ]] || die "--memory doit être un entier positif (Mio)"
[[ "$VM" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "nom de VM invalide : $VM"
[[ "$WIN11_MAC" =~ ^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$ ]] || die "adresse MAC invalide : $WIN11_MAC"
[[ "$COCKPIT_NET_IP" =~ ^([0-9]{1,3}\.){3}1$ ]] || die "COCKPIT_NET_IP doit finir par .1 : $COCKPIT_NET_IP"
[[ "$COCKPIT_NET_IP_HOST" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "COCKPIT_NET_IP_HOST invalide : $COCKPIT_NET_IP_HOST"
[[ "${COCKPIT_NET_IP%.*}" == "${COCKPIT_NET_IP_HOST%.*}" ]] || die "COCKPIT_NET_IP_HOST doit être dans le réseau de COCKPIT_NET_IP"
[[ -d "$IMAGES_DIR" ]] || die "dossier d'images introuvable : $IMAGES_DIR"

for cmd in virsh virt-install; do
  command -v "$cmd" >/dev/null 2>&1 || die "$cmd est introuvable dans le PATH"
done
if ! command -v xorriso >/dev/null 2>&1 && ! command -v nix >/dev/null 2>&1; then
  die "xorriso est introuvable (installer xorriso ou nix)"
fi

WIN_USER="${WIN11_USER:-qenta}"
COMPUTER_NAME="${WIN11_COMPUTER_NAME:-WINIX}"
PRODUCT_KEY="${WIN11_PRODUCT_KEY:-CGK42-GYN6Y-VD22B-BX98W-J8JXD}"
[[ "$WIN_USER" =~ ^[A-Za-z0-9._-]{1,20}$ ]] || die "WIN11_USER invalide"
[[ "$COMPUTER_NAME" =~ ^[A-Za-z0-9-]{1,15}$ ]] || die "WIN11_COMPUTER_NAME invalide"
[[ "$PRODUCT_KEY" =~ ^[A-Za-z0-9-]+$ ]] || die "WIN11_PRODUCT_KEY invalide"

if virsh -c qemu:///system dominfo "$VM" >/dev/null 2>&1; then
  die "la VM libvirt « $VM » existe déjà."
fi

OVMF_DIR="${WIN11_OVMF_DIR:-}"
if [[ -n "$OVMF_DIR" ]]; then
  OVMF_CODE="$OVMF_DIR/FV/OVMF_CODE.fd"
  OVMF_VARS="$OVMF_DIR/FV/OVMF_VARS.fd"
else
  # Liens stables fournis par le module libvirtd (inclus dans la closure
  # système, donc jamais ramassés par le GC) : à préférer à un chemin /nix/store
  # qui peut disparaître à la prochaine collecte.
  OVMF_CODE="/run/libvirt/nix-ovmf/edk2-x86_64-code.fd"
  OVMF_VARS="/run/libvirt/nix-ovmf/edk2-i386-vars.fd"
  if [[ ! -r "$OVMF_CODE" || ! -r "$OVMF_VARS" ]]; then
    # Repli : paquet OVMF (non-xen) présent dans le store, s'il n'a pas été GC.
    OVMF_DIR=""
    for candidate in /nix/store/*-OVMF-[0-9]*-fd; do
      if [[ -r "$candidate/FV/OVMF_CODE.fd" && -r "$candidate/FV/OVMF_VARS.fd" ]]; then
        OVMF_DIR="$candidate"
        break
      fi
    done
    OVMF_CODE="$OVMF_DIR/FV/OVMF_CODE.fd"
    OVMF_VARS="$OVMF_DIR/FV/OVMF_VARS.fd"
  fi
fi
[[ -r "$OVMF_CODE" && -r "$OVMF_VARS" ]] ||
  die "firmware OVMF non-xen introuvable (définir WIN11_OVMF_DIR)"

install -d -m 700 "$KIT"
chmod 700 "$KIT"

PW_FILE="$KIT/.winpass"
write_password=0
if [[ -n "${WIN11_PASSWORD:-}" ]]; then
  WINDOWS_PASSWORD="$WIN11_PASSWORD"
  write_password=1
elif [[ -s "$PW_FILE" ]]; then
  WINDOWS_PASSWORD="$(<"$PW_FILE")"
else
  WINDOWS_PASSWORD="$(od -An -N 24 -tx1 /dev/urandom | tr -d ' \n')"
  write_password=1
fi
# Restreint aussi les caractères injectés dans sed ; le mot de passe est en clair dans l'XML.
[[ "$WINDOWS_PASSWORD" =~ ^[A-Za-z0-9]+$ ]] ||
  die "WIN11_PASSWORD invalide : lettres et chiffres uniquement"
if ((write_password)); then
  printf '%s' "$WINDOWS_PASSWORD" > "$PW_FILE"
fi
chmod 600 "$PW_FILE"

VIRTIO="$KIT/virtio-win.iso"
if [[ ! -f "$VIRTIO" ]]; then
  command -v curl >/dev/null 2>&1 ||
    die "virtio-win.iso absent et curl introuvable (ou définir WIN11_VIRTIO_URL)"
  echo "Téléchargement de virtio-win.iso dans $KIT…" >&2
  rm -f "$VIRTIO.part"
  if ! curl --fail --location --retry 3 --output "$VIRTIO.part" "$VIRTIO_URL"; then
    rm -f "$VIRTIO.part"
    die "téléchargement de virtio-win.iso impossible"
  fi
  mv "$VIRTIO.part" "$VIRTIO"
fi

XML="$KIT/autounattend.xml"
echo "Génération de $XML…" >&2
sed \
  -e "s|__PASSWORD__|$WINDOWS_PASSWORD|g" \
  -e "s|__USERNAME__|$WIN_USER|g" \
  -e "s|__PRODUCT_KEY__|$PRODUCT_KEY|g" \
  -e "s|__COMPUTER_NAME__|$COMPUTER_NAME|g" \
  "$TEMPLATE" > "$XML"
chmod 600 "$XML"
if grep -qE '__PASSWORD__|__USERNAME__|__PRODUCT_KEY__|__COMPUTER_NAME__' "$XML"; then
  die "placeholder non remplacé dans $XML"
fi

UNATTEND_ISO="$KIT/autounattend.iso"
rm -f "$UNATTEND_ISO"
echo "Construction de $UNATTEND_ISO…" >&2
if command -v xorriso >/dev/null 2>&1; then
  xorriso -as mkisofs -J -r -V AUTOUNATTEND -o "$UNATTEND_ISO" "$XML" >/dev/null
else
  nix --extra-experimental-features 'nix-command flakes' shell nixpkgs#xorriso -c \
    xorriso -as mkisofs -J -r -V AUTOUNATTEND -o "$UNATTEND_ISO" "$XML" >/dev/null
fi

ensure_default_network() {
  if ! virsh -c qemu:///system net-info default >/dev/null 2>&1; then
    local net_xml
    net_xml="$(mktemp)"
    cat > "$net_xml" <<XML
<network>
  <name>default</name>
  <bridge name='virbr0' stp='on' delay='0'/>
  <ip address='${COCKPIT_NET_IP}' netmask='255.255.255.0'>
    <dhcp>
      <range start='${COCKPIT_NET_IP%.*}.2' end='${COCKPIT_NET_IP%.*}.254'/>
      <host mac='$WIN11_MAC' name='$VM' ip='$COCKPIT_NET_IP_HOST'/>
    </dhcp>
  </ip>
</network>
XML
    virsh -c qemu:///system net-define "$net_xml" >/dev/null
    rm -f "$net_xml"
    virsh -c qemu:///system net-autostart default >/dev/null
  fi
  virsh -c qemu:///system net-start default >/dev/null 2>&1 || true
}

ensure_default_network

echo "Création de la VM $VM…" >&2
virt-install \
  --connect qemu:///system \
  --name "$VM" \
  --memory "$MEMORY" \
  --vcpus "$VCPUS" \
  --cpu host-passthrough \
  --machine q35 \
  --osinfo win11 \
  --boot "cdrom,hd,loader=$OVMF_CODE,loader_ro=yes,loader_type=pflash,nvram_template=$OVMF_VARS" \
  --tpm backend.type=emulator,backend.version=2.0,model=tpm-crb \
  --disk "path=$IMAGES_DIR/$VM.qcow2,size=64,format=qcow2,bus=sata,cache=writeback" \
  --cdrom "$WINISO" \
  --disk "path=$KIT/virtio-win.iso,device=cdrom" \
  --disk "path=$UNATTEND_ISO,device=cdrom" \
  --network "network=default,model=e1000e,mac=$WIN11_MAC" \
  --graphics vnc,listen=127.0.0.1 \
  --video qxl \
  --noautoconsole

cat <<EOF

VM « $VM » créée.
Compte Windows : $WIN_USER — mot de passe dans $PW_FILE

Amorcer le DVD (répéter pendant l'invite OVMF) :
  virsh -c qemu:///system send-key $VM KEY_ENTER
Valider ensuite « Sélectionner l'emplacement d'installation » avec Entrée.
Capture d'écran :
  virsh -c qemu:///system screenshot $VM /tmp/$VM.png
EOF
