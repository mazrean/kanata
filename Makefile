.PHONY: check-toolchain bootstrap fetch-kernel build sign \
        spike-m23-census-build spike-m23-census-cap \
        build-nat-kernel fetch-nat-kernel-source \
        build-gw-image \
        build-kanata-probe \
        build-probe-test-image \
        install-dev create-cluster delete-cluster \
        gc-artifacts \
        kind-up kind-down \
        e2e-m23 e2e-m23-census \
        e2e-multinode \
        e2e-storage \
        e2e-metrics \
        test clean distclean \
        release sign-release generate-version

# ---------------------------------------------------------------------------
# Toolchain
# ---------------------------------------------------------------------------
# Baseline toolchain: Xcode 26.5 (Swift 6.3 + macOS 26 SDK + Testing.framework).
# For CLT-only environments, pass DEVELOPER_DIR=/Library/Developer/CommandLineTools as an env var
# (note: swift test also requires additional search paths for Testing.framework).

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
ARTIFACTS_DIR    := .artifacts
KERNEL_DIR       := $(ARTIFACTS_DIR)/kernel
KERNEL_DEST      := $(KERNEL_DIR)/vmlinux
KERNEL_ARCHIVE   := $(ARTIFACTS_DIR)/kata-static-3.17.0-arm64.tar.xz
KERNEL_URL       := https://github.com/kata-containers/kata-containers/releases/download/3.17.0/kata-static-3.17.0-arm64.tar.xz
KERNEL_SHA256    := 647c7612e6edf789d5e14698c48c99d8bac15ad139ffaa1c8bb7d229f748d181
KERNEL_INNER     := ./opt/kata/share/kata-containers/vmlinux.container

# NAT kernel (linux-6.18.5, based on containerization's config-arm64 + Dockerfile)
# build-nat-kernel requires Docker; fetch-nat-kernel-source does not.
NAT_KERNEL_VERSION  := 6.18.5
NAT_KERNEL_ARCHIVE  := $(ARTIFACTS_DIR)/linux-$(NAT_KERNEL_VERSION).tar.xz
NAT_KERNEL_URL      := https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-$(NAT_KERNEL_VERSION).tar.xz
NAT_KERNEL_SHA256   := 189d1f409cef8d0d234210e04595172df392f8cb297e14b447ed95720e2fd940
NAT_KERNEL_DIR      := $(ARTIFACTS_DIR)/nat-kernel
NAT_KERNEL_DEST     := $(NAT_KERNEL_DIR)/vmlinux
# Kernel build resources from the containerization checkout
CTRZ_KERNEL_DIR     := .build/checkouts/containerization/kernel
# Docker image name (used by build-nat-kernel)
NAT_BUILD_IMAGE     := kanata-kernel-build:$(NAT_KERNEL_VERSION)

# Gateway container image (G8: alpine:3.21 with nftables/iproute2/netcat-openbsd baked in)
GW_IMAGE_DIR        := $(ARTIFACTS_DIR)/gw-image
GW_DOCKERFILE       := images/gateway/Dockerfile
# Match the OCI Layout tag annotation expected by store.load()
GW_IMAGE_REF        := docker.io/kanata/gateway:latest

# CLT (non-Xcode) swift build outputs to .build/arch-apple-macosx/{debug,release}
BUILD_DIR        := .build/$(shell uname -m)-apple-macosx/debug
RELEASE_DIR      := .build/$(shell uname -m)-apple-macosx/release

# kanata-probe static ARM64 binary (injected into Pod VMs via virtiofs)
KANATA_PROBE_DIR  := .build/kanata-probe
KANATA_PROBE_DEST := $(KANATA_PROBE_DIR)/kanata-probe
KANATA_PROBE_SRC  := tools/kanata-probe

# probe-test OCI image (distroless + static echo-server)
PROBE_TEST_IMAGE_DIR  := $(ARTIFACTS_DIR)/probe-test-image
PROBE_TEST_IMAGE_REF  := docker.io/kanata/probe-test:latest
PROBE_TEST_DOCKERFILE := images/probe-test
ENTITLEMENTS     := signing/vm.entitlements

# Binaries that need VM entitlements (add to this list as spike targets are added)
VM_BINARIES      := kanata spike-m23-vmnet-census

