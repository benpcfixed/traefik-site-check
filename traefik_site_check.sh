#!/bin/bash
# =============================================================================
# traefik_site_check.sh 1.0.0 - checks the endpoints published by a Traefik
#   - HTTP -> HTTPS redirections
#   - HTTP and HTTPS answers (status code)
#   - certificate served for each host (chain, name, issuer, expiry)
#   - certificates stored in acme.json (domains, SANs, expiry, coverage)
# Everything site-specific lives in traefik_site_check.conf (see the example).
# The sites declared in the Traefik files can be added to it automatically
# (SYNC_DIR), or by hand with --add-host / --rm-host.
# Exit code: 0 = no failure, 1 = at least one failure, 2 = configuration error.
# =============================================================================

VERSION="1.0.0"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- defaults (overridden by "set|KEY|value" lines of the configuration) -------
CFG_LANG="en"
CFG_TRAEFIK_CONTAINER="traefik"
CFG_CONNECT="container"          # container | dns | <IP address>
CFG_TIMEOUT="10"
CFG_WARN_DAYS="30"
CFG_EXPECTED_ISSUER="let.s encrypt"
CFG_ACME_CONTAINER_PATH="/acme.json"
CFG_ACME_HOST_FILE=""
CFG_CHECK_ACME="yes"
CFG_CHECK_CONTAINER="auto"       # auto (only when Docker is needed) | yes | no
CFG_VERIFY_CERT="yes"            # chain and host name of the served certificate
CFG_HTTPS_PORT="443"             # port of the "site" lines
CFG_LOCAL_URL=""                 # ex: http://127.0.0.1:8080, second path of the "site" lines
CFG_SYNC_DIR=""                  # Traefik dynamic configuration (*.yml, *.yaml, *.toml)

CONFIG_FILE="$SCRIPT_DIR/traefik_site_check.conf"
VERBOSE=0; LOGFILE=""; OPT_LANG=""; USE_COLOR=1; SHOW_HELP=0; NO_SYNC=0
declare -a ADD_HOSTS=() RM_HOSTS=()

need_value() { # $1=option $2=number of remaining arguments $3=value
    if [[ $2 -lt 2 || -z "$3" || "$3" == -* ]]; then
        echo "Option $1 needs a value (see --help)" >&2
        exit 2
    fi
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -c|--config)  need_value "$1" $# "${2:-}"; CONFIG_FILE="$2"; shift 2 ;;
        --config=*)   CONFIG_FILE="${1#*=}"; shift ;;
        -v|--verbose) VERBOSE=1; shift ;;
        --log)        need_value "$1" $# "${2:-}"; LOGFILE="$2"; shift 2 ;;
        --log=*)      LOGFILE="${1#*=}"; shift ;;
        --lang)       need_value "$1" $# "${2:-}"; OPT_LANG="$2"; shift 2 ;;
        --lang=*)     OPT_LANG="${1#*=}"; shift ;;
        --add-host)   need_value "$1" $# "${2:-}"; ADD_HOSTS+=("$2"); shift 2 ;;
        --add-host=*) ADD_HOSTS+=("${1#*=}"); shift ;;
        --rm-host)    need_value "$1" $# "${2:-}"; RM_HOSTS+=("$2"); shift 2 ;;
        --rm-host=*)  RM_HOSTS+=("${1#*=}"); shift ;;
        --no-sync)    NO_SYNC=1; shift ;;
        --no-color)   USE_COLOR=0; shift ;;
        -V|--version) echo "traefik_site_check $VERSION"; exit 0 ;;
        -h|--help)    SHOW_HELP=1; shift ;;
        *) echo "Unknown option: $1 (see --help)" >&2; exit 2 ;;
    esac
done

# =============================================================================
# MESSAGES
# =============================================================================
declare -A M_en M_fr

M_en[title]="Traefik check - endpoints"
M_en[date]="Date"
M_en[target]="Target"
M_en[target_dns]="DNS resolution (requests follow the public path)"
M_en[domains]="Domains"
M_en[sec_traefik]="Traefik"
M_en[container_ok]="Container '%s' is running"
M_en[container_ko]="Container '%s' is NOT running "
M_en[no_ip]="Cannot read the IP address of container '%s'"
M_en[curl_fail]="curl exit=%s (timeout or connection refused)"
M_en[http_5xx]="HTTP %s (server error)"
M_en[http_unexpected]="HTTP %s (expected %s)"
M_en[cert_unreadable]="HTTP %s - certificate unreadable"
M_en[issuer_unexpected]="HTTP %s - unexpected issuer: %s"
M_en[cert_expiring]="HTTP %s - certificate expires in %s days"
M_en[https_ok]="HTTP %s - certificate valid for %s days"
M_en[v_issuer]="Issuer : %s"
M_en[v_expiry]="Expires: %s (%s days)"
M_en[redirect_ok]="HTTP %s -> HTTPS"
M_en[redirect_ko]="HTTP %s - no HTTPS redirect (location: '%s')"
M_en[http_ok]="HTTP %s%s"
M_en[http_unreachable]="HTTP %s - unreachable"
M_en[http_odd]="HTTP %s unexpected (location: '%s')"
M_en[empty]="empty"
M_en[sec_acme]="Certificates in acme.json"
M_en[acme_unreadable]="Cannot read acme.json (%s)"
M_en[acme_no_python]="python3 not found: acme.json not analysed"
M_en[acme_resolver]="Resolver: %s - %s certificate(s)"
M_en[acme_cert]="%s - expires in %s days"
M_en[acme_cert_nodate]="%s - expiry unreadable"
M_en[acme_cert_expiring]="%s - EXPIRES IN %s DAYS"
M_en[acme_covered]="Domain covered: %s"
M_en[acme_not_covered]="No certificate in acme.json for: %s"
M_en[summary]="Summary"
M_en[total]="Total"
M_en[errors]="Failures"
M_en[warnings]="Warnings"
M_en[end_fail]="Failures detected - check: docker logs %s --tail 100"
M_en[end_warn]="Warnings present - see the details above."
M_en[end_ok]="Everything is OK."
M_en[report_saved]="Report saved: %s"
M_en[cfg_missing]="Configuration file not found: %s"
M_en[cfg_bad_line]="%s line %s: unknown line type '%s'"
M_en[cfg_bad_set]="%s line %s: unknown setting '%s'"
M_en[cfg_bad_url]="%s line %s: invalid URL '%s'"
M_en[cfg_bad_placeholder]="%s line %s: unknown domain in '%s' (declare it with domain|name|fqdn)"
M_en[cfg_no_checks]="No check defined in %s"
M_en[need_tool]="Required tool not found: %s"
M_en[container_health]="Container '%s' is running but its health is: %s"
M_en[container_noaccess]="Docker not accessible (run with sudo?): container not checked"
M_en[cert_invalid]="HTTP %s - INVALID certificate: %s"
M_en[cert_expired]="HTTP %s - EXPIRED certificate (%s)"
M_en[http_expected_ok]="HTTP %s"
M_en[http_no_route]="HTTP 404 - no Traefik route for this path, or page not found"
M_en[got_location]="%s to %s"
M_en[sec_sync]="Sites declared in the Traefik files"
M_en[sync_ok]="%s site(s) found, configuration up to date"
M_en[sync_added]="added to the configuration"
M_en[sync_memory]="missing, checked but NOT saved: configuration not writable"
M_en[sync_gone]="no longer in the Traefik files (remove it with --rm-host)"
M_en[sync_unreadable]="Directory not readable: %s"
M_en[sync_empty]="No Host() rule found in %s"
M_en[sync_skipped]="Rule without a fixed host name, to add by hand: %s"
M_en[added_section]="Added sites"
M_en[host_added]="Added: %s"
M_en[host_added_public]="Added: %s (not in the Traefik files: local path not checked)"
M_en[host_exists]="Already in the configuration: %s"
M_en[host_removed]="Removed: %s (%s line(s))"
M_en[host_ignored]="Still in the Traefik files: %s will be ignored from now on"
M_en[host_unknown]="Not in the configuration: %s"
M_en[host_invalid]="Invalid host name: %s"
M_en[backup]="Previous configuration kept in %s"
M_en[cfg_not_writable]="Cannot modify %s"
M_en[cfg_bad_value]="Invalid value for %s: '%s'"
M_en[cfg_bad_expected]="%s line %s: invalid expected answer '%s' (ex: 200, 302,303 or 302>login.example.com)"
M_en[cfg_bad_site]="%s line %s: invalid site '%s'"

