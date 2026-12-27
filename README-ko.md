# ClusterDeck

> VM 및 Kubernetes 환경을 빠르게 발견하고 SSH/kubeconfig를 자동 연결하는 macOS 중심 데스크톱 도구

[English](README.md) | **한국어**

ClusterDeck은 VM과 Kubernetes 환경을 자주 생성·삭제·재생성하면서 IP가 변경되는 환경을 대상으로 한다. 사용자는 IP 대신 사람이 기억하기 쉬운 Profile 이름을 유지하고, ClusterDeck이 SSH 접속, 선택적 SSH 키 bootstrap, Bastion/ProxyJump, 원격 kubeconfig 가져오기, Kubernetes 연결 확인을 자동화한다.

## 현재 상태

ClusterDeck은 현재 **1.0 이전의 소스 중심 프로젝트**다. 저장소에서 확인되는 핵심 범위는 Profile, SSH, Bastion/ProxyJump, kubeconfig 가져오기·정규화, Kubernetes 연결 확인으로 이어지는 Workstation Access 흐름이다.

0.10.0(2026-12-22)까지의 릴리스는 macOS `.dmg` 파일을 제공합니다. 앱은 ad-hoc 서명되어 있어 최초 실행은 macOS가 차단합니다. [최초 실행 (Gatekeeper)](docs/COMPATIBILITY-ko.md#32-최초-실행-gatekeeper)를 따르세요. ClusterDeck의 범위는 workstation access, VM inventory, local runtime 작업이며, 대규모 Fleet 관리와 일반적인 Kubernetes 관리자 콘솔은 범위에 포함되지 않습니다.

## ClusterDeck이 Mac에서 변경하는 것

ClusterDeck은 자체 데이터 디렉터리(`~/.clusterdeck/`) 밖의 무언가를 건드리기 전에 반드시 macOS 권한 승인을 요청한다. 소유하지 않은 파일을 통째로 덮어쓰지 않으며, 명확히 표시된 블록 안에만 쓰고 그 외의 내용은 그대로 둔다. 구체적으로:

- **로그인 키체인(CA 인증서)** — 클러스터의 내부 CA를 신뢰하기로 선택하면(발견된 엔드포인트별 opt-in 동작, 또는 Kubeconfig → Trusted CAs에서), ClusterDeck은 그 인증서를 **로그인 키체인**(System 키체인이 아님)에 추가하며, SSL/TLS 신뢰 정책으로만 범위를 제한한다. 매번 macOS 자체 인증 프롬프트(암호 또는 Touch ID)가 뜬다. 신뢰된 항목은 언제든 Keychain Access.app에서 확인할 수 있고, ClusterDeck 자체(Kubeconfig → Trusted CAs, 또는 신뢰된 엔드포인트의 "제거" 동작)에서도 제거할 수 있다 — 둘 다 로컬에서 그냥 잊어버리는 게 아니라 인증서를 실제로 신뢰 해제한다.
- **`/etc/hosts`** — 기본값은 비활성화이며 Profile별 opt-in이다. 활성화하면 ClusterDeck은 클러스터 내부 도메인 항목을 하나의 표시된 블록(`# >>> ClusterDeck BEGIN (profile: <id>) >>>` … `# <<< ClusterDeck END (profile: <id>) <<<`) 안에만 macOS 관리자 권한 프롬프트를 통해 작성한다. 해당 프로필의 자기 블록만 편집한다.
  - 선택 사항인 **Gateway address**(IP): 게이트웨이가 외부 로드밸런서 뒤에 있는 클러스터(프라이빗 노드)에서, 검색된 엔드포인트를 클러스터 사설 주소 대신 이 IP로 매핑한다. 로컬 런타임의 ingress VIP가 Mac에서 라우팅되지 않으면 `gateway_address: 127.0.0.1`로 호스트 측 listener를 지정할 수 있다.
- **Local DNS (`/etc/resolver/<zone>`)** — Profile별 opt-in(`host_mapping: local_dns`). macOS Safari/Network.framework의 완벽한 호환성과 암호 입력 없는 레코드 갱신을 위해 `/etc/hosts`보다 권장된다. 사용자 LaunchAgent로 실행되는 루프백 전용 authoritative 응답기(`127.0.0.1:15353`)를 가리키는 전용 `/etc/resolver/<zone>` 파일을 작성한다. [Local DNS 사용자 가이드](docs/LOCAL-DNS-ko.md)를 참조한다.
- **`~/.ssh/config`** — ClusterDeck은 `Include ~/.clusterdeck/ssh/*.conf` 한 줄만 추가하고, 프로필별 SSH 옵션은 그 include된 디렉터리 안에 보관한다. 사용자의 config 파일에 직접 쓰지 않는다.

ClusterDeck이 추가한 모든 것을 제거하고 싶다면: Keychain Access.app(또는 ClusterDeck의 Kubeconfig → Trusted CAs 탭)에서 CA 신뢰를 해제하고, opt-in했다면 `/etc/hosts`의 표시된 블록을 삭제하고, `/etc/resolver/`에서 마커가 표시된 파일을 제거하고, `~/.ssh/config`에서 `Include` 줄을 제거하고, `~/.clusterdeck/`를 삭제하면 된다.

앱을 시작하면 인증 없이 `api.github.com`에 GET 요청 한 번을 보내 새 버전을 확인한다. 앱 이름과 버전만 전송하며 사용자나 인프라 식별자는 보내지 않는다. 화면 상단 macOS 메뉴 막대의 **ClusterDeck → Check for Updates…**에서 직접 확인하거나 새 릴리스 페이지를 브라우저로 열 수 있다. 다운로드와 설치는 사용자가 진행하며, 시작 시 확인에 실패해도 알림을 띄우지 않는다. [ADR-0013](docs/adr/0013-update-check.md)을 참조한다.

Local Runtime 패널은 주소를 확인할 수 있는 VM의 주소를 표시한다.

## 핵심 흐름

```text
IP / Host 검색
      ↓
SSH 연결 확인
      ↓
SSH Bootstrap (선택)
      ↓
SSH Alias / ProxyJump
      ↓
원격 kubeconfig 가져오기
      ↓
kubeconfig 정규화
      ↓
로컬 Profile
      ↓
Kubernetes 연결 확인
```

## 스크린샷

`scripts/gen-screenshots.sh`가 가상의 데모 데이터로 렌더링한 이미지이며, 라이트/다크 테마를 따라 표시된다.

**클러스터 대시보드** — Connect 성공 후의 연결 단계 표시, 노드 호스트 alias, 발견된 Ingress/APISIX/Gateway 엔드포인트:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/dashboard-dark.png">
  <img src="docs/screenshots/dashboard-light.png" alt="연결 완료 단계, 노드 호스트 alias, 발견된 엔드포인트 3개를 보여주는 클러스터 대시보드">
</picture>

**Connection Doctor** — 연결 구간마다 카드 하나. 아래는 Kubernetes API 구간이 실패하고 해결 동작을 제안하는 상태:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/connection-doctor-dark.png">
  <img src="docs/screenshots/connection-doctor-light.png" alt="Kubernetes API 구간 실패와 해결 동작 2개를 보여주는 Connection Doctor" width="560">
</picture>

**명령 팔레트(⌘K)** — 키보드로 클러스터를 검색하고 동작을 실행:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/command-palette-dark.png">
  <img src="docs/screenshots/command-palette-light.png" alt="클러스터 대시보드 위에 열린 명령 팔레트">
</picture>

**Overview** — 클러스터 목록, 로컬 VM 자원, 확인이 필요한 항목:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/overview-dark.png">
  <img src="docs/screenshots/overview-light.png" alt="클러스터 3개, 인프라 사용량, 확인 필요 항목 1개를 보여주는 Overview 화면">
</picture>

## 초기 범위

- macOS 중심 데스크톱 앱
- Rust 코어(`crates/clusterdeck-core`) + SwiftUI 네이티브 셸(`macos/ClusterDeckApp`), UniFFI(`crates/clusterdeck-ffi`)로 연결 — ADR-0016 참고
- 멀티 VM Host Profile
- SSH 공개키 bootstrap 및 alias 관리
- Bastion / ProxyJump
- 원격 kubeconfig fetch 및 정규화
- `kubectl` 기반 연결 확인
- Colima, VirtualBox, VMware Fusion, Vagrant 로컬 VM 인벤토리 관찰
- 감지된 멀티노드 VM 환경 기반 원클릭 프로필 생성
- /etc/resolver 기반의 내장 로컬 DNS 응답기를 통한 무프롬프트 레코드 갱신 및 Safari 완벽 호환
- 하이퍼바이저 설치 없이 사용 가능한 인앱 Demo 모드

ClusterDeck은 일반적인 Kubernetes 관리자 콘솔을 목표로 하지 않는다.

## 인프라 및 VM 인벤토리 (Infrastructure & VM Inventory)

ClusterDeck은 기존 InfraDeck에서 개발되었던 멀티 프로바이더 VM 인벤토리 관찰 기능을 통합하였다([ADR-0008](docs/adr/0008-vm-inventory-environment-source.md)). 로컬 VM 및 환경을 관찰하고, 자원 할당량(CPU, RAM, 디스크 GiB 단위)을 종합 표시하며, 발견된 환경에서 "클러스터 설정" 클릭 한 번으로 접속 가능한 Profile을 즉시 자동 저장한다.

### 프로바이더 지원 현황

사용하는 프로바이더만 설치하면 된다. ClusterDeck은 읽기 전용 및 제한된 실행(10초 타임아웃, 2 MiB 버퍼 제한, 셸 미사용)으로 인벤토리를 조회한다.

| Provider | Discovery source | Current data | Limitations |
| --- | --- | --- | --- |
| Colima | `colima list --json` | Profile, 상태, CPU, RAM, 디스크 용량, 데이터 디스크 사용량, 생성 시각, advertised address | Kubernetes 상태는 아래 공통 감지를 따른다 |
| VirtualBox | `VBoxManage list vms`, `showvminfo`, `showmediuminfo`, `guestproperty` | 등록된 VM, UUID, 상태, CPU, RAM, 디스크 용량/사용량, 생성 시각; 실행 중일 때 게스트 IP | 게스트가 IP를 보고할 때만 표시 |
| VMware Fusion | 번들 `vmrun -T fusion list`, VMX 파일 | 실행 중인 VM, CPU, RAM, VMDK 디스크 용량/사용량, 생성 시각; `getGuestIPAddress`로 게스트 IP | 정지된 독립 VM은 목록에 없음; IP는 VMware Tools 실행 필요 |
| Vagrant | `vagrant global-status`, `.vagrant/.../id`, `vagrant ssh-config` | 프로젝트, 상태, orchestrator/runtime 관계; VMware의 VMX/디스크 데이터; static 또는 SSH-config 주소 | VMware host는 static IP, SSH-config endpoint로 probe한 private IP, SSH-config 주소와 inventory IP 순으로 선택한다. 다른 provider는 기존 순서를 유지한다. 절대 경로 VMware `.vmx` machine ID는 해당 machine 디렉터리 안에 있을 때만 허용한다. 기존 `vagrant-<project>` 프로필은 host 이름이 정확히 일치하고 프로젝트 내부 key 근거가 있을 때만 그대로 채택한다. 프로젝트나 `.vagrant` 데이터가 사라지면 `stale`로 표시하며 미지원 provider는 건너뛴다 |

IP가 있는 머신의 Kubernetes 상태는 kubeconfig server 호스트와 6443 포트에 대한 500 ms TCP probe로 판단한다(`kubeconfig server`, `API server reachable (6443)`, `not detected`, IP가 없으면 `unknown`). 자격 증명은 읽지 않는다.

> **독립형 CLI 관련 안내:** 기존 `infradeck` 독립형 CLI는 ClusterDeck 백엔드로 흡수되면서 공개 Rust 라이브러리 크레이트 API가 불필요하게 확장되는 것을 방지하기 위해 별도 바이너리로는 제공되지 않는다. 예제 인벤토리 확인은 데스크톱 앱 내의 **Demo 모드**를 통해 직접 이용할 수 있다.

## 설정: 브라우저와 터미널

**Settings** 화면(사이드바 또는 `⌘,`)에서 URL을 열 **브라우저**와 SSH 세션·VM 셸을 열 **터미널**을 설치된 앱 중에서 고를 수 있다. 이 Mac에 실제로 설치된 앱만 표시되며(새로 설치했다면 재검색 버튼 사용), "System default" / "Terminal (default)"는 기존 동작을 유지하며, 설치되지 않은 앱을 골라 둔 경우 알림과 함께 기본값으로 대체된다. 릴리스 페이지와 Finder 열기는 항상 시스템 기본값을 쓴다.

- 브라우저: Safari, Chrome, Firefox, Edge, Brave, Arc, Vivaldi, Opera, Whale, Orion, Zen.
- 터미널: Terminal, iTerm2, Ghostty, WezTerm, kitty, Alacritty, Tabby. 기본이 아닌 터미널에서는 `Include ~/.clusterdeck/ssh/*.conf` 블록을 통해 `ssh <alias>`를 실행한다.
- `~/.clusterdeck/settings.json`(권한 `0600`)에 앱 번들 ID로 저장된다.
- VM "context shell"의 `kubectl` alias는 Terminal과 iTerm2에서만 유지되며, 다른 터미널에서는 `DOCKER_CONTEXT` export만 적용된다.

## 첫 성공 기준 (First Verified Success)

앱이 실행되는 것만으로는 성공으로 보지 않는다. 하나의 Profile이 아래 세 단계를 모두 통과했을 때 **첫 성공**으로 본다.

1. **SSH** — 직접 접속 또는 Bastion을 통해 선택한 Host에 실제로 도달한다.
2. **kubeconfig** — 원격 kubeconfig를 가져와 로컬 Profile용으로 정규화하며, credential을 로그나 공개 문서에 노출하지 않는다.
3. **Kubernetes API** — 정규화된 context로 `kubectl get nodes`와 같은 실제 API 호출에 성공한다.

개발 중 수동 교차 검증 예시는 다음과 같다.

```bash
ssh <profile-host> true
kubectl --context <normalized-context> get nodes
```

SSH는 성공했지만 Kubernetes API가 실패하면 완전한 Profile 성공이 아니라 부분 연결로 취급한다. Discovery, SSH bootstrap, kubeconfig 처리, Kubernetes 검증 사이의 책임 경계는 Architecture와 MVP Design 문서를 참고한다.

## 보안

공개 저장소이므로 실제 IP, hostname, 비밀번호, private key, kubeconfig, token, 인증서 등을 문서·이슈·테스트·스크린샷에 포함하지 않는다.

## 개발

macOS 14+, Xcode(Swift 6), Rust 툴체인이 필요합니다.

```bash
make dev        # ClusterDeck.app 빌드 후 실행
make release    # dist-app/ 에 ad-hoc 서명된 .app 및 .dmg 생성
```

ad-hoc 서명은 빌드마다 바뀌므로, 다시 빌드할 때마다 macOS가 개인정보 보호 권한(예: `~/Documents`에 있는 키 접근)을 다시 묻습니다. 로컬에서 다시 빌드해도 권한을 유지하려면 키체인에 있는 고정 서명 ID로 서명하세요: `CLUSTERDECK_SIGN_IDENTITY="<이름>" make dev` (`security find-identity -v -p codesigning`으로 목록 확인).

검증(로컬 게이트이며 CI도 같은 단계를 실행합니다):

```bash
make verify     # cargo fmt/clippy/test, swift test, 앱 빌드
```

## 문서 안내

- [Architecture](docs/ARCHITECTURE.md) — Workstation Access 계층과 책임 경계
- [MVP Design](docs/03-mvp-design.md) — MVP 동작과 설계 상세
- [Local DNS](docs/LOCAL-DNS-ko.md) — 내장 루프백 DNS 응답기, 존별 /etc/resolver 설정 및 문제 해결
- [Contributing](CONTRIBUTING.md) — 기여 절차
- [Security](SECURITY.md) — 보안 정책과 취약점 제보
- [Repository Engineering Rules](AGENTS.md) — 저장소 엔지니어링 계약

현재 코드와 오래된 설계 문서가 충돌하면 현재 소스와 명시적으로 검증된 동작을 우선한다. 아키텍처 경계가 바뀌면 관련 설계 문서도 같은 변경에서 갱신한다.

## 기여 / 피드백

IP가 자주 바뀌는 VM, Bastion, 원격 kubeconfig 환경에서의 외부 피드백이 특히 유용하다. 재현 가능한 실패는 GitHub Issues로 제보하되 실제 내부 인프라 정보는 제거한다.

## License

Apache License 2.0. [LICENSE](LICENSE) 참조.
