package main

import (
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func call(t *testing.T, path, body string) subjectAccessReview {
	t.Helper()
	srv := httptest.NewServer(newMux(slog.New(slog.NewTextHandler(io.Discard, nil))))
	defer srv.Close()
	resp, err := http.Post(srv.URL+path, "application/json", strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var out subjectAccessReview
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		t.Fatal(err)
	}
	return out
}

func TestAlwaysDenies(t *testing.T) {
	out := call(t, "/deny/admin-light-platform-secrets", `{"apiVersion":"authorization.k8s.io/v1","kind":"SubjectAccessReview",
	  "spec":{"user":"alice","groups":["ADMIN_LIGHT"],"resourceAttributes":{"namespace":"monitoring","verb":"get","resource":"secrets","name":"grafana-admin"}}}`)
	if out.Status.Allowed || !out.Status.Denied {
		t.Fatalf("attendu un refus, obtenu %+v", out.Status)
	}
	want := "[admin-light] get secrets grafana-admin dans monitoring : réservé à la plateforme (règle admin-light-platform-secrets)"
	if out.Status.Reason != want {
		t.Fatalf("reason = %q, attendu %q", out.Status.Reason, want)
	}
	if out.APIVersion != "authorization.k8s.io/v1" || out.Kind != "SubjectAccessReview" {
		t.Fatalf("apiVersion/kind inattendus : %s/%s", out.APIVersion, out.Kind)
	}
}

func TestSubresourceAndClusterScope(t *testing.T) {
	out := call(t, "/deny/admin-light-nodes-proxy", `{"apiVersion":"authorization.k8s.io/v1","kind":"SubjectAccessReview",
	  "spec":{"user":"alice","resourceAttributes":{"verb":"get","resource":"nodes","subresource":"proxy","name":"w1"}}}`)
	if !strings.Contains(out.Status.Reason, "get nodes/proxy w1 sur tout le cluster") {
		t.Fatalf("reason = %q", out.Status.Reason)
	}
}

func TestUnknownPathAndGarbageStillDeny(t *testing.T) {
	out := call(t, "/autre", `pas du json`)
	if out.Status.Allowed || !out.Status.Denied || !strings.Contains(out.Status.Reason, "règle inconnue") {
		t.Fatalf("attendu un refus (fail closed), obtenu %+v", out.Status)
	}
}

func TestHealthz(t *testing.T) {
	srv := httptest.NewServer(newMux(slog.New(slog.NewTextHandler(io.Discard, nil))))
	defer srv.Close()
	resp, err := http.Get(srv.URL + "/healthz")
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("healthz : %v %v", resp, err)
	}
}
