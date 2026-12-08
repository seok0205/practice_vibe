# Phase 2: Helm 차트 패키징 및 다중 환경 엔지니어링 (Modules 1 ~ 4)

> **학습 목표**: Phase 1(`k8s/01` ~ `k8s/07`)에서 수십 개의 순수 YAML 파일로 관리하던 **Vibe Lotto 6/45 + MySQL 8.0** 전체 스택을 단 하나의 **커스텀 Helm Chart (`helm/vibe-app/`)**로 압축하고, `values-dev.yaml`과 `values-prod.yaml`만으로 다중 환경을 배포·업그레이드·롤백하는 실무 워크플로우를 완벽히 체득합니다.

---

## 1. 개념과 원리 (Why & How)

### 1.1 Helm 3의 동작 아키텍처 (클라이언트 기반 + Secret 이력 저장)
Helm 3는 클러스터 안에 별도의 서버(옛 Helm 2의 Tiller)를 설치할 필요가 전혀 없습니다.
내 Mac에 설치된 `helm` CLI가 현재 `~/.kube/config`의 권한을 그대로 사용하여 템플릿을 렌더링하고 Kubernetes API 서버에 전송합니다.

```mermaid
flowchart LR
    subgraph Local["내 Mac (Helm CLI)"]
        Chart["Chart 템플릿\n(templates/*.yaml)"]
        Values["환경별 값 파일\n(values.yaml + values-dev.yaml)"]
        Engine["Helm Template Engine\n(Go Template 렌더링)"]
        Chart --> Engine
        Values --> Engine
    end

    Engine -->|"1. 완성된 순수 K8s YAML 전송"| API["kube-apiserver"]

    subgraph Cluster["Kubernetes Cluster (vibe-cluster)"]
        API -->|"2. 리소스 일괄 생성/수정"| Resources["ConfigMap, Secret, MySQL,\nDeployment, Service, Ingress,\nNetworkPolicy, PDB"]
        API -->|"3. 릴리스 버전 이력 저장\n(sh.helm.release.v1.*)"| ReleaseSecret[("Secret (Release History)\nRevision 1, 2, 3...")]
    end
```

### 1.2 반드시 구분해야 할 핵심 용어 3가지
1. **Chart (차트)**: 리눅스의 `.deb`/`.rpm` 패키지나 "붕어빵 틀"에 해당합니다. (`helm/vibe-app/`)
2. **Values (값 파일)**: 붕어빵 틀에 넣는 "속재료(팥/슈크림)"입니다. (`values-dev.yaml`, `values-prod.yaml`)
3. **Release (릴리스)**: 하나의 Chart를 특정 네임스페이스에 실제로 구워낸 "인스턴스"입니다.
   - 같은 `vibe-app` 차트 1개로 `vibe-lotto-dev` 네임스페이스에 `lotto-dev` 릴리스를 띄우고, 동시에 `vibe-lotto-prod` 네임스페이스에 `lotto-prod` 릴리스를 띄울 수 있습니다!

### 1.3 우리가 사용한 Go Template 필수 문법 6가지 요약
| 문법 / 파이프라인 | 사용 예시 (`templates/` 내부) | 역할 및 주의점 |
| :--- | :--- | :--- |
| **`include`** | `{{ include "vibe-app.fullname" . }}` | `_helpers.tpl`에 정의한 공통 함수를 호출하여 문자열로 반환 |
| **`toYaml \| nindent N`** | `{{- toYaml .Values.resources \| nindent 12 }}` | `values.yaml`의 YAML 블록을 그대로 가져오며 줄바꿈 후 `N`칸 들여쓰기 |
| **`default` & `quote`** | `{{ .Values.image.tag \| default .Chart.AppVersion \| quote }}` | 값이 비어 있으면 대체값 사용 후 반드시 큰따옴표(`"..."`)로 감싸기 |
| **`if` / `and`** | `{{- if and .Values.networkPolicy.enabled .Values.mysql.enabled }}` | 조건에 맞을 때만 해당 리소스(Ingress, PDB, NetworkPolicy) 생성 |
| **`range`** | `{{- range $key, $val := .Values.appConfig.extraEnv }}` | 맵/리스트 항목 개수만큼 반복 렌더링 (동적 환경변수 주입) |
| **`sha256sum` (Checksum)** | `checksum/config: {{ include (... "/configmap.yaml") . \| sha256sum }}` | **ConfigMap이 바뀔 때 파드를 자동으로 롤링 업데이트**시키는 실무 필수 패턴! |

