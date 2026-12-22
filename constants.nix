rec {
  hostname = "nixlab";

  baseDomain = "lab.qenta.fr";
  vaultDomain = "vault.${baseDomain}";
  vaultwardenPort = 8222;
  vaultwardenBackupDir = "/var/backup/vaultwarden";

  repoDir = "/home/admin/nixlab";
  secretsDir = "${repoDir}/secrets";
  caddyEnvFile = "${secretsDir}/caddy/caddy.env";
  resticRcloneConfigFile = "${secretsDir}/restic/rclone.conf";
  resticPasswordFile = "${secretsDir}/restic/password";
  tailscaleAuthKeyFile = "${secretsDir}/tailscale/tailscale.authkey";
}