M_fr[title]="Verification Traefik - endpoints"
M_fr[date]="Date"
M_fr[target]="Cible"
M_fr[target_dns]="resolution DNS (les requetes suivent le chemin public)"
M_fr[domains]="Domaines"
M_fr[sec_traefik]="Traefik"
M_fr[container_ok]="Conteneur '%s' en cours d'execution"
M_fr[container_ko]="Conteneur '%s' NON demarre"
M_fr[no_ip]="Impossible de recuperer l'IP du conteneur '%s'"
M_fr[curl_fail]="curl exit=%s (timeout ou connexion refusee)"
M_fr[http_5xx]="HTTP %s (erreur serveur)"
M_fr[http_unexpected]="HTTP %s (attendu %s)"
M_fr[cert_unreadable]="HTTP %s - certificat illisible"
M_fr[issuer_unexpected]="HTTP %s - emetteur inattendu : %s"
M_fr[cert_expiring]="HTTP %s - le certificat expire dans %s j"
M_fr[https_ok]="HTTP %s - certificat valide encore %s j"
M_fr[v_issuer]="Emetteur : %s"
M_fr[v_expiry]="Expire   : %s (%s j)"
M_fr[redirect_ok]="HTTP %s -> HTTPS"
M_fr[redirect_ko]="HTTP %s - pas de redirection HTTPS (location : '%s')"
M_fr[http_ok]="HTTP %s%s"
M_fr[http_unreachable]="HTTP %s - injoignable"
M_fr[http_odd]="HTTP %s inattendu (location : '%s')"
M_fr[empty]="vide"
M_fr[sec_acme]="Certificats dans acme.json"
M_fr[acme_unreadable]="Impossible de lire acme.json (%s)"
M_fr[acme_no_python]="python3 introuvable : acme.json non analyse"
M_fr[acme_resolver]="Resolveur : %s - %s certificat(s)"
M_fr[acme_cert]="%s - expire dans %s j"
M_fr[acme_cert_nodate]="%s - expiration illisible"
M_fr[acme_cert_expiring]="%s - EXPIRE DANS %s J"
M_fr[acme_covered]="Domaine couvert : %s"
M_fr[acme_not_covered]="Aucun certificat dans acme.json pour : %s"
M_fr[summary]="Resume"
M_fr[total]="Total"
M_fr[errors]="Erreurs"
M_fr[warnings]="Avertissements"
M_fr[end_fail]="Erreurs detectees - verifier : docker logs %s --tail 100"
M_fr[end_warn]="Avertissements presents - voir les details ci-dessus."
M_fr[end_ok]="Tout est OK."
M_fr[report_saved]="Rapport sauvegarde : %s"
M_fr[cfg_missing]="Fichier de configuration introuvable : %s"
M_fr[cfg_bad_line]="%s ligne %s : type de ligne inconnu '%s'"
M_fr[cfg_bad_set]="%s ligne %s : parametre inconnu '%s'"
M_fr[cfg_bad_url]="%s ligne %s : URL invalide '%s'"
M_fr[cfg_bad_placeholder]="%s ligne %s : domaine inconnu dans '%s' (a declarer avec domain|nom|fqdn)"
M_fr[cfg_no_checks]="Aucun controle defini dans %s"
M_fr[need_tool]="Outil requis introuvable : %s"
M_fr[container_health]="Conteneur '%s' en cours d'execution, mais son etat de sante est : %s"
M_fr[container_noaccess]="Docker inaccessible (lancer avec sudo ?) : conteneur non controle"
M_fr[cert_invalid]="HTTP %s - certificat INVALIDE : %s"
M_fr[cert_expired]="HTTP %s - certificat EXPIRE (%s)"
M_fr[http_expected_ok]="HTTP %s"
M_fr[http_no_route]="HTTP 404 - aucune route Traefik pour ce chemin, ou page absente"
M_fr[got_location]="%s vers %s"
M_fr[sec_sync]="Sites declares dans les fichiers de Traefik"
M_fr[sync_ok]="%s site(s) trouve(s), configuration a jour"
M_fr[sync_added]="ajoute a la configuration"
M_fr[sync_memory]="manquant, controle mais NON enregistre : configuration non modifiable"
M_fr[sync_gone]="absent des fichiers de Traefik (a retirer avec --rm-host)"
M_fr[sync_unreadable]="Dossier illisible : %s"
M_fr[sync_empty]="Aucune regle Host() dans %s"
M_fr[sync_skipped]="Regle sans nom d'hote fixe, a ajouter a la main : %s"
M_fr[added_section]="Sites ajoutes"
M_fr[host_added]="Ajoute : %s"
M_fr[host_added_public]="Ajoute : %s (absent des fichiers de Traefik : chemin local non controle)"
M_fr[host_exists]="Deja dans la configuration : %s"
M_fr[host_removed]="Retire : %s (%s ligne(s))"
M_fr[host_ignored]="Encore dans les fichiers de Traefik : %s sera desormais ignore"
M_fr[host_unknown]="Absent de la configuration : %s"
M_fr[host_invalid]="Nom d'hote invalide : %s"
M_fr[backup]="Configuration precedente conservee dans %s"
M_fr[cfg_not_writable]="Impossible de modifier %s"
M_fr[cfg_bad_value]="Valeur invalide pour %s : '%s'"
M_fr[cfg_bad_expected]="%s ligne %s : reponse attendue invalide '%s' (ex : 200, 302,303 ou 302>login.example.com)"
M_fr[cfg_bad_site]="%s ligne %s : site invalide '%s'"

