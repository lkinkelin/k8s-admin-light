#!/usr/bin/env bash
# Teste Admin Light de bout en bout, sur un cluster kind neuf.
#
#   Usage : make test-e2e        (ou make tests, ou tests/e2e/test.sh)
#           make test-e2e KEEP=1 garder le cluster à la fin (pour explorer à la main)
#
#   GIVEN    fixtures globales : cluster kind avec la liste noire d'autorisation, provisioning
#            simulé, chart Helm installé, objets plateforme et produit de test ;
#   WHEN     une action par scénario (une requête kubectl, sous l'identité d'une persona) ;
#   THEN     une ou plusieurs assertions sur le résultat de cette action ;
#   CLEANUP  suppression du cluster, même en cas d'échec.
#
# Les scénarios sont dans tests/e2e/cases.sh. Les écritures y sont en --dry-run=server :
# elles passent par l'autorisation ET l'admission, sans rien créer.
# Prérequis : docker, kind, kubectl ≥ 1.36, helm, jq, openssl, envsubst.
set -euo pipefail
cd "$(dirname "$0")/../.."   # racine du dépôt

CLUSTER=admin-light
IMAGE=admin-light-denylist:dev
LABEL=platform.example.com/managed       # = platformLabel de values.yaml

# Identités (impersonation) et noms des fixtures.
NS=al-test-product                         # namespace produit de test (tests/e2e/fixtures/product.yaml)
PLATFORM_CRD=platformthings.admin-light.test # CRD plateforme factice (tests/e2e/fixtures/crds.yaml)
AL=(--as=alice --as-group=ADMIN_LIGHT)
FA=(--as=bob --as-group=FULL_ADMIN)
SA=(--as="system:serviceaccount:$NS:operator" --as-group=system:serviceaccounts --as-group="system:serviceaccounts:$NS")
CP=$CLUSTER-control-plane
WORKER=$CLUSTER-worker
WORKER2=$CLUSTER-worker2
DRY=--dry-run=server

step() { printf '\n\033[1m==> %s\033[0m\n' "$1"; }

# ===========================================================================
#  CLEANUP (enregistré d'abord : s'exécute à la fin, même en cas d'échec)
# ===========================================================================

