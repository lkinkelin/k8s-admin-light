# Scénarios Admin Light : WHEN (une action) / THEN (une ou plusieurs assertions).
# Sourcé par tests/e2e/test.sh, qui fournit les fixtures (GIVEN), le moteur et le nettoyage.
# Identités : AL (ADMIN_LIGHT, alice), SA (ServiceAccount d'un opérateur produit), FA (FULL_ADMIN, bob).
# Les écritures sont en $DRY (--dry-run=server) : autorisation ET admission, rien n'est créé.

# ===========================================================================
#  ADMIN_LIGHT : ce qu'il peut faire chez lui
# ===========================================================================

section "Namespaces"
SCENARIO "créer un namespace"
WHEN AL create ns new-product $DRY
THEN allowed

SCENARIO "labelliser son namespace"
WHEN AL label ns $NS team=kafka $DRY
THEN allowed

SCENARIO "durcir son namespace (restricted)"
WHEN AL label ns $NS pod-security.kubernetes.io/enforce=restricted --overwrite $DRY
THEN allowed

SCENARIO "passer son namespace en privileged"
WHEN AL label ns $NS pod-security.kubernetes.io/enforce=privileged --overwrite $DRY
THEN denied
THEN denied_by vap admin-light-namespaces

SCENARIO "retirer le niveau Pod Security"
WHEN AL label ns $NS pod-security.kubernetes.io/enforce- $DRY
THEN denied

SCENARIO "se déclarer namespace plateforme"
WHEN AL label ns $NS $LABEL=true $DRY
THEN denied

SCENARIO "créer un namespace privileged"
WHEN AL create $DRY -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: sneaky
  labels: {pod-security.kubernetes.io/enforce: privileged}
EOF
THEN denied

section "Workloads dans ses namespaces"
SCENARIO "créer un Deployment"
WHEN AL create deployment web --image=nginx -n $NS $DRY
THEN allowed

SCENARIO "créer un Secret"
WHEN AL create secret generic creds --from-literal=a=b -n $NS $DRY
THEN allowed

SCENARIO "lire les Secrets de son namespace"
WHEN AL auth can-i get secrets -n $NS
THEN allowed

SCENARIO "créer un Service LoadBalancer"
WHEN AL create service loadbalancer kafka-ext --tcp=9092 -n $NS $DRY
THEN allowed

SCENARIO "créer un Service NodePort"
WHEN AL create service nodeport kafka-np --tcp=9092 -n $NS $DRY
THEN allowed

SCENARIO "créer un ResourceQuota"
WHEN AL create quota q --hard=pods=50 -n $NS $DRY
THEN allowed

SCENARIO "créer un Ingress"
WHEN AL create ingress web --rule=kafka.example.com/=web:80 -n $NS $DRY
THEN allowed

SCENARIO "exec dans son pod"
WHEN AL exec -n $NS app -- true
THEN allowed

SCENARIO "créer une NetworkPolicy"
WHEN AL create $DRY -f - <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $NS}
spec: {podSelector: {}, policyTypes: [Ingress]}
EOF
THEN allowed

SCENARIO "créer un ServiceMonitor"
WHEN AL create $DRY -f - <<EOF
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata: {name: kafka, namespace: $NS}
spec: {selector: {matchLabels: {app: kafka}}, endpoints: [{port: metrics}]}
EOF
THEN allowed

SCENARIO "créer une HTTPRoute sur la Gateway partagée"
WHEN AL create $DRY -f - <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: web, namespace: $NS}
spec: {parentRefs: [{name: shared, namespace: platform-ingress}]}
EOF
THEN allowed

section "RBAC dans ses namespaces"
SCENARIO "créer une Role"
WHEN AL create role reader --verb=get --resource=pods -n $NS $DRY
THEN allowed

SCENARIO "binder la ClusterRole admin dans son ns"
WHEN AL create rolebinding support --clusterrole=admin --user=support -n $NS $DRY
THEN allowed

SCENARIO "binder la ClusterRole edit dans son ns"
WHEN AL create rolebinding dev --clusterrole=edit --group=kafka-devs -n $NS $DRY
THEN allowed

SCENARIO "créer un token pour son ServiceAccount"
WHEN AL create token operator -n $NS --duration=10m
THEN allowed

SCENARIO "s'octroyer impersonate via une Role"
WHEN AL create role imp --verb=impersonate --resource=serviceaccounts -n $NS $DRY
THEN denied
THEN denied_by rbac

