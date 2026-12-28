rec {
  hostname = "nixlab";
  lanCidr = "10.64.0.0/16"; # sous-réseau de ens18 (SSH limité au LAN)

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
}
