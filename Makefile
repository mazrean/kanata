.PHONY: check-toolchain bootstrap fetch-kernel build sign \
        spike-m23-census-build spike-m23-census-cap \
        build-nat-kernel fetch-nat-kernel-source \
        build-gw-image \
        build-kanata-probe \
        build-probe-test-image \
        two-shim \
        install-dev create-cluster delete-cluster \
        shim-smoke \
        gc-artifacts \
        kind-up kind-down \
        e2e-m23 e2e-m23-census \
        test clean distclean \
        release sign-release generate-version

# ---------------------------------------------------------------------------
# Toolchain
# ---------------------------------------------------------------------------
# 基準ツールチェーンは Xcode 26.5(Swift 6.3 + macOS 26 SDK + Testing.framework)。
# CLT のみの環境で使う場合は DEVELOPER_DIR=/Library/Developer/CommandLineTools を
# 環境変数で渡す(ただし swift test には Testing.framework の検索パス追加が必要)。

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

# NAT カーネル (linux-6.18.5, containerization 付属の config-arm64 + Dockerfile ベース)
# build-nat-kernel は Docker が復旧してから実行する。fetch-nat-kernel-source は Docker 不要。
NAT_KERNEL_VERSION  := 6.18.5
NAT_KERNEL_ARCHIVE  := $(ARTIFACTS_DIR)/linux-$(NAT_KERNEL_VERSION).tar.xz
NAT_KERNEL_URL      := https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-$(NAT_KERNEL_VERSION).tar.xz
NAT_KERNEL_SHA256   := 189d1f409cef8d0d234210e04595172df392f8cb297e14b447ed95720e2fd940
NAT_KERNEL_DIR      := $(ARTIFACTS_DIR)/nat-kernel
NAT_KERNEL_DEST     := $(NAT_KERNEL_DIR)/vmlinux
# containerization チェックアウト内の kernel ビルドリソース
CTRZ_KERNEL_DIR     := .build/checkouts/containerization/kernel
# Docker イメージ名 (build-nat-kernel が使用)
NAT_BUILD_IMAGE     := kanata-kernel-build:$(NAT_KERNEL_VERSION)

# gw コンテナイメージ (G8: alpine:3.21 + nftables/iproute2/netcat-openbsd 焼込み)
GW_IMAGE_DIR        := $(ARTIFACTS_DIR)/gw-image
GW_DOCKERFILE       := images/gateway/Dockerfile
# store.load() が期待する OCI Layout の tag annotation に合わせる
GW_IMAGE_REF        := docker.io/kanata/gateway:latest

# CLT(非 Xcode)での swift build は .build/arch-apple-macosx/{debug,release} に出力する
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

# kanata-netd launchd plist
NETD_SERVICE     := io.kanata.netd
# 注意: netd を SIGKILL すると vmnet のサブネット予約がシステム側に残留する
# (再起動まで解放されない)。その場合はサブネットを変えて復旧する。192.168.200.0 は
# 2026-06-13 の SIGKILL 事故でリーク済み。
NETD_SUBNET      := 192.168.210.0
NETD_MASK        := 255.255.255.0

# 開発者向けバイナリインストール先 (PATH に含まれている必要がある)
DEV_INSTALL_DIR  ?= /usr/local/bin

# kanata-probe のインストール先 (brew レイアウトと同じ <kanataバイナリの親>/../share/kanata/probe)
DEV_PROBE_DIR    := $(DEV_INSTALL_DIR)/../share/kanata/probe

# create-cluster / delete-cluster で使うクラスタ名デフォルト値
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
# spike-m23-census: M23 vmnet 予約モデルの実測 spike
#
# 3 測定をサブコマンドで切替: cap / one-ref-many / serialization-cost
# 別 scratch-path (/tmp/kanata-m23-build) でビルドして root 所有 .build 残骸を回避。
#
# 重要: one-ref-many / cap(大 max) は実機で VM・予約を消費する。枯渇/SIGKILL すると
#       vmnet 予約がシステムに残留し reboot まで解放されない。値は小さく始めること。
# ---------------------------------------------------------------------------
M23_SCRATCH      := /tmp/kanata-m23-build
M23_RELEASE_DIR  := $(M23_SCRATCH)/$(shell uname -m)-apple-macosx/release
M23_BIN          := $(M23_RELEASE_DIR)/spike-m23-vmnet-census

