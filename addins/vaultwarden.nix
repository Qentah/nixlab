{ ... }:

let
  constants = import ../constants.nix;
in
{
  services.vaultwarden = {
    enable = true;
    domain = constants.vaultDomain;
    backupDir = constants.vaultwardenBackupDir;
    config = {
      ROCKET_ADDRESS = "127.0.0.1";
      ROCKET_PORT = constants.vaultwardenPort;
      SIGNUPS_ALLOWED = true;
      IP_HEADER = "X-Forwarded-For";
      TRUSTED_PROXIES = "127.0.0.1";
    };
  };

  services.caddy.virtualHosts.${constants.vaultDomain}.extraConfig = ''
    reverse_proxy 127.0.0.1:${toString constants.vaultwardenPort}
  '';
}
