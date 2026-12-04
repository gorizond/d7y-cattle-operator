package main

import (
	"fmt"
	"log/slog"
	"net/url"
	"os"

	lassoclient "github.com/rancher/lasso/pkg/client"
	capifactory "github.com/rancher/rancher/pkg/generated/controllers/cluster.x-k8s.io"
	provisioning "github.com/rancher/rancher/pkg/generated/controllers/provisioning.cattle.io"
	"github.com/rancher/wrangler/v3/pkg/generated/controllers/core"
	"github.com/rancher/wrangler/v3/pkg/kubeconfig"
	"github.com/rancher/wrangler/v3/pkg/signals"
	"github.com/rancher/wrangler/v3/pkg/start"

	"github.com/gorizond/d7y-cattle-operator/pkg/cluster"
	"github.com/gorizond/d7y-cattle-operator/pkg/config"
	"github.com/gorizond/d7y-cattle-operator/pkg/helmop"
	"github.com/gorizond/d7y-cattle-operator/pkg/machinebootstrap"
)

func main() {
	if err := run(); err != nil {
		slog.Error("operator failed", "error", err)
		os.Exit(1)
	}
}

func run() error {
	cfg, err := config.Load(os.Args[1:])
	if err != nil {
		return fmt.Errorf("config: %w", err)
	}

	restConfig, err := kubeconfig.GetNonInteractiveClientConfig(cfg.Kubeconfig).ClientConfig()
	if err != nil {
		return fmt.Errorf("kubernetes client config: %w", err)
	}

	coreFactory, err := core.NewFactoryFromConfig(restConfig)
	if err != nil {
		return fmt.Errorf("wrangler core factory: %w", err)
	}
	provisioningFactory, err := provisioning.NewFactoryFromConfig(restConfig)
	if err != nil {
		return fmt.Errorf("wrangler provisioning factory: %w", err)
	}
	capiFactory, err := capifactory.NewFactoryFromConfig(restConfig)
	if err != nil {
		return fmt.Errorf("wrangler CAPI factory: %w", err)
	}

	clientFactory, err := lassoclient.NewSharedClientFactoryForConfig(restConfig)
	if err != nil {
		return fmt.Errorf("resource client factory: %w", err)
	}
	helmOps, err := clientFactory.ForResource(helmop.HelmOpGVR, true)
	if err != nil {
		return fmt.Errorf("HelmOp client: %w", err)
	}
	bundles, err := clientFactory.ForResource(helmop.BundleGVR, true)
	if err != nil {
		return fmt.Errorf("Bundle client: %w", err)
	}
	apiHost, err := hostFromURL(cfg.ManagerAPIURL)
	if err != nil {
		return fmt.Errorf("manager API URL: %w", err)
	}

	// Discovery is allowed to every authenticated user, so checking the VPA
	// API needs no autoscaling RBAC.
	vpaEnabled := false
	if _, err := clientFactory.GVKForResource(helmop.VPAGVR); err == nil {
		vpaEnabled = true
	}

	secretController := coreFactory.Core().V1().Secret()
	configMapController := coreFactory.Core().V1().ConfigMap()
	eventController := coreFactory.Core().V1().Event()
	clusterController := provisioningFactory.Provisioning().V1().Cluster()
	machineController := capiFactory.Cluster().V1beta2().Machine()

	ctx := signals.SetupSignalContext()
	cluster.Register(ctx, clusterController, machineController, secretController, configMapController, eventController, helmOps, bundles, cluster.Options{
		OperatorNamespace:           cfg.Namespace,
		MTLSSecretName:              cfg.MTLSSecretName,
		ManagerGRPCDomain:           cfg.ManagerGRPCDomain,
		ManagerGRPCPort:             cfg.ManagerGRPCPort,
		ContainerdMirrorPort:        cfg.ContainerdMirrorPort,
		ManagerAPIHost:              apiHost,
		ManagerAPIURL:               cfg.ManagerAPIURL,
		ManagerAPICredentialsSecret: cfg.ManagerAPICredentialsSecret,
		ClusterIDFallback:           cfg.ClusterIDFallback,
		DragonflyChart: helmop.Chart{
			Repo:    cfg.DragonflyChartRepo,
			Name:    cfg.DragonflyChartName,
			Version: cfg.DragonflyChartVersion,
		},
		ExtrasChart: helmop.Chart{
			Repo:    cfg.ExtrasChartRepo,
			Name:    cfg.ExtrasChartName,
			Version: cfg.ExtrasChartVersion,
		},
		MirrorChart: helmop.Chart{
			Repo:    cfg.MirrorChartRepo,
			Name:    cfg.MirrorChartName,
			Version: cfg.MirrorChartVersion,
		},
		HostSyncChart: helmop.Chart{
			Repo:    cfg.HostSyncChartRepo,
			Name:    cfg.HostSyncChartName,
			Version: cfg.HostSyncChartVersion,
		},
		SchedulerCertChart: helmop.Chart{
			Repo:    cfg.SchedulerCertChartRepo,
			Name:    cfg.SchedulerCertChartName,
			Version: cfg.SchedulerCertChartVersion,
		},
		ExtrasIngressController:      cfg.ExtrasIngressController,
		ExtrasIngressClassName:       cfg.ExtrasIngressClassName,
		ExtrasIngressGRPCEnabled:     cfg.ExtrasIngressGRPCEnabled,
		ExtrasIngressRESTEnabled:     cfg.ExtrasIngressRESTEnabled,
		ExtrasIngressTLSSecret:       cfg.ExtrasIngressTLSSecret,
		ExtrasTraefikTransport:       cfg.ExtrasTraefikTransport,
		VPAEnabled:                   vpaEnabled,
		StaticChart:                  helmop.Chart{Repo: cfg.StaticChartRepo, Name: cfg.StaticChartName, Version: cfg.StaticChartVersion},
		StaticReleaseName:            cfg.StaticReleaseName,
		StaticClientRepo:             cfg.ClientReleaseRepo,
		StaticNydusRepo:              cfg.NydusReleaseRepo,
		StaticSnapshotterRepo:        cfg.SnapshotterReleaseRepo,
		ClientSHA256AMD64:            cfg.ClientSHA256AMD64,
		ClientSHA256ARM64:            cfg.ClientSHA256ARM64,
		NydusSHA256AMD64:             cfg.NydusSHA256AMD64,
		NydusSHA256ARM64:             cfg.NydusSHA256ARM64,
		SnapshotterSHA256AMD64:       cfg.SnapshotterSHA256AMD64,
		SnapshotterSHA256ARM64:       cfg.SnapshotterSHA256ARM64,
		SnapshotterBinarySHA256AMD64: cfg.SnapshotterBinarySHA256AMD64,
		SnapshotterBinarySHA256ARM64: cfg.SnapshotterBinarySHA256ARM64,
		StaticURL:                    cfg.NginxStaticURL,
		ClientVersion:                cfg.ClientVersion,
		NydusVersion:                 cfg.NydusVersion,
		SnapshotterVersion:           cfg.SnapshotterVersion,
	})
	var webhook *machinebootstrap.Webhook
	if os.Getenv("MACHINE_BOOTSTRAP_DISABLED") == "true" {
		slog.Info("machine bootstrap disabled by environment")
	} else {
		builder := machinebootstrap.NewBuilder(
			secretController.Cache(),
			machineController.Cache(),
			clusterController.Cache(),
			machinebootstrap.Options{
				OperatorNamespace:      cfg.Namespace,
				MTLSSecretName:         cfg.MTLSSecretName,
				ManagerGRPCDomain:      cfg.ManagerGRPCDomain,
				ManagerGRPCPort:        cfg.ManagerGRPCPort,
				StaticURL:              cfg.NginxStaticURL,
				NydusMirrorURL:         cfg.NydusMirrorURL,
				ClientVersion:          cfg.ClientVersion,
				NydusVersion:           cfg.NydusVersion,
				SnapshotterVersion:     cfg.SnapshotterVersion,
				NydusDropIn:            cfg.NydusDropIn,
				NydusSnapshotterConfig: cfg.NydusSnapshotterConfig,
			})
		if cfg.MachineBootstrapWebhook {
			webhook = machinebootstrap.NewWebhook(builder)
		} else {
			slog.Warn("machine bootstrap webhook is disabled; bootstrap Secrets will not be mutated")
		}
	}

	if err := start.All(ctx, 1, coreFactory, provisioningFactory, capiFactory); err != nil {
		return fmt.Errorf("start controllers: %w", err)
	}

	slog.Info("cluster controller running")
	if webhook == nil {
		<-ctx.Done()
		return nil
	}
	errCh := make(chan error, 1)
	go func() {
		errCh <- machinebootstrap.Serve(ctx, machinebootstrap.ServerConfig{
			ListenAddress: cfg.WebhookListenAddress,
			CertDir:       cfg.WebhookCertDir,
		}, webhook)
	}()
	select {
	case <-ctx.Done():
		return nil
	case err := <-errCh:
		if err != nil {
			return fmt.Errorf("machine bootstrap webhook: %w", err)
		}
		return nil
	}
}

func hostFromURL(raw string) (string, error) {
	parsed, err := url.Parse(raw)
	if err != nil {
		return "", err
	}
	if parsed.Hostname() == "" {
		return "", fmt.Errorf("no host in %q", raw)
	}
	return parsed.Hostname(), nil
}