# spike-m23-census-build: ビルド + 署名のみ (実機実行なし)
spike-m23-census-build:
	@echo "==> Building spike-m23-vmnet-census (release, scratch=$(M23_SCRATCH))"
	swift build --scratch-path $(M23_SCRATCH) --product spike-m23-vmnet-census -c release
	codesign --force --sign - --entitlements $(ENTITLEMENTS) $(M23_BIN)
	@echo "==> 署名済み: $(M23_BIN)"
	@echo ""
	@echo "実行例 (cap は超軽量 dry / one-ref-many は VM を起こすので枯渇注意):"
	@echo "  $(M23_BIN) cap --max 3"
	@echo "  $(M23_BIN) one-ref-many --vms 3 --artifacts-dir $(ARTIFACTS_DIR)"
	@echo "  $(M23_BIN) serialization-cost --count 3 --probe-budget 40  # budget は vmnet 上限 32 超必須"

# spike-m23-census-cap: 超軽量な cap census のみ (--max 小、VM 起動なし)
# CAP_MAX を上書き可能 (デフォルト 3)。枯渇リスクが低い測定のみ実行する。
CAP_MAX ?= 3
spike-m23-census-cap: spike-m23-census-build
	@echo "==> Running cap census (--max $(CAP_MAX), VM 起動なし)"
	$(M23_BIN) cap --max $(CAP_MAX)

# ---------------------------------------------------------------------------
# NAT カーネルビルド: linux-6.18.5 + containerization の config-arm64
#
# 手順:
#   1. fetch-nat-kernel-source  — カーネルソース取得 (Docker 不要)
#   2. build-nat-kernel         — Docker でビルドイメージを作成してカーネルをビルド
#
# containerization の Makefile は `container` CLI を使うが、ここでは docker に読み替える。
# Dockerfile と build.sh / config-arm64 は containerization チェックアウトからそのまま使用。
# 出力: $(NAT_KERNEL_DEST) = .artifacts/nat-kernel/vmlinux
# ---------------------------------------------------------------------------

# Step 1: カーネルソースのダウンロード (Docker 不要、事前準備として実行可)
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

# Step 2: Docker でビルドイメージを作成してカーネルをビルド
# 注意: Docker デーモンが起動していることが必要。
#       containerization の Makefile は `container` CLI を使うが、ここでは docker に読み替えた:
#         container build  → docker build
#         container run    → docker run
#         --cwd /kernel    → -w /kernel (docker run の作業ディレクトリ指定)
#       その他の引数 (--cpus, --rm, --memory, -v, --env) はそのまま docker でも有効。
#       build.sh と config-arm64 は containerization チェックアウトをそのまま参照する。
build-nat-kernel: $(NAT_KERNEL_DEST)

$(NAT_KERNEL_DEST): $(NAT_KERNEL_ARCHIVE)
	@echo "==> Building NAT kernel (linux-$(NAT_KERNEL_VERSION))"
	@echo "==> Docker 必須: デーモンが起動していることを確認してください"
	@docker info >/dev/null 2>&1 || (echo "ERROR: Docker デーモンが起動していません"; exit 1)
	@mkdir -p $(NAT_KERNEL_DIR)
	@echo "==> Step 1: ビルドイメージ作成 ($(NAT_BUILD_IMAGE))"
	docker build \
		$(CTRZ_KERNEL_DIR)/image \
		-f $(CTRZ_KERNEL_DIR)/image/Dockerfile \
		-t $(NAT_BUILD_IMAGE)
	@echo "==> Step 2: カーネルビルド (build.sh を Docker コンテナ内で実行)"
	@# source.tar.xz をビルドコンテキストとして kernel/ ディレクトリにコピー
	@cp $(NAT_KERNEL_ARCHIVE) $(CTRZ_KERNEL_DIR)/source.tar.xz
	docker run \
		--cpus 8 \
		--rm \
		--memory 16g \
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
# build-gw-image: gw コンテナイメージをビルドして OCI Layout として .artifacts/gw-image/ に出力
#
# 要件: Docker デーモン起動済み。
# 出力: $(GW_IMAGE_DIR)/ (OCI Layout — store.load(from:) が直接読み込める形式)
# 参照イメージ名: docker.io/kanata/gateway:latest (GatewayVM.gwImage と一致)
#
# docker buildx build --output type=oci は OCI Image Layout を直接ディレクトリに出力する。
# AnnotationKeys.openContainersImageName が --tag の値で埋まるため store.load() で参照名が復元される。
# ---------------------------------------------------------------------------
build-gw-image:
	@echo "==> Building gw container image ($(GW_IMAGE_REF))"
	@docker info >/dev/null 2>&1 || (echo "ERROR: Docker デーモンが起動していません"; exit 1)
	@# docker の標準 driver は OCI exporter 非対応のため docker-container ビルダーを使う
	@docker buildx inspect oci-builder >/dev/null 2>&1 || \
		docker buildx create --name oci-builder --driver docker-container
	@# OCI Layout tar に出力してから展開する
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
# CLT のみの環境では Testing.framework が
# /Library/Developer/CommandLineTools/Library/Developer/{Frameworks,usr/lib}
# にあるため、DEVELOPER_DIR=CLT のときだけ検索パスと rpath を渡す。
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
# install-dev: ビルド成果物を開発用パスにインストールする
#
# launchd 登録は行わない。クラスタ起動には make create-cluster を使う。
#
# 使い方:
#   make install-dev                        # /usr/local/bin にインストール
#   make install-dev DEV_INSTALL_DIR=~/.local/bin
# ---------------------------------------------------------------------------
install-dev: build build-kanata-probe sign
	@echo "==> Installing dev binaries to $(DEV_INSTALL_DIR)"
	@mkdir -p "$(DEV_INSTALL_DIR)"
	@for bin in kanata kanata-netd kanata-pod-shim; do \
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
	@echo "==> 完了 — 'kanata create cluster $(CLUSTER)' でクラスタを作成できます"