t() { # $1=key, then printf arguments
    local key="$1" fmt; shift
    if [[ "$CFG_LANG" == "fr" ]]; then fmt="${M_fr[$key]:-${M_en[$key]:-$key}}"; else fmt="${M_en[$key]:-$key}"; fi
    # shellcheck disable=SC2059
    printf -- "$fmt" "$@"
}

show_help() {
    if [[ "$CFG_LANG" == "fr" ]]; then
        cat << HELPEOF

traefik_site_check $VERSION - verification des endpoints publies par Traefik

USAGE :
  ./traefik_site_check.sh [options]

OPTIONS :
  -c, --config FICHIER   Fichier de configuration (defaut : traefik_site_check.conf
                         a cote du script)
  -v, --verbose          Affiche l'emetteur et la date d'expiration de chaque certificat
      --log FICHIER      Enregistre aussi le rapport (sans couleurs) dans FICHIER
      --lang fr|en       Langue (prioritaire sur le fichier de configuration)
      --no-color         Sortie sans couleurs
      --no-sync          N'ajoute pas les sites des fichiers de Traefik (SYNC_DIR)
      --add-host HOTE    Ajoute un site a la configuration, puis s'arrete
      --rm-host HOTE     Retire un site de la configuration, puis s'arrete
  -V, --version          Version
  -h, --help             Cette aide

CODE DE RETOUR : 0 = aucune erreur, 1 = au moins une erreur, 2 = configuration invalide

HELPEOF
    else
        cat << HELPEOF

traefik_site_check $VERSION - checks the endpoints published by Traefik

USAGE:
  ./traefik_site_check.sh [options]

OPTIONS:
  -c, --config FILE      Configuration file (default: traefik_site_check.conf next
                         to the script)
  -v, --verbose          Shows the issuer and the expiry date of every certificate
      --log FILE         Also writes the report (without colours) to FILE
      --lang fr|en       Language (takes precedence over the configuration file)
      --no-color         Output without colours
      --no-sync          Does not add the sites of the Traefik files (SYNC_DIR)
      --add-host HOST    Adds a site to the configuration, then stops
      --rm-host HOST     Removes a site from the configuration, then stops
  -V, --version          Version
  -h, --help             This help

EXIT CODE: 0 = no failure, 1 = at least one failure, 2 = invalid configuration

HELPEOF
    fi
}

# =============================================================================
# CONFIGURATION
#   set|KEY|value          setting
#   domain|name|fqdn       domain, used in URLs as {name}
#   section|title          heading in the report
#   redirect|label|url     HTTP URL that must redirect to https://
#   http|label|url         HTTP URL that must answer 2xx or 3xx
#   https|label|url|code   HTTPS URL: status (optional expected code) + certificate
#   site|host[/path]|answer|local answer
#                          whole site: HTTPS + certificate, then the same request
#                          sent to LOCAL_URL ("-" = path not checked)
#   ignore|host            host never added automatically
# =============================================================================
declare -A DOMAIN_OF=()
declare -a DOMAIN_NAMES=()
declare -a CHECKS=()
declare -A KNOWN_HOST=() IGNORED=()