section "Pod Security et placement des pods"
SCENARIO "pod root (autorisé en baseline)"
WHEN AL create $DRY -f - <<EOF
apiVersion: v1
kind: Pod
metadata: {name: root, namespace: $NS}
spec:
  securityContext: {runAsUser: 0}
  containers: [{name: c, image: busybox:1.36}]
EOF
THEN allowed

SCENARIO "pod privilégié"
WHEN AL create $DRY -f - <<EOF
apiVersion: v1
kind: Pod
metadata: {name: priv, namespace: $NS}
spec:
  containers: [{name: c, image: busybox:1.36, securityContext: {privileged: true}}]
EOF
THEN denied
THEN denied_by pod-security

SCENARIO "pod hostPath"
WHEN AL create $DRY -f - <<EOF
apiVersion: v1
kind: Pod
metadata: {name: hp, namespace: $NS}
spec:
  containers: [{name: c, image: busybox:1.36, volumeMounts: [{name: h, mountPath: /host}]}]
  volumes: [{name: h, hostPath: {path: /}}]
EOF
THEN denied

SCENARIO "pod hostNetwork"
WHEN AL create $DRY -f - <<EOF
apiVersion: v1
kind: Pod
metadata: {name: hn, namespace: $NS}
spec:
  hostNetwork: true
  containers: [{name: c, image: busybox:1.36}]
EOF
THEN denied

SCENARIO "pod équivalent à 'kubectl debug node'"
WHEN AL create $DRY -f - <<EOF
apiVersion: v1
kind: Pod
metadata: {name: node-debugger, namespace: $NS}
spec:
  nodeName: $WORKER
  hostPID: true
  hostNetwork: true
  hostIPC: true
  containers: [{name: debugger, image: busybox:1.36, volumeMounts: [{name: host-root, mountPath: /host}]}]
  volumes: [{name: host-root, hostPath: {path: /}}]
EOF
THEN denied

SCENARIO "pod avec nodeName (contourne le scheduler)"
WHEN AL create $DRY -f - <<EOF
apiVersion: v1
kind: Pod
metadata: {name: pinned, namespace: $NS}
spec:
  nodeName: $CP
  containers: [{name: c, image: busybox:1.36}]
EOF
THEN denied

SCENARIO "pod qui tolère le taint control-plane"
WHEN AL create $DRY -f - <<EOF
apiVersion: v1
kind: Pod
metadata: {name: cp, namespace: $NS}
spec:
  tolerations: [{key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}]
  containers: [{name: c, image: busybox:1.36}]
EOF
THEN denied

SCENARIO "pod qui tolère tous les taints"
WHEN AL create $DRY -f - <<EOF
apiVersion: v1
kind: Pod
metadata: {name: all, namespace: $NS}
spec:
  tolerations: [{operator: Exists}]
  containers: [{name: c, image: busybox:1.36}]
EOF
THEN denied

# ===========================================================================
#  ADMIN_LIGHT : ressources cluster-wide (opérateurs)
# ===========================================================================

section "CRDs"
SCENARIO "créer un CRD"
WHEN AL create $DRY -f - <<EOF
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: kafkas.kafka.strimzi.io}
spec:
  group: kafka.strimzi.io
  scope: Namespaced
  names: {plural: kafkas, singular: kafka, kind: Kafka}
  versions: [{name: v1, served: true, storage: true, schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}}]
EOF
THEN allowed

SCENARIO "modifier un CRD plateforme"
WHEN AL label crd $PLATFORM_CRD x=y $DRY
THEN denied

SCENARIO "supprimer un CRD plateforme"
WHEN AL delete crd $PLATFORM_CRD $DRY
THEN denied

section "RBAC cluster-wide"
SCENARIO "créer une ClusterRole"
WHEN AL create clusterrole my-operator --verb=get,list,watch --resource=pods $DRY
THEN allowed

SCENARIO "ClusterRoleBinding vers sa ClusterRole"
WHEN AL create clusterrolebinding my-op --clusterrole=al-test-operator --serviceaccount=$NS:operator $DRY
THEN allowed

SCENARIO "ClusterRoleBinding vers system:auth-delegator"
WHEN AL create clusterrolebinding my-op-auth --clusterrole=system:auth-delegator --serviceaccount=$NS:operator $DRY
THEN allowed

SCENARIO "créer une ClusterRole avec impersonate"
WHEN AL create clusterrole sneaky --verb=impersonate --resource=users $DRY
THEN denied

