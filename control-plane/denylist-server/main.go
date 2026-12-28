// Serveur « toujours non » de la liste noire d'autorisation Admin Light.
//
// L'API server l'appelle UNIQUEMENT quand les matchConditions (CEL) d'un webhook
// d'autorisation sont vraies (voir authz-config.tmpl.yaml). Ce serveur ne prend donc
// aucune décision : il refuse toujours. Les règles restent dans le CEL, à un seul endroit.
//
// Ce qu'il apporte par rapport à une réponse fixe :
//   - un message de refus qui nomme la règle et décrit la requête ;
//   - un log JSON de chaque refus (qui a tenté quoi, où).
//
// Chaque webhook appelle un chemin différent : POST /deny/<règle>.
// Tout autre chemin est aussi refusé (fail closed).
package main

import (
	"encoding/json"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"strings"
	"time"
)

// Sous-ensemble de authorization.k8s.io/v1 SubjectAccessReview
// (pas de dépendance aux bibliothèques Kubernetes).
type subjectAccessReview struct {
	APIVersion string    `json:"apiVersion"`
	Kind       string    `json:"kind"`
	Spec       sarSpec   `json:"spec"`
	Status     sarStatus `json:"status"`
}

type sarSpec struct {
	User                  string                 `json:"user,omitempty"`
	Groups                []string               `json:"groups,omitempty"`
	ResourceAttributes    *resourceAttributes    `json:"resourceAttributes,omitempty"`
	NonResourceAttributes *nonResourceAttributes `json:"nonResourceAttributes,omitempty"`
}

type resourceAttributes struct {
	Namespace   string `json:"namespace,omitempty"`
	Verb        string `json:"verb,omitempty"`
	Group       string `json:"group,omitempty"`
	Resource    string `json:"resource,omitempty"`
	Subresource string `json:"subresource,omitempty"`
	Name        string `json:"name,omitempty"`
}

type nonResourceAttributes struct {
	Path string `json:"path,omitempty"`
	Verb string `json:"verb,omitempty"`
}

type sarStatus struct {
	Allowed bool   `json:"allowed"`
	Denied  bool   `json:"denied,omitempty"`
	Reason  string `json:"reason,omitempty"`
}

// describe rend la requête lisible : "get secrets/grafana-admin dans monitoring".
func describe(s sarSpec) string {
	if r := s.ResourceAttributes; r != nil {
		res := r.Resource
		if r.Group != "" {
			res += "." + r.Group
		}
		if r.Subresource != "" {
			res += "/" + r.Subresource
		}
		if r.Name != "" {
			res += " " + r.Name
		}
		where := "sur tout le cluster"
		if r.Namespace != "" {
			where = "dans " + r.Namespace
		}
		return fmt.Sprintf("%s %s %s", r.Verb, res, where)
	}
	if n := s.NonResourceAttributes; n != nil {
		return fmt.Sprintf("%s %s", n.Verb, n.Path)
	}
	return "requête inconnue"
}

func denyHandler(logger *slog.Logger) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		rule := strings.TrimPrefix(r.URL.Path, "/deny/")
		if rule == r.URL.Path || rule == "" {
			rule = "inconnue"
		}

		var review subjectAccessReview
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&review); err != nil {
			// Requête illisible : on refuse quand même (fail closed).
			logger.Warn("requête illisible", "rule", rule, "err", err)
		}
		if review.APIVersion == "" {
			review.APIVersion = "authorization.k8s.io/v1"
		}
		review.Kind = "SubjectAccessReview"

		reason := fmt.Sprintf("[admin-light] %s : réservé à la plateforme (règle %s)", describe(review.Spec), rule)
		review.Status = sarStatus{Allowed: false, Denied: true, Reason: reason}

		logger.Info("refus",
			"rule", rule,
			"user", review.Spec.User,
			"groups", review.Spec.Groups,
			"request", describe(review.Spec),
		)

		w.Header().Set("Content-Type", "application/json")
		if err := json.NewEncoder(w).Encode(review); err != nil {
			logger.Error("écriture de la réponse", "err", err)
		}
	}
}

func newMux(logger *slog.Logger) *http.ServeMux {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte("ok"))
	})
	mux.HandleFunc("/", denyHandler(logger))
	return mux
}

func env(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}

func main() {
	logger := slog.New(slog.NewJSONHandler(os.Stdout, nil))

	addr := env("LISTEN_ADDR", "127.0.0.1:9443")
	cert := env("TLS_CERT", "/etc/kubernetes/admin-light/server.crt")
	key := env("TLS_KEY", "/etc/kubernetes/admin-light/server.key")

	srv := &http.Server{
		Addr:              addr,
		Handler:           newMux(logger),
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       10 * time.Second,
		WriteTimeout:      10 * time.Second,
	}
	logger.Info("démarrage", "addr", addr)
	if err := srv.ListenAndServeTLS(cert, key); err != nil {
		logger.Error("arrêt", "err", err)
		os.Exit(1)
	}
}