---

## 2. Phase 1 (`vibe-lotto`)과의 충돌 방지 설계 (Zero-Conflict Design)

기존에 잘 돌아가고 있는 Phase 1의 `vibe-lotto` 네임스페이스와 단 하나의 충돌도 나지 않도록 아래 3가지를 격리했습니다:
1. **별도 네임스페이스 사용**: `vibe-lotto-dev` (개발용) 및 `vibe-lotto-prod` (운영용)
2. **Service 타입 `ClusterIP` 사용**: Phase 1의 `NodePort: 30080`과 포트 충돌 방지
3. **고유 Ingress Host 분리**:
   - Phase 1: `localhost` / `lotto.vibe.local`
   - Phase 2 (DEV): **`dev.lotto.vibe.local`**
   - Phase 2 (PROD): **`prod.lotto.vibe.local`**

---

## 3. 단계별 실습 가이드 (Modules 1 ~ 4 Hands-On)

### Step 1: Helm CLI 설치 (Module 1)
```bash
# 1. Homebrew로 Helm 3 설치
brew install helm

# 2. 설치 및 버전 확인
helm version
```

### Step 2: 로컬 정적 검증 — `helm lint` & `helm template` (Module 2 & 3)
실무에서는 클러스터에 배포(`install`)하기 전에 **무조건 로컬에서 `lint`와 `template`으로 렌더링 결과를 먼저 검증**합니다!

```bash
# 1. 차트 문법 및 모범 사례 검사 (0 chart(s) failed 확인!)
helm lint ./helm/vibe-app

# 2. DEV 환경 설정으로 렌더링했을 때 어떤 순수 K8s YAML이 나오는지 로컬에서 미리 보기
#    -> 확인 포인트: replicaCount=1, PDB 없음, Ingress host=dev.lotto.vibe.local, LOG_LEVEL=DEBUG
helm template lotto-dev ./helm/vibe-app -f ./helm/vibe-app/values-dev.yaml

# 3. PROD 환경 설정으로 렌더링했을 때와 비교해 보기!
#    -> 확인 포인트: replicaCount=2, PodDisruptionBudget 생성됨!, PodAntiAffinity 활성화!, host=prod.lotto.vibe.local
helm template lotto-prod ./helm/vibe-app -f ./helm/vibe-app/values-prod.yaml | grep -E "^kind:|replicas:|host:|LOG_LEVEL"
```

### Step 3: DEV 환경 최초 배포 및 동작 검증 (Module 3 & 4)
`helm upgrade --install`은 릴리스가 없으면 새로 설치(`install`)하고, 이미 있으면 변경된 부분만 업데이트(`upgrade`)하는 **실무 CI/CD 표준 명령어**입니다!

```bash
# 1. (사전 점검) --dry-run 옵션으로 클러스터 API 서버 검증까지 미리 테스트
helm upgrade --install lotto-dev ./helm/vibe-app \
  -n vibe-lotto-dev --create-namespace \
  -f ./helm/vibe-app/values-dev.yaml \
  --dry-run

# 2. 실제 DEV 환경 배포 실행! (출력되는 NOTES.txt 안내 메시지를 읽어보세요)
helm upgrade --install lotto-dev ./helm/vibe-app \
  -n vibe-lotto-dev --create-namespace \
  -f ./helm/vibe-app/values-dev.yaml

# 3. 배포된 Helm 릴리스 목록 및 파드 상태 확인
helm list -n vibe-lotto-dev
kubectl get pods,svc,ingress,pdb,netpol -n vibe-lotto-dev

# 4. (중요!) Helm이 릴리스 버전 이력을 클러스터 내부 Secret에 저장한 것 직접 눈으로 확인하기!
kubectl get secrets -n vibe-lotto-dev
```
> `sh.helm.release.v1.lotto-dev.v1` 이라는 Secret이 보일 것입니다! 바로 저 Secret이 Helm의 버전 관리 데이터베이스입니다.