is_host() { # letters, digits, "-", "_" and "." only: safe in a URL and in the configuration
    local LC_ALL=C label='[a-z0-9_]([a-z0-9_-]{0,61}[a-z0-9_])?'
    [[ ${#1} -le 253 && "$1" =~ ^${label}(\.${label})*$ ]]
}

is_site() { # host, optionally followed by /path
    local LC_ALL=C
    is_host "${1%%/*}" || return 1
    [[ "$1" != */* || "/${1#*/}" =~ ^/[A-Za-z0-9._~%/?=\&+,:@-]*$ ]]
}

is_expected() { # "", 200, 302,303 or 302>host
    [[ -z "$1" ]] && return 0
    [[ "$1" =~ ^[1-5][0-9][0-9](,[1-5][0-9][0-9])*(\>.+)?$ ]] || return 1
    [[ "$1" != *">"* ]] || is_host "${1#*>}"
}

# Text received from a server: no control character may reach the terminal.
clean() { LC_ALL=C tr -c '\040-\176' '?' <<< "$1" | sed 's/?$//'; }

trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"; printf '%s' "$s"; }

config_error() { echo "ERROR: $1" >&2; exit 2; }

expand_url() { # $1=url with {name} placeholders ; prints the URL, returns 1 on unknown name
    local url="$1" name
    for name in "${DOMAIN_NAMES[@]}"; do
        url="${url//\{${name}\}/${DOMAIN_OF[$name]}}"
    done
    [[ "$url" == *"{"* ]] && return 1
    printf '%s' "$url"
}

parse_url() { # sets U_HOST and U_PORT
    local rest="${1#*://}" hostport
    hostport="${rest%%/*}"
    U_HOST="${hostport%%:*}"
    if [[ "$hostport" == *:* ]]; then
        U_PORT="${hostport##*:}"
    elif [[ "$1" == https://* ]]; then
        U_PORT=443
    else
        U_PORT=80
    fi
}

site_target() { # $1=host[/path] of a "site" line ; prints it expanded, host in lower case
    local target host
    target="$(expand_url "$1")" || return 1
    host="${target%%/*}"
    target="${host,,}${target#"$host"}"
    is_site "$target" || return 1
    printf '%s' "$target"
}

check_settings() { # the values end up in comparisons and command lines: no surprise allowed
    local key var
    for key in TIMEOUT WARN_DAYS HTTPS_PORT; do
        var="CFG_$key"
        [[ "${!var}" =~ ^[1-9][0-9]{0,4}$ ]] || config_error "$(t cfg_bad_value "$key" "${!var}")"
    done
    for key in CHECK_ACME VERIFY_CERT; do
        var="CFG_$key"
        [[ "${!var}" =~ ^(yes|no)$ ]] || config_error "$(t cfg_bad_value "$key" "${!var}")"
    done
    [[ "$CFG_CHECK_CONTAINER" =~ ^(auto|yes|no)$ ]] || config_error "$(t cfg_bad_value CHECK_CONTAINER "$CFG_CHECK_CONTAINER")"
    [[ "$CFG_TRAEFIK_CONTAINER" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || config_error "$(t cfg_bad_value TRAEFIK_CONTAINER "$CFG_TRAEFIK_CONTAINER")"
    [[ "$CFG_CONNECT" =~ ^(container|dns|[0-9.]+|[0-9a-fA-F:]*:[0-9a-fA-F:.]*)$ ]] || config_error "$(t cfg_bad_value CONNECT "$CFG_CONNECT")"
    if [[ -n "$CFG_LOCAL_URL" ]]; then
        [[ "$CFG_LOCAL_URL" =~ ^https?://[^/?#@[:space:]]+$ ]] && parse_url "$CFG_LOCAL_URL" \
            && is_host "${U_HOST,,}" && [[ "$U_PORT" =~ ^[0-9]{1,5}$ ]] \
            || config_error "$(t cfg_bad_value LOCAL_URL "$CFG_LOCAL_URL")"
    fi
    if [[ -n "$CFG_EXPECTED_ISSUER" ]]; then
        grep -qE -- "$CFG_EXPECTED_ISSUER" <<< "" 2>/dev/null
        [[ $? -le 1 ]] || config_error "$(t cfg_bad_value EXPECTED_ISSUER "$CFG_EXPECTED_ISSUER")"
    fi
}

# shellcheck disable=SC2094  # the file is only read, its name goes to the messages
load_config() {
    [[ -f "$CONFIG_FILE" ]] || config_error "$(t cfg_missing "$CONFIG_FILE")"
    DOMAIN_OF=(); DOMAIN_NAMES=(); CHECKS=(); KNOWN_HOST=(); IGNORED=()
    local line n=0 kind a b c url
    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n + 1))
        line="$(trim "$line")"
        [[ -z "$line" || "$line" == \#* ]] && continue
        IFS='|' read -r kind a b c <<< "$line"
        kind="$(trim "$kind")"; a="$(trim "$a")"; b="$(trim "$b")"; c="$(trim "$c")"
        case "$kind" in
            set)
                case "$a" in
                    LANG)                CFG_LANG="$b" ;;
                    TRAEFIK_CONTAINER)   CFG_TRAEFIK_CONTAINER="$b" ;;
                    CONNECT)             CFG_CONNECT="$b" ;;
                    TIMEOUT)             CFG_TIMEOUT="$b" ;;
                    WARN_DAYS)           CFG_WARN_DAYS="$b" ;;
                    EXPECTED_ISSUER)     CFG_EXPECTED_ISSUER="$b" ;;
                    ACME_CONTAINER_PATH) CFG_ACME_CONTAINER_PATH="$b" ;;
                    ACME_HOST_FILE)      CFG_ACME_HOST_FILE="$b" ;;
                    CHECK_ACME)          CFG_CHECK_ACME="$b" ;;
                    CHECK_CONTAINER)     CFG_CHECK_CONTAINER="$b" ;;
                    VERIFY_CERT)         CFG_VERIFY_CERT="$b" ;;
                    HTTPS_PORT)          CFG_HTTPS_PORT="$b" ;;
                    LOCAL_URL)           CFG_LOCAL_URL="${b%/}" ;;
                    SYNC_DIR)            CFG_SYNC_DIR="$b" ;;
                    *) config_error "$(t cfg_bad_set "$CONFIG_FILE" "$n" "$a")" ;;
                esac
                ;;
            domain)
                DOMAIN_NAMES+=("$a")
                DOMAIN_OF[$a]="$b"
                ;;
            section)
                CHECKS+=("section|$a")
                ;;
            redirect|http|https)
                url="$(expand_url "$b")" || config_error "$(t cfg_bad_placeholder "$CONFIG_FILE" "$n" "$b")"
                if [[ "$kind" == "https" && "$url" != https://* ]] || [[ "$kind" != "https" && "$url" != http://* ]]; then
                    config_error "$(t cfg_bad_url "$CONFIG_FILE" "$n" "$url")"
                fi
                parse_url "$url"
                if ! is_host "${U_HOST,,}" || [[ ! "$U_PORT" =~ ^[0-9]{1,5}$ ]]; then
                    config_error "$(t cfg_bad_url "$CONFIG_FILE" "$n" "$url")"
                fi
                if [[ "$kind" == "https" ]] && ! is_expected "$c"; then
                    config_error "$(t cfg_bad_expected "$CONFIG_FILE" "$n" "$c")"
                fi
                KNOWN_HOST[${U_HOST,,}]=1
                CHECKS+=("$kind|$a|$url|$c")
                ;;
            site)
                url="$(site_target "$a")" || config_error "$(t cfg_bad_site "$CONFIG_FILE" "$n" "$a")"
                [[ "$b" == "-" ]] || is_expected "$b" || config_error "$(t cfg_bad_expected "$CONFIG_FILE" "$n" "$b")"
                [[ "$c" == "-" ]] || is_expected "$c" || config_error "$(t cfg_bad_expected "$CONFIG_FILE" "$n" "$c")"
                KNOWN_HOST[${url%%/*}]=1
                CHECKS+=("site|$url|$b|$c")
                ;;
            ignore)
                is_host "${a,,}" || config_error "$(t cfg_bad_site "$CONFIG_FILE" "$n" "$a")"
                IGNORED[${a,,}]=1
                ;;
            *) config_error "$(t cfg_bad_line "$CONFIG_FILE" "$n" "$kind")" ;;
        esac
    done < "$CONFIG_FILE"
    [[ -n "$OPT_LANG" ]] && CFG_LANG="$OPT_LANG"
    check_settings
}

# the language is needed before the configuration is fully read (error messages)
[[ -n "$OPT_LANG" ]] && CFG_LANG="$OPT_LANG"
if [[ -z "$OPT_LANG" && -f "$CONFIG_FILE" ]]; then
    early="$(sed -n 's/^[[:space:]]*set|[[:space:]]*LANG[[:space:]]*|[[:space:]]*\([a-z]*\).*/\1/p' "$CONFIG_FILE" | tail -1)"
    [[ -n "$early" ]] && CFG_LANG="$early"
fi
if [[ $SHOW_HELP -eq 1 ]]; then show_help; exit 0; fi
load_config

# =============================================================================
# OUTPUT
# =============================================================================
if [[ $USE_COLOR -eq 1 && -t 1 ]]; then
    RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'
    CYAN=$'\033[0;36m'; BOLD=$'\033[1m'; RESET=$'\033[0m'
else
    RED=''; GREEN=''; YELLOW=''; CYAN=''; BOLD=''; RESET=''
fi

log() {
    printf '%s\n' "$1"
    if [[ -n "$LOGFILE" ]]; then
        printf '%s\n' "$1" | sed 's/\x1b\[[0-9;]*m//g' >> "$LOGFILE"
    fi
}

TOTAL=0; OK=0; WARN=0; FAIL=0

result() { # $1=ok|warn|fail $2=label $3=detail
    local tag color
    TOTAL=$((TOTAL + 1))
    case "$1" in
        ok)   tag="OK  "; color="$GREEN";  OK=$((OK + 1)) ;;
        warn) tag="WARN"; color="$YELLOW"; WARN=$((WARN + 1)) ;;
        *)    tag="FAIL"; color="$RED";    FAIL=$((FAIL + 1)) ;;
    esac
    log "  ${color}${tag}${RESET} $(printf '%-44s' "$2") ${color}${3}${RESET}"
}

# =============================================================================
# CHECKS
# =============================================================================
TARGET_IP=""        # empty = DNS resolution

curl_probe() { # $1=url ; prints "code|redirect_url", returns the curl exit code
    local -a opts=(-s -k -o /dev/null -w '%{http_code}|%{redirect_url}'
                   --max-time "$CFG_TIMEOUT" --connect-timeout "$CFG_TIMEOUT")
    parse_url "$1"
    # A fixed target is reached directly: a proxy from the environment
    # (HTTPS_PROXY...) would test another path, or not reach it at all.
    [[ -n "$TARGET_IP" ]] && opts+=(--resolve "${U_HOST}:${U_PORT}:${TARGET_IP}" --noproxy '*')
    curl "${opts[@]}" "$1" 2>/dev/null
}

