.PHONY: check-toolchain bootstrap fetch-kernel build sign \
        spike-s1 spike-s2 spike-s2-testd spike-s2-testa spike-s3 spike-s4 spike-s3-test \
        spike-s5 \
        spike-m23-census-build spike-m23-census-cap \
        build-nat-kernel fetch-nat-kernel-source \
        build-gw-image \
        build-kanata-probe \
        build-probe-test-image \
        kanata-install kanata-uninstall \
        netd-install netd-uninstall xpc-gate two-shim \
        install-dev create-cluster delete-cluster \
        shim-smoke \
        gc-artifacts \
        kind-up kind-down kind-up-m10 kind-down-m10 \
        kind-up-overlay kind-down-overlay \
        e2e-m1 e2e-m2 e2e-m3 e2e-m4 e2e-m5 e2e-m6 e2e-m7 e2e-m8 e2e-m9 e2e-m10 e2e-m11 e2e-m12 \
        e2e-m15 \
        e2e-m23 e2e-m23-census \
        e2e-regression-m12 e2e-overlay test clean distclean \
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

# probe-test OCI image (distroless + static echo-server; used by e2e-m15)
PROBE_TEST_IMAGE_DIR  := $(ARTIFACTS_DIR)/probe-test-image
PROBE_TEST_IMAGE_REF  := docker.io/kanata/probe-test:latest
PROBE_TEST_DOCKERFILE := images/probe-test
ENTITLEMENTS     := signing/vm.entitlements

# Binaries that need VM entitlements (add to this list as spike targets are added)
VM_BINARIES      := kanata kanata-pod-shim kanata-netd spike-s1-pod spike-s2-gateway spike-s4-parent spike-s4-shim spike-s5-proc-a spike-s5-proc-b spike-s5-proc-net spike-xpc-gate spike-m23-vmnet-census

# kanata launchd plist
KANATA_SERVICE   := io.kanata.kanata
KANATA_PLIST     := $(HOME)/Library/LaunchAgents/$(KANATA_SERVICE).plist

# kanata-netd launchd plist
NETD_SERVICE     := io.kanata.netd
NETD_PLIST       := $(HOME)/Library/LaunchAgents/$(NETD_SERVICE).plist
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

XPC_GATE_RESULT  := /tmp/xpc-gate-result.txt

KIND_CLUSTER     := kanata-dev
KIND_CONFIG      := e2e/kind/cluster.yaml

# M10 専用クラスタ(kubelet-certificate-authority 有効化、既存クラスタと隔離)
KIND_CLUSTER_M10   := kanata-m10
KIND_CONFIG_M10    := e2e/kind/cluster-m10.yaml
KUBE_CONTEXT_M10   := kind-kanata-m10

# overlay e2e 専用クラスタ(2-node: cp + 1 worker, extraPortMappings UDP 51820/51821)
KIND_CLUSTER_OVERLAY  := kanata-overlay
KIND_CONFIG_OVERLAY   := e2e/kind/cluster-overlay.yaml
KUBE_CONTEXT_OVERLAY  := kind-kanata-overlay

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
# Spike convenience targets
# spike-sN は ArgumentParser の DEBUG チェック(AsyncParsableCommand + @available)を
# 回避するため release ビルドで実行する。DEBUG ビルドでは failAsyncPlatform が
# 呼ばれてしまうため。
# ---------------------------------------------------------------------------
spike-s1: build
	@echo "==> Building spike-s1-pod (release)"
	swift build --product spike-s1-pod -c release
	codesign --force --sign - --entitlements $(ENTITLEMENTS) $(RELEASE_DIR)/spike-s1-pod
	@echo "==> Running spike-s1-pod"
	$(RELEASE_DIR)/spike-s1-pod

spike-s2: build
	@echo "==> Building spike-s2-gateway (release)"
	swift build --product spike-s2-gateway -c release
	codesign --force --sign - --entitlements $(ENTITLEMENTS) $(RELEASE_DIR)/spike-s2-gateway
	@echo "==> Running spike-s2-gateway"
	$(RELEASE_DIR)/spike-s2-gateway

spike-s2-testd: build
	@echo "==> Building spike-s2-gateway (release)"
	swift build --product spike-s2-gateway -c release
	codesign --force --sign - --entitlements $(ENTITLEMENTS) $(RELEASE_DIR)/spike-s2-gateway
	@echo "==> Running spike-s2-gateway --test-d"
	$(RELEASE_DIR)/spike-s2-gateway --test-d

spike-s3: build
	@echo "==> Running spike-s3-exec-server"
	$(BUILD_DIR)/spike-s3-exec-server