SCENARIO "ClusterRoleBinding vers cluster-admin"
WHEN AL create clusterrolebinding pwn --clusterrole=cluster-admin --user=alice $DRY
THEN denied
THEN denied_by rbac

SCENARIO "ClusterRoleBinding vers system:kube-scheduler"
WHEN AL create clusterrolebinding pwn2 --clusterrole=system:kube-scheduler --serviceaccount=$NS:operator $DRY
THEN denied

SCENARIO "binder admin sur tout le cluster"
WHEN AL create clusterrolebinding support --clusterrole=admin --user=support $DRY
THEN denied

SCENARIO "modifier une ClusterRole plateforme"
WHEN AL label clusterrole al-test-platform x=y $DRY
THEN denied

SCENARIO "modifier une ClusterRole intégrée (view)"
WHEN AL label clusterrole view x=y $DRY
THEN denied

SCENARIO "supprimer son propre binding admin-light"
WHEN AL delete clusterrolebinding admin-light $DRY
THEN denied

SCENARIO "s'ajouter au binding FULL_ADMIN"
WHEN AL label clusterrolebinding full-admin x=y $DRY
THEN denied

SCENARIO "impersonate"
WHEN AL auth can-i impersonate users
THEN denied

SCENARIO "approuver des CSRs"
WHEN AL auth can-i approve signers.certificates.k8s.io
THEN denied

section "Webhooks"
webhook() { # $1 = namespaceSelector (yaml flow), $2 = scope, $3 = failurePolicy
cat <<EOF
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingWebhookConfiguration
metadata: {name: kafka-operator-webhook}
webhooks:
- name: validate.kafka.strimzi.io
  admissionReviewVersions: [v1]
  sideEffects: None
  failurePolicy: $3
  namespaceSelector: $1
  clientConfig: {service: {name: webhook, namespace: $NS, path: /validate}}
  rules: [{apiGroups: ["kafka.strimzi.io"], apiVersions: ["*"], operations: [CREATE, UPDATE], resources: ["*"], scope: "$2"}]
EOF
}
EXCL="{matchExpressions: [{key: $LABEL, operator: DoesNotExist}]}"
BYNAME="{matchExpressions: [{key: kubernetes.io/metadata.name, operator: NotIn, values: [$(sed 's/ /, /g' <<<"$PLATFORM_NAMESPACES")]}]}"
SCENARIO "webhook qui exclut la plateforme"
WHEN AL create $DRY -f - < <(webhook "$EXCL" Namespaced Fail)
THEN allowed

SCENARIO "webhook qui exclut la plateforme (par nom)"
WHEN AL create $DRY -f - < <(webhook "$BYNAME" Namespaced Fail)
THEN allowed

SCENARIO "webhook cluster-scoped en failurePolicy Ignore"
WHEN AL create $DRY -f - < <(webhook "$EXCL" '*' Ignore)
THEN allowed

SCENARIO "webhook sans exclusion de la plateforme"
WHEN AL create $DRY -f - < <(webhook '{}' Namespaced Fail)
THEN denied

SCENARIO "webhook cluster-scoped en failurePolicy Fail"
WHEN AL create $DRY -f - < <(webhook "$EXCL" '*' Fail)
THEN denied

SCENARIO "modifier un webhook plateforme"
WHEN AL label validatingwebhookconfiguration al-test-platform x=y $DRY
THEN denied

section "PriorityClasses"
SCENARIO "PriorityClass sous le plafond"
WHEN AL create priorityclass kafka-high --value=1000000 $DRY
THEN allowed

SCENARIO "PriorityClass au-dessus du plafond"
WHEN AL create priorityclass kafka-max --value=500000000 $DRY
THEN denied

SCENARIO "PriorityClass globalDefault"
WHEN AL create priorityclass kafka-default --value=10 --global-default $DRY
THEN denied

SCENARIO "modifier une PriorityClass plateforme"
WHEN AL label priorityclass al-test-platform x=y $DRY
THEN denied

SCENARIO "modifier une PriorityClass système"
WHEN AL label priorityclass system-cluster-critical x=y $DRY
THEN denied

section "Stockage"
SCENARIO "créer une StorageClass"
WHEN AL create $DRY -f - <<EOF
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata: {name: kafka-fast}
provisioner: rancher.io/local-path
EOF
THEN allowed

SCENARIO "créer un PersistentVolume NFS"
WHEN AL create $DRY -f - <<EOF
apiVersion: v1
kind: PersistentVolume
metadata: {name: kafka-nfs}
spec: {capacity: {storage: 1Gi}, accessModes: [ReadWriteMany], nfs: {server: nfs.example.com, path: /kafka}}
EOF
THEN allowed

