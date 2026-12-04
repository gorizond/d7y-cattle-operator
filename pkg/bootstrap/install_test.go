package bootstrap

import (
	"strings"
	"testing"

	provv1 "github.com/rancher/rancher/pkg/apis/provisioning.cattle.io/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

func TestBuildInstallEnvCarriesDistroAndSchedulerIPs(t *testing.T) {
	secret := &corev1.Secret{Data: map[string][]byte{
		"ca.crt":                []byte("ca"),
		corev1.TLSCertKey:       []byte("cert"),
		corev1.TLSPrivateKeyKey: []byte("key"),
	}}
	cfg := InstallConfig{
		ManagerGRPCDomain:      "manager.example.com",
		ManagerGRPCPort:        443,
		StaticURL:              "https://static.example.com",
		ClientVersion:          "v1.5.14",
		NydusVersion:           "v3.0.0-rc.1-gorizond.1",
		SnapshotterVersion:     "v3.0.0-rc.1-gorizond.1",
		NydusSnapshotterConfig: "Y29uZmln",
	}
	for _, tc := range []struct {
		version string
		distro  string
	}{
		{"v1.35.9+k3s1", "k3s"},
		{"v1.35.9+rke2r1", "rke2"},
		{"", "k3s"},
	} {
		cluster := &provv1.Cluster{
			ObjectMeta: metav1.ObjectMeta{Annotations: map[string]string{
				"p2p.dragonfly.io/scheduler-cluster-id": "2",
				"p2p.dragonfly.io/scheduler-ips":        "203.0.113.10,203.0.113.11",
			}},
			Spec:   provv1.ClusterSpec{KubernetesVersion: tc.version},
			Status: provv1.ClusterStatus{ClusterName: "c-m-test"},
		}
		env, err := BuildInstallEnv(cluster, secret, "", cfg)
		if err != nil {
			t.Fatalf("BuildInstallEnv(%q) error = %v", tc.version, err)
		}
		for _, want := range []string{
			"P2P_DISTRO=" + tc.distro,
			"SCHEDULER_IPS=203.0.113.10,203.0.113.11",
			"CLIENT_VERSION=v1.5.14",
			"NYDUS_VERSION=v3.0.0-rc.1-gorizond.1",
			"NYDUS_SNAPSHOTTER_VERSION=v3.0.0-rc.1-gorizond.1",
			"NYDUS_SNAPSHOTTER_CONFIG_B64=Y29uZmln",
		} {
			if !strings.Contains(env, want) {
				t.Errorf("BuildInstallEnv(%q) missing %q: %q", tc.version, want, env)
			}
		}
		if strings.Contains(env, "SCHEDULER_HOST=") {
			t.Errorf("BuildInstallEnv(%q) must not emit the legacy SCHEDULER_HOST: %q", tc.version, env)
		}
	}
}

func TestBuildInstallEnvCarriesEmptySchedulerIPs(t *testing.T) {
	secret := &corev1.Secret{Data: map[string][]byte{
		"ca.crt":                []byte("ca"),
		corev1.TLSCertKey:       []byte("cert"),
		corev1.TLSPrivateKeyKey: []byte("key"),
	}}
	cluster := &provv1.Cluster{
		ObjectMeta: metav1.ObjectMeta{Annotations: map[string]string{
			"p2p.dragonfly.io/scheduler-cluster-id": "2",
		}},
		Status: provv1.ClusterStatus{ClusterName: "c-m-test"},
	}
	env, err := BuildInstallEnv(cluster, secret, "", InstallConfig{
		ManagerGRPCDomain: "manager.example.com",
		ManagerGRPCPort:   443,
		StaticURL:         "https://static.example.com",
	})
	if err != nil {
		t.Fatalf("BuildInstallEnv() error = %v", err)
	}
	if !strings.Contains(env, "SCHEDULER_IPS=\n") {
		t.Errorf("empty scheduler IPs are not represented: %q", env)
	}
}

func TestBuildInstallEnvEmptySchedulerIDUsesPlaceholder(t *testing.T) {
	secret := &corev1.Secret{Data: map[string][]byte{
		"ca.crt":                []byte("ca"),
		corev1.TLSCertKey:       []byte("cert"),
		corev1.TLSPrivateKeyKey: []byte("key"),
	}}
	cluster := &provv1.Cluster{
		ObjectMeta: metav1.ObjectMeta{Annotations: map[string]string{}},
		Status:     provv1.ClusterStatus{ClusterName: "c-m-test"},
	}
	env, err := BuildInstallEnv(cluster, secret, "", InstallConfig{
		ManagerGRPCDomain: "manager.example.com",
		ManagerGRPCPort:   443,
		StaticURL:         "https://static.example.com",
	})
	if err != nil {
		t.Fatalf("BuildInstallEnv() error = %v", err)
	}
	if !strings.Contains(env, "SCHEDULER_CLUSTER_ID=0\n") {
		t.Errorf("env = %q, want scheduler cluster ID 0 placeholder", env)
	}
}

func TestBuildInstallEnvUsesTrustBundle(t *testing.T) {
	secret := &corev1.Secret{Data: map[string][]byte{
		"ca.crt":                []byte("new-ca"),
		"ca-bundle.crt":         []byte("new-ca-legacy-ca"),
		corev1.TLSCertKey:       []byte("cert"),
		corev1.TLSPrivateKeyKey: []byte("key"),
	}}
	cluster := &provv1.Cluster{
		ObjectMeta: metav1.ObjectMeta{Annotations: map[string]string{
			"p2p.dragonfly.io/scheduler-cluster-id": "2",
		}},
		Status: provv1.ClusterStatus{ClusterName: "c-m-test"},
	}
	env, err := BuildInstallEnv(cluster, secret, "", InstallConfig{
		ManagerGRPCDomain: "manager.example.com",
		ManagerGRPCPort:   443,
		StaticURL:         "https://static.example.com",
	})
	if err != nil {
		t.Fatalf("BuildInstallEnv() error = %v", err)
	}
	if !strings.Contains(env, "CA_CRT_B64=") || !strings.Contains(env, "bmV3LWNhLWxlZ2FjeS1jYQ==") {
		t.Errorf("env does not carry the CA bundle: %q", env)
	}
}

func TestBuildInstallEnvSchedulerMTLS(t *testing.T) {
	secret := &corev1.Secret{Data: map[string][]byte{
		"ca.crt":                []byte("ca"),
		corev1.TLSCertKey:       []byte("cert"),
		corev1.TLSPrivateKeyKey: []byte("key"),
	}}
	cfg := InstallConfig{
		ManagerGRPCDomain: "manager.example.com",
		ManagerGRPCPort:   443,
		StaticURL:         "https://static.example.com",
	}
	cluster := &provv1.Cluster{ObjectMeta: metav1.ObjectMeta{Annotations: map[string]string{
		"p2p.dragonfly.io/scheduler-cluster-id": "2",
	}}}
	env, err := BuildInstallEnv(cluster, secret, "", cfg)
	if err != nil {
		t.Fatalf("BuildInstallEnv() error = %v", err)
	}
	if strings.Contains(env, "MTLS_ENABLED=") {
		t.Errorf("BuildInstallEnv() emitted MTLS_ENABLED without the annotation: %q", env)
	}

	cluster.Annotations[MTLSAnnotation] = "enabled"
	env, err = BuildInstallEnv(cluster, secret, "", cfg)
	if err != nil {
		t.Fatalf("BuildInstallEnv(mTLS) error = %v", err)
	}
	if !strings.Contains(env, "MTLS_ENABLED=1\n") {
		t.Errorf("BuildInstallEnv() missing MTLS_ENABLED=1: %q", env)
	}

	delete(cluster.Annotations, MTLSAnnotation)
	cfg.MTLSEnabled = true
	env, err = BuildInstallEnv(cluster, secret, "", cfg)
	if err != nil {
		t.Fatalf("BuildInstallEnv(cfg mTLS) error = %v", err)
	}
	if !strings.Contains(env, "MTLS_ENABLED=1\n") {
		t.Errorf("BuildInstallEnv() ignored InstallConfig.MTLSEnabled: %q", env)
	}
}