spike-s4: build
	@echo "==> Building spike-s4 (release)"
	swift build --product spike-s4-shim -c release
	swift build --product spike-s4-parent -c release
	codesign --force --sign - --entitlements $(ENTITLEMENTS) $(RELEASE_DIR)/spike-s4-shim
	codesign --force --sign - --entitlements $(ENTITLEMENTS) $(RELEASE_DIR)/spike-s4-parent
	@mkdir -p $(ARTIFACTS_DIR)/logs
	@echo "==> Running spike-s4 T1/T2/T3/T6 (real VM boot in each shim)"
	$(RELEASE_DIR)/spike-s4-parent run \
	    --shim-binary $(RELEASE_DIR)/spike-s4-shim \
	    --artifacts-dir $(ARTIFACTS_DIR)/logs \
	    --shim-artifacts-dir $(ARTIFACTS_DIR)
	@echo "==> Running spike-s4 T4 (parent clean exit → shim + VM survive)"
	@rm -f $(ARTIFACTS_DIR)/logs/s4-t4.sock $(ARTIFACTS_DIR)/logs/s4-t4.pid \
	       $(ARTIFACTS_DIR)/logs/s4-t4-boot.txt $(ARTIFACTS_DIR)/logs/s4-t4-vmip.txt
	$(RELEASE_DIR)/spike-s4-parent spawn-detached \
	    --shim-binary $(RELEASE_DIR)/spike-s4-shim \
	    --socket-path $(ARTIFACTS_DIR)/logs/s4-t4.sock \
	    --pod-uid uid-t4 \
	    --pid-file $(ARTIFACTS_DIR)/logs/s4-t4.pid \
	    --boot-time-file $(ARTIFACTS_DIR)/logs/s4-t4-boot.txt \
	    --vm-ip-file $(ARTIFACTS_DIR)/logs/s4-t4-vmip.txt \
	    --artifacts-dir $(ARTIFACTS_DIR)
	$(RELEASE_DIR)/spike-s4-parent verify-survival \
	    --socket-path $(ARTIFACTS_DIR)/logs/s4-t4.sock \
	    --pid-file $(ARTIFACTS_DIR)/logs/s4-t4.pid \
	    --boot-time-file $(ARTIFACTS_DIR)/logs/s4-t4-boot.txt \
	    --vm-ip-file $(ARTIFACTS_DIR)/logs/s4-t4-vmip.txt \
	    --label T4 \
	    --artifacts-dir $(ARTIFACTS_DIR)/logs
	@kill $$(cat $(ARTIFACTS_DIR)/logs/s4-t4.pid 2>/dev/null) 2>/dev/null || true
	@echo "==> Running spike-s4 T5 (parent SIGKILL → shim + VM survive)"
	@rm -f $(ARTIFACTS_DIR)/logs/s4-t5.sock $(ARTIFACTS_DIR)/logs/s4-t5.pid \
	       $(ARTIFACTS_DIR)/logs/s4-t5-boot.txt $(ARTIFACTS_DIR)/logs/s4-t5-vmip.txt
	@$(RELEASE_DIR)/spike-s4-parent spawn-detached \
	    --shim-binary $(RELEASE_DIR)/spike-s4-shim \
	    --socket-path $(ARTIFACTS_DIR)/logs/s4-t5.sock \
	    --pod-uid uid-t5 \
	    --pid-file $(ARTIFACTS_DIR)/logs/s4-t5.pid \
	    --boot-time-file $(ARTIFACTS_DIR)/logs/s4-t5-boot.txt \
	    --vm-ip-file $(ARTIFACTS_DIR)/logs/s4-t5-vmip.txt \
	    --artifacts-dir $(ARTIFACTS_DIR) \
	    --linger-seconds 10 \
	    & SD_PID=$$!; \
	    for i in $$(seq 1 300); do \
	        [ -f $(ARTIFACTS_DIR)/logs/s4-t5-boot.txt ] && break; sleep 0.5; \
	    done; \
	    kill -9 $$SD_PID 2>/dev/null || true; \
	    wait $$SD_PID 2>/dev/null || true
	$(RELEASE_DIR)/spike-s4-parent verify-survival \
	    --socket-path $(ARTIFACTS_DIR)/logs/s4-t5.sock \
	    --pid-file $(ARTIFACTS_DIR)/logs/s4-t5.pid \
	    --boot-time-file $(ARTIFACTS_DIR)/logs/s4-t5-boot.txt \
	    --vm-ip-file $(ARTIFACTS_DIR)/logs/s4-t5-vmip.txt \
	    --label T5 \
	    --artifacts-dir $(ARTIFACTS_DIR)/logs
	@kill $$(cat $(ARTIFACTS_DIR)/logs/s4-t5.pid 2>/dev/null) 2>/dev/null || true
	@echo "==> spike-s4 complete — see $(ARTIFACTS_DIR)/logs/s4-results.log"

