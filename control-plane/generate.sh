#!/usr/bin/env bash
# Génère les fichiers de la liste noire d'autorisation dans control-plane/generated/ (ignoré par git) :
#   - CA + certificat TLS du serveur « toujours non » (créés une seule fois) ;
#   - un kubeconfig par webhook de la liste noire ;
#   - authz-config.yaml, avec la liste des namespaces plateforme lue dans les valeurs
#     du chart (values.yaml : platformNamespaces, même liste que les VAP) ;
#   - le manifest du pod statique du serveur.
# Ce sont les fichiers à poser sur les nœuds du control plane (voir cluster-provisioners-examples/).
# Prérequis : helm (rendu de la ConfigMap plateforme), openssl, envsubst.
set -euo pipefail
cd "$(dirname "$0")"
ROOT=$(cd .. && pwd)
OUT=$ROOT/control-plane/generated
mkdir -p "$OUT"

# --- Liste des namespaces plateforme -> liste CEL ['a', 'b', …]
NS=$(helm template admin-light "$ROOT" --show-only templates/platform.yaml \
  | sed -n 's/^ *namespaces: *"\(.*\)" *$/\1/p')
[[ -n $NS ]] || { echo "liste des namespaces plateforme introuvable" >&2; exit 1; }
PLATFORM_NAMESPACES="[$(printf "'%s', " $NS | sed 's/, $//')]"
export PLATFORM_NAMESPACES
envsubst '${PLATFORM_NAMESPACES}' < authz-config.tmpl.yaml > "$OUT/authz-config.yaml"

# --- Certificats (le serveur écoute sur 127.0.0.1)
if [[ ! -f $OUT/server.crt ]]; then
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=admin-light-denylist-ca" \
    -keyout "$OUT/ca.key" -out "$OUT/ca.crt" 2>/dev/null
  openssl req -newkey rsa:2048 -nodes -subj "/CN=admin-light-denylist" \
    -keyout "$OUT/server.key" -out "$OUT/server.csr" 2>/dev/null
  openssl x509 -req -in "$OUT/server.csr" -CA "$OUT/ca.crt" -CAkey "$OUT/ca.key" -CAcreateserial \
    -days 3650 -out "$OUT/server.crt" -extfile <(printf 'subjectAltName=IP:127.0.0.1') 2>/dev/null
  rm -f "$OUT/server.csr"
fi

# Un kubeconfig par webhook de la liste noire (URL /deny/<nom>).
for RULE in $(sed -n 's/^  name: \(admin-light-[a-z-]*\)$/\1/p' authz-config.tmpl.yaml); do
  RULE=$RULE envsubst '${RULE}' < webhook-kubeconfig.tmpl.yaml > "$OUT/webhook-kubeconfig-$RULE.yaml"
done
rm -f "$OUT/webhook-kubeconfig.yaml" "$OUT/nginx.conf"   # restes de la version nginx

cp denylist-server.yaml "$OUT/"

echo "Namespaces plateforme : $PLATFORM_NAMESPACES"
echo "Fichiers générés dans $OUT"
