# Admin Light

**English** | [Français](README-FR.md)

A Kubernetes offering where the product team (`ADMIN_LIGHT`) has almost full rights on its cluster, except for what is reserved for the platform team (`FULL_ADMIN`).

It is meant for teams operating a cloud native product (Kafka, Elasticsearch, MongoDB, Couchbase…), with **one cluster per type of product**. The product team installs its own operators, CRDs and workloads. The platform team keeps the control plane, upgrades, nodes and shared components (CNI, CSI, ingress, monitoring).

The repository is a **Helm chart** (`Chart.yaml`, `values.yaml`, `templates/`) for the in-cluster part, plus the control plane part (`control-plane/`), which is deployed with your provisioning tool. Everything relies on native Kubernetes mechanisms (≥ 1.36, tested on 1.37), without Kyverno.

**Test bench: 123 tests, 123 PASS, 0 FAIL.**

> Code comments, denial messages and test output are in French.

## Contents

- [Who can do what](#who-can-do-what)
- [How it works](#how-it-works)
- [Deploying](#deploying)
- [Testing](#testing)
- [Known limitations](#known-limitations)
- [Open questions](#open-questions)
- [Repository contents](#repository-contents)

## Who can do what

Anything not explicitly reserved for the platform is allowed for `ADMIN_LIGHT`. `FULL_ADMIN` is `cluster-admin`: nothing is denied to it.

| Area | `ADMIN_LIGHT` can | `ADMIN_LIGHT` cannot |
|---|---|---|
| Namespaces and workloads | Do anything in its own namespaces: workloads, Secrets, Services (`LoadBalancer`, `NodePort`), quotas, `exec` | Write to a platform namespace; switch a namespace to Pod Security `privileged` |
| Pods | Run pods that comply with Pod Security `baseline` (root allowed inside the container) | Run privileged pods, `hostPath`, `hostNetwork`…; tolerate the control plane taint; set `spec.nodeName` (which also blocks `kubectl debug node`) |
| RBAC | Create Roles, ClusterRoles and bindings; delegate `admin` and `edit` in its namespaces | Grant itself `cluster-admin` or a system role; `impersonate`; approve CSRs; bind `admin` or `edit` cluster-wide |
| CRDs and webhooks | Install its own | Modify the platform's; create a webhook that does not exclude platform namespaces, or that intercepts cluster-wide resources without `failurePolicy: Ignore` |
| Admission policies | Read them | Create, modify or delete `ValidatingAdmissionPolicy` and `MutatingAdmissionPolicy` objects |
| PriorityClasses | Create them up to 99,999,999 | Exceed that cap; set `globalDefault: true` |
| Nodes | Cordon, drain, label and taint workers | Create or delete a node; touch the control plane; modify reserved labels and taints; access `nodes/proxy` |
| Storage | StorageClasses, PersistentVolumes, snapshots | Create `hostPath` or `local` PersistentVolumes |
| Networking | Ingresses, Gateway API routes, NetworkPolicies, its own IngressClasses and GatewayClasses | Modify the platform's; create cluster-wide network policies (`GlobalNetworkPolicy`, `AdminNetworkPolicy`, `HostEndpoint`) |
| API server | | Create an `APIService`, a `FlowSchema` or a `PriorityLevelConfiguration` |
| Observability | Read events, logs and objects everywhere, platform included; create its own ServiceMonitors | Read platform Secrets, including through `kubectl get secrets -A` |

**Product operators have the same limits.** ServiceAccounts in non-platform namespaces are constrained just like `ADMIN_LIGHT`. Otherwise, granting broad rights to an operator would be enough to bypass the rules. The only difference: they can read platform Secrets (see [Open questions](#open-questions)).

### Trust model

**The guardrails protect against mistakes, not against malice.** They prevent anyone from accidentally breaking the cluster or obtaining platform rights. They do not claim to stop a determined person: trust in the product team remains organizational (traceability, auditing, accountability).

ROSA (managed OpenShift on AWS) follows a similar model: the customer is `cluster-admin` there, but managed webhooks protect the system namespaces and the cluster configuration.

### Exceptions

Some actions are forbidden by default but sometimes legitimate. `FULL_ADMIN` allows them itself, case by case and with the narrowest possible scope:

| Need | What `FULL_ADMIN` does |
|---|---|
| Privileged pods, or pods with host access | Sets the `pod-security.kubernetes.io/enforce=privileged` label on the namespace |
| Aggregated API (KEDA, prometheus-adapter…) | Creates the `APIService`, for a new API group only. If the server behind it goes down, API discovery and namespace deletion are disrupted across the whole cluster |
| Cluster-wide network policy | Creates the rule, excluding platform namespaces: a badly written one cuts off DNS or the API server |
| PriorityClass above the cap, `hostPath` or `local` PersistentVolume | Creates the object |
| Tool that ships its own admission policies (Gateway API ≥ 1.5, KubeVirt…) | Installs the tool, or at least its policies |

`kubectl debug node` is deliberately not available: it is root access to the node, which makes it possible to read the tokens of platform pods and therefore bypass every guardrail.

## How it works

```
kubectl ──▶ 1. Who are you? ──▶ 2. Are you allowed?          ──▶ 3. Is the content acceptable?
                                Node → [denylist] → RBAC          Pod Security + VAP + MAP
```

*VAP: ValidatingAdmissionPolicy. MAP: MutatingAdmissionPolicy.*

- **RBAC**: `ADMIN_LIGHT` gets almost everything (standard verbs on all resources). The `impersonate`, `escalate`, `bind` and `approve` verbs are not included, so RBAC itself rejects any binding to a more powerful role.
- **Admission (VAP, MAP, Pod Security)**: takes away what is forbidden (platform namespaces and objects, nodes, webhooks…).
- **Authorization denylist**: denies what admission cannot see.

### Why three mechanisms

None of them is enough on its own:

- **RBAC** can only add rights; it cannot express "everything except X";
- **admission** sees the content of objects, but not reads, and Kubernetes exempts policy objects from it: a VAP cannot protect itself;
- **authorization** sees reads and policies, but not the content of objects.

How the work is split: **anything a VAP can do is done in a VAP, the rest goes in the denylist.** A VAP can be changed immediately, whereas the denylist requires touching the control plane nodes.

### The denylist

The API server accepts a chain of authorizers (`--authorization-config`), where the first one to decide wins. Three webhooks are inserted between Node and RBAC:

| Rule | Who | What is denied |
|---|---|---|
| `admin-light-platform-secrets` | `ADMIN_LIGHT` humans | Access to Secrets in platform namespaces, and listing Secrets across all namespaces |
| `admin-light-nodes-proxy` | `ADMIN_LIGHT` and product operators | `nodes/proxy`, the kubelet API: it allows an `exec` into any pod on the node |
| `admin-light-policies` | `ADMIN_LIGHT` and product operators | Writing VAPs, MAPs and their bindings |

- The rules are written in CEL (`matchConditions`) in the API server configuration. The webhook is only called when they are true.
- The server being called (Go) decides nothing: it always answers "no", naming the rule and the request, and logs every denial as JSON. Example: `[admin-light] get secrets grafana-admin dans monitoring : réservé à la plateforme (règle admin-light-platform-secrets)` ("reserved for the platform").
- **If the server goes down**, only requests already targeted by the denylist are denied (`failurePolicy: Deny`). The rest of the cluster never goes through it.
- It never says "yes", so it cannot bypass RBAC. The `system:masters` group is authorized before the whole chain: you cannot lock yourself out.

### Conventions

- **Platform label**: `platform.example.com/managed: "true"` by default (`platformLabel` in `values.yaml`). The following are also considered platform objects: built-in roles (`kubernetes.io/bootstrapping=rbac-defaults`), names matching `system:*` or `kubeadm:*`, and `system-*` PriorityClasses.
- **Reserved node labels, annotations and taints**: `*kubernetes.io/*`, `*k8s.io/*` and the platform label's prefix.

## Deploying

Two complementary halves:

| Half | Contents | Deployed with | Cost of a change |
|---|---|---|---|
| In the cluster | RBAC, list of platform namespaces, VAPs, MAP | This chart: `helm upgrade --install admin-light . -n kube-system` | Immediate |
| Control plane | Authorization denylist (`--authorization-config`), "always no" server as a static pod | The provisioning tool, e.g. [Cluster API](cluster-provisioners-examples/cluster-api/kubeadmcontrolplane.yaml) | Rollout of the control plane nodes |

Chart values ([values.yaml](values.yaml)): group names, platform label, platform namespaces (**example list, to be adapted**). The control plane authorization config holds a copy of some of them:

- **namespaces**: `control-plane/generate.sh` reads them from `values.yaml`, so it must be run again after a change;
- **`ADMIN_LIGHT` group**: it is hardcoded in [authz-config.tmpl.yaml](control-plane/authz-config.tmpl.yaml) and must also be changed there by hand.

The chart is installed in `kube-system`, a platform namespace: the release is protected by its own VAPs.

**Up to the provisioning, not the chart** (the test bench simulates it, in the GIVEN step of `tests/e2e/test.sh`):

- create and label the platform namespaces;
- set the platform label on infrastructure components (CRDs, ClusterRoles, StorageClasses…);
- set the Pod Security label on existing product namespaces;
- create PodDisruptionBudgets for critical platform components, since `ADMIN_LIGHT` can drain workers.

### Cluster API

[kubeadmcontrolplane.yaml](cluster-provisioners-examples/cluster-api/kubeadmcontrolplane.yaml) is a KubeadmControlPlane (`v1beta2`) to adapt. The files generated by `control-plane/generate.sh` are passed to it through a Secret (command at the top of the file). Changing this Secret does not trigger a rollout: you have to request one (`spec.rollout.after`).

Validated against the Cluster API v1.15.1 CRD schema; **not yet tested on a real Cluster API cluster**.

### Before production

- **Server on every control plane node**: the API server calls it on `127.0.0.1`.
- **Image**: push it to a registry the nodes can reach, or preload it into their image.
- **Certificates**: `generate.sh` creates a self-signed CA and a certificate signed by it, both valid for 10 years. Replace them with the platform's PKI, with rotation.
- **mTLS**: the API server does not yet present a client certificate to the server.

### Managed Kubernetes

The denylist requires configuring the API server, which most managed offerings (EKS, GKE, AKS) do not allow. There, the chart alone leaves three things open to `ADMIN_LIGHT`: reading platform Secrets, using `nodes/proxy`, and modifying or deleting the guardrails.

## Testing

```bash
make tests           # fresh kind cluster → GIVEN → WHEN/THEN → CLEANUP (cluster deleted)
make test-e2e KEEP=1 # e2e tests only, keeping the cluster to explore by hand
```

Prerequisites: `docker`, `kind`, `kubectl` ≥ 1.36, `helm`, `jq`, `openssl`, `envsubst`. Go is not needed locally (compiled in Docker). Access to Docker Hub is required (Go base image, `busybox` for the test pods).

[tests/e2e/test.sh](tests/e2e/test.sh) is split into:

- **GIVEN** (global fixtures): denylist files, server image, kind cluster with `--authorization-config`, simulated provisioning (labels, CRDs of the platform components), chart installed with Helm, platform and product test objects (`tests/e2e/fixtures/*.yaml`);
- **WHEN / THEN**: the scenarios in [tests/e2e/cases.sh](tests/e2e/cases.sh), one action each, followed by one or more assertions;
- **CLEANUP**: the cluster is deleted, even on failure.

Each scenario acts under one of three identities: `AL` (ADMIN_LIGHT, alice), `SA` (the `operator` ServiceAccount of the test product namespace, with very broad rights), `FA` (FULL_ADMIN, bob). The assertions are `allowed`, `denied` and, for cases representative of each layer, `denied_by vap|denylist|pod-security|rbac` and `logged_by_denylist`.

| Block | Categories |
|---|---|
| ADMIN_LIGHT in its own space | Namespaces · Workloads · RBAC in its namespaces · Pod Security and pod placement |
| ADMIN_LIGHT, cluster-wide resources | CRDs · Cluster-wide RBAC · Webhooks · PriorityClasses · Storage · Networking · Reserved resources · Nodes |
| ADMIN_LIGHT facing the platform | Platform namespaces · Platform Secrets · The guardrails themselves · `status` and `finalize` subresources |
| Product operators | Same limits as ADMIN_LIGHT |
| FULL_ADMIN | Control: nothing is denied to it |

### By hand

With `make test-e2e KEEP=1`:

```bash
kubectl create configmap x -n kube-system --dry-run=server --as=alice --as-group=ADMIN_LIGHT   # denied
kubectl create configmap x -n kube-system --dry-run=server --as=bob   --as-group=FULL_ADMIN    # allowed
kubectl get secret al-test-secret -n kube-system           --as=alice --as-group=ADMIN_LIGHT   # denied
kubectl -n kube-system logs -l app=admin-light-denylist                                         # logged denials
```

Pitfalls:

- `--as-group` requires `--as` (any name will do);
- `--dry-run=client` does not contact the API server, so it tests nothing: use `--dry-run=server`;
- `kubectl auth can-i` only tests authorization, not admission;
- `kubectl auth can-i get nodes/proxy` does not test the subresource, it reads it as "the node named `proxy`". Make a real call instead: `kubectl get --raw /api/v1/nodes/<node>/proxy/healthz`.

## Known limitations

- **Platform objects installed later**: a cluster-scoped object is only protected if it carries the platform label. `FULL_ADMIN` has to remember it at every installation.
- **Forbidden Deployment that is still accepted**: if its pod template violates a rule, the Deployment is created and its pods are the ones being denied. Check the ReplicaSet events.
- **Operator charts with webhooks**: many have no `namespaceSelector` and are therefore denied. The product team must add it in its values (`{key: platform.example.com/managed, operator: DoesNotExist}`).
- **Charts that ship their own VAPs**: installing them as `ADMIN_LIGHT` fails.
- **k9s, Lens and similar tools**: the view of Secrets across all namespaces shows an error.

## Open questions

- **Should Pod Security `baseline` be enforced?** Product teams may often need privileged pods. Dropping it would remove the MAP that sets `baseline`, the ban on the `privileged` level and the rule on `hostPath` PersistentVolumes. The relevant places are marked "À TRANCHER" (to be decided) in `templates/policies-namespaces.yaml`.
- **Should operators be allowed to read platform Secrets?** Today they are: many of them watch Secrets across the whole cluster, and a list request is allowed or denied as a whole. As a consequence, an `ADMIN_LIGHT` can read them with the token of one of its operators. The alternative is to configure each operator with the list of its namespaces (possible for ECK, Strimzi, MongoDB and CloudNativePG; to be checked for Couchbase).
- **Final list of platform namespaces.**
- **Per-product node settings** (`vm.max_map_count` for Elasticsearch, Transparent Huge Pages for MongoDB and Couchbase…): if the platform handled them, privileged init containers would not be needed.
- **Ready-made exception profiles** per family of tools, or case by case only? Each profile is one more rule to maintain.
- **IngressClasses and Gateways created by the product team**, including on the platform GatewayClass: allowed today, to be confirmed.

### Possible improvements

- Warn as soon as a Deployment is created if its pods will be denied.
- Automatically add the exclusion of platform namespaces to product teams' webhooks, with a MAP.
- Automatically set the platform label on objects installed by `FULL_ADMIN`.
- Deliver the chart from the management cluster with the Cluster API Helm provider (CAAPH, still `v1alpha1`).
- [Policies loaded from files](https://kubernetes.io/docs/reference/access-authn-authz/manifest-admission-control/) on the control plane (KEP-5793, alpha in 1.36): cannot be deleted with `kubectl`, but do not support parameters. The `admin-light-policies` rule would still be needed to prevent the creation of VAPs.
- Conditional authorization (Kubernetes ≥ 1.38): could replace some of the VAPs, but not the denylist, because it does not cover reads.

## Repository contents

| File | Role |
|---|---|
| `Chart.yaml`, `values.yaml` | The chart. Values: groups, platform label, platform namespaces. |
| `templates/rbac.yaml` | `FULL_ADMIN` → `cluster-admin`. `ADMIN_LIGHT` → standard verbs on everything, plus `bind` on `admin`/`edit`/`view`. |
| `templates/platform.yaml` | `kube-system/admin-light-platform` ConfigMap: **list of platform namespaces**, read by the VAPs. |
| `templates/policies-namespaces.yaml` | Platform namespaces are untouchable (including `exec`, ServiceAccount tokens…, except evictions for drains). Protected namespace labels. Automatic Pod Security `baseline`. Product pods forbidden on the control plane. |
| `templates/policies-cluster.yaml` | Platform objects are untouchable (by label). Bindings. Webhooks. PriorityClasses. Forbidden resources (APIService, GlobalNetworkPolicy, FlowSchema…). Nodes. `hostPath`/`local` PersistentVolumes. |
| `control-plane/authz-config.tmpl.yaml` | **The denylist**: authorization chain Node → 3 webhooks → RBAC, conditions in CEL. |
| `control-plane/denylist-server/` | "Always no" server in Go (+ tests, `FROM scratch` Dockerfile, ~8 MB image). One URL per rule: `POST /deny/<rule>`. |
| `control-plane/denylist-server.yaml` | Static pod running the server on the control plane (`hostNetwork`, listening on 127.0.0.1). |
| `control-plane/webhook-kubeconfig.tmpl.yaml` | How the API server reaches the server: one kubeconfig per rule. |
| `control-plane/generate.sh` | Generates the control plane files in `control-plane/generated/` (ignored by git, contains private keys): certificates, authorization config, kubeconfigs, static pod. |
| `cluster-provisioners-examples/cluster-api/` | The denylist on a cluster managed by Cluster API. |
| `Makefile` | `make tests` (all tests), `make test-e2e` (end to end on kind). |
| `tests/e2e/test.sh` | Test entry point: GIVEN, WHEN/THEN engine, CLEANUP. |
| `tests/e2e/cases.sh` | The 123 scenarios (WHEN / THEN), by category. |
| `tests/e2e/fixtures/crds.yaml` | Fake CRDs for the simulated platform components (Prometheus, Calico, Gateway API) and a dummy platform CRD. |
| `tests/e2e/fixtures/platform.yaml` | Platform test objects (`al-test-*`). |
| `tests/e2e/fixtures/product.yaml` | Product test objects, applied as ADMIN_LIGHT. |
| `tests/e2e/fixtures/kind/cluster.tmpl.yaml` | 1 control plane + 2 workers, `--authorization-config` + mounts. |

## License

[Apache 2.0](LICENSE)
