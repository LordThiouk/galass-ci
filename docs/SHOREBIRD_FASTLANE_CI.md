# Shorebird + Fastlane CI (GitHub Actions)

Workflows modèles pour remplacer Codemagic sur les applications privées :

- `docs/patches/shorebird-patch.yml` → patch OTA Shorebird (Android/iOS) ;
- `docs/patches/store-release.yml` → release store Android/iOS via Fastlane en mode Shorebird (`USE_SHOREBIRD=1`, Flutter `3.44.9`).

Les fichiers sont volontairement versionnés dans `docs/patches/` car le jeton CI n'a pas forcément le scope `workflow` pour écrire dans `.github/workflows/`. Aucun workflow n'est lancé automatiquement : les deux modèles sont en `workflow_dispatch` uniquement et doivent être appliqués puis lancés avec l'accord de Papa.

## 1. Appliquer les workflows

Copier les deux fichiers tels quels dans `.github/workflows/` depuis une machine ou un jeton autorisé à écrire dans ce dossier :

```bash
cp docs/patches/shorebird-patch.yml .github/workflows/shorebird-patch.yml
cp docs/patches/store-release.yml .github/workflows/store-release.yml
```

Puis committer **uniquement** ces deux ajouts de workflow dans une PR dédiée. Ne rien lancer tant que les Environments et les secrets ne sont pas créés (section 2) et que la PR n'est pas relue.

## 2. Secrets et Environments

Créer les secrets dans les Environments GitHub (jamais dans le dépôt) :

### Environment `production-patch`

Communs aux deux apps :