# kanata launchd plist
KANATA_SERVICE   := io.kanata.kanata
KANATA_PLIST     := $(HOME)/Library/LaunchAgents/$(KANATA_SERVICE).plist

# Developer binary installation directory (must be in PATH)
DEV_INSTALL_DIR  ?= /usr/local/bin

# kanata-probe installation directory (matches brew layout: <kanata-binary-parent>/../share/kanata/probe)
DEV_PROBE_DIR    := $(DEV_INSTALL_DIR)/../share/kanata/probe

# Default cluster name for create-cluster / delete-cluster
CLUSTER          ?= dev

KIND_CLUSTER     := kanata-dev
KIND_CONFIG      := e2e/kind/cluster.yaml

# ---------------------------------------------------------------------------
# check-toolchain: require macOS 26+, Swift 6.2+, arm64, mise
# ---------------------------------------------------------------------------
check-toolchain:
	@echo "==> Checking toolchain requirements"
	@arch=$$(uname -m); \
	if [ "$$arch" != "arm64" ]; then \
		echo "ERROR: arm64 required, got $$arch"; exit 1; \
	fi
	@sw_vers_str=$$(sw_vers -productVersion); \
	major=$$(echo "$$sw_vers_str" | cut -d. -f1); \
	if [ "$$major" -lt 26 ] 2>/dev/null; then \
		echo "ERROR: macOS 26 (Tahoe) or later required, got $$sw_vers_str"; \
		echo "  -> Install Xcode 26 and upgrade macOS"; \
		exit 1; \
	fi; \
	echo "  macOS $$sw_vers_str OK"
	@swift_ver=$$(swift --version 2>/dev/null | sed -n 's/.*Apple Swift version \([0-9][0-9.]*\).*/\1/p' | head -1); \
	if [ -z "$$swift_ver" ]; then \
		echo "ERROR: swift not found. Install Xcode 26."; exit 1; \
	fi; \
	major=$$(echo "$$swift_ver" | cut -d. -f1); \
	minor=$$(echo "$$swift_ver" | cut -d. -f2); \
	if [ "$$major" -lt 6 ] || { [ "$$major" -eq 6 ] && [ "$$minor" -lt 2 ]; }; then \
		echo "ERROR: Swift 6.2+ required, got $$swift_ver"; \
		echo "  -> Install Xcode 26 and run: sudo xcode-select -s /Applications/Xcode26.app"; \
		exit 1; \
	fi; \
	echo "  Swift $$swift_ver OK"
	@if ! command -v mise >/dev/null 2>&1; then \
		echo "ERROR: mise not found."; \
		echo "  -> Install: curl https://mise.run | sh"; \
		exit 1; \
	fi; \
	echo "  mise $$(mise --version 2>/dev/null | head -1) OK"
	@echo "==> Toolchain OK"

# ---------------------------------------------------------------------------
# bootstrap: mise install + fetch-kernel
# ---------------------------------------------------------------------------
bootstrap: fetch-kernel
	@echo "==> Installing mise tools"
	mise install
	@echo "==> Bootstrap complete"

# ---------------------------------------------------------------------------
# fetch-kernel: download kata 3.17.0 kernel and pin sha256
# ---------------------------------------------------------------------------
fetch-kernel: $(KERNEL_DEST)

$(KERNEL_DEST): $(KERNEL_ARCHIVE)
	@echo "==> Extracting kernel"
	@mkdir -p $(KERNEL_DIR)
	@tmp_dir=$$(mktemp -d); \
	tar -xJf $(KERNEL_ARCHIVE) --strip-components=0 -C "$$tmp_dir" \
	    --wildcards "./opt/kata/share/kata-containers/vmlinux*" 2>/dev/null || \
	tar -xJf $(KERNEL_ARCHIVE) --strip-components=0 -C "$$tmp_dir" \
	    "./opt/kata/share/kata-containers/vmlinux.container" \
	    "./opt/kata/share/kata-containers/vmlinux-6.12.28-153"; \
	inner="$$tmp_dir/opt/kata/share/kata-containers/vmlinux.container"; \
	if [ -L "$$inner" ]; then \
	    real="$$tmp_dir/opt/kata/share/kata-containers/$$(readlink $$inner)"; \
	    cp "$$real" $(KERNEL_DEST); \
	else \
	    cp "$$inner" $(KERNEL_DEST); \
	fi; \
	rm -rf "$$tmp_dir"
	@echo "==> Kernel at $(KERNEL_DEST)"

