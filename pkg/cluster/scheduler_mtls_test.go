package cluster

import (
	"reflect"
	"testing"

	provv1 "github.com/rancher/rancher/pkg/apis/provisioning.cattle.io/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/gorizond/d7y-cattle-operator/pkg/helmop"
)

func testManagerCluster(name, mtlsValue string) *provv1.Cluster {
	annotations := map[string]string{}
	if mtlsValue != "" {
		annotations[AnnotationMTLS] = mtlsValue
	}
	return &provv1.Cluster{ObjectMeta: metav1.ObjectMeta{
		Name:        name,
		Namespace:   "fleet-default",
		Labels:      map[string]string{LabelEnabled: "true", helmop.LabelRoleManager: "true"},
		Annotations: annotations,
	}}
}

func TestSchedulerMTLSAnnotation(t *testing.T) {
	tests := []struct {
		name    string
		value   string
		enabled bool
	}{
		{name: "absent", enabled: false},
		{name: "empty", value: "", enabled: false},
		{name: "false", value: "false", enabled: false},
		{name: "true", value: "true", enabled: true},
		{name: "enabled", value: "enabled", enabled: true},
		{name: "mixed case enabled", value: "Enabled", enabled: true},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			annotations := map[string]string{}
			if tc.value != "" {
				annotations[AnnotationMTLS] = tc.value
			}
			cluster := &provv1.Cluster{ObjectMeta: metav1.ObjectMeta{Annotations: annotations}}
			if got := schedulerMTLSEnabled(cluster); got != tc.enabled {
				t.Errorf("schedulerMTLSEnabled() = %v, want %v", got, tc.enabled)
			}
		})
	}
}

func TestSharedSchedulerMTLSFollowsManager(t *testing.T) {
	tests := []struct {
		name     string
		clusters []*provv1.Cluster
		want     bool
		manager  string
	}{
		{
			name:     "manager enabled",
			clusters: []*provv1.Cluster{testManagerCluster("manager", "true")},
			want:     true,
			manager:  "fleet-default/manager",
		},
		{
			name:     "manager unannotated",
			clusters: []*provv1.Cluster{testManagerCluster("manager", "")},
			want:     false,
			manager:  "fleet-default/manager",
		},
		{
			name:     "manager disabled",
			clusters: []*provv1.Cluster{testManagerCluster("manager", "false")},
			want:     false,
			manager:  "fleet-default/manager",
		},
		{
			name:     "no manager",
			clusters: []*provv1.Cluster{testSeedCluster("42")},
			want:     false,
			manager:  "",
		},
		{
			name: "deterministic first manager",
			clusters: []*provv1.Cluster{
				testManagerCluster("zeta", "false"),
				testManagerCluster("alpha", "true"),
			},
			want:    true,
			manager: "fleet-default/alpha",
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			controller := &Controller{clusterCache: &fakeClusterCache{clusters: tc.clusters}}
			got, manager, err := controller.sharedSchedulerMTLS()
			if err != nil {
				t.Fatalf("sharedSchedulerMTLS() error = %v", err)
			}
			if got != tc.want || manager != tc.manager {
				t.Errorf("sharedSchedulerMTLS() = %v, %q; want %v, %q", got, manager, tc.want, tc.manager)
			}
		})
	}
}

func TestSeedSchedulerMTLSFollowsManager(t *testing.T) {
	controller, store, events := newTestController(t)
	cluster := testSeedCluster("42")
	cluster.Labels[helmop.LabelRoleManager] = "true"
	cluster.Annotations[AnnotationMTLS] = "true"
	// The single manager+seed Cluster is the manager source.
	controller.clusterCache = &fakeClusterCache{clusters: []*provv1.Cluster{cluster}}

	reconcileCluster(t, controller, cluster)
	if !store.has("fleet-default/" + helmop.SchedulerCertName("c1")) {
		t.Fatal("manager-enabled reconcile did not create the scheduler certificate HelmOp")
	}
	markSchedulerCertReady(t, controller, "c1")
	reconcileCluster(t, controller, cluster)
	if got := controller.clusters.(*fakeClusterStore).get().Annotations[helmop.AnnotationMTLSCertRevision]; got == "" {
		t.Error("scheduler revision annotation was not published after the cert Bundle was ready")
	}

	control := store.object("fleet-default/" + helmop.SharedControlName())
	values := helmValues(t, control)
	if got := valueAtPath(t, values, "scheduler", "config", "server", "tls", "caCert"); got != helmop.CertDir+"/ca.crt" {
		t.Errorf("shared scheduler server TLS = %v, want enabled from the manager Cluster", got)
	}
	refs := dependsOnRefs(control)
	if len(refs) != 2 || refs[1].Selector == nil || refs[1].Selector.MatchLabels[helmop.SchedulerCertLabel] != "true" {
		t.Errorf("shared control dependsOn = %+v, want the scheduler cert selector", refs)
	}
	if hasEventReason(events.events, "MTLSSettingIgnored") {
		t.Errorf("manager+seed Cluster emitted MTLSSettingIgnored: %+v", events.events)
	}
}