파드가 모두 `1/1 Running`이 되었다면, **Ingress 가상 도메인(`dev.lotto.vibe.local`)**으로 Phase 1 앱과 완전히 독립된 DEV 서버가 응답하는지 확인해 보세요!

```bash
curl -i -H "Host: dev.lotto.vibe.local" http://localhost/api/v1/system/info
```
> `"app_env":"dev"`, `"pod_hostname":"lotto-dev-vibe-app-..."`가 떨어지면 성공입니다!

---

### Step 4: 🔥 ConfigMap 자동 롤링 업데이트(Checksum) & `helm rollback` 체험! (Module 4 핵심)
Phase 1에서는 ConfigMap을 바꾼 뒤 수동으로 `kubectl rollout restart`를 쳐야 했습니다.
이번에는 Helm의 **`checksum/config` 어노테이션** 덕분에 **ConfigMap 값만 바꿔서 `helm upgrade`를 치면 파드가 알아서 무중단 롤링 업데이트되는 마법**을 확인해 봅시다!

```bash
# 1. --set 옵션으로 APP_NAME과 LOG_LEVEL(ConfigMap 값)만 살짝 바꿔서 Revision 2로 업그레이드!
helm upgrade lotto-dev ./helm/vibe-app \
  -n vibe-lotto-dev \
  -f ./helm/vibe-app/values-dev.yaml \
  --set appConfig.appName="Vibe Lotto 6/45 (Helm DEV v2!)" \
  --set appConfig.extraEnv.LOG_LEVEL="TRACE"

# 2. 파드들이 수동 restart 명령 없이도 'checksum/config' 변경을 감지해 자동으로 새 파드로 교체되는지 확인!
kubectl get pods -n vibe-lotto-dev

# 3. 릴리스 이력(Revision 1 -> Revision 2) 확인!
helm history lotto-dev -n vibe-lotto-dev

# 4. 새 파드 내부에 LOG_LEVEL=TRACE가 자동 반영되었는지 확인!
kubectl exec -n vibe-lotto-dev deploy/lotto-dev-vibe-app -- env | grep -E "APP_NAME|LOG_LEVEL"

# 5. [장애 복구 시뮬레이션] 단 한 줄로 Revision 1 상태로 완벽하게 롤백(Rollback)!
helm rollback lotto-dev 1 -n vibe-lotto-dev

# 6. 이력(Revision 3: Rollback to 1) 및 환경변수 원복(LOG_LEVEL=DEBUG) 확인!
helm history lotto-dev -n vibe-lotto-dev
kubectl exec -n vibe-lotto-dev deploy/lotto-dev-vibe-app -- env | grep -E "APP_NAME|LOG_LEVEL"
```

### Step 5: 같은 차트 1개로 PROD 환경(`vibe-lotto-prod`)까지 동시에 띄워보기!
단 하나의 파일(`values-prod.yaml`)만 갈아 끼워서 고가용성(`replicas: 2`, `PodAntiAffinity`, `PDB`) 운영 환경을 띄워봅니다!

```bash
# 1. PROD 환경 배포 (vibe-lotto-prod 네임스페이스)
helm upgrade --install lotto-prod ./helm/vibe-app \
  -n vibe-lotto-prod --create-namespace \
  -f ./helm/vibe-app/values-prod.yaml

# 2. 두 워커 노드에 1개씩 분산 배치되었고, PDB까지 자동 생성되었는지 확인!
kubectl get pods,pdb,ingress -n vibe-lotto-prod -o wide

# 3. PROD 도메인(prod.lotto.vibe.local)으로 API 응답 확인!
curl -i -H "Host: prod.lotto.vibe.local" http://localhost/api/v1/system/info
```

---

> **다음 단계 예고 (Phase 2 - Module 5)**:
> 여기까지 완료하시면 배포 전/후에 자동으로 DB 상태를 점검하고 테스트를 수행하는 **Helm Hooks (`pre-upgrade`, `post-install`, `helm test`)** 및 **차트 패키징/의존성(Subchart)** 심화 실습으로 넘어갑니다!
