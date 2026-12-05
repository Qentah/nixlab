# `.ssh/` — paramètres de connexion SSH locaux (ignoré par Git)

Ce dossier sert à surcharger les informations de connexion par défaut de la
machine, documentées dans le [README.md](../README.md) (section « Accès SSH
rapide »).

- `connections.conf.example` : gabarit à copier en `connections.conf` ;
- `connections.conf` : **votre fichier local**, ignoré par Git — ne jamais
  le committer (il peut contenir IP, utilisateur et mot de passe).

Règles Git en vigueur (voir `.gitignore` à la racine) : tout `.ssh/` est
ignoré sauf `README.md` et `connections.conf.example`.

Rappel sécurité : préférer l'authentification par clé SSH ; ne conserver le
mot de passe dans `connections.conf` que si nécessaire, et le protéger sur
Linux/macOS (`chmod 600 .ssh/connections.conf`).