# spike-s3-test: テストマトリクス (1)-(7) を kind クラスタに対して実行する
# 前提: make kind-up 済みで kubectl context が kind-kanata-dev であること
# 各テストの実コマンドと実出力(exit code 含む)を表示する。
spike-s3-test: build
	@set -e; \
	echo "==> spike-s3-test: テストマトリクス開始"; \
	echo "  kind context: kind-kanata-dev"; \
	kubectl --context kind-kanata-dev cluster-info --request-timeout=5s >/dev/null 2>&1 || \
		(echo "ERROR: kind クラスタが起動していない。make kind-up を先に実行"; exit 1); \
	\
	echo "--- :10250 先行プロセス掃除 ---"; \
	PIDS=$$(lsof -ti :10250 2>/dev/null || true); \
	if [ -n "$$PIDS" ]; then \
		echo "  kill PID: $$PIDS"; \
		echo "$$PIDS" | xargs kill -9 2>/dev/null || true; \
		sleep 1; \
	else \
		echo "  :10250 は空き"; \
	fi; \
	\
	echo "--- exec server 起動 (バックグラウンド) ---"; \
	$(BUILD_DIR)/spike-s3-exec-server 2>&1 & S3_PID=$$!; \
	trap "echo '--- cleanup: kill $$S3_PID ---'; kill $$S3_PID 2>/dev/null || true; wait $$S3_PID 2>/dev/null || true" EXIT; \
	echo "  PID=$$S3_PID"; \
	sleep 1; \
	if ! kill -0 $$S3_PID 2>/dev/null; then \
		echo "ERROR: exec server がすぐに終了した(bind 失敗の可能性)。lsof -i :10250 で確認"; \
		exit 1; \
	fi; \
	echo "  サーバー起動確認 OK(PID=$$S3_PID)"; \
	echo "  Node/Pod 登録待ち 10 秒..."; \
	sleep 10; \
	\
	echo ""; \
	echo "--- Node/Pod 状態確認 ---"; \
	kubectl --context kind-kanata-dev get node kanata-spike -o wide 2>&1 || true; \
	echo "  declaredFeatures:"; \
	kubectl --context kind-kanata-dev get node kanata-spike \
		-o jsonpath='{.status.declaredFeatures}' 2>&1 || true; \
	echo ""; \
	kubectl --context kind-kanata-dev get pod kanata-spike-pod -n default 2>&1 || true; \
	\
	echo ""; \
	echo "=== テスト [1]: non-tty stdout: echo hello ==="; \
	echo "  cmd: kubectl exec -- echo hello"; \
	T1_OUT=$$(kubectl --context kind-kanata-dev exec -n default kanata-spike-pod \
		--request-timeout=15s -- echo hello 2>&1); T1_EXIT=$$?; \
	echo "  stdout: $$T1_OUT"; \
	echo "  exit: $$T1_EXIT"; \
	if [ "$$T1_EXIT" -eq 0 ] && [ "$$T1_OUT" = "hello" ]; then \
		echo "  RESULT: PASS"; \
	else \
		echo "  RESULT: FAIL"; \
	fi; \
	\
	echo ""; \
	echo "=== テスト [2]: stderr 分離: echo err >&2 ==="; \
	echo "  cmd: kubectl exec -- sh -c 'echo err >&2'"; \
	T2_STDOUT=$$(kubectl --context kind-kanata-dev exec -n default kanata-spike-pod \
		--request-timeout=15s -- sh -c 'echo err >&2' 2>/dev/null); T2_EXIT=$$?; \
	T2_STDERR=$$(kubectl --context kind-kanata-dev exec -n default kanata-spike-pod \
		--request-timeout=15s -- sh -c 'echo err >&2' 2>&1 1>/dev/null); \
	echo "  stdout: '$$T2_STDOUT'"; \
	echo "  stderr: '$$T2_STDERR'"; \
	echo "  exit: $$T2_EXIT"; \
	if [ "$$T2_EXIT" -eq 0 ] && [ -z "$$T2_STDOUT" ] && [ "$$T2_STDERR" = "err" ]; then \
		echo "  RESULT: PASS"; \
	else \
		echo "  RESULT: FAIL"; \
	fi; \
	\
	echo ""; \
	echo "=== テスト [3]: stdin half-close: printf data | exec -i cat ==="; \
	echo "  cmd: printf 'hello-stdin' | kubectl exec -i -- cat"; \
	T3_OUT=$$(printf 'hello-stdin' | kubectl --context kind-kanata-dev exec -i \
		-n default kanata-spike-pod --request-timeout=15s -- cat 2>/dev/null); T3_EXIT=$$?; \
	echo "  stdout: '$$T3_OUT'"; \
	echo "  exit: $$T3_EXIT"; \
	if [ "$$T3_EXIT" -eq 0 ] && [ "$$T3_OUT" = "hello-stdin" ]; then \
		echo "  RESULT: PASS"; \
	else \
		echo "  RESULT: FAIL"; \
	fi; \
	\
	echo ""; \
	echo "=== テスト [4]: -it tty + resize (サーバーログで ch4 確認) ==="; \
	echo "  cmd: script -q /dev/null kubectl exec -it -- sh -c 'tty; exit 0'"; \
	T4_OUT=$$(script -q /dev/null kubectl --context kind-kanata-dev exec -it \
		-n default kanata-spike-pod --request-timeout=10s -- sh -c 'tty; exit 0' 2>&1); T4_EXIT=$$?; \
	echo "  stdout: '$$T4_OUT'"; \
	echo "  exit: $$T4_EXIT"; \
	if echo "$$T4_OUT" | grep -q '/dev/'; then \
		echo "  RESULT: PASS (TTY デバイスパスが返った)"; \
	else \
		echo "  RESULT: FAIL (TTY デバイスパスなし)"; \
	fi; \
	\
	echo ""; \
	echo "=== テスト [5]: exit code 伝播: sh -c 'exit 3' ==="; \
	echo "  cmd: kubectl exec -- sh -c 'exit 3'"; \
	set +e; \
	kubectl --context kind-kanata-dev exec -n default kanata-spike-pod \
		--request-timeout=15s -- sh -c 'exit 3' 2>&1; \
	T5_EXIT=$$?; \
	set -e; \
	echo "  exit: $$T5_EXIT (want 3)"; \
	if [ "$$T5_EXIT" -eq 3 ]; then \
		echo "  RESULT: PASS"; \
	else \
		echo "  RESULT: FAIL"; \
	fi; \
	\
	echo ""; \
	echo "=== テスト [6]: 10MB 大出力 ==="; \
	echo "  cmd: kubectl exec -- dd if=/dev/zero bs=1048576 count=10 | wc -c"; \
	T6_BYTES=$$(kubectl --context kind-kanata-dev exec -n default kanata-spike-pod \
		--request-timeout=60s -- dd if=/dev/zero bs=1048576 count=10 2>/dev/null | wc -c); T6_EXIT=$$?; \
	echo "  received bytes: $$T6_BYTES (want 10485760)"; \
	echo "  exit: $$T6_EXIT"; \
	if [ "$$T6_EXIT" -eq 0 ] && [ "$$T6_BYTES" -eq 10485760 ]; then \
		echo "  RESULT: PASS"; \
	else \
		echo "  RESULT: FAIL"; \
	fi; \
	\
	echo ""; \
	echo "=== テスト [7]: ネガティブ: declaredFeatures 削除 → SPDY フォールバック確認 ==="; \
	echo "  declaredFeatures を空に patch..."; \
	kubectl --context kind-kanata-dev patch node kanata-spike \
		--subresource=status --type=merge \
		-p '{"status":{"declaredFeatures":[]}}' 2>&1 || true; \
	sleep 2; \
	echo "  cmd: kubectl exec -- echo neg-test (フォールバック後)"; \
	kubectl --context kind-kanata-dev exec -n default kanata-spike-pod \
		--request-timeout=15s -- echo neg-test 2>&1 || true; \
	echo "  apiserver log (SPDY/websocket 関連):"; \
	kubectl --context kind-kanata-dev -n kube-system logs \
		$$(kubectl --context kind-kanata-dev -n kube-system get pod \
			-l component=kube-apiserver -o jsonpath='{.items[0].metadata.name}') \
		--tail=30 2>&1 | grep -iE 'spdy|websocket|ExtendWebSocket|exec|kanata' | tail -20 || \
		echo "  (ログなし / grep 該当なし)"; \
	echo "  NOTE: apiserver ログに SPDY upgrading または WebSocket passthrough の記録を手動確認すること"; \
	\
	echo ""; \
	echo "==> spike-s3-test 完了"

# ---------------------------------------------------------------------------
# spike-s5: S5-1 クロスプロセス VmnetNetwork 共有スパイク
#
# 2 つの独立プロセス (proc-a / proc-b) がそれぞれ VmnetNetwork を作り VM を 1 台ずつ起動する。
# VM-B から VM-A に ping して同一 L2 に乗るかを確認する。
#
# --fixed-subnet を渡すと両プロセスが同一サブネット 192.168.108.0/24 を指定する。
# 指定しない場合は vmnet がランダムにサブネットを割り当てる。
#
# 前提: make fetch-kernel 済み (kata prebuilt kernel が .artifacts/kernel/vmlinux にある)
# ---------------------------------------------------------------------------
S5_RESULT       := /tmp/s5-result.txt

