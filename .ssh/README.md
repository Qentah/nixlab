# `.ssh/` — paramètres de connexion SSH locaux (ignoré par Git)

Ce dossier centralise les paramètres locaux et les clés SSH, documentés dans
le [README.md](../README.md) (section « Accès SSH rapide »).

- `connections.conf.example` : gabarit à copier en `connections.conf` ;
- `connections.conf` : configuration locale (hôte, identifiant, éventuel mot
de passe, chemins des clés et ports), ignorée par Git;
- les clés privées restent dans ce dossier avec des permissions restrictives;
  ne jamais les copier dans Git/CI ni vers un autre hôte;
- la clé publique à autoriser dans les conteneurs est référencée par
  `NIXLAB_CONTAINER_SSH_PUBLIC_KEY_FILE`; seule cette clé publique est
  transférée au clone NixOS pour le build.

Le dépôt ne possède pas de pipeline CI. Le fichier local et la clé publique
sont copiés explicitement vers le clone de production; le processus est décrit
dans [README.md](../README.md). Le flake lit la clé par chemin en mode impur.
Tout `.ssh/` est ignoré sauf `README.md` et `connections.conf.example`.
Protéger le fichier local et les clés privées (`chmod 600`).