| Secret | Rôle |
| --- | --- |
| `SHOREBIRD_TOKEN` | Jeton Shorebird (lecture/patch) |
| `GALASS_REPOS_READ_TOKEN` | PAT lecture sur `Galass_Rider` et `Galass_Driver` (peut être un PAT dédié, ou le même que `GALASS_TOKEN` s'il a déjà la lecture) |

### Environment `production-release`

Communs :

| Secret | Rôle |
| --- | --- |
| `SHOREBIRD_TOKEN` | Jeton Shorebird |
| `GALASS_REPOS_READ_TOKEN` | PAT lecture sur `Galass_Rider`, `Galass_Driver` et `galass-certificates` |
| `GOOGLE_PLAY_JSON_KEY` | Contenu du JSON de service account Play **encodé en base64** (décodé dans `$RUNNER_TEMP`) |
| `MATCH_PASSWORD` | Mot de passe du dépôt privé `galass-certificates` |
| `ASC_KEY_ID` | Key ID App Store Connect |
| `ASC_ISSUER_ID` | Issuer ID App Store Connect |
| `ASC_KEY_P8_BASE64` | Contenu de la clé API `.p8` **encodé en base64** (décodé dans `$RUNNER_TEMP/AuthKey.p8`) |

Keystore Android — **Rider** (`Galass_Rider`) :

| Secret | Rôle |
| --- | --- |
| `RIDER_KEYSTORE_BASE64` | Keystore `.jks` encodé en base64 |
| `RIDER_KEY_ALIAS` | Alias de la clé |
| `RIDER_KEYSTORE_PASSWORD` | Mot de passe du keystore |
| `RIDER_KEY_PASSWORD` | Mot de passe de la clé |

Keystore Android — **Driver** (`Galass_Driver`) :

| Secret | Rôle |
| --- | --- |
| `KEYSTORE_BASE64` | Keystore `.jks` encodé en base64 |
| `KEY_ALIAS` | Alias de la clé |
| `KEYSTORE_PASSWORD` | Mot de passe du keystore |
| `KEY_PASSWORD` | Mot de passe de la clé |

Le workflow exporte les variables attendues par les Fastfile : `RIDER_KEYSTORE_PATH`, `RIDER_KEY_ALIAS`, `RIDER_KEYSTORE_PASSWORD`, `RIDER_KEY_PASSWORD` (Rider, avec aussi le fallback `KEYSTORE_*`/`KEY_ALIAS`), et `KEYSTORE_PATH`, `KEY_ALIAS`, `KEYSTORE_PASSWORD`, `KEY_PASSWORD` (Driver). Les fichiers décodés ne sont écrits que dans `$RUNNER_TEMP` (`umask 077`, `chmod 600`) et supprimés par l'étape `if: always()`.

## 3. Créer et verrouiller les Environments

Dans `Settings → Environments` du dépôt `galass-ci` :

1. Créer `production-patch` et `production-release`.
2. Ajouter des **Required reviewers** (Papa au minimum) : sans approbation, aucun job utilisant un secret ne démarre.
3. Restreindre les **Deployment branches and tags** à `main` et aux tags de release (`v*`), voire uniquement `main` si les releases sont dispatchées depuis `main`.
4. Ne pas autoriser les branches de PR à déployer.
5. Ajouter les secrets listés en section 2 uniquement dans l'Environment concerné.

## 4. Lancer un patch ou une release

### Patch OTA (`shorebird-patch.yml`)

Inputs : `app` (`rider`/`driver`), `platform` (`android`/`ios`/`both`), `ref` (branche/tag de l'app, défaut `main`), `release_version` (ex. `1.1.3+113`), `track` (`stable`/`staging`).

- `patch-android` : `shorebird patch --platforms=android` (Flutter `3.44.8`, aligné sur les releases actuelles).
- `patch-ios` : `shorebird patch --platforms=ios --no-codesign`, sans certificat Apple.
- `platform=both` lance les deux jobs après le job `validate`.

Les inputs `ref` et `release_version` sont validés par regex stricte dans `validate` ; toute valeur invalide arrête le workflow avant tout accès aux secrets.

### Release store (`store-release.yml`)

Inputs : `app` (`rider`/`driver`), `platform` (`android`/`ios`), `ref`, `track`.

Mapping des tracks vers les lanes Fastlane :

| Plateforme | Input `track` | Commande exécutée |
| --- | --- | --- |
| Android | `internal` | `bundle exec fastlane android internal` |
| Android | `alpha` | `bundle exec fastlane android alpha` |
| iOS | `beta` | `bundle exec fastlane ios beta` (TestFlight) |
| iOS | `release` | `bundle exec fastlane ios release` (App Store) |

`track` est validé selon `platform` dans `validate` (`internal`/`alpha` seulement pour Android, `beta`/`release` seulement pour iOS). `platform=both` est refusé avec un seul input `track` : lancer deux dispatches distincts (un Android, un iOS).

Le job Android installe Shorebird/Flutter `3.44.9`, Ruby et les dépendances Bundler, décode le keystore et le JSON Play dans `$RUNNER_TEMP`, exporte les variables du keystore choisies selon `app`, positionne `USE_SHOREBIRD=1` et `SHOREBIRD_FLUTTER_VERSION=3.44.9`, puis exécute la lane.

Le job iOS fait de même avec la clé API ASC (`.p8` dans `$RUNNER_TEMP`), un keychain temporaire dédié à Match, `MATCH_READONLY=1`, un accès lecture à `galass-certificates` via un en-tête git éphémère masqué, puis `bundle exec fastlane ios <track>`.

## 5. Sécurité anti-fuite

- Déclenchement `workflow_dispatch` uniquement, `permissions: contents: read`.
- Tous les jobs utilisant un secret portent `environment: production-patch` ou `production-release`.
- Aucune interpolation directe `${{ inputs.* }}` ou `${{ github.event.inputs.* }}` dans un bloc `run:` : tout passe par `env:` et le job `validate`.
- Aucun `set -x`, aucun affichage d'environnement complet ni de secret. Les secrets dérivés (jetons base64, mots de passe) sont masqués via `::add-mask::`.
- Checkouts privés avec `persist-credentials: false` ; aucun jeton dans une URL persistée. L'authentification git pour Match est éphémère (`GIT_CONFIG_COUNT`/`http.extraheader` et `MATCH_GIT_BASIC_AUTHORIZATION`).
- Nettoyage `if: always()` des fichiers sensibles dans `$RUNNER_TEMP`, suppression du keychain temporaire et restauration du keychain par défaut sur macOS.
- Actions officielles uniquement : `actions/checkout@v4`, `shorebirdtech/setup-shorebird@v1`, `ruby/setup-ruby@v1`.
- Le test de sécurité `scripts/test_release_workflows_security.sh` vérifie ces règles sur `docs/patches/*.yml`.

## 6. Migration depuis Codemagic sans coupure

1. Garder Codemagic actif tant qu'une release complète (Android + iOS) n'est pas passée au vert sur GitHub Actions.
2. Créer les Environments et secrets, faire relire la PR des workflows.
3. Lancer d'abord un patch de test ou une release Android `internal` depuis GitHub Actions, puis une release iOS `beta`.
4. Comparer les artefacts, numéros de build et métadonnées avec le dernier run Codemagic.
5. Seulement après une release store complète au vert sur GitHub Actions, désactiver les workflows Codemagic.

Rappel Flutter : les releases actuelles sont compilées en Flutter `3.44.8` ; un patch iOS sur ces releases risque un crash connu. Le patch iOS devient sûr après une release store compilée en Flutter `3.44.9` (révision `0cae2fc0a4`). Les workflows de release forcent `SHOREBIRD_FLUTTER_VERSION=3.44.9`. Ne pas utiliser d'autre version de Flutter que celles validées (`3.44.8` pour patcher les releases actuelles, `3.44.9` pour les nouvelles releases). Le projet n'a pas de flavors Flutter : ne passer ni option de flavor ni point d'entrée alternatif (les clés `flavors` de `shorebird.yaml` restent verrouillées par `test/shorebird_config_test.dart`).

## 7. Historique

- 2026-12-18 (PR à venir, branche `feat/shorebird-fastlane-workflows`) : ajout des workflows modèles `docs/patches/shorebird-patch.yml` (patch OTA Shorebird Android/iOS) et `docs/patches/store-release.yml` (release store Shorebird + Fastlane, remplacement de Codemagic), de la documentation secrets/Environments et du test de sécurité `scripts/test_release_workflows_security.sh`. Objectif : migrer les releases Rider/Driver vers GitHub Actions sans fuite de secret dans le dépôt public et sans coupure de service. Aucun lancement automatique, application dans `.github/workflows/` soumise à l'accord de Papa.
