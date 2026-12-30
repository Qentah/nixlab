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

  # VM Windows 11 (libvirt) et IP que lui attribue le DHCP du réseau « default ».
  # Non réservée : si elle change, mettre à jour win11RdpHost (ou réserver l'IP).
  win11VmName = "win11-iot";
  win11RdpHost = "192.168.122.57";
}
