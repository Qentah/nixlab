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

## URL publiques

`nixlab.baseDomain` : domaine de base du lab, par défaut `lab.qenta.fr`, sans
schéma. Aucun service n'écoute à la racine. Chaque URL de service ajoute son
nom et son port public : Vaultwarden est servi sur
`https://vault.lab.qenta.fr:443`, Incus sur `https://incus.lab.qenta.fr:8443`.
Les URL dérivées utilisent HTTPS et sont transmises aux scripts par
`scripts/facts.nix`.

Les sous-domaines de service sont servis par Caddy avec Let's Encrypt via
challenge DNS-01 (Infomaniak). L'IP LAN conserve un certificat auto-signé
(`tls internal`). Le token Infomaniak est fourni via
`services.caddy.environmentFile` (fichier non suivi `secrets/caddy.env`),
jamais dans le store Nix.

## ADR / décisions

Aucun ADR pour l instant : les choix notables ( Incus sur conteneurs système
plutôt que VM, Caddy sur l'hôte, secrets SOPS+age hors repo) sont documentés
dans `README.md` § « Architecture ». Un futur ADR serait nécessaire si le mode
TLS changeait (domaine réel → Let's Encrypt).