# Admin Light

[English](README.md) | **Français**

Offre Kubernetes où l'équipe produit (`ADMIN_LIGHT`) a presque tous les droits sur son cluster, sauf ce qui est réservé à l'équipe plateforme (`FULL_ADMIN`).

Elle s'adresse aux équipes qui opèrent un produit cloud native (Kafka, Elasticsearch, MongoDB, Couchbase…), avec **un cluster par type de produit**. L'équipe produit y installe ses opérateurs, ses CRD et ses workloads. L'équipe plateforme garde le control plane, les upgrades, les nœuds et les composants partagés (CNI, CSI, ingress, monitoring).

Le dépôt est un **chart Helm** (`Chart.yaml`, `values.yaml`, `templates/`) pour la partie dans le cluster, plus la partie control plane (`control-plane/`) qui se pose avec l'outil de provisioning. Tout repose sur des mécanismes natifs de Kubernetes (≥ 1.36, testé en 1.37), sans Kyverno.

**Banc de test : 123 tests, 123 PASS, 0 FAIL.**

## Sommaire

- [Qui peut faire quoi](#qui-peut-faire-quoi)
- [Comment ça marche](#comment-ça-marche)
- [Déployer](#déployer)
- [Tester](#tester)
- [Limites connues](#limites-connues)
- [Questions ouvertes](#questions-ouvertes)
- [Contenu du dépôt](#contenu-du-dépôt)

## Qui peut faire quoi

Tout ce qui n'est pas explicitement réservé à la plateforme est autorisé pour l'`ADMIN_LIGHT`. `FULL_ADMIN` est `cluster-admin` : rien ne lui est refusé.

| Domaine | `ADMIN_LIGHT` peut | `ADMIN_LIGHT` ne peut pas |
|---|---|---|
| Namespaces et workloads | Tout faire dans ses namespaces : workloads, Secrets, Services (`LoadBalancer`, `NodePort`), quotas, `exec` | Écrire dans un namespace plateforme ; passer un namespace en Pod Security `privileged` |
| Pods | Lancer des pods conformes à Pod Security `baseline` (root autorisé dans le conteneur) | Pods privilégiés, `hostPath`, `hostNetwork`… ; tolérer le taint du control plane ; fixer `spec.nodeName` (ce qui bloque aussi `kubectl debug node`) |
| RBAC | Créer Roles, ClusterRoles et bindings ; déléguer `admin` et `edit` dans ses namespaces | Se donner `cluster-admin` ou un rôle système ; `impersonate` ; approuver des CSR ; lier `admin` ou `edit` sur tout le cluster |
| CRD et webhooks | Installer les siens | Modifier ceux de la plateforme ; créer un webhook qui n'exclut pas les namespaces plateforme, ou qui intercepte des ressources cluster-wide sans `failurePolicy: Ignore` |
| Policies d'admission | Les lire | Créer, modifier ou supprimer des `ValidatingAdmissionPolicy` et `MutatingAdmissionPolicy` |
| PriorityClasses | En créer jusqu'à 99 999 999 | Dépasser ce plafond ; `globalDefault: true` |
| Nœuds | Cordon, drain, labels et taints sur les workers | Créer ou supprimer un nœud ; toucher au control plane ; modifier les labels et taints réservés ; accéder à `nodes/proxy` |
| Stockage | StorageClasses, PersistentVolumes, snapshots | PersistentVolumes `hostPath` et `local` |
| Réseau | Ingress, routes Gateway API, NetworkPolicies, ses propres IngressClass et GatewayClass | Modifier celles de la plateforme ; politiques réseau cluster-wide (`GlobalNetworkPolicy`, `AdminNetworkPolicy`, `HostEndpoint`) |
| API server | | Créer un `APIService`, une `FlowSchema` ou une `PriorityLevelConfiguration` |
| Observabilité | Lire events, logs et objets partout, plateforme comprise ; ses ServiceMonitors | Lire les Secrets plateforme, y compris par `kubectl get secrets -A` |

**Les opérateurs produit ont les mêmes limites.** Les ServiceAccounts des namespaces non plateforme sont contraints comme l'`ADMIN_LIGHT`. Sinon, il suffirait de donner des droits larges à un opérateur pour contourner les règles. Seule différence : ils peuvent lire les Secrets plateforme (voir [Questions ouvertes](#questions-ouvertes)).

### Modèle de confiance

**Les garde-fous protègent contre les erreurs, pas contre la malveillance.** Ils empêchent de casser le cluster ou d'obtenir des droits plateforme par accident. Ils ne prétendent pas arrêter quelqu'un de déterminé : la confiance envers l'équipe produit reste organisationnelle (traçabilité, audit, responsabilité).

ROSA (OpenShift managé sur AWS) suit un modèle proche : le client y est `cluster-admin`, mais des webhooks managés protègent les namespaces système et la configuration du cluster.

### Exceptions (« digues »)

Certaines actions sont interdites par défaut mais parfois légitimes. Le `FULL_ADMIN` les ouvre lui-même, au cas par cas et avec la portée la plus étroite possible :

| Besoin | Ce que fait le `FULL_ADMIN` |
|---|---|
| Pods privilégiés ou avec accès à l'hôte | Pose le label `pod-security.kubernetes.io/enforce=privileged` sur le namespace |
| API agrégée (KEDA, prometheus-adapter…) | Crée l'`APIService`, pour un groupe d'API nouveau uniquement. Si le serveur derrière tombe, la découverte d'API et la suppression des namespaces sont perturbées sur tout le cluster |
| Politique réseau cluster-wide | Crée la règle, en excluant les namespaces plateforme : mal écrite, elle coupe le DNS ou l'API server |
| PriorityClass au-dessus du plafond, PersistentVolume `hostPath` ou `local` | Crée l'objet |
| Outil qui livre ses propres policies d'admission (Gateway API ≥ 1.5, KubeVirt…) | Installe l'outil, ou au moins ses policies |

`kubectl debug node` n'est volontairement pas ouvert : c'est un accès root au nœud, qui permet de lire les tokens des pods plateforme et donc de contourner tous les garde-fous.

## Comment ça marche

```
kubectl ──▶ 1. Qui es-tu ? ──▶ 2. As-tu le droit ?            ──▶ 3. Le contenu est-il acceptable ?
                               Node → [liste noire] → RBAC         Pod Security + VAP + MAP
```

*VAP : ValidatingAdmissionPolicy. MAP : MutatingAdmissionPolicy.*

- **RBAC** : `ADMIN_LIGHT` reçoit presque tout (verbes classiques sur toutes les ressources). Les verbes `impersonate`, `escalate`, `bind` et `approve` n'en font pas partie, donc le RBAC refuse de lui-même un binding vers un rôle plus puissant.
- **Admission (VAP, MAP, Pod Security)** : retire ce qui est interdit (namespaces et objets plateforme, nœuds, webhooks…).
- **Liste noire d'autorisation** : refuse ce que l'admission ne peut pas voir.

### Pourquoi trois mécanismes

Aucun ne suffit seul :

- le **RBAC** ne sait qu'ajouter des droits, il ne sait pas dire « tout sauf X » ;
- l'**admission** voit le contenu des objets, mais pas les lectures, et Kubernetes en exempte les objets de policy : une VAP ne peut pas se protéger elle-même ;
- l'**autorisation** voit les lectures et les policies, mais pas le contenu des objets.

Règle de partage : **tout ce qu'une VAP sait faire est en VAP, le reste est en liste noire.** Une VAP se modifie immédiatement, alors que la liste noire demande de toucher aux nœuds du control plane.

### La liste noire

L'API server accepte une chaîne d'autorisateurs (`--authorization-config`), où le premier qui tranche gagne. On intercale trois webhooks entre Node et RBAC :

| Règle | Qui | Ce qui est refusé |
|---|---|---|
| `admin-light-platform-secrets` | Humains `ADMIN_LIGHT` | Accès aux Secrets des namespaces plateforme, et listes de Secrets tous namespaces confondus |
| `admin-light-nodes-proxy` | `ADMIN_LIGHT` et opérateurs produit | `nodes/proxy`, l'API du kubelet : elle permet un `exec` dans n'importe quel pod du nœud |
| `admin-light-policies` | `ADMIN_LIGHT` et opérateurs produit | Écriture des VAP, des MAP et de leurs bindings |

- Les règles sont écrites en CEL (`matchConditions`) dans la config de l'API server. Le webhook n'est appelé que si elles sont vraies.
- Le serveur appelé (Go) ne décide rien : il répond toujours « non », en nommant la règle et la requête, et trace chaque refus en JSON. Exemple : `[admin-light] get secrets grafana-admin dans monitoring : réservé à la plateforme (règle admin-light-platform-secrets)`.
- **Si le serveur tombe**, seules les requêtes déjà visées par la liste noire sont refusées (`failurePolicy: Deny`). Le reste du cluster ne passe jamais par lui.
- Il ne dit jamais « oui », donc il ne peut pas contourner le RBAC. Le groupe `system:masters` est autorisé avant toute la chaîne : on ne peut pas s'enfermer dehors.

### Conventions

- **Label plateforme** : `platform.example.com/managed: "true"` par défaut (`platformLabel` dans `values.yaml`). Sont aussi considérés plateforme : les rôles intégrés (`kubernetes.io/bootstrapping=rbac-defaults`), les noms `system:*`, `kubeadm:*`, et les PriorityClasses `system-*`.
- **Labels, annotations et taints de nœud réservés** : `*kubernetes.io/*`, `*k8s.io/*` et le préfixe du label plateforme.

## Déployer

Deux moitiés, qui se complètent :

| Moitié | Contenu | Se déploie avec | Coût d'une modification |
|---|---|---|---|
| Dans le cluster | RBAC, liste des namespaces plateforme, VAP, MAP | Ce chart : `helm upgrade --install admin-light . -n kube-system` | Immédiat |
| Control plane | Liste noire d'autorisation (`--authorization-config`), serveur « toujours non » en pod statique | L'outil de provisioning, ex. [Cluster API](cluster-provisioners-examples/cluster-api/kubeadmcontrolplane.yaml) | Rollout des nœuds du control plane |

Valeurs du chart ([values.yaml](values.yaml)) : noms des groupes, label plateforme, namespaces plateforme (**liste d'exemple, à adapter**). La config d'autorisation du control plane en a une copie :

- **namespaces** : `control-plane/generate.sh` les lit dans `values.yaml`, il faut donc le relancer après un changement ;
- **groupe `ADMIN_LIGHT`** : il est écrit dans [authz-config.tmpl.yaml](control-plane/authz-config.tmpl.yaml), à modifier aussi à la main.

Le chart s'installe dans `kube-system`, namespace plateforme : la release est protégée par ses propres VAP.

**À la charge du provisioning, pas du chart** (le banc de test le simule, étape GIVEN de `tests/e2e/test.sh`) :

- créer et labelliser les namespaces plateforme ;
- poser le label plateforme sur les composants infra (CRD, ClusterRoles, StorageClasses…) ;
- poser le label Pod Security sur les namespaces produit existants ;
- poser des PodDisruptionBudgets sur les composants plateforme critiques, car l'`ADMIN_LIGHT` peut drainer les workers.

### Cluster API

[kubeadmcontrolplane.yaml](cluster-provisioners-examples/cluster-api/kubeadmcontrolplane.yaml) est un KubeadmControlPlane (`v1beta2`) à adapter. Les fichiers générés par `control-plane/generate.sh` lui sont passés par un Secret (commande en tête du fichier). Modifier ce Secret ne déclenche pas de rollout : il faut le demander (`spec.rollout.after`).

Validé contre le schéma du CRD de Cluster API v1.15.1 ; **pas encore testé sur un vrai cluster Cluster API**.

### Avant la production

- **Serveur sur chaque nœud du control plane** : l'API server l'appelle sur `127.0.0.1`.
- **Image** : à mettre dans un registre joignable par les nœuds, ou à précharger dans leur image.
- **Certificats** : `generate.sh` crée une CA et un certificat auto-signés, valables 10 ans. À remplacer par la PKI de la plateforme, avec rotation.
- **mTLS** : l'API server ne présente pas encore de certificat client au serveur.

### Kubernetes managé

La liste noire demande de configurer l'API server, ce que la plupart des offres managées (EKS, GKE, AKS) ne permettent pas. Le chart seul y laisse trois accès ouverts à l'`ADMIN_LIGHT` : lire les Secrets plateforme, utiliser `nodes/proxy`, et modifier ou supprimer les garde-fous.

## Tester

```bash
make tests           # cluster kind neuf → GIVEN → WHEN/THEN → CLEANUP (cluster supprimé)
make test-e2e KEEP=1 # seulement les tests e2e, en gardant le cluster pour explorer à la main
```

Prérequis : `docker`, `kind`, `kubectl` ≥ 1.36, `helm`, `jq`, `openssl`, `envsubst`. Pas besoin de Go en local (compilé dans Docker). Accès à Docker Hub nécessaire (image de base Go, `busybox` des pods de test).

[tests/e2e/test.sh](tests/e2e/test.sh) est découpé en :

- **GIVEN** (fixtures globales) : fichiers de la liste noire, image du serveur, cluster kind avec `--authorization-config`, provisioning simulé (labels, CRD des composants plateforme), chart installé avec Helm, objets plateforme et produit de test (`tests/e2e/fixtures/*.yaml`) ;
- **WHEN / THEN** : les scénarios de [tests/e2e/cases.sh](tests/e2e/cases.sh), une action chacun, suivie d'une ou plusieurs assertions ;
- **CLEANUP** : suppression du cluster, même en cas d'échec.

Chaque scénario agit sous l'une des trois identités : `AL` (ADMIN_LIGHT, alice), `SA` (ServiceAccount `operator` du namespace produit de test, avec des droits très larges), `FA` (FULL_ADMIN, bob). Les assertions sont `allowed`, `denied`, et pour les cas représentatifs de chaque couche, `denied_by vap|denylist|pod-security|rbac` et `logged_by_denylist`.

| Bloc | Catégories |
|---|---|
| ADMIN_LIGHT chez lui | Namespaces · Workloads · RBAC dans ses namespaces · Pod Security et placement des pods |
| ADMIN_LIGHT, ressources cluster-wide | CRDs · RBAC cluster-wide · Webhooks · PriorityClasses · Stockage · Réseau · Ressources réservées · Nœuds |
| ADMIN_LIGHT face à la plateforme | Namespaces plateforme · Secrets plateforme · Garde-fous eux-mêmes · Sous-ressources `status` et `finalize` |
| Opérateurs produit | Mêmes limites que l'ADMIN_LIGHT |
| FULL_ADMIN | Contrôle : rien ne lui est refusé |

### À la main

Avec `make test-e2e KEEP=1` :

```bash
kubectl create configmap x -n kube-system --dry-run=server --as=alice --as-group=ADMIN_LIGHT   # refusé
kubectl create configmap x -n kube-system --dry-run=server --as=bob   --as-group=FULL_ADMIN    # autorisé
kubectl get secret al-test-secret -n kube-system           --as=alice --as-group=ADMIN_LIGHT   # refusé
kubectl -n kube-system logs -l app=admin-light-denylist                                         # refus tracés
```

Pièges :

- `--as-group` exige `--as` (n'importe quel nom) ;
- `--dry-run=client` ne contacte pas l'API server, il ne teste rien : utiliser `--dry-run=server` ;
- `kubectl auth can-i` ne teste que l'autorisation, pas l'admission ;
- `kubectl auth can-i get nodes/proxy` ne teste pas la sous-ressource, il lit « le nœud nommé `proxy` ». Faire un vrai appel : `kubectl get --raw /api/v1/nodes/<nœud>/proxy/healthz`.

## Limites connues

- **Objets plateforme installés après coup** : un objet cluster-scoped n'est protégé que s'il porte le label plateforme. Le `FULL_ADMIN` doit y penser à chaque installation.
- **Deployment interdit mais accepté** : si son template de pod viole une règle, le Deployment est créé et ce sont ses pods qui sont refusés. Regarder les events du ReplicaSet.
- **Charts d'opérateurs avec webhooks** : beaucoup n'ont pas de `namespaceSelector` et sont donc refusés. L'équipe produit doit l'ajouter dans ses values (`{key: platform.example.com/managed, operator: DoesNotExist}`).
- **Charts qui livrent leurs propres VAP** : leur installation par l'`ADMIN_LIGHT` échoue.
- **k9s, Lens et outils similaires** : la vue des Secrets de tous les namespaces affiche une erreur.

## Questions ouvertes

- **Appliquer ou non Pod Security `baseline` ?** Les équipes produit auront peut-être souvent besoin de pods privilégiés. Y renoncer retirerait la MAP qui pose `baseline`, l'interdiction du niveau `privileged` et la règle sur les PersistentVolumes `hostPath`. Emplacements marqués « À TRANCHER » dans `templates/policies-namespaces.yaml`.
- **Laisser les opérateurs lire les Secrets plateforme ?** Aujourd'hui oui : beaucoup surveillent les Secrets de tout le cluster, et une liste s'autorise ou se refuse en entier. Conséquence : un `ADMIN_LIGHT` peut les lire avec le token d'un de ses opérateurs. L'alternative est de configurer chaque opérateur sur la liste de ses namespaces (possible pour ECK, Strimzi, MongoDB et CloudNativePG ; à vérifier pour Couchbase).
- **Liste définitive des namespaces plateforme.**
- **Réglages des nœuds par produit** (`vm.max_map_count` pour Elasticsearch, Transparent Huge Pages pour MongoDB et Couchbase…) : portés par la plateforme, ils éviteraient des init containers privilégiés.
- **Profils d'exception prêts à l'emploi** par famille d'outils, ou cas par cas uniquement ? Chaque profil est une règle de plus à maintenir.
- **IngressClass et Gateways créées par l'équipe produit**, y compris sur la GatewayClass plateforme : autorisées aujourd'hui, à confirmer.

### Pistes d'amélioration

- Avertir dès la création d'un Deployment dont les pods seront refusés.
- Ajouter automatiquement l'exclusion des namespaces plateforme dans les webhooks des équipes produit, avec une MAP.
- Poser automatiquement le label plateforme sur les objets installés par le `FULL_ADMIN`.
- Livrer le chart depuis le management cluster avec le provider Helm de Cluster API (CAAPH, encore en `v1alpha1`).
- [Policies chargées depuis des fichiers](https://kubernetes.io/docs/reference/access-authn-authz/manifest-admission-control/) du control plane (KEP-5793, alpha en 1.36) : insupprimables par `kubectl`, mais sans paramètres. La règle `admin-light-policies` resterait nécessaire pour empêcher la création de VAP.
- Autorisation conditionnelle (Kubernetes ≥ 1.38) : pourrait remplacer une partie des VAP, mais pas la liste noire, car elle ne couvre pas les lectures.

## Contenu du dépôt

| Fichier | Rôle |
|---|---|
| `Chart.yaml`, `values.yaml` | Le chart. Valeurs : groupes, label plateforme, namespaces plateforme. |
| `templates/rbac.yaml` | `FULL_ADMIN` → `cluster-admin`. `ADMIN_LIGHT` → verbes classiques sur tout, + `bind` sur `admin`/`edit`/`view`. |
| `templates/platform.yaml` | ConfigMap `kube-system/admin-light-platform` : **liste des namespaces plateforme**, lue par les VAP. |
| `templates/policies-namespaces.yaml` | Namespaces plateforme intouchables (y compris `exec`, tokens de ServiceAccount…, sauf évictions pour le drain). Labels de namespace protégés. Pod Security `baseline` automatique. Pods produit interdits sur le control plane. |
| `templates/policies-cluster.yaml` | Objets plateforme intouchables (par label). Bindings. Webhooks. PriorityClasses. Ressources interdites (APIService, GlobalNetworkPolicy, FlowSchema…). Nœuds. PersistentVolumes `hostPath`/`local`. |
| `control-plane/authz-config.tmpl.yaml` | **La liste noire** : chaîne d'autorisation Node → 3 webhooks → RBAC, conditions en CEL. |
| `control-plane/denylist-server/` | Serveur « toujours non » en Go (+ tests, Dockerfile `FROM scratch`, image ~8 Mo). Une URL par règle : `POST /deny/<règle>`. |
| `control-plane/denylist-server.yaml` | Pod statique du serveur sur le control plane (`hostNetwork`, écoute sur 127.0.0.1). |
| `control-plane/webhook-kubeconfig.tmpl.yaml` | Comment l'API server joint le serveur : un kubeconfig par règle. |
| `control-plane/generate.sh` | Génère les fichiers du control plane dans `control-plane/generated/` (ignoré par git, contient des clés privées) : certificats, config d'autorisation, kubeconfigs, pod statique. |
| `cluster-provisioners-examples/cluster-api/` | La liste noire sur un cluster géré par Cluster API. |
| `Makefile` | `make tests` (tous les tests), `make test-e2e` (bout en bout sur kind). |
| `tests/e2e/test.sh` | Point d'entrée des tests : GIVEN, moteur WHEN/THEN, CLEANUP. |
| `tests/e2e/cases.sh` | Les 123 scénarios (WHEN / THEN), par catégorie. |
| `tests/e2e/fixtures/crds.yaml` | Faux CRD des composants plateforme simulés (Prometheus, Calico, Gateway API) et un CRD plateforme factice. |
| `tests/e2e/fixtures/platform.yaml` | Objets plateforme de test (`al-test-*`). |
| `tests/e2e/fixtures/product.yaml` | Objets produit de test, appliqués en tant qu'ADMIN_LIGHT. |
| `tests/e2e/fixtures/kind/cluster.tmpl.yaml` | 1 control plane + 2 workers, `--authorization-config` + montages. |

## Licence

[Apache 2.0](LICENSE)
