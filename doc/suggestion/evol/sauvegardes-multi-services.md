# Suggestion d'évolution : sauvegardes des autres services à état

Date : 2026-12-22  
Statut : évolution conditionnelle

## Condition

Si un autre service à état nécessite une gestion de sauvegarde, il faudra
étendre [addins/restic.nix](../../../addins/restic.nix) pour prendre en charge
plusieurs sources.

## Évolution à réaliser dans ce cas

1. Séparer les `sources` des `targets`. Une source décrira les chemins à
   sauvegarder et le service de préparation à lancer si nécessaire ; une cible
   décrira la destination, la cadence et la rétention.
2. Générer, par une fonction Nix commune, le backup Restic, l'orchestrateur et
   le timer de chaque couple source × cible.
3. Dériver les noms d'unités, le dépôt distant (`rclone:<cible>:<source>`) et
   le verrou de la source et de la cible, avec un verrou par source.
4. Rendre paramétrables la cadence, la rétention et, si nécessaire, les
   identifiants rclone et le mot de passe Restic par source.
5. Déplacer les réglages propres à Vaultwarden, notamment la désactivation de
   son timer amont, dans
   [addins/vaultwarden.nix](../../../addins/vaultwarden.nix).
6. Laisser chaque service responsable de la cohérence de sa copie : copie à
   chaud, dump SQL, arrêt bref ou autre méthode adaptée.

Structure cible :

```nix
sources = {
  vaultwarden = {
    paths = [ constants.vaultwardenBackupDir ];
    prepareService = "backup-vaultwarden";
  };
};

targets = {
  lan = { schedule = "hourly"; pruneOpts = [ "--keep-within 7d" ]; };
  kdrive = { schedule = "daily"; pruneOpts = [ "--keep-last 1" ]; };
};
```

