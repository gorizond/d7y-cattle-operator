package cluster

import (
	"testing"

	provv1 "github.com/rancher/rancher/pkg/apis/provisioning.cattle.io/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/gorizond/d7y-cattle-operator/pkg/helmop"
)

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
			controller := &Controller{}
			if got := controller.helmopCluster(cluster).SchedulerMTLS; got != tc.enabled {
				t.Errorf("helmopCluster().SchedulerMTLS = %v, want %v", got, tc.enabled)
			}
		})
	}
}

func TestSeedWithoutSchedulerMTLSRemovesSchedulerPKI(t *testing.T) {
	controller, store, _ := newTestController(t)
	clusterStore := controller.clusters.(*fakeClusterStore)
	cluster := testSeedCluster("42")

	reconcileCluster(t, controller, cluster)
	if !store.has("fleet-default/" + helmop.SchedulerCertName("c1")) {
		t.Fatal("baseline mTLS reconcile did not create the scheduler certificate HelmOp")
	}

	cluster = clusterStore.get()
	delete(cluster.Annotations, AnnotationMTLS)
	reconcileCluster(t, controller, cluster)

	if _, err := controller.secrets.Get("dragonfly-system", helmop.SchedulerSourceSecretName("c1"), metav1.GetOptions{}); !apierrors.IsNotFound(err) {
		t.Errorf("scheduler source Secret still exists without scheduler mTLS: %v", err)
	}
	if store.has("fleet-default/" + helmop.SchedulerCertName("c1")) {
		t.Error("scheduler certificate HelmOp still exists without scheduler mTLS")
	}
	if controller.bundles.(*fakeHelmOpStore).has("fleet-default/" + helmop.SchedulerCertName("c1")) {
		t.Error("scheduler certificate Bundle still exists without scheduler mTLS")
	}
	if got := clusterStore.get().Annotations[helmop.AnnotationMTLSCertRevision]; got != "" {
		t.Errorf("scheduler cert revision annotation = %q, want removed", got)
	}
	if got := clusterStore.get().Annotations[AnnotationSchedulerClusterID]; got == "" {
		t.Error("scheduler cluster ID annotation was lost while scheduler mTLS was off")
	}

	// Client identity, shared control, and registration keep working without a
	// scheduler certificate dependency.
	if _, err := controller.secrets.Get("dragonfly-system", "dragonfly-p2p-mtls", metav1.GetOptions{}); err != nil {
		t.Errorf("client mTLS Secret is missing: %v", err)
	}
	control := store.object("fleet-default/" + helmop.SharedControlName())
	if control == nil {
		t.Fatal("shared control HelmOp was not created without scheduler mTLS")
	}
	refs := dependsOnRefs(control)
	if len(refs) != 1 || refs[0].Name != helmop.SharedKeyDBName() || refs[0].Selector != nil {
		t.Errorf("control dependsOn = %+v, want only the keydb release without scheduler mTLS", refs)
	}
}