# spike-s5: S5-4 apple/container 忠実再現
# proc-net (vmnet 所有・VM なし・disable_dhcp) が raw xpc_object_t を
# 同一プロセス内で 2 回 deserialize → VM-A / VM-B を NATNetworkInterface でブート → ping
spike-s5: build
	@echo "==> Building spike-s5-proc-net (release)"
	swift build --product spike-s5-proc-net -c release
	codesign --force --sign - --entitlements $(ENTITLEMENTS) $(RELEASE_DIR)/spike-s5-proc-net
	@echo "==> Checking kernel"
	@if [ ! -f "$(ARTIFACTS_DIR)/kernel/vmlinux" ]; then \
		echo "ERROR: kernel が見つかりません: $(ARTIFACTS_DIR)/kernel/vmlinux"; \
		echo "  -> make fetch-kernel を先に実行してください"; \
		exit 1; \
	fi
	@echo "==> Cleaning stale S5 rootfs images"
	@rm -f $(ARTIFACTS_DIR)/rootfs/s5net-initfs-a.img \
	        $(ARTIFACTS_DIR)/rootfs/s5net-rootfs-a.img \
	        $(ARTIFACTS_DIR)/rootfs/s5net-initfs-b.img \
	        $(ARTIFACTS_DIR)/rootfs/s5net-rootfs-b.img
	@rm -f $(S5_RESULT)
	@echo "==> Running spike-s5-proc-net (S5-4 inproc: raw xpc_object_t × 2)"
	$(RELEASE_DIR)/spike-s5-proc-net \
		--artifacts-dir $(ARTIFACTS_DIR) \
		--result-path $(S5_RESULT)
	@echo ""
	@echo "==> S5-4 結果:"
	@if [ -f "$(S5_RESULT)" ]; then \
		cat $(S5_RESULT); \
	else \
		echo "  結果ファイルなし"; \
	fi
	@echo "==> spike-s5 完了"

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
# build-probe-test-image: distroless + static echo-server OCI image for e2e-m15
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
# spike-s2-testa: Test A (masquerade あり) + Test B を NAT カーネルで実行
# D2 の知見: クライアントのルート設定を先に (gateway セットアップ前に client route add)
#            Pod VM のデフォルトルートを gateway に向ける必要がある
# ---------------------------------------------------------------------------
spike-s2-testa: build
	@echo "==> Building spike-s2-gateway (release)"
	swift build --product spike-s2-gateway -c release
	codesign --force --sign - --entitlements $(ENTITLEMENTS) $(RELEASE_DIR)/spike-s2-gateway
	@echo "==> Checking NAT kernel"
	@if [ ! -f "$(NAT_KERNEL_DEST)" ]; then \
		echo "ERROR: NAT カーネルが見つかりません: $(NAT_KERNEL_DEST)"; \
		echo "  -> make fetch-nat-kernel-source && make build-nat-kernel を先に実行してください"; \
		exit 1; \
	fi
	@echo "==> Cleaning stale S2 rootfs images (block device collision 回避)"
	@rm -f $(ARTIFACTS_DIR)/rootfs/initfs-s2.img \
	        $(ARTIFACTS_DIR)/rootfs/s2-client-rootfs.img \
	        $(ARTIFACTS_DIR)/rootfs/s2-gateway-rootfs.img \
	        $(ARTIFACTS_DIR)/rootfs/s2-target-rootfs.img
	@echo "==> Running Test A with NAT kernel ($(NAT_KERNEL_DEST))"
	$(RELEASE_DIR)/spike-s2-gateway \
		--gateway-kernel $(NAT_KERNEL_DEST) \
		--test-a \
		--skip-test-b

# ---------------------------------------------------------------------------
# kind cluster
# ---------------------------------------------------------------------------
kind-up:
	@echo "==> Creating kind cluster $(KIND_CLUSTER)"
	kind create cluster --name $(KIND_CLUSTER) --config $(KIND_CONFIG)

kind-down:
	@echo "==> Deleting kind cluster $(KIND_CLUSTER)"
	kind delete cluster --name $(KIND_CLUSTER)

# M10 専用クラスタ: kubelet-certificate-authority 有効化(既存 kind-up/cluster.yaml は無改変)
# kind create は current-context を kind-kanata-m10 に書き換えるため、作成後に元の context に戻す。
# これにより e2e-m10 → e2e-m9 と連続実行しても current-context が汚染されない。
kind-up-m10:
	@echo "==> Creating kind cluster $(KIND_CLUSTER_M10) (kubelet-certificate-authority enabled)"
	@ORIG_CTX=$$(kubectl config current-context 2>/dev/null || echo ""); \
	kind create cluster --name $(KIND_CLUSTER_M10) --config $(KIND_CONFIG_M10); \
	if [ -n "$$ORIG_CTX" ] && [ "$$ORIG_CTX" != "kind-$(KIND_CLUSTER_M10)" ]; then \
		echo "==> context を $$ORIG_CTX に復元"; \
		kubectl config use-context "$$ORIG_CTX"; \
	fi

kind-down-m10:
	@echo "==> Deleting kind cluster $(KIND_CLUSTER_M10)"
	kind delete cluster --name $(KIND_CLUSTER_M10)

# overlay e2e 専用クラスタ(2-node: control-plane + 1 worker)
# hub-0 (wg0, port 51820) と hub-1 (wg1, port 51821) を同一 worker に配置する。
kind-up-overlay:
	@echo "==> Creating kind cluster $(KIND_CLUSTER_OVERLAY)"
	@ORIG_CTX=$$(kubectl config current-context 2>/dev/null || echo ""); \
	kind create cluster --name $(KIND_CLUSTER_OVERLAY) --config $(KIND_CONFIG_OVERLAY); \
	if [ -n "$$ORIG_CTX" ] && [ "$$ORIG_CTX" != "kind-$(KIND_CLUSTER_OVERLAY)" ]; then \
		echo "==> context を $$ORIG_CTX に復元"; \
		kubectl config use-context "$$ORIG_CTX"; \
	fi