cleanup() {
  if [[ ${KEEP:-0} == 1 ]]; then
    step "CLEANUP : cluster $CLUSTER gardé (KEEP=1). Le supprimer : kind delete cluster --name $CLUSTER"
  else
    step "CLEANUP : suppression du cluster $CLUSTER"
    kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

# ===========================================================================
#  GIVEN : fixtures globales
# ===========================================================================

step "GIVEN : fichiers de la liste noire d'autorisation (control-plane/generate.sh)"
control-plane/generate.sh

step "GIVEN : image du serveur « toujours non » (tests Go compris)"
# Le build a besoin de Docker Hub (image de base golang). En cas de coupure réseau,
# on réutilise l'image déjà construite si elle existe, en le signalant.
if ! docker build --provenance=false -q -t "$IMAGE" control-plane/denylist-server; then
  docker image inspect "$IMAGE" >/dev/null 2>&1 \
    || { echo "ERREUR : build impossible et aucune image $IMAGE locale." >&2; exit 1; }
  echo "ATTENTION : build impossible (réseau ?), réutilisation de l'image $IMAGE existante." >&2
fi

step "GIVEN : cluster kind neuf, API server avec --authorization-config"
# Config kind : control-plane/generated/ monté sur le control plane (kind exige des chemins absolus).
mkdir -p tests/e2e/fixtures/kind/generated
sed "s|__AUTHZ_DIR__|$PWD/control-plane/generated|g" tests/e2e/fixtures/kind/cluster.tmpl.yaml \
  > tests/e2e/fixtures/kind/generated/cluster.yaml
# Monté tel quel sur kind : la clé doit être lisible par le serveur (utilisateur 65534).
# En production : 0600 + chown 65534 (postKubeadmCommands du KubeadmControlPlane).
chmod 644 control-plane/generated/server.key
kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true
kind create cluster --config tests/e2e/fixtures/kind/generated/cluster.yaml
# Le pod statique du serveur attend son image (imagePullPolicy: Never).
kind load docker-image "$IMAGE" --name "$CLUSTER" --nodes "$CP"
kubectl wait --for=condition=Ready node --all --timeout=180s >/dev/null

step "GIVEN : provisioning simulé (en production : l'outil de provisioning, pas le chart)"
PLATFORM_NAMESPACES=$(helm template admin-light . --show-only templates/platform.yaml \
  | sed -n 's/^ *namespaces: *"\(.*\)" *$/\1/p')
for ns in $PLATFORM_NAMESPACES; do
  kubectl get ns "$ns" >/dev/null 2>&1 || kubectl create ns "$ns" >/dev/null
  kubectl label ns "$ns" "$LABEL=true" --overwrite >/dev/null
done
# Le namespace default est un namespace produit : baseline comme les autres.
kubectl label ns default pod-security.kubernetes.io/enforce=baseline --overwrite >/dev/null
# Objets cluster-scoped existants marqués plateforme (photo à l'installation).
for kind in clusterroles clusterrolebindings storageclasses priorityclasses \
            customresourcedefinitions validatingwebhookconfigurations \
            mutatingwebhookconfigurations ingressclasses; do
  kubectl label "$kind" --all "$LABEL=true" --overwrite >/dev/null 2>&1 || true
done
# Composants plateforme simulés : leurs CRD.
kubectl apply -f tests/e2e/fixtures/crds.yaml >/dev/null
kubectl wait --for=condition=Established crd --all --timeout=60s >/dev/null

step "GIVEN : chart Admin Light (helm upgrade --install)"
helm upgrade --install admin-light . --namespace kube-system
sleep 5   # les policies sont prises en compte de façon asynchrone par l'API server
kubectl get validatingadmissionpolicies -o json \
  | jq -r '.items[] | select(.status.typeChecking.expressionWarnings != null)
           | "Avertissement CEL : " + .metadata.name + ": " + (.status.typeChecking.expressionWarnings | tostring)'

step "GIVEN : objets plateforme (en admin) et produit (en tant qu'ADMIN_LIGHT)"
kubectl apply -f tests/e2e/fixtures/platform.yaml >/dev/null
kubectl create ns "$NS" "${AL[@]}" >/dev/null
kubectl apply "${AL[@]}" -f tests/e2e/fixtures/product.yaml >/dev/null
kubectl -n kube-system wait --for=condition=Ready pod/al-test-agent --timeout=180s >/dev/null
kubectl -n "$NS" wait --for=condition=Ready pod/app --timeout=180s >/dev/null

step "GIVEN : la liste noire d'autorisation est active"
kubectl -n kube-system wait --for=condition=Ready pod -l app=admin-light-denylist --timeout=120s >/dev/null
[[ $(kubectl auth can-i get secrets -n kube-system "${AL[@]}" 2>/dev/null || true) == no* ]] \
  || { echo "ERREUR : la liste noire n'est pas active." >&2; exit 1; }

# ===========================================================================
#  WHEN / THEN : moteur des scénarios
# ===========================================================================
#
#   SCENARIO "<description>"
#   WHEN <AL|SA|FA> <arguments kubectl…>     une action, sous l'identité donnée
#   THEN <assertion> [arguments]              une ou plusieurs assertions sur cette action
#
# Assertions :
#   allowed                        la requête est acceptée
#   denied                         la requête est refusée (quelle que soit la couche)
#   denied_by vap <policy>         refusée par cette ValidatingAdmissionPolicy
#   denied_by denylist <règle>     refusée par cette règle de la liste noire d'autorisation
#   denied_by pod-security         refusée par Pod Security Admission
#   denied_by rbac                 refusée par le garde-fou anti-escalade du RBAC
#   logged_by_denylist <règle>     le serveur « toujours non » a tracé le refus

SCENARIOS=0 ASSERTIONS=0 FAILED=0
FAILURES=()
SC_DESC="" SC_WHO="" SC_USER="" SC_OK=true SC_ERRORS=() OUT="" RC=0

_finish_scenario() {
  [[ -n $SC_DESC ]] || return 0
  SCENARIOS=$((SCENARIOS+1))
  if $SC_OK; then
    printf '  \033[32mPASS\033[0m %-3s %s\n' "$SC_WHO" "$SC_DESC"
  else
    FAILED=$((FAILED+1)); FAILURES+=("$SC_WHO $SC_DESC")
    printf '  \033[31mFAIL\033[0m %-3s %s\n' "$SC_WHO" "$SC_DESC"
    printf '         ✗ %s\n' "${SC_ERRORS[@]}"
    sed 's/^/         | /' <<<"$OUT" | head -5
  fi
  SC_DESC=""
}

section() { _finish_scenario; printf '\n\033[1m== %s\033[0m\n' "$1"; }

SCENARIO() { _finish_scenario; SC_DESC=$1; SC_OK=true; SC_ERRORS=(); SC_WHO=""; OUT=""; RC=0; }

WHEN() {
  local who=$1 imp; shift
  SC_WHO=$who
  case $who in
    AL) imp=("${AL[@]}"); SC_USER=alice ;;
    FA) imp=("${FA[@]}"); SC_USER=bob ;;
    SA) imp=("${SA[@]}"); SC_USER=system:serviceaccount:$NS:operator ;;
    *)  echo "WHEN : identité inconnue $who" >&2; exit 2 ;;
  esac
  # L'impersonation AVANT les arguments : après un "--" (kubectl exec … -- cmd),
  # elle serait passée à la commande du conteneur au lieu de kubectl.
  OUT=$(kubectl "${imp[@]}" "$@" 2>&1) && RC=0 || RC=$?
}

