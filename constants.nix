rec {
  hostname = "nixlab";

  baseDomain = "lab.qenta.fr"; # A modifer selon votre domaine
  vaultDomain = "vault.${baseDomain}";
  cockpitDomain = "cockpit.${baseDomain}";
  clawDomain = "claw.${baseDomain}";
  vaultwardenPort = 8222;
  openclawPort = 18789;
  vaultwardenBackupDir = "/var/backup/vaultwarden";

  repoDir = "/home/admin/nixlab";
  secretsDir = "${repoDir}/secrets";
  caddyEnvFile = "${secretsDir}/caddy/caddy.env";
  resticRcloneConfigFile = "${secretsDir}/restic/rclone.conf";
  resticPasswordFile = "${secretsDir}/restic/password";
  tailscaleAuthKeyFile = "${secretsDir}/tailscale/tailscale.authkey";
  telegramEnvFile = "${secretsDir}/telegram/agent.env";
  zohoEnvFile = "${secretsDir}/zoho/zoho.env";

  kdriveDriveId = "2743823"; # A modifer selon votre compte kDrive
  kdriveSyncTokenFile = "${secretsDir}/kdrive-sync/token.json";

  # Réseau libvirt « default » (cockpit / VMs) en 192.168.100.0/24.
  cockpitNetworkGateway = "192.168.100.1";
  cockpitNetworkDhcpRangeStart = "192.168.100.2";
  cockpitNetworkDhcpRangeEnd = "192.168.100.254";

  # VM Windows 11 (libvirt) : IP fixe .100 réservée côté DHCP pour la MAC de la
  # VM. Le forward RDP Tailscale cible cette IP.
  win11VmName = "win11-iot";
  win11Mac = "52:54:00:35:51:10";
  win11RdpHost = "192.168.100.100";
}