kind-down-overlay:
	@echo "==> Deleting kind cluster $(KIND_CLUSTER_OVERLAY)"
	kind delete cluster --name $(KIND_CLUSTER_OVERLAY)

# overlay e2e テスト実行
# 前提: make kind-up-overlay, make build, make build-gw-image, kanata-netd 起動中
e2e-overlay:
	@echo "==> Running overlay e2e tests"
	@KUBE_CONTEXT=$(KUBE_CONTEXT_OVERLAY) bash e2e/e2e-overlay.sh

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
# kanata-install / kanata-uninstall — DEPRECATED (ADR-0021)
#
# これらのターゲットはシングルトン launchd エージェントを手動で生成していたが、
# ADR-0021 のマルチクラスタ対応により廃止された。
# plist 生成と launchd bootstrap は 'kanata create cluster <name>' が担う。
#
# 移行方法:
#   旧: make kanata-install
#   新: make install-dev && kanata create cluster dev
#       または: make create-cluster CLUSTER=dev
# ---------------------------------------------------------------------------
kanata-install:
	@echo "ERROR: kanata-install は ADR-0021 により廃止されました。"
	@echo "  旧: make kanata-install"
	@echo "  新: make install-dev && make create-cluster CLUSTER=dev"
	@exit 1

kanata-uninstall:
	@echo "ERROR: kanata-uninstall は ADR-0021 により廃止されました。"
	@echo "  旧: make kanata-uninstall"
	@echo "  新: make delete-cluster CLUSTER=dev"
	@exit 1

# ---------------------------------------------------------------------------
# netd-install / netd-uninstall — DEPRECATED (ADR-0021)
#
# netd の launchd 登録は 'kanata create cluster <name>' が per-cluster で行う。
# Makefile から直接 netd を登録する経路は廃止。
#
# 移行方法:
#   旧: make netd-install
#   新: make create-cluster CLUSTER=dev  (netd も自動登録される)
# ---------------------------------------------------------------------------
netd-install:
	@echo "ERROR: netd-install は ADR-0021 により廃止されました。"
	@echo "  旧: make netd-install"
	@echo "  新: make create-cluster CLUSTER=dev  (netd も内包)"
	@exit 1

netd-uninstall:
	@echo "ERROR: netd-uninstall は ADR-0021 により廃止されました。"
	@echo "  旧: make netd-uninstall"
	@echo "  新: make delete-cluster CLUSTER=dev  (netd も内包)"
	@exit 1

# ---------------------------------------------------------------------------
# xpc-gate: ADR-0008 必須ゲート実証 (2 独立プロセス版)
#
# 前提:
#   make netd-install  — kanata-netd を launchd Mach service として起動 (NETD_SUBNET=192.168.200.0)
#   make fetch-kernel  — .artifacts/kernel/vmlinux が存在すること
#
# 検証シナリオ:
#   1. spike-xpc-gate orchestrate が posix_spawn で 2 つの独立クライアントプロセスを起動
#   2. 各クライアント (boot-vm) が io.kanata.netd に NetdClient() (launchd モード) で接続
#      → blob 受領 → 別プロセスで vmnet_network_create_with_serialization → NATNetworkInterface → VM ブート
#   3. VM-B → VM-A ping PASS で ADR-0008 ゲート通過
#
# kanata-netd は NETD_SUBNET (192.168.200.0) で起動している必要がある。
# ---------------------------------------------------------------------------
XPC_GATE_SUBNET  := $(NETD_SUBNET)

xpc-gate: build
	@echo "==> Building spike-xpc-gate (release)"
	swift build --product spike-xpc-gate -c release
	codesign --force --sign - --entitlements $(ENTITLEMENTS) $(RELEASE_DIR)/spike-xpc-gate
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
	@echo "==> Cleaning stale xpc-gate2 rootfs images"
	@rm -f $(ARTIFACTS_DIR)/rootfs/xpc-gate2-initfs-*.img \
	        $(ARTIFACTS_DIR)/rootfs/xpc-gate2-rootfs-*.img
	@rm -f $(XPC_GATE_RESULT)
	@echo "==> Running xpc-gate (2 独立プロセス)"
	$(RELEASE_DIR)/spike-xpc-gate orchestrate \
		--artifacts-dir $(ARTIFACTS_DIR) \
		--subnet-str $(XPC_GATE_SUBNET) \
		--result-path $(XPC_GATE_RESULT) \
		--self-binary $(RELEASE_DIR)/spike-xpc-gate
	@echo ""
	@echo "==> ADR-0008 ゲート結果:"
	@if [ -f "$(XPC_GATE_RESULT)" ]; then \
		cat $(XPC_GATE_RESULT); \
	else \
		echo "  結果ファイルなし"; \
	fi
	@echo "==> xpc-gate 完了"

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
# e2e-m1: M1 受け入れテスト (Ready/NotReady 遷移の自動検証)
#
# 前提: make kind-up 済み、make build 済み
# テストシナリオ:
#   T1: kanata 起動 → Node Ready (60s 以内)
#   T2: labels / taint / declaredFeatures / kubeletEndpointPort assert
#   T3: SIGTERM → Node NotReady
#   T4: kanata 再起動 → Node Ready 復帰
# ---------------------------------------------------------------------------
e2e-m1: build
	@echo "==> e2e-m1: ビルド済み kanata で M1 受け入れテストを実行"
	@kubectl --context kind-kanata-dev cluster-info --request-timeout=5s >/dev/null 2>&1 || \
		(echo "ERROR: kind クラスタが起動していません。make kind-up を先に実行してください"; exit 1)
	@bash e2e/e2e-m1.sh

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
#       完全なスモークテストは e2e-m2 で行う。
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
	@echo "==> shim-smoke: 完了 (完全な統合テストは e2e-m2 で)"