# ---------------------------------------------------------------------------
# create-cluster / delete-cluster: クラスタライフサイクル管理
#
# kanata create cluster <name> が per-cluster plist 生成 + launchd bootstrap を行う
# (ADR-0021 §C-2)。Makefile 側では plist を一切生成しない。
#
# 使い方:
#   make create-cluster              # CLUSTER=dev でクラスタ作成
#   make create-cluster CLUSTER=staging
#   make delete-cluster              # CLUSTER=dev を削除
#   make delete-cluster CLUSTER=staging
#
# 前提: make install-dev 済みで 'kanata' が DEV_INSTALL_DIR 配下に存在すること。
# ---------------------------------------------------------------------------
create-cluster: install-dev
	@echo "==> Creating cluster: $(CLUSTER)"
	@if [ "$$(id -u)" = "0" ] && [ -n "$$SUDO_USER" ]; then \
		echo "  (dropping to $$SUDO_USER for cluster creation)"; \
		sudo -u "$$SUDO_USER" -H "$(DEV_INSTALL_DIR)/kanata" create cluster "$(CLUSTER)"; \
	else \
		"$(DEV_INSTALL_DIR)/kanata" create cluster "$(CLUSTER)"; \
	fi

delete-cluster:
	@echo "==> Deleting cluster: $(CLUSTER)"
	@if [ "$$(id -u)" = "0" ] && [ -n "$$SUDO_USER" ]; then \
		echo "  (dropping to $$SUDO_USER for cluster deletion)"; \
		sudo -u "$$SUDO_USER" -H "$(DEV_INSTALL_DIR)/kanata" delete cluster "$(CLUSTER)" --force; \
	else \
		"$(DEV_INSTALL_DIR)/kanata" delete cluster "$(CLUSTER)" --force; \
	fi

# ---------------------------------------------------------------------------
# two-shim: ADR-0008 実プロセス境界ゲート + #17 二 shim プローブ
#
# 前提:
#   make netd-install  — kanata-netd を launchd Mach service として起動 (subnet 192.168.200.0)
#   make fetch-kernel  — .artifacts/kernel/vmlinux が存在すること
#
# 検証シナリオ:
#   1. kanata-pod-shim を 2 プロセス spawn
#      Shim-A: nginx:alpine、IP 192.168.200.10
#      Shim-B: alpine:3.21、wget -qO- http://192.168.200.10、IP 192.168.200.11
#   2. Shim-B の container exit_code == 0 → ADR-0008 PASS
# ---------------------------------------------------------------------------
TWO_SHIM_RESULT := /tmp/two-shim-result.txt