# Résultat de l'action : allow, deny, ou error (échec sans lien avec un refus).
# On se fie au message plutôt qu'au code retour : certaines commandes
# (ex. kubectl cordon) renvoient 0 même quand l'API server refuse.
_outcome() {
  if grep -qE '\[admin-light\]|is forbidden|violates PodSecurity|^no( |$)' <<<"$OUT"; then echo deny
  elif [[ $RC -eq 0 ]]; then echo allow
  else echo error; fi
}

THEN() {
  ASSERTIONS=$((ASSERTIONS+1))
  local ok=false what="$*"
  case $1 in
    allowed) [[ $(_outcome) == allow ]] && ok=true ;;
    denied)  [[ $(_outcome) == deny ]] && ok=true ;;
    denied_by)
      case $2 in
        vap)          grep -qF "ValidatingAdmissionPolicy '$3'" <<<"$OUT" && ok=true ;;
        denylist)     grep -qF "(règle $3)" <<<"$OUT" && ok=true ;;
        pod-security) grep -qF "violates PodSecurity" <<<"$OUT" && ok=true ;;
        rbac)         grep -qF "attempting to grant RBAC permissions not currently held" <<<"$OUT" && ok=true ;;
      esac ;;
    logged_by_denylist)
      kubectl -n kube-system logs -l app=admin-light-denylist --tail=20 \
        | grep -F "\"rule\":\"$2\"" | grep -qF "\"user\":\"$SC_USER\"" && ok=true ;;
  esac
  $ok || { SC_OK=false; SC_ERRORS+=("THEN $what  (obtenu : $(_outcome))"); }
}

# ===========================================================================
#  WHEN / THEN : les scénarios
# ===========================================================================

set +e   # une assertion qui échoue est comptée, elle n'arrête pas le script
source tests/e2e/cases.sh
_finish_scenario

printf '\n\033[1mRésultat : %d scénarios (%d assertions), %d PASS, %d FAIL\033[0m\n' \
  "$SCENARIOS" "$ASSERTIONS" "$((SCENARIOS-FAILED))" "$FAILED"
if (( FAILED > 0 )); then
  printf '  - %s\n' "${FAILURES[@]}"
  exit 1
fi
