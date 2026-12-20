{ pkgs, ... }:

let
  constants = import ../constants.nix;
in
{
  services.caddy = {
    enable = true;
    openFirewall = true;
    package = pkgs.caddy.withPlugins {
      plugins = [ "github.com/caddy-dns/infomaniak@v1.0.2" ];
      hash = "sha256-pJhEyf+XE/xvYp6+7X8Cop6rFz29NzKv3aaaaW+jp3U=";
    };
    environmentFile = constants.caddyEnvFile;
    globalConfig = ''
      acme_dns infomaniak {env.INFOMANIAK_API_TOKEN}
    '';
  };
}
