{ ... }:

let
  constants = import ../constants.nix;
  # Chaîne volontaire (pas un chemin Nix) : la clé brute reste hors du store
  # et est lue au runtime par tailscaled-autoconnect.
  authKeyFile = constants.tailscaleAuthKeyFile;
in
{
  services.tailscale = {
    enable = true;
    inherit authKeyFile;
    openFirewall = true;
    useRoutingFeatures = "none";
    extraSetFlags = [
      "--hostname=${constants.hostname}"
      "--ssh"
      "--accept-dns=true"
    ];
  };
}
