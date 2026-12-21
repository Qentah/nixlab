rec {
  hostname = "nixlab";

  baseDomain = "lab.qenta.fr";
  vaultDomain = "vault.${baseDomain}";
  vaultwardenPort = 8222;

  repoDir = "/home/admin/nixlab";
  secretsDir = "${repoDir}/secrets";
  caddyEnvFile = "${secretsDir}/caddy/caddy.env";
  tailscaleAuthKeyFile = "${secretsDir}/tailscale/tailscale.authkey";
}