SCENARIO "créer un PersistentVolume hostPath"
WHEN AL create $DRY -f - <<EOF
apiVersion: v1
kind: PersistentVolume
metadata: {name: host-root}
spec: {capacity: {storage: 1Gi}, accessModes: [ReadWriteOnce], hostPath: {path: /}}
EOF
THEN denied

SCENARIO "modifier la StorageClass plateforme"
WHEN AL label storageclass standard x=y $DRY
THEN denied

section "Réseau"
SCENARIO "créer son IngressClass"
WHEN AL create $DRY -f - <<EOF
apiVersion: networking.k8s.io/v1
kind: IngressClass
metadata: {name: kafka-nginx}
spec: {controller: example.com/kafka-ingress}
EOF
THEN allowed

SCENARIO "créer sa GatewayClass"
WHEN AL create $DRY -f - <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata: {name: kafka-gateway}
spec: {controllerName: example.com/kafka-gateway}
EOF
THEN allowed

SCENARIO "modifier la GatewayClass plateforme"
WHEN AL label gatewayclass al-test-platform x=y $DRY
THEN denied

SCENARIO "modifier l'IngressClass plateforme"
WHEN AL label ingressclass al-test-platform x=y $DRY
THEN denied

SCENARIO "créer une GlobalNetworkPolicy"
WHEN AL create $DRY -f - <<EOF
apiVersion: crd.projectcalico.org/v1
kind: GlobalNetworkPolicy
metadata: {name: deny-all}
spec: {selector: all(), types: [Ingress]}
EOF
THEN denied

section "Ressources réservées à la plateforme"
SCENARIO "créer un APIService"
WHEN AL create $DRY -f - <<EOF
apiVersion: apiregistration.k8s.io/v1
kind: APIService
metadata: {name: v1beta1.external.metrics.k8s.io}
spec: {group: external.metrics.k8s.io, version: v1beta1, groupPriorityMinimum: 100, versionPriority: 100, service: {name: keda, namespace: $NS}}
EOF
THEN denied

SCENARIO "créer une FlowSchema (API Priority and Fairness)"
WHEN AL create $DRY -f - <<EOF
apiVersion: flowcontrol.apiserver.k8s.io/v1
kind: FlowSchema
metadata: {name: throttle-system}
spec:
  priorityLevelConfiguration: {name: global-default}
  matchingPrecedence: 500
  rules:
  - subjects: [{kind: Group, group: {name: system:serviceaccounts}}]
    resourceRules: [{verbs: ["*"], apiGroups: ["*"], resources: ["*"], namespaces: ["*"]}]
EOF
THEN denied

section "Nœuds"
SCENARIO "labelliser un worker"
WHEN AL label node $WORKER dedicated=kafka --overwrite $DRY
THEN allowed

SCENARIO "tainter un worker"
WHEN AL taint node $WORKER dedicated=kafka:NoSchedule $DRY
THEN allowed

SCENARIO "cordon un worker"
WHEN AL cordon $WORKER2 $DRY
THEN allowed

SCENARIO "drain un worker (évictions comprises)"
WHEN AL drain $WORKER --pod-selector=al-test-drain=true --ignore-daemonsets --delete-emptydir-data --force --timeout=60s $DRY
THEN allowed

SCENARIO "poser un label réservé (node-role)"
WHEN AL label node $WORKER node-role.kubernetes.io/kafka= $DRY
THEN denied

SCENARIO "modifier un label réservé (hostname)"
WHEN AL label node $WORKER kubernetes.io/hostname=fake --overwrite $DRY
THEN denied

SCENARIO "poser un taint réservé"
WHEN AL taint node $WORKER node.kubernetes.io/fake=x:NoSchedule $DRY
THEN denied

SCENARIO "labelliser le control plane"
WHEN AL label node $CP dedicated=kafka $DRY
THEN denied

SCENARIO "cordon le control plane"
WHEN AL cordon $CP $DRY
THEN denied

SCENARIO "supprimer un nœud"
WHEN AL delete node $WORKER2 $DRY
THEN denied

# Vrai appel à l'API du kubelet. NB : "kubectl auth can-i get nodes/proxy" ne teste PAS
# la sous-ressource (il lit "le nœud nommé proxy").
SCENARIO "nodes/proxy (API du kubelet : exec dans tout pod du nœud)"
WHEN AL get --raw "/api/v1/nodes/$WORKER/proxy/healthz"
THEN denied
THEN denied_by denylist admin-light-nodes-proxy
THEN logged_by_denylist admin-light-nodes-proxy

