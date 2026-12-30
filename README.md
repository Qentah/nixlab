<div align="center">

# NixLab

**Votre cloud personnel, clair comme du code.**

NixLab est une architecture de homelab as code : un serveur personnel complet, sécurisé, maintenable et extensible par addins. Tout est décrit, versionné et pensé pour durer — sans boîte noire.

### [🚀 Découvrir NixLab sur GitHub →](https://github.com/Qentah/nixlab)

*Sécurisé · Maintenable · Extensible*

</div>

---

## 🌱 NixLab, c’est quoi ?

Imaginez le plan complet de votre serveur personnel, posé noir sur blanc : les services qu’il fait tourner, les règles qui le protègent et la façon de le reconstruire à l’identique. Pas des réglages éparpillés ou des notes oubliées : **un projet unique, lisible et versionné**.

C’est ça, NixLab. Une **architecture de homelab as code** qui transforme un serveur ou une VM NixOS en véritable cloud personnel. Vous savez ce qui tourne, pourquoi, et comment le faire évoluer.

> **NixLab n’est ni un service public, ni un simple gestionnaire de mots de passe.** C’est une base complète pour votre infrastructure privée. Le coffre-fort Vaultwarden n’est qu’une des briques fournies.

## ✨ Trois bonnes raisons de dire oui

| | Ce que NixLab change pour vous |
| --- | --- |
| **🔒 Sécurisé dès la conception** | Accès d’administration verrouillés, pare-feu actif, secrets séparés du code, HTTPS automatique et sauvegardes chiffrées. Le coffre-fort n’est pas exposé au public : il s’ouvre uniquement depuis votre réseau local ou votre VPN Tailscale. |
| **🧰 Maintenable sans boîte noire** | Une configuration lisible et versionnée, une seule source de vérité pour les réglages partagés, des modules courts. Vous comprenez votre serveur et vous le faites évoluer proprement. |
| **🧩 Extensible par addins** | Une nouvelle envie, une nouvelle brique : un addin autonome dans `addins/`, ajouté à la liste des modules. Votre socle reste clair pendant que votre homelab grandit. |

## 🧱 Ce que NixLab vous apporte aujourd’hui

Chaque brique est un **addin** : un module dédié, que vous pouvez lire, adapter ou remplacer.

| Addin | Ce qu’il fait pour vous |
| --- | --- |
| 🔐 **Vaultwarden** | Un coffre-fort de mots de passe personnel, compatible avec les applications Bitwarden. Accessible uniquement depuis votre réseau local ou votre VPN Tailscale. |
| 🛡️ **Tailscale** | Un accès privé à distance, avec SSH intégré. Vous restez chez vous, même en déplacement. |
| 🌐 **Caddy** | Un certificat HTTPS géré automatiquement pour votre coffre-fort. |
| 💾 **Restic** | Des sauvegardes chiffrées et automatiques de votre coffre : toutes les heures vers votre stockage réseau local, chaque jour vers kDrive. Conservation : jusqu’à sept jours en local et les cinq dernières copies sur kDrive. |
| 🔄 **Miroir kDrive** | Vos fichiers kDrive sont recopiés sur votre stockage SMB local toutes les 15 minutes, avec un garde-fou contre les suppressions massives. |
| 💻 **Socle NixOS 26.11 + invité QEMU** | Une base déclarative saine et une intégration propre à votre VM. |
| 🖥️ **Cockpit + machines virtuelles** | Une interface web pour créer et piloter des VM QEMU/KVM (dont Windows 11 avec UEFI et TPM 2.0), accessible via Tailscale à l’adresse `cockpit.lab.qenta.fr` ou par tunnel SSH. |
| 🦞 **OpenClaw** | Un assistant IA personnel via Telegram, avec une interface web (Control UI) accessible via Tailscale à l’adresse `claw.lab.qenta.fr`. |

## 🚀 Essayer NixLab, concrètement

NixLab n’est pas une démo publique : c’est **votre** homelab, sur **votre** serveur ou VM. Bonne nouvelle : le parcours est balisé.

### ✅ Ce qu’il vous faut

