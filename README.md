# MyNewProton

Une vraie app macOS pour Proton Drive : explorateur de fichiers, transferts en arrière-plan,
synchronisation de dossiers et **verrouillage de l'appli** (Touch ID, Apple Watch, mot de passe
du Mac ou code PIN), sans aucun mouchard.

> Application tierce, non officielle, qui n'est pas prise en charge par Proton. Elle utilise le
> [SDK Proton Drive](https://github.com/ProtonDriveApps/sdk) publié par Proton (licence MIT), dans
> le cadre prévu pour les projets personnels non commerciaux.

![Explorateur de fichiers](docs/explorateur.png)

| Verrouillage | Dans le Finder | Réglages |
|:---:|:---:|:---:|
| ![Écran de verrouillage](docs/verrouillage.jpg) | ![MyNewProton sous Emplacements dans le Finder](docs/finder.png) | ![Réglages, section Finder](docs/reglages.png) |

<sub>Captures faites avec un dossier de démo (images générées), supprimé ensuite.</sub>

## Fonctions

- **Explorateur** : Mes fichiers, Ordinateurs, Partagés, Partagés avec moi, Corbeille ; liste ou
  grille avec vignettes, recherche dans le dossier, aperçu avec la barre d'espace, ouverture avec
  l'app par défaut, renommer, déplacer, nouveau dossier, corbeille / restauration / suppression
  définitive, glisser-déposer depuis le Finder.
- **Transferts** : téléversement et téléchargement de fichiers et de dossiers entiers, pause,
  reprise, annulation, file reprise au lancement suivant, icône dans la barre des menus, l'appli
  continue fenêtre fermée et empêche la mise en veille pendant un transfert.
- **Synchronisation** : un dossier du Mac associé à un dossier du Drive, en trois modes : deux
  sens, Drive → Mac (copie locale), Mac → Drive (sauvegarde). Les conflits gardent les deux
  versions, les suppressions vont à la corbeille (du Mac ou du Drive). Changements détectés par
  FSEvents côté Mac et par les événements Drive côté serveur.
- **Verrouillage** : Touch ID / Apple Watch / mot de passe du Mac, ou code PIN propre à l'appli
  (haché PBKDF2, déconnexion après trop d'essais au choix). Verrouillage immédiat, après
  inactivité, à la veille ou au verrouillage de l'écran. Mode strict : les clés quittent la
  mémoire et transferts et synchro se mettent en pause. Fenêtres exclues des captures d'écran.

- **Finder** (réglage Général → Finder) : « MyNewProton » sous Emplacements, comme un disque.
  Les fichiers ne sont téléchargés qu'à l'ouverture. Ce qui est créé, modifié, renommé ou
  déplacé dans le Finder est envoyé sur le Drive. Une suppression envoie l'élément dans la
  corbeille du Drive. L'extension (sandboxée) a sa propre session Proton, ouverte une fois par
  le navigateur à l'activation et révoquée quand on désactive l'option ou qu'on se déconnecte.
  Avec le verrouillage, l'emplacement est retiré du Finder et ses copies locales sont effacées
  du disque tant que l'appli est verrouillée ou fermée.

## Vie privée et sécurité

- Connexion par le navigateur (session « fork » de Proton) : le mot de passe et la 2FA ne sont
  jamais saisis dans l'appli. Elle reçoit une session à elle, révocable depuis le compte Proton.
- Seuls les serveurs `*.proton.me` sont joignables : toute autre adresse est refusée dans le code,
  redirections comprises. Aucun cookie, aucun cache HTTP.
- Aucune télémétrie, statistique ni rapport de plantage. Les métriques prévues par le SDK sont
  jetées. Le journal de diagnostic est désactivé par défaut, en mémoire seulement, sans noms.
- Seule donnée ajoutée aux requêtes : l'identifiant exigé par Proton,
  `x-pm-appversion: external-drive-mynewproton@X.Y.Z-stable`.
- Secrets (session, clé de déchiffrement, hachage du PIN) dans **un seul** élément du Trousseau.
  File de transferts et état de synchro chiffrés en AES-256-GCM. Pas de cache du SDK sur disque.
- Fichiers ouverts ou prévisualisés déchiffrés dans un dossier temporaire privé (0700), vidé au
  lancement, à la fermeture, au verrouillage strict et à la déconnexion.

## Construire

Prérequis : Xcode 16+ (Swift 6), macOS 14+.

```bash
./build.sh            # télécharge et adapte le SDK (fetch-sdk.sh), compile, signe → dist/MyNewProton.app
./build.sh debug
```

Le SDK utilisé est la variante `-rust` de `sdk-swift`, qui embarque aussi la bibliothèque
OpenPGP de Proton : l'appli s'en sert pour déverrouiller les clés du compte, que le SDK attend
déjà déverrouillées. Il pèse ~300 Mo dans `Vendor/` (non versionné).

L'appli est signée avec le certificat local « TmzVQS Local Signing ». Sans compte développeur
Apple, macOS lie l'accès au Trousseau à la version exacte : après chaque mise à jour, il le
redemande une fois (mot de passe de session, puis « Toujours autoriser »).

## Tester

```bash
dist/MyNewProton.app/Contents/MacOS/MyNewProton --selftest        # scénario complet
dist/MyNewProton.app/Contents/MacOS/MyNewProton --selftest sync   # synchronisation seule
dist/MyNewProton.app/Contents/MacOS/MyNewProton --selftest finder # extension Finder (à activer avant)
```

L'autotest travaille sur le vrai compte connecté, dans un dossier « MyNewProton – autotest … »
créé à la racine puis supprimé définitivement : téléversement, vignette, renommage, déplacement,
téléchargement comparé octet par octet, nouvelle version, corbeille / restauration, et
synchronisation (envoi, réception, modification, suppression, conflit).

## Publier

```bash
./release.sh 0.1.1
```
