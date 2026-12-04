IMAGE ?= ghcr.io/gorizond/d7y-cattle-operator
TAG ?= dev

.PHONY: build docker-build test docker-test lint helm-lint helm-template chart-test

# Docker is the source of truth for builds and tests.
build: docker-build

docker-build:
	docker build -t $(IMAGE):$(TAG) .

test: docker-test

docker-test:
	docker build --target test -t $(IMAGE):test .
	docker run --rm $(IMAGE):test go test ./...

lint:
	docker build --target test -t $(IMAGE):test .
	docker run --rm $(IMAGE):test go vet ./...

# Every chart checked into charts/ is linted. The external enapter/keydb chart
# is pinned by the operator; see README.md.
helm-lint:
	helm lint charts/*

helm-template:
	helm template d7y-cattle-operator charts/d7y-cattle-operator
	helm template d7y-cattle-operator charts/d7y-cattle-operator --set webhook.enabled=true
	helm template dragonfly-extras charts/dragonfly-extras --set ingress.enabled=true --set vpa.enabled=true --api-versions autoscaling.k8s.io/v1
	helm template p2p-static charts/p2p-static --values scripts/testdata/p2p-static-operator-values.yaml
	helm template p2p-host-sync charts/p2p-host-sync --values scripts/testdata/p2p-host-sync-operator-values.yaml --set 'schedulerIPs[0]=203.0.113.10:8002'
	helm template c1-p2p-scheduler-cert charts/p2p-scheduler-cert --values scripts/testdata/p2p-scheduler-cert-values.yaml
	helm template containerd-mirror charts/containerd-mirror

chart-test:
	bash scripts/test-extras-ingress.sh
	bash scripts/test-fork-chart-tls.sh
	bash scripts/test-p2p-static.sh
	bash scripts/test-p2p-host-sync.sh
	bash scripts/test-nydus-scheduler-reload.sh
	bash scripts/test-p2p-scheduler-cert.sh