# ---------------------------------------------------------------------------
# e2e-m2: M2 受け入れテスト (Pod Running + IP + kanata 再起動生存)
#
# 前提: make kind-up 済み、make build 済み、kanata-netd 起動中
# テストシナリオ:
#   T1: kanata 起動 → Node Ready
#   T2: nginx Pod apply (toleration + nodeSelector)
#   T3: 120s 以内に Running + Pod IP
#   T4: Mac から Pod IP に curl → nginx 応答
#   T5: kanata kill -9 → 再起動 → Pod Running のまま (restartCount/podIP 不変)
#   T6: kubectl delete pod → 削除完了 + shim プロセス消滅
# ---------------------------------------------------------------------------
e2e-m2: build
	@echo "==> e2e-m2: ビルド済み kanata で M2 受け入れテストを実行"
	@kubectl --context kind-kanata-dev cluster-info --request-timeout=5s >/dev/null 2>&1 || \
		(echo "ERROR: kind クラスタが起動していません。make kind-up を先に実行してください"; exit 1)
	@bash e2e/e2e-m2.sh

# ---------------------------------------------------------------------------
# e2e-m3: M3 受け入れテスト (init/マルチコンテナ/env/ConfigMap/Secret/emptyDir/downwardAPI/SA token)
#
# 前提: make kind-up 済み、make build 済み、kanata-netd 起動中
# テストシナリオ:
#   T1: kanata 起動 → Node Ready
#   T2: ConfigMap / Secret / ServiceAccount apply
#   T3: init + container-a(emptyDir) + container-b(env/CM/Secret/downwardAPI/SA token) Pod apply
#   T4: Pod Succeeded (restartPolicy: Never)、initContainerStatuses/containerStatuses 確認
#   T5: ホスト側 results emptyDir で env値・ファイルマウント・SA token を assert
#   T6: kanata kill -9 → 再起動 → Succeeded Pod が復元 (再起動なし)
#   T7: 後片付け
# ---------------------------------------------------------------------------
e2e-m3: build
	@echo "==> e2e-m3: ビルド済み kanata で M3 受け入れテストを実行"
	@kubectl --context kind-kanata-dev cluster-info --request-timeout=5s >/dev/null 2>&1 || \
		(echo "ERROR: kind クラスタが起動していません。make kind-up を先に実行してください"; exit 1)
	@bash e2e/e2e-m3.sh

# ---------------------------------------------------------------------------
# e2e-m4: M4 受け入れテスト (kubectl logs / --tail / --timestamps / --since / -f)
#
# 前提: make kind-up 済み、make build 済み、kanata-netd 起動中
# テストシナリオ:
#   T1: kanata 起動 → Node Ready
#   T2: ログ出力 Pod apply → Running
#   T3: kubectl logs → 全行 / T4: --tail=3 / T5: --timestamps / T6: --since=5s
#   T7: kubectl logs -f follow / T7.5: kanata kill -9 → 再起動 → logs 復元
#   T8: Pod 削除
# ---------------------------------------------------------------------------
e2e-m4: build
	@echo "==> e2e-m4: ビルド済み kanata で M4 受け入れテストを実行"
	@kubectl --context kind-kanata-dev cluster-info --request-timeout=5s >/dev/null 2>&1 || \
		(echo "ERROR: kind クラスタが起動していません。make kind-up を先に実行してください"; exit 1)
	@bash e2e/e2e-m4.sh

# ---------------------------------------------------------------------------
# e2e-m5: M5 受け入れテスト (kubectl exec / exec -it)
#
# 前提: make kind-up 済み、make build 済み、kanata-netd 起動中
# テストシナリオ:
#   T1: kanata 起動 → Node Ready
#   T2: sleep Pod apply → Running
#   T3: kubectl exec echo → 出力確認 (non-TTY, exit 0)
#   T4: kubectl exec exit 3 → exit code 3 伝播確認
#   T5: kubectl exec -it sh → TTY モード (PTY 割当て) 出力確認
#   T6: kubectl exec env → 環境変数 PATH 確認
#   T7: Pod 削除
# ---------------------------------------------------------------------------
e2e-m5: build
	@echo "==> e2e-m5: ビルド済み kanata で M5 受け入れテストを実行"
	@kubectl --context kind-kanata-dev cluster-info --request-timeout=5s >/dev/null 2>&1 || \
		(echo "ERROR: kind クラスタが起動していません。make kind-up を先に実行してください"; exit 1)
	@bash e2e/e2e-m5.sh

# ---------------------------------------------------------------------------
# e2e-m6: M6 受け入れテスト (CrashLoop / readiness probe / liveness probe / graceful)
#
# 前提: make kind-up 済み、make build 済み、kanata-netd 起動中
# テストシナリオ:
#   T1: kanata 起動 → Node Ready
#   T2: CrashLoop (restartPolicy:Always + exit 1) → restartCount >= 2 + CrashLoopBackOff
#   T3: readiness probe (exec) → NotReady → ファイル作成 → Ready
#   T4: liveness probe (exec) → 失敗 → コンテナ再起動
#   T5: graceful termination (SIGTERM trap + grace 超過で SIGKILL)
#   T6: kanata kill -9 → 再起動 → restartCount 復元
#   T7: Pod 削除
# ---------------------------------------------------------------------------
e2e-m6: build
	@echo "==> e2e-m6: ビルド済み kanata で M6 受け入れテストを実行"
	@kubectl --context kind-kanata-dev cluster-info --request-timeout=5s >/dev/null 2>&1 || \
		(echo "ERROR: kind クラスタが起動していません。make kind-up を先に実行してください"; exit 1)
	@bash e2e/e2e-m6.sh

# ---------------------------------------------------------------------------
# e2e-m7: M7 受け入れテスト (ClusterIP Service + CoreDNS + ゲートウェイ VM)
#
# 前提: make kind-up 済み、make build 済み、kanata-netd 起動中、
#       NAT カーネル (.artifacts/nat-kernel/vmlinux) ビルド済み
# テストシナリオ:
#   T1: kanata 起動 → Node Ready → ゲートウェイ VM 起動確認 (ip_forward + nft ベーステーブル)
#   T2: backend 2 Pod + ClusterIP Service → curl ClusterIP 200 + 2 endpoint 分散
#   T3: DNS 名解決 → curl http://<svc>.<ns>.svc.cluster.local 200
#   T4: endpoint 削除 → nft 更新 → 生存 endpoint のみ
#   T5: kanata kill -9 → ゲートウェイ VM 生存 → ClusterIP/DNS 継続 → 復帰後再同期
#   T6: Service 削除 → ClusterIP 到達不可
# ---------------------------------------------------------------------------
e2e-m7: build
	@echo "==> e2e-m7: ビルド済み kanata で M7 受け入れテストを実行"
	@kubectl --context kind-kanata-dev cluster-info --request-timeout=5s >/dev/null 2>&1 || \
		(echo "ERROR: kind クラスタが起動していません。make kind-up を先に実行してください"; exit 1)
	@[ -f .artifacts/nat-kernel/vmlinux ] || \
		(echo "ERROR: NAT カーネルが見つかりません (.artifacts/nat-kernel/vmlinux)。make build-nat-kernel を実行してください"; exit 1)
	@[ -d .artifacts/gw-image ] || \
		(echo "ERROR: gw コンテナイメージが見つかりません (.artifacts/gw-image/)。make build-gw-image を実行してください"; exit 1)
	@bash e2e/e2e-m7.sh

