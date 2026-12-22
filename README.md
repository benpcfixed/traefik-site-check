# traefik-site-check 1.0.0

*English version: [README.en.md](README.en.md)*

Vérifie en une commande ce que publie un Traefik : redirections HTTP vers
HTTPS, réponses HTTP et HTTPS, certificat servi pour chaque hôte (chaîne, nom,
émetteur, expiration), et contenu de `acme.json`. Les sites déclarés dans les
fichiers de Traefik peuvent être ajoutés automatiquement aux contrôles.

Le script ne modifie que son propre fichier de configuration, jamais Traefik.

## Prérequis

- bash 4 ou supérieur, `curl`, `openssl`.
- `python3` (bibliothèque standard) pour l'analyse de `acme.json`.
- Accès à Docker pour le mode `CONNECT=container` et pour lire `acme.json`
  dans le conteneur.

## Mise en place

```bash
cp traefik_site_check.conf.example traefik_site_check.conf
nano traefik_site_check.conf
./traefik_site_check.sh
```

Pour un affichage qui se rafraîchit : `watch -n 30 ./traefik_site_check.sh --no-color`.

## Configuration

Un seul fichier, une instruction par ligne, champs séparés par `|`.

| Ligne | Rôle |
|---|---|
| `set\|CLÉ\|valeur` | Paramètre (voir ci-dessous). |
| `domain\|nom\|fqdn` | Domaine, utilisable dans les URL sous la forme `{nom}`. |
| `section\|Titre` | Titre dans le rapport. |
| `redirect\|Libellé\|http://...` | Doit répondre 301, 302, 307 ou 308 vers `https://`. |
| `http\|Libellé\|http://...` | Doit répondre 2xx ou 3xx. |
| `https\|Libellé\|https://...\|RÉPONSE` | Ne doit pas répondre 5xx. `RÉPONSE`, facultatif, est la réponse attendue. Le certificat de l'hôte est contrôlé. |
| `site\|hôte[/chemin]\|RÉPONSE\|RÉPONSE_LOCALE` | Site complet : HTTPS et certificat, puis même requête envoyée à `LOCAL_URL`. `-` : chemin non contrôlé. |
| `ignore\|hôte` | Hôte jamais ajouté automatiquement. |

Une réponse attendue s'écrit `200`, `302,303` (l'une des deux) ou
`302>login.example.com` (redirection vers cet hôte ou un de ses sous-domaines).

| Paramètre | Rôle | Défaut |
|---|---|---|
| `LANG` | Langue du rapport : `fr` ou `en`. | `en` |
| `TRAEFIK_CONTAINER` | Nom du conteneur Traefik. | `traefik` |
| `CONNECT` | Cible des requêtes : `container`, `dns` ou une adresse IP. | `container` |
| `TIMEOUT` | Délai maximal par requête, en secondes. | `10` |
| `WARN_DAYS` | Seuil d'alerte avant expiration, en jours. | `30` |
| `VERIFY_CERT` | Vérifie la chaîne et le nom du certificat : `yes` ou `no`. | `yes` |
| `CHECK_CONTAINER` | État du conteneur Traefik : `yes`, `no`, ou `auto` (seulement si Docker sert déjà). | `auto` |
| `HTTPS_PORT` | Port HTTPS des lignes `site`. | `443` |
| `LOCAL_URL` | Point d'entrée de Traefik, second chemin des lignes `site`. | vide |
| `SYNC_DIR` | Dossier de configuration dynamique de Traefik. | vide |
| `EXPECTED_ISSUER` | Expression régulière attendue dans l'émetteur. Vide : tout émetteur accepté. | `let.s encrypt` |
| `CHECK_ACME` | Analyse de `acme.json` : `yes` ou `no`. | `yes` |
| `ACME_CONTAINER_PATH` | Chemin de `acme.json` dans le conteneur. | `/acme.json` |
| `ACME_HOST_FILE` | Chemin de `acme.json` sur l'hôte. Prioritaire s'il est renseigné. | vide |

### Le paramètre CONNECT

- `container` : les requêtes vont directement à l'IP du conteneur Traefik. Le
  DNS, un proxy ou un CDN placé devant sont contournés : c'est Traefik lui-même
  qui est testé, y compris le certificat qu'il sert.
