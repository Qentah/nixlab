# Flake du lab NixLab : hôte NixOS + Incus, image de base des conteneurs,
# et config de l'instance vault-01.
#
# Builds utiles :
#   nix build .#nixosConfigurations.nixlab-base.config.system.build.tarball
#       -> archive tar.xz NixOS à importer dans Incus (scripts/build-image.sh)
#   nix build .#nixosConfigurations.vault-01.config.system.build.toplevel
#       -> clôture système du conteneur vault-01 (copiée dans l'instance
#          par `nix copy` via deploy.sh configs)
{
  description = "NixLab — homelab NixOS + Incus : Caddy (hôte) + Vaultwarden";

  # Arbre Git sale (modifs locales, hôte non resynchronisé) : nix régénère
  # flake.lock (version nixpkgs réelle) ET le marque « ignore » dans Git —
  # plus de warning « Git tree is dirty » ni de lock à committer à la main.
  # Nécessite nix >= 2.19 ; le lock reste épinglé dès que l'arbre est propre.
  flake = {
    regenerate-lock = "dirty";
  };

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

      # Modules Incus de nixpkgs : l'option virtualisation.incus.package est
      # déclarée dans incus.nix ; incus-agent.nix l'utilise pour l'agent des
      # instances (permet `incus exec`, IP remontées, arrêt propre).
      incusModule = "${nixpkgs}/nixos/modules/virtualisation/incus.nix";
      incusAgentModule = "${nixpkgs}/nixos/modules/virtualisation/incus-agent.nix";

      # Modules applicatifs injectés dans les instances (pas via imports dans
      # les configs conteneur : `pkgs` n'y est pas accessible sans récursion).
      vaultwardenModule = "${nixpkgs}/nixos/modules/services/security/vaultwarden/default.nix";

      # Module list commun aux configurations conteneur.
      containerModules = [
        ./modules/common.nix
        ./modules/container-base.nix
        incusModule
        incusAgentModule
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
      };

      # Vérifications légères (`nix flake check`) : force l'évaluation complète
      # de chaque configuration (assertions incluses) sans rien construire.
      checks = lib.mapAttrs' (name: cfg:
        lib.nameValuePair "eval-${name}"
          (pkgs.runCommandNoCC "nixlab-check-${name}" { }
            "echo ${cfg.config.system.build.toplevel.drvPath} > $out"))
        nixosConfigurations;
    in
    {
      inherit nixosConfigurations checks;
    };
}