days_until() { # $1=date as printed by openssl ; prints the number of days
    local exp_ts
    exp_ts="$(date -d "$1" +%s 2>/dev/null || date -j -f '%b %d %T %Y %Z' "$1" +%s 2>/dev/null)" || return 1
    [[ -n "$exp_ts" ]] || return 1
    local left=$(( exp_ts - $(date +%s) ))
    # expired since less than a day must not read as "0 days left"
    if [[ $left -lt 0 ]]; then echo $(( left / 86400 - 1 )); else echo $(( left / 86400 )); fi
}

answer_matches() { # $1=code $2=location $3=expected ("302,303" or "302>host")
    local codes="${3%%>*}" host
    [[ ",$codes," == *",$1,"* ]] || return 1
    [[ "$3" == *">"* ]] || return 0
    # the host of the redirection, or one of its subdomains
    host="${2#*://}"; host="${host%%[/?#:]*}"; host="${host,,}"
    [[ "$host" == "${3#*>}" || "$host" == *".${3#*>}" ]]
}

describe() { # $1=code $2=location ; prints "302 to https://..."
    if [[ -n "$2" ]]; then t got_location "$1" "$2"; else printf '%s' "$1"; fi
}

# One TLS handshake per host:port, reused by every URL of that host.
declare -A CERT_ISSUER=() CERT_END=() CERT_DONE=() CERT_ERROR=()

fetch_cert() { # $1=host $2=port
    local key="${1}:${2}" session info verify
    [[ -n "${CERT_DONE[$key]:-}" ]] && return 0
    CERT_DONE[$key]=1
    # Same target as curl: the certificate checked is the one Traefik serves,
    # not the one of a proxy or CDN placed in front of it.
    session="$(echo | timeout "$CFG_TIMEOUT" openssl s_client -connect "${TARGET_IP:-$1}:${2}" \
            -servername "$1" -verify_hostname "$1" 2>/dev/null)"
    info="$(openssl x509 -noout -issuer -enddate 2>/dev/null <<< "$session")"
    verify="$(sed -n 's/^ *Verify return code: *//p' <<< "$session" | head -1)"
    [[ "$verify" == "0 "* ]] || CERT_ERROR[$key]="$(clean "${verify:-?}")"
    CERT_ISSUER[$key]="$(clean "$(sed -n 's/^issuer= *//p' <<< "$info")")"
    CERT_END[$key]="$(sed -n 's/^notAfter=//p' <<< "$info")"
}