- `dns` : résolution normale. C'est le chemin public qui est testé, CDN
  compris. Le certificat contrôlé est alors celui que voit un visiteur.
- une adresse IP : pour un Traefik sur un autre hôte.

Avec `container` ou une IP, les variables de proxy de l'environnement
(`HTTPS_PROXY`...) sont ignorées.

### Traefik derrière un tunnel ou un CDN

Un CDN peut répondre à la place d'un site arrêté, par exemple avec une page de
connexion. Avec `CONNECT=dns` et `LOCAL_URL`, chaque ligne `site` est contrôlée
deux fois dans le même passage : par l'adresse publique, puis directement sur
Traefik, avec le vrai nom d'hôte et `X-Forwarded-Proto: https`.

```
set|CONNECT|dns
set|LOCAL_URL|http://127.0.0.1:8080
site|app.example.com|302>login.example.com|403
```

### Ajout automatique des sites

Avec `SYNC_DIR`, chaque lancement commence par lire les règles `Host(...)` des
fichiers `*.yml`, `*.yaml` et `*.toml` du dossier. Les sites absents de la
configuration y sont ajoutés, puis contrôlés dans le même passage.

- L'ajout se fait sans réponse attendue : à compléter pour un contrôle strict.
- Rien n'est retiré automatiquement. Un site disparu des fichiers donne un
  avertissement.
- Les règles `HostRegexp(...)` sont signalées, à ajouter à la main.
- Les routes déclarées par des labels Docker ne sont pas lues.

### Ajouter ou retirer un site

```bash
./traefik_site_check.sh --add-host app.example.com
./traefik_site_check.sh --rm-host app.example.com
```

`--rm-host` retire toutes les lignes de contrôle de l'hôte. S'il est encore dans
les fichiers de Traefik, une ligne `ignore` évite son retour. `--add-host` lève
cette exclusion.

Avant toute modification, la configuration précédente est conservée dans
`traefik_site_check.conf.bak`.

## Options

| Option | Rôle |
|---|---|
| `-c`, `--config FICHIER` | Fichier de configuration. Défaut : `traefik_site_check.conf` à côté du script. |
| `-v`, `--verbose` | Affiche l'émetteur et la date d'expiration de chaque certificat. |
| `--log FICHIER` | Enregistre aussi le rapport, sans couleurs. |
| `--lang fr\|en` | Langue, prioritaire sur le fichier de configuration. |
| `--no-color` | Sortie sans couleurs. |
| `--no-sync` | N'ajoute pas les sites de `SYNC_DIR` pour ce lancement. |
| `--add-host HÔTE` | Ajoute un site, puis s'arrête. Répétable. |
| `--rm-host HÔTE` | Retire un site, puis s'arrête. Répétable. |

Code de retour : `0` sans erreur, `1` s'il y a au moins une erreur, `2` si la
configuration est invalide ou ne peut pas être modifiée. Les avertissements ne
changent pas le code de retour.

## Résultats

| Contrôle | OK | WARN | FAIL |
|---|---|---|---|
| `redirect` | 30x vers `https://` | | Tout autre cas |
| `http` | 2xx ou 3xx | 4xx | 5xx ou pas de réponse |
| `https` | Réponse correcte et certificat valide | Réponse inattendue, certificat illisible, émetteur inattendu, expiration proche | 5xx, pas de réponse, certificat expiré ou invalide |
| `site` | Comme `https` | Comme `https`, sauf réponse inattendue ; 404 local sans réponse attendue | Comme `https`, et réponse inattendue |
| `acme.json` | Certificat valide, domaine couvert | Expiration proche ou illisible, domaine non couvert, fichier illisible | |

`acme.json` contient aussi des clés privées. Le script n'en lit que les champs
`domain` et `certificate` et n'affiche rien d'autre.

## Tests

```bash
tests/run_tests.sh              # serveurs HTTP et HTTPS locaux, rien ne sort de la machine
tests/run_tests.sh --coverage   # liste aussi les lignes jamais exécutées
```

Historique des versions : [CHANGELOG.md](CHANGELOG.md).

## Licence

Libre et gratuit, sous licence [MIT](LICENSE).