two-shim: build
	@echo "==> Building spike-two-shim + kanata-pod-shim (release)"
	swift build --product spike-two-shim -c release
	swift build --product kanata-pod-shim -c release
	codesign --force --sign - --entitlements $(ENTITLEMENTS) $(RELEASE_DIR)/spike-two-shim
	codesign --force --sign - --entitlements $(ENTITLEMENTS) $(RELEASE_DIR)/kanata-pod-shim
	@echo "==> Checking kernel"
	@if [ ! -f "$(ARTIFACTS_DIR)/kernel/vmlinux" ]; then \
		echo "ERROR: kernel が見つかりません: $(ARTIFACTS_DIR)/kernel/vmlinux"; \
		echo "  -> make fetch-kernel を先に実行してください"; \
		exit 1; \
	fi
	@echo "==> Checking kanata-netd (launchd)"
	@if ! launchctl print "gui/$$(id -u)/$(NETD_SERVICE)" >/dev/null 2>&1; then \
		echo "ERROR: kanata-netd が launchd に登録されていません"; \
		echo "  -> make netd-install を先に実行してください"; \
		exit 1; \
	fi
	@echo "==> Cleaning stale two-shim artifacts"
	@rm -f /tmp/kanata-two-shim/shim-*.sock /tmp/kanata-two-shim/shim-*.pid
	@rm -f $(TWO_SHIM_RESULT)
	@echo "==> Running spike-two-shim"
	$(RELEASE_DIR)/spike-two-shim \
		--shim-binary $(RELEASE_DIR)/kanata-pod-shim \
		--artifacts-dir $(ARTIFACTS_DIR) \
		--kernel-path $(KERNEL_DEST) \
		--subnet $(NETD_SUBNET) \
		--result-path $(TWO_SHIM_RESULT)
	@echo ""
	@echo "==> two-shim 結果:"
	@if [ -f "$(TWO_SHIM_RESULT)" ]; then \
		cat $(TWO_SHIM_RESULT); \
	else \
		echo "  結果ファイルなし"; \
	fi
	@echo "==> two-shim 完了"

# ---------------------------------------------------------------------------
# shim-smoke: kanata-pod-shim スモークテスト
#
# netd XPC ゲートが不要なスタンドアロンモード:
#   1. spike-xpc-gate と同じ方法で vmnet + NetdServer を直接起動
#   2. kanata-pod-shim をサブプロセスとして起動、CreatePod RPC を送信
#   3. Status RPC で running 状態を確認
#   4. StopPod RPC で停止
#
# 注意: この目標は kanata-netd (launchd Mach service) がなくても動作しない。
#       shim は NetdClient() (launchd モード) で接続を試みるため。
#       完全なスモークテストは e2e-m23 で行う。
#       この目標はビルドとコードサインの確認のみ。
# ---------------------------------------------------------------------------
SHIM_SMOKE_SOCKET := /tmp/kanata-shim-smoke.sock
SHIM_SMOKE_POD_UID := smoke-test-pod-uid

shim-smoke: build
	@echo "==> shim-smoke: kanata-pod-shim ビルド確認"
	@echo "  binary: $(BUILD_DIR)/kanata-pod-shim"
	@ls -la $(BUILD_DIR)/kanata-pod-shim
	@echo "  entitlements: $(ENTITLEMENTS)"
	@codesign -dv $(BUILD_DIR)/kanata-pod-shim 2>&1 | grep -E "(TeamIdentifier|Entitlements|Identifier)" || true
	@echo "==> shim-smoke: 完了 (完全な統合テストは e2e-m23 で)"

# ---------------------------------------------------------------------------
# e2e-m23: M23 受け入れテスト (vmnet をクラスタ単位に集約 + 2 クラスタ同時稼働検証)
#
# 前提:
#   - make build 済み (M23 案A: pod-host per-cluster 統合が実装・署名済み)
#   - kanata-netd / pod-host が entitlement 署名済みで launchd gui/<uid> 下で sudo 不要であること
#   - vmnet 予約に余裕があること (枯渇 1001 を踏んでいると reboot が必要)
#
# 検証シナリオ:
#   T0: 前提確認 + 残骸クラスタ削除 + kubeconfig 退避
#   T1: dev クラスタ create (CP ready まで BLOCK)
#   T2: test クラスタ create (2 つ目作成後も dev が生きていること)
#   T3: 2 クラスタ同時稼働の総合確認
#   T4: vmnet 枯渇 (1001/VMNET_FAILURE) が無いこと
#   T5: dev + test 両方で create→delete→create 回帰 (reboot 無し)
#   T6: 明示削除 → context 消失確認
#
# 環境変数:
#   KANATA_E2E_HARDWARE=1   必須 (VM/launchd を要するため明示オプトイン)
#   CENSUS_BIN              (任意) spike-m23-vmnet-census バイナリ。指定時のみ headroom 測定
#   VMNET_HEADROOM_MIN      (任意) headroom アサート閾値 (デフォルト 20)
#   CP_BOOT_TIMEOUT         (任意) create cluster の timeout 秒数 (デフォルト 300)
#
# 注意: SIGKILL 厳禁。vmnet 予約リーク防止のため kill -9 ではなく SIGTERM を使うこと。
# ---------------------------------------------------------------------------
e2e-m23: build
	@echo "==> e2e-m23: M23 multicluster-vmnet 受け入れテスト (実機必須)"
	KANATA_E2E_HARDWARE=1 bash e2e/e2e-m23-multicluster-vmnet.sh

