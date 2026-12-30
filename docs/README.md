# Documentation NixLab

Documentation technique détaillée, complémentaire à [../AGENTS.md](../AGENTS.md).

| Document | Contenu |
| --- | --- |
| [deploy.md](deploy.md) | Guide de déploiement pas-à-pas : prérequis, `constants.nix`, secrets, premier rebuild, vérifications |
| [architecture.md](architecture.md) | Structure du flake, `configuration.nix`, `constants.nix`, secrets, scripts, plugins |
| [services.md](services.md) | Tailscale, Caddy, Vaultwarden, qemu-guest et accès réseau |
| [backups.md](backups.md) | Restic (LAN/kDrive), miroir kDrive, notifications et alertes |
| [cockpit-machines.md](cockpit-machines.md) | KVM/libvirtd/Cockpit, accès et VM Windows 11 |
| [openclaw.md](openclaw.md) | Agent Nixy : workspace, schéma strict, TTS, plugins, Control UI |
| [vscode-tunnel.md](vscode-tunnel.md) | Tunnel VS Code, `nix-ld`, accès GitHub depuis la VM |
