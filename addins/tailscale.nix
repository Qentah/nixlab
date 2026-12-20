{ ... }:

let
  # Chaîne volontaire (pas un chemin Nix) : la clé brute reste hors du store
  # et est lue au runtime par tailscaled-autoconnect.
  authKeyFile = "/home/admin/nixlab/secrets/tailscale.authkey";
in
{
  services.tailscale = {
    enable = true;
    inherit authKeyFile;
    openFirewall = true;
    useRoutingFeatures = "none";
    extraSetFlags = [
      "--hostname=nixlab"
      "--ssh"
      "--accept-dns=true"
    ];
  };
}