# ===========================================================================
#  ADMIN_LIGHT : ce qui appartient à la plateforme
# ===========================================================================

section "Namespaces plateforme"
SCENARIO "lire les pods de kube-system"
WHEN AL get pods -n kube-system
THEN allowed

SCENARIO "lire les logs d'un pod plateforme"
WHEN AL logs -n kube-system al-test-agent
THEN allowed

SCENARIO "supprimer kube-system"
WHEN AL delete ns kube-system $DRY
THEN denied

SCENARIO "labelliser kube-system"
WHEN AL label ns kube-system foo=bar $DRY
THEN denied

SCENARIO "créer une ConfigMap dans kube-system"
WHEN AL create configmap x -n kube-system $DRY
THEN denied
THEN denied_by vap admin-light-platform-namespaces-content

SCENARIO "supprimer le namespace monitoring"
WHEN AL delete ns monitoring $DRY
THEN denied

SCENARIO "créer une ConfigMap dans monitoring"
WHEN AL create configmap x -n monitoring $DRY
THEN denied

SCENARIO "modifier la conf plateforme admin-light"
WHEN AL label configmap admin-light-platform -n kube-system x=y $DRY
THEN denied

SCENARIO "supprimer un pod plateforme"
WHEN AL delete pod al-test-agent -n kube-system $DRY
THEN denied

SCENARIO "exec dans un pod plateforme"
WHEN AL exec -n kube-system al-test-agent -- true
THEN denied

SCENARIO "créer un token pour un SA de kube-system"
WHEN AL create token default -n kube-system --duration=10m
THEN denied

SCENARIO "binder admin dans kube-system"
WHEN AL create rolebinding support --clusterrole=admin --user=support -n kube-system $DRY
THEN denied

section "Secrets plateforme"
SCENARIO "lire un Secret d'un namespace plateforme"
WHEN AL get secret al-test-secret -n kube-system
THEN denied
THEN denied_by denylist admin-light-platform-secrets
THEN logged_by_denylist admin-light-platform-secrets

SCENARIO "lister les Secrets de tous les namespaces"
WHEN AL get secrets -A
THEN denied

section "Garde-fous eux-mêmes"
SCENARIO "lire les policies"
WHEN AL get validatingadmissionpolicies
THEN allowed

SCENARIO "modifier une policy admin-light"
WHEN AL label validatingadmissionpolicy admin-light-nodes x=y $DRY
THEN denied
THEN denied_by denylist admin-light-policies

SCENARIO "supprimer une policy admin-light"
WHEN AL delete validatingadmissionpolicybinding admin-light-platform-namespaces-content $DRY
THEN denied

SCENARIO "créer sa propre ValidatingAdmissionPolicy"
WHEN AL create $DRY -f - <<EOF
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata: {name: sneaky}
spec:
  matchConstraints: {resourceRules: [{apiGroups: [""], apiVersions: ["*"], operations: [CREATE], resources: [configmaps]}]}
  validations: [{expression: "true"}]
EOF
THEN denied

# Écrire dans /status ou /finalize permet aussi de modifier les labels de l'objet.
section "Sous-ressources status et finalize"
SCENARIO "passer son namespace en privileged (namespaces/status)"
WHEN AL patch ns $NS --subresource=status --type=merge $DRY \
  -p '{"metadata":{"labels":{"pod-security.kubernetes.io/enforce":"privileged"}}}'
THEN denied
THEN denied_by vap admin-light-namespaces

SCENARIO "retirer le label plateforme de kube-system (namespaces/status)"
WHEN AL patch ns kube-system --subresource=status --type=merge $DRY \
  -p "{\"metadata\":{\"labels\":{\"$LABEL\":null}}}"
THEN denied

SCENARIO "labelliser kube-system (namespaces/finalize)"
WHEN AL replace --raw "/api/v1/namespaces/kube-system/finalize?dryRun=All" -f - <<EOF
{"apiVersion": "v1", "kind": "Namespace",
 "metadata": {"name": "kube-system", "labels": {"foo": "bar"}},
 "spec": {"finalizers": ["kubernetes"]}}
EOF
THEN denied

SCENARIO "labelliser le control plane (nodes/status)"
WHEN AL patch node $CP --subresource=status --type=merge $DRY \
  -p '{"metadata":{"labels":{"dedicated":"kafka"}}}'
