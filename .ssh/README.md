# `.ssh/` — paramètres de connexion SSH locaux (ignoré par Git)

Ce dossier centralise les paramètres locaux et les clés SSH, documentés dans
le [README.md](../README.md) (section « Accès SSH rapide »).

- `connections.conf.example` : gabarit à copier en `connections.conf` ;
- `connections.conf` : configuration locale (hôte, identifiant, port, chemins des
  clés et URL Git), ignorée par Git ; ne pas y stocker de mot de passe ;
- la clé privée poste → hôte est générée sur Windows par
  `scripts/bootstrap-windows.ps1` et reste sur ce poste ; seule sa clé publique
  est ajoutée à `~/.ssh/authorized_keys` sur NixLab ;
- les clés privées destinées aux conteneurs restent distinctes et ne sont
  jamais copiées dans Git/CI ni vers un autre hôte ;
- la clé publique à autoriser dans les conteneurs est référencée par
  `NIXLAB_CONTAINER_SSH_PUBLIC_KEY_FILE` ; elle est transférée séparément au
  clone NixOS pour le build.

Le script d'initialisation clone le dépôt si nécessaire et configure l'alias
SSH local `nixlab`. Les modifications d'infrastructure restent définies sur
Windows, sont poussées vers le dépôt distant, puis récupérées sur l'hôte avec
`git pull` avant validation et mise à jour. Le script n'effectue aucun
déploiement NixOS/Incus. Tout `.ssh/` est ignoré sauf `README.md` et
`connections.conf.example`.