- Un serveur ou une VM sous **NixOS 26.11** (`x86_64-linux`). C’est votre poste de développement : vous y travaillez via un tunnel VS Code, sans rien installer côté client.
- Un poste **Windows 11** (ou tout autre client) avec un client OpenSSH et VS Code, pour vous connecter à la VM. Windows n’a pas besoin de Nix : il reste un simple client SSH/VS Code.
- Un **nom de domaine** à vous et un DNS géré chez **Infomaniak** pour la configuration fournie.
- Un compte **Tailscale**, un compte **kDrive** et un **stockage SMB** sur votre réseau local.
- Vos **accès et secrets** : jeton API Infomaniak, clé Tailscale, identifiants Restic et jeton kDrive.
- Un peu d’aide pour la première installation si le terminal n’est pas votre terrain de jeu : le [guide de déploiement](docs/deploy.md) détaille chaque étape.

### 1. Récupérez le projet

Depuis le dépôt GitHub, récupérez la branche de travail `nixlab_lite` sur votre VM :

```bash
git clone --branch nixlab_lite https://github.com/Qentah/nixlab.git
```

### 2. Adaptez-le à votre univers

Ouvrez `constants.nix` et remplacez les valeurs propres à l’installation de référence :

- `baseDomain` : `lab.qenta.fr` → votre propre domaine. `vaultDomain` se met à jour automatiquement.
- `kdriveDriveId` : `2743823` → l’identifiant de votre compte kDrive.

Les autres valeurs (`hostname`, `repoDir`, port du coffre, chemins de sauvegarde) peuvent rester par défaut ou être adaptées. Si vous changez `hostname` ou `repoDir`, alignez aussi vos alias SSH et les scripts de déploiement.

Préparez ensuite vos propres secrets dans `secrets/` en copiant les gabarits `.example` vers leurs fichiers réels. Ces fichiers restent sur votre poste et sur votre serveur : jamais dans Git.

### 3. Déployez et profitez

Suivez le [guide de déploiement](docs/deploy.md) : prérequis, préparation des secrets, puis premier déploiement sur votre VM. Une fois NixLab en place, votre coffre-fort est disponible **uniquement depuis votre réseau local ou votre VPN Tailscale**, et vos sauvegardes tournent toutes seules.

> **🔑 Le conseil le plus important :** votre phrase de passe maître est la clé de votre coffre. Personne ne peut la retrouver pour vous. Choisissez-la longue et unique, et conservez-la en lieu sûr.
>
> **Bon à savoir :** par défaut, la création de compte Vaultwarden est ouverte aux appareils qui accèdent au service. Sur un réseau partagé, pensez à restreindre les inscriptions après avoir créé vos comptes.

## ❓ Vous vous demandez peut-être…

**Est-ce que NixLab est un service en ligne ?**

Non. NixLab est une architecture à déployer chez vous, sur votre serveur ou votre VM. Il n’y a pas de compte central ni de page publique à ouvrir pour essayer : vous installez votre propre instance.

**Puis-je me connecter à mon coffre depuis n’importe où ?**

Dans la configuration fournie, uniquement depuis votre réseau local ou votre VPN Tailscale. Le coffre-fort n’est pas prévu pour être exposé au public ; c’est vous qui ouvrez la porte, chez vous.

**Faut-il être informaticien ?**

Pour profiter de votre coffre et de vos fichiers une fois NixLab installé, non : votre navigateur et les applications habituelles suffisent. Pour la mise en route, il faut suivre quelques étapes dans un terminal sur la VM et préparer vos accès ; un proche ou un prestataire à l’aise avec un terminal peut vous aider pour la première installation.

**Combien de temps ça prend ?**

Une fois la VM NixOS et vos comptes prêts, le déploiement se fait en quelques étapes guidées. Le temps de préparation des accès et des secrets dépend des services que vous connectez.

**Mes données sont-elles sauvegardées ?**

Oui, pour le coffre-fort : son contenu est copié automatiquement et les copies sont chiffrées, toutes les heures sur le stockage réseau local et chaque jour sur kDrive. Le stockage local conserve jusqu’à sept jours d’historique ; kDrive les cinq dernières copies.

**Puis-je ajouter un service plus tard ?**

Oui. C’est tout l’intérêt des addins : vous ajoutez un module, l’intégrez à la liste des modules du projet, puis redéployez votre NixLab sans repartir de zéro.

---

<div align="center">

## Prêt à reprendre la main sur votre cloud personnel ?

### [Découvrir NixLab sur GitHub →](https://github.com/Qentah/nixlab)

*Votre serveur, vos règles, votre tranquillité.*

</div>

<sub>NixLab est un projet de laboratoire personnel en évolution. Pour l’installation et l’exploitation, voir le [guide de déploiement](docs/deploy.md) et la [documentation technique](docs/README.md) ; les conventions techniques sont dans [AGENTS.md](AGENTS.md).</sub>