func TestSeedSchedulerMTLSSettingIgnoredWhenManagerPlaintext(t *testing.T) {
	controller, store, events := newTestController(t)
	controller.clusterCache = &fakeClusterCache{clusters: []*provv1.Cluster{testManagerCluster("manager", "false")}}
	cluster := testSeedCluster("42") // seed annotation true, manager plaintext

	reconcileCluster(t, controller, cluster)

	if _, err := controller.secrets.Get("dragonfly-system", helmop.SchedulerSourceSecretName("c1"), metav1.GetOptions{}); !apierrors.IsNotFound(err) {
		t.Errorf("seed created a scheduler source Secret while shared mTLS is off: %v", err)
	}
	if store.has("fleet-default/" + helmop.SchedulerCertName("c1")) {
		t.Error("seed created a scheduler certificate HelmOp while shared mTLS is off")
	}
	if got := controller.clusters.(*fakeClusterStore).get().Annotations[helmop.AnnotationMTLSCertRevision]; got != "" {
		t.Errorf("seed published scheduler revision %q while shared mTLS is off", got)
	}
	if !hasEventReason(events.events, "MTLSSettingIgnored") {
		t.Errorf("events = %+v, want MTLSSettingIgnored", events.events)
	}

	control := store.object("fleet-default/" + helmop.SharedControlName())
	values := helmValues(t, control)
	server := values["scheduler"].(map[string]any)["config"].(map[string]any)["server"].(map[string]any)
	if _, ok := server["tls"]; ok {
		t.Errorf("shared scheduler server TLS is present while manager mTLS is off: %v", server)
	}
	refs := dependsOnRefs(control)
	if len(refs) != 1 || refs[0].Name != helmop.SharedKeyDBName() {
		t.Errorf("shared control dependsOn = %+v, want only keydb", refs)
	}

	// Repeated reconciles must not flip the shared structure based on the seed
	// annotation.
	plain := helmValues(t, store.object("fleet-default/"+helmop.SharedControlName()))
	stored := controller.clusters.(*fakeClusterStore).get()
	stored.Annotations[AnnotationMTLS] = "false"
	controller.clusters.(*fakeClusterStore).set(stored)
	reconcileCluster(t, controller, stored)
	again := helmValues(t, store.object("fleet-default/"+helmop.SharedControlName()))
	if !reflect.DeepEqual(plain, again) {
		t.Error("shared control values changed across repeated reconciles")
	}
}

func TestSeedWithoutManagerSchedulerMTLSRemovesSchedulerPKI(t *testing.T) {
	controller, store, _ := newTestController(t)
	clusterStore := controller.clusters.(*fakeClusterStore)
	cluster := testSeedCluster("42")

	reconcileCluster(t, controller, cluster)
	if !store.has("fleet-default/" + helmop.SchedulerCertName("c1")) {
		t.Fatal("baseline mTLS reconcile did not create the scheduler certificate HelmOp")
	}

	// Flip the manager Cluster off; the seed annotation still says true and is
	// ignored.
	controller.clusterCache = &fakeClusterCache{clusters: []*provv1.Cluster{testManagerCluster("manager", "false")}}
	cluster = clusterStore.get()
	reconcileCluster(t, controller, cluster)

	if _, err := controller.secrets.Get("dragonfly-system", helmop.SchedulerSourceSecretName("c1"), metav1.GetOptions{}); !apierrors.IsNotFound(err) {
		t.Errorf("scheduler source Secret still exists without shared scheduler mTLS: %v", err)
	}
	if store.has("fleet-default/" + helmop.SchedulerCertName("c1")) {
		t.Error("scheduler certificate HelmOp still exists without shared scheduler mTLS")
	}
	if controller.bundles.(*fakeHelmOpStore).has("fleet-default/" + helmop.SchedulerCertName("c1")) {
		t.Error("scheduler certificate Bundle still exists without shared scheduler mTLS")
	}
	if got := clusterStore.get().Annotations[helmop.AnnotationMTLSCertRevision]; got != "" {
		t.Errorf("scheduler cert revision annotation = %q, want removed", got)
	}
	if got := clusterStore.get().Annotations[AnnotationSchedulerClusterID]; got == "" {
		t.Error("scheduler cluster ID annotation was lost while scheduler mTLS was off")
	}

	if _, err := controller.secrets.Get("dragonfly-system", "dragonfly-p2p-mtls", metav1.GetOptions{}); err != nil {
		t.Errorf("client mTLS Secret is missing: %v", err)
	}
	control := store.object("fleet-default/" + helmop.SharedControlName())
	if control == nil {
		t.Fatal("shared control HelmOp was not created without shared scheduler mTLS")
	}
	refs := dependsOnRefs(control)
	if len(refs) != 1 || refs[0].Name != helmop.SharedKeyDBName() || refs[0].Selector != nil {
		t.Errorf("control dependsOn = %+v, want only the keydb release without scheduler mTLS", refs)
	}
}
