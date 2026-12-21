rec {
  hostname = "nixlab";
  baseDomain = "nixlab.qenta.fr";
  vaultDomain = "vault.${baseDomain}";
  vaultwardenPort = 8222;

  hardwareConfiguration = "/etc/nixos/hardware-configuration.nix";

  repoDir = "/home/admin/nixlab";
  secretsDir = "${repoDir}/secrets";
  caddyEnvFile = "${secretsDir}/caddy/caddy.env";
  tailscaleAuthKeyFile = "${secretsDir}/tailscale/tailscale.authkey";
}