$(KERNEL_ARCHIVE):
	@echo "==> Downloading kata kernel archive (~170 MB, may take a while)"
	@mkdir -p $(ARTIFACTS_DIR)
	@curl -fL -o $(KERNEL_ARCHIVE).tmp "$(KERNEL_URL)"
	@echo "==> Verifying sha256"
	@actual=$$(shasum -a 256 $(KERNEL_ARCHIVE).tmp | awk '{print $$1}'); \
	if [ "$$actual" != "$(KERNEL_SHA256)" ]; then \
		echo "ERROR: sha256 mismatch: expected $(KERNEL_SHA256) got $$actual"; \
		rm -f $(KERNEL_ARCHIVE).tmp; exit 1; \
	fi
	@mv $(KERNEL_ARCHIVE).tmp $(KERNEL_ARCHIVE)
	@echo "==> Archive OK"

# ---------------------------------------------------------------------------
# build: swift build + codesign VM binaries
# ---------------------------------------------------------------------------
build:
	@echo "==> Building (requires Xcode 26 / Swift 6.2+)"
	swift build
	@$(MAKE) sign

# ---------------------------------------------------------------------------
# sign: codesign all VM-capable binaries with virtualization entitlement
# ---------------------------------------------------------------------------
sign:
	@echo "==> Signing VM binaries"
	@for bin in $(VM_BINARIES); do \
		path="$(BUILD_DIR)/$$bin"; \
		if [ -f "$$path" ]; then \
			codesign --force --sign - --entitlements $(ENTITLEMENTS) "$$path"; \
			echo "  signed $$path"; \
		else \
			echo "  skip $$path (not found)"; \
		fi; \
	done

# ---------------------------------------------------------------------------
# spike-m23-census: M23 vmnet reservation model measurement spike
#
# Switch between 3 measurements via subcommand: cap / one-ref-many / serialization-cost
# Builds under a separate scratch-path (/tmp/kanata-m23-build) to avoid root-owned .build debris.
#
# IMPORTANT: one-ref-many / cap (with large max) consume real VMs and reservations.
#            If exhausted or SIGKILL'd, vmnet reservations persist until reboot. Start with small values.
# ---------------------------------------------------------------------------
M23_SCRATCH      := /tmp/kanata-m23-build
M23_RELEASE_DIR  := $(M23_SCRATCH)/$(shell uname -m)-apple-macosx/release
M23_BIN          := $(M23_RELEASE_DIR)/spike-m23-vmnet-census

# spike-m23-census-build: build + sign only (no hardware execution)
spike-m23-census-build:
	@echo "==> Building spike-m23-vmnet-census (release, scratch=$(M23_SCRATCH))"
	swift build --scratch-path $(M23_SCRATCH) --product spike-m23-vmnet-census -c release
	codesign --force --sign - --entitlements $(ENTITLEMENTS) $(M23_BIN)
	@echo "==> Signed: $(M23_BIN)"
	@echo ""
	@echo "Examples (cap is a lightweight dry-run; one-ref-many starts VMs -- watch for exhaustion):"
	@echo "  $(M23_BIN) cap --max 3"
	@echo "  $(M23_BIN) one-ref-many --vms 3 --artifacts-dir $(ARTIFACTS_DIR)"
	@echo "  $(M23_BIN) serialization-cost --count 3 --probe-budget 40  # budget must exceed vmnet limit of 32"

# spike-m23-census-cap: lightweight cap census only (--max small, no VM startup)
# Override CAP_MAX (default 3). Runs only the low-exhaustion-risk measurement.
CAP_MAX ?= 3
spike-m23-census-cap: spike-m23-census-build
	@echo "==> Running cap census (--max $(CAP_MAX), no VM startup)"
	$(M23_BIN) cap --max $(CAP_MAX)

# ---------------------------------------------------------------------------
# NAT kernel build: linux-6.18.5 + containerization's config-arm64
#
# Steps:
#   1. fetch-nat-kernel-source  — fetch kernel source (no Docker required)
#   2. build-nat-kernel         — build the kernel using a Docker builder image
#
# The containerization Makefile uses the `container` CLI; here we substitute docker.
# Dockerfile and build.sh / config-arm64 are used as-is from the containerization checkout.
# Output: $(NAT_KERNEL_DEST) = .artifacts/nat-kernel/vmlinux
# ---------------------------------------------------------------------------