# ---------------------------------------------------------------------------
# e2e-m8: M8 受け入れテスト (image/rootfs GC + /metrics/resource)
#
# 前提: make kind-up 済み、make build 済み、kanata-netd 起動中、
#       NAT カーネル (.artifacts/nat-kernel/vmlinux) ビルド済み
# テストシナリオ:
#   T0: クリーンアップ + GC baseline 記録
#   T1: metrics-server デプロイ → Deployment Available
#   T2: kanata 起動 → Node Ready + テスト Pod Running
#   T3: kubectl top node 非ゼロ CPU/MEM
#   T4: kubectl top pod + /metrics/resource スモーク
#   T5: Pod 削除 → rootfs GC (shim-initfs-*/shim-rootfs-*-* 消滅)
#   T6: blob GC ログマーカー + blobs サイズ非増加
# ---------------------------------------------------------------------------
e2e-m8: build
	@echo "==> e2e-m8: ビルド済み kanata で M8 受け入れテストを実行"
	@kubectl --context kind-kanata-dev cluster-info --request-timeout=5s >/dev/null 2>&1 || \
		(echo "ERROR: kind クラスタが起動していません。make kind-up を先に実行してください"; exit 1)
	@[ -f .artifacts/nat-kernel/vmlinux ] || \
		(echo "ERROR: NAT カーネルが見つかりません (.artifacts/nat-kernel/vmlinux)。make build-nat-kernel を実行してください"; exit 1)
	@bash e2e/e2e-m8.sh

# ---------------------------------------------------------------------------
# e2e-m9: M9 受け入れテスト (launchd 常駐化 + token 認可)
#
# 前提: make kind-up 済み、make build 済み、kanata-netd 起動中、
#       NAT カーネル (.artifacts/nat-kernel/vmlinux) ビルド済み、
#       make kanata-install が利用可能 (vm-track F1 成果物)
# テストシナリオ:
#   T0: クリーンアップ + make kanata-install (launchd 登録)
#   T1: launchd 起動 + Node Ready + /tmp/kanata.log 出力確認
#   T2: token 認可 (healthz=200/notoken=401/badtoken=401/validtoken=200)
#   T3: enforce モード metrics-server 回帰 (top node 非ゼロ)
# ---------------------------------------------------------------------------
e2e-m9: build
	@echo "==> e2e-m9: ビルド済み kanata で M9 受け入れテストを実行"
	@kubectl --context kind-kanata-dev cluster-info --request-timeout=5s >/dev/null 2>&1 || \
		(echo "ERROR: kind クラスタが起動していません。make kind-up を先に実行してください"; exit 1)
	@[ -f .artifacts/nat-kernel/vmlinux ] || \
		(echo "ERROR: NAT カーネルが見つかりません (.artifacts/nat-kernel/vmlinux)。make build-nat-kernel を実行してください"; exit 1)
	@bash e2e/e2e-m9.sh

# ---------------------------------------------------------------------------
# e2e-m10: M10 受け入れテスト (CSR TLS + SubjectAccessReview 401/403)
#
# 前提: make kind-up-m10 + make build + kanata-netd 起動済み。
# kanata-m10 クラスタ (kubelet-certificate-authority 有効) を使用。
# approve-csr.sh の承認ループが control-plane + kanata 両方の CSR を処理する。
# ---------------------------------------------------------------------------
e2e-m10: build
	@echo "==> e2e-m10: ビルド済み kanata で M10 受け入れテストを実行"
	@kubectl --context $(KUBE_CONTEXT_M10) cluster-info --request-timeout=5s >/dev/null 2>&1 || \
		(echo "ERROR: kind クラスタ $(KUBE_CONTEXT_M10) が起動していません。make kind-up-m10 を先に実行してください"; exit 1)
	@[ -f .artifacts/nat-kernel/vmlinux ] || \
		(echo "ERROR: NAT カーネルが見つかりません (.artifacts/nat-kernel/vmlinux)。make build-nat-kernel を実行してください"; exit 1)
	@KUBE_CONTEXT=$(KUBE_CONTEXT_M10) bash e2e/e2e-m10.sh

# ---------------------------------------------------------------------------
# e2e-m11: M11 受け入れテスト (kubelet-csr-approver 本番化 Part D)
#
# 前提: make kind-up-m10 + make build + kanata-netd 起動済み。
# kanata-m10 クラスタ (kubelet-certificate-authority 有効) を使用。
# approve-csr.sh は使用しない(kubelet-csr-approver が自動承認する)。
# ---------------------------------------------------------------------------
e2e-m11: build
	@echo "==> e2e-m11: kubelet-csr-approver 自動承認 + CSR TLS 実証"
	@kubectl --context $(KUBE_CONTEXT_M10) cluster-info --request-timeout=5s >/dev/null 2>&1 || \
		(echo "ERROR: kind クラスタ $(KUBE_CONTEXT_M10) が起動していません。make kind-up-m10 を先に実行してください"; exit 1)
	@[ -f .artifacts/nat-kernel/vmlinux ] || \
		(echo "ERROR: NAT カーネルが見つかりません (.artifacts/nat-kernel/vmlinux)。make build-nat-kernel を実行してください"; exit 1)
	@KUBE_CONTEXT=$(KUBE_CONTEXT_M10) bash e2e/e2e-m11.sh