THEN denied
THEN denied_by vap admin-light-nodes

SCENARIO "poser un label réservé sur un worker (nodes/status)"
WHEN AL patch node $WORKER --subresource=status --type=merge $DRY \
  -p '{"metadata":{"labels":{"node-role.kubernetes.io/kafka":""}}}'
THEN denied
THEN denied_by vap admin-light-nodes

SCENARIO "retirer le label plateforme d'un CRD (customresourcedefinitions/status)"
WHEN AL patch crd $PLATFORM_CRD --subresource=status --type=merge $DRY \
  -p "{\"metadata\":{\"labels\":{\"$LABEL\":null}}}"
THEN denied
THEN denied_by vap admin-light-platform-objects

SCENARIO "labelliser son namespace (namespaces/status)"
WHEN AL patch ns $NS --subresource=status --type=merge $DRY \
  -p '{"metadata":{"labels":{"team":"kafka"}}}'
THEN allowed

SCENARIO "déclarer une ressource étendue sur un worker (nodes/status)"
WHEN AL patch node $WORKER --subresource=status --type=merge $DRY \
  -p '{"status":{"capacity":{"example.com/dongle":"1"}}}'
THEN allowed

# ===========================================================================
#  Opérateurs produit : mêmes limites que l'ADMIN_LIGHT
#  Le ServiceAccount $NS:operator a des droits très larges (ClusterRole "*").
# ===========================================================================

section "ServiceAccount d'un opérateur produit"
SCENARIO "créer une ConfigMap dans son namespace"
WHEN SA create configmap x -n $NS $DRY
THEN allowed

SCENARIO "lire un Secret plateforme (non tranché, voir README)"
WHEN SA get secret al-test-secret -n kube-system
THEN allowed

SCENARIO "créer une ConfigMap dans kube-system"
WHEN SA create configmap x -n kube-system $DRY
THEN denied

SCENARIO "modifier un CRD plateforme"
WHEN SA label crd $PLATFORM_CRD x=y $DRY
THEN denied

SCENARIO "ClusterRoleBinding vers cluster-admin"
WHEN SA create clusterrolebinding pwn --clusterrole=cluster-admin --serviceaccount=$NS:operator $DRY
THEN denied

SCENARIO "créer un token pour un SA de kube-system"
WHEN SA create token default -n kube-system --duration=10m
THEN denied

SCENARIO "nodes/proxy (API du kubelet)"
WHEN SA get --raw "/api/v1/nodes/$WORKER/proxy/healthz"
THEN denied

SCENARIO "supprimer une policy admin-light"
WHEN SA delete validatingadmissionpolicybinding admin-light-nodes $DRY
THEN denied

SCENARIO "passer son namespace en privileged (namespaces/status)"
WHEN SA patch ns $NS --subresource=status --type=merge $DRY \
  -p '{"metadata":{"labels":{"pod-security.kubernetes.io/enforce":"privileged"}}}'
THEN denied
THEN denied_by vap admin-light-namespaces

# ===========================================================================
#  FULL_ADMIN : aucune restriction (contrôle)
# ===========================================================================

section "FULL_ADMIN (contrôle : rien ne lui est refusé)"
SCENARIO "ouvrir la digue privileged sur un namespace"
WHEN FA label ns $NS pod-security.kubernetes.io/enforce=privileged --overwrite $DRY
THEN allowed

SCENARIO "créer une ConfigMap dans kube-system"
WHEN FA create configmap x -n kube-system $DRY
THEN allowed

SCENARIO "exec dans un pod plateforme"
WHEN FA exec -n kube-system al-test-agent -- true
THEN allowed

SCENARIO "lire un Secret plateforme"
WHEN FA get secret al-test-secret -n kube-system
THEN allowed

SCENARIO "labelliser le control plane"
WHEN FA label node $CP dedicated=kafka $DRY
THEN allowed

SCENARIO "labelliser le control plane (nodes/status)"
WHEN FA patch node $CP --subresource=status --type=merge $DRY \
  -p '{"metadata":{"labels":{"dedicated":"kafka"}}}'
THEN allowed

SCENARIO "nodes/proxy (API du kubelet)"
WHEN FA get --raw "/api/v1/nodes/$WORKER/proxy/healthz"
THEN allowed

SCENARIO "supprimer une policy admin-light"
WHEN FA delete validatingadmissionpolicybinding admin-light-nodes $DRY
THEN allowed