# Step 1: Download kernel source (no Docker required; can be run as a pre-step)
fetch-nat-kernel-source: $(NAT_KERNEL_ARCHIVE)

$(NAT_KERNEL_ARCHIVE):
	@echo "==> Downloading linux-$(NAT_KERNEL_VERSION) source (~150 MB)"
	@mkdir -p $(ARTIFACTS_DIR)
	@curl -fL -o $(NAT_KERNEL_ARCHIVE).tmp "$(NAT_KERNEL_URL)"
	@echo "==> Verifying sha256"
	@actual=$$(shasum -a 256 $(NAT_KERNEL_ARCHIVE).tmp | awk '{print $$1}'); \
	if [ "$$actual" != "$(NAT_KERNEL_SHA256)" ]; then \
		echo "ERROR: sha256 mismatch: expected $(NAT_KERNEL_SHA256) got $$actual"; \
		rm -f $(NAT_KERNEL_ARCHIVE).tmp; exit 1; \
	fi
	@mv $(NAT_KERNEL_ARCHIVE).tmp $(NAT_KERNEL_ARCHIVE)
	@echo "==> Source archive OK: $(NAT_KERNEL_ARCHIVE)"

# Step 2: Build a Docker builder image and compile the kernel
# Note: Docker daemon must be running.
#       The containerization Makefile uses the `container` CLI; substituted here with docker:
#         container build  → docker build
#         container run    → docker run
#         --cwd /kernel    → -w /kernel (working directory for docker run)
#       Other flags (--rm, -v, --env) are compatible with docker as-is.
#       build.sh and config-arm64 are referenced directly from the containerization checkout.
build-nat-kernel: $(NAT_KERNEL_DEST)

$(NAT_KERNEL_DEST): $(NAT_KERNEL_ARCHIVE)
	@echo "==> Building NAT kernel (linux-$(NAT_KERNEL_VERSION))"
	@echo "==> Docker required: please ensure the daemon is running"
	@docker info >/dev/null 2>&1 || (echo "ERROR: Docker daemon is not running"; exit 1)
	@mkdir -p $(NAT_KERNEL_DIR)
	@echo "==> Step 1: Building builder image ($(NAT_BUILD_IMAGE))"
	docker build \
		$(CTRZ_KERNEL_DIR)/image \
		-f $(CTRZ_KERNEL_DIR)/image/Dockerfile \
		-t $(NAT_BUILD_IMAGE)
	@echo "==> Step 2: Compiling kernel (running build.sh inside Docker container)"
	@# Copy source.tar.xz into the kernel/ directory as the build context
	@cp $(NAT_KERNEL_ARCHIVE) $(CTRZ_KERNEL_DIR)/source.tar.xz
	docker run \
		--cpus $$(nproc 2>/dev/null || sysctl -n hw.ncpu) \
		--rm \
		-v $(abspath $(CTRZ_KERNEL_DIR)):/kernel \
		--env LOCALVERSION=-kanata-nat \
		-w /kernel \
		$(NAT_BUILD_IMAGE) \
		/bin/bash -c "./build.sh"
	@echo "==> Copying vmlinux to $(NAT_KERNEL_DEST)"
	@cp $(CTRZ_KERNEL_DIR)/vmlinux $(NAT_KERNEL_DEST)
	@rm -f $(CTRZ_KERNEL_DIR)/source.tar.xz $(CTRZ_KERNEL_DIR)/vmlinux
	@echo "==> NAT kernel built: $(NAT_KERNEL_DEST)"

