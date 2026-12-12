package helmop

import (
	"reflect"
	"testing"
)

func staticTestCluster() Cluster {
	c := sharedTestCluster()
	c.StaticChart = Chart{Repo: "https://charts.example.com", Name: "p2p-static", Version: "0.1.11"}
	c.StaticReleaseName = "p2p-static"
	c.StaticClientVersion = "v1.5.14"
	c.StaticNydusVersion = "v2.4.7"
	c.StaticSnapshotterVersion = "v0.16.1"
	c.StaticClientRepo = "dragonflyoss/client"
	c.StaticNydusRepo = "dragonflyoss/nydus"
	c.StaticSnapshotterRepo = "containerd/nydus-snapshotter"
	c.StaticClientSHA256AMD64 = "ba080e62f1626ab2fc2a5a0629a5cd912cc15099508820403108abbe2f75b1f7"
	c.StaticClientSHA256ARM64 = "370ff792a1c6957a7244b770d6cd12792668e326b2282b3017fea2cbfa3510af"
	c.StaticNydusSHA256AMD64 = "45cc550c7ed3eb235a1063b25b36e820a5578b3c5875f58a47b4feab74bde1d9"
	c.StaticNydusSHA256ARM64 = "72ba26c7933488f490d39a1192b96b48ce83608a2d6d00b0140b517fe7e7db64"
	c.StaticSnapshotterSHA256AMD64 = "6e8925642d90896b4dacd903b812548631f6f3dd12495b77bb16bffe533a8f82"
	c.StaticSnapshotterSHA256ARM64 = "28699adf4887ce9a0480bb5be542e2e8747f27bbe8e41f1cdd3f04409ad3fae0"
	c.StaticManagerHost = "manager-api.example.com"
	c.StaticTLSSecret = "manager-tls"
	c.StaticIngressClassName = "traefik"
	return c
}

func TestSharedStaticRendersConfigVersions(t *testing.T) {
	c := staticTestCluster()
	op := SharedStatic(c)
	if op.Name != "p2p-static" || op.Spec.Helm.ReleaseName != "p2p-static" {
		t.Errorf("name/release = %s/%s", op.Name, op.Spec.Helm.ReleaseName)
	}
	if !op.Spec.Helm.TakeOwnership {
		t.Error("takeOwnership = false, want true for adoption")
	}
	if len(op.Spec.Targets) != 1 || op.Spec.Targets[0].ClusterSelector == nil {
		t.Fatalf("targets = %+v", op.Spec.Targets)
	}
	if op.Spec.Targets[0].ClusterSelector.MatchLabels[LabelRoleManager] != "true" {
		t.Errorf("selector = %v, want manager", op.Spec.Targets[0].ClusterSelector.MatchLabels)
	}

	values := op.Spec.Helm.Values.Data
	if got := valueAt(t, values, "manager", "host"); got != "manager-api.example.com" {
		t.Errorf("manager.host = %v", got)
	}
	if got := valueAt(t, values, "manager", "tlsSecret"); got != "manager-tls" {
		t.Errorf("manager.tlsSecret = %v", got)
	}
	if got := valueAt(t, values, "static", "populate", "enabled"); got != true {
		t.Errorf("static.populate.enabled = %v, want true", got)
	}
	if got := valueAt(t, values, "static", "populate", "client", "compatVersion"); got != "v1.5.14" {
		t.Errorf("client compatVersion = %v", got)
	}
	if got := valueAt(t, values, "static", "populate", "nydus", "version"); got != "v2.4.7" {
		t.Errorf("nydus version = %v", got)
	}
	if got := valueAt(t, values, "static", "populate", "snapshotter", "version"); got != "v0.16.1" {
		t.Errorf("snapshotter version = %v", got)
	}
	client := valueAt(t, values, "static", "populate", "client", "versions").([]any)[0].(map[string]any)
	arches := client["arches"].([]any)
	if len(arches) != 2 {
		t.Fatalf("client arches = %v", arches)
	}
	amd64 := arches[0].(map[string]any)
	if amd64["arch"] != "amd64" || amd64["sha256"] != c.StaticClientSHA256AMD64 {
		t.Errorf("amd64 client = %+v", amd64)
	}
	arm64 := arches[1].(map[string]any)
	if arm64["arch"] != "arm64" || arm64["sha256"] != c.StaticClientSHA256ARM64 {
		t.Errorf("arm64 client = %+v", arm64)
	}
}

func TestSharedStaticIsStable(t *testing.T) {
	c := staticTestCluster()
	first := SharedStatic(c)
	second := SharedStatic(c)
	if !reflect.DeepEqual(first.Spec.Helm.Values.Data, second.Spec.Helm.Values.Data) {
		t.Error("SharedStatic values changed between identical calls")
	}
	if first.Spec.Targets[0].ClusterSelector.String() != second.Spec.Targets[0].ClusterSelector.String() {
		t.Error("SharedStatic selector changed between identical calls")
	}
}
