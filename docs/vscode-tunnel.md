# Tunnel VS Code et accès GitHub

Retour : [../AGENTS.md](../AGENTS.md) · Index : [README.md](README.md)

## `addins/vscode-tunnel.nix`

### Paquets et nix-ld

- `nixpkgs.config.allowUnfreePredicate` limite les paquets non libres à `vscode` / `code` (`lib.getName`).
- `programs.nix-ld.enable = true` : permet au serveur VS Code téléchargé (binaire dynamique) de s'exécuter hors FHS.
- `pkgs.vscode-fhs` dans `environment.systemPackages` (usage interactif).
- Le service n'utilise pas le sandbox Bubblewrap de `vscode-fhs` afin que `sudo` fonctionne dans le terminal intégré.

### Service `vscode-tunnel`

- Lancé au boot (`wantedBy = [ "multi-user.target" ]`, `after`/`wants` `network-online.target`).
- Utilisateur `admin`, groupe `users`, `WorkingDirectory = "/home/admin"`.
- `ExecStart = ${pkgs.vscode}/bin/code tunnel --accept-server-license-terms --name ${constants.hostname} --no-sleep`.
- `PATH` inclut `/run/current-system/sw/bin` (et wrappers/profils) pour que Git, Nix, etc. soient trouvés par VS Code et le terminal intégré.
- `Restart = "always"`, `RestartSec = 5`.
- Trafic sortant HTTPS uniquement, aucun port entrant.

### Mise en service (une fois)

1. Sous `admin` : `code tunnel user login --provider github` (autoriser le code d'appareil dans GitHub).
2. Redémarrer le service : `sudo systemctl restart vscode-tunnel`.
3. Vérifier : `code tunnel status` et `journalctl -u vscode-tunnel`.

Le service ne démarre vraiment qu'après cette authentification GitHub.

Accès :

- `https://vscode.dev/tunnel/nixlab` (ou Remote - Tunnels depuis VS Code Desktop).
- Les identifiants restent dans `/home/admin`, hors dépôt et hors store.
- Si `hostname` change, aligner le nom du tunnel (`constants.hostname`) et l'URL `vscode.dev/tunnel/<hostname>`.

## Accès GitHub en écriture

- Clé de déploiement dédiée : `/home/admin/.ssh/github_nixlab`.
- Remote SSH : `git@github.com:Qentah/nixlab.git`.
- Clé publique à déclarer dans GitHub (`Qentah/nixlab` → Settings → Deploy keys, write access) sur le seul dépôt `Qentah/nixlab`.
- Remote SSH et identité Git locale (`Qentah <qh.soft@mailo.fr>`) sont configurés sur la VM.
- Vérifier avant tout envoi réel :
  ```bash
  ssh -T git@github.com
  git push --dry-run origin nixlab_lite:main
  ```

## Publication d'une version stable

Uniquement sur demande explicite :

1. `git push --dry-run origin nixlab_lite:main` pour contrôler.
2. `git push origin nixlab_lite:main` (avance `main` en fast-forward).
3. `git push origin nixlab_lite` pour publier aussi la branche de travail.

Ne jamais pousser automatiquement.