# ---------------------------------------------------------------------------
# build-gw-image: build the gateway container image and output it as an OCI Layout to .artifacts/gw-image/
#
# Requirements: Docker daemon must be running.
# Output: $(GW_IMAGE_DIR)/ (OCI Layout — readable directly by store.load(from:))
# Image ref: docker.io/kanata/gateway:latest (matches GatewayVM.gwImage)
#
# docker buildx build --output type=oci writes an OCI Image Layout directly to the directory.
# AnnotationKeys.openContainersImageName is populated from --tag, so store.load() can resolve the name.
# ---------------------------------------------------------------------------
build-gw-image:
	@echo "==> Building gw container image ($(GW_IMAGE_REF))"
	@docker info >/dev/null 2>&1 || (echo "ERROR: Docker daemon is not running"; exit 1)
	@# The default docker driver does not support OCI export; use the docker-container builder
	@docker buildx inspect oci-builder >/dev/null 2>&1 || \
		docker buildx create --name oci-builder --driver docker-container
	@# Output to an OCI Layout tar, then extract
	@rm -rf $(GW_IMAGE_DIR) $(GW_IMAGE_DIR).tar
	@mkdir -p $(GW_IMAGE_DIR)
	docker buildx build \
		--builder oci-builder \
		--platform linux/arm64 \
		--tag $(GW_IMAGE_REF) \
		--output type=oci,dest=$(GW_IMAGE_DIR).tar \
		-f $(GW_DOCKERFILE) \
		images/gateway
	@tar -xf $(GW_IMAGE_DIR).tar -C $(GW_IMAGE_DIR)
	@rm -f $(GW_IMAGE_DIR).tar
	@echo "==> gw image built: $(GW_IMAGE_DIR)"

# ---------------------------------------------------------------------------
# build-kanata-probe: static ARM64 Go binary for in-VM probe execution
#
# Injected into Pod VMs via virtiofs and invoked via execInContainer.
# CGO_ENABLED=0 GOOS=linux GOARCH=arm64 ensures a fully static single file.
# Uses only stdlib: net/http, net, crypto/tls, os.
# ---------------------------------------------------------------------------
build-kanata-probe:
	@echo "==> Building kanata-probe (static ARM64)"
	@mkdir -p $(KANATA_PROBE_DIR)
	cd $(KANATA_PROBE_SRC) && \
	CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build \
		-ldflags '-s -w' \
		-o $(abspath $(KANATA_PROBE_DEST)) \
		.
	@echo "==> kanata-probe built: $(KANATA_PROBE_DEST)"

# ---------------------------------------------------------------------------
# build-probe-test-image: distroless + static echo-server OCI image
#
# Contains only the static echo-server binary (HTTP :8080, TCP :8081).
# No sh/curl/nc/printf — used to prove kanata-probe drives probes independently
# of container-resident tools.
#
# Requires: docker with buildx + linux/arm64 emulation (or native arm64 host).
# Output: $(PROBE_TEST_IMAGE_DIR)/ (OCI layout) + $(PROBE_TEST_IMAGE_DIR).tar
# ---------------------------------------------------------------------------
build-probe-test-image:
	@echo "==> Building probe-test image (distroless ARM64)"
	@mkdir -p $(PROBE_TEST_IMAGE_DIR)
	docker buildx build --platform linux/arm64 \
		-t $(PROBE_TEST_IMAGE_REF) \
		--output type=oci,dest=$(PROBE_TEST_IMAGE_DIR).tar \
		$(PROBE_TEST_DOCKERFILE)/
	@mkdir -p $(PROBE_TEST_IMAGE_DIR)
	tar -xf $(PROBE_TEST_IMAGE_DIR).tar -C $(PROBE_TEST_IMAGE_DIR)
	@rm -f $(PROBE_TEST_IMAGE_DIR).tar
	@echo "==> probe-test image built: $(PROBE_TEST_IMAGE_DIR)"

# ---------------------------------------------------------------------------
# kind cluster
# ---------------------------------------------------------------------------
kind-up:
	@echo "==> Creating kind cluster $(KIND_CLUSTER)"
	kind create cluster --name $(KIND_CLUSTER) --config $(KIND_CONFIG)

kind-down:
	@echo "==> Deleting kind cluster $(KIND_CLUSTER)"
	kind delete cluster --name $(KIND_CLUSTER)

# ---------------------------------------------------------------------------
# test
# ---------------------------------------------------------------------------
# In CLT-only environments, Testing.framework lives under
# /Library/Developer/CommandLineTools/Library/Developer/{Frameworks,usr/lib},
# so we pass the extra search paths and rpath only when DEVELOPER_DIR is set to CLT.
ifeq ($(DEVELOPER_DIR),/Library/Developer/CommandLineTools)
SWIFT_TESTING_FLAGS := \
  -Xswiftc -F/Library/Developer/CommandLineTools/Library/Developer/Frameworks \
  -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
  -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/usr/lib
