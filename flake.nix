# Flake du lab NixLab : hôte NixOS + Incus, image de base des conteneurs,
# et configs des instances vault-01 et assistant-01.
#
# Builds utiles :
#   nix build .#nixosConfigurations.nixlab-base.config.system.build.tarball
#       -> archive tar.xz NixOS à importer dans Incus (scripts/build-image.sh)
#   nix build .#nixosConfigurations.vault-01.config.system.build.toplevel
#       -> clôture système du conteneur vault-01 (copiée dans l'instance
#          par `nix copy` via deploy.sh configs)
#   nix build .#nixosConfigurations.assistant-01.config.system.build.toplevel
#       -> clôture système de l'assistant IA (DSH + Telegram)
{
  description = "NixLab — homelab NixOS + Incus : Caddy (hôte) + Vaultwarden";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

  outputs = { self, nixpkgs, ... }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      lib = nixpkgs.lib;

      # Module d'optimisation conteneur LXC/Incus de nixpkgs : boot.isContainer,
      # service register-nix-paths, system.build.tarball… Injecté dans chaque
      # configuration conteneur (image de base et instances).
      lxcContainer = "${nixpkgs}/nixos/modules/virtualisation/lxc-container.nix";

      # Modules applicatifs injectés dans les instances (pas via imports dans
      # les configs conteneur : `pkgs` n'y est pas accessible sans récursion).
      vaultwardenModule = "${nixpkgs}/nixos/modules/services/security/vaultwarden/default.nix";

      # Module list commun aux configurations conteneur. Pas de module Incus
      # côté conteneur : incusd (hôte) pilote les conteneurs sans agent
      # invité — l'agent nixpkgs exige des disques 9p/cdrom réservés aux VM
      # (échec structurel en conteneur LXC ; voir modules/container-base.nix).
      containerModules = [
        ./modules/common.nix
        ./modules/container-base.nix
        lxcContainer
      ];

      nixosConfigurations = {
        # --- Hôte physique NixOS ---
        # Le flake ne passe que common.nix + configuration.nix : ce dernier
        # importe hardware-configuration.nix, networking.nix et incus.nix
        # (même convention qu'une liste unique, côté conteneurs).
        homelab-01 = lib.nixosSystem {
          inherit system;
          modules = [
            ./modules/common.nix
            ./hosts/homelab-01/configuration.nix
          ];
        };

        # --- Image de base des conteneurs (utilisée comme modèle Incus) ---
        nixlab-base = lib.nixosSystem {
          inherit system;
          modules = containerModules ++ [
            ./containers/base/configuration.nix
          ];
        };

        # --- Instances réelles (configs complètes, appliquées via deploy.sh) ---
        vault-01 = lib.nixosSystem {
          inherit system;
          modules = containerModules ++ [
            vaultwardenModule
            ./containers/vaultwarden/configuration.nix
          ];
        };

        # --- Assistant IA : DSH (Beam Contributor) + Telegram ---
        assistant-01 = lib.nixosSystem {
          inherit system;
          modules = containerModules ++ [
            ./containers/assistant/configuration.nix
          ];
        };
      };

      # Vérifications légères (`nix flake check`) : force l'évaluation complète
      # de chaque configuration (assertions incluses) sans rien construire.
      checks = lib.mapAttrs' (name: cfg:
        lib.nameValuePair "eval-${name}"
          (pkgs.runCommandNoCC "nixlab-check-${name}" { }
            "echo ${cfg.config.system.build.toplevel.drvPath} > $out"))
        nixosConfigurations;

      # Constantes seules (namespace nixlab.* de modules/common.nix), sans la
      # configuration hôte : scripts/facts.nix les lit sans dépendre de
      # /etc/nixos/hardware-configuration.nix. Évaluation impure requise
      # (hostLanIp lit NIXLAB_SSH_HOST depuis l'environnement).
      # common.nix pousse aussi ses assertions dans `config.assertions`, option
      # fournie par NixOS mais absente d'un evalModules nu : on la déclare ici
      # uniquement pour cette évaluation légère (les valeurs nixlab.* seules
      # sont lues, les assertions restent vérifiées par les configurations).
      nixlab = (lib.evalModules {
        modules = [
          ./modules/common.nix
          {
            options.assertions = lib.mkOption {
              type = lib.types.listOf lib.types.unspecified;
              default = [ ];
            };
          }
        ];
      }).config.nixlab;
    in
    {
      inherit nixlab nixosConfigurations checks;
    };
}
