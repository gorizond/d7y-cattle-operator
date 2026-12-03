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
	c.StaticNydusVersion = "v3.0.0-rc.1-gorizond.1"
	c.StaticSnapshotterVersion = "v3.0.0-rc.1-gorizond.1"
	c.StaticClientRepo = "dragonflyoss/client"
	c.StaticNydusRepo = "gorizond/nydus-assets"
	c.StaticSnapshotterRepo = "gorizond/nydus-assets"
	c.StaticClientSHA256AMD64 = "ba080e62f1626ab2fc2a5a0629a5cd912cc15099508820403108abbe2f75b1f7"
	c.StaticClientSHA256ARM64 = "370ff792a1c6957a7244b770d6cd12792668e326b2282b3017fea2cbfa3510af"
	c.StaticNydusSHA256AMD64 = "c45cb5177e57dc337ecc2d36fdb2db8344507ec521f685ad0989fe30a70db1cc"
	c.StaticNydusSHA256ARM64 = ""
	c.StaticSnapshotterSHA256AMD64 = "8ba353c4b8e900baeb3143c8f2ae9a91c150268470d559086165d98b584e2225"
	c.StaticSnapshotterSHA256ARM64 = ""
	c.StaticSnapshotterBinarySHA256AMD64 = "ff9b125ff4ee584d16a814d688ad93f833b3d7788bcd32ef06b5d0c937754992"
	c.StaticSnapshotterBinarySHA256ARM64 = ""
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
	if got := valueAt(t, values, "static", "populate", "nydus", "version"); got != "v3.0.0-rc.1-gorizond.1" {
		t.Errorf("nydus version = %v", got)
	}
	if got := valueAt(t, values, "static", "populate", "snapshotter", "version"); got != "v3.0.0-rc.1-gorizond.1" {
		t.Errorf("snapshotter version = %v", got)
	}
	binaries := valueAt(t, values, "static", "populate", "nydus", "binaries").([]any)
	if len(binaries) != 1 || binaries[0] != "nydus" {
		t.Errorf("nydus binaries = %v, want [nydus]", binaries)
	}
	if got := valueAt(t, values, "static", "populate", "nydus", "tarballRoot"); got != "" {
		t.Errorf("nydus tarballRoot = %v, want empty", got)
	}
	nydusArches := valueAt(t, values, "static", "populate", "nydus", "arches").([]any)
	if len(nydusArches) != 1 {
		t.Fatalf("nydus arches = %v, want amd64 only", nydusArches)
	}
	nydusAMD64 := nydusArches[0].(map[string]any)
	wantNydusURL := "https://github.com/gorizond/nydus-assets/releases/download/v3.0.0-rc.1-gorizond.1/nydus-static-v3.0.0-rc.1-gorizond.1-linux-amd64.tgz"
	if nydusAMD64["arch"] != "amd64" || nydusAMD64["tarballURL"] != wantNydusURL ||
		nydusAMD64["tarballSHA256"] != c.StaticNydusSHA256AMD64 {
		t.Errorf("nydus amd64 = %+v", nydusAMD64)
	}
	snapshotterArches := valueAt(t, values, "static", "populate", "snapshotter", "arches").([]any)
	if len(snapshotterArches) != 1 {
		t.Fatalf("snapshotter arches = %v, want amd64 only", snapshotterArches)
	}
	snapshotterAMD64 := snapshotterArches[0].(map[string]any)
	if snapshotterAMD64["asset"] != "nydus-snapshotter-v3.0.0-rc.1-gorizond.1-linux-amd64.tar.gz" ||
		snapshotterAMD64["sha256"] != c.StaticSnapshotterSHA256AMD64 {
		t.Errorf("snapshotter amd64 = %+v", snapshotterAMD64)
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