else
SWIFT_TESTING_FLAGS :=
endif

test:
	@echo "==> Running tests (requires Xcode 26+ / Swift 6.2+)"
	swift test $(SWIFT_TESTING_FLAGS)

# ---------------------------------------------------------------------------
# install-dev: install build artifacts to the development path
#
# Does not register with launchd. Use make create-cluster to start a cluster.
#
# Usage:
#   make install-dev                        # install to /usr/local/bin
#   make install-dev DEV_INSTALL_DIR=~/.local/bin
# ---------------------------------------------------------------------------
install-dev: build build-kanata-probe sign
	@echo "==> Installing dev binaries to $(DEV_INSTALL_DIR)"
	@mkdir -p "$(DEV_INSTALL_DIR)"
	@for bin in kanata; do \
		src="$(BUILD_DIR)/$$bin"; \
		if [ -f "$$src" ]; then \
			install -m 755 "$$src" "$(DEV_INSTALL_DIR)/$$bin"; \
			echo "  installed $(DEV_INSTALL_DIR)/$$bin"; \
		else \
			echo "  skip $$bin (not found in $(BUILD_DIR))"; \
		fi; \
	done
	@if [ -f "$(KANATA_PROBE_DEST)" ]; then \
		install -d "$(DEV_PROBE_DIR)"; \
		install -m 755 "$(KANATA_PROBE_DEST)" "$(DEV_PROBE_DIR)/kanata-probe"; \
		echo "  installed $(DEV_PROBE_DIR)/kanata-probe"; \
	else \
		echo "  skip kanata-probe (not found in $(KANATA_PROBE_DIR))"; \
	fi
	@echo "==> Done -- run 'kanata create cluster $(CLUSTER)' to create a cluster"

# ---------------------------------------------------------------------------
# create-cluster / delete-cluster: cluster lifecycle management
#
# kanata create cluster <name> generates the per-cluster plist and bootstraps launchd
# (ADR-0021 §C-2). The Makefile itself never generates any plist.
#
# Usage:
#   make create-cluster              # create cluster with CLUSTER=dev
#   make create-cluster CLUSTER=staging
#   make delete-cluster              # delete CLUSTER=dev
#   make delete-cluster CLUSTER=staging
#
# Prerequisite: make install-dev must have run and 'kanata' must exist under DEV_INSTALL_DIR.
# ---------------------------------------------------------------------------
create-cluster: install-dev
	@echo "==> Creating cluster: $(CLUSTER)"
	@if [ "$$(id -u)" = "0" ] && [ -n "$$SUDO_USER" ]; then \
		echo "  (dropping privileges to $$SUDO_USER for cluster creation)"; \
		sudo -u "$$SUDO_USER" -H "$(DEV_INSTALL_DIR)/kanata" create cluster "$(CLUSTER)"; \
	else \
		"$(DEV_INSTALL_DIR)/kanata" create cluster "$(CLUSTER)"; \
	fi

delete-cluster:
	@echo "==> Deleting cluster: $(CLUSTER)"
	@if [ "$$(id -u)" = "0" ] && [ -n "$$SUDO_USER" ]; then \
		echo "  (dropping privileges to $$SUDO_USER for cluster deletion)"; \
		sudo -u "$$SUDO_USER" -H "$(DEV_INSTALL_DIR)/kanata" delete cluster "$(CLUSTER)" --force; \
	else \
		"$(DEV_INSTALL_DIR)/kanata" delete cluster "$(CLUSTER)" --force; \
	fi

