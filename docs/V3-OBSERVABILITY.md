# V3 Observability 실측과 장애 복구

## 1. 범위와 설치

[기존 V3 서비스](V3-LINUX-OPS.md)가 실행 중인 Ubuntu 24.04.5 LTS 전용 VM 한 대에서 측정했다.
2 vCPU, RAM 2 GiB, swap 0 MiB 환경이다. [실측 요약](../evidence/v3-observability-summary.json)에
패키지 버전, 명령 출력 발췌, 장애 전후 지표와 알림을 담았다. 시각은 UTC다.

[Promtail 지원은 2026-03-02에 종료됐다](https://grafana.com/docs/loki/latest/send-data/promtail/).
[Grafana의 릴리스 노트](https://grafana.com/docs/loki/latest/release-notes/v3-7/)에 따르면 Loki 3.7.3에서
Promtail을 제거했다. 이 VM은 Loki 3.7.11과 Grafana Alloy 1.23.0-1을 사용한다.

호스트에서 `deploy/`만 전송했다. 기존 V3의 TLS 인증서, 앱 포트, UFW 정책을 먼저 준비한다.
설치기는 관측 서비스를 멈추고 패키지와 설정을 적용하므로 재설치 중에는 수집이 끊긴다.

```powershell
$vmName = '<VM_NAME>'
multipass exec $vmName -- mkdir -m 700 /tmp/traceverity-obs-stage
multipass transfer --recursive deploy ${vmName}:/tmp/traceverity-obs-stage/
```

VM에서 다음 두 명령을 순서대로 두 번 실행한다.

```bash
cd /tmp/traceverity-obs-stage
sudo bash deploy/observability/install.sh
sudo bash deploy/observability/verify.sh
```

수정본의 설치와 검증은 두 차례 모두 exit 0이었다. 기동 직후 readiness 확인 중 HTTP 503이 발생했고
재시도 구간 안에 통과했다. `/etc/traceverity/observability-grafana.env`는 `root:root` 소유,
모드 `0600`이었다. 재설치 전후 inode, 수정 시각, 파일 내용이 같았다.

| 구성 | 수집과 보존 |
|---|---|
| Prometheus | 15초마다 수집·평가. TSDB 7일 또는 512 MB 제한 |
| node_exporter | CPU, 가용 메모리, 파일시스템 용량·inode, systemd 재시작, VM OOM 카운터 |
| blackbox_exporter | 앱 HTTP와 Nginx HTTPS의 `/api/health` 상태·본문·응답시간. HTTPS 인증서 검증 |
| Alloy | Nginx access·error 파일, 앱·운영 작업·Nginx journal, 커널 메모리 관련 로그를 Loki로 전달 |
| Loki | 로컬 파일시스템에 168시간 보존. compactor 주기 10분, 삭제 지연 2시간 |
| Grafana | 파일로 데이터소스와 대시보드를 구성하고 Prometheus와 Loki에서 조회 |

`traceverity-obs-metrics.timer`가 15초마다 실행하는 oneshot 서비스는 `prometheus` 계정으로
cgroup을 읽는다. working set은 `memory.current`에서 `inactive_file`을 뺀 값이며 하한은 0이다.
서비스의 `MemoryMax`는 32 MiB다. exporter와 Alloy, Grafana에는 별도 시계열·로그 보존 기간이 없다.

## 2. 접근 경계와 Grafana

관리 호스트에서 SSH 터널을 연 뒤 `http://127.0.0.1:3000`에서 **TraceVerity Operations**를 연다.
관리자 계정은 `admin`이다. 초기 비밀번호는 VM에서 권한 있는 관리자가 위 파일로 확인한다.
명령행 인수나 증거에 값을 남기지 않는다.

```bash
ssh -N -L 127.0.0.1:3000:127.0.0.1:3000 <SSH_USER>@<VM_IPV4>
```

VM에서 `ss -H -lnt`와 `sudo ufw status verbose`를 확인했다.
관측 포트는 모두 `127.0.0.1`에만 바인딩됐다. UFW는 active, 기본 수신 거부였다.
관리 대역에만 TCP 22·80·443을 허용했다. Alloy의 기본 그룹은 `alloy`, 보조 그룹은
`adm`과 `systemd-journal`이었다. `www-data`의 그룹은 `www-data` 하나였다.
두 계정 모두 `traceverity` 그룹에 속하지 않았다.

```powershell
foreach ($port in 3000,9090,3100,9100,9115,12345) {
    curl.exe --noproxy '*' --max-time 3 -s -o NUL "http://<VM_IPV4>:$port/"
    "$port exit=$LASTEXITCODE"
}
```

| 서비스 | TCP | Windows에서 접속한 결과 |
|---|---:|---|
| Grafana | 3000 | exit 28, 3,058 ms |
| Prometheus | 9090 | exit 28, 3,040 ms |
| Loki HTTP | 3100 | exit 28, 3,039 ms |
| node_exporter | 9100 | exit 28, 3,042 ms |
| blackbox_exporter | 9115 | exit 28, 3,056 ms |
| Alloy | 12345 | exit 28, 3,050 ms |
| Loki gRPC | 9096 | VM 내부 바인딩만 확인 |

Grafana API에서 `/api/datasources/uid/<uid>/health`는 `tv-prometheus`와 `tv-loki` 모두
`OK`였다. 두 프록시로 `probe_success`와 Loki의 source 라벨 목록을 조회했다.
두 프로브는 1이었고 Nginx, journal, 커널 로그의 source가 보였다.
`/api/dashboards/uid/traceverity-ops`는 행 구분을 포함한 패널 항목 16개를 반환했다.

VM의 root 셸에서 다음처럼 인증 정보를 표준 입력으로만 전달했다.

```bash
grafana() {
  sed -n 's/^GF_SECURITY_ADMIN_PASSWORD=/user = "admin:/p' /etc/traceverity/observability-grafana.env |
    sed 's/$/"/' | curl -fsS --config - "http://127.0.0.1:3000/api/$1"
}
grafana datasources/uid/tv-prometheus/health
grafana datasources/uid/tv-loki/health
grafana 'datasources/proxy/uid/tv-prometheus/api/v1/query?query=probe_success'
grafana datasources/proxy/uid/tv-loki/loki/api/v1/label/source/values
grafana dashboards/uid/traceverity-ops | jq '.dashboard | [.uid, (.panels | length)]'
```

## 3. 자원과 BPIC12 적재

2027-01-01 23:49:45에 아래 9개 유닛이 모두 `active`였다.
`systemctl show <unit> -p ActiveState -p MemoryCurrent -p MemoryPeak -p MemoryMax -p OOMScoreAdjust`로
조회했다. 메모리는 바이트 단위다. timer 자체에는 메모리와 OOM 속성이 출력되지 않았다.

| 유닛 | MemoryCurrent | MemoryPeak | MemoryMax | OOMScoreAdjust |
|---|---:|---:|---:|---:|
| traceverity | 117,297,152 | 194,887,680 | 1,073,741,824 | 0 |
| nginx | 5,087,232 | 11,567,104 | infinity | 0 |
| prometheus | 17,571,840 | 18,046,976 | 268,435,456 | 500 |
| prometheus-node-exporter | 2,912,256 | 2,977,792 | 67,108,864 | 500 |
| prometheus-blackbox-exporter | 3,403,776 | 3,432,448 | 67,108,864 | 500 |
| loki | 36,139,008 | 36,577,280 | 268,435,456 | 500 |
| alloy | 60,350,464 | 60,878,848 | 201,326,592 | 500 |
| grafana-server | 335,347,712 | 335,548,416 | 335,544,320 | 500 |
| traceverity-obs-metrics.timer | 해당 없음 | 해당 없음 | 해당 없음 | 해당 없음 |

```text
$ free -m
               total  used  free  shared  buff/cache  available
Mem:            1902   730    97       0        1240       1171
Swap:              0     0     0
```

Grafana의 `MemoryPeak`는 320 MiB 한도보다 4,096 바이트 높았다. 같은 기동에서
`memory.events`의 `oom_kill`과 `NRestarts`는 모두 0이었다. 앞선 설치 직후에도 피크가 같았고
`memory.stat`에서 file 101,933,056 바이트를 확인했다. cgroup 값에는 파일 캐시가 포함된다.

정상 적재는 23:44:57부터 23:45:02까지 1회 수행했다. 로컬 HTTPS로
`/var/lib/traceverity/raw/BPI_Challenge_2012.xes.gz`를
`POST /api/imports/preview?filename=BPI_Challenge_2012.xes.gz`에 보냈다.
응답의 `import.import_id`와 시험 ID `bpic2012-obs-load-probe`, 표시 이름을
`POST /api/imports/build`에 전달했다. 두 요청 모두 HTTP 200이었고 DuckDB 파일이 생성됐다.

- 적재 전후 9개 유닛이 모두 active였다. `free -m`을 0.2초씩 쉬며 25회 읽었다.
  관측한 최소 available은 **1,100 MiB**였다.
- 앱의 `MemoryPeak`는 122,781,696에서 194,887,680 바이트로 증가했다.
  `/proc/vmstat`의 `oom_kill`은 전후 0이었다.
- 시험 전 `datasets`와 `imports`는 비어 있었다. `registry.json`에 시험 ID만 있는지 확인하고
  이 파일과 시험 DB, 해당 업로드를 제거했다. 두 디렉터리가 다시 비었다.

## 4. 장애 감지와 복구

각 시험에서 Prometheus의 `/api/v1/query`와 `/api/v1/alerts`를 대조했다.
아래 `resolved`는 지표 복구 후 해당 알림이 활성 목록에서 사라진 시점이다.
시각은 폴링으로 처음 확인한 값이다. LogQL 조회는 각 시험 시작 시각부터 한정했다.

### 4.1. Nginx 업스트림 오류

`/etc/nginx/snippets/traceverity-common.conf`를 백업하고 `proxy_pass`의 로컬 포트를
8000에서 8099로 바꿨다. 변경과 복원 때마다 `nginx -t && systemctl reload nginx`가 통과했다.

| UTC | 내부 HTTP | Nginx HTTPS | TraceVerityHealthProbeDown |
|---|---:|---:|---|
| 변경 전 | 1 | 1 | 비활성 |
| 23:46:07 | 1 | 0 | firing |
| 23:46:20 | 1 | 1 | resolved |

`probe_success == 0`이 30초 지속되면 경보가 발생한다. Loki에서 다음 두 쿼리가 각각 7건을 반환했다.
첫 쿼리의 `upstream_status`는 `"502"`, `request_time`은 0.000~0.001초였다.

```logql
{source="nginx_access"} | json | status="502"
{source="nginx_error"} |= "(111: Connection refused)"
```

### 4.2. ext4 디스크 사용률

128 MiB 파일을 `mkfs.ext4`로 초기화하고 `mount -o loop`로
`/mnt/traceverity-disk-test`에 마운트했다. 실제 가용 공간이 95 MiB라서 첫 105 MiB 할당은 실패했다.
새 이미지에서 가용 바이트의 95%만 `fallocate`로 할당했다.

| UTC | `df -h` | Prometheus | TraceVerityDiskUsageHigh |
|---|---:|---:|---|
| 23:50:35 | 96% | 95.43% | firing |
| 23:50:51 | 1% | 8.64% | resolved |

경보식은 `100 * (1 - node_filesystem_avail_bytes / node_filesystem_size_bytes) > 85`를
30초간 평가한다. 전체 크기를 분모로 사용해 예약 공간도 사용률에 포함된다.
채움 파일만 삭제한 뒤 같은 마운트의 지표와 경보 해제를 확인했다.
`mountpoint`가 마운트를 확인한 뒤에야 `umount`하고 이미지와 디렉터리를 지웠다.

### 4.3. 서비스 cgroup OOM

기존 데이터가 없는 전용 VM에서만 재현한다. [기존 OOM 절차](V3-LINUX-OPS.md#53-서비스-메모리-한도-초과)에 따라
`/etc/systemd/system/traceverity.service.d/99-oom-test.conf`에 다음 값을 넣고
`systemctl daemon-reload && systemctl restart traceverity`를 실행했다.

```ini
[Service]
MemoryMax=80M
MemorySwapMax=0
```

BPIC12 preview는 HTTP 200이었다. 한도 적용 후의 지표를 먼저 확인하고
`bpic2012-obs-oom-probe`로 build를 요청했다. HTTP 502가 반환됐다.

| Prometheus 수집 시각 | working set(바이트) | 한도(바이트) | 앱 재시작 | VM OOM kill |
|---|---:|---:|---:|---:|
| 23:51:00 기본값 | 109,793,280 | 1,073,741,824 | 0 | 0 |
| 23:52:00 build 직전 | 46,510,080 | 83,886,080 | 0 | 0 |
| 23:52:15 OOM 이후 | 60,895,232 | 83,886,080 | 1 | 1 |
| 23:52:30 자동 재시작 후 | 46,366,720 | 83,886,080 | 1 | 1 |
| 23:53:15 설정 복원 후 | 62,545,920 | 1,073,741,824 | 0 | 1 |

`TraceVerityServiceMemoryOrOOM`은 사유별 조건이 15초 지속되면 발생한다.
`/api/v1/alerts`에서 build 직전에는 활성 알림이 없었다.
`traceverity_service_memory_working_set_bytes`가 한도의 85%를 넘는
`memory_near_limit`은 전후 모두 관측되지 않았다. 이 사유의 발생·해제 전이는 확인할 수 없었다.

23:52:22에 `service_restart`와 `vm_oom_kill`이 pending, 23:52:38에 두 사유 모두 firing이었다.
`node_vmstat_oom_kill`은 VM 전체 카운터라서 다음 LogQL 두 건으로 종료 대상을 확인했다.
각 쿼리의 결과는 1건이었다.

```logql
{source="journal",unit="traceverity.service"} |= "Failed with result 'oom-kill'"
{source="kernel_oom"} |= "Memory cgroup out of memory: Killed process"
```

```text
traceverity.service: Failed with result 'oom-kill'.
Memory cgroup out of memory: Killed process 14793 (piw-web)
```

drop-in, 중단된 `.duckdb.building`, 임시 TSV와 업로드를 제거하고 아래 명령을 실행했다.

```bash
sudo systemctl daemon-reload
sudo systemctl reset-failed traceverity
sudo systemctl restart traceverity
systemctl show traceverity -p MemoryMax -p MemorySwapMax -p NRestarts
```

23:52:45에 `MemoryMax=1073741824`, `MemorySwapMax=infinity`, `NRestarts=0`을 확인했다.
두 경보는 각각 `increase(node_systemd_service_restart_total{name="traceverity.service"}[10m])`와
`increase(node_vmstat_oom_kill[10m])`을 사용한다. 복구 직후에도 두 경보가 유지됐다.
2027-01-02 00:02:07에 세 규칙 모두 `inactive`, health `ok`였고 활성 알림은 0건이었다.
두 프로브도 1이었다.

## 5. 실배포 중 수정한 항목

1. Alloy의 커널 source와 대시보드 조회가 모두 `kernel`이었다. 요청한 LogQL과 일치하도록
   [수집·필터](../deploy/observability/alloy/config.alloy)와
   [패널 쿼리](../deploy/observability/grafana/dashboards/traceverity-ops.json)를
   `kernel_oom`으로 바꿨다. 기존 `kernel` 라벨은 이전 로그에 남아 있었다.
2. 첫 디스크 시험에서 `df`는 96%였지만 시계열이 없어 경보가 발생하지 않았다.
   `prometheus-node-exporter --help`에서 Ubuntu 패키지의 기본 제외 목록에 `/mnt`가 있음을 확인했다.
   [systemd 설정](../deploy/observability/systemd/prometheus-node-exporter.service.d/traceverity.conf)에서
   다른 제외 항목을 유지하고 `/mnt`를 수집 대상으로 바꿨다. 이후 이 경로 아래 다른 마운트도 경보 대상이다.

커널 라벨을 수정한 뒤 호스트 접속, 정상 적재와 Nginx 시험을 했다. 마운트 설정까지 반영해
설치·검증을 두 번 반복하고 자원, 바인딩, Grafana를 다시 확인한 뒤 디스크와 OOM 시험을 진행했다.

## 6. 복구 후 회귀와 한계

HTTPS `/api/health`는 HTTP 200, `status=ok`, canonical `ready`, unavailable 0을 반환했다.
`/api/logs/bpic2012/summary`도 HTTP 200이었다. 13,087 cases, 262,200 raw events,
164,506 analysis events, 4,336 variants로 기존 결과와 일치했다.

```bash
sudo systemctl start traceverity-{healthcheck,resource,backup}.service
systemctl show traceverity-{healthcheck,resource,backup}.service -p Result -p ExecMainStatus
sudo logrotate -d /etc/logrotate.conf
sudo bash deploy/observability/verify.sh
shellcheck deploy/install.sh scripts/ops/*.sh deploy/observability/*.sh
```

세 서비스의 `ExecMainStatus`는 0이었다. logrotate dry-run, 최종 검증, ShellCheck 0.9.0도 exit 0이었다.
운영 스크립트 3개는 저장소와 SHA-256이 같은 VM 설치본을 링크해 검사했다.
검증 후 스테이징 디렉터리, 시험 마운트, OOM drop-in, 시험 데이터와 업로드가 없는지 확인했다.

Windows에서 `$env:PIW_REQUIRE_REAL_DATA='1'`을 설정하고 `uv run pytest -q`를 실행했다.
235건이 통과했고 Starlette의 AnyIO 별칭과 PM4Py 선택 의존성 관련 경고가 2건 있었다.
`web`에서 `npm run build`가 성공했고 `npm run test:e2e`의 Chromium 테스트 2건이 통과했다.

유휴 상태와 단일 적재에서 관측한 값이다. 동시 적재, 장기 디스크 증가량, 보존 기간 경과 후 삭제,
외부 알림 전송, 클라우드 배포는 시험하지 않았다. 15초 수집 사이의 짧은 메모리 급증은 놓칠 수 있다.
각 서비스 한도를 합치면 VM 메모리를 초과하므로 한도만으로 전체 OOM 방지를 보장할 수 없다.
외부 차단은 이 Windows 호스트에서의 결과다. VM 내부의 다른 로컬 사용자는 loopback에 접근할 수 있다.
Nginx 원본 로그에는 요청 URI와 주소가 포함되므로 공개 증거에는 필요한 필드만 남겼다.
