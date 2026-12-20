{ pkgs, ... }:

{
  services.caddy = {
    enable = true;
    openFirewall = true;
    package = pkgs.caddy.withPlugins {
      plugins = [ "github.com/caddy-dns/infomaniak@v1.0.2" ];
      hash = "sha256-pJhEyf+XE/xvYp6+7X8Cop6rFz29NzKv3aaaaW+jp3U=";
    };
    environmentFile = "/home/admin/nixlab/secrets/caddy.env";
    globalConfig = ''
      acme_dns infomaniak {env.INFOMANIAK_API_TOKEN}
    '';
  };
}