# ---------------------------------------------------------------------------
# e2e-m23: M23 acceptance tests (vmnet aggregated per cluster + dual-cluster concurrency verification)
#
# Prerequisites:
#   - make build completed (M23 plan A: pod-host per-cluster integration implemented and signed)
#   - kanata is entitlement-signed and runs under launchd gui/<uid> without sudo (in-process pod-host)
#   - vmnet has sufficient reservation headroom (exhaustion error 1001 requires a reboot to clear)
#
# Test scenarios:
#   T0: prerequisite check + leftover cluster cleanup + kubeconfig backup
#   T1: create dev cluster (BLOCK until CP is ready)
#   T2: create test cluster (verify dev is still alive after the second cluster is created)
#   T3: comprehensive dual-cluster concurrency check
#   T4: verify no vmnet exhaustion (1001/VMNET_FAILURE)
#   T5: create→delete→create regression on both dev and test (no reboot)
#   T6: explicit deletion → verify context is removed
#
# Environment variables:
#   KANATA_E2E_HARDWARE=1   required (explicit opt-in because VMs and launchd are needed)
#   CENSUS_BIN              (optional) spike-m23-vmnet-census binary; headroom measured only when set
#   VMNET_HEADROOM_MIN      (optional) headroom assertion threshold (default 20)
#   CP_BOOT_TIMEOUT         (optional) timeout in seconds for create cluster (default 300)
#
# WARNING: Never use SIGKILL. Use SIGTERM to prevent vmnet reservation leaks.
# ---------------------------------------------------------------------------
e2e-m23: build
	@echo "==> e2e-m23: M23 multicluster-vmnet acceptance tests (hardware required)"
	KANATA_E2E_HARDWARE=1 bash e2e/e2e-m23-multicluster-vmnet.sh

# e2e-m23-census: build the census binary, then run e2e-m23 with quantitative headroom assertions
# Automatically passes spike-m23-vmnet-census as CENSUS_BIN.
e2e-m23-census: build spike-m23-census-build
	@echo "==> e2e-m23-census: running M23 acceptance tests with census"
	KANATA_E2E_HARDWARE=1 CENSUS_BIN=$(M23_BIN) bash e2e/e2e-m23-multicluster-vmnet.sh

# ---------------------------------------------------------------------------
# e2e-multinode — ADR-0023 N-15: multi-node acceptance tests
#
# Verification gates:
#   T1: create cluster --config 3node.yaml → 3 Nodes Ready (control-plane + 2 workers)
#   T2: schedule pods to each worker via nodeSelector → Running, logs/exec pass
#   T3: cross-node pod-to-pod communication PASS
#   T4: ClusterIP Service resolvable and reachable from pods on each node
#   T5: single-node backward compatibility (--config omitted) + existing CP Running
#
# Prerequisites:
#   - make build completed + entitlement-signed kanata binary
#   - KANATA_E2E_HARDWARE=1 (hardware required: VMs + launchd)
#
# Environment variables:
#   KANATA_E2E_HARDWARE=1   required
#   CP_BOOT_TIMEOUT         (optional) create cluster timeout in seconds (default 300)
#   POD_READY_TIMEOUT       (optional) pod Running wait timeout in seconds (default 120)
#   CLUSTER_NAME            (optional) test cluster name (default multinode-e2e)
#   COMPAT_CLUSTER          (optional) backward-compat test cluster name (default compat-e2e)
# ---------------------------------------------------------------------------
e2e-multinode: build
	@echo "==> e2e-multinode: ADR-0023 multi-node acceptance tests (hardware required)"
	KANATA_E2E_HARDWARE=1 bash e2e/e2e-multinode.sh

# ---------------------------------------------------------------------------
# e2e-storage — M26: host-path default StorageClass + dynamic PVC + etcd persistence
#
# Verification gates:
#   T0: Prerequisites check + stale cluster cleanup + kubeconfig backup + cluster creation
#   T1: Default StorageClass "standard" exists and is annotated as default
#   T2: Dynamic PVC provisioning (storageClassName omitted → defaults to standard) → Bound + hostPath PV
#   T3: Pod (virtual-kubelet) mounts PVC and writes a file to /data/marker
#   T4: Data persists across Pod lifecycles (reader Pod on same PVC finds the file)
#   T5: PVC deletion cascades to PV deletion (reclaimPolicy=Delete)
#   T6: etcd persistence across run-node restart (launchctl kickstart -k)
#         ConfigMap survives restart; kube-system/etcd-data PVC remains Bound
#
# Optional overrides:
#   CLUSTER_NAME            test cluster name (default: storage-e2e)
#   POD_READY_TIMEOUT       seconds for pod Running/Succeeded (default: 180)
#   PVC_BIND_TIMEOUT        seconds for PVC Bound (default: 60)
#   NODE_RESTART_TIMEOUT    seconds for apiserver recovery after restart (default: 300)
# ---------------------------------------------------------------------------
e2e-storage: build
	@echo "==> e2e-storage: M26 storage + etcd persistence acceptance tests (hardware required)"
	KANATA_E2E_HARDWARE=1 bash e2e/e2e-storage.sh