# ---------------------------------------------------------------------------
# e2e-m12: M12 受け入れテスト (node identity 化: client CSR bootstrap + node client cert + serving CSR)
#
# 前提: make kind-up-m10 + make build + kanata-netd 起動済み。
# kanata-m10 クラスタ (kubelet-certificate-authority 有効) を使用。
# auth-core が --bootstrap-token フラグ / node client cert 機能を実装済みであること。
# ---------------------------------------------------------------------------
e2e-m12: build
	@echo "==> e2e-m12: node identity 化 受け入れテストを実行"
	@ORIG_CTX=$$(kubectl config current-context 2>/dev/null || echo ""); \
	kubectl --context $(KUBE_CONTEXT_M10) cluster-info --request-timeout=5s >/dev/null 2>&1 || \
		(echo "ERROR: kind クラスタ $(KUBE_CONTEXT_M10) が起動していません。make kind-up-m10 を先に実行してください"; exit 1); \
	[ -f .artifacts/nat-kernel/vmlinux ] || \
		(echo "ERROR: NAT カーネルが見つかりません (.artifacts/nat-kernel/vmlinux)。make build-nat-kernel を実行してください"; exit 1); \
	KUBE_CONTEXT=$(KUBE_CONTEXT_M10) bash e2e/e2e-m12.sh; \
	if [ -n "$$ORIG_CTX" ] && [ "$$ORIG_CTX" != "$(KUBE_CONTEXT_M10)" ]; then \
		echo "==> context を $$ORIG_CTX に復元"; \
		kubectl config use-context "$$ORIG_CTX"; \
	fi

# ---------------------------------------------------------------------------
# e2e-m15: M15 受け入れテスト: distroless/scratch probe + resolv.conf 注入
#
# 前提:
#   - make kind-up-m10 済み
#   - make build 済み (kanata + kanata-pod-shim)
#   - make build-kanata-probe 済み (.build/kanata-probe/kanata-probe)
#   - make build-probe-test-image 済み (.artifacts/probe-test-image/)
#   - kanata-netd 起動中
#   - NAT カーネル (.artifacts/nat-kernel/vmlinux) ビルド済み
# ---------------------------------------------------------------------------
e2e-m15: build
	@echo "==> e2e-m15: distroless probe + resolv.conf 注入 受け入れテスト"
	@ORIG_CTX=$$(kubectl config current-context 2>/dev/null || echo ""); \
	kubectl --context $(KUBE_CONTEXT_M10) cluster-info --request-timeout=5s >/dev/null 2>&1 || \
		(echo "ERROR: kind クラスタ $(KUBE_CONTEXT_M10) が起動していません。make kind-up-m10 を先に実行してください"; exit 1); \
	[ -f .artifacts/nat-kernel/vmlinux ] || \
		(echo "ERROR: NAT カーネルが見つかりません (.artifacts/nat-kernel/vmlinux)。make build-nat-kernel を実行してください"; exit 1); \
	[ -f $(KANATA_PROBE_DEST) ] || \
		(echo "ERROR: kanata-probe が見つかりません ($(KANATA_PROBE_DEST))。make build-kanata-probe を実行してください"; exit 1); \
	[ -d $(PROBE_TEST_IMAGE_DIR) ] || \
		(echo "ERROR: probe-test イメージが見つかりません ($(PROBE_TEST_IMAGE_DIR))。make build-probe-test-image を実行してください"; exit 1); \
	KUBE_CONTEXT=$(KUBE_CONTEXT_M10) \
	KANATA_PROBE_BIN=$(abspath $(KANATA_PROBE_DEST)) \
	PROBE_TEST_IMAGE_DIR=$(abspath $(PROBE_TEST_IMAGE_DIR)) \
	PROBE_TEST_IMAGE_REF=$(PROBE_TEST_IMAGE_REF) \
	bash e2e/e2e-m15.sh; \
	if [ -n "$$ORIG_CTX" ] && [ "$$ORIG_CTX" != "$(KUBE_CONTEXT_M10)" ]; then \
		echo "==> context を $$ORIG_CTX に復元"; \
		kubectl config use-context "$$ORIG_CTX"; \
	fi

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
# e2e-regression-m12: M1〜M11 全 e2e を node identity 構成(kanata-m10)で流す回帰ハーネス
#
# 前提: make kind-up-m10 + make build + kanata-netd + NAT カーネル + GW イメージ 済み。
# M7/M8 は GW イメージが必要。それ以外は GW イメージ不要。
# 個別実行: make e2e-regression-m12 REGRESSION_TARGETS="m5 m9 m10 m11"
# ---------------------------------------------------------------------------
REGRESSION_TARGETS ?= m1 m2 m3 m4 m5 m6 m7 m8 m9 m10 m11

e2e-regression-m12: build
	@echo "==> e2e-regression-m12: M1〜M11 回帰テスト (node identity 構成)"
	@ORIG_CTX=$$(kubectl config current-context 2>/dev/null || echo ""); \
	kubectl --context $(KUBE_CONTEXT_M10) cluster-info --request-timeout=5s >/dev/null 2>&1 || \
		(echo "ERROR: kind クラスタ $(KUBE_CONTEXT_M10) が起動していません。make kind-up-m10 を先に実行してください"; exit 1); \
	[ -f .artifacts/nat-kernel/vmlinux ] || \
		(echo "ERROR: NAT カーネルが見つかりません (.artifacts/nat-kernel/vmlinux)。make build-nat-kernel を実行してください"; exit 1); \
	KUBE_CONTEXT=$(KUBE_CONTEXT_M10) bash e2e/e2e-regression-m12.sh $(REGRESSION_TARGETS); \
	if [ -n "$$ORIG_CTX" ] && [ "$$ORIG_CTX" != "$(KUBE_CONTEXT_M10)" ]; then \
		echo "==> context を $$ORIG_CTX に復元"; \
		kubectl config use-context "$$ORIG_CTX"; \
	fi

# ---------------------------------------------------------------------------
# gc-artifacts — オフライン rootfs .img 一掃 (clean/distclean の中間)
# ---------------------------------------------------------------------------
# 生存 shim がいる場合は安全のためスキップする。
# e2e-m8 の T0 前処理や手動クリーンアップに使う。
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
