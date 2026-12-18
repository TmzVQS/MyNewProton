# Règles pour ce dépôt

Dépôt **privé** TmzVQS/MyNewProton.

## Identité git : ne jamais exposer d'adresse e-mail personnelle

```sh
git config user.name  "TmzVQS"
git config user.email "309474935+TmzVQS@users.noreply.github.com"
```

- Vérifier `git config user.email` avant de committer.
- Avant chaque `git push`, vérifier que `git log --format='%ae %ce'` ne montre que l'adresse noreply.
- Aucun nom réel, pseudo personnel ni adresse personnelle dans les fichiers ou les commits.

## Vie privée (principe de l'appli)

- Aucune télémétrie, aucun envoi hors de `*.proton.me` (`Config.isAllowedHost`).
- Ne jamais journaliser de noms de fichiers, d'adresses e-mail ni de jetons (`Log`).
- Tout état local contenant des noms passe par `SecureStore` (chiffré) ; les secrets par `Keychain` (un seul élément).
- Les tests (`--selftest`) n'écrivent que dans leur propre dossier de test, supprimé à la fin.