# ---------------------------------------------------------------------------
# e2e-metrics — metrics-server + namespace-deletion acceptance test
#
# Guards the fix that adds a static route in the kube-apiserver microVM so it
# can reach Service ClusterIPs, making v1beta1.metrics.k8s.io Available=True.
# Before the fix `kubectl top` was broken and all namespace deletions got stuck
# Terminating due to the namespace controller's discovery step failing.
#
# Configurable timeouts (defaults in parentheses):
#   METRICS_API_TIMEOUT     seconds for APIService Available=True (default: 180)
#   TOP_TIMEOUT             seconds for top nodes/pods data ready (default: 180)
#   NS_DELETE_TIMEOUT       seconds for namespace to disappear (default: 120)
# ---------------------------------------------------------------------------
e2e-metrics: build
	@echo "==> e2e-metrics: metrics-server + namespace-deletion acceptance tests (hardware required)"
	KANATA_E2E_HARDWARE=1 bash e2e/e2e-metrics.sh

# ---------------------------------------------------------------------------
# gc-artifacts — purge offline rootfs .img files (intermediate between clean and distclean)
# ---------------------------------------------------------------------------
# Skipped for safety if kanata is running. Intended for manual cleanup.
gc-artifacts:
	@echo "==> gc-artifacts: deleting .artifacts/rootfs/*.img"
	@find $(ARTIFACTS_DIR)/rootfs -maxdepth 1 -name '*.img' -print -delete 2>/dev/null || true
	@echo "==> gc-artifacts: done"

# ---------------------------------------------------------------------------
# release: assemble the release tarball (ADR-0015)
#
# Usage:
#   make release KANATA_VERSION=v0.1.0
#
# KANATA_VERSION is passed as an env var from CI.
# When unset, falls back to git describe with a default of v0.0.0-dev.
#
# Dependencies:
#   build-kanata-probe  — .build/kanata-probe/kanata-probe
#   build-nat-kernel    — .artifacts/nat-kernel/vmlinux (requires Docker)
#   build-gw-image      — .artifacts/gw-image/ (requires Docker)
#   fetch-kernel        — .artifacts/kernel/vmlinux
#   sign-release        — ad-hoc signing of RELEASE_DIR binaries
# ---------------------------------------------------------------------------

# Version string: CI env var > git tag > fallback
KANATA_VERSION ?= $(shell git describe --tags --match 'v*' --abbrev=0 2>/dev/null || echo v0.0.0-dev)

release: build-kanata-probe build-nat-kernel build-gw-image fetch-kernel
	@echo "==> Building release binaries (swift build -c release)"
	swift build -c release
	@$(MAKE) sign-release
	@echo "==> Running bundle.sh (version=$(KANATA_VERSION))"
	@bash scripts/bundle.sh $(KANATA_VERSION) $(RELEASE_DIR)

# sign-release: apply ad-hoc signatures to VM binaries in the release build.
# Kept separate from the existing sign target (which targets debug) to prevent missing signatures in release.
sign-release:
	@echo "==> Signing release VM binaries"
	@for bin in $(VM_BINARIES); do \
		path="$(RELEASE_DIR)/$$bin"; \
		if [ -f "$$path" ]; then \
			codesign --force --sign - --entitlements $(ENTITLEMENTS) "$$path"; \
			echo "  signed $$path"; \
		else \
			echo "  skip $$path (not found)"; \
		fi; \
	done

# generate-version: generate Sources/kanata/Version.swift (called before swift build).
# Usage: make generate-version KANATA_VERSION=v0.1.0
generate-version:
	@echo "==> Generating Sources/kanata/Version.swift (version=$(KANATA_VERSION))"
	@printf 'enum KanataVersion {\n    static let current = "%s"\n}\n' "$(KANATA_VERSION)" > Sources/kanata/Version.swift
	@echo "==> Version.swift generated"

# ---------------------------------------------------------------------------
# clean / distclean
# ---------------------------------------------------------------------------
clean:
	swift package clean

distclean: clean
	rm -rf $(ARTIFACTS_DIR)
