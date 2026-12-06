# Glossaire — NixLab

## Constantes du lab

Les valeurs partagées (nom du bridge, sous-réseau, gateway, IP du conteneur
Vaultwarden, noms d'instances, image/volume Incus, port Vaultwarden, port UI
Incus, utilisateur admin, URL publique) sont déclarées **une seule fois** dans
`modules/common.nix` sous `nixlab.*`.

- Source de vérité : le flake. `scripts/facts.nix` les émet au format shell ;
  `scripts/lab.env` les dérive (surchARGEables par l'environnement) ;
  `hosts/homelab-01/incus.nix` les lit via `cfg.*`.
- Règle : ne jamais recopier une constante dans un script ou une autre
  configuration — la dériver de `nixlab.*` (tests « deletion test » : si une
  copie disparaît, le repo doit rester vrai).

## Point d'entrée public

`nixlab.publicUrl` : l'URL publique derrière Caddy qui expose Vaultwarden
(défaut `https://<nixlab.network.hostLanIp>`). Lue par le `DOMAIN` de
Vaultwarden (container) et par `scripts/deploy.sh verify`. Caddy écoute en
général sur `:443` (`tls internal`) : cette option n'oriente que le nom d'URL,
pas le mode d'Emission du certificat.

## ADR / décisions

Aucun ADR pour l instant : les choix notables ( Incus sur conteneurs système
plutôt que VM, Caddy sur l'hôte, secrets SOPS+age hors repo) sont documentés
dans `README.md` § « Architecture ». Un futur ADR serait nécessaire si le mode
TLS changeait (domaine réel → Let's Encrypt).