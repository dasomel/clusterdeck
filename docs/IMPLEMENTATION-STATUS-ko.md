# 구현 상태

Last updated: 2026-12-24, default branch(`5f26e91`), release 0.10.0(2026-12-22) 기준. 0.10.0 항목은 소스와 대조했고, 이전 항목의 마지막 검증일은 2026-12-11(`993c07a`)입니다.

이 문서는 미래 product direction이 아니라 현재 default branch의 동작을 기록합니다.

## 구현됨

- Rust가 process/filesystem/network-sensitive operation을 소유하는 SwiftUI shell + pure-Rust core(`crates/clusterdeck-core`, UniFFI 경계 `crates/clusterdeck-ffi`, ADR-0016) 구조의 macOS-first 네이티브 desktop application.
- 자주 재생성되는 VM/Kubernetes 환경을 위한 Profile 중심 discovery/connection workflow.
- SSH key/bootstrap/alias, Bastion/ProxyJump, remote kubeconfig retrieval/normalization, Kubernetes connectivity verification 경로.
- Process execution을 위한 중앙 `CommandRunner` abstraction과 profile/SSH sink의 defensive validation.
- 사용자 파일 전체를 덮어쓰지 않는 SSH config, kubeconfig state, optional `/etc/hosts` managed-file boundary.
- `sshpass -e`/environment 처리와 private-key content를 frontend에 노출하지 않는 credential rule.
- 향후 autonomous mutation surface에 exact resolved-operation approval을 요구하는 OpenForge reduced local-tool security profile.
- Profile editor를 prefill하는 on-demand local VM detection(Colima/Lima/Vagrant). Detected 상태는 editor component state에만 유지되며 사용자가 profile을 저장하기 전까지 persist되지 않습니다 (ADR-0005 참조).
- 가져온 kubeconfig의 server endpoint를 정규화하기 위한 Kubernetes API endpoint discovery(APISIX/Ingress/Istio/Gateway API/Service), 그리고 기본/kubeconfig-manager/profile-editor 화면에 노출되는 status banner UI.
- Ingress/ApisixTls → Secret의 `ca.crt`를 discovery하여 CA별 New/Trusted/Rotated 상태를 계산하고, macOS login keychain에 대해 `security(1)`로 trust/replace/remove를 수행하며, Kubeconfig 화면의 Trusted CAs 탭에 프로필 전체를 아우르는 목록을 제공합니다 (ADR-0006 참조).
- 발견된 CA/leaf 인증서마다 health warning을 표시합니다: EKU 확장이 있고 `serverAuth` 및 `anyExtendedKeyUsage`가 모두 없을 때 경고(EKU 확장 자체가 없으면 경고하지 않음), leaf/CA 만료 임박(14일/30일 threshold, 이미 만료된 경우 별도 메시지), 발견된 host를 커버하지 않는 SAN, 구조적으로 올바르지 않은 CA(CA:TRUE/keyCertSign 누락).
- 원격 kubeconfig fetch가 `scp`를 shell-out하는 대신 SSH exec(`sudo cat` 실패 시 `cat`으로 fallback)로 읽도록 바뀌어 local temp-file permission window를 제거했습니다 (#23).
- curl Kubernetes API fallback 경로(예: macOS Sequoia Local Network Privacy로 `kubectl` 자체가 실패하는 경우)에서 TLS 인증서를 검증합니다: kubeconfig의 CA 데이터로 `--cacert` 검증하거나, CA 데이터가 없으면 curl의 system trust store를 사용하며, `-k`/`--insecure`는 사용하지 않습니다 (#24).
- Colima/Lima instance의 architecture/CPU/memory/disk 및 VM 주소 표시와 Docker context 연동을 포함한 local runtime discovery dashboard가 Infrastructure 화면의 Local Runtime 패널로 제공됩니다 (#14 Phase 1).
- Colima/Lima instance에 대한 local runtime lifecycle action(Start/Stop/Restart, VM shell 열기, instance의 Docker/kube context로 scope된 host-side shell 열기, runtime info 복사)을 추가했습니다: `LocalRuntimeProvider` enum dispatch, 모든 action 전 fresh-discovery 재확인, 동일 instance에 대한 두 번째 동시 Start/Stop/Restart를 거부하는 per-instance concurrency guard, Local Runtime 패널의 Stop/Restart 확인 모달을 포함합니다 (#14 Phase 2, ADR-0007 참조). 실제 `colima` instance(`nqa-node2`)로 검증: Stopped → Start → Running 확인 → Stop → Stopped 확인.
- 실제 대상에 대한 fresh-session replay로 `clusterdeck-connection-workflow` Agent Skill을 재검증했습니다; `openforge-maturity`는 다시 `verified`입니다 (#22).
- Host별 명시적 SSH 인증 모드(`key`, 기본값, 또는 `password`)를 추가했습니다: password 모드는 Connect, Test Connection, kubeconfig fetch 전 경로에서 일관되게 `sshpass -e`/`SSHPASS`를 사용하고, sshpass가 응답할 password prompt를 막는 `BatchMode=yes`는 생략하되 `StrictHostKeyChecking=accept-new`는 유지하며, password는 frontend state에만 존재하는 ephemeral 값입니다. 이 field가 없던 기존 profile YAML은 변경 없이 `key`로 역직렬화됩니다 (#26).
- 사용자 LaunchAgent 기반 loopback authoritative 응답기(`127.0.0.1:15353`)와 존별 `/etc/resolver` 파일을 사용하는 내장 Local DNS(`host_mapping: local_dns`): 노드 별칭과 프로필별 존은 0.6.0부터 `*.clusterdeck.internal`을 사용하며, 다음 적용 때 ClusterDeck 소유의 기존 `.local` 매핑을 제거합니다. 응답기 후보는 설치 전에 5초 제한 `--dns-responder-selftest`를 통과해야 합니다 (0.6.1, self-test 비교는 0.7.1에서 수정). 앱 시작 시 DNS agent를 죽은 것으로 판단하기 전에 최대 30초 기다립니다 (0.7.0). [ADR-0011](adr/0011-built-in-local-dns.md) 및 [Local DNS 가이드](LOCAL-DNS-ko.md) 참조.

- (0.7.0) 시작 시 GitHub Releases에 인증 없는 GET 한 번으로 업데이트를 확인하고, **ClusterDeck → Check for Updates…** 메뉴에서 수동으로 확인할 수 있습니다. 새 stable release는 브라우저에서 열어 수동 설치합니다 ([ADR-0013](adr/0013-update-check.md)).
- SSH known-host 정리는 프로세스 전체에서 직렬화되며, 기본 포트가 아니면 `[address]:port` 항목만 제거합니다.
- VMware Vagrant는 machine 디렉터리 내부에 포함된 절대 `.vmx` ID만 허용합니다. 주소 선택은 static IP, SSH-config endpoint로 probe한 private IP, SSH-config 주소 순입니다. 기존 `vagrant-<project>` 프로필은 host 이름과 프로젝트 내부 key 근거가 정확히 맞을 때만 채택합니다 ([ADR-0008](adr/0008-vm-inventory-environment-source.md) amendment).
- 사용자가 직접 실행하는 Merge로 프로필 kubeconfig를 `~/.kube/config`에 병합합니다(해당 프로필 항목만, 기본적으로 먼저 백업). 그 프로필이 이미 병합되어 있으면 Connect/verify 후 자동으로 다시 병합합니다.
- (0.7.0) 모든 패널 카드를 접고 펼 수 있으며, 카드별 열림/닫힘 상태를 기억합니다.
- (0.8.0–0.8.2) 발견된 서비스 엔드포인트(Argo CD, Grafana, Keycloak, Harbor, Gitea, Superset)의 Reveal login: 사용자 자신의 RBAC(`kubectl auth can-i`, impersonation 거부)로 제한하고, 메모리에만 보관하며 60초 후 지웁니다. admin Secret은 backend workload의 env에서 찾고, SSO로 보호되는 앱에는 Keycloak realm 사용자를 함께 표시합니다 ([ADR-0014](adr/0014-service-login-credentials.md) 참조).
- (0.8.0) API 조회용 `/usr/bin/curl` fallback은 `~/.curlrc`를 무시하고, bearer token을 argv 대신 소유자 전용 header 파일로 전달하며, 쓸 수 없는 CA나 해석되지 않는 context에서는 실패로 닫습니다.
- (0.8.1) VM private IP를 probe할 때 floating VIP(`deprecated` 또는 `/32`)를 무시하고, 실행 중인 Colima guest 안에 설치된 k3s를 감지합니다.
- (0.8.3) URL을 열 브라우저와 SSH 세션을 열 터미널을 고르는 Settings 화면(사이드바, `⌘,`), 설치되지 않은 선택은 시스템 기본값으로 대체합니다 ([ADR-0015](adr/0015-browser-and-terminal-settings.md) 참조). Colima/Lima 프로필의 저장된 SSH endpoint와 생성된 SSH config는 VM 재시작 후 현재 포트를 따르며, 정지된 VM에 대한 동작은 즉시 실패합니다.
- (0.9.0) Colima/Lima runtime, 인벤토리의 개별 machine(Colima, Vagrant), 환경 그룹 전체를 2단계 입력 확인과 lifecycle lock 아래에서 삭제합니다 ([ADR-0012](adr/0012-local-runtime-delete.md) 참조).
- (0.9.1–0.9.2) Test connection은 SSH 단계만 갱신하고 마지막으로 저장된 Kubeconfig/Verify 상태를 유지합니다. Detect local VMs는 Vagrant host에 변하는 `127.0.0.1:<port>` forward를 채우지 않습니다.
- (0.10.0) Tauri/React shell을 네이티브 SwiftUI 앱으로 교체했습니다(workflow와 디스크 상의 형식은 동일, [ADR-0016](adr/0016-rust-core-swiftui-native-shell.md)). macOS 14 이상이 필요하며, 릴리스는 `scripts/build-app.sh`로 만든 ad-hoc 서명 `.app`/`.dmg`입니다. cluster별 빠른 동작을 제공하는 menu-bar extra와 새 앱 아이콘을 추가했습니다.

## 진행 중 (In progress)

- Infrastructure VM inventory (상태: 진행 중) — 구현됨: Colima, VirtualBox, VMware Fusion(실행 중 VM만), Vagrant 관찰; provider가 제공하는 범위의 디스크·게스트 IP·생성 시각 메타데이터; 증거 기반 Kubernetes 감지; 사라진 Vagrant 프로젝트의 `stale` 표시; ID 기반 조정(reconciliation), 자원 합계, 관찰된 환경 기반 원클릭 프로필 생성. 미구현: 정지된 독립 Fusion VM, 필드별 source/freshness 기록, 버전 관리되는 자격 증명 없는 manifest import ([ROADMAP-infrastructure.md](ROADMAP-infrastructure.md) 참조) ([ADR-0008](adr/0008-vm-inventory-environment-source.md) 및 `.omc/plans/infradeck-merge.md`에 따른 InfraDeck 통합 진행 중).

## 부분적 / 환경 의존

- Unit/FakeRunner test는 application control flow를 증명하지만 실제 OpenSSH, kubectl, native filesystem, target cluster 동작을 증명하지 못합니다. Critical path 변경은 가능한 경우 real-binary/runtime evidence가 필요합니다.
- Password 모드 SSH 인증(#26)은 실제 argv/env 구성을 검증하는 unit test(`BatchMode=yes` 없음, `StrictHostKeyChecking=accept-new` 있음, `sshpass -e`와 `SSHPASS` 사용)로 커버되지만, 실제 password 인증 SSH target에 대해서는 검증하지 못했습니다: 개발 환경에 그런 target이 없었습니다(다른 real-process 검증에 쓰인 로컬 Colima VM은 key 기반 인증만 지원합니다).
- 현재 application은 macOS-first입니다. Rust 코어의 portability만으로 다른 platform 지원을 주장하지 않습니다.

## 주장하지 않음

- General Kubernetes administration console이 아닙니다.
- OpenForge security profile 문서가 autonomous agent-driven mutation을 활성화하지 않습니다.

## Evidence

- `README.md`
- `AGENTS.md`
- `docs/ARCHITECTURE.md`
- `docs/03-mvp-design.md`
- `crates/`, `macos/ClusterDeckApp/`
- repository `make verify` / CI
- PR #16 (`e7daf5bcf64786c3d253674f6f0486882d040d70`)
- commit `d4d143a` (local runtime provider, kubeconfig endpoint fetch, status banner UI)
- `docs/adr/0005-local-host-detection-prefills-profiles.md`
- `docs/adr/0006-private-ca-local-trust.md`
- commit `cee7aea` (private CA local trust merge) and commit `066f720` (CA remove/manage fast-follow)
- commit `a0045c0` (CA/leaf certificate health warnings) and commit `c3eb682` (false-positive expiry fix, issue #25)
- commit `73e2312` (kubeconfig fetch over SSH exec instead of scp, issue #23)
- commit `21458de` (TLS certificate verification on the curl Kubernetes API fallback path, issue #24)
- commit `5e617d3` (local runtime discovery dashboard, issue #14 Phase 1) and commit `e6ff486` (당시 Settings로 이동, 현재는 Infrastructure 화면)
- commit `268feab` (`clusterdeck-connection-workflow` skill re-verified, issue #22); evidence at `research/issue-22-connection-workflow-replay-2026-09-22.md`
- commit `cb85aff` and commit `24b231c` (release workflow: macOS `.dmg` draft GitHub Release on `v*` tag push, third-party Actions pinned to commit SHAs)
- branch `feat/26-password-ssh-auth` (password 기반 SSH 인증 모드, issue #26)
- `docs/adr/0008-vm-inventory-environment-source.md` (VM 인벤토리 환경 소스 및 프로필 생성)
- `docs/ROADMAP-infrastructure.md` (InfraDeck에서 보존된 인프라 로드맵)
- `.omc/plans/infradeck-merge.md` (InfraDeck 통합 계획 및 아키텍처 개정 사항)
- `docs/adr/0011-built-in-local-dns.md` (존별 `/etc/resolver` 항목을 사용하는 내장 Local DNS)
- `docs/LOCAL-DNS-ko.md` (내장 Local DNS 사용자 가이드 및 문제 해결)
- `CHANGELOG.md` (0.7.0~0.10.0) 및 release tag
- `docs/adr/0012-local-runtime-delete.md`, `docs/adr/0013-update-check.md`, `docs/adr/0014-service-login-credentials.md`, `docs/adr/0015-browser-and-terminal-settings.md`