# e2e-m23-census: census バイナリをビルドした上で headroom 定量アサート込みで e2e-m23 を実行
# CENSUS_BIN に spike-m23-vmnet-census を自動で渡す。
e2e-m23-census: build spike-m23-census-build
	@echo "==> e2e-m23-census: census 込みで M23 受け入れテスト実行"
	KANATA_E2E_HARDWARE=1 CENSUS_BIN=$(M23_BIN) bash e2e/e2e-m23-multicluster-vmnet.sh

# ---------------------------------------------------------------------------
# gc-artifacts — オフライン rootfs .img 一掃 (clean/distclean の中間)
# ---------------------------------------------------------------------------
# 生存 shim がいる場合は安全のためスキップする。手動クリーンアップに使う。
gc-artifacts:
	@if pgrep -f kanata-pod-shim >/dev/null 2>&1; then \
		echo "ERROR: kanata-pod-shim が起動中です。shim を停止してから実行してください。"; \
		exit 1; \
	fi
	@echo "==> gc-artifacts: .artifacts/rootfs/*.img を削除"
	@find $(ARTIFACTS_DIR)/rootfs -maxdepth 1 -name '*.img' -print -delete 2>/dev/null || true
	@echo "==> gc-artifacts: 完了"

# ---------------------------------------------------------------------------
# release: リリース tarball 組立 (ADR-0015)
#
# 使い方:
#   make release KANATA_VERSION=v0.1.0
#
# CI からは KANATA_VERSION 環境変数で渡す。
# 未指定時は git describe によるフォールバックで v0.0.0-dev を使う。
#
# 依存:
#   build-kanata-probe  — .build/kanata-probe/kanata-probe
#   build-nat-kernel    — .artifacts/nat-kernel/vmlinux (Docker 必須)
#   build-gw-image      — .artifacts/gw-image/ (Docker 必須)
#   fetch-kernel        — .artifacts/kernel/vmlinux
#   sign-release        — RELEASE_DIR バイナリへの ad-hoc 署名
# ---------------------------------------------------------------------------

# バージョン文字列: CI 環境変数 > git tag > フォールバック
KANATA_VERSION ?= $(shell git describe --tags --match 'v*' --abbrev=0 2>/dev/null || echo v0.0.0-dev)

release: build-kanata-probe build-nat-kernel build-gw-image fetch-kernel
	@echo "==> Building release binaries (swift build -c release)"
	swift build -c release
	@$(MAKE) sign-release
	@echo "==> Running bundle.sh (version=$(KANATA_VERSION))"
	@bash scripts/bundle.sh $(KANATA_VERSION) $(RELEASE_DIR)

# sign-release: release ビルドの VM バイナリに ad-hoc 署名を付与する。
# 既存の sign ターゲット(debug 対象)と独立させて release バイナリへの署名漏れを防ぐ。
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

# generate-version: QA メンバー向け — Sources/kanata/Version.swift を生成する。
# swift build より前に呼び出すこと。
# 使い方: make generate-version KANATA_VERSION=v0.1.0
generate-version:
	@echo "==> Generating Sources/kanata/Version.swift (version=$(KANATA_VERSION))"
	@printf 'enum KanataVersion {\n    static let current = "%s"\n}\n' "$(KANATA_VERSION)" > Sources/kanata/Version.swift
	@echo "==> Version.swift 生成完了"

# ---------------------------------------------------------------------------
# clean / distclean
# ---------------------------------------------------------------------------
clean:
	swift package clean

distclean: clean
	rm -rf $(ARTIFACTS_DIR)