check_https() { # $1=label $2=url $3=expected answer (optional) $4=result when it differs
    local out code location rc key issuer enddate days=""
    out="$(curl_probe "$2")"; rc=$?
    code="${out%%|*}"; location="$(clean "${out#*|}")"
    parse_url "$2"
    key="${U_HOST}:${U_PORT}"
    fetch_cert "$U_HOST" "$U_PORT"
    issuer="${CERT_ISSUER[$key]}"; enddate="${CERT_END[$key]}"
    [[ -n "$enddate" ]] && days="$(days_until "$enddate")"

    if [[ $rc -ne 0 ]]; then
        result fail "$1" "$(t curl_fail "$rc")"
    elif [[ -n "$3" ]] && ! answer_matches "$code" "$location" "$3"; then
        if [[ "$code" -ge 500 ]]; then
            result fail "$1" "$(t http_5xx "$code")"
        else
            result "${4:-warn}" "$1" "$(t http_unexpected "$(describe "$code" "$location")" "$3")"
        fi
    elif [[ -z "$3" && "$code" -ge 500 ]]; then
        result fail "$1" "$(t http_5xx "$code")"
    elif [[ -z "$issuer" ]]; then
        result warn "$1" "$(t cert_unreadable "$code")"
    elif [[ -n "$days" && "$days" -lt 0 ]]; then
        result fail "$1" "$(t cert_expired "$code" "$enddate")"
    elif [[ "$CFG_VERIFY_CERT" == "yes" && -n "${CERT_ERROR[$key]:-}" ]]; then
        result fail "$1" "$(t cert_invalid "$code" "${CERT_ERROR[$key]}")"
    elif [[ -n "$CFG_EXPECTED_ISSUER" ]] && ! grep -qiE -- "$CFG_EXPECTED_ISSUER" <<< "$issuer"; then
        result warn "$1" "$(t issuer_unexpected "$code" "$issuer")"
    elif [[ -n "$days" && "$days" -lt "$CFG_WARN_DAYS" ]]; then
        result warn "$1" "$(t cert_expiring "$code" "$days")"
    else
        result ok "$1" "$(t https_ok "$code" "${days:-?}")"
    fi
    if [[ $VERBOSE -eq 1 && -n "$issuer" ]]; then
        log "       ${CYAN}$(t v_issuer "$issuer")${RESET}"
        [[ -n "$enddate" ]] && log "       ${CYAN}$(t v_expiry "$enddate" "${days:-?}")${RESET}"
    fi
}

check_redirect() { # $1=label $2=url
    local out code location
    out="$(curl_probe "$2")"
    code="${out%%|*}"; location="$(clean "${out#*|}")"
    if [[ "$code" =~ ^30[1278]$ && "$location" == https://* ]]; then
        result ok "$1" "$(t redirect_ok "$code")"
    else
        result fail "$1" "$(t redirect_ko "${code:-000}" "${location:-$(t empty)}")"
    fi
}

check_http() { # $1=label $2=url
    local out code location dest=""
    out="$(curl_probe "$2")"
    code="${out%%|*}"; location="$(clean "${out#*|}")"
    [[ -z "$code" ]] && code="000"
    if [[ "$code" =~ ^[23] ]]; then
        [[ "$code" =~ ^3 ]] && dest=" -> ${location:-?}"
        result ok "$1" "$(t http_ok "$code" "$dest")"
    elif [[ "$code" == "000" || "$code" -ge 500 ]]; then
        result fail "$1" "$(t http_unreachable "$code")"
    else
        result warn "$1" "$(t http_odd "$code" "${location:-$(t empty)}")"
    fi
}

check_local() { # $1=label $2=host[/path] $3=expected answer (optional)
    # Same request as the one a tunnel or a proxy placed in front of Traefik sends:
    # plain connection to LOCAL_URL, real host name, original scheme in a header.
    local out code location rc host="${2%%/*}" path="/"
    [[ "$2" == */* ]] && path="/${2#*/}"
    parse_url "$CFG_LOCAL_URL"
    out="$(curl -s -k -o /dev/null -w '%{http_code}|%{redirect_url}' --noproxy '*' \
            --max-time "$CFG_TIMEOUT" --connect-timeout "$CFG_TIMEOUT" \
            --connect-to "${host}:${U_PORT}:${U_HOST}:${U_PORT}" \
            -H "Host: ${host}" -H "X-Forwarded-Proto: https" \
            "${CFG_LOCAL_URL%%://*}://${host}:${U_PORT}${path}" 2>/dev/null)"; rc=$?
    code="${out%%|*}"; location="$(clean "${out#*|}")"
    if [[ $rc -ne 0 ]]; then
        result fail "$1" "$(t curl_fail "$rc")"
    elif [[ -n "$3" ]]; then
        if answer_matches "$code" "$location" "$3"; then
            result ok "$1" "$(t http_expected_ok "$code")"
        else
            result fail "$1" "$(t http_unexpected "$(describe "$code" "$location")" "$3")"
        fi
    elif [[ "$code" -ge 500 ]]; then
        result fail "$1" "$(t http_5xx "$code")"
    elif [[ "$code" == "404" ]]; then
        result warn "$1" "$(t http_no_route)"
    else
        result ok "$1" "$(t http_expected_ok "$code")"
    fi
}

check_site() { # $1=host[/path] $2=expected answer $3=expected local answer ("-" = not checked)
    local host="${1%%/*}" port="" tag="https"
    [[ "$CFG_CONNECT" == "dns" ]] && tag="public"
    [[ "$CFG_HTTPS_PORT" != "443" ]] && port=":$CFG_HTTPS_PORT"
    if [[ "$2" != "-" ]]; then
        if [[ "$1" == */* ]]; then
            check_https "$1 ($tag)" "https://${host}${port}/${1#*/}" "$2" fail
        else
            check_https "$1 ($tag)" "https://${host}${port}/" "$2" fail
        fi
    fi
    if [[ -n "$CFG_LOCAL_URL" && "$3" != "-" ]]; then
        check_local "$1 (local)" "$1" "$3"
    fi
}

# -----------------------------------------------------------------------------
# Sites of the Traefik files. Only host names are read, and only valid ones are
# written to the configuration.
# -----------------------------------------------------------------------------
declare -A FILE_HOST=()
declare -a FILE_SKIPPED=()

read_traefik_hosts() { # fills FILE_HOST ; returns 1 when the directory is not readable
    FILE_HOST=(); FILE_SKIPPED=()
    [[ -d "$CFG_SYNC_DIR" && -r "$CFG_SYNC_DIR" && -x "$CFG_SYNC_DIR" ]] || return 1
    local rules item name file
    local -a files=()
    while IFS= read -r -d '' file; do
        [[ -r "$file" ]] || return 1
        files+=("$file")
    done < <(find -L "$CFG_SYNC_DIR" -type f \( -name '*.yml' -o -name '*.yaml' -o -name '*.toml' \) -print0 2>/dev/null)
    [[ ${#files[@]} -gt 0 ]] || return 0
    # comments dropped, then every Host(...) that is not negated
    rules="$(sed -E 's/(^|[[:space:]])#.*$//' -- "${files[@]}" | grep -oE '(^|[^A-Za-z!])Host(Regexp)?\([^)]*\)')"
    while IFS= read -r item; do
        [[ -z "$item" ]] && continue
        if [[ "$item" == *HostRegexp\(* ]]; then
            FILE_SKIPPED+=("$(clean "${item#"${item%%Host*}"}")")
            continue
        fi
        item="${item#*\(}"; item="${item%\)}"
        while IFS= read -r name; do
            name="${name//[\\\`\"\'[:space:]]/}"; name="${name,,}"
            [[ -z "$name" ]] && continue
            if is_host "$name"; then FILE_HOST[$name]=1; else FILE_SKIPPED+=("$(clean "$name")"); fi
        done <<< "${item//,/$'\n'}"
    done <<< "$rules"
    return 0
}

ADDED_MARK="# --- Sites added by traefik_site_check (--add-host, SYNC_DIR) ---"

replace_config() { # $1=new content ; keeps owner and mode, previous version in .bak
    local real tmp bak
    real="$(realpath -- "$CONFIG_FILE" 2>/dev/null)" || return 1
    [[ -w "$real" ]] || return 1
    bak="$(mktemp "$real.XXXXXX" 2>/dev/null)" || return 1
    tmp="$(mktemp "$real.XXXXXX" 2>/dev/null)" || { rm -f -- "$bak"; return 1; }
    if cp -p -- "$real" "$bak" && cp -p -- "$real" "$tmp" && printf '%s\n' "$1" > "$tmp" \
            && mv -f -- "$bak" "$real.bak" && mv -f -- "$tmp" "$real"; then
        BACKUP_FILE="$real.bak"
        return 0
    fi
    rm -f -- "$bak" "$tmp"
    return 1
}

insert_lines() { # $1=lines to add ; under the marker, created at the end when missing
    local line content="" found=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        content+="$line"$'\n'
        if [[ $found -eq 0 && "$(trim "$line")" == "$ADDED_MARK" ]]; then
            found=1
            # the "section" line that follows the marker stays first
            IFS= read -r line && content+="$line"$'\n'
            content+="$1"$'\n'
        fi
    done < "$CONFIG_FILE"
    if [[ $found -eq 0 ]]; then
        content+=$'\n'"$ADDED_MARK"$'\n'"section|$(t added_section)"$'\n'"$1"$'\n'
    fi
    replace_config "${content%$'\n'}"
}

delete_lines() { # $1=host $2=all|ignore ; sets DELETED
    local line content="" kind a b target hit
    DELETED=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        IFS='|' read -r kind a b _ <<< "$(trim "$line")"
        kind="$(trim "$kind")"; a="$(trim "$a")"; b="$(trim "$b")"; hit=0
        case "$kind" in
            ignore) [[ "${a,,}" == "$1" ]] && hit=1 ;;
            site)
                target="$(site_target "$a")"
                [[ "$2" == "all" && "${target%%/*}" == "$1" ]] && hit=1 ;;
            redirect|http|https)
                parse_url "$(expand_url "$b")"
                [[ "$2" == "all" && "${U_HOST,,}" == "$1" ]] && hit=1 ;;
        esac
        if [[ $hit -eq 1 ]]; then DELETED=$((DELETED + 1)); else content+="$line"$'\n'; fi
    done < "$CONFIG_FILE"
    [[ $DELETED -eq 0 ]] && return 0
    replace_config "${content%$'\n'}"
}

normalize_host() { # a pasted URL is accepted ; prints host[/path], returns 1 when invalid
    local target="${1#http://}" host
    target="${target#https://}"; target="${target%/}"
    host="${target%%/*}"
    target="${host,,}${target#"$host"}"
    is_site "$target" || return 1
    printf '%s' "$target"
}

edit_error() { config_error "$(t cfg_not_writable "$CONFIG_FILE")"; }

edit_hosts() { # --add-host and --rm-host
    local wanted target host entry have_files=0 status=0 local_answer msg
    BACKUP_FILE=""
    # everything is validated before the first change
    for wanted in "${ADD_HOSTS[@]}" "${RM_HOSTS[@]}"; do
        normalize_host "$wanted" >/dev/null || config_error "$(t host_invalid "$(clean "$wanted")")"
    done
    [[ -n "$CFG_SYNC_DIR" ]] && read_traefik_hosts && have_files=1

    for wanted in "${RM_HOSTS[@]}"; do
        target="$(normalize_host "$wanted")"; host="${target%%/*}"
        if [[ -z "${KNOWN_HOST[$host]:-}" && -z "${FILE_HOST[$host]:-}" ]]; then
            log "$(t host_unknown "$host")"; status=2
            continue
        fi
        delete_lines "$host" all || edit_error
        log "$(t host_removed "$host" "$DELETED")"
        # without this line the next run would add it again
        if [[ -n "${FILE_HOST[$host]:-}" || ( -n "$CFG_SYNC_DIR" && $have_files -eq 0 ) ]]; then
            insert_lines "ignore|$host" || edit_error
            log "$(t host_ignored "$host")"
        fi
        load_config
    done

    for wanted in "${ADD_HOSTS[@]}"; do
        target="$(normalize_host "$wanted")"; host="${target%%/*}"
        if [[ -n "${IGNORED[$host]:-}" ]]; then
            delete_lines "$host" ignore || edit_error
        fi
        for entry in "${CHECKS[@]}"; do
            [[ "$entry" == "site|$target|"* ]] && { log "$(t host_exists "$target")"; continue 2; }
        done
        local_answer=""; msg="host_added"
        if [[ $have_files -eq 1 && -z "${FILE_HOST[$host]:-}" ]]; then
            local_answer="-"; msg="host_added_public"
        fi
        insert_lines "site|$target||$local_answer" || edit_error
        log "$(t "$msg" "$target")"
        load_config
    done
    [[ -n "$BACKUP_FILE" ]] && log "$(t backup "$BACKUP_FILE")"
    return $status
}

sync_hosts() { # first step of a run: the configuration follows the Traefik files
    local host entry lines="" item
    local -a missing=()
    local -A seen=()
    log "${BOLD}[ $(t sec_sync) ]${RESET}"
    if ! read_traefik_hosts; then
        result warn "SYNC_DIR" "$(t sync_unreadable "$CFG_SYNC_DIR")"
        return
    fi
    if [[ ${#FILE_HOST[@]} -eq 0 ]]; then
        result warn "SYNC_DIR" "$(t sync_empty "$CFG_SYNC_DIR")"
    fi
    for item in "${FILE_SKIPPED[@]}"; do
        result warn "SYNC_DIR" "$(t sync_skipped "$item")"
    done
    while IFS= read -r host; do
        [[ -z "$host" || -n "${KNOWN_HOST[$host]:-}" || -n "${IGNORED[$host]:-}" ]] && continue
        missing+=("$host"); lines+="site|$host||"$'\n'
    done < <(printf '%s\n' "${!FILE_HOST[@]}" | LC_ALL=C sort)
    if [[ ${#missing[@]} -gt 0 ]]; then
        if insert_lines "${lines%$'\n'}"; then
            for host in "${missing[@]}"; do result ok "$host" "$(t sync_added)"; done
            log "  $(t backup "$BACKUP_FILE")"
            load_config
        else
            CHECKS+=("section|$(t added_section)")
            for host in "${missing[@]}"; do
                result warn "$host" "$(t sync_memory)"
                CHECKS+=("site|$host||")
            done
        fi
    elif [[ ${#FILE_HOST[@]} -gt 0 ]]; then
        result ok "SYNC_DIR" "$(t sync_ok "${#FILE_HOST[@]}")"
    fi
    # Never removed automatically: a route deleted by mistake must stay visible.
    for entry in "${CHECKS[@]}"; do
        [[ "$entry" == site\|* && "$entry" != *"|-" ]] || continue
        host="${entry#site|}"; host="${host%%|*}"; host="${host%%/*}"
        [[ -n "${FILE_HOST[$host]:-}" || -n "${seen[$host]:-}" ]] && continue
        seen[$host]=1
        result warn "$host" "$(t sync_gone)"
    done
}

# -----------------------------------------------------------------------------
# acme.json: resolvers, certificates, SANs, expiry, coverage of the domains.
# The file also holds private keys: only the domain and certificate fields are
# read, nothing else is ever printed.
# -----------------------------------------------------------------------------
read_acme() { # prints the file content
    if [[ -n "$CFG_ACME_HOST_FILE" ]]; then
        cat "$CFG_ACME_HOST_FILE" 2>/dev/null
    else
        docker exec "$CFG_TRAEFIK_CONTAINER" cat "$CFG_ACME_CONTAINER_PATH" 2>/dev/null
    fi
}

domain_covered() { # $1=fqdn $2=newline separated certificate names
    local name
    while IFS= read -r name; do
        [[ -z "$name" ]] && continue
        [[ "$name" == "$1" ]] && return 0
        # wildcard: *.example.com covers exactly one more label
        if [[ "$name" == \*.* && "$1" == *".${name#\*.}" && "${1%".${name#\*.}"}" != *.* ]]; then
            return 0
        fi
    done <<< "$2"
    return 1
}

check_acme() {
    local source="${CFG_ACME_HOST_FILE:-${CFG_TRAEFIK_CONTAINER}:${CFG_ACME_CONTAINER_PATH}}"
    log "${BOLD}[ $(t sec_acme) ]${RESET}"
    if ! command -v python3 >/dev/null 2>&1; then
        result warn "acme.json" "$(t acme_no_python)"
        return
    fi
    local raw parsed
    raw="$(read_acme)"
    if [[ -z "$raw" ]]; then
        result warn "acme.json" "$(t acme_unreadable "$source")"
        return
    fi
    parsed="$(python3 -I -c '
import json, sys
try:
    data = json.load(sys.stdin)
except ValueError:
    sys.exit(1)
for resolver, content in sorted(data.items()):
    if not isinstance(content, dict):
        continue
    certs = content.get("Certificates") or []
    print("R\t%s\t%d" % (resolver, len(certs)))
    for c in certs:
        dom = c.get("domain") or {}
        print("C\t%s\t%s\t%s" % (dom.get("main", "?"), ",".join(dom.get("sans") or []) or "-", c.get("certificate", "")))
' <<< "$raw")"
    if [[ -z "$parsed" ]]; then
        result warn "acme.json" "$(t acme_unreadable "$source")"
        return
    fi

    local kind f1 f2 f3 enddate days san all_names=""
    while IFS=$'\t' read -r kind f1 f2 f3; do
        f1="$(clean "$f1")"; f2="$(clean "$f2")"
        if [[ "$kind" == "R" ]]; then
            log "  ${CYAN}$(t acme_resolver "$f1" "$f2")${RESET}"
            continue
        fi
        all_names+="${f1}"$'\n'
        enddate="$(base64 -d <<< "$f3" 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null | sed 's/^notAfter=//')"
        days=""
        [[ -n "$enddate" ]] && days="$(days_until "$enddate")"
        if [[ -z "$days" ]]; then
            result warn "$f1" "$(t acme_cert_nodate "$f1")"
        elif [[ "$days" -lt "$CFG_WARN_DAYS" ]]; then
            result warn "$f1" "$(t acme_cert_expiring "$f1" "$days")"
        else
            result ok "$f1" "$(t acme_cert "$f1" "$days")"
        fi
        # "-" = no SAN (an empty field would shift the next one)
        if [[ "$f2" != "-" ]]; then
            while IFS= read -r san; do
                [[ -z "$san" ]] && continue
                all_names+="${san}"$'\n'
                log "         - ${san}"
            done <<< "${f2//,/$'\n'}"
        fi
    done <<< "$parsed"

    local name
    for name in "${DOMAIN_NAMES[@]}"; do
        if domain_covered "${DOMAIN_OF[$name]}" "$all_names"; then
            result ok "${DOMAIN_OF[$name]}" "$(t acme_covered "${DOMAIN_OF[$name]}")"
        else
            result warn "${DOMAIN_OF[$name]}" "$(t acme_not_covered "${DOMAIN_OF[$name]}")"
        fi
    done
}

# =============================================================================
# MAIN
# =============================================================================
for tool in curl openssl; do
    command -v "$tool" >/dev/null 2>&1 || config_error "$(t need_tool "$tool")"
done

if [[ -n "$LOGFILE" ]]; then : > "$LOGFILE" || exit 2; fi

if [[ ${#ADD_HOSTS[@]} -gt 0 || ${#RM_HOSTS[@]} -gt 0 ]]; then
    edit_hosts
    exit $?
fi

SYNC=0
[[ -n "$CFG_SYNC_DIR" && $NO_SYNC -eq 0 ]] && SYNC=1

if [[ $SYNC -eq 0 && ${#KNOWN_HOST[@]} -eq 0 ]]; then
    config_error "$(t cfg_no_checks "$CONFIG_FILE")"
fi

NEED_DOCKER=0
[[ "$CFG_CONNECT" == "container" ]] && NEED_DOCKER=1
[[ "$CFG_CHECK_ACME" == "yes" && -z "$CFG_ACME_HOST_FILE" ]] && NEED_DOCKER=1

case "$CFG_CONNECT" in
    container)
        TARGET_IP="$(docker inspect "$CFG_TRAEFIK_CONTAINER" \
            --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{"\n"}}{{end}}' 2>/dev/null \
            | grep -v '^$' | head -1)"
        if [[ -z "$TARGET_IP" ]]; then
            echo "${RED}FAIL${RESET} $(t no_ip "$CFG_TRAEFIK_CONTAINER")" >&2
            exit 1
        fi
        ;;
    dns) TARGET_IP="" ;;
    *:*) TARGET_IP="[$CFG_CONNECT]" ;;
    *)   TARGET_IP="$CFG_CONNECT" ;;
esac

log ""
log "${BOLD}======================================================${RESET}"
log "${BOLD}  $(t title)${RESET}"
for name in "${DOMAIN_NAMES[@]}"; do
    log "${BOLD}  $(printf '%-9s' "$(t domains)"): ${CYAN}${DOMAIN_OF[$name]}${RESET}"
done
log "${BOLD}  $(printf '%-9s' "$(t date)"): $(date '+%Y-%m-%d %H:%M:%S')${RESET}"
log "${BOLD}  $(printf '%-9s' "$(t target)"): ${CYAN}${TARGET_IP:-$(t target_dns)}${RESET}"
log "${BOLD}======================================================${RESET}"
log ""

[[ "$CFG_CHECK_CONTAINER" == "yes" ]] && NEED_DOCKER=1
if [[ $NEED_DOCKER -eq 1 && "$CFG_CHECK_CONTAINER" != "no" ]]; then
    log "${BOLD}[ $(t sec_traefik) ]${RESET}"
    state="$(docker inspect --type container "$CFG_TRAEFIK_CONTAINER" \
        --format '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{end}}' 2>/dev/null | head -1)"
    case "$state" in
        "running|"|"running|healthy")
            result ok "$CFG_TRAEFIK_CONTAINER" "$(t container_ok "$CFG_TRAEFIK_CONTAINER")" ;;
        "running|starting")
            result warn "$CFG_TRAEFIK_CONTAINER" "$(t container_health "$CFG_TRAEFIK_CONTAINER" "starting")" ;;
        "running|"*)
            result fail "$CFG_TRAEFIK_CONTAINER" "$(t container_health "$CFG_TRAEFIK_CONTAINER" "${state#*|}")" ;;
        *)
            if [[ -z "$state" ]] && ! docker ps -q >/dev/null 2>&1; then
                result warn "$CFG_TRAEFIK_CONTAINER" "$(t container_noaccess)"
            else
                result fail "$CFG_TRAEFIK_CONTAINER" "$(t container_ko "$CFG_TRAEFIK_CONTAINER")"
                # the other paths still tell what visitors get
                [[ "$CFG_CONNECT" == "container" ]] && exit 1
            fi ;;
    esac
    log ""
fi

if [[ $SYNC -eq 1 ]]; then
    sync_hosts
    log ""
fi

first_section=1; heading=""
for entry in "${CHECKS[@]}"; do
    IFS='|' read -r kind label url expected <<< "$entry"
    case "$kind" in
        section) heading="$label"; continue ;;
    esac
    # a section emptied by --rm-host is not shown
    if [[ -n "$heading" ]]; then
        [[ $first_section -eq 0 ]] && log ""
        log "${BOLD}[ ${heading} ]${RESET}"
        heading=""
    fi
    first_section=0
    case "$kind" in
        site)     check_site "$label" "$url" "$expected" ;;
        redirect) check_redirect "$label" "$url" ;;
        http)     check_http "$label" "$url" ;;
        https)    check_https "$label" "$url" "$expected" ;;
    esac
done
log ""

if [[ "$CFG_CHECK_ACME" == "yes" ]]; then
    check_acme
    log ""
fi

log "${BOLD}======================================================${RESET}"
log "${BOLD}  $(t summary)${RESET}"
log "${BOLD}======================================================${RESET}"
log "  $(printf '%-15s' "$(t total)"): ${BOLD}${TOTAL}${RESET}"
log "  ${GREEN}$(printf '%-15s' "OK"): ${OK}${RESET}"
log "  ${YELLOW}$(printf '%-15s' "$(t warnings)"): ${WARN}${RESET}"
log "  ${RED}$(printf '%-15s' "$(t errors)"): ${FAIL}${RESET}"
log ""
if [[ $FAIL -gt 0 ]]; then
    log "${RED}${BOLD}-> $(t end_fail "$CFG_TRAEFIK_CONTAINER")${RESET}"
elif [[ $WARN -gt 0 ]]; then
    log "${YELLOW}${BOLD}-> $(t end_warn)${RESET}"
else
    log "${GREEN}${BOLD}-> $(t end_ok)${RESET}"
fi
log ""
[[ -n "$LOGFILE" ]] && log "$(t report_saved "$LOGFILE")"

[[ $FAIL -gt 0 ]] && exit 1
exit 0
