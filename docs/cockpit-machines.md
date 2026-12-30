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
  - réseau libvirt `default` (`192.168.100.0/24`) / modèle `e1000e`, MAC `WIN11_MAC` (`52:54:00:35:51:10`) ;
- ISO requise : Windows 11 Enterprise LTSC 2024 **fr-fr**, fournie par l'utilisateur (licence sous sa responsabilité).
- Options et variables réglables : `--kit`, `--name`, `--vcpus`, `--memory`, `WIN11_USER`, `WIN11_PASSWORD`, `WIN11_PRODUCT_KEY`, `WIN11_COMPUTER_NAME`, `WIN11_OVMF_DIR`, `WIN11_IMAGES_DIR`, `WIN11_MAC`, `COCKPIT_NET_IP`, `COCKPIT_NET_IP_HOST`, `WIN11_VIRTIO_URL` (voir `--help`).
- Gabarit de réponse : `scripts/win11-autounattend.xml`.

Après création, le script affiche les commandes utiles (`virsh ... send-key`, capture d'écran via `virsh ... screenshot`).

### Accès RDP via Tailscale (`addins/win11-rdp.nix`)

- Le forward TCP au niveau du nœud `tcp://<hostname>:3389` → `tcp://192.168.100.100:3389` est déclaré dans Nix par l'unité `win11-rdp-serve` (oneshot, `tailscale serve --yes --bg --tcp 3389 tcp://<win11RdpHost>:3389`).
- Le module nixpkgs `services.tailscale.serve` ne couvre que les Tailscale Services (`svc:`), pas ce forward TCP du nœud : c'est pourquoi un service systemd dédié est utilisé.
- Vérification : `tailscale serve status` (ou `tailscale serve status --json`), côté client RDP : `nixlab-lite:3389`.
- Le réseau libvirt `default` est en `192.168.100.0/24` (bridge `virbr0` en `192.168.100.1`, déclaré par l'unité `cockpit-network` de `addins/cockpit-machines.nix`) et l'IP `win11RdpHost` (`192.168.100.100`) est **réservée** au DHCP pour la MAC `win11Mac` (`52:54:00:35:51:10`), par l'unité `win11-dhcp-reservation` (oneshot, idempotente).
- `scripts/win11-vm.sh` fixe la MAC de la carte réseau (`WIN11_MAC`, même valeur par défaut) et le sous-réseau (`COCKPIT_NET_IP`, `COCKPIT_NET_IP_HOST`) pour que la réservation s'applique bien à la VM.

### Réseau libvirt `default` (`cockpit-network`)

- `addins/cockpit-machines.nix` redéfinit le réseau `default` : gateway `cockpitNetworkGateway` (`192.168.100.1`), plage DHCP `cockpitNetworkDhcpRangeStart`–`cockpitNetworkDhcpRangeEnd` (`192.168.100.2`–`192.168.100.254`), bridge `virbr0` ; UUID et MAC du bridge sont conservés, puis le réseau est recréé s'il était actif.
- Les réservations DHCP par VM sont gérées par les addins consommateurs (`win11-rdp.nix` pour la VM Windows 11).
- Vérification : `virsh -c qemu:///system net-dumpxml default --inactive | grep -E '192.168.100'` et `ip -4 addr show virbr0`.

### Réservation DHCP Windows 11 (`win11-dhcp-reservation`)

- Ajoute `<host mac='52:54:00:35:51:10' name='win11-iot' ip='192.168.100.100'/>` au réseau `default` (après `cockpit-network.service`).
- Vérification : `virsh -c qemu:///system net-dumpxml default --inactive | grep 52:54:00:35:51:10`.
- Si l'IP, la MAC ou le sous-réseau changent : mettre à jour `cockpitNetwork*` / `win11Mac` / `win11RdpHost` dans `constants.nix` (et les `WIN11_*`/`COCKPIT_NET_*` côté script si la VM est recréée), puis rebuild.
