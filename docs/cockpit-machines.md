# Cockpit, KVM/libvirt et machines virtuelles

Retour : [../AGENTS.md](../AGENTS.md) · Index : [README.md](README.md)

## `addins/cockpit-machines.nix`

### Virtualisation

- `boot.kernelModules = [ "kvm-intel" ]` : module KVM chargé au démarrage ; nécessite VT-x exposé par l'hébergeur (virtualisation imbriquée pour `/dev/kvm`).
- `virtualisation.libvirtd.enable = true`.
- `virtualisation.libvirtd.dbus.enable = true` (requis par `cockpit-machines`).
- `virtualisation.libvirtd.qemu.swtpm.enable = true` : TPM 2.0 virtuel, requis par Windows 11.

### Cockpit

- `services.cockpit.enable = true`, `openFirewall = false` (port 9090 non ouvert).
- `systemd.sockets.cockpit.listenStreams` forcé à `[ "" "127.0.0.1:9090" ]` via `lib.mkForce` (le `""` vide le `ListenStream=9090` par défaut du paquet) : Cockpit n'écoute que sur la loopback IPv4, jamais sur `*:9090`.
- `allowed-origins = [ "https://${constants.cockpitDomain}" ]`.
- `plugins = [ pkgs.cockpit-machines ]`.
- Vhost Caddy `constants.cockpitDomain`, limité au tailnet (`@notTailnet` → 403), reverse proxy HTTPS vers `127.0.0.1:9090` avec `tls_insecure_skip_verify` (certificat auto-signé Cockpit).

### Paquets

- `pkgs.virt-manager` dans `environment.systemPackages` : fournit `virt-install` et `virt-xml` au plugin Cockpit.
- `pkgs.libvirt-dbus` dans `environment.systemPackages` : ajoute sa règle Polkit (sans elle, `libvirtd` répond « no polkit agent available » pour `org.libvirt.unix.manage`).
- `admin` est membre du groupe `libvirtd` (`users.users.admin.extraGroups = [ "libvirtd" ]`).

## Accès

- `https://cockpit.lab.qenta.fr` via Tailscale (Caddy, vhost limité au tailnet).
- Ou tunnel SSH vers `127.0.0.1:9090` puis `https://localhost:9090` (certificat auto-signé).

Authentification : Cockpit utilise le mot de passe système PAM de `admin` (pas la clé SSH). S'il n'existe pas, le définir avec `passwd` sous `admin`.

## Prérequis et réglages

- `/dev/kvm` doit être disponible (virtualisation imbriquée exposée par l'hébergeur).
- Réseau NAT `default` à démarrer une fois :

  ```bash
  virsh net-autostart default
  virsh net-start default
  ```

- Cockpit n'expose pas de réglage Secure Boot : à ajuster dans le XML de la VM si nécessaire.

## Windows 11

Script : `scripts/win11-vm.sh` (affiche l'aide avec `--help`).

- Prépare le kit : `autounattend.xml` + `autounattend.iso`, `virtio-win.iso` (téléchargé si absent), `.winpass` (généré ou réutilisé).
- Crée une VM Windows 11 IoT Enterprise LTSC 2024 avec :
  - firmware OVMF non-xen ;
  - TPM 2.0 ;
  - disque qcow2 SATA de 64 Gio (par défaut) ;
  - réseau libvirt `default` / modèle `e1000e`.
- ISO requise : Windows 11 Enterprise LTSC 2024 **fr-fr**, fournie par l'utilisateur (licence sous sa responsabilité).
- Options et variables réglables : `--kit`, `--name`, `--vcpus`, `--memory`, `WIN11_USER`, `WIN11_PASSWORD`, `WIN11_PRODUCT_KEY`, `WIN11_COMPUTER_NAME`, `WIN11_OVMF_DIR`, `WIN11_IMAGES_DIR`, `WIN11_VIRTIO_URL` (voir `--help`).
- Gabarit de réponse : `scripts/win11-autounattend.xml`.

Après création, le script affiche les commandes utiles (`virsh ... send-key`, capture d'écran via `virsh ... screenshot`).
