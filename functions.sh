#!/usr/bin/env bash

set -u # Unbound variable errors are not allowed

rploaderver="1.4.7.9"
builddate="2026.12.30"
redpillmake="prod"

# raw.githubusercontent.com 은 경로 기준으로 최대 5분(max-age=300) CDN 캐싱한다.
# push 직후 재빌드하면 방금 고친 로직 대신 구버전이 그대로 내려와 디버깅을
# 헷갈리게 만드는 사고가 실측 확인되어(2026-08-18), curl 을 감싸는 함수를 두고
# raw.githubusercontent.com 을 향하는 모든 curl 호출(.pat/extractor/friend
# 다운로드 등 이 파일 안의 60여 곳 포함)에 요청마다 바뀌는 쿼리스트링을 자동으로
# 붙여 캐시를 우회한다(쿼리스트링이 다르면 캐시 키가 달라져 항상 MISS 로 최신을
# 받아옴을 실측 확인). 다른 도메인(GitHub API, 릴리즈 자산 등)은 건드리지 않는다.
# menu.sh 에도 동일 정의가 있다(중복 정의는 무해 - bash 는 마지막 정의를 쓴다);
# 이 파일이 menu.sh 를 거치지 않고(menu_t.sh/menu_m.sh 등에서) 직접 소싱되는
# 경로도 있어 이 파일 자체에도 넣어 항상 보장한다.
function curl() {
    local _args=() _a
    for _a in "$@"; do
        case "${_a}" in
            *raw.githubusercontent.com*)
                if [[ "${_a}" == *\?* ]]; then
                    _a="${_a}&_cb=$(date +%s%N 2>/dev/null || date +%s)"
                else
                    _a="${_a}?_cb=$(date +%s%N 2>/dev/null || date +%s)"
                fi
                ;;
        esac
        _args+=("${_a}")
    done
    command curl "${_args[@]}"
}

# Alpine(musl) 이식 판별. ttyd 단일화 전략(docs/alpine-migration-plan.md §4)에 따라
# X11/urxvt/glibc 로케일 스택과 TinyCore 커널 전용 .tcz(scsi-*-tinycore64 등) 분기를
# Alpine 환경에서 건너뛰기 위해 사용.
is_alpine() {
  [ -f /etc/alpine-release ]
}

# 2026-08-16 (테스트 트랙 전용): /home/tc/user_config.json 과
# /mnt/${loaderdisk}3/user_config.json 이 별개 파일로 관리되어 온
# 문제에 대한 개선. 지금까지는 xtcrp.tgz 에 번들된(빌드 시점 기준,
# 최신이 아닐 수 있는) 사본이 매 세션 /home/tc 로 풀리고, 이후
# lastsessiondir 복원이나 mshell_auto_rebuild()의 cp+backuploader()
# 처럼 곳곳에서 수동으로 두 파일을 맞춰줘야 했다 - 그중 한 지점이라도
# 빠지면 두 사본이 어긋난다(오늘 MSHELL Manager auto-rebuild 개발
# 중에도 usb_line 재동기화 누락으로 실제로 겪은 문제).
#
# functions.sh(안정 트랙)에는 넣지 않는다 - 이 심볼릭 링크 전환은
# functions.sh/menu_m.sh 전역의 $userconfigfile(/home/tc/user_config.json)
# 참조 지점이 실제로 심볼릭 링크를 문제없이 다루는지 충분히 검증되기
# 전까지는 안정 트랙 사용자에게 영향이 가면 안 된다.
#
# 실기 확인(Alpine 부팅 환경 - tcrpfriend 자체의 TinyCore boot.sh 와는
# 완전히 별개): 이 파티션은 rebuildfstab 이 만들어 둔
# noauto,users,umask=000 fstab 항목만 있고 자동 마운트되지 않는다.
# 그래서 존재 여부만 확인하고 넘어가면 안 되고, 이 파일의 다른
# 호출부(예: my() 안의 "Mounting partition N" 단계)와 동일하게
# ensure_loader_partition_mounted() 로 직접 마운트를 보장해야 한다
# (umask=000 라 uid= 를 따로 안 줘도 tc 가 바로 쓸 수 있다).
mshellSymlinkUserConfig() {
  # set -u trips on ${loaderdisk} itself (not just a downstream use of
  # an empty value) if the variable has never been assigned at all in
  # this shell - the :- form is required here, plain [ -z "${var}" ]
  # is not safe for a truly-undeclared variable under set -u.
  [ -z "${loaderdisk:-}" ] && getloaderdisk
  [ -z "${loaderdisk:-}" ] && return 0
  # nvme/mmc/block disks need a trailing "p" before the partition
  # number (nvme0n1p3, not nvme0n13) - that correction only happens as
  # a side effect of getBus() (functions.sh:3137-3139), not inside
  # getloaderdisk() itself. Skipping this left ${loaderdisk}3 pointing
  # at a path that was never actually mounted on those bus types.
  getBus "${loaderdisk}" >/dev/null

  # This environment (Alpine, confirmed on real hardware - not
  # tcrpfriend's own TinyCore boot.sh, a completely separate boot
  # environment) never auto-mounts partition 3: rebuildfstab only
  # writes a noauto,users,umask=000 fstab line for it, the actual
  # `mount` still has to happen explicitly. A plain existence/-w check
  # here silently no-ops before that mount ever occurs (confirmed the
  # hard way - functions.sh sourcing happens well before it), so this
  # has to actively ensure the mount the same way every other caller
  # in this file already does, not just check for it. As a side effect
  # this also (re)points /mnt/tcrp at the current /mnt/${loaderdisk}3
  # (see _sync_tcrp_alias()) - this call must run on EVERY invocation,
  # even when /home/tc/user_config.json is already a symlink below,
  # because maintaining /mnt/tcrp is this call's job, not something the
  # early-return-if-already-linked check further down should skip.
  # (Confirmed the hard way: with the early return placed before this
  # call, a device that was symlinked before /mnt/tcrp existed would
  # never create it - functions.sh sourcing kept short-circuiting here.)
  ensure_loader_partition_mounted "3" || return 0

  [ -L /home/tc/user_config.json ] && return 0

  local part_cfg="/mnt/tcrp/user_config.json"

  if [ ! -f "${part_cfg}" ]; then
    # First run against this partition (or an image predating this
    # change) - the RAM copy is still the only record, so it becomes
    # the seed for the partition copy rather than being discarded.
    [ -f /home/tc/user_config.json ] || return 0
    cp -f /home/tc/user_config.json "${part_cfg}" 2>/dev/null || return 0
  fi

  rm -f /home/tc/user_config.json
  ln -s "${part_cfg}" /home/tc/user_config.json
}

# dialog(cdialog)의 "--menu/--checklist ... height width 0"(menu-height 자동) 계산이
# 신버전(Alpine, 1.3-20260107 계열)에서 항목이 여러 개여도 1줄만 보여주고
# 나머지를 스크롤 뒤로 숨기는 회귀가 있음(TC의 구버전 1.3-20171209는 정상).
# 세 번째 인자(menu-height)를 실제 항목 수(인자 $1) 기준으로 계산해 대체.
# 항목 수를 모르는 호출부는 인자 생략 시 5로 대체(고정 큰 값으로 박스가
# 쓸데없이 커지는 것을 피하기 위함).
dlgmenuheight() {
  local n="${1:-5}"
  local rows
  rows=$(tput lines 2>/dev/null) || rows=24
  local max=$((rows - 10))
  [ "$max" -lt 3 ] && max=3
  [ "$n" -lt 1 ] && n=1
  [ "$n" -gt "$max" ] && n="$max"
  echo "$n"
}

# AMD GPU 유무 판정. 예전엔 `lspci -nn | grep -qi 'VGA.*\[1002:'`처럼 PCI
# 클래스 문자열에 "VGA"가 들어간 것(클래스 0300)만 잡았는데, 이건
# tools/install-amdgpu-addon.sh가 런타임 SPK 스테이징에 쓰는 감지 범위
# (0300/0302/0380)보다 좁다 - 0302(3D controller)나 0380(Display
# controller)로 잡히는 AMD GPU(헤드리스/서버용 카드에서 흔함)는 VGA
# grep으로는 안 걸린다. 그 결과 런타임 SPK는 정상적으로 깔리는데
# firmwareamdgpu.tgz(커널 모듈이 실제로 필요로 하는 펌웨어)는 "AMD GPU
# 없음"으로 오판되어 initrd에서 빠져버리는 불일치가 있었다(2026-08-29,
# 사용자 지적으로 발견). 세 클래스를 전부 확인하도록 통일한다.
detect_amd_gpu() {
  local gpu_class
  for gpu_class in 0300 0302 0380; do
    lspci -n -d "1002::${gpu_class}" 2>/dev/null | grep -q . && return 0
  done
  return 1
}

# fdisk 절대경로. alpine-redpill은 항상 Alpine 위에서 도는 구조라
# is_alpine 분기가 불필요 - Alpine의 util-linux는 /sbin/fdisk에 설치됨.
# 하드코딩된 경로가 "command not found"로 조용히 실패하던 것을 실측
# 확인(2026-07-12)해 동적 해석으로 교체.
FDISK="$(command -v fdisk 2>/dev/null || echo /sbin/fdisk)"

# gdisk 절대경로. 2TB 초과 디스크(GPT) 주입 경로가 TinyCore 시절의
# /usr/local/sbin/gdisk 를 하드코딩하고 있었는데, Alpine의 gptfdisk 패키지는
# /usr/bin/gdisk 에 설치한다. 게다가 그 호출들은 전부 출력을 /dev/null 로
# 버려서(> /dev/null 2>&1) "command not found"가 보이지도 않고, 파티션이
# 안 만들어진 채 다음 단계(blockdev --rereadpt, mount)에서 엉뚱하게 실패했다.
# FDISK 와 동일하게 동적 해석으로 교체(2026-08-21 실기 확인).
GDISK="$(command -v gdisk 2>/dev/null || echo /usr/sbin/gdisk)"

# 자동 업데이트(safe_fetch/git clone) 대상 브랜치. main은 v1.3.1.1에서 동결
# (더 이상 업데이트 없음), alpine-redpill이 v1.4.0.0부터 이어받았다(2026-07-15).
# 2026-07-22: is_alpine()으로 분기하던 것을 제거 - mshell(Alpine)뿐 아니라
# xTCRP(Buildroot friend 커널, is_alpine()이 거짓)도 이제 alpine-redpill
# 브랜치로 관리되는데, 이 분기 때문에 xTCRP가 my.sh.gz/modules.alias.*를
# 계속 stale main에서 받아와 "menu.sh test 실행 시 v1.3.1.1로 회귀"하는
# 사고가 실측 확인됨(152 실기, menu.sh의 UPDATE_BRANCH와 동일한 버그 패턴).
build="alpine-redpill"

# Keep the test-track loader version check separate from the production
# detour path. The detour itself is enabled only for catalog-confirmed targets
# and uses the pinned public kernel manifest below.
DETOURBMI2_TEST_VERSION="1.4.7.0"
DETOURBMI2_MANIFEST_SHA256="99616c0a9e3121a710255338481e614eeebdb45bf45af07e97edb5c20879a74b"

modalias4="https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/$build/modules.alias.4.json.gz"
modalias3="https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/$build/modules.alias.3.json.gz"

timezone="UTC"
ntpserver="pool.ntp.org"
userconfigfile="/home/tc/user_config.json"

# Keep the configuration persistence check in the shared function library so
# both menu_m.sh and the Buildroot boot.sh auto-rebuild path use the same rule.
function sync_part_config() {
    [ -L "$userconfigfile" ] && return 0
    sudo cp "$userconfigfile" "/mnt/${tcrppart}/user_config.json"
}

function chk_filetime_n_backup() {
    local before_hash="${1:-}"
    local after_hash

    after_hash="$(sha256sum "$userconfigfile" 2>/dev/null | awk '{print $1}')"
    echo "user_config.json before: ${before_hash:-unavailable}"
    echo "user_config.json after : ${after_hash:-unavailable}"

    if [ -n "$before_hash" ] && [ -n "$after_hash" ] && [ "$before_hash" != "$after_hash" ]; then
        echo "$userconfigfile changed, need to backup!"
        sync_part_config
        backuploader
    fi
}

function refresh_userconfig_hash() {
    userconfig_before_hash="$(sha256sum "$userconfigfile" 2>/dev/null | awk '{print $1}')"
}

# user_config.json 의 general.<addon> 값은 "다음 빌드 때 이 addon 을 자동으로
# 다시 넣어줄지"에 대한 사용자 의도를 담는 플래그다 - 실제로 빌드에 포함되는지는
# bundled-exts.json 에 그 키가 있느냐가 유일한 진실이다. 새 세션에서
# bundled-exts.json 이 GitHub 기본값으로 새로 클론되면(vmtools-qemuga 는 upstream
# 기본 목록에 없음) 이 둘이 어긋난다 - 메뉴는 이전 세션에 저장된 플래그를 보고
# "이미 추가됨"으로 표시하는데 실제 파일엔 없어서 빌드에서 조용히 누락되는
# 버그가 실기에서 확인됐다(2026-08-27). menu_m.sh(대화형)와 buildloader()
# (MSHELL Manager 헤드리스 재빌드 경로)양쪽에서 빌드 직전에 호출해, 의도한
# addon 이 파일에 없으면 대화형 확인 없이 조용히 다시 넣어준다.
function migrate_vmtools_addon() {
    local bundled="/home/tc/redpill-load/bundled-exts.json" updated
    # Preserve existing user choice while moving from the former addon ID.
    if [ -f "${userconfigfile}" ] && jq -e '.general | has("vmtools")' "${userconfigfile}" >/dev/null 2>&1; then
        updated=$(jq '.general["vmtools-qemuga"] //= .general.vmtools | del(.general.vmtools)' "${userconfigfile}") || return 1
        write_user_config_json "${userconfigfile}" "${updated}" || return 1
    fi
    if [ -f "${bundled}" ] && jq -e 'has("vmtools")' "${bundled}" >/dev/null 2>&1; then
        updated=$(jq '. | del(.vmtools) | .["vmtools-qemuga"] = "https://raw.githubusercontent.com/PeterSuh-Q3/tcrp-addons/main/vmtools-qemuga/rpext-index.json"' "${bundled}") || return 1
        printf '%s\n' "${updated}" > "${bundled}" || return 1
    fi
}

function reconcile_addon_flags() {
    local addon flag bundled="/home/tc/redpill-load/bundled-exts.json"
    migrate_vmtools_addon || return 1
    [ -f "${bundled}" ] || return 0
    for addon in vmtools-qemuga nvmesystem sanmanager-repair; do
        flag="$(readConfigKey "general" "${addon}")"
        if [ "${flag}" = "true" ] && ! jq -e --arg k "${addon}" 'has($k)' "${bundled}" >/dev/null 2>&1; then
            jsonfile=$(jq --arg k "${addon}" --arg url "https://raw.githubusercontent.com/PeterSuh-Q3/tcrp-addons/main/${addon}/rpext-index.json" \
                '. + {($k): $url}' "${bundled}") && echo "${jsonfile}" | jq . > "${bundled}"
            echo "[reconcile_addon_flags] ${addon} was enabled (general.${addon}=true) but missing from bundled-exts.json - re-added automatically."
        fi
    done
}
# pats.json is kept at a persistent location (/home/tc) so that a redpill-load
# directory clean/re-clone (e.g. after a failed build) does not remove the DSM
# version source. It is mirrored into redpill-load/config for the loader build.
configfile="/home/tc/pats.json"
configfile_loader="/home/tc/redpill-load/config/pats.json"

gitdomain="raw.githubusercontent.com"
mshellgz="my.sh.gz"
mshtarfile="https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/$build/my.sh.gz"

#Defaults
smallfixnumber="0"

kver3platforms="bromolow braswell avoton cedarview"
kver5platforms=$(jq -er '.platform_policy.kernel5_platforms | if type == "array" then join(" ") else error("missing platform policy") end' "${MSHELL_DSM_CATALOG:-${MSHELL_SCRIPT_ROOT:-/home/tc}/config/dsm-targets.v1.json}" 2>/dev/null) || kver5platforms=""
nosas5platforms="bromolow broadwellntbap broadwellnkv2 purley"
dsm6notsupported="broadwellntbap"

# 전역 변수로 플래그 설정 (한번 Y면 영구 유지)
R8168_YN="N"
R8168_DETECTED="N"  # 한번만 체크하는 플래그

# ipsettings는 원래 flat object(NIC 1개) 스키마였다가 멀티 NIC(최대 8포트)
# 지원을 위해 배열로 바뀌었다(2026-08-27). 예전 flat object 설정을 만나면
# primary:true를 붙인 1-원소 배열로, 그 외 null/누락이면 빈 배열로 감싸
# 이후 모든 코드가 항상 배열이라고 가정할 수 있게 한다. proxy와 DNS는 NIC
# 개념이 아니므로(DNS는 특히 Linux resolv.conf가 인터페이스를 구분하지 않아
# NIC별로 둬도 "그 NIC 전용"으로 격리되지 않는다 - 2026-08-28, NIC별 DNS
# 입력 UI를 두고 나서 나온 설계 정정) 최상위 .netproxy.ipproxy /
# .netdns.ipdns로 옮긴다. 몇 번을 호출해도 안전하도록 매 단계 멱등이며,
# tcrpfriend의 boot.sh에도 동일한 로직이 별도 구현되어 있다(별개의
# buildroot rootfs라 이 파일을 source할 수 없음).
function write_user_config_json() {
    local cfg="$1" json="$2" tmp target
    [ -n "${cfg}" ] || return 1

    tmp=$(mktemp /tmp/mshell-user-config.XXXXXX) || return 1
    if ! printf '%s\n' "${json}" | jq . > "${tmp}"; then
        rm -f "${tmp}"
        return 1
    fi
    target="${cfg}"
    if [ -L "${cfg}" ]; then
        target=$(readlink -f "${cfg}" 2>/dev/null) || {
            rm -f "${tmp}"
            return 1
        }
    fi
    if ! sudo cp -f "${tmp}" "${target}"; then
        rm -f "${tmp}"
        return 1
    fi
    rm -f "${tmp}"
}

function migrate_ipsettings_schema() {
    local cfg="$1" t json oldproxy olddns
    [ -f "${cfg}" ] || return 0
    t="$(jq -r '(.ipsettings // [] | type)' "${cfg}" 2>/dev/null)"

    if [ "${t}" = "object" ]; then
        oldproxy=$(jq -r '.ipsettings.ipproxy // empty' "${cfg}" 2>/dev/null)
        olddns=$(jq -r '.ipsettings.ipdns // empty' "${cfg}" 2>/dev/null)
        json=$(jq 'if (.ipsettings.ipset // "") == "static" and (.ipsettings.ipaddr // "") != "" then
                .ipsettings = [ (.ipsettings | del(.ipproxy, .ipdns) | . + {primary:true}) ]
            else
                .ipsettings = []
            end' "${cfg}")
        [ -n "${oldproxy}" ] && json=$(echo "${json}" | jq --arg p "${oldproxy}" '.netproxy.ipproxy = $p')
        [ -n "${olddns}" ] && json=$(echo "${json}" | jq --arg d "${olddns}" '.netdns.ipdns = $d')
        write_user_config_json "${cfg}" "${json}" || return 1
    elif [ "${t}" != "array" ]; then
        json=$(jq '.ipsettings = []' "${cfg}") || return 1
        write_user_config_json "${cfg}" "${json}" || return 1
    fi

    # Drop incomplete static-IP placeholders before counting or applying them.
    # A blank scaffold such as {ipset:"", ipiface:"", ipaddr:"", ...} was
    # previously treated as a configured static network. That disabled DHCP's
    # gateway route even though no static address or gateway could be applied.
    # Keep only entries usable by apply_saved_static_ip(); require at least one
    # valid gateway candidate so an incomplete static setup falls back to DHCP.
    # For multiple NICs, retain all valid addresses and make the existing
    # primary gateway owner win, or promote the first entry that has a gateway.
    json=$(jq '
      def valid_ipv4:
        type == "string" and
        test("^((25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\\.){3}(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])$");
      def valid_cidr:
        type == "string" and
        test("^((25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\\.){3}(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])/(3[0-2]|[12]?[0-9])$");
      .ipsettings = (
        [ .ipsettings[]?
          | select(type == "object")
          | select((.ipset // "static") == "static")
          | select((.ipiface // "") | type == "string" and test("^eth[0-7]$"))
          | select((.ipaddr // "") | valid_cidr)
          | .ipset = "static"
        ] as $entries
        | ([ $entries | to_entries[] | select(.value.primary == true and (.value.ipgw | valid_ipv4)) ][0]
           // [ $entries | to_entries[] | select(.value.ipgw | valid_ipv4) ][0]) as $primary
        | if $primary == null then []
          else [ $entries | to_entries[]
                 | .value + {primary: (.key == $primary.key)} ]
          end
      )
      | (if ((.ipsettings|type)=="array") and (([.ipsettings[]? | select((.ipdns? // "") != "")] | length) > 0)
              and ((.netdns.ipdns // "") == "")
          then .netdns.ipdns = ([.ipsettings[] | select((.ipdns? // "") != "")][0].ipdns)
          else . end)
      | (if (.ipsettings|type)=="array" then .ipsettings = [.ipsettings[] | del(.ipdns)] else . end)
      | (if ((.ipsettings|type)=="array") and ((.ipsettings|length) > 0)
              and (([.ipsettings[] | select(.primary==true)] | length) == 0)
          then .ipsettings[0].primary = true
          else . end)
      # netproxy/netdns는 값을 한 번도 저장한 적 없으면 키 자체가 아예
      # 없어서, user_config.json을 직접 열어보면 ipsettings 옆에 대표
      # DNS/프록시 설정이 어디 있는지 안 보인다는 혼란을 준다(실기 지적,
      # 2026-08-29). ipsettings처럼 빈 스캐폴드를 항상 남겨 다른 블록들과
      # 동일하게 보이도록 한다.
      | (if (.netproxy|type)!="object" then .netproxy = {"ipproxy": ""} else . end)
      | (if (.netdns|type)!="object" then .netdns = {"ipdns": ""} else . end)
    ' "${cfg}") || return 1
    write_user_config_json "${cfg}" "${json}"
}

# Stop the DHCP client currently associated with one interface without
# disturbing leases on other NICs.  Alpine uses BusyBox udhcpc whereas FRIEND
# commonly uses dhcpcd, so both implementations must be covered.
function stop_dhcp_client_for_iface() {
    local ethdev="$1" udhcpc_pidfile udhcpc_pid
    [ -n "${ethdev}" ] || return 0

    if command -v dhcpcd >/dev/null 2>&1; then
        sudo dhcpcd -k "${ethdev}" >/dev/null 2>&1 || true
    fi
    for udhcpc_pidfile in "/var/run/udhcpc.${ethdev}.pid" "/run/udhcpc.${ethdev}.pid"; do
        if [ -r "${udhcpc_pidfile}" ]; then
            udhcpc_pid=$(cat "${udhcpc_pidfile}" 2>/dev/null)
            case "${udhcpc_pid}" in
                ''|*[!0-9]*) ;;
                *)
                    if sudo test -r "/proc/${udhcpc_pid}/cmdline" \
                        && sudo tr '\0' ' ' < "/proc/${udhcpc_pid}/cmdline" | grep -q "udhcpc.*-i ${ethdev}"; then
                        sudo kill "${udhcpc_pid}" >/dev/null 2>&1 || true
                    fi
                    ;;
            esac
        fi
    done
}

# Remove stale defaults and install exactly one primary static gateway.  This
# is shared by menu-time and boot-time static-IP application paths.
function stabilize_static_primary_route() {
    local iface="$1" gateway="$2"
    [ -n "${iface}" ] && [ -n "${gateway}" ] || return 0
    while sudo ip route del default >/dev/null 2>&1; do :; done
    sudo ip route replace default via "${gateway}" dev "${iface}" >/dev/null 2>&1 || true
}

# Alpine's BusyBox udhcpc reads this file on every bound/renew event.  Keep
# DHCP addresses alive on non-static NICs, but prevent them from owning a
# gateway or overwriting an explicitly configured DNS server.
function configure_udhcpc_static_policy() {
    local staticdns="$1"
    shift
    local dhcp_ifaces="$*"
    local policy_file="/etc/udhcpc/udhcpc.conf"
    local policy_tmp="/tmp/udhcpc.conf.mshell.$$"

    [ -d /etc/udhcpc ] || return 0
    [ -f "${policy_file}" ] || return 0

    sudo sed \
        -e '/^# MSHELL static IP DHCP policy$/d' \
        -e '/^NO_GATEWAY=.*# MSHELL static IP policy$/d' \
        -e '/^NO_DNS=.*# MSHELL static IP policy$/d' \
        "${policy_file}" >"${policy_tmp}" || { rm -f "${policy_tmp}"; return 1; }

    {
        printf '\n# MSHELL static IP DHCP policy\n'
        printf 'NO_GATEWAY="%s" # MSHELL static IP policy\n' "${dhcp_ifaces}"
        if [ -n "${staticdns}" ]; then
            printf 'NO_DNS="%s" # MSHELL static IP policy\n' "${dhcp_ifaces}"
        fi
    } >>"${policy_tmp}"

    sudo tee "${policy_file}" <"${policy_tmp}" >/dev/null
    rm -f "${policy_tmp}"
}

# Give an address its own routing table so replies sourced from that address
# always leave through the NIC that owns it.  This is required when static and
# DHCP NICs share one IPv4 subnet: main-table connected routes alone can send
# a reply for eth0's address out through eth1.
function configure_source_route_for_iface() {
    local iface="$1" addr="$2" gateway="$3"
    local ipaddr="${addr%/*}" ifindex table priority prefix
    [ -n "${iface}" ] && [ -n "${ipaddr}" ] || return 1
    ifindex=$(cat "/sys/class/net/${iface}/ifindex" 2>/dev/null) || return 1
    case "${ifindex}" in ''|*[!0-9]*) return 1 ;; esac
    table=$((200 + ifindex))
    priority=$((12000 + ifindex))
    prefix=$(ip -4 route show dev "${iface}" scope link 2>/dev/null | awk '$1 != "default" {print $1; exit}')
    [ -n "${prefix}" ] || return 1
    [ -n "${gateway}" ] || gateway=$(ip -4 route show table "${table}" default 2>/dev/null | awk '/via / {print $3; exit}')

    while sudo ip rule del priority "${priority}" >/dev/null 2>&1; do :; done
    sudo ip route flush table "${table}" >/dev/null 2>&1 || true
    sudo ip route replace "${prefix}" dev "${iface}" src "${ipaddr}" table "${table}"
    [ -n "${gateway}" ] && sudo ip route replace default via "${gateway}" dev "${iface}" table "${table}"
    sudo ip rule add priority "${priority}" from "${ipaddr}/32" table "${table}"
}

# Persist the DHCP side of source routing across udhcpc bound/renew events.
function configure_udhcpc_source_route_hook() {
    local dhcp_ifaces="$*"
    local policy_file="/etc/udhcpc/mshell-source-route.conf"
    local hook_body='#!/bin/sh
POLICY=/etc/udhcpc/mshell-source-route.conf
[ -r "$POLICY" ] || exit 0
. "$POLICY"
case " $MSHELL_SOURCE_ROUTE_IFACES " in *" $interface "*) ;; *) exit 0 ;; esac
ifindex=$(cat "/sys/class/net/$interface/ifindex" 2>/dev/null) || exit 0
table=$((200 + ifindex))
priority=$((12000 + ifindex))
prefix=$(ip -4 route show dev "$interface" scope link 2>/dev/null | awk '\''$1 != "default" {print $1; exit}'\'')
[ -n "$prefix" ] || exit 0
while ip rule del priority "$priority" >/dev/null 2>&1; do :; done
ip route flush table "$table" >/dev/null 2>&1 || true
ip route replace "$prefix" dev "$interface" src "$ip" table "$table"
set -- $router
[ -n "$1" ] && ip route replace default via "$1" dev "$interface" table "$table"
ip rule add priority "$priority" from "$ip/32" table "$table"
'

    [ -d /etc/udhcpc ] || return 0
    sudo mkdir -p /etc/udhcpc/post-bound /etc/udhcpc/post-renew
    printf 'MSHELL_SOURCE_ROUTE_IFACES="%s"\n' "${dhcp_ifaces}" | sudo tee "${policy_file}" >/dev/null
    printf '%s' "${hook_body}" | sudo tee /etc/udhcpc/post-bound/90-mshell-source-route >/dev/null
    printf '%s' "${hook_body}" | sudo tee /etc/udhcpc/post-renew/90-mshell-source-route >/dev/null
    sudo chmod 755 /etc/udhcpc/post-bound/90-mshell-source-route /etc/udhcpc/post-renew/90-mshell-source-route
}

function clear_udhcpc_source_route_hook() {
    local nic ifindex table priority
    for nic in /sys/class/net/eth*; do
        [ -e "${nic}/ifindex" ] || continue
        ifindex=$(cat "${nic}/ifindex" 2>/dev/null)
        case "${ifindex}" in ''|*[!0-9]*) continue ;; esac
        table=$((200 + ifindex))
        priority=$((12000 + ifindex))
        while sudo ip rule del priority "${priority}" >/dev/null 2>&1; do :; done
        sudo ip route flush table "${table}" >/dev/null 2>&1 || true
    done
    sudo rm -f /etc/udhcpc/mshell-source-route.conf \
        /etc/udhcpc/post-bound/90-mshell-source-route \
        /etc/udhcpc/post-renew/90-mshell-source-route
}

# Removing a saved static-IP policy does not replay an existing DHCP lease.
# Ask the resident client to renew only when its gateway route is missing.
function restore_dhcp_default_route() {
    ip -4 route show default | grep -q '^default ' && return 0
    local nic path pidfile pid cmdline requested=0 attempt
    for path in /sys/class/net/eth*; do
        [ -e "${path}/ifindex" ] || continue
        nic="${path##*/}"
        [ -n "$(ip -4 -o addr show dev "${nic}" scope global 2>/dev/null)" ] || continue
        pidfile="/var/run/udhcpc.${nic}.pid"
        [ -r "${pidfile}" ] || continue
        pid=$(cat "${pidfile}" 2>/dev/null)
        case "${pid}" in ''|*[!0-9]*) continue ;; esac
        cmdline=$(sudo tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null) || continue
        case " ${cmdline} " in *"udhcpc "*"-i ${nic}"*) ;; *) continue ;; esac
        sudo kill -USR1 "${pid}" 2>/dev/null && requested=1
    done
    [ "${requested}" -eq 1 ] || return 1
    for attempt in 1 2 3 4 5; do
        ip -4 route show default | grep -q '^default ' && return 0
        sleep 1
    done
    return 1
}

# Reverts one interface to DHCP in the running FRIEND kernel: flushes any
# static address left on it, kills whichever DHCP client (dhcpcd or BusyBox
# udhcpc) might still be pointed elsewhere, and starts a fresh DHCP request.
# Used when a NIC is removed from ipsettings[] (staticIpDeleteEntry() in
# menu_m.sh) - apply_static_ip_now() only ever touches interfaces still
# present in ipsettings[], so without this the just-deleted NIC kept its old
# static address/route with no DHCP client running to replace it (2026-08-29,
# found on real hardware: deleting eth2-eth4 left them stuck on their old
# static addresses instead of falling back to DHCP). Deliberately scoped to
# exactly the one interface being reverted, not "every non-static NIC" -
# blanket-flushing every DHCP interface on every save would risk disrupting
# an already-working NIC (possibly the very one this menu session is
# reachable through) for no reason.
function revert_iface_to_dhcp() {
    local ethdev="$1"
    [ -n "${ethdev}" ] || return 0

    stop_dhcp_client_for_iface "${ethdev}"

    sudo ip addr flush dev "${ethdev}" 2>/dev/null
    sudo ip link set dev "${ethdev}" up 2>/dev/null

    if command -v dhcpcd >/dev/null 2>&1; then
        sudo dhcpcd -n "${ethdev}" >/dev/null 2>&1 &
    else
        local udhcpc_bin
        udhcpc_bin=$(command -v udhcpc 2>/dev/null)
        [ -n "${udhcpc_bin}" ] && sudo "${udhcpc_bin}" -i "${ethdev}" -n -q -t 3 -T 3 >/dev/null 2>&1 &
    fi
    echo "Reverted ${ethdev} to DHCP."
}

# Apply the static network settings immediately in the running FRIEND kernel.
# This is the network-only part of tcrpfriend/boot.sh setnetwork(): it is
# intentionally safe to call from menu_m.sh after saving user_config.json and
# does not kexec, rebuild, or reboot.  boot.sh still applies the same settings
# during the normal FRIEND boot path. Multi-NIC (2026-08-27): loops over every
# .ipsettings[] entry; only the entry marked primary gets the default route,
# so multiple static NICs never fight over "ip route add default". DNS
# (2026-08-28) is a single global value (.netdns.ipdns), not per-NIC, and is
# applied once regardless of NIC count.
function apply_static_ip_now() {
    local cfg="/mnt/tcrp/user_config.json"
    [ -f "${cfg}" ] || cfg="${userconfigfile}"
    [ -f "${cfg}" ] || { echo "Static IP config not found: ${cfg}" >&2; return 1; }

    migrate_ipsettings_schema "${cfg}"

    local count applied=0
    count=$(jq -r '(.ipsettings // [] | length)' "${cfg}" 2>/dev/null)
    case "${count}" in ''|*[!0-9]*) count=0 ;; esac
    if [ "${count}" -eq 0 ]; then
        echo "No static IP configured; staying on DHCP." >&2
        return 1
    fi

    local staticproxy staticdns
    staticproxy=$(jq -r '.netproxy.ipproxy // empty' "${cfg}" 2>/dev/null)
    if [ -n "${staticproxy}" ]; then
        export HTTP_PROXY="${staticproxy}" HTTPS_PROXY="${staticproxy}"
        export http_proxy="${staticproxy}" https_proxy="${staticproxy}"
    fi
    staticdns=$(jq -r '.netdns.ipdns // empty' "${cfg}" 2>/dev/null)
    if [ -n "${staticdns}" ] && ! grep -qF "nameserver ${staticdns}" /etc/resolv.conf 2>/dev/null; then
        echo "nameserver ${staticdns}" | sudo tee -a /etc/resolv.conf >/dev/null
    fi

    # Remove stale DHCP/default routes once before applying addresses.  When
    # several NICs share one subnet, leaving their defaults in the main table
    # makes DNS and HTTPS traffic select an unpredictable interface.
    while sudo ip route del default >/dev/null 2>&1; do :; done

    local i ethdev staticip staticgw isprimary primary_iface primary_gw
    for ((i = 0; i < count; i++)); do
        if [ "$(jq -r ".ipsettings[${i}].primary // false" "${cfg}" 2>/dev/null)" = "true" ]; then
            primary_iface=$(jq -r ".ipsettings[${i}].ipiface // empty" "${cfg}" 2>/dev/null)
            primary_gw=$(jq -r ".ipsettings[${i}].ipgw // empty" "${cfg}" 2>/dev/null)
            break
        fi
    done
    for ((i = 0; i < count; i++)); do
        ethdev=$(jq -r ".ipsettings[${i}].ipiface // empty" "${cfg}" 2>/dev/null)
        staticip=$(jq -r ".ipsettings[${i}].ipaddr // empty" "${cfg}" 2>/dev/null)
        staticgw=$(jq -r ".ipsettings[${i}].ipgw // empty" "${cfg}" 2>/dev/null)
        isprimary=$(jq -r ".ipsettings[${i}].primary // false" "${cfg}" 2>/dev/null)

        if ! echo "${staticip}" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$' || [ -z "${ethdev}" ]; then
            echo "Skipping invalid static IP entry (iface=${ethdev}, addr=${staticip})." >&2
            continue
        fi

        stop_dhcp_client_for_iface "${ethdev}"
        sudo ip addr flush dev "${ethdev}" || continue
        sudo ip link set dev "${ethdev}" up || continue
        sudo ip addr add "${staticip}" dev "${ethdev}" || continue
        if [ "${isprimary}" = "true" ] && [ -n "${staticgw}" ]; then
            # A DHCP lease on another NIC can have left an additional default
            # route behind.  Static mode has exactly one primary gateway.
            stabilize_static_primary_route "${ethdev}" "${staticgw}"
        fi

        echo "Static IP applied on ${ethdev}: ${staticip}"
        applied=$((applied + 1))
    done

    # Keep exactly one default route even when the primary entry had no valid
    # address or appeared after a DHCP client recreated a route.
    if [ -n "${primary_iface}" ] && [ -n "${primary_gw}" ]; then
        stabilize_static_primary_route "${primary_iface}" "${primary_gw}"
    fi

    [ "${applied}" -gt 0 ]
}

#Check if FRIEND kernel exists
if [[ "$(uname -a | grep -c tcrpfriend)" -gt 0 ]]; then
    FRKRNL="YES"
else
    FRKRNL="NO"
fi

BIOS_CNT="$(sudo fdisk -l | grep "BIOS" | wc -l )"
[ $BIOS_CNT -eq 0 ] && BIOS_CNT="$(sudo fdisk -l | grep "EFI" | grep "127M" | wc -l )"
[ $BIOS_CNT -eq 0 ] && BIOS_CNT="$(sudo fdisk -l | grep "*" | grep "83" | grep "127M" | wc -l )"

 
function history() {
    cat <<'EOF'
    --------------------------------------------------------------------------------------
    0.7.0.0 Added build for version greater than 42218
    0.7.0.1 Added required extension parsing adding and downloading
    0.7.0.2 Added usb patch in patchdtc
    0.7.0.3 Added portnumber on patchdtc
    0.7.0.4 Make sure that local cache folder is created early in the process
    0.7.0.5 Enabled interactive
    0.7.0.6 Added save/restore session functions
    0.7.0.7 Added a check date function
    0.7.0.8 Added the ability to use local dtb file
    0.7.0.9 Added flyride satamap review
    0.7.1.0 Added the history, version and enhanced patchdtc function
    0.7.1.1 Added a syntaxcheck function
    0.7.1.2 Added sync time with NTP server : pool.ntp.org (Set timezone and ntpserver variables accordingly )
    0.7.1.3 Added the option to create JUN mod loader (By Jumkey)
    0.7.1.4 Added the use of the additional custom_config_jun.json for JUN mod loader creation
    0.7.1.5 Updated satamap function to support higher the 9 port counts per HBA.
    0.7.1.6 Updated satamap function to fix the broken q35 KVM controller, and to stop scanning for CD-ROM's
    0.7.1.7 Updated serialgen function to include the option for using the realmac
    0.7.1.8 Updated satamap function to fine tune SATA port identification and identify SATABOOT
    0.7.1.9 Updated patchdtc function to fix wrong port identification for VMware hosted systems
    0.8.0.0 Stable version. All new features will be moved to develop repo
    0.8.0.0 Stable version. All new features will be moved to develop repo
    0.8.0.1 Updated postupdate to facilitate update to update2
    0.8.0.2 Updated satamap to support DUMMY PORT detection 
    0.8.0.3 Updated satamap to avoid the use of 0 in first controller that cause KP
    0.9.0.0 Development version. Moving all new features to development build
    0.9.0.1 Updated postupdate to facilitate update to update2
    0.9.0.2 Added system monitor function 
    0.9.0.3 Updated satamap to support DUMMY PORT detection 
    0.9.0.4 More satamap fixes
    0.9.0.5 Added the option to get grub variables into user_config.json
    0.9.0.6 Experimental DVA1622 (geminilake) addition
    0.9.0.7 Experimental DVA1622 serialgen
    0.9.0.8 Experimental DVA1622 increase disk count to 16
    0.9.0.9 Fixed missing bspatch
    0.9.1.0 Added dtc depth patch
    0.9.1.1 Default action for DTB system is to use the dtbpatch by fbelavenuto
    0.9.1.2 Fixed a jq issue in listextension
    0.9.1.3 Fixed bsdiff not found issue
    0.9.1.4 Fixed overlaping downloadextractor processes
    0.9.1.5 Enhanced postupdate process to update user_config.json to new format
    0.9.1.6 Fixed compressed non-compressed RAMDISK issue 
    0.9.1.7 Enhanced build process to update user_config.json during build process 
    0.9.1.8 Enhanced build process to create friend files
    0.9.1.9 Further enhanced build process 
    0.9.2.0 Introducing TCRP Friend
    0.9.2.1 If TCRP Friend is used then default option will be TCRP Friend
    0.9.2.2 Upgrade your system by adding TCRP Friend with command bringfriend
    0.9.2.3 Adding experimental DS2422+ support
    0.9.2.4 Added the redpillmake variable to select between prod and dev modules
    0.9.2.5 Adding experimental RS4021xs+ support
    0.9.2.6 Added the downloadupgradepat action **experimental
    0.9.2.7 Added setting the static network configuration for TCRP Friend
    0.9.2.8 Changed all  calls to use the -k flag to avoid expired certificate issues
    0.9.2.9 Added the smallfixnumber key in user_config.json and changed the platform ids to model ids
    0.9.3.0 Changed set root entry to search for FS UUID
    0.9.4.3-1 Multilingual menu support 
    0.9.5.0 Add storage panel size selection menu
    0.9.6.0 To prevent partition space shortage, rd.gz is no longer used in partition 1
    0.9.7.0 Improved build processing speed (removed pat file download process)
    0.9.7.1 Back to DSM Pat Handle Method
    1.0.0.0 Kernel patch process improvements
    1.0.0.1 Improved platform release ID identification method
    1.0.0.2 Setplatform() function converted to custom_config.json reference method
    1.0.0.3 To prevent partition space shortage, custom.gz is no longer used in partition 1
    1.0.0.4 Prevents kernel panic from occurring due to rp-lkm.zip download failure 
            when ramdisk patching occurs without internet.
    1.0.0.5 Add offline loader build function
    1.0.1.0 Upgrade from Tinycore version 12.0 (kernel 5.10.3) to 14.0 (kernel 6.1.2) to improve compatibility with the latest devices.
    1.0.1.1 Fix monitor fuction about ethernet infomation
    1.0.1.2 Fix for SA6400
    1.0.2.0 Remove restrictions on use of DT-based models when using HBA (apply mpt3sas blacklist instead)
    1.0.2.1 Changed extension file organization method
    1.0.2.2 Recycle initrd-dsm instead of custom.gz (extract /exts), The priority starts from custom.gz
    1.0.2.3 Added RedPill bootloader hard disk porting function
    1.0.2.4 Added NVMe bootloader support
    1.0.2.5 Provides menu option to disable i915 module loading to prevent console blackout in ApolloLake (DS918+), GeminiLake (DS920+), and Epyc7002 (SA6400)
    1.0.2.6 Added multilingual support languages (locales) (Arabic, Hindi, Hungarian, Indonesian, Turkish)
    1.0.2.7 dbgutils Addon Add/Delete selection menu
    1.0.2.8 Added multilingual support languages (locales) (Amharic-Ethiopian, Thai)
    1.0.2.9 Release img image with gettext.tgz
    1.0.3.0 Integrate my, rploader.sh, myfunc.h into functions.sh, optimize distribution
    1.0.3.1 Added loader file packing menu for remote update
    1.0.3.2 Added dom_szmax for jot mode
    1.0.3.3 Boot entry order for jot mode synchronized with Friend's order, remove custom_config_jun.json
    1.0.3.4 Maintain boot-wait addon when using satadom in SA6400
    1.0.3.5 Remove getstaticmodule() and undefined PROXY variables (cause of lkm download failure in final release)
    1.0.3.6 Use intel_iommu on the command line
    1.0.3.7 Add command line native satadom support option change menu
    1.0.3.8 Sort netif order by bus-id order (Synology netif sorting method)
    1.0.3.9 NVMe-related function supplementation and error correction
            Discontinue use of sortnetif addon, discontinue use of sortnetif if there is only 1 NIC
    1.0.4.0 Added sata_remap processing menu for SataPort reordering.
    1.0.4.1 Added a feature to check whether the pre-counted number of disks matches when booting Friend
    1.0.4.2 Add Support DSM 7.2.2-72803 Official Version
    1.0.4.3 No separation between USB/SATA menus in Jot Mod (boot menu merge)
    1.0.4.4 Loader building is blocked when using Apollolake + proxmox(kvm)/qemu(kvm) (KP occurs in versions after lkm 24.8.29)
    1.0.4.5 Solved the KP occurrence issue when using SATA-type bootloader in proxmox(kvm), 
            SA6400(epyc7002) integration from lkm5 (lkm 24.9.8)
    1.0.4.6 Rearrange menu order, automatically enter Gen value when S/N or mac is not selected
    1.0.4.7 Fix from DSM 7.2.2-72803 to DSM 7.2.2-72806
    1.0.4.8 Enable mmc (SD Card) bus type recognition for the bootloader
    1.0.4.9 When mmc bus type is used, module processing method is applied with priority given to eudev instead of ddsml.
    1.0.5.0 Improved internet check function in menu.sh
    1.0.5.1 Added manual update feature to friend specified version, added disable/enable friend automatic update feature
    1.0.5.2 Upgraded grub version from 2.06 to 2.12 ( improved uefi, legacy boot compatibility [especially in jot mode] )
    1.0.6.0 Added the ability to choose between the integrated modules all-modules (tcrp) and rr-modules
    1.0.6.1 Improved bootloader boot partition detection method
    1.0.6.2 Changed to use only the first one when multiple bootloaders exist
    1.0.6.3 Added ability to force loading mmc and sd modules when loading Tinycore Linux
    1.0.6.4 Expanded MAC address support from 4 to 8.
    1.0.6.5 Includes tinycore linux scsi module for scsi type bootloader support.
    1.0.6.6 Discontinuing support for DS3615xs.
    1.0.6.7 Applying REDPILL background image to grub boot
    1.0.6.8 i915.modeset=0 menu processing improvement (FRIEND guidance console is activated when i915 transcoding is disabled)
    1.1.0.0 Added features for distribution of xTCRP (Tinycore Linux stripped down version)
    1.1.0.1 When using a single m.2 NVMe volume, the DDSML error issue has occurred, so menu usage has been excluded and related support has been strengthened.
    1.2.0.0 Added new platforms purley, broadwellnkv2, broadwellntbap and started supporting all models for each platform
    1.2.1.0 Create tinycore-mshell and xTCRP together in grub boot. Merge Re-install boot entries without USB/SATA distinction and fix KP bug.
    1.2.1.1 Renewal of SynoDisk bootloader injection function
    1.2.1.2 SynoDisk with Bootloader Injection Supports NVMe DISK
    1.2.1.3 SynoDisk with Bootloader Injection Supports Single SHR DISK
    1.2.1.4 SynoDisk with Bootloader Injection Stop Supports BASIC or JBOD DISK
    1.2.1.5 SynoDisk with bootloader injection uses UUID 8765-4321 instead of 6234-C863
    1.2.1.6 DS3615xs(bromolow) support again, LEGACY boot mode must be used!
    1.2.1.7 SynoDisk with Bootloader Injection Supports 2.4GB /dev/md0 size (before dsm 7.1.1)
    1.2.1.8 Modify the method of checking Internet connection in menu.sh
    1.2.1.9 Fixed to keep graphic console screen even in Jot Mode/Legacy Boot environment (use gfxpayload=keep)
    1.2.2.0 Activate Tinycore TTYD web console (port 7681, login use tc/P@ssw0rd)
    1.2.2.1 TTYD web console baremetal headless support fix
    1.2.2.2 Added to change the default value of the Grub boot entry (in the submenu)
    1.2.2.3 Added a feature to immediately reflect changes to user_config.json (no need for loader build)
    1.2.2.4 SynoDisk with bootloader injection Support SHR 2TB or more
    1.2.2.5 SynoDisk with bootloader injection Support UEFI ESP and two more SHR 2TB or more
    1.2.2.6 SynoDisk with bootloader injection Support All Type GPT (BASIC, JBOD, SHR, RAID1,5,6)
    1.2.2.7 SynoDisk with bootloader injection Support xTCRP loader rebuild
    1.2.2.8 Fix DS920+ 3rd partition space shortage issue with SynoDisk with bootloader injection
    1.2.2.9 Fixed the issue where the font of the menu focus would be broken 
            when changing to a 2-byte Unicode language during the first execution of menu.sh.
            Apply i915-related firmware only to sa6400, reduce the size of the patched dsm kernel in other models 
            (solve the issue of insufficient space for injection of large-capacity kernel bootloader such as ds920+/ds1621+)
    1.2.3.0 avoton (DS1515+ kernel 3) support started
    1.2.3.1 cedarview (DS713+ kernel 3) support started
    1.2.3.2 More models supported for avoton and cedarview (including DS1815+)
    1.2.3.3 v1000nk (DS925+ kernel 5) support started
    1.2.3.4 Added Addon selection menu for vmtools, qemu-guest-agent
    1.2.3.5 Added DSM password reset(change) and DSM user add menus
    1.2.3.6 Added Clean System Partition(md0) menu
    1.2.3.7 Added Bootentry Update version correction menu
    1.2.3.8 r1000nk, geminilakenk (DS725+, DS425+ kernel 5) support started
    1.2.5.0 Added SYNO RAID (LVM) volume mount menu (for data recovery)
    1.2.5.1 Added a dedicated menu for mounting SYNO BTRFS volumes (for data recovery)
            Requires Tinycore version 9 with kernel 4, like Synology.
    1.2.5.2 Resize 2nd partition of rd.gz when injecting Geminilake and v1000 bootloader
    1.2.5.3 Format Disk Menu Improvements
    1.2.5.4 Apply separate patched buildroot to older AMD CPUs
    1.2.5.5 Separate build pre-option selection menu
    1.2.5.6 Added udma-crc-check Addon for Telegram alarm when S.M.A.R.T UDMA CRC Count (ID 199) increases
    1.2.5.7 Dramatically improved USB backup speed
    1.2.6.0 Add Support DSM 7.3.0-81180 Official Version (For kernel 4.4-based use only)
    1.2.6.1 Loader image size is distributed in two sizes: 2GB and 4GB
    1.2.6.2 When changing user_config.json, process cmd_line at once without loader build
    1.2.6.3 Add Support DSM 7.3.1-86003 Official Version (For kernel 4.4-based use only)
    1.2.6.4 Add Support DSM 6.2.4-25556 Official Version
    1.2.6.5 Added Format System Partition(md0) menu for new install
    1.2.6.6 Added default processing of Verbose OFF when building a loader & warning message when building 7.3 or 7.3.1 loader
    1.2.6.7 Add Support DSM 7.3.2-86009 Official Version (For kernel 4.4-based use only)
    1.2.6.8 Improved backuploader() function [reflects free space check before backup]
    1.2.6.9 Format System Partition(md0) menu stabilization
    1.2.7.0 Skip backup and reboot after ttyd injection (to prevent infinite reboots)
    1.2.7.1 Added support for DSM 7.1.0, added support for Braswell (DS916+, DS716+)
    1.2.7.2 Apply timeout when selecting locale
            Added EUDEV+DDSML automatic conversion function after Kernel 5 model detects R8168
    1.2.7.3 Changes to warning messages and guides when building the DSM 7.3.X loader
    1.2.7.4 Removed warning message when building DSM 7.3.X loader, adjusted Jot Grub boot entry
    1.2.7.5 Remove the default internalportcfg value (0xffff) in user_config.json
    1.2.7.6 Expose modular selection menu as upper menu
    1.2.7.7 Use static firmware and module loading methods when using custom modules
    1.2.7.8 Support for RS18016xs+ (bromolow DSM 7.3.x) and Traditional Chinese
    1.2.7.9 Switch from zstd to xz(lzma2) when compressing initrd-dsm (ramdisk) of custom module.
    1.2.8.0 Discontinued the use of the term Jot and standardized to Direct-Boot
    1.2.8.1 Official epyc7002(sa6400) 7.3.2 amdgpu module support
    1.2.8.2 Switch all-modules loading method from dynamic loading to static loading (like RR/ARC)
    1.2.8.3 Added user DTS file mapping feature
    1.2.8.4 Supports two distinct menus for module loading methods: In-Memory Module Loading (IML) / Persistent Module Loading (PML)
    1.2.8.5 Discontinued Direct-Boot feature, added menu to revert to previous version build
    1.2.8.6 Added a menu to block automatic updates for Tinycore Loader Builder(TCB) and FRIEND Kernel Console(FKC).
    1.2.8.7 Switching the loading method for the last inactive Grub boot entry, DSM Reinstallation (Junior).
    1.2.8.8 Fixed missing firmware inclusion in PML method (initrd-dsm size increased by approximately 60~100MB)
    1.2.8.9 Separating and stabilizing lkm(redpill.ko) by platform and DSM version
    1.2.9.0 HBA controller support begins on Geminilake (DS920+), R1000 (DS923+), and V1000 (DS1621+)
    1.2.9.1 Fixed HBA syno_block_info write failure error when using custom-modules
            Correct display of HBA disk firmware version in Disk Manager
            Block synolanstatus to inhibit the ixgbe loop (about 50 seconds/30 times) in broadwellnk/broadwell/denverton.
    1.2.9.2 Support Insyde Bios Based Models
            The only model supporting Intel 3rd Gen Official Modules (all-modules) Improvements for RS18016xs+ (bromlow, Kernel 3)        
    1.2.9.3 Fixed the conflict issue between Realtek wrapper rxtx and the vanilla version (with pilot sa6400)
            Updating and stabilizing the latest version of the r8168 module
    1.2.9.4 mshell uses self-compiled modules, extending support for kernel 3-based modules
    1.2.9.5 amd-modules begins supporting AMD GPU DRM (H/W transcoding) - Available only on Kernel 5 platforms
    1.2.9.6 AMD GPU DRM Kernel 4.4.302 Full Platform Support Started in amd-modules
    1.2.9.7 Intel iGPU i915 DRM Kernel 4.4.302 All Platform Supports in all-modules
    1.2.9.8 Keep pats.json at persistent /home/tc so a redpill-load clean no longer empties the DSM version (BUILD)
    1.2.9.9 Complete independence from dependencies on other loader modules, MSHELL module secures its own source tree 
            (Integrated Module Pack, i915 DRM, amdgpu DRM, etc.)
    1.3.0.0 Resolved the issue where custom-modules were not working. (Branching error in handling dedicated bzImage usage)
    1.3.0.1 Detect BMI2 CPU support at startup; on kernel 5.10.55+ with non-BMI2 CPUs, restrict module
            selection to custom-modules only (all 4 platforms). custom-modules now supported on all platforms.
    1.3.0.2 redpill addons git clone stabilization
            The i915 and amdgpu modules can be used simultaneously in custom-modules. (/dev/dri/renderD128, /dev/dri/renderD129)
    1.3.0.3 i915 + amdgpu Dual DRM & Expanded AMD Chipset Support in all-modules. (/dev/dri/renderD128, /dev/dri/renderD129)
    1.3.0.4 Delivered a Linux 5.4 LTS OOT backport of i915 and amdgpu as a unified dual-DRM build, 
            enabling Intel iGPU (up to GEN11/Ice Lake) and AMD dGPU (Polaris~RDNA1) to coexist on DSM 4.4.302 without kernel rebuilding.
            Full coverage across 10 platforms × DSM 7.2/7.3 (20 builds), sharing a single `drm.ko` to eliminate ABI conflicts between drivers.
    1.3.0.5 Add Support DSM 7.4.0-90075 Official Version
    1.3.0.6 Support for the NO DRM Module Pack (simplified version for Inject Loader to Disk) has started in nodrm-modules.
    1.3.0.7 Added Check/Expand System Partition(md0) Capacity menu, grows a legacy 2.4GB md0 to the full partition for DSM 7.4 upgrades.
    1.3.0.8 Added icelaked platform support (FS3420, RS1626xs+, RS3626xs, RS4826xs+, RS6426xs+). Supported from DSM 7.4 onwards.
            NOTE: Module packs are epyc7002-based fake/preview builds. Only vanilla NIC drivers work
            (igb, i40e, ixgbe, r8168, bnxt_en, mlx4/mlx5, atlantic, etc.). Full icelaked modules are not yet available.
    1.3.0.9 Added epyc7003ntb platform support (PAS7700). Supported from DSM 7.4 onwards.
    1.3.1.0 Added FS6420 model support. FS6420 is epyc7003 platform (AMD EPYC 7303, single controller, DSM 7.4.0-90075).
             Started support for DSM 7.4 official toolchain-based modules.
    1.3.1.1 Added DHCP lease-renewal suppression for the TinyCore loader session. Freezes the DHCP-assigned IP right
             before the build, stopping periodic renew/rebind traffic and preventing mid-build IP changes.
    1.4.0.0 Begin TinyCore -> Alpine Linux (musl) diskless migration (alpine-redpill branch).
             Pre-investigation completed via 3 rounds of live measurement on a TinyCore 14.0 box: confirmed glibc 2.36
             runtime, mapped tce-load package calls to apk equivalents, and classified prebuilt binaries by link type
             (static/apk-replaceable/DSM-internal/custom). Decided to standardize on ttyd as the single terminal path,
             dropping the urxvt/X11 + glibc locale stack. No showstopper risk found; kpatch/gcompat functional test is
             the only remaining open item. See docs/alpine-migration-plan.md for the full plan.
    1.4.1.0 Fixed low-RAM (2GB) build-time OOM via rootfs tmpfs/disk-swap tuning, dual-NIC auto-DHCP, ESC/Cancel
             no longer exits the menu, and several build/menu script robustness fixes (FDISK resolution, grub
             background image path, main-branch self-reference hardcoding, my.sh.gz workflow ownership safety).
    1.4.1.1 Fixed xTCRP (Buildroot friend-kernel) boxes silently falling back to the stale main branch for
             functions.sh; raised low-RAM swap to 1.5GB and made cleanup run on successful builds too; added
             redpill-load download failure diagnostics; fixed tcrp-modules/tcrp-addons/rp-ext branch references
             (master->main); brightened default terminal colors.
    1.4.1.2 Build failures now always show a memory/ramdisk diagnostic (RAM/swap/tmpfs usage and OOM-killer
             detection) regardless of verbose mode, plus surfaced cpio/download error detail that was being
             captured but never displayed; monitor() now shows ramdisk (tmpfs) size/usage alongside RAM.
             Low-RAM setup-disk-swap now layers a fast zram tier (priority 200) in front of the disk-backed
             swapfile (priority 100), reducing swap latency and USB/flash wear while keeping the disk swap
             as the real capacity backstop; cleanupmemory() now cycles all active swap devices, not just one.
    1.4.2.0 HEADLINE: DSM .pat files are now radically slimmed down. A downloaded Synology .pat (typically
             300-400MB, almost entirely a DSM OS payload the loader never touches) is reduced to just the
             5 files a build actually needs (zImage/rd.gz/GRUB_VER/grub_cksum.syno/VERSION) both for the
             permanently-cached copy on disk (~97% smaller, ~400MB->~10MB) and during the build itself
             (redpill-load now extracts only those files from the .pat instead of unpacking the whole
             archive into tmpfs) - directly cutting the single largest source of low-RAM build-time OOM.
             Also in this stability milestone: fixed a curl -n(--netrc) typo that made bundled-extension
             downloads fail structurally; fixed /lib64 symlink existence checks that errored on every
             rebuild; fixed dialog silently hanging on TERM=dumb SSH sessions (xTCRP); fixed xTCRP falling
             back to the stale main branch twice more (xtcrp.tgz restore URL, functions.sh's own $build
             variable); fixed bspatch losing its execute bit when copied via sudo. All changes tested
             end-to-end on real hardware (xTCRP + mshell) before merging from the _t test track into
             production.
    1.4.2.1 Add Support DSM 7.4.1-90080 Official Version for all supported models (pats.json/config
             extended; module/addon recipes reuse the existing DSM 7.4 (_74_) keys, same kernel line).
             Fixed the revision-picker menu truncating the oldest supported version now that each
             model has 12 revision buckets instead of 11 (menu_m.sh slice .[:11] -> .[:12]).
    1.4.2.2 Fixed selectversion()'s revision-picker still hiding the 12th (oldest) entry on some
             models: the tags=(a..k) lookup array had only 11 letters even after the .[:12] slice
             fix in 1.4.2.1, leaving the 12th item's tag empty. Unified BMI2-related version gating
             across checkAndResetModuleName()/selectldrmode()/selectversion(): all-modules requires
             BMI2 starting DSM 7.3.0, but the BMI2-free custom-modules alternative is only built
             through DSM 7.3.2, so a BMI2-less CPU can now only use < 7.3.0 (all-modules) or
             7.3.0-7.3.2 (custom-modules) - DSM 7.4.0+ is consistently blocked everywhere instead of
             only at the version-picker step; a stale stored DSM version past 7.3.2 is now corrected
             the moment a BMI2-less model is selected (new enforceBmi2VersionCap(), called from
             modelMenu()). Replaced the TinyCore /etc/motd (fetched from a stale main-branch path)
             with an alpine-redpill-branded colored logo; mshell-only, xTCRP is unaffected.
    1.4.2.3 HEADLINE: End-to-end NVIDIA hardware-transcoding support, selectable from the main menu
             (g) - driver version, optional NVENC ffmpeg for Jellyfin, addon enable, all resolved
             live against kernel/platform capability (kernel 5.10.55: 470/535/550/580; kernel 4.4:
             550 only, NVIDIA's own floor; kernel 3.10: unsupported). Verified on real hardware
             (Quadro P620, epyc7002 + geminilake). Fixed the NVIDIA addon silently missing from
             built loaders: bundled-exts.json (the file the build actually reads) is the source of
             truth again, restoring it from an over-eager general.* refactor that let it drift out
             of sync with the menu toggle; already-drifted installs self-repair on next run.
             Generalized addon preservation across a build's bundled-exts.json reset via an
             upstream-diff merged-addons.json, so any user-enabled addon survives, not just a
             hardcoded list. Reworked the main menu (k/c moved under z, dtsmapping moved to z,
             all-lowercase indices, MAC selection as its own up-to-8-interface submenu, panel size
             shown in the title bar). Also fixed: 8-port MAC flow dropping out after eth6; `menu.sh
             test` crashing on new message IDs (i18n.h wasn't refreshed alongside menu_m.sh);
             --no-tags hiding submenu index letters; missing Mesa DRI packages leaving X's
             framebuffer frozen while openbox/tint2/lxterminal ran (mesa-dri-gallium/gl/egl/gbm
             added). 18 languages updated with 2 new translated strings.
    1.4.2.4 Completed menu localization: every remaining hardcoded English string across the main
             menu and its submenus is now translated into all 18 supported languages. The Verbose
             Mode submenu was rebuilt as a dialog window (previously a plain text prompt), and the
             low-memory notice that blocks 'Rebuild Previous Version' under 6GB is now a dialog
             popup instead of console output that was easy to miss. Also fixed a dialog sizing bug
             that made the Verbose submenu close immediately on 24-row consoles.
    1.4.2.5 Retired the legacy TinyCore-only multi-NIC eth* reorder and DHCP/default-route reset
             from automatic menu startup. Alpine and xTCRP already enumerate NICs in PCI order;
             avoiding the reset preserves active SSH management sessions. Expanded the BMI2-free
             custom-modules path on kernel-5 platforms through DSM 7.4.1, including the relevant
             version cap, model-selection correction, picker filtering, and module-mode validation.
    1.4.2.6 Added a standalone dialog-based loader burner. It can convert a legacy TinyCore
             loader to Alpine while preserving user_config.json when present, explicitly accepts
             TinyCore media without an alpine partition, and rejects the 5GB image when RAM is
             below 8GB. Missing user_config.json now permits recording without restoration.
    1.4.2.7 Added cache panel size selection and improved loader burner display locale and menu
             behavior
    1.4.2.8 Added AMD runtime staging MSHELL Manager updates MAC menu defaults USB cmdline preservation
             and initial image GRUB display fix
    1.4.2.9 Added Alpine 3.8 kernel 4.14 BTRFS recovery environment with storage modules DHCP and BTRFS LVM mount support
    1.4.3.0 Fixed several non-interactive/friend-kernel build issues: prerelease tag lookup no
             longer fails TLS verification without a CA bundle, PAT cache and extension index/
             recipe files written via sudo on a friend kernel are no longer left unreadable to
             the tc user, and the build progress bar no longer errors when no controlling
             terminal is attached.
    1.4.3.1 Promoted from the test track: /home/tc/user_config.json is now a symlink onto
             /mnt/tcrp/user_config.json (a stable alias for the loader partition maintained
             across disk-enumeration changes) instead of a second, separately-synced copy.
             writeConfigKey()/sync_usb_line() now preserve that symlink across writes instead
             of replacing it with a plain file. DeleteConfigKey() and preserve_usb_line_options()
             now drop general.usb_line entries for extra_cmdline keys (sn/mac1-8/vid/pid/
             netif_num) that no longer exist, instead of leaving them orphaned indefinitely.
    1.4.3.2 NetConsole early log: stream the boot log to another PC over UDP in real time, no
            serial port/internet/DHCP required, right up to the last line before a panic. New Environment
            menu item auto-detects everything but the listener IP, translated into all 18 langMenu()
            locales. Plus raw.githubusercontent.com CDN cache busting for every curl call and several
            small fixes (SataPortMap defaults, MODULES_TAG accuracy, usb_line cleanup, git-clone
            validation, checkcpu without lscpu).
    1.4.3.3 HEADLINE: Inject Bootloader to Syno DISK (inject_loader/remove_loader) repaired
            end-to-end on real hardware, including the >2TB GPT path. Fixed: missing sudo on
            fdisk -l plus unquoted comparisons crashing partition-boundary math; blockdev
            --rereadpt "Resource busy" from a still-assembled md/LVM stack (new
            rereadPartitionTable() helper stops and retries); forced mkfs.vfat -F16 silently
            failing on small leftover-space partitions with its exit code discarded;
            remove_loader() leaving stale mounts across GPT/MBR delete loops; an unbound
            ORIGIN_PLATFORM crash (inject_loader() runs standalone, not through
            getvarsmshell()); trailing-gap sector math landing partitions 6/7 in the wrong
            (leading) gap on newer util-linux fdisk, and its "wipe signature?" prompt
            desyncing piped automation; a hardcoded /usr/local/sbin/gdisk path and a missing
            sgdisk/grub-efi/grub-bios mapping in the tce-load shim that broke the GPT branch's
            grub-install outright; xtcrp.tgz dropped from the injection path (never fit the
            leftover space anyway). Also: dialog UI for disk selection and confirmations, a
            per-file size breakdown for partition 4 (bzImage-friend/initrd-friend) matching
            partition 7's style, and wr_part3()'s space-check log no longer reporting the
            whole loader partition's usage as the transfer size.
            MSHELL Manager now pulls from the public mshell-manager-rel release mirror via
            the GitHub API at build time instead of a version-pinned copy pushed into
            alpine-redpill/tools; Syno Smart Info is staged the same way, straight from its
            own public releases/latest. Neither addon needs a metadata edit here on release
            any more. Also: firmwareamdgpu.tgz (~28% of initrd-dsm) is now dropped when no
            AMD GPU is detected on the build box, and prefillDefaultSataPortMap() reuses
            kver5platforms instead of a hand-maintained DT-platform exclusion list that had
            drifted out of sync.
    1.4.3.4 HEADLINE: Static IP assignment (Additional Functions, Static IP Settings) - pick
            an interface, IP/CIDR, gateway, DNS, optional HTTP proxy (validated for an
            http or https scheme before save). Saved to user_config.json and turned into
            a network cmdline parameter (network.MAC equals address/netmask/gateway/dns)
            at kexec time; baking a static ifcfg-ethN into the DSM ramdisk was tried first
            and confirmed on real hardware to get silently overwritten by DSM's own
            post-boot network manager regardless of how it was written. The tcrp-addons
            misc add-on consumes that cmdline parameter twice, once during the ramdisk
            patch stage and again via a new persistent mshell-network service that
            reapplies it right after DSM's own network service finishes, so DSM's own
            DHCP client cannot quietly win the race on a later boot. Verified end-to-end
            on real hardware. Also: fixed safe_fetch/models.json in menu.sh test mode not
            cache-busting against the CDN; fixed a buildloader bug where USB_LINE/CMD_LINE
            assembly used a plus sign as if it were bash string concatenation, replaced
            with a small cmdline_append helper used by both functions.sh and tcrpfriend's
            boot.sh; fixed the Prevent SataPortMap/DiskIdxMap initialization toggle
            passing a token my() doesn't recognize, which crashed the build when ON and
            silently reset the values every rebuild when OFF; nic_link_kick now skips
            NICs with no carrier or an already-valid address instead of kicking every
            physical NIC unconditionally, saving up to 70 seconds across retries;
            rploader's headless build path now re-downloads models.json like the
            interactive my() path already did.
    1.4.3.5 Offline static IP setup applies settings in the running FRIEND kernel and returns to the normal menu after network activation
             Centralized package manifest and user config persistence
    1.4.3.6 A saved static IP is now applied automatically on every boot, not just the
            boot it was configured on. apply_saved_static_ip() runs before any DHCP
            attempt and, if ipsettings.ipset is already static, applies the saved
            IP/gateway/DNS/proxy directly and skips the 3-attempt DHCP retry loop
            entirely, since it could never succeed on that network anyway. The
            offline static IP setup dialog no longer reappears in this case either.
    1.4.3.7 HEADLINE: Static IP now supports up to 8 NICs with a single primary
            gateway, replacing the old single NIC design. ipsettings becomes an
            array with one primary entry owning the default route, and the
            gateway may be left blank on other NICs (only meaningful if that NIC
            shares the primary NIC's subnet). DNS moves out of each NIC and
            becomes one required global setting instead, since Linux has no per
            interface DNS concept, and is carried onto the primary NIC's
            gateway automatically when a NIC is promoted. The Static IP menu
            moves from the Additional Functions submenu up to the main menu,
            while TCB and FKC Auto Update Management and Rebuild Previous
            Version move down into Additional Functions in its place. Saving
            static IP settings now applies them to the running FRIEND kernel
            immediately instead of waiting for the next boot, and
            netproxy/netdns are always present in user_config.json now instead
            of only after a value is first saved.
    1.4.3.8 Multi NIC static routing and GPU package integration
            Static IP activation now removes stale DHCP/default routes before
            applying addresses and reasserts one primary gateway afterwards.
            This prevents same-subnet multi-NIC systems from sending DNS and
            HTTPS traffic through an unpredictable interface.
            The routing cleanup is centralized in apply_static_ip_now() so all
            static-IP application paths share the same behavior; no automatic
            fallback DNS server is added.
            Alpine loader builds now add fallback DNS 1.1.1.1 at runtime only,
            preserving the user's saved
            DNS settings. SPK downloads for MSHELL Manager, Syno Smart Info,
            Intel GPU Top, and AMDGPU packages now show progress consistently.
    1.4.3.9 Added optional DoH fallback for Alpine GitHub downloads unified SPK download progress
             and reliable locale selection after network readiness
    1.4.4.0 Validated loader command line synchronization and build consistency checks
    1.4.4.1 Added configuration save guidance and safe command line rollback
    1.4.4.2 Added V1000NK DVA7400 model guidance for NVIDIA RTX 2000-class deep-learning GPUs
    1.4.4.3 Improved Alpine startup reliability with safe virtual disk mounting and clock
             synchronization
    1.4.4.4 Improved Alpine boot session reliability and preserved loader payload version metadata
    1.4.4.5 Responsive Alpine desktop reliability and optional SAN Manager repair
    1.4.4.6 Safe Alpine persistence and user config writes with consistent image overlay packaging
    1.4.4.7 Reliable Alpine overlay and loader partition writes
    1.4.4.8 Add optional ACPI fan sensor support expand model choices and simplify build options
    1.4.5.0 Restore the stable v1 4 4 8 loader baseline
    1.4.5.1 Automatic P3 P4 persistence recovery with ownership validation
    1.4.5.2 Restore previous release rebuild and protect Alpine persistence backups
    1.4.5.3 Select NVIDIA SPK versions and preserve xTCRP boot menu slots
    1.4.5.4 Harden remote loader packages and Docker loop image builds
    1.4.5.5 Prepare remote Docker rebuild packages and clarify QEMU Guest Agent selection
    1.4.5.6 Protect Alpine persistence and reconcile detected network interfaces
    1.4.5.7 Defer selected package installation until DSM is ready and refine GPU and NVMe options
    1.4.5.8 Make xTCRP builds more reliable and DSM hardware and disk status easier to inspect
    1.4.5.9 Route DSM selection through the reviewed target resolver
    1.4.6.0 Fix menu startup target BMI2 checks and kernel 5 policy
    1.4.6.1 Improve md0 reporting and expansion and review disk mappings
    1.4.6.2 Restore older CPU boot compatibility and improve system partition and disk mapping guidance
    1.4.6.3 Add advisory Nehalem checks for completed loader initrds and show the per-build result at the end of the build log
    1.4.6.4 Normalize incomplete saved IP settings and restore DHCP gateway routing
    1.4.7.0 Test all modules PML detour for BMI2 limited CPUs with verified kernel and module assets
    1.4.7.1 Raise the minimum Alpine OpenSSH package version
    1.4.7.2 Improve Alpine OpenSSH security and include offline WiFi scanning tools
    1.4.7.3 Add junior WiFi setup Intel Mac USB support and Gen8 compatibility guidance
    1.4.7.4 Improve NVMe system guidance and legacy hardware compatibility
    1.4.7.5 Improve NVMe system startup recovery NIC ordering and WiFi tool availability
    1.4.7.6 Add WiFi loader and Friend network support
    1.4.7.7 Improve WiFi compatibility and require a wired network device
    1.4.7.8 Improve network status, console startup and loader reliability
    1.4.7.9 Add pool based disk initialization with synchronized RAID selection and guarded automatic
             deactivation
    --------------------------------------------------------------------------------------
EOF
}

            
# Made by Peter Suh
# 2022.04.18                      
# Update add 42661 U1 NanoPacked 
# 2022.04.28
# Update : add noconfig, noclean, manual options
# 2022.04.30
# Update : add noconfig, noclean, manual combinatione options
# 2022.05.06   
# Update : add pat file sha256 check                         
# 2022.05.07      
# Update : Added dtc compilation function for user custom.dts file
# 2022.05.15
# Update : add jumkey's jun mode
# 2022.05.24
# Update : apply jumkey's dyn dtc upx
# 2022.05.25
# Update : apply jumkey's dyn dtc upx for option
# 2022.06.01
# Update : add rd.gz patch for 42661 U2
# 2022.06.03
# Update : Fixed Jun mode build option incorrectly applied
# 2022.06.06
# Update : Add jumkey's Jun mode (use jumkey repo)
# 2022.06.11
# Update : Adjunst Option Operation
# 2022.06.13
# Update : Add manual option for jun mode
# 2022.06.16
# Update : Add dtc mode for known as non-dtc model
# 2022.06.25
# Update : Add dtc model DS2422+ (v1000) support
# 2022.06.27
# Update : remove jumkey, poco oprtions
# 2022.06.30
# Update : Add DS2422+ jot mode
# 2022.07.02
# Update : Add DVA1622 jun mode (Testing)
# 2022.07.07
# Update : Add DS1520+ jun mode
# 2022.07.08
# Update : Add FS2500 jun mode
# 2022.07.10
# Update : function headers for my.sh and myv.shUse common function headers for my.sh and myv.sh
# 2022.07.11
# Update : Add REALMAC Option
# 2022.07.15
# Update : Add DS1621xs+ jun mode
# 2022.07.19
# Update : Add DS1621xs+ jot mode, Add RS4021xs+
# 2022.07.20
# Update : Add DVA3219 jot mode (Release 22.07.25)
# 2022.07.21
# Update : Active rploader satamap for non dtc model
# 2022.07.27
# Update : Add Re-Install DSM menuentry
# 2022.08.03
# Update : Apply fabio's redpill.ko
# 2022.08.04
# Update : Add Userdts Options
# 2022.08.06
# Update : Release FS2500 Jot / Jun Mode
# 2022.08.12
# Update : Add RS3618xs Jot / Jun Mode
# 2022.08.14
# Update : Add RS3413xs+ Jot / Jun Mode
# 2022.08.16
# Update : Added support for DSM 7.1.1-42962
# 2022.09.13
# Update : Add DS1019+ Jot / Jun Mode
# 2022.09.14
# Update : Release DS1520+ jot mode
# 2022.09.14
# Update : Release DVA3219 jun mode
# 2022.09.14
# Update : Sataportmap,DiskIdxMap to blank for VM with noconfig option
# 2022.09.14
# Update : Release TCRP FRIEND mode
# 2022.09.25
# Update : Change to stable redpill kernel ( DS1621xs+, DVA3221, RS3618xs )
# 2022.09.26
# Update : Synchronization according to the TCRP Platform naming convention
# 2022.10.22
# Update : Dropped support for TCRP Jot's Mod /Jun's Mod.
# 2022.11.11
# Update : Deploy menu.sh
# 2022.11.14
# Update : Added autoupdate script, Added Keymap function to menu.sh for multilingual keybaord support
# 2022.11.17
# Update : Added dual mac address make function to menu.sh
# 2022.11.18
# Update : Added ds923+ (r1000)
# 2022.11.25
# Update : Added gitee conversion function when github connection is not possible
# 2022.12.03
# Update : Added quad mac address make function to menu.sh
# 2022.12.04
# Update : Added independent JOT mode build menu to menu.sh
# 2022.12.06
# Correct serial number for DS1520+,DS923+, by Orphee
# 2022.12.13
# Update : Added ds723+ (r1000)
# 2023.01.15
# Update : Add buildable model limit per CPU max threads to menu.sh, add description of features and restrictions for each model
# 2023.01.28
# Update : DT-based model restriction function added to ./menu.sh
# 2023.01.30
# Update : Separation and addition to menu_m.sh for real-time reflection after menu.sh update
# 2023.01.30
# Update : 7.0.1-42218 friend correspondence for DS918+,DS920+,DS1019+, DS1520+ transcoding
# 2023.02.19
# Update : Inspection of FMA3 command support (Haswell or higher) and model restriction function added to menu.sh
# 2023.02.22
# Update :  menu.sh Added new function DDSML / EUDEV selection
#           DDSML ( Detected Device Static Module Loading with modprobe / insmod command )
#           EUDEV (Enhanced Userspace Device with eudev deamon)
# 2023.03.01
# Update : Added erase data disk function to menu.sh
# 2023.03.04
# Update : Increased build processing speed by using RAMDISK & pigz(multithreaded compression) when processing encrypted DSM PAT file decryption
# 2023.03.10
# Update : Improved TCRP loader build process
# 2023.03.14
# Update : Automatic handling of grub.cfg disable_mtrr_trim=1 to unlock AMD Platform 3.5GB RAM limitation
# 2023.03.17
# Update : AMD CPU FRIEND mode menu usage restriction release (except HP N36L/N40L/N54L)
# 2023.03.18
# Update : TCRP FRIEND / JOT menu selection method improvement
# 2023.03.21
# Update : Multilingual menu support started (Korean, Chinese, Japanese, Russian, French, German, Spanish, Brazilian, Italian supported)
# 2023.03.25
# Update : Add language selection menu
# 2023.03.29
# Update : Merging DDSML and EUDEV into one, Improved nic recognition speed by improving realtek firmware omission
# 2023.04.04
# Update : DSM Smallupdateversion Path Management
# 2023.04.15
# Update : Keymap now actually works. (Thanks Orphée)
# 2023.04.29
# Update : Add Postupdate boot entry to Grub Boot for Jot Postupdate to utilize FRIEND's Ramdisk Update
# 2023.05.01
# Update : Add Support DSM 7.2-64551 RC
# 2023.05.02
# Update : Added sa6400 (epyc7002)
# 2023.05.06
# Update : Add 5 models DS720+,RS1221+,RS1619xs+,RS3621xs+,SA3400
# 2023.05.08
# Update : 7.0.1-42218 menu open for all models
# 2023.05.12
# Update : Add Support DSM 7.2-64561 Official Version
# 2023.05.23
# Update : Add Getty Console to DSM 7.2
# 2023.05.26
# Update : Added ds916+ (braswell), 7.2.0 Jot Menu Creation for HP PCs
# 2023.06.03
# Update : Add Support DSM 7.2-64570 Official Version
# 2023.06.17
# Update : Added ds1821+ (v1000)
# 2023.06.18
# Update : Added ds1823xs+ (v1000), ds620slim (apollokale), ds1819+ (denverton)
# 2023.06.20
# Update : Add Support DSM 7.2-64570-1 Official Version
# 2023.07.07
# Update : Fix Bug for userdts option
# 2023.08.24 (M-SHELL for TCRP, v0.9.5.0 release)
# Update : Add storage panel size selection menu
# 2023.08.29
# Update : Added a function to store loader.img for DSM 7.2 for 7.2 automatic loader build of 7.0.1, 7.1.1
# 2023.09.26
# Update : Add Support DSM 7.2.1-69057 Official Version
# 2023.09.30
# Update : Fixed locale selection issue, modified some menu guidance text
# 2023.10.01
# Update : Add "Show SATA(s) # ports and drives" menu
# 2023.10.07
# Update : Add "Burn Anither TCRP Bootloader to USB or SSD" menu
# 2023.10.09
# Update : Add "Clone TCRP Bootloader to USB or SSD" menu
# 2023.10.17
# Update : Add "Show error log of running loader" menu
# 2023.10.18 v0.9.6.0
# Update : Improved extension processing speed (local copy instead of remote curl download)
# 2023.10.22 v0.9.7.0
# Update : Improved build processing speed (removed pat file download process)
# 2023.10.24 v0.9.7.1
# Update : Back to DSM Pat Handle Method
# 2023.10.27 v1.0.0.0
# Update : Kernel patch process improvements    
# 2023.11.04 
# Update : Added DS1522+ (r1000), DS220+ (geminilake), DS2419+ (denverton), DS423+ (geminilake), DS718+ (apollolake), RS2423+ (v1000)
# 2023.11.28
# Update : Turn off thread limits when displaying models (Thanks alirz1)
# 2023.12.01
# Update : Separate tcrp-addons and tcrp-modules repo processing methods
# 2023.12.02
# Update : Add offline loader build function
# 2023.12.18 v1.0.1.0
# Update : Upgrade from Tinycore version 12.0 (kernel 5.10.3) to 14.0 (kernel 6.1.2) to improve compatibility with the latest devices.
# 2023.12.31        
# Added SataPortMap/DiskIdxMap prevent initialization menu for virtual machines  
# 2024.02.03
# Created a menu to select the mac-spoof add-on and a submenu for additional features.
# 2024.02.06
# update corepure64.gz for tc user ttyS0 serial console works
# 2024.02.08
# Add Apollolake DS218+
# 2024.02.22 v1.0.2.0
# Remove restrictions on use of DT-based models when using HBA (apply mpt3sas blacklist instead)
# 2024.03.06 v1.0.2.2
# Recycle initrd-dsm instead of custom.gz (extract /exts)
# 2024.03.13 v1.0.2.3 
# Added RedPill bootloader hard disk porting function
# 2024.03.15
# Added RedPill bootloader hard disk porting function supporting 1 SHR Type DISK
# 2024.03.18
# Added RedPill bootloader hard disk porting function supporting All SHR & RAID Type DISK
# 2024.03.22 v1.0.2.4 
# Added NVMe bootloader support
# 2024.03.23
# Fixed bug where both modules disappear when switching between ddsml and eudev (Causes NIC unresponsiveness)
# 2024.03.24    
# Added missing mmc partition search function
# 2024.04.01 v1.0.2.5
# Provides menu option to disable i915 module loading to prevent console blackout in ApolloLake (DS918+), GeminiLake (DS920+), and Epyc7002 (SA6400)
# 2024.04.09 v1.0.2.6
# Added multilingual support languages (locales) (Arabic, Hindi, Hungarian, Indonesian, Turkish)
# 2024.04.09 v1.0.2.7
# dbgutils Addon Add/Delete selection menu
# 2024.04.14
# sortnetif Addon Add/Delete selection menu
# 2024.05.08 v1.0.2.8
# Added multilingual support languages (locales) (Amharic-Ethiopian, Thai)
# 2024.05.13
# Menu configuration for adding nvmesystem addon
# 2024.05.26 v1.0.3.0
# Integrate my, rploader.sh, myfunc.h into functions.sh, optimize distribution
# 2024.06.01 v1.0.3.1, 1.0.3.2
# Added loader file packing menu for remote update, Added dom_szmax for jot mode
# 2024.06.04 v1.0.3.3 
# Boot entry order for jot mode synchronized with Friend's order
# 2024.06.08 v1.0.3.4
# Maintain boot-wait addon when using satadom in SA6400
# 2024.06.09 v1.0.3.5 
# Remove getstaticmodule() and undefined PROXY variables (cause of lkm download failure in final release)
# 2024.06.10 v1.0.3.6 
# Use intel_iommu on the command line
# 2024.06.11 v1.0.3.7 
# Add command line native satadom support option change menu
# 2024.06.17 v1.0.3.8
# Sort netif order by bus-id order (Synology netif sorting method)
# 2024.07.06 v1.0.3.9 
# NVMe-related function supplementation and error correction
# Discontinue use of sortnetif addon, discontinue use of sortnetif if there is only 1 NIC
# 2024.07.07 v1.0.4.0 
# Added sata_remap processing menu for SataPort reordering.
# 2024.08.23 v1.0.4.1 
# Added a feature to check whether the pre-counted number of disks matches when booting Friend
# 2024.08.26 v1.0.4.2
# Update : Add Support DSM 7.2.2-72803 Official Version
# 2024.08.31 v1.0.4.3 
# No separation between USB/SATA menus in Jot Mod (boot menu merge)
# 2024.09.05 v1.0.4.4 
# Loader building is blocked when using Apollolake + proxmox(kvm)/qemu(kvm) (KP occurs in versions after lkm 24.8.29)
# 2024.09.08 v1.0.4.5 
# Solved the KP occurrence issue when using SATA-type bootloader in proxmox(kvm), 
# SA6400(epyc7002) integration from lkm5 (lkm 24.9.8)
# 2024.09.09 v1.0.4.6 
# Rearrange menu order, automatically enter Gen value when S/N or mac is not selected
# 2024.09.12 v1.0.4.7 
# Fix from DSM 7.2.2-72803 to DSM 7.2.2-72806
# 2024.10.14 v1.0.4.8 
# Enable mmc (SD Card) bus type recognition for the bootloader
# 2024.10.15 v1.0.4.9 
# When mmc bus type is used, module processing method is applied with priority given to eudev instead of ddsml.
# 2024.10.26 v1.0.5.0 
# Improved internet check function in menu.sh
# 2024.11.04 v1.0.5.1 
# Added manual update feature to friend specified version, added disable/enable friend automatic update feature
# 2024.11.05 v1.0.5.2 
# Upgraded grub version from 2.06 to 2.12 ( improved uefi, legacy boot compatibility [especially in jot mode] )
# 2024.11.14 v1.0.6.0 
# Added the ability to choose between the integrated modules all-modules (tcrp) and rr-modules
# 2024.11.16 v1.0.6.1 
# Improved bootloader boot partition detection method
# 2024.11.19 v1.0.6.2 
# Changed to use only the first one when multiple bootloaders exist
# 2024.11.27 v1.0.6.3
# Added ability to force loading mmc and sd modules when loading Tinycore Linux
# 2024.12.17 v1.0.6.4 
# Expanded MAC address support from 4 to 8.
# 2024.12.20 v1.0.6.5 
# Includes tinycore linux scsi module for scsi type bootloader support.
# 2024.12.22 v1.0.6.6 
# Discontinuing support for DS3615xs.
# 2024.12.23 v1.0.6.7
# Applying REDPILL background image to grub boot
# 2025.01.01 v1.0.6.8
# i915.modeset=0 menu processing improvement (FRIEND guidance console is activated when i915 transcoding is disabled)
# 2025.01.06 v1.1.0.0 
# Added features for distribution of xTCRP (Tinycore Linux stripped down version)
# 2025.01.12 v1.1.0.1 
# When using a single m.2 NVMe volume, the DDSML error issue has occurred, 
# so menu usage has been excluded and related support has been strengthened.
# 2025.01.29 v1.2.0.0 
# Added new platforms purley, broadwellnkv2, broadwellntbap and started supporting all models for each platform
# 2025.02.02 v1.2.1.0 
# Create tinycore-mshell and xTCRP together in grub boot. Merge Re-install boot entries without USB/SATA distinction and fix KP bug.
# 2025.02.06 v1.2.1.1 
# Renewal of SynoDisk bootloader injection function
# 2025.02.07 v1.2.1.2 
# SynoDisk with Bootloader Injection Supports NVMe DISK
# 2025.02.09 v1.2.1.3 
# SynoDisk with Bootloader Injection Supports Single SHR DISK
# 2025.02.10 v1.2.1.4 
# SynoDisk with bootloader injection feature discontinues support for BASIC or JBOD DISK
# 2025.02.11 v1.2.1.5 
# SynoDisk with bootloader injection uses UUID 8765-4321 instead of 6234-C863
# 2025.02.17 v1.2.1.6 
# DS3615xs(bromolow) support again, LEGACY boot mode must be used!
# 2025.02.25 v1.2.1.7 
# SynoDisk with Bootloader Injection Supports 2.4GB /dev/md0 size (before dsm 7.1.1)
# 2025.03.01 v1.2.1.8 
# Modify the method of checking Internet connection in menu.sh
# 2025.03.06 v1.2.1.9 
# Fixed to keep graphic console screen even in Jot Mode/Legacy Boot environment (use gfxpayload=keep)
# 2025.03.07 v1.2.2.0 
# Activate Tinycore TTYD web console (port 7681, login use tc/P@ssw0rd)
# 2025.03.11 v1.2.2.1 
# TTYD web console baremetal headless support fix
# 2025.03.13 v1.2.2.2 
# Added to change the default value of the Grub boot entry (in the submenu)
# 2025.03.29 v1.2.2.3
# Added a feature to immediately reflect changes to user_config.json (no need for loader build)
# 2025.04.09 v1.2.2.4 
# SynoDisk with bootloader injection Support SHR 2TB or more
# 2025.04.12 v1.2.2.5 
# SynoDisk with bootloader injection Support UEFI ESP and two more SHR 2TB or more
# 2025.04.12 v1.2.2.6 
# SynoDisk with bootloader injection Support All Type GPT (BASIC, JBOD, SHR, RAID1,5,6)
# 2025.04.13 v1.2.2.7 
# SynoDisk with bootloader injection Support xTCRP loader rebuild
# 2025.04.15 v1.2.2.8 
# Fix DS920+ 3rd partition space shortage issue with SynoDisk with bootloader injection
# 2025.04.18 v1.2.2.9 
# Fixed the issue where the font of the menu focus would be broken 
# when changing to a 2-byte Unicode language during the first execution of menu.sh.
# Apply i915-related firmware only to sa6400, reduce the size of the patched dsm kernel in other models 
# (solve the issue of insufficient space for injection of large-capacity kernel bootloader such as ds920+/ds1621+)
# 2025.04.22 v1.2.3.0 
# avoton (DS1515+ kernel 3) support started
# 2025.04.23 v1.2.3.1 
# cedarview (DS713+ kernel 3) support started
# 2025.04.24 v1.2.3.2 
# More models supported for avoton and cedarview (including DS1815+)
# 2025.04.24 v1.2.3.3 
# v1000nk (DS925+ kernel 5) support started
# 2025.05.14 v1.2.3.4 
# Added Addon selection menu for vmtools, qemu-guest-agent
# 2025.05.21 v1.2.3.5 
# Added DSM password reset (change) and DSM user add menus
# 2025.05.24 v1.2.3.6
# Added Clean System Partition(md0) menu
# 2025.05.26 v1.2.3.7 
# Added Bootentry Update version correction menu
# 2025.05.29 v1.2.3.8 
# r1000nk, geminilakenk (DS725+, DS425+ kernel 5) support started
# 2025.06.03 v1.2.5.0 
# Added SYNO RAID (LVM) volume mount menu (for data recovery)
# 2025.06.05 v1.2.5.1 
# Added a dedicated menu for mounting SYNO BTRFS volumes (for data recovery)
# Requires Tinycore version 9 with kernel 4, like Synology.
# 2025.06.11 v1.2.5.2 
# Resize 2nd partition of rd.gz when injecting Geminilake and v1000 bootloader
# 2025.06.28 v1.2.5.3 
# Format Disk Menu Improvements
# 2025.07.02 v1.2.5.4 
# Apply separate patched buildroot to older AMD CPUs
# 2025.08.14 v1.2.5.5 
# Separate build pre-option selection menu
# 2025.09.01 v1.2.5.6 
# Added udma-crc-check Addon for Telegram alarm when S.M.A.R.T UDMA CRC Count (ID 199) increases
# 2025.10.06 v1.2.5.7 
# Dramatically improved USB backup speed
# 2025.10.08 v1.2.6.0 
# Add Support DSM 7.3.0-81180 Official Version (For kernel 4.4-based use only)
# 2025.10.22 v1.2.6.1 
# Loader image size is distributed in two sizes: 2GB and 4GB
# 2025.10.24 v1.2.6.2 
# When changing user_config.json, process cmd_line at once without loader build
# 2025.10.29 v1.2.6.3
# Add Support DSM 7.3.1-86003 Official Version (For kernel 4.4-based use only)
# 2025.10.31 v1.2.6.4 
# Add Support DSM 6.2.4-25556 Official Version
# 2025.11.07 v1.2.6.5 
# Added Format System Partition(md0) menu for new install
# 2025.11.18 v1.2.6.6 
# Added default processing of Verbose OFF when building a loader & warning message when building 7.3 or 7.3.1 loader
# 2025.12.04 v1.2.6.7 
# Add Support DSM 7.3.2-86009 Official Version (For kernel 4.4-based use only)
# 2025.12.17 v1.2.6.8 
# Improved backuploader() function [reflects free space check before backup]
# 2025.12.31 v1.2.6.9 
# Stabilization of the system partition (md0) format menu
# 2026.01.24 v1.2.7.0 
# Skip backup and reboot after ttyd injection (to prevent infinite reboots)
# 2026.01.30 v1.2.7.1 
# Added support for DSM 7.1.0, added support for Braswell (DS916+, DS716+)
# 2026.02.05 v1.2.7.2 
# Apply timeout when selecting locale
# Added EUDEV+DDSML automatic conversion function after Kernel 5 model detects R8168
# 2026.02.08 v1.2.7.3 
# Changes to warning messages and guides when building the DSM 7.3.X loader
# 2026.02.12 v1.2.7.4 
# Removed warning message when building DSM 7.3.X loader, adjusted Jot Grub boot entry
# 2026.02.22 v1.2.7.5 
# Remove the default internalportcfg value (0xffff) in user_config.json
# 2026.02.26 v1.2.7.6 
# Expose modular selection menu as upper menu
# 2026.03.06 v1.2.7.7 
# Use static firmware and module loading methods when using custom modules
# 2026.03.07 v1.2.7.8 
# Support for RS18016xs+ (bromolow DSM 7.3.x) and Traditional Chinese
# 2026.03.10 v1.2.7.9 
# Switch from zstd to xz(lzma2) when compressing initrd-dsm (ramdisk) of custom module.
# 2026.03.15 v1.2.8.0 
# Discontinued the use of the term Jot and standardized to Direct-Boot
# 2026.03.17 v1.2.8.1 
# Official epyc7002(sa6400) 7.3.2 amdgpu module support
# 2026.03.19 v1.2.8.2 
# Switch all-modules loading method from dynamic loading to static loading (like RR/ARC)
# 2026.03.19 v1.2.8.3 
# Added user DTS file mapping feature
# 2026.03.20 v1.2.8.4 
# Supports two distinct menus for module loading methods: In-Memory Module Loading (IML) / Persistent Module Loading (PML)
# 2026.03.24 v1.2.8.5 
# Discontinued Direct-Boot feature, added menu to revert to previous version build
# 2026.03.25 v1.2.8.6 
# Added a menu to block automatic updates for Tinycore Loader Builder(TCB) and FRIEND Kernel Console(FKC).
# 2026.03.28 v1.2.8.7 
# Switching the loading method for the last inactive Grub boot entry, DSM Reinstallation (Junior).
# 2026.04.03 v1.2.8.8 
# Fixed missing firmware inclusion in PML method (initrd-dsm size increased by approximately 60~100MB)
# 2026.04.12 v1.2.8.9 
# Separating and stabilizing lkm(redpill.ko) by platform and DSM version
# 2026.04.14 v1.2.9.0 
# HBA controller support begins on Geminilake (DS920+), R1000 (DS923+), and V1000 (DS1621+)
# 2026.04.19 v1.2.9.1 
# Fixed HBA syno_block_info write failure error when using custom-modules
# Correct display of HBA disk firmware version in Disk Manager
# Block synolanstatus to inhibit the ixgbe loop (about 50 seconds/30 times) in broadwellnk/broadwell/denverton.
# 2026.05.01 v1.2.9.2 
# Support Insyde Bios Based Models
# The only model supporting Intel 3rd Gen Official Modules (all-modules) Improvements for RS18016xs+ (bromlow, Kernel 3)        
# 2026.05.07 v1.2.9.3 
# Fixed the conflict issue between Realtek wrapper rxtx and the vanilla version (with pilot sa6400)
# Updating and stabilizing the latest version of the r8168 module
# 2026.05.14 v1.2.9.4 
# mshell uses self-compiled modules, extending support for kernel 3-based modules
# 2026.05.22 v1.2.9.5 
# amd-modules begins supporting AMD GPU DRM (H/W transcoding) - Available only on Kernel 5 platforms
# 2026.05.25 v1.2.9.6
# AMD GPU DRM Kernel 4.4.302 Full Platform Support Started in amd-modules
# 2026.05.27 v1.2.9.7 
# Intel iGPU i915 DRM Kernel 4.4.302 All Platform Supports in all-modules
# 2026.05.27 v1.2.9.8
# Keep pats.json at persistent /home/tc so a redpill-load clean no longer empties the DSM version (BUILD)
# 2026.06.02 v1.2.9.9 
# Complete independence from dependencies on other loader modules, MSHELL module secures its own source tree 
# (Integrated Module Pack, i915 DRM, amdgpu DRM, etc.)
# 2026.06.03 v1.3.0.0
# Resolved the issue where custom-modules were not working. (Branching error in handling dedicated bzImage usage)
# 2026.06.07 v1.3.0.1
# Detect BMI2 CPU support at startup; on kernel 5.10.55+ with non-BMI2 CPUs, restrict module selection to custom-modules only (all 4 platforms).
# custom-modules now supported on all 4 platforms (epyc7002, geminilakenk, r1000nk, v1000nk). icelaked added from v1.3.0.8.
# 2026.06.10 v1.3.0.2 
# redpill addons git clone stabilization
# The i915 and amdgpu modules can be used simultaneously in custom-modules. (/dev/dri/renderD128, /dev/dri/renderD129)
# 2026.06.12 v1.3.0.3 
# i915 + amdgpu Dual DRM & Expanded AMD Chipset Support in all-modules. (/dev/dri/renderD128, /dev/dri/renderD129)
# 2026.06.15 v1.3.0.4 
# Delivered a Linux 5.4 LTS OOT backport of i915 and amdgpu as a unified dual-DRM build, 
# enabling Intel iGPU (up to GEN11/Ice Lake) and AMD dGPU (Polaris~RDNA1) to coexist on DSM 4.4.302 without kernel rebuilding.
# Full coverage across 10 platforms × DSM 7.2/7.3 (20 builds), sharing a single `drm.ko` to eliminate ABI conflicts between drivers.
# 2026.06.17 v1.3.0.5 
# Add Support DSM 7.4.0-90075 Official Version
# 2026.06.19 v1.3.0.6
# Support for the NO DRM Module Pack (simplified version for Inject Loader to Disk) has started in nodrm-modules.
# 2026.06.25 v1.3.0.7
# Added "Check / Expand System Partition(md0) Capacity" menu under Syno disk and partition handling.
# Detects a legacy 2.4GB md0 on an 8GB partition (blocks DSM 7.4 upgrade at ~56% file-corrupt) and grows md0 + ext4 to the full partition.

# 2026.07.01 v1.3.0.8
# Added icelaked platform support (FS3420, RS1626xs+, RS3626xs, RS4826xs+, RS6426xs+). Supported from DSM 7.4 onwards.
# Module packs are epyc7002-based fake/preview. Only vanilla NIC drivers work (igb, i40e, ixgbe, r8168, bnxt_en, mlx4/mlx5, atlantic, etc.).

# 2026.07.04 v1.3.0.9
# Added epyc7003ntb platform support (PAS7700). Supported from DSM 7.4 onwards.

# 2026.07.08 v1.3.1.0
# Added FS6420 model support. FS6420 is epyc7003 platform (AMD EPYC 7303, single controller, DSM 7.4.0-90075).
# Started support for DSM 7.4 official toolchain-based modules.

# 2026.07.10 v1.3.1.1
# Added DHCP lease-renewal suppression for the TinyCore loader session (freezes the DHCP-assigned IP during build,
# stopping periodic renew/rebind traffic and preventing mid-build IP changes).

# 2026.07.16 v1.4.0.0
# Begin TinyCore -> Alpine Linux (musl) diskless migration (alpine-redpill branch).

# 2026.07.19 v1.4.1.0
# Fixed low-RAM (2GB) build-time OOM (rootfs tmpfs/disk-swap tuning), dual-NIC auto-DHCP, ESC/Cancel menu exit,
# and several build/menu script robustness fixes.

# 2026.07.19 v1.4.1.1
# Fixed xTCRP falling back to the stale main branch for functions.sh, raised low-RAM swap to 1.5GB, added
# redpill-load download diagnostics, fixed tcrp-modules/tcrp-addons/rp-ext branch references, brightened
# terminal colors.

# 2026.07.22 v1.4.1.2
# Build failures now always show a memory/ramdisk diagnostic (RAM/swap/tmpfs usage, OOM-killer detection)
# regardless of verbose mode, and surface previously-hidden cpio/download error detail. monitor() now shows
# ramdisk (tmpfs) size/usage. Low-RAM swap now layers zram (fast, priority 200) in front of the disk
# swapfile (priority 100); cleanupmemory() cycles all active swap devices.

# 2026.07.22 v1.4.2.0
# HEADLINE: DSM .pat files slimmed to ~3% of their original size (only the 5 files a build actually needs
# are kept, both in the permanent cache and during the build itself) - directly cuts the largest source
# of low-RAM build-time OOM. Also: fixed curl -n(--netrc) breaking extension downloads, /lib64 symlink
# re-creation errors, dialog hanging on TERM=dumb SSH sessions, xTCRP regressing to stale main branch
# (twice more), and bspatch losing its execute bit.

# 2026.07.24 v1.4.2.1
# Added DSM 7.4.1-90080 (official) to the supported revision whitelist for all models, and fixed the
# revision-picker menu truncating the oldest supported version (12 buckets now, slice was still 11).

# 2026.07.25 v1.4.2.2
# Fixed the revision-picker still hiding the 12th (oldest) entry on some models (tags lookup array was
# still only 11 letters). Unified BMI2 version gating across module-name/loader-mode/version-picker: a
# BMI2-less CPU can now only use < 7.3.0 (all-modules) or 7.3.0-7.3.2 (custom-modules), consistently
# blocking DSM 7.4.0+ everywhere, including immediately at model-selection time. Replaced the stale
# TinyCore /etc/motd with an alpine-redpill-branded colored logo (mshell only, xTCRP unaffected).

# 2026.07.26 v1.4.2.3
# HEADLINE: End-to-end NVIDIA hardware-transcoding support (main menu g) - driver version, optional
# NVENC ffmpeg, addon enable, all resolved live against kernel/platform capability; verified on real
# hardware (Quadro P620, epyc7002 + geminilake). Fixed the NVIDIA addon silently missing from built
# loaders (bundled-exts.json restored as source of truth; drifted installs self-repair). Generalized
# addon preservation via an upstream-diff merged-addons.json instead of a hardcoded capture list.
# Reworked the main menu (k/c under z, dtsmapping moved, all-lowercase indices, MAC as its own
# up-to-8-interface submenu, panel size in the title bar). Also fixed: 8-port MAC flow dropping out
# after eth6; `menu.sh test` crashing on new message IDs; --no-tags hiding submenu index letters;
# missing Mesa DRI packages leaving X's framebuffer frozen. 18 languages updated with 2 new strings.

# 2026.07.31 v1.4.2.4
# Completed menu localization - all remaining hardcoded English strings in the main menu and its
# submenus are now translated into all 18 supported languages. Verbose Mode submenu rebuilt as a
# dialog window, and the under-6GB block notice for 'Rebuild Previous Version' is now a dialog
# popup. Fixed a dialog sizing bug that closed the Verbose submenu instantly on 24-row consoles.

# 2026.08.01 v1.4.2.5
# Disabled the legacy TinyCore-only multi-NIC eth* reorder and DHCP/default-route reset at menu
# startup. Alpine and xTCRP already enumerate NICs in PCI order, so this preserves active SSH
# management sessions. Expanded BMI2-free custom-modules support on kernel-5 platforms through
# DSM 7.4.1 and aligned the cap, model-selection correction, picker filtering, and mode validation.

# 2026.08.02 v1.4.2.6
# Added a standalone dialog-based loader burner. Legacy TinyCore media without an alpine partition
# can be converted while user_config.json is backed up and restored when present. The 5GB image
# requires at least 8GB RAM; a missing user_config.json no longer blocks recording.

# 2026.08.07 v1.4.2.7
# Added cache panel size selection and improved loader burner display locale and menu behavior

# 2026.08.12 v1.4.2.8
# Added AMD runtime staging MSHELL Manager updates MAC menu defaults USB cmdline preservation and
# initial image GRUB display fix

# 2026.08.15 v1.4.2.9
# Added Alpine 3.8 kernel 4.14 BTRFS recovery environment with storage modules DHCP and BTRFS LVM mount support

# 2026.08.16 v1.4.3.0
# Fixed several non-interactive/friend-kernel build issues: prerelease tag lookup no longer fails
# TLS verification without a CA bundle, PAT cache and extension index/recipe files written via
# sudo on a friend kernel are no longer left unreadable to the tc user, and the build progress bar
# no longer errors when no controlling terminal is attached.

# 2026.08.17 v1.4.3.1
# Promoted from the test track: /home/tc/user_config.json is now a symlink onto
# /mnt/tcrp/user_config.json instead of a second, separately-synced copy, with writes preserving
# the symlink and general.usb_line no longer accumulating orphaned sn/mac/vid/pid/netif_num
# entries after they are removed from extra_cmdline.

# 2026.08.19 v1.4.3.2
# HEADLINE: NetConsole early log - stream the boot log over UDP to another PC in real time, no
# serial port/internet/DHCP required, right up to the last line before a panic. New menu item at
# the top of Environment: enter only the listener's IP, everything else (own interface/IP,
# listener MAC via ping+ARP lookup) is auto-detected; translated into all 18 langMenu() locales.
# netconsole.ko is sourced from the DSM .pat's hda1.tgz and embedded permanently into the cached
# minipat so it survives re-packing; insmod runs backgrounded with a retry loop from inside
# linuxrc.syno's Main() (earliest point where /proc is mounted but eth0 isn't up yet), parsing
# the cmdline with shell builtins only since tr isn't available that early. Also: raw.githubusercontent.com
# CDN cache busting for every curl call (not just self-update), SataPortMap/DiskIdxMap defaults,
# MODULES_TAG accuracy, usb_line orphan cleanup, git-clone failure validation, and checkcpu()
# no longer depending on lscpu.

# 2026.08.22 v1.4.3.3
# HEADLINE: Inject Bootloader to Syno DISK (inject_loader/remove_loader) repaired end-to-end
# on real hardware, including the >2TB GPT path. Fixed: missing sudo on fdisk -l plus unquoted
# comparisons crashing partition-boundary math; blockdev --rereadpt "Resource busy" from a
# still-assembled md/LVM stack (new rereadPartitionTable() helper stops and retries); forced
# mkfs.vfat -F16 silently failing on small leftover-space partitions with its exit code
# discarded; remove_loader() leaving stale mounts across GPT/MBR delete loops; an unbound
# ORIGIN_PLATFORM crash (inject_loader() runs standalone, not through getvarsmshell()); trailing-
# gap sector math landing partitions 6/7 in the wrong (leading) gap on newer util-linux fdisk,
# and its "wipe signature?" prompt desyncing piped automation; a hardcoded
# /usr/local/sbin/gdisk path and a missing sgdisk/grub-efi/grub-bios mapping in the tce-load
# shim that broke the GPT branch's grub-install outright; xtcrp.tgz dropped from the injection
# path (never fit the leftover space anyway). Also: dialog UI for disk selection and
# confirmations, a per-file size breakdown for partition 4 (bzImage-friend/initrd-friend)
# matching partition 7's style, and wr_part3()'s space-check log no longer reporting the whole
# loader partition's usage as the transfer size.
# MSHELL Manager now pulls from the public mshell-manager-rel release mirror via the GitHub API
# at build time instead of a version-pinned copy pushed into alpine-redpill/tools; Syno Smart
# Info is staged the same way, straight from its own public releases/latest. Neither addon
# needs a metadata edit here on release any more. Also: firmwareamdgpu.tgz (~28% of initrd-dsm)
# is now dropped when no AMD GPU is detected on the build box, and prefillDefaultSataPortMap()
# reuses kver5platforms instead of a hand-maintained DT-platform exclusion list that had
# drifted out of sync.

# 2026.08.23 v1.4.3.4
# HEADLINE: Static IP assignment (Additional Functions, Static IP Settings) - pick an
# interface, IP/CIDR, gateway, DNS, optional HTTP proxy (validated for an http or https
# scheme before save). Saved to user_config.json and turned into a network cmdline parameter
# (network.MAC equals address/netmask/gateway/dns) at kexec time; baking a static ifcfg-ethN
# into the DSM ramdisk was tried first and confirmed on real hardware to get silently
# overwritten by DSM's own post-boot network manager regardless of how it was written. The
# tcrp-addons misc add-on consumes that cmdline parameter twice, once during the ramdisk
# patch stage and again via a new persistent mshell-network service that reapplies it right
# after DSM's own network service finishes, so DSM's own DHCP client cannot quietly win the
# race on a later boot. Verified end-to-end on real hardware.
# Also: fixed safe_fetch/models.json in menu.sh test mode not cache-busting against the CDN;
# fixed a buildloader bug where USB_LINE/CMD_LINE assembly used a plus sign as if it were
# bash string concatenation, replaced with a small cmdline_append helper used by both
# functions.sh and tcrpfriend's boot.sh; fixed the Prevent SataPortMap/DiskIdxMap
# initialization toggle passing a token my() doesn't recognize, which crashed the build when
# ON and silently reset the values every rebuild when OFF; nic_link_kick now skips NICs with
# no carrier or an already-valid address instead of kicking every physical NIC
# unconditionally, saving up to 70 seconds across retries; rploader's headless build path
# now re-downloads models.json like the interactive my() path already did.

# 2026.08.24 v1.4.3.5
# Offline static IP setup applies settings in the running FRIEND kernel and returns to the normal menu after network activation
# Centralized package manifest and user config persistence

# 2026.08.25 v1.4.3.6
# HEADLINE: A saved static IP is now applied automatically on every boot, not just the
# boot it was configured on. apply_saved_static_ip() runs before any DHCP attempt and,
# if ipsettings.ipset is already static, applies the saved IP/gateway/DNS/proxy directly
# and skips the 3-attempt DHCP retry loop entirely, since it could never succeed on that
# network anyway. The offline static IP setup dialog no longer reappears in this case
# either.

# 2026.08.28 v1.4.3.7
# HEADLINE: Static IP now supports up to 8 NICs with a single primary gateway,
# replacing the old single NIC design. ipsettings becomes an array with one primary
# entry owning the default route, and the gateway may be left blank on other NICs
# (only meaningful if that NIC shares the primary NIC's subnet). DNS moves out of
# each NIC and becomes one required global setting instead, since Linux has no per
# interface DNS concept, and is carried onto the primary NIC's gateway automatically
# when a NIC is promoted. The Static IP menu moves from the Additional Functions
# submenu up to the main menu, while TCB and FKC Auto Update Management and Rebuild
# Previous Version move down into Additional Functions in its place. Saving static
# IP settings now applies them to the running FRIEND kernel immediately instead of
# waiting for the next boot, and netproxy/netdns are always present in
# user_config.json now instead of only after a value is first saved.

# 2026.09.04 v1.4.3.8
# Multi NIC static routing and GPU package integration

# 2026.09.04 v1.4.3.9
# Added optional DoH fallback for Alpine GitHub downloads unified SPK download progress
# and reliable locale selection after network readiness

# 2026.09.06 v1.4.4.0
# Validated loader command line synchronization and build consistency checks

# 2026.09.06 v1.4.4.1
# Added configuration save guidance and safe command line rollback

# 2026.09.12 v1.4.4.2
# Added V1000NK DVA7400 model guidance for NVIDIA RTX 2000-class deep-learning GPUs

# 2026.09.14 v1.4.4.3
# Improved Alpine startup reliability with safe virtual disk mounting and clock synchronization

# 2026.09.15 v1.4.4.4
# Improved Alpine boot session reliability and preserved loader payload version metadata

# 2026.09.20 v1.4.4.5
# Responsive Alpine desktop reliability and optional SAN Manager repair

# 2026.09.21 v1.4.4.6
# Safe Alpine persistence and user config writes with consistent image overlay packaging

# 2026.09.22 v1.4.4.7
# Reliable Alpine overlay and loader partition writes

# 2026.09.29 v1.4.4.8
# Add optional ACPI fan sensor support expand model choices and simplify build options

# 2026.10.04 v1.4.5.0
# Restore the stable v1 4 4 8 loader baseline

# 2026.10.05 v1.4.5.1
# Automatic P3 P4 persistence recovery with ownership validation

# 2026.10.06 v1.4.5.2
# Restore previous release rebuild and protect Alpine persistence backups

# 2026.10.07 v1.4.5.3
# Select NVIDIA SPK versions and preserve xTCRP boot menu slots

# 2026.10.08 v1.4.5.4
# Harden remote loader packages and Docker loop image builds

# 2026.10.11 v1.4.5.5
# Prepare remote Docker rebuild packages and clarify QEMU Guest Agent selection

# 2026.10.12 v1.4.5.6
# Protect Alpine persistence and reconcile detected network interfaces

# 2026.10.22 v1.4.5.7
# Defer selected package installation until DSM is ready and refine GPU and NVMe options

# 2026.10.27 v1.4.5.8
# Make xTCRP builds more reliable and DSM hardware and disk status easier to inspect

# 2026.10.29 v1.4.5.9
# Route DSM selection through the reviewed target resolver

# 2026.10.29 v1.4.6.0
# Fix menu startup target BMI2 checks and kernel 5 policy

# 2026.10.30 v1.4.6.1
# Improve md0 reporting and expansion and review disk mappings

# 2026.11.01 v1.4.6.2
# Restore older CPU boot compatibility and improve system partition and disk mapping guidance

# 2026.11.01 v1.4.6.3
# Add advisory Nehalem checks for completed loader initrds and show the per-build result at the end of the build log

# 2026.11.03 v1.4.6.4
# Normalize incomplete saved IP settings and restore DHCP gateway routing

# 2026.11.05 v1.4.7.0
# Test all modules PML detour for BMI2 limited CPUs with verified kernel and module assets

# 2026.11.07 v1.4.7.1
# Raise the minimum Alpine OpenSSH package version

# 2026.11.17 v1.4.7.2
# Improve Alpine OpenSSH security and include offline WiFi scanning tools

# 2026.11.21 v1.4.7.3
# Add junior WiFi setup Intel Mac USB support and Gen8 compatibility guidance

# 2026.12.08 v1.4.7.4
# Improve NVMe system guidance and legacy hardware compatibility

# 2026.12.12 v1.4.7.5
# Improve NVMe system startup recovery NIC ordering and WiFi tool availability

# 2026.12.14 v1.4.7.6
# Add WiFi loader and Friend network support

# 2026.12.18 v1.4.7.7
# Improve WiFi compatibility and require a wired network device

# 2026.12.22 v1.4.7.8
# Improve network status, console startup and loader reliability

# 2026.12.30 v1.4.7.9
# Add pool based disk initialization with synchronized RAID selection and guarded automatic
# deactivation

function showlastupdate() {
    cat <<'EOF'

# 2025.04.18 v1.2.2.9 
# Fixed the issue where the font of the menu focus would be broken 
# when changing to a 2-byte Unicode language during the first execution of menu.sh.
# Apply i915-related firmware only to sa6400, reduce the size of the patched dsm kernel in other models 
# (solve the issue of insufficient space for injection of large-capacity kernel bootloader such as ds920+/ds1621+)

# 2025.04.22 v1.2.3.0 
# avoton (DS1515+ kernel 3) support started

# 2025.04.23 v1.2.3.1 
# cedarview (DS713+ kernel 3) support started

# 2025.04.24 v1.2.3.2 
# More models supported for avoton and cedarview (including DS1815+)

# 2025.04.24 v1.2.3.3 
# v1000nk (DS925+ kernel 5) support started

# 2025.05.14 v1.2.3.4 
# Added Addon selection menu for vmtools, qemu-guest-agent

# 2025.05.21 v1.2.3.5 
# Added DSM password reset (change) and DSM user add menus

# 2025.05.24 v1.2.3.6
# Added Clean System Partition(md0) menu

# 2025.05.26 v1.2.3.7 
# Added Bootentry Update version correction menu

# 2025.05.29 v1.2.3.8 
# r1000nk, geminilakenk (DS725+, DS425+ kernel 5) support started

# 2025.06.03 v1.2.5.0 
# Added SYNO RAID (LVM) volume mount menu (for data recovery)

# 2025.06.05 v1.2.5.1 
# Added a dedicated menu for mounting SYNO BTRFS volumes (for data recovery)
# Requires Tinycore version 9 with kernel 4, like Synology.

# 2025.06.11 v1.2.5.2 
# Resize 2nd partition of rd.gz when injecting Geminilake and v1000 bootloader

# 2025.06.28 v1.2.5.3 
# Format Disk Menu Improvements

# 2025.07.02 v1.2.5.4 
# Apply separate patched buildroot to older AMD CPUs

# 2025.08.14 v1.2.5.5
# Separate build pre-option selection menu

# 2025.09.01 v1.2.5.6 
# Added udma-crc-check Addon for Telegram alarm when S.M.A.R.T UDMA CRC Count (ID 199) increases

# 2025.10.06 v1.2.5.7 
# Dramatically improved USB backup speed

# 2025.10.08 v1.2.6.0 
# Add Support DSM 7.3.0-81180 Official Version (For kernel 4.4-based use only)

# 2025.10.22 v1.2.6.1 
# Loader image size is distributed in two sizes: 2GB and 4GB

# 2025.10.24 v1.2.6.2 
# When changing user_config.json, process cmd_line at once without loader build

# 2025.10.29 v1.2.6.3
# Add Support DSM 7.3.1-86003 Official Version (For kernel 4.4-based use only)

# 2025.10.31 v1.2.6.4 
# Add Support DSM 6.2.4-25556 Official Version

# 2025.11.07 v1.2.6.5 
# Added Format System Partition(md0) menu for new install

# 2025.11.18 v1.2.6.6 
# Added default processing of Verbose OFF when building a loader & warning message when building 7.3 or 7.3.1 loader

# 2025.12.04 v1.2.6.7 
# Add Support DSM 7.3.2-86009 Official Version (For kernel 4.4-based use only)

# 2025.12.17 v1.2.6.8 
# Improved backuploader() function [reflects free space check before backup]

# 2025.12.31 v1.2.6.9 
# Stabilization of the system partition (md0) format menu

# 2026.01.24 v1.2.7.0 
# Skip backup and reboot after ttyd injection (to prevent infinite reboots)

# 2026.01.30 v1.2.7.1 
# Added support for DSM 7.1.0, added support for Braswell (DS916+, DS716+)

# 2026.02.05 v1.2.7.2 
# Apply timeout when selecting locale
# Added EUDEV+DDSML automatic conversion function after Kernel 5 model detects R8168

# 2026.02.08 v1.2.7.3 
# Changes to warning messages and guides when building the DSM 7.3.X loader

# 2026.02.12 v1.2.7.4 
# Removed warning message when building DSM 7.3.X loader, adjusted Jot Grub boot entry

# 2026.02.22 v1.2.7.5 
# Remove the default internalportcfg value (0xffff) in user_config.json

# 2026.02.26 v1.2.7.6 
# Expose modular selection menu as upper menu

# 2026.03.06 v1.2.7.7 
# Use static firmware and module loading methods when using custom modules

# 2026.03.07 v1.2.7.8 
# Support for RS18016xs+ (bromolow DSM 7.3.x) and Traditional Chinese

# 2026.03.10 v1.2.7.9 
# Switch from zstd to xz(lzma2) when compressing initrd-dsm (ramdisk) of custom module.

# 2026.03.15 v1.2.8.0 
# Discontinued the use of the term Jot and standardized to Direct-Boot

# 2026.03.17 v1.2.8.1 
# Official epyc7002(sa6400) 7.3.2 amdgpu module support

# 2026.03.19 v1.2.8.2 
# Switch all-modules loading method from dynamic loading to static loading (like RR/ARC)

# 2026.03.20 v1.2.8.3 
# Added user DTS file mapping feature

# 2026.03.20 v1.2.8.4
# Supports two distinct menus for module loading methods: In-Memory Module Loading (IML) / Persistent Module Loading (PML)

# 2026.03.24 v1.2.8.5 
# Discontinued Direct-Boot feature, added menu to revert to previous version build

# 2026.03.25 v1.2.8.6 
# Added a menu to block automatic updates for Tinycore Loader Builder(TCB) and FRIEND Kernel Console(FKC).

# 2026.03.28 v1.2.8.7 
# Switching the loading method for the last inactive Grub boot entry, DSM Reinstallation (Junior).

# 2026.04.03 v1.2.8.8 
# Fixed missing firmware inclusion in PML method (initrd-dsm size increased by approximately 60~100MB)

# 2026.04.12 v1.2.8.9 
# Separating and stabilizing lkm(redpill.ko) by platform and DSM version

# 2026.04.14 v1.2.9.0 
# HBA controller support begins on Geminilake (DS920+), R1000 (DS923+), and V1000 (DS1621+)

# 2026.04.19 v1.2.9.1 
# Fixed HBA syno_block_info write failure error when using custom-modules
# Correct display of HBA disk firmware version in Disk Manager
# Block synolanstatus to inhibit the ixgbe loop (about 50 seconds/30 times) in broadwellnk/broadwell/denverton.

# 2026.05.01 v1.2.9.2 
# Support Insyde Bios Based Models
# The only model supporting Intel 3rd Gen Official Modules (all-modules) Improvements for RS18016xs+ (bromlow, Kernel 3)        

# 2026.05.07 v1.2.9.3 
# Fixed the conflict issue between Realtek wrapper rxtx and the vanilla version (with pilot sa6400)
# Updating and stabilizing the latest version of the r8168 module

# 2026.05.14 v1.2.9.4 
# mshell uses self-compiled modules, extending support for kernel 3-based modules

# 2026.05.22 v1.2.9.5 
# amd-modules begins supporting AMD GPU DRM (H/W transcoding) - Available only on Kernel 5 platforms

# 2026.05.25 v1.2.9.6
# AMD GPU DRM Kernel 4.4.302 Full Platform Support Started in amd-modules

# 2026.05.27 v1.2.9.7 
# Intel iGPU i915 DRM Kernel 4.4.302 All Platform Supports in all-modules

# 2026.05.27 v1.2.9.8
# Keep pats.json at persistent /home/tc so a redpill-load clean no longer empties the DSM version (BUILD)

# 2026.06.02 v1.2.9.9 
# Complete independence from dependencies on other loader modules, MSHELL module secures its own source tree 
# (Integrated Module Pack, i915 DRM, amdgpu DRM, etc.)

# 2026.06.03 v1.3.0.0 
# Resolved the issue where custom-modules were not working. (Branching error in handling dedicated bzImage usage)

# 2026.06.07 v1.3.0.1
# Detect BMI2 CPU support at startup; on kernel 5.10.55+ with non-BMI2 CPUs, restrict module selection to custom-modules only (all 4 platforms).
# custom-modules now supported on all 4 platforms (epyc7002, geminilakenk, r1000nk, v1000nk). icelaked added from v1.3.0.8.

# 2026.06.10 v1.3.0.2 
# redpill addons git clone stabilization
# The i915 and amdgpu modules can be used simultaneously in custom-modules. (/dev/dri/renderD128, /dev/dri/renderD129)

# 2026.06.12 v1.3.0.3 
# i915 + amdgpu Dual DRM & Expanded AMD Chipset Support in all-modules. (/dev/dri/renderD128, /dev/dri/renderD129)

# 2026.06.15 v1.3.0.4 
# Delivered a Linux 5.4 LTS OOT backport of i915 and amdgpu as a unified dual-DRM build, 
# enabling Intel iGPU (up to GEN11/Ice Lake) and AMD dGPU (Polaris~RDNA1) to coexist on DSM 4.4.302 without kernel rebuilding.
# Full coverage across 10 platforms × DSM 7.2/7.3 (20 builds), sharing a single `drm.ko` to eliminate ABI conflicts between drivers.

# 2026.06.17 v1.3.0.5 
# Add Support DSM 7.4.0-90075 Official Version

# 2026.06.19 v1.3.0.6
# Support for the NO DRM Module Pack (simplified version for Inject Loader to Disk) has started in nodrm-modules.

# 2026.06.25 v1.3.0.7
# Added "Check / Expand System Partition(md0) Capacity" menu (grows a legacy 2.4GB md0 to the full 8GB partition for DSM 7.4 upgrades).

# 2026.07.01 v1.3.0.8
# Added icelaked platform support (FS3420, RS1626xs+, RS3626xs, RS4826xs+, RS6426xs+). Supported from DSM 7.4 onwards.
# Module packs are epyc7002-based fake/preview. Only vanilla NIC drivers work (igb, i40e, ixgbe, r8168, bnxt_en, mlx4/mlx5, atlantic, etc.).

# 2026.07.04 v1.3.0.9
# Added epyc7003ntb platform support (PAS7700). Supported from DSM 7.4 onwards.

# 2026.07.08 v1.3.1.0
# Added FS6420 model support. FS6420 is epyc7003 platform (AMD EPYC 7303, single controller, DSM 7.4.0-90075).
# Started support for DSM 7.4 official toolchain-based modules.

# 2026.07.10 v1.3.1.1
# Added DHCP lease-renewal suppression for the TinyCore loader session (freezes the DHCP-assigned IP during build,
# stopping periodic renew/rebind traffic and preventing mid-build IP changes).

# 2026.07.16 v1.4.0.0
# Begin TinyCore -> Alpine Linux (musl) diskless migration (alpine-redpill branch).

# 2026.07.19 v1.4.1.0
# Fixed low-RAM (2GB) build-time OOM (rootfs tmpfs/disk-swap tuning), dual-NIC auto-DHCP, ESC/Cancel menu exit,
# and several build/menu script robustness fixes.

# 2026.07.19 v1.4.1.1
# Fixed xTCRP falling back to the stale main branch for functions.sh, raised low-RAM swap to 1.5GB, added
# redpill-load download diagnostics, fixed tcrp-modules/tcrp-addons/rp-ext branch references, brightened
# terminal colors.

# 2026.07.22 v1.4.1.2
# Build failures now always show a memory/ramdisk diagnostic (RAM/swap/tmpfs usage, OOM-killer detection)
# regardless of verbose mode, and surface previously-hidden cpio/download error detail. monitor() now shows
# ramdisk (tmpfs) size/usage. Low-RAM swap now layers zram (fast, priority 200) in front of the disk
# swapfile (priority 100); cleanupmemory() cycles all active swap devices.

# 2026.07.22 v1.4.2.0
# HEADLINE: DSM .pat files slimmed to ~3% of their original size (only the 5 files a build actually needs
# are kept, both in the permanent cache and during the build itself) - directly cuts the largest source
# of low-RAM build-time OOM. Also: fixed curl -n(--netrc) breaking extension downloads, /lib64 symlink
# re-creation errors, dialog hanging on TERM=dumb SSH sessions, xTCRP regressing to stale main branch
# (twice more), and bspatch losing its execute bit.

# 2026.07.24 v1.4.2.1
# Added DSM 7.4.1-90080 (official) to the supported revision whitelist for all models, and fixed the
# revision-picker menu truncating the oldest supported version (12 buckets now, slice was still 11).

# 2026.07.25 v1.4.2.2
# Fixed the revision-picker still hiding the 12th (oldest) entry on some models (tags lookup array was
# still only 11 letters). Unified BMI2 version gating across module-name/loader-mode/version-picker: a
# BMI2-less CPU can now only use < 7.3.0 (all-modules) or 7.3.0-7.3.2 (custom-modules), consistently
# blocking DSM 7.4.0+ everywhere, including immediately at model-selection time. Replaced the stale
# TinyCore /etc/motd with an alpine-redpill-branded colored logo (mshell only, xTCRP unaffected).

# 2026.07.26 v1.4.2.3
# HEADLINE: End-to-end NVIDIA hardware-transcoding support (main menu g) - driver version, optional
# NVENC ffmpeg, addon enable, all resolved live against kernel/platform capability; verified on real
# hardware (Quadro P620, epyc7002 + geminilake). Fixed the NVIDIA addon silently missing from built
# loaders (bundled-exts.json restored as source of truth; drifted installs self-repair). Generalized
# addon preservation via an upstream-diff merged-addons.json instead of a hardcoded capture list.
# Reworked the main menu (k/c under z, dtsmapping moved, all-lowercase indices, MAC as its own
# up-to-8-interface submenu, panel size in the title bar). Also fixed: 8-port MAC flow dropping out
# after eth6; `menu.sh test` crashing on new message IDs; --no-tags hiding submenu index letters;
# missing Mesa DRI packages leaving X's framebuffer frozen. 18 languages updated with 2 new strings.

# 2026.07.31 v1.4.2.4
# Completed menu localization - all remaining hardcoded English strings in the main menu and its
# submenus are now translated into all 18 supported languages. Verbose Mode submenu rebuilt as a
# dialog window, and the under-6GB block notice for 'Rebuild Previous Version' is now a dialog
# popup. Fixed a dialog sizing bug that closed the Verbose submenu instantly on 24-row consoles.

# 2026.08.01 v1.4.2.5
# Disabled the legacy TinyCore-only multi-NIC eth* reorder and DHCP/default-route reset at menu
# startup. Alpine and xTCRP already enumerate NICs in PCI order, so this preserves active SSH
# management sessions. Expanded BMI2-free custom-modules support on kernel-5 platforms through
# DSM 7.4.1 and aligned the cap, model-selection correction, picker filtering, and mode validation.

# 2026.08.02 v1.4.2.6
# Added a standalone dialog-based loader burner. Legacy TinyCore media without an alpine partition
# can be converted while user_config.json is backed up and restored when present. The 5GB image
# requires at least 8GB RAM; a missing user_config.json no longer blocks recording.

# 2026.08.07 v1.4.2.7
# Added cache panel size selection and improved loader burner display locale and menu behavior

# 2026.08.12 v1.4.2.8
# Added AMD runtime staging MSHELL Manager updates MAC menu defaults USB cmdline preservation and
# initial image GRUB display fix

# 2026.08.15 v1.4.2.9
# Added Alpine 3.8 kernel 4.14 BTRFS recovery environment with storage modules DHCP and BTRFS LVM mount support

# 2026.08.16 v1.4.3.0
# Fixed several non-interactive/friend-kernel build issues: prerelease tag lookup no longer fails
# TLS verification without a CA bundle, PAT cache and extension index/recipe files written via
# sudo on a friend kernel are no longer left unreadable to the tc user, and the build progress bar
# no longer errors when no controlling terminal is attached.

# 2026.08.17 v1.4.3.1
# Promoted /home/tc/user_config.json symlink (avoids two separately-synced copies) and its
# dependent usb_line/backup fixes from the test track.

# 2026.08.19 v1.4.3.2
# NetConsole early log: stream the boot log to another PC over UDP in real time, no serial
# port/internet/DHCP required. New Environment menu item auto-detects everything but the
# listener IP, translated into all 18 languages. Plus raw.githubusercontent.com cache busting
# and several small fixes (SataPortMap defaults, MODULES_TAG accuracy, usb_line cleanup,
# git-clone validation, checkcpu without lscpu).

# 2026.08.22 v1.4.3.3
# Inject Bootloader to Syno DISK repaired end-to-end on real hardware (>2TB GPT path
# included): fixed fdisk/blockdev/mkfs.vfat/mount/sector-math/gdisk-path bugs found while
# testing on real hardware, dropped xtcrp.tgz from the injection path, added a dialog UI and a
# per-file size breakdown for partition 4. MSHELL Manager and Syno Smart Info now pull their
# latest release directly from their own public GitHub Releases API instead of a version-pinned
# copy pushed into this repo.

# 2026.08.23 v1.4.3.4
# Static IP assignment: Additional Functions, Static IP Settings, saved to user_config.json
# and applied as a network cmdline parameter (network.MAC equals address/netmask/gateway/dns),
# consumed by the tcrp-addons misc add-on both at ramdisk-patch time and via a new persistent
# mshell-network service so DSM's own DHCP client cannot overwrite it after boot. Verified on
# real hardware. Also: CDN cache busting for menu.sh test's safe_fetch/models.json, a
# cmdline_append helper replacing a broken plus-sign string-concat bug in buildloader, a fix
# for the Prevent SataPortMap/DiskIdxMap toggle passing the wrong token to my(), nic_link_kick
# skipping NICs that don't need a kick, and rploader's headless build path re-downloading
# models.json.

# 2026.08.24 v1.4.3.5
# Offline static IP setup applies settings in the running FRIEND kernel and returns to the normal menu after network activation
# Centralized package manifest and user config persistence

# 2026.08.25 v1.4.3.6
# A saved static IP is now applied automatically on every boot, not just the boot it was
# configured on. apply_saved_static_ip() runs before any DHCP attempt and, if
# ipsettings.ipset is already static, applies the saved IP/gateway/DNS/proxy directly and
# skips the 3-attempt DHCP retry loop entirely, since it could never succeed on that
# network anyway. The offline static IP setup dialog no longer reappears in this case
# either.

# 2026.08.28 v1.4.3.7
# Static IP now supports up to 8 NICs with a single primary gateway. DNS becomes one
# required global setting instead of a per NIC field. The Static IP menu moves to the
# main menu, and TCB/FKC Auto Update Management plus Rebuild Previous Version move into
# Additional Functions in its place. Saved settings apply immediately on menu exit.

# 2026.09.04 v1.4.3.8
# Multi NIC static routing and GPU package integration

# 2026.09.04 v1.4.3.9
# Added optional DoH fallback for Alpine GitHub downloads unified SPK download progress
# and reliable locale selection after network readiness

# 2026.09.06 v1.4.4.0
# Validated loader command line synchronization and build consistency checks

# 2026.09.06 v1.4.4.1
# Added configuration save guidance and safe command line rollback

# 2026.09.12 v1.4.4.2
# Added V1000NK DVA7400 model guidance for NVIDIA RTX 2000-class deep-learning GPUs

# 2026.09.14 v1.4.4.3
# Improved Alpine startup reliability with safe virtual disk mounting and clock synchronization

# 2026.09.15 v1.4.4.4
# Improved Alpine boot session reliability and preserved loader payload version metadata

# 2026.09.20 v1.4.4.5
# Responsive Alpine desktop reliability and optional SAN Manager repair

# 2026.09.21 v1.4.4.6
# Safe Alpine persistence and user config writes with consistent image overlay packaging

# 2026.09.22 v1.4.4.7
# Reliable Alpine overlay and loader partition writes

# 2026.09.29 v1.4.4.8
# Add optional ACPI fan sensor support expand model choices and simplify build options

# 2026.10.04 v1.4.5.0
# Restore the stable v1 4 4 8 loader baseline

# 2026.10.05 v1.4.5.1
# Automatic P3 P4 persistence recovery with ownership validation

# 2026.10.06 v1.4.5.2
# Restore previous release rebuild and protect Alpine persistence backups

# 2026.10.07 v1.4.5.3
# Select NVIDIA SPK versions and preserve xTCRP boot menu slots

# 2026.10.08 v1.4.5.4
# Harden remote loader packages and Docker loop image builds

# 2026.10.11 v1.4.5.5
# Prepare remote Docker rebuild packages and clarify QEMU Guest Agent selection

# 2026.10.12 v1.4.5.6
# Protect Alpine persistence and reconcile detected network interfaces

# 2026.10.22 v1.4.5.7
# Defer selected package installation until DSM is ready and refine GPU and NVMe options

# 2026.10.27 v1.4.5.8
# Make xTCRP builds more reliable and DSM hardware and disk status easier to inspect

# 2026.10.29 v1.4.5.9
# Route DSM selection through the reviewed target resolver

# 2026.10.29 v1.4.6.0
# Fix menu startup target BMI2 checks and kernel 5 policy

# 2026.10.30 v1.4.6.1
# Improve md0 reporting and expansion and review disk mappings

# 2026.11.01 v1.4.6.2
# Restore older CPU boot compatibility and improve system partition and disk mapping guidance

# 2026.11.01 v1.4.6.3
# Add advisory Nehalem checks for completed loader initrds and show the per-build result at the end of the build log

# 2026.11.03 v1.4.6.4
# Normalize incomplete saved IP settings and restore DHCP gateway routing

# 2026.11.05 v1.4.7.0
# Test all modules PML detour for BMI2 limited CPUs with verified kernel and module assets


# 2026.11.07 v1.4.7.1
# Raise the minimum Alpine OpenSSH package version

# 2026.11.17 v1.4.7.2
# Improve Alpine OpenSSH security and include offline WiFi scanning tools

# 2026.11.21 v1.4.7.3
# Add junior WiFi setup Intel Mac USB support and Gen8 compatibility guidance

# 2026.12.08 v1.4.7.4
# Improve NVMe system guidance and legacy hardware compatibility

# 2026.12.12 v1.4.7.5
# Improve NVMe system startup recovery NIC ordering and WiFi tool availability

# 2026.12.14 v1.4.7.6
# Add WiFi loader and Friend network support

# 2026.12.18 v1.4.7.7
# Improve WiFi compatibility and require a wired network device

# 2026.12.22 v1.4.7.8
# Improve network status, console startup and loader reliability

# 2026.12.30 v1.4.7.9
# Add pool based disk initialization with synchronized RAID selection and guarded automatic
# deactivation
EOF
}

function showhelp() {
    cat <<EOF
$(basename ${0})

----------------------------------------------------------------------------------------
Usage: ${0} <Synology Model Name> <Options>

Options: update, postupdate, noconfig, noclean, manual, realmac, userdts

- update : Option to handle updates to the m shell.

- postupdate : Option to patch the restore loop after applying DSM 7.1.0-42661 after Update 2, no additional build required.

- noconfig: SKIP automatic detection change processing such as SN/Mac/Vid/Pid/SataPortMap of user_config.json file.

- noclean: SKIP the 💊   RedPill LKM/LOAD directory without clearing it with the Clean command. 
           However, delete the Cache directory and loader.img.

- manual: Options for manual extension processing and manual dtc processing in build action (skipping extension auto detection).

- realmac : Option to use the NIC's real mac address instead of creating a virtual one.

- userdts : Option to use the user-defined platform.dts file instead of auto-discovery mapping with dtcpatch.


Please type Synology Model Name after ./$(basename ${0})

- for friend mode

./$(basename ${0}) DS918+-7.2.1-69057
./$(basename ${0}) DS3617xs-7.2.1-69057
./$(basename ${0}) DS3622xs+-7.2.1-69057
./$(basename ${0}) DVA3221-7.2.1-69057
./$(basename ${0}) DS920+-7.2.1-69057
./$(basename ${0}) DS1621+-7.2.1-69057
./$(basename ${0}) DS2422+-7.2.1-69057
./$(basename ${0}) DVA1622-7.2.1-69057
./$(basename ${0}) DS1520+-7.2.1-69057
./$(basename ${0}) FS2500-7.2.1-69057
./$(basename ${0}) DS1621xs+-7.2.1-69057
./$(basename ${0}) RS4021xs+-7.2.1-69057 
./$(basename ${0}) DVA3219-7.2.1-69057
./$(basename ${0}) RS3618xs-7.2.1-69057
./$(basename ${0}) DS1019+-7.2.1-69057
./$(basename ${0}) DS923+-7.2.1-69057
./$(basename ${0}) DS723+-7.2.1-69057
./$(basename ${0}) SA6400-7.2.1-69057
./$(basename ${0}) DS720+-7.2.1-69057
./$(basename ${0}) RS1221+-7.2.1-69057
./$(basename ${0}) RS2423+-7.2.1-69057
./$(basename ${0}) RS1619xs+-7.2.1-69057
./$(basename ${0}) RS3621xs+-7.2.1-69057
./$(basename ${0}) SA6400-7.2.1-69057
./$(basename ${0}) DS916+-7.2.1-69057
./$(basename ${0}) DS1821+-7.2.1-69057
./$(basename ${0}) DS1819+-7.2.1-69057
./$(basename ${0}) DS1823xs+-7.2.1-69057
./$(basename ${0}) DS620slim+-7.2.1-69057

ex) Except for postupdate and userdts that must be used alone, the rest of the options can be used in combination. 

- When you want to build the loader while maintaining the already set SN/Mac/Vid/Pid/SataPortMap
./my DS3622xs+H noconfig

- When you want to build the loader while maintaining the already set SN/Mac/Vid/Pid/SataPortMap and without deleting the downloaded DSM pat file.
./my DS3622xs+H noconfig noclean

- When you want to build the loader while using the real MAC address of the NIC, with extended auto-detection disabled
./my DS3622xs+H realmac manual

EOF

}

#################################################################################
# Verbose Mode Control for RedPill Bootloader Build
# Usage: source verbose_control.sh
#################################################################################

# Global Verbose Flag
VERBOSE_MODE="OFF"
VERBOSE_FLAG=""

#################################################################################
# Progress Bar Display
#################################################################################
show_progress_bar() {
    local current=$1
    local total=$2
    local step_name="$3"

    local width=24
    local percentage=$((current * 100 / total))
    local filled=$((width * current / total))

    # /dev/tty only exists when a controlling terminal is attached -
    # unconditionally writing there breaks headless callers (a build
    # driven over su -c with no tty, like MSHELL Manager's automated
    # rebuild) with "No such device or address" on every single write.
    # Falls back to stdout, which every caller already expects to be
    # capturable (e.g. tee'd to a log file).
    local out=/dev/tty
    # [ -w /dev/tty ] only checks the permission bit, not whether an
    # open() would actually succeed - confirmed it still reports true
    # with no controlling terminal attached, while the open itself
    # fails. Doing the real probe instead; 2>/dev/null has to come
    # before the failing redirect or bash reports the open failure via
    # the original stderr before the suppression is even applied.
    : 2>/dev/null > /dev/tty || out=/dev/stdout

    printf "[" > "$out"
    printf "%${filled}s" | tr ' ' '=' > "$out"
    printf "%$((width - filled))s" | tr ' ' '-' > "$out"
    printf "] %d%% (%d/%d) [%s]\n" "$percentage" "$current" "$total" "$step_name" > "$out"
}

#################################################################################
# Logging Functions
#################################################################################
log_build_step() {
    local step_name="$1"
    local step_num="${2:-}"
    local total_steps="${3:-}"
            
    if [ "$VERBOSE_MODE" = "OFF" ]; then
        if [ -n "$step_num" ] && [ -n "$total_steps" ]; then
            show_progress_bar "$step_num" "$total_steps" "$step_name"
        fi
    else
        echo "[$(date '+%H:%M:%S')] ✓ $step_name"    
    fi
}

log_error() {
    # Error is ALWAYS shown
    echo -e "\033[1;31m[ERROR] $(date '+%H:%M:%S'): $1\033[0m"
}

log_warning() {
    # Warning is ALWAYS shown
    echo -e "\033[1;33m[WARNING] $(date '+%H:%M:%S'): $1\033[0m"
}

log_success() {
    # Success is ALWAYS shown
    echo -e "\033[1;32m[SUCCESS] $(date '+%H:%M:%S'): $1\033[0m"
}

log_backup_step() {
    # Backup process is ALWAYS shown
    echo -e "\033[1;36m[BACKUP] $(date '+%H:%M:%S'): $1\033[0m"
}

#################################################################################
# DHCP 임대갱신 억제 (TinyCore 로더 세션 한정)
#################################################################################
# TinyCore 부팅 시 tc-config 가 띄운 udhcpc 데몬은 T1/T2 타이머로 주기적인
# renew/rebind 를 계속 보낸다. 로더 세션에서는 이미 IP 를 확보한 상태이므로
# 갱신 트래픽이 불필요할 뿐 아니라, 서버가 renew 응답으로 다른 IP 를 주면
# 긴 빌드/다운로드 도중 IP 가 바뀌어 세션이 끊길 수 있다.
#
# 이 함수는 상주 udhcpc 데몬만 종료하여 갱신을 멈춘다. busybox udhcpc 는
# -R 없이 SIGTERM 으로 종료되면 RELEASE 를 보내지 않고 인터페이스 설정도
# 해제하지 않으므로, 현재 잡힌 IP/route/resolv.conf 는 그대로 유지된다.
# 만약의 flush 에 대비해 기본 게이트웨이는 종료 후 재확정한다.
# (서버측 임대가 만료돼도 재획득하지 않는 것이 "억제"의 의도 — 짧은 세션 전제)
function dhcp_freeze() {
    local pids dev ip4 gw

    pids=$(pidof udhcpc 2>/dev/null)
    if [ -z "${pids}" ]; then
        echo "${MSGZZ69:-DHCP freeze: no resident udhcpc daemon - suppression not needed}"
        return 0
    fi

    gw=$(route -n 2>/dev/null | awk '$1=="0.0.0.0" && $2!="0.0.0.0"{print $2; exit}')
    for dev in $(ls /sys/class/net 2>/dev/null | grep -E '^(eth|en)'); do
        ip4=$(/sbin/ifconfig "${dev}" 2>/dev/null | awk '/inet /{print $2}' | cut -d: -f2)
        [ -n "${ip4}" ] && printf "${MSGZZ70:-DHCP freeze: %s IP %s pinned (renew stopped)}\n" "${dev}" "${ip4}"
    done

    # SIGTERM (-R 미지정) → RELEASE/deconfig 없이 데몬만 종료
    kill ${pids} 2>/dev/null
    sleep 1
    pids=$(pidof udhcpc 2>/dev/null)
    [ -n "${pids}" ] && kill -9 ${pids} 2>/dev/null

    # 기본 경로 유실 대비 재확정
    if [ -n "${gw}" ] && ! route -n 2>/dev/null | awk '$1=="0.0.0.0"{f=1} END{exit !f}'; then
        ip route add default via "${gw}" 2>/dev/null
    fi
    echo "${MSGZZ71:-DHCP freeze: udhcpc stopped - lease renewal suppressed}"
}

#################################################################################
# Build with Progress Bar
#################################################################################
show_nehalem_build_result() {
    local report="${1:-}" attempt="${2:-}" log="${3:-/home/tc/zlastbuild.log}" summary_tool="${4:-/home/tc/tools/nehalem-report-summary.sh}" summary
    summary=$("$summary_tool" "$report" "$attempt" 2>/dev/null) || summary='Nehalem compatibility: UNTESTED — summary unavailable'
    if [ -n "$report" ] && [ -s "$report" ] && [[ "$summary" == *"; report=$report" ]]; then
        # Print the validated report once, after all build and backup progress.
        { echo "Nehalem compatibility report:"; cat "$report"; } | tee -a "$log"
    else
        # A missing/invalid report still needs a visible UNTESTED/NOT RUN result.
        printf '%s\n' "$summary" | tee -a "$log"
    fi
}

make_with_progress() {
    local ldr_mode="${1}"
    local prevent_param="${2}"
    local build_cmd=""
    local package_rc=0
    local nehalem_dir nehalem_attempt
    nehalem_dir=$(mktemp -d /tmp/mshell-nehalem-build.XXXXXXXX 2>/dev/null) || nehalem_dir=""
    nehalem_attempt="$(basename "${nehalem_dir:-none}")"
    export MSHELL_NEHALEM_ATTEMPT="$nehalem_attempt"
    export MSHELL_NEHALEM_REPORT="${nehalem_dir:+${nehalem_dir}/report.json}"

    checkUserConfig 
    if [ $? -ne 0 ]; then
        dialog --backtitle "`backtitle`" --title "Error loader building" 0 0 #--textbox "${LOG_FILE}" 0 0      
        echo 'Nehalem compatibility: NOT RUN — loader build failed before compatibility check' | tee /home/tc/zlastbuild.log
        return 1  
    fi
    
    usbidentify
    clear

    getip
    dhcp_freeze
    setSuggest $MODEL
    if [ "${R8168_YN}" = "Y" ] && echo "${kver5explatforms}" | grep -qw "${platform}"; then
      DMPM="DDSML+EUDEV"
    fi
    writeConfigKey "general" "devmod" "${DMPM}"

    if [ "${prevent_param}" = "OFF" ]; then
        build_cmd="my ${MODEL}-${BUILD} noconfig ${ldr_mode}"
    else
        build_cmd="my ${MODEL}-${BUILD} noconfig ${ldr_mode} prevent_param"
    fi

    set -o pipefail  
    if [ "$VERBOSE_MODE" = "OFF" ]; then
        echo "Building bootloader..."
        eval "$build_cmd" 2>&1 | tee /home/tc/zlastbuild.log > /dev/null
        exit_code=${PIPESTATUS[0]}
        #echo "$output" | grep -E "(Preparing build environment|Handling DSM pat files|Collecting extensions|Creating bootloader image|Finalizing build)"                
    else
        eval "$build_cmd" 2>&1 | tee /home/tc/zlastbuild.log
        exit_code=${PIPESTATUS[0]}
    fi
    set +o pipefail    

    # Always show exit code
    if [ $exit_code -eq 0 ]; then
        # my() runs on the left side of the tee pipeline, so it cannot update
        # this parent shell's baseline. A successful non-block build has also
        # completed rploader backup; record its resulting configuration hash
        # here so restart() does not repeat that same backup.
        if [ "${BUS}" != "block" ]; then
            refresh_userconfig_hash
            log_backup_step "Build backup complete; configuration baseline refreshed"
        fi
        log_success "Build completed successfully (Exit Code: $exit_code)"

        if  [ -f /home/tc/custom-module/redpill.ko ]; then
            sudo rm -rf /home/tc/custom-module/redpill.ko
        fi
        if [ "${MSHELL_DOCKER_BUILDER:-0}" = "1" ]; then
            package_docker_build_after_backup "${exit_code}"
            package_rc=$?
            if [ "${package_rc}" -ne 0 ]; then
                log_error "Remote package failed with exit code: ${package_rc}"
                show_nehalem_build_result "$MSHELL_NEHALEM_REPORT" "$nehalem_attempt"
                rm -f /home/tc/buildstatus
                return "${package_rc}"
            fi
        fi
st "finishloader" "Finished building" "Finished building the loader"  
log_build_step "Finished building" 12 12
        if [ "${MSHELL_DOCKER_BUILDER:-0}" = "1" ]; then
            rm -f /home/tc/buildstatus
            echo "Remote loader package is ready in /out. Builder menu is now closed."
            show_nehalem_build_result "$MSHELL_NEHALEM_REPORT" "$nehalem_attempt"
            exit 0
        fi
    else
        log_error "Build failed with exit code: $exit_code"
        show_backup_error_info
    fi

    show_nehalem_build_result "$MSHELL_NEHALEM_REPORT" "$nehalem_attempt"
    
    echo "press any key to continue..."
    read answer

    rm -f /home/tc/buildstatus  
        
    return $exit_code
}

#################################################################################
# Show Error Information
#################################################################################
show_backup_error_info() {
    echo -e "\n\033[1;31m╔════════════════════════════════════════════╗\033[0m"
    echo -e "\033[1;31m║         BUILD ERROR INFORMATION            ║\033[0m"
    echo -e "\033[1;31m╚════════════════════════════════════════════╝\033[0m"

    if [ -f /home/tc/zlastbuild.log ]; then
        echo -e "\n\033[1;33mError-relevant lines from build log:\033[0m"
        grep -inE 'fail|error|\[!\]|no space|cannot allocate|killed' /home/tc/zlastbuild.log | tail -20 | sed 's/^/  /'

        echo -e "\n\033[1;33mLast 10 lines of build log:\033[0m"
        tail -10 /home/tc/zlastbuild.log | sed 's/^/  /'

        if grep -q '\[curl-diag\]' /home/tc/zlastbuild.log 2>/dev/null; then
            echo -e "\n\033[1;33mDownload diagnostics (curl):\033[0m"
            grep '\[curl-diag\]' /home/tc/zlastbuild.log | tail -5 | sed 's/^/  /'
        fi
    fi

    if [ -s /tmp/strerr.log ]; then
        echo -e "\n\033[1;33mcpio/ramdisk repack error detail (/tmp/strerr.log):\033[0m"
        sed 's/^/  /' /tmp/strerr.log
    fi

    # 빌드 실패 원인이 "알파인 메모리/램디스크 부족"인지 매 실패마다 육안으로
    # 바로 판단할 수 있도록, VERBOSE 설정과 무관하게(로그 함수들의 ALWAYS shown
    # 원칙과 동일하게) 실패 시점의 메모리/tmpfs/스왑/OOM-killer 상태를 캡처한다.
    echo -e "\n\033[1;33mMemory/Ramdisk diagnostics (at failure time):\033[0m"
    local mem_line swap_line rootfs_line oom_lines rootfs_pct swap_total_kb swap_used_kb swap_pct

    mem_line=$(free -h 2>/dev/null | awk '/^Mem:/{printf "total=%s used=%s free=%s available=%s", $2,$3,$4,$7}')
    swap_line=$(free -h 2>/dev/null | awk '/^Swap:/{printf "total=%s used=%s free=%s", $2,$3,$4}')
    rootfs_line=$(df -h / 2>/dev/null | awk 'NR==2{printf "size=%s used=%s avail=%s use%%=%s", $2,$3,$4,$5}')
    oom_lines=$(sudo dmesg 2>/dev/null | grep -iE "killed process|out of memory" | tail -5)

    echo "  RAM:        ${mem_line}"
    echo "  Swap:       ${swap_line}"
    echo "  Ramdisk(/): ${rootfs_line}"
    if [ -n "${oom_lines}" ]; then
        echo -e "  OOM-killer: \033[1;31m발생함\033[0m"
        echo "${oom_lines}" | sed 's/^/    /'
    else
        echo -e "  OOM-killer: \033[1;32m발생 안 함\033[0m"
    fi

    rootfs_pct=$(df -h / 2>/dev/null | awk 'NR==2{print $5}' | tr -d '%')
    swap_total_kb=$(free 2>/dev/null | awk '/^Swap:/{print $2}')
    swap_used_kb=$(free 2>/dev/null | awk '/^Swap:/{print $3}')
    if [ "${swap_total_kb:-0}" -gt 0 ] 2>/dev/null; then
        swap_pct=$(( swap_used_kb * 100 / swap_total_kb ))
    else
        swap_pct=0
    fi

    echo -e "\n\033[1;33m[진단 요약]\033[0m tmpfs 사용률 ${rootfs_pct:-?}%, 스왑 사용률 ${swap_pct}%, OOM-killer: $([ -n "${oom_lines}" ] && echo '발생' || echo '없음')"

    echo -e "\n\033[1;33mBackup status:\033[0m"
    echo "  Checking for corrupted files..."
    ls -lh /mnt/${tcrppart}/*.pat 2>/dev/null | tail -5
}

#################################################################################
# Toggle Verbose Mode Menu
#################################################################################
toggle_verbose_menu() {
    local TMP_PATH="${TMP_PATH:-.}"

    eval "MSG89=\"\${MSG${tz}89}\""
    eval "MSG90=\"\${MSG${tz}90}\""
    eval "MSG91=\"\${MSG${tz}91}\""
    eval "MSG92=\"\${MSG${tz}92}\""
    eval "MSG93=\"\${MSG${tz}93}\""
    eval "MSG94=\"\${MSG${tz}94}\""
    eval "MSG95=\"\${MSG${tz}95}\""
    eval "MSG96=\"\${MSG${tz}96}\""
    eval "MSG97=\"\${MSG${tz}97}\""
    eval "MSG98=\"\${MSG${tz}98}\""
    eval "MSG99=\"\${MSG${tz}99}\""
    eval "MSG100=\"\${MSG${tz}100}\""
    eval "MSG101=\"\${MSG${tz}101}\""
    eval "MSG102=\"\${MSG${tz}102}\""
    eval "MSG103=\"\${MSG${tz}103}\""
    eval "MSG104=\"\${MSG${tz}104}\""
    eval "MSG106=\"\${MSG${tz}106}\""
    eval "MSG107=\"\${MSG${tz}107}\""

    while true; do
        local modeval
        if [ "$VERBOSE_MODE" = "ON" ]; then
            modeval="\Z2[ON]\Zn"
        else
            modeval="\Z1[OFF]\Zn"
        fi

        local desc
        if [ "$VERBOSE_MODE" = "ON" ]; then
            desc="\Z2${MSG95}\Zn\n  - ${MSG96}\n  - ${MSG97}\n  - ${MSG98}\n  - ${MSG99}"
        else
            desc="\Z2${MSG100}\Zn\n  - ${MSG101}\n  - ${MSG102}\n  - ${MSG103}\n  - ${MSG104}"
        fi

        # 높이/폭은 명시값 사용 - 0(자동)으로 두면 설명문 줄수만큼 상자가
        # 커져 24행 콘솔(시리얼/tty)에서 화면을 넘겨 dialog 가 255 로 실패하고,
        # 그러면 아래 [ $? -ne 0 ] 에 걸려 하위메뉴가 열리자마자 닫힌 것처럼
        # 보인다(152 실기 확인). 설명 5줄 + 항목 3줄 기준으로 18행이면 충분.
        dialog --clear --backtitle "`backtitle`" --colors --title "${MSG89}" \
            --menu "${MSG90} ${modeval}\n\n${MSG94}\n${desc}" 18 72 3 \
            "1" "${MSG91}" \
            "2" "${MSG92}" \
            "3" "${MSG93}" \
            2>"${TMP_PATH}/respv"

        [ $? -ne 0 ] && { clear; return 0; }
        local choice; choice=$(<"${TMP_PATH}/respv")

        case "$choice" in
            1)
                VERBOSE_MODE="ON"
                VERBOSE_FLAG="-v"
                dialog --colors --infobox "\Z2${MSG106}\Zn" 3 40
                sleep 1
                ;;
            2)
                VERBOSE_MODE="OFF"
                VERBOSE_FLAG=""
                dialog --colors --infobox "\Z2${MSG107}\Zn" 3 40
                sleep 1
                ;;
            3)
                clear
                return 0
                ;;
        esac
    done
}

function msgalert() {
    echo -e "\033[1;31m$1\033[0m"
}
function msgwarning() {
    echo -e "\033[1;33m$1\033[0m"
}
function msgnormal() {
    echo -e "\033[1;32m$1\033[0m"
} 
function msgalerttty() {
    printf "\033[1;31m%b\033[0m" "${1//\\n/\\r\\n}" > /dev/tty
}
function msgwarningtty() {
    printf "\033[1;33m%b\033[0m" "${1//\\n/\\r\\n}" > /dev/tty
}
function msgnormaltty() {
    printf "\033[1;32m%b\033[0m" "${1//\\n/\\r\\n}" > /dev/tty
} 

#################################################################################
# Backup with Always-Visible Progress
#################################################################################
function backup_loader() {
    local backup_steps=5
    
    log_backup_step "Starting backup process..."
    
    for i in $(seq 1 $backup_steps); do
        log_backup_step "Backing up config ($i/$backup_steps)"
        # Actual backup command here
        sleep 1
        show_progress_bar "$i" "$backup_steps" "Backup in progress..."
    done
    
    log_backup_step "Backup completed successfully"
}

#################################################################################
# Get Current Verbose Status
#################################################################################
get_verbose_status() {
    echo "$VERBOSE_MODE"
}

function getloaderdisk() {

    loaderdisk=""
    loaderdisk_raw=""

    # Docker's Alpine builder receives an explicitly mapped loop disk from
    # its host. Never fall back to lsblk's host-visible physical disks here:
    # doing so can select a SATA device that is not actually mapped into the
    # container. Keep loaderdisk as a partition prefix so existing callers
    # naturally address loopNp1..loopNp4.
    if [ "${MSHELL_DOCKER_BUILDER:-0}" = "1" ]; then
        local docker_loop="${MSHELL_LOOP_DEVICE:-}"
        docker_loop="${docker_loop#/dev/}"
        if [[ ! "${docker_loop}" =~ ^loop[0-9]+$ ]]; then
            echo "[ERROR] Docker builder requires MSHELL_LOOP_DEVICE=loopN." >&2
            return 1
        fi
        local part
        for part in 1 2 3 4; do
            if [ ! -b "/dev/${docker_loop}p${part}" ]; then
                echo "[ERROR] Required mapped loader partition /dev/${docker_loop}p${part} is unavailable." >&2
                return 1
            fi
        done
        loaderdisk_raw="${docker_loop}"
        loaderdisk="${docker_loop}"
        echo "LOADER DISK: ${loaderdisk_raw} (Docker loop image)" >&2
        return 0
    fi

    # Get the loader disk using the UUID "6234-C863"
    loaderdisk=$(sudo /sbin/blkid | grep "6234-C863" | cut -d ':' -f1 | sed 's/p\?3//g' | awk -F/ '{print $NF}' | head -n 1)

    # Get the loader disk using the UUID "6234-C863" ( injected bootloader )
    if [[ $BIOS_CNT -eq 1 ]] && [ "$FRKRNL" = "YES" ]; then
        [ -z "$loaderdisk" ] && loaderdisk=$(sudo /sbin/blkid | grep "8765-4321" | cut -d ':' -f1 | sed 's/p\?7//g' | awk -F/ '{print $NF}' | head -n 1)
    fi
    
    # If the UUID "6234-C863" is not found, extract the disk name
    if [ -z "$loaderdisk" ]; then
        # Iterate through available disks to find a valid disk name
        while read -r edisk; do
            loaderdisk=$(echo ${edisk} | cut -c 1-12 | awk -F\/ '{print $3}')
            # Break the loop if a valid disk name is found
            [ -n "$loaderdisk" ] && break
        done < <(lsblk -ndo NAME | grep -v '^loop' | grep -v '^zram' | sed 's/^/\/dev\//')
    fi

    loaderdisk_raw="${loaderdisk}"

    # Output the loader disk. Must go to stderr, not stdout: sngen.sh/
    # macgen.sh source functions.sh at the top and are themselves invoked
    # via backticks (e.g. SERIAL=`./sngen.sh ...`), so anything this
    # function writes to stdout ends up prepended to the captured SN/MAC
    # value. mshellSymlinkUserConfig()'s self-invoke at the end of the
    # sourced file calls getloaderdisk() whenever ${loaderdisk} isn't
    # already set in that fresh subshell, which is exactly the case in
    # sngen.sh/macgen.sh - confirmed on real hardware as a corrupted
    # sn value: "LOADER DISK: sda\n<the real generated serial>".
    echo "LOADER DISK: $loaderdisk" >&2
}

function ensure_loader_partition_mounted() {
    local part="$1"
    local dev mount_point lock_file

    [ -z "${loaderdisk:-}" ] && getloaderdisk >/dev/null 2>&1
    [ -z "${loaderdisk:-}" ] && return 1
    dev="/dev/${loaderdisk}${part}"
    mount_point="/mnt/${loaderdisk}${part}"
    lock_file="/run/mshell-loader-p${part}.lock"
    # The manual P3 recovery tool uses this same lock while draining mounts.
    [ "${part}" = "3" ] && lock_file=/run/mshell-p3-recovery.lock

    # SX starts Monitor and Menu concurrently. Serialize the check and mount,
    # then re-check *inside* the lock; an outside mountpoint test can race.
    # Use a subshell so the descriptor is always closed on every return path.
    (
    sudo touch "${lock_file}" && sudo chmod 0666 "${lock_file}" || exit 1
    exec 9>>"${lock_file}" || exit 1
    flock -x -w 30 9 || {
        echo "[ERROR] Timed out waiting for ${mount_point} mount lock." >&2
        exit 1
    }

    sudo mkdir -p "${mount_point}"

    if mountpoint -q "${mount_point}"; then
        # Alpine's media automounter can mount a VFAT loader partition as ro
        # before MSHELL reaches it.  Existing-mount detection alone then
        # falsely reports success while every user_config/persistence write
        # fails.  This helper is used by write paths, so restore rw first.
        if findmnt -no OPTIONS --target "${mount_point}" 2>/dev/null | tr ',' '\n' | grep -qx 'ro'; then
            sudo mount -o remount,rw "${mount_point}" || return 1
        fi
        _sync_tcrp_alias "${part}" "${mount_point}" || return 1
        return 0
    fi

    sudo mount "${dev}" || return 1

    if mountpoint -q "${mount_point}"; then
        if findmnt -no OPTIONS --target "${mount_point}" 2>/dev/null | tr ',' '\n' | grep -qx 'ro'; then
            sudo mount -o remount,rw "${mount_point}" || return 1
        fi
        _sync_tcrp_alias "${part}" "${mount_point}" || return 1
        return 0
    fi

    return 1
    )
}

# FRIEND(tcrpfriend) 는 자체 buildroot 커널이 부팅 과정을 전부 제어해서
# 파티션3을 처음부터 고정 경로 /mnt/tcrp 로 마운트한다. Alpine 은
# rebuildfstab(TinyCore 원본을 그대로 이식한 범용 스크립트, 로더 파티션
# 개념을 모름)이 시스템의 모든 블록 디바이스를 실제 장치명 기준으로
# /mnt/<장치명> 에 매핑하므로, 디스크 열거 순서가 바뀌면(sda -> sdb 등)
# 로더 파티션의 실제 마운트 경로도 함께 바뀐다. rebuildfstab 자체는
# 업스트림 이식 코드라 손대지 않고, 대신 이 함수가 파티션3에 한해
# /mnt/tcrp 를 실제 마운트포인트를 가리키는 심볼릭 링크로 유지해서
# 상위 코드(예: mshellSymlinkUserConfig())가 디스크명과 무관한 안정된
# 경로 하나만 참조하면 되게 한다. target 이 최신 마운트포인트와 다르면
# (디스크명이 바뀐 경우) 재연결한다.
function _sync_tcrp_alias() {
    local part="$1"
    local mount_point="$2"

    [ "${part}" = "3" ] || return 0

    if [ -L /mnt/tcrp ]; then
        [ "$(readlink /mnt/tcrp)" = "${mount_point}" ] && return 0
        sudo rm -f /mnt/tcrp
    elif [ -e /mnt/tcrp ]; then
        # 심볼릭 링크가 아닌 다른 무언가가 이미 있으면 건드리지 않는다.
        return 0
    fi

    # When /mnt/tcrp already points to a mount directory, plain `ln -s`
    # follows that link and attempts to create <mount_point>/<basename>.
    # Loader partition 3 is FAT/VFAT and cannot contain symlinks, so use
    # -n to replace the alias itself rather than dereferencing it.
    sudo ln -sfn "${mount_point}" /mnt/tcrp || return 1
    [ "$(readlink /mnt/tcrp)" = "${mount_point}" ] || return 1
}

function get_alpine_os_device() {
    sudo /sbin/blkid -L alpine 2>/dev/null
}

function ensure_alpine_partition_mounted() {

    local dev
    dev=$(get_alpine_os_device)
    [ -z "${dev}" ] && return 1

    local mount_point="/mnt/alpine"
    sudo mkdir -p "${mount_point}"

    if mountpoint -q "${mount_point}"; then
        return 0
    fi

    sudo mount "${dev}" "${mount_point}"

    mountpoint -q "${mount_point}"
}

function ensure_loader_partitions_mounted() {
    ensure_loader_partition_mounted 1
    ensure_loader_partition_mounted 2
    ensure_loader_partition_mounted 3
}

# ==============================================================================          
# Color Function                                                                          
# ==============================================================================          
function cecho () {                                                                                
#    if [ -n "$3" ]                                                                                                            
#    then                                                                                  
#        case "$3" in                                                                                 
#            black  | bk) bgcolor="40";;                                                              
#            red    |  r) bgcolor="41";;                                                              
#            green  |  g) bgcolor="42";;                                                                 
#            yellow |  y) bgcolor="43";;                                             
#            blue   |  b) bgcolor="44";;                                             
#            purple |  p) bgcolor="45";;                                                   
#            cyan   |  c) bgcolor="46";;                                             
#            gray   | gr) bgcolor="47";;                                             
#        esac                                                                        
#    else                                                                            
        bgcolor="0"                                                                 
#    fi                                                                              
    code="\033["                                                                    
    case "$1" in                                                                    
        black  | bk) color="${code}${bgcolor};30m";;                                
        red    |  r) color="${code}${bgcolor};31m";;                                
        green  |  g) color="${code}${bgcolor};32m";;                                
        yellow |  y) color="${code}${bgcolor};33m";;                                
        blue   |  b) color="${code}${bgcolor};34m";;                                
        purple |  p) color="${code}${bgcolor};35m";;                                
        cyan   |  c) color="${code}${bgcolor};36m";;                                
        gray   | gr) color="${code}${bgcolor};37m";;                                
    esac                                                                            
                                                                                                                                                                    
    text="$color$2${code}0m"                                                                                                                                        
    echo -e "$text"                                                                                                                                                 
}   

function zeropadingver() {
  ZPADKVER=$(printf "%01d%03d%03d\n" $(echo "$1" | tr '.' ' '))
}

# Keep resolver loading lazy: recovery/menu bootstrap must work with a partial update.
function mshellLoadDsmResolver() {
    local root="${MSHELL_SCRIPT_ROOT:-/home/tc}"
    [ -r "$root/tools/dsm-resolver-bridge.sh" ] || {
        echo "DSM resolver missing. Update the complete MSHELL bundle before building." >&2
        return 3
    }
    . "$root/tools/dsm-resolver-bridge.sh"
}

function getvarsmshell()
{
    local identity input="${1:-}" model release
    MODEL=""; KVER=""; ORIGIN_PLATFORM=""; TARGET_REVISION=""; TARGET_VERSION=""
    TARGET_PLATFORM=""; SYNOMODEL=""; ZPADKVER=""
    model="${input%%-*}"; release="${input#*-}"
    mshellLoadDsmResolver || return $?
    identity=$(mshellDsmResolve identity "$model" "$release") || {
        printf '%s\n' "$identity" | jq -r '.reasons[]?.code' >&2
        return 4
    }
    MODEL="$model"
    TARGET_REVISION=$(printf '%s' "$identity" | jq -r '.target.tuple[3]')
    TARGET_VERSION=$(printf '%s' "$identity" | jq -r '.target.legacy_version')
    ORIGIN_PLATFORM=$(printf '%s' "$identity" | jq -r '.target.platform')
    KVER=$(printf '%s' "$identity" | jq -r '.target.kernel')
    TARGET_PLATFORM=$(echo "$MODEL" | sed 's/DS/ds/;s/RS/rs/;s/+/p/;s/DVA/dva/;s/FS/fs/;s/SA/sa/')
    SYNOMODEL="${TARGET_PLATFORM}_${TARGET_REVISION}"
    zeropadingver "$KVER"

    case ${MODEL} in
    DS224+)
        permanent="WBR"
        serialstart="2350"
        suffix="alpha"
        ;;
    DS423+)
        permanent="VKR"
        serialstart="22A0"
        suffix="alpha"
        ;;
    DS718+)
        permanent="PEN"
        serialstart="1930"
        suffix="numeric"
        ;;
    DS720+)
        permanent="QWR"
        serialstart="2010 2110"
        suffix="alpha"
        ;;
    DS918+)
        permanent="PDN"
        serialstart="1910"
        suffix="numeric"
        ;;
    DS920+)
        permanent="SBR"
        serialstart="2030 2040 20C0 2150"
        suffix="alpha"
        ;;
    DS923+)
        permanent="TQR"
        serialstart="2270"
        suffix="alpha"
        ;;
    DS925+)
        permanent="YHR"
        serialstart="2520"
        suffix="alpha"
        ;;
    DS1019+)
        permanent="QXR"
        serialstart="1850 1880"
        suffix="numeric"
        ;;
    DS1520+)
        permanent="RYR"
        serialstart="2060"
        suffix="alpha"
        ;;
    DS1522+)
        permanent="TRR"
        serialstart="2270"
        suffix="alpha"
        ;;
    DS1621+)
        permanent="S7R"
        serialstart="2080"
        suffix="alpha"
        ;;
    DS1621xs+)
        permanent="RVR"
        serialstart="2070"
        suffix="alpha"
        ;;
    DS1819+)
        permanent="R5R"
        serialstart="1890"
        suffix="alpha"
        ;;
    DS1821+)
        permanent="SKR"
        serialstart="2110"
        suffix="alpha"
        ;;
    DS1823xs+)
        permanent="V5R"
        serialstart="2280"
        suffix="alpha"
        ;;
    DS2419+)
        permanent="QZA"
        serialstart="1880"
        suffix="alpha"
        ;;
    DS2422+)
        permanent="SLR"
        serialstart="2140 2180"
        suffix="alpha"
        ;;
    DS3615xs)
        permanent="LWN"    
        serialstart="1130 1230 1330 1430"
        suffix="numeric"
      ;;        
    DS3617xs)
        permanent="ODN"
        serialstart="1130 1230 1330 1430"
        suffix="numeric"
        ;;
    DS3622xs+)
        permanent="SQR"
        serialstart="2150"
        suffix="alpha"
        ;;
    DVA1622)
        permanent="UBR"
        serialstart="2030 2040 20C0 2150"
        suffix="alpha"
        ;;
    DVA3219)
        permanent="RFR"
        serialstart="1930 1940"
        suffix="alpha"
        ;;
    DVA3221)
        permanent="SJR"
        serialstart="2030 2040 20C0 2150"
        suffix="alpha"
        ;;
    FS2500)
        permanent="PSN"
        serialstart="1960"
        suffix="numeric"
        ;;
    FS6400)
        permanent="XXX"
        serialstart="0000"
        suffix="alpha"
        ;;
    HD6500)
        permanent="RUR"
        serialstart="20A0 21C0"
        suffix="alpha"
        ;;
    RS1221+)
        permanent="RWR"
        serialstart="20B0"
        suffix="alpha"
        ;;
    RS1619xs+)
        permanent="QPR"
        serialstart="1920"
        suffix="alpha"
        ;;
    RS2423RP+)
        permanent="V3R"
        serialstart="22B0"
        suffix="alpha"
        ;;
    RS3621xs+)
        permanent="SZR"
        serialstart="20A0"
        suffix="alpha"
        ;;
    RS4021xs+)
        permanent="T2R"
        serialstart="2160"
        suffix="alpha"
        ;;
    SA3200D)
        permanent="S4R"
        serialstart="19A0"
        suffix="alpha"
        ;;
    SA3400)
        permanent="RJR"
        serialstart="1970"
        suffix="alpha"
        ;;
    SA6400)
        permanent="W8R"
        serialstart="2350"
        suffix="alpha"
        ;;
    SA3410)
        permanent="UMR"
        serialstart="2270"
        suffix="alpha"
        ;;
    RS18016xs+)    
        permanent="N8N"
        serialstart="1660"
        suffix="alpha"
        ;;
    DS425+)
        permanent="YGR"
        serialstart="2550"
        suffix="alpha"
        ;;
    DS1525+)
        permanent="YJR"
        serialstart="2540"
        suffix="alpha"
        ;;
    DS1825+)
        permanent="WDR"
        serialstart="2540"
        suffix="alpha"
        ;;
    *)
        permanent="XXX"
        serialstart="0000"
        suffix="alpha"
        ;;
    esac


}

# Function READ_YN, cecho                                                                                        
# Made by FOXBI
# 2022.04.14                                                                                                                  
#                                                                                                                             
# ==============================================================================                                              
# Y or N Function                                                                                                             
# ==============================================================================                                              
function READ_YN () { # ${1}:question ${2}:default                                                                                         
    while true; do
        read -n1 -p "${1}" Y_N                                                                                                       
        case "$Y_N" in                                                                                                            
            [Yy]* ) Y_N="y"                                                                                                                
                 echo -e "\n"; break ;;                                                                                                      
            [Nn]* ) Y_N="n"                                                                                                                
                 echo -e "\n"; break ;;                                                                                                      
            *) echo -e "Please answer in Y / y or N / n.\n" ;;                                                                                                        
        esac                                                                                                                      
    done        
}                                                                                         

function st() {
echo -e "[$(date '+%T.%3N')]:-------------------------------------------------------------" >> /home/tc/buildstatus
echo -e "\e[35m$1\e[0m	\e[36m$2\e[0m	$3" >> /home/tc/buildstatus
}

function mountvol () {

  # RAID 어레이가 이미 활성화되었는지 확인
  if ! grep -q "active" /proc/mdstat 2>/dev/null; then
    echo -e "\e[32mInitializing RAID/LVM...\e[0m"
    sudo mdadm --assemble --scan
    sudo pvscan # PV(Physical Volume) scan
    sudo vgscan # VG(Volume Group) scan
    sudo vgchange -ay # VG Avtivate (--activationmode degraded Option Retry)
  fi

  lvm_volumes=()
  while IFS= read -r line; do
    path=$(echo "$line" | awk '{print $1}')
    size=$(echo "$line" | awk '{print $2}')
    # 볼륨 이름만 추출하여 사용자 친화적 표시
    vol_name="${path##*/}"
    lvm_volumes+=("$path" "$vol_name ($size)")
  done < <(sudo lvs -o lv_dm_path,lv_size 2>/dev/null | grep volume)
  
  if [ ${#lvm_volumes[@]} -eq 0 ]; then 
    echo "No Available Syno lvm Volume, press any key continue..."
    read -n 1 -s answer                       
    return 0   
  fi
  
  dialog --backtitle "`backtitle`" --colors \
    --menu "Choose a Volume to mount.\Zn" 0 0 $(dlgmenuheight $((${#lvm_volumes[@]}/2))) "${lvm_volumes[@]}" \
    2>${TMP_PATH}/resp
  [ $? -ne 0 ] && return
  resp=$(<${TMP_PATH}/resp)
  [ -z "${resp}" ] && return
  
  # 볼륨 이름 추출 (예: /dev/mapper/vg1000-lv → lv)
  vol_name="${resp##*-}"  # LV 이름만 추출
  mount_point="/mnt/${vol_name}"  # 마운트 경로 생성
  
  T=$(sudo blkid -o value -s TYPE "${resp}" 2>/dev/null)
  
  sudo mkdir -p "${mount_point}"
  if [ "$T" = "btrfs" ]; then
    sudo mount -t btrfs "${resp}" "${mount_point}" -o ro,degraded
  elif [ "$T" = "ext4" ]; then  
    sudo mount -t ext4 "${resp}" "${mount_point}"
  fi
  
  if mountpoint -q "${mount_point}"; then
    echo -e "\e[32mMount success: ${resp} -> ${mount_point}\e[0m, press any key to continue..."
  else
    echo "Mount failed! Check filesystem type."
  fi
  read -n 1 -s answer
  return 0
}

function open_md0() {
  # assemble and mount md0
  sudo rm -f "${TMP_PATH}/menuz"
  sudo mkdir -p "${TMP_PATH}/mdX"
  num=$(echo $DSMROOTS | wc -w)
  sudo mdadm -C /dev/md0 -e 0.9 -amd -R -l1 --force -n$num $DSMROOTS || return 1
  T="$(sudo blkid -o value -s TYPE /dev/md0 2>/dev/null)"
  if [ "$FRKRNL" = "NO" ] && [ "$T" = "ext4" ]; then
      sudo tune2fs -O ^quota /dev/md0
  fi    
  sudo mount -t "${T:-ext4}" /dev/md0 "${TMP_PATH}/mdX" || {
    sudo mdadm --stop /dev/md0
    return 1
  }
}

function close_md0() {
  sudo umount "${TMP_PATH}/mdX"
  sudo mdadm --stop /dev/md0
  sudo rm -rf "${TMP_PATH}/mdX"
}

###############################################################################
# Find and mount the DSM root filesystem
function findDSMRoot() {
  local DSMROOTS=""
  if [ "$FRKRNL" = "YES" ]; then
      [ -z "${DSMROOTS}" ] && DSMROOTS="$(sudo mdadm --detail --scan 2>/dev/null | grep -E "name=SynologyNAS:0|name=DiskStation:0|name=SynologyNVR:0|name=BeeStation:0" | awk '{print $2}' | uniq)"
      [ -z "${DSMROOTS}" ] && DSMROOTS="$(sudo lsblk -pno KNAME,PARTN,FSTYPE,FSVER,LABEL | grep -E "sd[a-z]{1,2}1" | grep -w "linux_raid_member" | grep "0.9" | awk '{print $1}')"
  else
      if [ "$(which mdadm)_" == "_" ]; then
          tce-load -iw mdadm 2>&1 >/dev/null
      fi    
      [ -z "${DSMROOTS}" ] && DSMROOTS="$(sudo fdisk -l | grep -E "sd[a-z]{1,2}1" | grep -E '16785407|4982527' | awk '{print $1}')"
  fi
  echo "${DSMROOTS}"
  return 0
}

###############################################################################
# Reset DSM system password
function changeDSMPassword() {
  DSMROOTS="$(findDSMRoot)"
  if [ -z "${DSMROOTS}" ]; then
    dialog --backtitle "$(backtitle)" --colors --aspect 50 \
      --title "Change DSM New Password" \
      --msgbox "No DSM system partition(md0) found!\nPlease insert all disks before continuing." 0 0
    return
  fi

  # assemble and mount md0
  open_md0

  [ $? -ne 0 ] && returnto "Assemble and mount md0 failed. Stop processing!!! " && return

  if [ -f "${TMP_PATH}/mdX/etc/shadow" ]; then
    while read -r L; do
      U=$(echo "${L}" | awk -F ':' '{if ($2 != "*" && $2 != "!!") print $1;}')
      [ -z "${U}" ] && continue
      E=$(echo "${L}" | awk -F ':' '{if ($8 == "1") print "disabled"; else print "        ";}')
      grep -q "status=on" "${TMP_PATH}/mdX/usr/syno/etc/packages/SecureSignIn/preference/${U}/method.config" 2>/dev/null
      [ $? -eq 0 ] && S="SecureSignIn" || S="            "
      printf "\"%-36s %-10s %-14s\"\n" "${U}" "${E}" "${S}" >>"${TMP_PATH}/menuz"
    done <<<"$(sudo cat "${TMP_PATH}/mdX/etc/shadow" 2>/dev/null)"
  fi

  close_md0
   
  if [ ! -f "${TMP_PATH}/menuz" ]; then
    dialog --backtitle "$(backtitle)" --colors --aspect 50 \
      --title "Change DSM New Password" \
      --msgbox "All existing users have been disabled. Please try adding new user." 0 0
    return
  fi
  dialog --backtitle "$(backtitle)" --colors --aspect 50 \
    --title "Change DSM New Password" \
    --no-items --menu "Choose a user name" 0 0 20 --file "${TMP_PATH}/menuz" \
    2>"${TMP_PATH}/resp"
  [ $? -ne 0 ] && return
  USER="$(sudo cat "${TMP_PATH}/resp" 2>/dev/null | awk '{print $1}')"
  [ -z "${USER}" ] && return
  local STRPASSWD
  while true; do
    dialog --backtitle "$(backtitle)" --colors --aspect 50 \
      --title "Change DSM New Password" \
      --inputbox "$(printf "Type a new password for user '%s'" "${USER}")" 0 70 "" \
      2>"${TMP_PATH}/resp"
    [ $? -ne 0 ] && break
    resp="$(sudo cat "${TMP_PATH}/resp" 2>/dev/null)"
    if [ -z "${resp}" ]; then
      dialog --backtitle "$(backtitle)" --colors --aspect 50 \
        --title "Change DSM New Password" \
        --msgbox "Invalid password" 0 0
    else
      STRPASSWD="${resp}"
      break
    fi
  done
  sudo rm -f "${TMP_PATH}/isOk"
  (
    sudo mkdir -p "${TMP_PATH}/mdX"
    local NEWPASSWD
    NEWPASSWD="$(sudo openssl passwd -6 -salt "$(sudo openssl rand -hex 8)" "${STRPASSWD}")"
  
    # assemble and mount md0
    open_md0

    [ $? -ne 0 ] && returnto "Assemble and mount md0 failed. Stop processing!!! " && return

    sudo sed -i "s|^${USER}:[^:]*|${USER}:${NEWPASSWD}|" "${TMP_PATH}/mdX/etc/shadow"
    sudo sed -i "/^${USER}:/ s/^\(${USER}:[^:]*:[^:]*:[^:]*:[^:]*:[^:]*:[^:]*:\)[^:]*:/\1:/" "${TMP_PATH}/mdX/etc/shadow"
    sudo sed -i "s|status=on|status=off|g" "${TMP_PATH}/mdX/usr/syno/etc/packages/SecureSignIn/preference/${USER}/method.config" 2>/dev/null
    sudo sync
  
    echo "true" >"${TMP_PATH}/isOk"
    close_md0
    
  ) 2>&1 | dialog --backtitle "$(backtitle)" --colors --aspect 50 \
    --title "Change DSM New Password" \
    --progressbox "Resetting ..." 20 100
  if [ -f "${TMP_PATH}/isOk" ]; then
    MSG="$(printf "Reset password for user '%s' completed." "${USER}")"
  else
    MSG="$(printf "Reset password for user '%s' failed." "${USER}")"
  fi
  dialog --backtitle "$(backtitle)" --colors --aspect 50 \
    --title "Change DSM New Password" \
    --msgbox "${MSG}" 0 0
  return
}

###############################################################################
# Add new DSM user
function addNewDSMUser() {
  DSMROOTS="$(findDSMRoot)"
  if [ -z "${DSMROOTS}" ]; then
    dialog --title "Add New DSM User" \
      --msgbox "No DSM system partition(md0) found!\nPlease insert all disks before continuing." 0 0
    return
  fi
  MSG="Add to administrators group by default"
  dialog --title "Add New DSM User" \
    --form "${MSG}" 8 60 3 \
    "username:" 1 1 "" 1 10 50 0 \
    "password:" 2 1 "" 2 10 50 0 \
    2>"${TMP_PATH}/resp"
  [ $? -ne 0 ] && return
  username=$(sudo sed -n '1p' "${TMP_PATH}/resp")
  password=$(sudo sed -n '2p' "${TMP_PATH}/resp")

  username_escaped=$(printf "%q" "$username")
  password_escaped=$(printf "%q" "$password")
      
  sudo rm -f "${TMP_PATH}/isOk"
  (
    ONBOOTUP=""
    ONBOOTUP="${ONBOOTUP}if synouser --enum local | grep -q ^${username_escaped}\$; then synouser --setpw ${username_escaped} ${password_escaped}; else synouser --add ${username_escaped} ${password_escaped} mshell 0 user@mshell.com 1; fi\n"
    ONBOOTUP="${ONBOOTUP}synogroup --memberadd administrators ${username_escaped}\n"
    ONBOOTUP="${ONBOOTUP}echo \"DELETE FROM task WHERE task_name LIKE ''ONBOOTUP_ADDUSER'';\" | sqlite3 /usr/syno/etc/esynoscheduler/esynoscheduler.db\n"

    # assemble and mount md0
    open_md0

    [ $? -ne 0 ] && returnto "Assemble and mount md0 failed. Stop processing!!! " && return

    if [ -f "${TMP_PATH}/mdX/usr/syno/etc/esynoscheduler/esynoscheduler.db" ]; then
      sudo sqlite3 "${TMP_PATH}/mdX/usr/syno/etc/esynoscheduler/esynoscheduler.db" <<EOF
DELETE FROM task WHERE task_name LIKE 'ONBOOTUP_ADDUSER';
INSERT INTO task VALUES('ONBOOTUP_ADDUSER', '', 'bootup', '', 1, 0, 0, 0, '', 0, '$(echo -e "${ONBOOTUP}")', 'script', '{}', '', '', '{}', '{}');
EOF
      sudo sync
      echo "true" >"${TMP_PATH}/isOk"
    fi

    close_md0
    
  ) 2>&1 | dialog --title "Add New DSM User" \
    --progressbox "Adding ..." 20 100
  if [ -f "${TMP_PATH}/isOk" ]; then
    MSG=$(printf "Add new user '%s' completed." "${username}")
  else
    MSG=$(printf "Add new user '%s' failed." "${username}")
  fi
  dialog --title "Add New DSM User" \
    --msgbox "${MSG}" 0 0
  return
}

###############################################################################
# CleanSystemPart
function CleanSystemPart() {

param="${1}"

echo -n "(Warning) Do you want to ${param} the System Partition(md0)? [yY/nN] : "
readanswer
if [ "${answer}" = "Y" ] || [ "${answer}" = "y" ]; then

  DSMROOTS="$(findDSMRoot)"
  if [ -z "${DSMROOTS}" ]; then
    dialog --backtitle "$(backtitle)" --colors --aspect 50 \
      --title "${param} System Partition(md0)" \
      --msgbox "No DSM system partition(md0) found!\nPlease insert all disks before continuing." 0 0
    return
  fi

  sudo rm -f "${TMP_PATH}/isOk"
  # assemble and mount md0
  open_md0

  [ $? -ne 0 ] && returnto "Assemble and mount md0 failed. Stop processing!!! " && return

  if [ "${param}" = "clean" ]; then

      if [ -d "${TMP_PATH}/mdX/etc" ]; then
          removed=0
      
          for dir in "@autoupdate" "upd@te" ".log.junior"; do
              path="${TMP_PATH}/mdX/${dir}/*"
              if ls $path 1>/dev/null 2>&1; then
                  sudo rm -vrf ${TMP_PATH}/mdX/${dir}/*
                  removed=1
              fi
          done
      
          sudo sync
      
          if [ $removed -eq 0 ]; then
              echo "Nothing to remove file"
          else
              echo "true" >"${TMP_PATH}/isOk"
          fi
      
          echo "press any key to continue..."
          read answer
      fi
  else
      sudo rm -rf "${TMP_PATH}/mdX/" 2>/dev/null
      sudo sync      
      echo "true" >"${TMP_PATH}/isOk"        
      echo "press any key to continue..."
      read answer
  fi

  close_md0
  
  if [ -f "${TMP_PATH}/isOk" ]; then
    MSG=$(printf "${param} System Partition(md0) completed.")
  else
    MSG=$(printf "${param} System Partition(md0) failed.")
  fi
  dialog --title "${param} System Partition(md0)" \
    --msgbox "${MSG}" 0 0
  return
  
fi

}

###############################################################################
# Check whether md0 (DSM system partition) uses the whole partition, and offer
# to expand it when under-utilized. A legacy ~2.4GB md0 sitting on an 8GB
# partition cannot hold the DSM 7.4 rootfs and makes upgrades fail at ~56%
# ("file corrupt"). This grows the RAID + ext4 to the full partition size.
# Stop only auto-read-only arrays containing exclusively the
# selected system partitions. Never stop mounted or unrelated arrays.
function releaseAutoMd0Members() {
  local part holder md state devno slave member seen=" "
  for part in $DSMROOTS; do
    for holder in /sys/class/block/${part##*/}/holders/md*; do
      [ -e "$holder" ] || continue
      md=${holder##*/}
      case "$seen" in *" $md "*) continue ;; esac
      seen="$seen$md "
      state=$(cat "/sys/class/block/$md/md/array_state" 2>/dev/null) || return 1
      case "$state" in
        read-auto) ;;
        *) echo "/dev/$md is $state, not an auto-read-only array." >&2; return 1 ;;
      esac
      devno=$(cat "/sys/class/block/$md/dev" 2>/dev/null) || return 1
      if awk -v dev="$devno" '$3 == dev {found=1} END {exit !found}' /proc/self/mountinfo; then
        echo "/dev/$md is mounted; refusing to stop it." >&2
        return 1
      fi
      for slave in /sys/class/block/"$md"/slaves/*; do
        [ -e "$slave" ] || continue
        member=${slave##*/}
        case " $DSMROOTS " in
          *" /dev/$member "*) ;;
          *) echo "/dev/$md also contains unselected /dev/$member." >&2; return 1 ;;
        esac
      done
    done
  done
  for md in $seen; do
    echo "Stopping auto-read-only /dev/$md for system partition expansion." >&2
    sudo mdadm --stop "/dev/$md" || return 1
  done
}

function checkExpandMd0() {

  DSMROOTS="$(findDSMRoot)"
  if [ -z "${DSMROOTS}" ]; then
    dialog --backtitle "$(backtitle)" --colors --aspect 50 \
      --title "Check/Expand System Partition(md0)" \
      --msgbox "No DSM system partition(md0) found!\nDSM must be installed and all disks inserted before continuing." 0 0
    return
  fi

  PART="$(echo ${DSMROOTS} | awk '{print $1}')"
  PSIZE=$(sudo blockdev --getsize64 "${PART}" 2>/dev/null)
  PMIB=$(( PSIZE / 1024 / 1024 ))

  # Assemble + mount md0 with the SAME method the other menus use (open_md0,
  # i.e. mdadm -C --force). open_md0 has no --size, so it re-creates the array
  # at the FULL partition size: after this the RAID already spans the whole
  # partition and only the ext4 filesystem may still be smaller (resize2fs).
  if ! releaseAutoMd0Members; then
    dialog --backtitle "$(backtitle)" --colors --title "Check/Expand System Partition(md0)" \
      --msgbox "Cannot safely release the auto-assembled system array. Check the console for details." 0 0
    return 1
  fi
  if ! open_md0 || ! mount 2>/dev/null | grep -q "${TMP_PATH}/mdX"; then
    dialog --backtitle "$(backtitle)" --colors --title "Check/Expand System Partition(md0)" \
      --msgbox "Failed to assemble/mount md0 from ${DSMROOTS}." 0 0
    return
  fi
  MSIZE=$(sudo blockdev --getsize64 /dev/md0 2>/dev/null)
  MMIB=$(( MSIZE / 1024 / 1024 ))
  read FSTOTAL FSUSED FSPCT <<EOF
$(df -m "${TMP_PATH}/mdX" 2>/dev/null | awk 'NR==2{print $2, $3, $5}')
EOF
  close_md0

  UNUSED=$(( PMIB - ${FSTOTAL:-0} ))
  STAT="System partition : ${PART}\nPartition size    : ${PMIB} MiB\nmd0 (RAID) size   : ${MMIB} MiB\nFilesystem size   : ${FSTOTAL:-?} MiB (used ${FSUSED:-?}, ${FSPCT:-?})\nFS free vs part.   : ${UNUSED} MiB"

  # Filesystem already (nearly) fills the partition -> just report.
  # RAID superblock + alignment overhead means the ext4 never reaches the exact
  # partition size (~200 MiB short on an 8GB partition), so treat it as fully
  # expanded once it is within 768 MiB of the partition OR already > 7.5 GiB.
  # This avoids re-prompting the user to expand an already-maxed md0.
  if [ "${UNUSED:-0}" -le 768 ] || [ "${FSTOTAL:-0}" -ge 7680 ]; then
    dialog --backtitle "$(backtitle)" --colors --title "Check System Partition(md0)" \
      --msgbox "${STAT}\n\nFilesystem already (nearly) fills the partition.\nNo expansion needed." 0 0
    return
  fi

  dialog --backtitle "$(backtitle)" --colors --title "Expand System Partition(md0)" \
    --yesno "${STAT}\n\nThe filesystem uses only ${FSTOTAL} MiB of the ${PMIB} MiB partition.\nA legacy 2.4GB md0 makes DSM 7.4 upgrades fail at ~56% (file corrupt).\n\nExpand the filesystem to the whole partition now?" 0 0
  [ $? -ne 0 ] && return

  # resize2fs is not in the base Tinycore image. Pull e2fsprogs and PERSIST it
  # into the loader's tce store (cde/optional + onboot.lst + backuploader),
  # mirroring the gettext/rxvt permanent-install pattern in menu_m.sh, so it
  # survives reboots. Falls back to a session-only load when no persistent store.
  if [ "$(which resize2fs)_" = "_" ]; then
    echo "Loading e2fsprogs (resize2fs) ..."
    tce-load -wi e2fsprogs
    if [ $? -eq 0 ] && [ "$FRKRNL" = "NO" ] && [ -d "/mnt/${tcrppart}/cde/optional" ] \
       && [ "$(grep -c e2fsprogs "/mnt/${tcrppart}/cde/onboot.lst" 2>/dev/null)" -eq 0 ]; then
      echo "Permanent installation of e2fsprogs ..."
      sudo cp -f /tmp/tce/optional/* "/mnt/${tcrppart}/cde/optional"
      sudo echo "" >> "/mnt/${tcrppart}/cde/onboot.lst"
      sudo echo "e2fsprogs.tcz" >> "/mnt/${tcrppart}/cde/onboot.lst"
      backuploader
    fi
  fi

  clear
  echo "Assembling md0 at full partition size ..."
  if ! releaseAutoMd0Members || ! open_md0; then
    dialog --backtitle "$(backtitle)" --colors --title "Expand System Partition(md0)" \
      --msgbox "Failed to prepare md0. Check the console for details; expansion was not attempted." 0 0
    return 1
  fi
  if ! sudo umount "${TMP_PATH}/mdX"; then
    echo "Failed to unmount md0; refusing offline resize." >&2
    return 1
  fi
  echo "Checking filesystem (e2fsck) ..."
  sudo e2fsck -f -y /dev/md0
  local fsck_status=$?
  if [ "$fsck_status" -gt 1 ]; then
    echo "Filesystem check failed (exit $fsck_status); expansion stopped." >&2
    sudo mdadm --stop /dev/md0
    return 1
  fi
  echo "Resizing filesystem (resize2fs) ..."
  if ! sudo resize2fs /dev/md0; then
    echo "Filesystem expansion failed; see resize2fs output." >&2
    sudo mdadm --stop /dev/md0
    return 1
  fi
  sudo sync
  if ! sudo mount /dev/md0 "${TMP_PATH}/mdX"; then
    echo "Expanded filesystem could not be mounted for verification." >&2
    sudo mdadm --stop /dev/md0
    return 1
  fi
  NEWFS=$(df -m "${TMP_PATH}/mdX" 2>/dev/null | awk 'NR==2{print $2}')
  close_md0
  if [ -z "$NEWFS" ] || [ "$NEWFS" -le "${FSTOTAL:-0}" ]; then
    dialog --backtitle "$(backtitle)" --colors --title "Expand System Partition(md0)" \
      --msgbox "Expansion could not be verified: filesystem ${FSTOTAL:-?} MiB -> ${NEWFS:-?} MiB." 0 0
    return 1
  fi

  dialog --backtitle "$(backtitle)" --colors --title "Expand System Partition(md0)" \
    --msgbox "Expansion complete.\n\nFilesystem : ${FSTOTAL} MiB -> ${NEWFS:-?} MiB\nPartition  : ${PMIB} MiB" 0 0
  return
}

###############################################################################
# Sync DSM runtime version metadata for the boot-entry display
function fixBootEntry() {

echo -n "(Warning) Do you want to sync Bootentry runtime version metadata? [yY/nN] : "
readanswer
if [ "${answer}" = "Y" ] || [ "${answer}" = "y" ]; then

  DSMROOTS="$(findDSMRoot)"
  if [ -z "${DSMROOTS}" ]; then
    dialog --backtitle "$(backtitle)" --colors --aspect 50 \
      --title "Bootentry Update version correction" \
      --msgbox "No DSM system partition(md0) found!\nPlease insert all disks before continuing." 0 0
    return
  fi

  # assemble and mount md0
  open_md0

  [ $? -ne 0 ] && returnto "Assemble and mount md0 failed. Stop processing!!! " && return

  if [ -d "${TMP_PATH}/mdX/etc" ]; then
      . ${TMP_PATH}/mdX/etc/VERSION
      cat ${TMP_PATH}/mdX/etc/VERSION
      runtime_version="${productversion}-${buildnumber}"
      runtime_smallfixnumber="${smallfixnumber}"
      payload_version="$(jq -r '.general.version // empty' "${userconfigfile}" 2>/dev/null)"
      payload_smallfixnumber="$(jq -r '.general.smallfixnumber // empty' "${userconfigfile}" 2>/dev/null)"

      # P2 payload metadata must remain the version extracted from rd.gz.
      # A DSM small update can advance the runtime without changing rd.gz,
      # so never overwrite general.smallfixnumber here.
      if [ -z "${payload_version}" ]; then
          echo "Payload version metadata is missing; no runtime metadata was written."
      elif [ "${runtime_version}" != "${payload_version}" ]; then
          echo "DSM runtime ${runtime_version} does not match loader payload ${payload_version}; no change made."
      elif ! echo "${runtime_smallfixnumber}" | grep -Eq '^[0-9]+$'; then
          echo "DSM runtime smallfixnumber is invalid; no change made."
      else
          runtime_tmp="${userconfigfile}.runtime.$$"
          if jq --arg runtime_version "${runtime_version}" --arg runtime_smallfixnumber "${runtime_smallfixnumber}" \
              '.general.runtime_version = $runtime_version | .general.runtime_smallfixnumber = $runtime_smallfixnumber' \
              "${userconfigfile}" > "${runtime_tmp}" && jq empty "${runtime_tmp}" >/dev/null 2>&1; then
              # cp follows the user_config symlink when present; mv would replace it.
              runtime_json="$(cat "${runtime_tmp}")"
              write_user_config_json "${userconfigfile}" "${runtime_json}" || {
                  rm -f "${runtime_tmp}"
                  echo "Failed to persist runtime version metadata."
                  return 1
              }
              rm -f "${runtime_tmp}"
              echo "Payload Update U${payload_smallfixnumber:-unknown} preserved; runtime Update U${runtime_smallfixnumber} recorded."
              echo "MSHELL Manager synchronizes the GRUB display from runtime metadata."
          else
              echo "Failed to write runtime version metadata."
          fi
          rm -f "${runtime_tmp}"
      fi
      echo "press any key to continue..."
      read answer
  fi

  close_md0
  
  MSG=$(printf "Bootentry runtime version metadata synchronization completed.")
  dialog --title "Bootentry runtime version synchronization" \
    --msgbox "${MSG}" 0 0
  return
  
fi

}

###############################################################################
# Check DSM version of md0
function chkDsmversion() {
  DSMROOTS="$(findDSMRoot)"
  if [ -z "${DSMROOTS}" ]; then
    echo "There is no DSM"
    return 0
  fi

  open_md0 || { returnto "Assemble and mount md0 failed (Maybe there's no synodisk)."; return 1; }

  if [ -d "${TMP_PATH}/mdX/etc" ]; then
    . "${TMP_PATH}/mdX/etc/VERSION"
    close_md0 || true
    if [ "${BUS}" == "block" ]; then
        echo "Preinstalled version on your DSM      : ${productversion:-}"
        echo "Version you are attempting to install : ${TARGET_VERSION}"
    else
        printf "Preinstalled version on your DSM      : ${productversion:-}\n" > /dev/tty
        printf "Version you are attempting to install : ${TARGET_VERSION}\n" > /dev/tty
    fi    
    if [ "${productversion:-}" == "${TARGET_VERSION}" ]; then
        return 0
    else
        if [ "${productversion:-}" == "7.3.1" ] && [ "${TARGET_VERSION}" == "7.3.2" ]; then
            msgwarningtty "If your existing installed DSM version is 7.3.1 (or a false positive of 7.3.2) and the target loader version you want to build is 7.3.2, do you want to take the risk and proceed with the loader build? : "
            if [ "${ucode}" == "ko_KR" ]; then
              msgwarningtty "기존 설치된 DSM 버전이 7.3.1(또는 7.3.2의 오탐지)이고 빌드할 타겟로더 버전이 7.3.2인 경우 위험을 감수하고 로더빌드를 진행하겠습니까? : "
            fi
            readanswer
            if [ "${answer}" = "Y" ] || [ "${answer}" = "y" ]; then
              return 0
            else
              return 1
            fi
        else
            return 1
        fi
    fi  
  else
    close_md0 || true
    return 0
  fi
}

function getlatestmshell() {
  local retval=0

  echo -n "Checking if a newer mshell version exists on the repo -> "

  # 최신 파일 다운로드
  curl -ksL "$mshtarfile" -o latest.mshell.gz || { retval=3; msgalert "Failed to download latest.mshell.gz"; return $retval; }

  if [ ! -f "$mshellgz" ] || [ ! -f latest.mshell.gz ]; then
    retval=3
    msgalert "Required files not found"
    rm -f latest.mshell.gz
    return $retval
  fi

  CURRENTSHA="$(sha256sum "$mshellgz" | awk '{print $1}')"
  REPOSHA="$(sha256sum latest.mshell.gz | awk '{print $1}')"

  if [ "${CURRENTSHA}" != "${REPOSHA}" ]; then
    if [ "${1}" = "noask" ]; then
      local confirmation="y"
    else
      echo -n "There is a newer version of m shell script on the repo should we use that ? [yY/nN]"
      read confirmation
    fi

    if [ "$confirmation" = "y" ] || [ "$confirmation" = "Y" ]; then
      echo "OK, updating, please re-run after updating"
      
      # 업데이트 과정
      cp -f latest.mshell.gz "$mshellgz" || { retval=3; msgalert "Failed to copy mshell.gz"; rm -f latest.mshell.gz; return $retval; }
      rm -f latest.mshell.gz
      
      tar -zxvf "$mshellgz" || { retval=3; msgalert "Failed to extract mshell.gz"; return $retval; }
      
      echo "Updating m shell with latest updates"
      . /home/tc/functions.sh
      if ! migrate_ipsettings_schema "${userconfigfile:-/home/tc/user_config.json}"; then
        retval=3
        msgalert "Failed to normalize saved IP settings after update"
        return $retval
      fi
      showlastupdate
      echo "y" | rploader backup
      
      retval=1  # 업데이트 성공
    else
      rm -f latest.mshell.gz
      retval=2  # 업데이트 거부
    fi
  else
    echo "Version is current"
    rm -f latest.mshell.gz
    retval=0  # 최신 버전
  fi

  return $retval
}

function alpine38entry() {
    cat <<EOF
menuentry 'Mount Syno BTRFS Vol Rescue (with Alpine 3.8)' {
        savedefault
        search --set=root --fs-uuid 6234-C863 --hint hd0,msdos3
        echo Loading Linux 4.14 recovery kernel...
        linux /alpine_3.8/vmlinuz-4.14 loglevel=3 console=ttyS0,115200n8 console=tty1 modules=md_mod,dm_mod,btrfs,raid6_pq,scsi_mod,sd_mod,sg,sr_mod,libata,ahci,nvme_core,nvme,usb_storage,uas,hid,usbhid,hid_generic,evdev,i8042,atkbd,psmouse,virtio,virtio_pci,virtio_ring,virtio_input,xhci_hcd,ehci_hcd,uhci_hcd,igc,e1000e,e1000,igb,ixgbe,r8169,r8152,tg3,bnx2,atlantic,alx,sky2,skge
        echo Loading Alpine recovery initramfs...
        initrd /alpine_3.8/btr-recovery-x86_64.initramfs
        echo Booting Alpine 3.8 BTRFS recovery environment
        set gfxpayload=keep
}
EOF
}

function get_alpine38() {
    echo "Downloading Alpine 3.8 BTRFS recovery image..."
    sudo mkdir -p /mnt/${tcrppart}/alpine_3.8
    sudo curl -kL# https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/${build}/alpine_3.8/vmlinuz-4.14 -o /mnt/${tcrppart}/alpine_3.8/vmlinuz-4.14
    sudo curl -kL# https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/${build}/alpine_3.8/btr-recovery-x86_64.initramfs -o /mnt/${tcrppart}/alpine_3.8/btr-recovery-x86_64.initramfs
    if [ -s /mnt/${tcrppart}/alpine_3.8/vmlinuz-4.14 ] && [ -s /mnt/${tcrppart}/alpine_3.8/btr-recovery-x86_64.initramfs ]; then
      echo "Alpine 3.8 BTRFS recovery image is ready."
      curl -kL# https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/${build}/mountvol.sh -o /home/tc/mountvol.sh
      chmod +x /home/tc/mountvol.sh

      #GRUB 부트엔트리 Default 값 조정
      grub_cfg="/mnt/${loaderdisk}1/boot/grub/grub.cfg"
      entry_count=$(grep -c '^menuentry' "$grub_cfg")
      new_default=$((entry_count - 1))
      sudo sed -i "/^set default=/cset default=\"${new_default}\"" "$grub_cfg"
      
      backuploader
      restart
    else
      echo "Alpine 3.8 recovery image download failed" >&2
      return 1
    fi
}

function get_tinycore() {
    cd /mnt/${tcrppart}
    echo "Downloading tinycore 14.0..."
    sudo curl -kL# https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/main/tinycore_14.0/corepure64.gz -o corepure64.gz_copy
    sudo curl -kL# https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/main/tinycore_14.0/vmlinuz64 -o vmlinuz64_copy
    md5_corepure64=$(sudo md5sum corepure64.gz_copy | awk '{print $1}')
    md5_vmlinuz64=$(sudo md5sum vmlinuz64_copy | awk '{print $1}')
    if [ ${md5_corepure64} = "f33c4560e3909a7784c0e83ce424ff5c" ] && [ ${md5_vmlinuz64} = "04cb17bbf7fbca9aaaa2e1356a936d7c" ]; then
      echo "tinycore 14.0 md5 check is OK! ( corepure64.gz / vmlinuz64 ) "
      sudo mv corepure64.gz_copy corepure64.gz
      sudo mv vmlinuz64_copy vmlinuz64
      cd ~      
      return 0
    else
      cd ~
      return 1
    fi
}

function update_tinycore() {
  echo "check update for tinycore 14.0..."
  md5_corepure64=$(sudo md5sum /mnt/${tcrppart}/corepure64.gz | awk '{print $1}')
  md5_vmlinuz64=$(sudo md5sum /mnt/${tcrppart}/vmlinuz64 | awk '{print $1}')
  if [ ${md5_corepure64} != "f33c4560e3909a7784c0e83ce424ff5c" ] || [ ${md5_vmlinuz64} != "04cb17bbf7fbca9aaaa2e1356a936d7c" ]; then
      echo "current tinycore version is not 14.0, update tinycore linux to 14.0..."
      get_tinycore
      if [ $? -eq 0 ]; then
        sudo curl -kL#  https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/main/tinycore_14.0/etc/shadow -o /etc/shadow
        echo "etc/shadow" >> /opt/.filetool.lst
        backuploader
        restart
      fi
  fi
}

function update_motd() {
  echo "check update for /etc/motd"
  md5_motd=$(sudo md5sum /etc/motd | awk '{print $1}')
  if [ ${md5_motd} != "c3e6e18603242c1ac22cf886c4981d76"  ]; then
    sudo curl -kL#  https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/refs/heads/alpine-redpill/alpine/etc/motd -o /etc/motd
  fi
}

function macgen() {
echo

    if [ "$realmac" == 'Y' ] ; then
        mac2=$(/sbin/ifconfig eth1 | head -1 | awk '{print $NF}')
        echo "Real Mac2 Address : $mac2"
        echo "Notice : realmac option is requested, real mac2 will be used"
    else
        mac2="$(generateMacAddress ${1})"
    fi

    cecho y "Mac2 Address for Model ${1} : $mac2 "

    macaddress2=$(echo $mac2 | sed -s 's/://g')

    # This legacy helper used direct jq/sed writes and therefore skipped
    # sync_usb_line().  Use the shared writer so mac2/netif_num are mirrored
    # into general.usb_line with the same de-duplication rules as menu_m.sh.
    if [ "$(jq -r '.extra_cmdline.mac2 // empty' "${userconfigfile}" 2>/dev/null)" != "" ]; then
        cecho y "The Mac2 address already exists. Change an existing value."
    fi
    writeConfigKey "extra_cmdline" "mac2" "${macaddress2}"
    writeConfigKey "extra_cmdline" "netif_num" "2"
    sync_part_config

    echo "After changing user_config.json"      
    jq 'del(.wifi.password, .wifi.psk)' user_config.json

}

function generateMacAddress() {
    printf '00:11:32:%02X:%02X:%02X' $((RANDOM % 256)) $((RANDOM % 256)) $((RANDOM % 256))

}
function random() {
        printf "%06d" $(($RANDOM % 30000 + 1))
}
function randomhex() {
        val=$(($RANDOM % 255 + 1))
        echo "obase=16; $val" | bc
}
function generateRandomLetter() {
        for i in a b c d e f g h j k l m n p q r s t v w x y z; do
            echo $i
        done | sort -R | tail -1
}
function generateRandomValue() {
        for i in 0 1 2 3 4 5 6 7 8 9 a b c d e f g h j k l m n p q r s t v w x y z; do
            echo $i
        done | sort -R | tail -1
}
function toupper() {
       echo $1 | tr '[:lower:]' '[:upper:]'
}
function generateSerial() {
    case ${suffix} in
    numeric)
        serialnum="$(echo "$serialstart" | tr ' ' '\n' | sort -R | tail -1)$permanent"$(random)
        ;;
    alpha)
        serialnum=$(toupper "$(echo "$serialstart" | tr ' ' '\n' | sort -R | tail -1)$permanent"$(generateRandomLetter)$(generateRandomValue)$(generateRandomValue)$(generateRandomValue)$(generateRandomValue)$(generateRandomLetter))
        ;;
    *)    
        serialnum="$(echo "$serialstart" | tr ' ' '\n' | sort -R | tail -1)$permanent"$(random)
        ;;  
    esac
    echo $serialnum
}

function readanswer() {
    while true; do
        read answ
        case $answ in
            [Yy]* ) answer="$answ"; break;;
            [Nn]* ) answer="$answ"; break;;
            * ) msgwarning "Please answer yY/nN.";;
        esac
    done
}        

function readanswerwithskip() {
    while true; do
        read answ
        case $answ in
            [Yy]* ) answer="$answ"; break;;
            [Nn]* ) answer="$answ"; break;;
            [Ss]* ) answer="$answ"; break;;            
            * ) msgwarning "Please answer yY/nN/Ss.";;
        esac
    done
}        


# 커널 cmdline처럼 공백 1칸으로 구분된 문자열에 토큰을 이어붙인다.
# "${VAR} token"처럼 조각마다 리딩 스페이스를 하드코딩하는 기존 방식은
# VAR가 비어있을 때 불필요한 선행 공백이 남거나, 이미 공백으로 끝난
# 문자열에 또 이어붙이면 스페이스가 여러 개로 늘어나는 문제가 있었다
# (2026-08-23, static IP cmdline 조립 중 USB_LINE 빌드 로직에서 발견 -
# tcrpfriend의 boot.sh에도 동일한 목적의 헬퍼를 별도로 둔다, 그쪽은 이
# 함수를 source할 수 없는 별도 buildroot rootfs라 중복 구현). 항상
# 정확히 스페이스 1칸으로만 구분되도록 정규화하고, 빈 토큰은 무시한다.
# 사용: USB_LINE="$(cmdline_append "${USB_LINE}" "token1" "token2")"
function cmdline_append() {
    local acc="$1" tok
    shift
    while [ "${acc: -1}" = " " ]; do acc="${acc% }"; done
    while [ "${acc:0:1}" = " " ]; do acc="${acc# }"; done
    for tok in "$@"; do
        [ -z "${tok}" ] && continue
        if [ -z "${acc}" ]; then
            acc="${tok}"
        else
            acc="${acc} ${tok}"
        fi
    done
    printf '%s' "${acc}"
}

# These are the extra_cmdline keys owned by MSHELL in general.usb_line.
# Do not add arbitrary user kernel options here: only these keys may be
# removed automatically when their corresponding extra_cmdline entry is gone.
function _usb_line_managed_keys() {
    printf '%s' 'sn mac1 mac2 mac3 mac4 mac5 mac6 mac7 mac8 vid pid netif_num SataPortMap DiskIdxMap'
}

# Filter an arbitrary USB cmdline value against the current extra_cmdline.
# Build helpers can reconstruct USB_LINE after sync_usb_line() has run, so
# sanitizing only the JSON field is not sufficient: stale managed tokens must
# also be removed from the in-memory value immediately before it is used.
function filter_stale_usb_line_options() {
    local line="$1" token key current_extra_keys managed_keys
    local -a tokens=()

    managed_keys=" $(_usb_line_managed_keys) "
    current_extra_keys=" $(jq -r '.extra_cmdline // {} | keys[]?' "${userconfigfile}" 2>/dev/null | tr '\n' ' ') "

    for token in ${line}; do
        key="${token%%=*}"
        if [[ "${token}" == *=* ]] && [[ "${managed_keys}" == *" ${key} "* ]] && \
           [[ "${current_extra_keys}" != *" ${key} "* ]]; then
            continue
        fi
        tokens+=("${token}")
    done

    printf '%s\n' "${tokens[*]}"
}

# Remove obsolete copies of MSHELL-managed extra_cmdline keys from usb_line.
# This repairs old configurations regardless of whether the stale key was
# removed through DeleteConfigKey(), direct jq editing, or an older MSHELL.
function prune_stale_usb_line_options() {
    local line new_line

    line="$(jq -r '.general.usb_line // empty' "${userconfigfile}" 2>/dev/null)"
    [ -n "${line}" ] || return 0

    new_line="$(filter_stale_usb_line_options "${line}")"
    [ "${new_line}" = "${line}" ] && return 0
    local json
    json=$(jq --arg new_line "${new_line}" '.general.usb_line = $new_line' "${userconfigfile}") || return 1
    write_user_config_json "${userconfigfile}" "${json}"
}

function sync_usb_line() {
    # First self-heal stale MSHELL-owned tokens.  In particular, a DT loader
    # may have old SataPortMap/DiskIdxMap values after those keys were removed
    # from extra_cmdline; preserving them would make the build validation fail.
    prune_stale_usb_line_options || return 1

    # 현재 usb_line 추출
    updated_usb_line=$(jq -r '.general.usb_line' "$userconfigfile")

    # 2026-08-17: 기존의 "있으면 sed 제자리치환, 없으면 끝에 append" 방식은
    # 매칭 실패 시 조용히 append 로 빠지면서 (a) 이미 존재하는 값과 중복되고,
    # (b) 문자열 끝에 공백 없이 그대로 이어붙는(예: 실기 45.34에서 확인된
    # "split_lock_detect=offSataPortMap=@") 문제가 있었다. 정규식 매칭 여부에
    # 의존하지 않고, 매 항목마다 "해당 key= 토큰을 전부 제거 후 끝에 하나만
    # 다시 붙이기"로 바꿔 중복/공백누락이 구조적으로 생길 수 없게 한다.
    while IFS='=' read -r key value; do
        if [ -z "$value" ] || [ "$value" = "null" ]; then
            continue
        fi

        # 과거 오염(값 뒤 공백 없이 다음 key= 가 그대로 붙어버린 경우)을 방어적으로
        # 분리한다. 이미 공백으로 구분된 정상 케이스는 [^ ] 매칭 대상이 없어 그대로 둔다.
        updated_usb_line=$(printf '%s' "${updated_usb_line}" | sed -E "s/([^ ])${key}=/\\1 ${key}=/g")

        # 공백 기준 토큰으로 쪼개 이 key= 로 시작하는 토큰을 전부(중복 포함) 제거.
        local -a tokens=()
        local tok
        for tok in ${updated_usb_line}; do
            [[ "${tok}" == "${key}="* ]] && continue
            tokens+=("${tok}")
        done
        tokens+=("${key}=${value}")
        updated_usb_line="${tokens[*]}"
    done < <(jq -r '.extra_cmdline | to_entries[] | "\(.key)=\(.value)"' "$userconfigfile")

    updated_usb_line="${updated_usb_line} "

    # JSON 파일 업데이트
    # mv 대신 cp+rm: $userconfigfile 가 mshellSymlinkUserConfig() 이후로는
    # /mnt/tcrp/user_config.json 을 가리키는 심볼릭 링크다.
    # mv 는 목적지가 심볼릭 링크여도 링크 자체를 새 일반 파일로 교체해
    # 버리므로(대상 파일에 덮어쓰지 않음), writeConfigKey() 가 호출될
    # 때마다(=거의 모든 설정 저장마다) 심볼릭 링크가 끊기고 실기에서
    # 실제로 재현됨. cp 는 기본적으로 심볼릭 링크를 따라가 타깃 파일
    # 내용만 덮어쓰므로 링크 자체가 유지된다.
    local json
    json=$(jq --arg new_line "$updated_usb_line" '.general.usb_line = $new_line' "$userconfigfile") || return 1
    write_user_config_json "$userconfigfile" "${json}"
}

# Keep user-supplied kernel parameters when a loader build regenerates the
# platform's default USB command line. Generated values win for a matching
# key, while options known only to the existing user_config.json are retained.
#
# extra_cmdline-managed keys (sn/mac1-8/vid/pid/netif_num/SataPortMap/
# DiskIdxMap) are the one
# exception: sync_usb_line() only ever adds/updates these into general.
# usb_line, never removes them, so a key deleted from .extra_cmdline (e.g.
# NIC count auto-detect dropping mac2) can leave an orphaned "mac2=..."
# sitting in the stored usb_line indefinitely. DeleteConfigKey() now cleans
# this up going forward, but that only handles keys deleted *after* the fix
# existed - devices with pre-existing orphaned entries (or any other path
# that edits .extra_cmdline without going through DeleteConfigKey) would
# still have them silently reinstated here on every rebuild, since this is
# the only place that merges the stored usb_line back in. So this function
# also self-heals: for these specific keys, only keep the token if the key
# still exists in current .extra_cmdline - regardless of how it got stale.
function preserve_usb_line_options() {
    local generated_line="$1"
    local existing_line token key generated_token found
    local managed_keys=" $(_usb_line_managed_keys) "
    local current_extra_keys
    local skip_next="false"

    existing_line=$(jq -r '.general.usb_line // empty' "$userconfigfile" 2>/dev/null)
    existing_line="$(filter_stale_usb_line_options "${existing_line}")"
    [ -z "${existing_line}" ] && {
        printf '%s\n' "${generated_line}"
        return
    }

    current_extra_keys=" $(jq -r '.extra_cmdline | keys[]?' "$userconfigfile" 2>/dev/null | tr '\n' ' ') "

    for token in ${existing_line}; do
        [ -z "${token}" ] && continue

        # 관리 키(=)가 아니면서 콜론으로 끝나는 날것 단어(예: "DISK:")와
        # 그 바로 뒤에 오는 값(예: "sda")은 정상적인 커널 cmdline
        # 파라미터 형태가 아니다 - getloaderdisk() 등 디버그 echo 가
        # stdout 오염으로 "LABEL: value" 형태로 usb_line 에 새어 들어간
        # 잔재(실기에서 "... split_lock_detect=off DISK: sda" 로 확인)일
        # 가능성이 높다. key=value 형태는 여기 걸리지 않으므로 사용자가
        # 수동으로 넣은 정상 커스텀 값은 영향받지 않는다.
        if [ "${skip_next}" = "true" ]; then
            skip_next="false"
            continue
        fi
        if [[ "${token}" != *=* ]] && [[ "${token}" == *: ]]; then
            skip_next="true"
            continue
        fi

        key="${token%%=*}"

        if [[ "${managed_keys}" == *" ${key} "* ]] && [[ "${current_extra_keys}" != *" ${key} "* ]]; then
            continue
        fi

        found="false"

        for generated_token in ${generated_line}; do
            if [ "${token}" = "${generated_token}" ] || \
               { [[ "${token}" == *=* ]] && [ "${key}" = "${generated_token%%=*}" ]; }; then
                found="true"
                break
            fi
        done

        [ "${found}" = "true" ] || generated_line="${generated_line} ${token}"
    done

    printf '%s\n' "${generated_line}"
}

###############################################################################
# Read json config file
function readConfigKey() {
  local section="$1"
  local key="$2"
  jq -r -e --arg section "${section}" --arg key "${key}" '.[$section][$key] // empty' "${userconfigfile}" 2>/dev/null
}

###############################################################################
# Write to json config file
function writeConfigKey() {

    block="$1"
    field="$2"
    value="$3"

    if [ -n "$1 " ] && [ -n "$2" ]; then
        jsonfile=$(jq ".$block+={\"$field\":\"$value\"}" "$userconfigfile") || return 1
        write_user_config_json "$userconfigfile" "$jsonfile" || return 1
        sync_usb_line
    else
        echo "No values to update"
    fi

}

###############################################################################
# Delete field from json config file
function DeleteConfigKey() {

    block="$1"
    field="$2"

    if [ -n "$1 " ] && [ -n "$2" ]; then
        jsonfile=$(jq "del(.$block.$field)" "$userconfigfile") || return 1
        write_user_config_json "$userconfigfile" "$jsonfile" || return 1

        # sync_usb_line() 은 extra_cmdline 의 각 키를 general.usb_line 에
        # 추가/갱신만 하고 절대 제거하지 않는다 - 그래서 여기서
        # extra_cmdline 항목을 지워도(예: NIC 개수 감소 시 mac2 이상 삭제,
        # menu_m.sh 자동 감지 루틴) usb_line 에는 옛 key=value 조각이 고아
        # 상태로 영구히 남아있는 문제가 실기에서 확인됨. extra_cmdline
        # 항목 삭제 시에는 usb_line 에서도 같은 키를 함께 제거한다.
        [ "${block}" = "extra_cmdline" ] && strip_usb_line_key "${field}"
    else
        echo "No values to remove"
    fi

}

# DeleteConfigKey() 가 extra_cmdline 에서 키를 지울 때, sync_usb_line() 이
# 과거에 general.usb_line 에 심어둔 같은 key=value 조각을 함께 제거한다.
function strip_usb_line_key() {
    local key="$1" line

    line="$(jq -r '.general.usb_line // ""' "$userconfigfile")"
    line="$(echo "${line}" | sed -E "s/(^| )${key}=[^ ]*/\1/g" | sed -E 's/ +/ /g; s/^ +//; s/ +$//')"

    local json
    json=$(jq --arg new_line "${line}" '.general.usb_line = $new_line' "$userconfigfile") || return 1
    write_user_config_json "$userconfigfile" "${json}"
}

# Update one user-managed loader command-line token without relying on sed.
# USB and SATA lines stay as separate build inputs, but callers use this one
# routine for usb, sata, or both.  An empty value removes the key.
function set_loader_cmdline_option() {
    local scope="$1" key="$2" value="${3:-}" field line token new_line
    local -a tokens=()

    case "${scope}" in usb|sata|both) ;; *)
        echo "[cmdline-check] ERROR: invalid cmdline scope: ${scope}" >&2; return 2 ;; esac
    if ! [[ "${key}" =~ ^[A-Za-z0-9_.-]+$ ]]; then
        echo "[cmdline-check] ERROR: invalid cmdline key: ${key}" >&2; return 2
    fi
    if [[ "${value}" =~ [[:space:]] ]]; then
        echo "[cmdline-check] ERROR: cmdline values cannot contain whitespace: ${key}" >&2; return 2
    fi

    for field in $(case "${scope}" in usb) echo usb_line;; sata) echo sata_line;; both) echo "usb_line sata_line";; esac); do
        line="$(jq -r --arg f "${field}" '.general[$f] // empty' "${userconfigfile}" 2>/dev/null)"
        tokens=()
        for token in ${line}; do
            [[ "${token}" == "${key}="* ]] && continue
            tokens+=("${token}")
        done
        [ -n "${value}" ] && tokens+=("${key}=${value}")
        new_line="${tokens[*]}"
        local json
        json=$(jq --arg f "${field}" --arg v "${new_line}" '.general[$f] = $v' "${userconfigfile}") || return 1
        write_user_config_json "${userconfigfile}" "${json}" || return 1
    done

    sync_part_config
    validate_loader_cmdline config
}

function _cmdline_key_count() {
    local line="$1" key="$2" token count=0
    for token in ${line}; do
        [[ "${token}" == "${key}="* ]] && count=$((count + 1))
    done
    printf '%s' "${count}"
}

function _cmdline_has_token() {
    local line="$1" wanted="$2" token
    for token in ${line}; do
        [ "${token}" = "${wanted}" ] && return 0
    done
    return 1
}

# A trailing plus sign is part of several valid Synology model identifiers
# (for example, syno_hw_version=DS3622xs+).  Reject only a plus sign outside
# that model token; those are remnants of malformed string concatenation.
function _cmdline_has_unsafe_plus() {
    local line="$1" token
    for token in ${line}; do
        [[ "${token}" == syno_hw_version=* ]] && continue
        [[ "${token}" == *"+"* ]] && return 0
    done
    return 1
}

# Check the persisted configuration before a build, or the composed CMD_LINE
# immediately before the builder writes GRUB entries.  FRIEND's boot.sh builds
# its kexec line independently at runtime and is intentionally out of scope.
# The checker reports rather than repairs: menu setters repair managed keys,
# while manual custom options must never be silently discarded.
function validate_loader_cmdline() {
    local mode="${1:-config}" cfg="${2:-}" usb_line sata_line line key value count errors=0
    local netif mac_count sata_map disk_map netconsole satadom i915mode actual cfg_file kmajor
    local managed_keys="sn mac1 mac2 mac3 mac4 mac5 mac6 mac7 mac8 netif_num vid pid SataPortMap DiskIdxMap sata_remap netconsole"

    _cmdline_error() { echo "[cmdline-check] ERROR: $*" >&2; errors=$((errors + 1)); }

    case "${mode}" in
      config)
        if ! jq empty "${userconfigfile}" >/dev/null 2>&1; then
            _cmdline_error "user_config.json is not valid JSON"
            return 1
        fi
        usb_line="$(jq -r '.general.usb_line // empty' "${userconfigfile}")"
        sata_line="$(jq -r '.general.sata_line // empty' "${userconfigfile}")"

        for line in "${usb_line}" "${sata_line}"; do
            _cmdline_has_unsafe_plus "${line}" && _cmdline_error "literal '+' found outside syno_hw_version in a cmdline"
            for token in ${line}; do
                [[ "${token}" == *: ]] && _cmdline_error "non-kernel token '${token}' found in a cmdline"
            done
        done

        # Every non-empty extra_cmdline entry is owned by usb_line and must be
        # present exactly once with the same value.
        while IFS=$'\t' read -r key value; do
            [ -z "${value}" ] || [ "${value}" = "null" ] && continue
            count=$(_cmdline_key_count "${usb_line}" "${key}")
            [ "${count}" -eq 1 ] || _cmdline_error "extra_cmdline.${key} occurs ${count} times in general.usb_line"
            _cmdline_has_token "${usb_line}" "${key}=${value}" || _cmdline_error "extra_cmdline.${key} value differs from general.usb_line"
        done < <(jq -r '.extra_cmdline // {} | to_entries[] | "\(.key)\t\(.value)"' "${userconfigfile}")

        # Detect stale tokens for keys MSHELL itself manages.  Unknown manual
        # options are intentionally left alone.
        for key in ${managed_keys}; do
            if ! jq -e --arg k "${key}" '.extra_cmdline // {} | has($k)' "${userconfigfile}" >/dev/null 2>&1; then
                count=$(_cmdline_key_count "${usb_line}" "${key}")
                [ "${count}" -eq 0 ] || _cmdline_error "stale ${key}= token remains in general.usb_line"
            fi
        done

        netif="$(jq -r '.extra_cmdline.netif_num // empty' "${userconfigfile}")"
        mac_count="$(jq -r '[.extra_cmdline // {} | keys[]? | select(. as $k | ["mac1","mac2","mac3","mac4","mac5","mac6","mac7","mac8"] | index($k) != null)] | length' "${userconfigfile}")"
        if [ -n "${netif}" ] && [[ "${netif}" =~ ^[1-8]$ ]] && [ "${mac_count}" -ne "${netif}" ]; then
            _cmdline_error "netif_num=${netif}, but ${mac_count} MAC address keys are configured"
        fi

        sata_map="$(jq -r '.extra_cmdline.SataPortMap // empty' "${userconfigfile}")"
        disk_map="$(jq -r '.extra_cmdline.DiskIdxMap // empty' "${userconfigfile}")"
        { [ -n "${sata_map}" ] && [ -z "${disk_map}" ]; } || { [ -z "${sata_map}" ] && [ -n "${disk_map}" ]; } && \
            _cmdline_error "SataPortMap and DiskIdxMap must be set or cleared together"

        netconsole="$(jq -r '.extra_cmdline.netconsole // empty' "${userconfigfile}")"
        if [ -n "${netconsole}" ] && ! [[ "${netconsole}" =~ ^[0-9]+@[0-9.]+/[A-Za-z0-9_.:-]+,[0-9]+@[0-9.]+/([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$ ]]; then
            _cmdline_error "netconsole has an invalid format"
        fi

        satadom="$(for token in ${sata_line}; do [[ "${token}" == synoboot_satadom=* ]] && echo "${token#*=}"; done | head -1)"
        [ -z "${satadom}" ] || [[ "${satadom}" =~ ^[012]$ ]] || _cmdline_error "synoboot_satadom must be 0, 1, or 2"
        [ "$(_cmdline_key_count "${sata_line}" synoboot_satadom)" -le 1 ] || _cmdline_error "synoboot_satadom is duplicated in general.sata_line"

        i915mode="$(jq -r '.general.i915mode // "1"' "${userconfigfile}")"
        if [ "${i915mode}" = "0" ]; then
            [ "$(_cmdline_key_count "${usb_line}" i915.enable_psr)" -eq 1 ] || _cmdline_error "i915 PSR override is enabled but missing from usb_line"
            [ -z "${sata_line}" ] || [ "$(_cmdline_key_count "${sata_line}" i915.enable_psr)" -eq 1 ] || _cmdline_error "i915 PSR override is enabled but missing from sata_line"
        else
            [ "$(_cmdline_key_count "${usb_line}" i915.enable_psr)" -eq 0 ] || _cmdline_error "disabled i915 PSR override remains in usb_line"
            [ "$(_cmdline_key_count "${sata_line}" i915.enable_psr)" -eq 0 ] || _cmdline_error "disabled i915 PSR override remains in sata_line"
        fi
        ;;
      built)
        actual="${cfg}"
        [ -n "${actual}" ] || { _cmdline_error "builder produced an empty CMD_LINE"; return 1; }
        usb_line="$(jq -r '.general.usb_line // empty' "${userconfigfile}")"
        sata_line="$(jq -r '.general.sata_line // empty' "${userconfigfile}")"
        for token in ${usb_line}; do _cmdline_has_token "${actual}" "${token}" || _cmdline_error "built CMD_LINE misses USB token '${token}'"; done
        kmajor="${KVER:-$(jq -r '.general.kver // empty' "${userconfigfile}")}"; kmajor="${kmajor%%.*}"
        if [ "${BUS:-usb}" != "usb" ] && [ "${kmajor:-5}" -lt 5 ]; then
            for token in ${sata_line}; do _cmdline_has_token "${actual}" "${token}" || _cmdline_error "built CMD_LINE misses SATA token '${token}'"; done
        fi
        _cmdline_has_unsafe_plus "${actual}" && _cmdline_error "literal '+' found outside syno_hw_version in built CMD_LINE"
        ;;
      *) echo "[cmdline-check] ERROR: unknown validation mode: ${mode}" >&2; return 2 ;;
    esac

    if [ "${errors}" -eq 0 ]; then
        echo "[cmdline-check] ${mode}: PASS"
        return 0
    fi
    echo "[cmdline-check] ${mode}: FAILED (${errors} issue(s))" >&2
    return 1
}
    
function checkmachine() {

    if grep -q ^flags.*\ hypervisor\  /proc/cpuinfo; then
        MACHINE="VIRTUAL"
        HYPERVISOR=$(sudo dmesg | grep -i "Hypervisor detected" | awk '{print $5}')
        echo "Machine is $MACHINE Hypervisor=$HYPERVISOR"
    else
        MACHINE="NON-VIRTUAL"
    fi

    if [ $(lspci -nn | grep -ie "\[0107\]" | wc -l) -gt 0 ]; then
        echo "Found SAS HBAs, Restrict use of DT Models."
        HBADETECT="ON"
    else
        HBADETECT="OFF"    
    fi   
    
}

function check_github() {

    echo -n "Checking GitHub Access -> "
#    nslookup $gitdomain 2>&1 >/dev/null
    curl --insecure -L -s https://raw.githubusercontent.com/about.html -O 2>&1 >/dev/null

    if [ $? -eq 0 ]; then
        echo "OK"
    else
        cecho g "Error: GitHub is unavailable. Please try again later."
        exit 99
    fi

}

###############################################################################
# check for Sas module
function checkforsas() {

    local modalias="/lib/modules/$(uname -r)/modules.alias"
    sasmods="mpt3sas hpsa mvsas"
    for sasmodule in $sasmods
    do
        echo "Checking existense of $sasmodule"
        for sas in `grep -i $sasmodule "${modalias}" 2>/dev/null |grep pci|cut -d":" -f 2 | cut -c 6-9,15-18`
    do
        if [ `grep -i $sas /proc/bus/pci/devices |wc -l` -gt 0 ] ; then
            echo "  => $sasmodule, device found, block eudev mode" 
            BLOCK_EUDEV="Y"
        fi
    done
    done 
}

###############################################################################
# check Intel or AMD
function checkcpu() {

    # lscpu 대신 /proc/cpuinfo 를 직접 읽는다 - lscpu 는 util-linux 패키지가
    # 있어야 하는데, DSM 실기(SA6400/DSM 7.4.1 확인됨)에는 존재하지 않아
    # "lscpu: command not found" 로 두 grep 파이프가 항상 빈 결과가 되고,
    # 그 결과 CPU 세대와 무관하게 매번 CPU=AMD / AFTERHASWELL=OFF 로
    # 오판되는 문제가 있었다(MSHELL Manager 의 모델 선택 기능을 DSM 쪽에
    # 이식하며 실기 검증 중 발견). /proc/cpuinfo 는 lscpu 가 참조하는
    # 것과 같은 원천 데이터라 벤더/movbe 플래그를 동일하게 판별할 수
    # 있고, DSM 을 포함해 모든 리눅스 환경에 항상 존재한다.
    if grep -qi "GenuineIntel" /proc/cpuinfo 2>/dev/null; then
        CPU="INTEL"
    else
        #if [ $(awk -F':' '/^model name/ {print $2}' /proc/cpuinfo | uniq | sed -e 's/^[ \t]*//' | grep -e N36L -e N40L -e N54L | wc -l) -gt 0 ]; then
        #    CPU="HP"
        #    LDRMODE="JOT"
        #    writeConfigKey "general" "loadermode" "${LDRMODE}"
        #else
            CPU="AMD"
        #fi
    fi

    if grep -qw "movbe" /proc/cpuinfo 2>/dev/null; then
        AFTERHASWELL="ON"
    else
        AFTERHASWELL="OFF"
    fi

    if [ "$MACHINE" = "VIRTUAL" ] && [ "$HYPERVISOR" = "KVM" ]; then
        AFTERHASWELL="ON"
    fi

}

###############################################################################
# Get fastest url in list
# @ - url list
function _get_fastest() {
  local speedlist=""
  for I in $@; do
    speed=$(ping -c 1 -W 5 ${I} 2>/dev/null | awk '/time=/ {print $7}' | cut -d '=' -f 2)
    speedlist+="${I} ${speed:-999}\n"
  done
  fastest="$(echo -e "${speedlist}" | tr -s '\n' | sort -k2n | head -1 | awk '{print $1}')"
  echo "${fastest}"
}

function chkavail() {

    if [ $(df -h /mnt/${tcrppart} | grep mnt | awk '{print $4}' | grep G | wc -l) -gt 0 ]; then
        avail_str=$(df -h /mnt/${tcrppart} | grep mnt | awk '{print $4}' | sed -e 's/G//g' | cut -c 1-3)
        avail=$(echo "$avail_str 1000" | awk '{print $1 * $2}')
    else
        avail=$(df -h /mnt/${tcrppart} | grep mnt | awk '{print $4}' | sed -e 's/M//g' | cut -c 1-3)
    fi

    avail_num=$(($avail))
    
    echo "Avail space ${avail_num}M on /mnt/${tcrppart}"
}    

###############################################################################
# get bus of disk
# 1 - device path
function getBus() {
  if [ "${MSHELL_DOCKER_BUILDER:-0}" = "1" ]; then
    local docker_loop="${loaderdisk_raw:-${loaderdisk%p}}"
    docker_loop="${docker_loop#/dev/}"
    [[ "${docker_loop}" =~ ^loop[0-9]+$ ]] || {
      echo "[ERROR] Invalid Docker loop loader disk: ${docker_loop}" >&2
      return 1
    }
    loaderdisk_raw="${docker_loop}"
    loaderdisk="${docker_loop}p"
    # Preserve the loader's existing SATA-style bus behavior; only the
    # partition naming differs because a loop disk requires the `p` separator.
    BUS="sata"
    echo "${BUS}"
    return 0
  fi

  BUS=""
  # usb/ata(sata/ide)/scsi
  [ -z "${BUS}" ] && BUS=$(udevadm info --query property --name "${1}" 2>/dev/null | grep ID_BUS | cut -d= -f2 | sed 's/ata/sata/')
  # usb/sata(sata/ide)/nvme
  [ -z "${BUS}" ] && BUS=$(lsblk -dpno KNAME,TRAN 2>/dev/null | grep "${1} " | awk '{print $2}') #Spaces are intentional
  # usb/scsi(sata/ide)/virtio(scsi/virtio)/mmc/nvme/loop block
  [ -z "${BUS}" ] && BUS=$(lsblk -dpno KNAME,SUBSYSTEMS 2>/dev/null | grep "${1} " | awk '{print $2}' | awk -F':' '{print (NF>1) ? $2 : $0}') #Spaces are intentional
  # empty is block
  [ -z "${BUS}" ] && BUS="block"
  echo "${BUS}"

  [ "${BUS}" = "nvme" ] && [[ "${loaderdisk}" != *p ]] && loaderdisk="${loaderdisk}p"
  [ "${BUS}" = "mmc"  ] && [[ "${loaderdisk}" != *p ]] && loaderdisk="${loaderdisk}p"
  [ "${BUS}" = "block" ] && [[ "${loaderdisk}" != *p ]] && loaderdisk="${loaderdisk}p"

}

###############################################################################
# git clone redpill-load
function gitclone() {
    git clone -b master --single-branch --depth 1 --filter=blob:none https://github.com/PeterSuh-Q3/redpill-load.git
    # clone 실패(또는 부분 실패로 .git 없는 손상된 디렉터리)를 여기서
    # 바로 잡지 않으면, 뒤이은 모든 단계(bundled-exts.json 읽기, 확장
    # 다운로드, redpill.ko 복사 등)가 존재하지 않거나 손상된
    # redpill-load 를 전제로 계속 진행되다가 한참 뒤 전혀 무관해 보이는
    # 단계에서야 실패로 드러난다(실기에서 재현: clone 직후 디렉터리가
    # 지워진 상태로 "cp: cannot create regular file .../rp-lkm/..." 까지
    # 진행됨). clone 이 실패하면 즉시 중단한다.
    if [ $? -ne 0 ] || [ ! -d "/home/tc/redpill-load/.git" ]; then
        cecho r "Failed to clone redpill-load from GitHub. Check network connectivity and try again."
        exit 99
    fi
    patchredpillload
}

# menu.sh and gitclone() already clone redpill-load/master. Apply the
# detour-capable overlays in that checkout without fetching, resetting, or
# switching branches.
function prepareDetourBmi2Loader() {
    local repo="/home/tc/redpill-load" current branch
    if [ ! -d "${repo}/.git" ]; then
        (cd /home/tc && gitclone) || return 1
    fi
    [ -d "${repo}/.git" ] || { echo "[detourbmi2] redpill-load clone is missing" >&2; return 1; }
    branch="$(git -C "${repo}" branch --show-current)" || return 1
    [ "${branch}" = "master" ] || {
        echo "[detourbmi2] expected redpill-load/master, found ${branch:-detached}" >&2
        return 1
    }
    [ -s "${repo}/build-loader_t.sh" ] && [ -s "${repo}/ext-manager_t.sh" ] && [ -s "${repo}/config/pats_t.json" ] || {
        echo "[detourbmi2] detour-enabled loader files are missing" >&2
        return 1
    }
    if [ -f "${repo}/bundled-exts.json" ] && ! git -C "${repo}" diff --quiet -- bundled-exts.json; then
        jq -e 'type == "object"' "${repo}/bundled-exts.json" >/dev/null 2>&1 || {
            echo "[detourbmi2] invalid runtime bundled-exts.json" >&2
            return 1
        }
    else
        cp -f "${repo}/bundled-exts_t.json" "${repo}/bundled-exts.json" || return 1
    fi
    cp -f "${repo}/build-loader_t.sh" "${repo}/build-loader.sh" || return 1
    cp -f "${repo}/ext-manager_t.sh" "${repo}/ext-manager.sh" || return 1
    cp -f "${repo}/config/pats_t.json" "${repo}/config/pats.json" || return 1
    chmod +x "${repo}"/*.sh || return 1
    patchredpillload || return 1
    current="$(git -C "${repo}" rev-parse --short HEAD)" || return 1
    echo "[detourbmi2] using detour-enabled redpill-load master@${current}"
}

# Follow the public repository's latest non-prerelease release. No end-user
# credential is required; the pinned manifest and per-file SHA-256 checks
# remain mandatory, so changed asset sets fail closed until this pin is updated.
function detourBmi2FetchPublicAsset() {
    local filename="$1" destination="$2"
    local url="https://github.com/PeterSuh-Q3/redpill-load/releases/latest/download/${filename}"
    case "${filename}" in manifest.json|bzImage-*.gz) ;; *)
        echo "[detourbmi2] refusing unexpected public asset name: ${filename}" >&2
        return 1 ;;
    esac
    curl --insecure --silent --show-error --fail --location --connect-timeout 15 --max-time 300 \
        --retry 3 --retry-delay 2 --output "${destination}" "${url}"
}

function fetchDetourBmi2Asset() (
    local model="$1" platform="$2" release="$3" kernel="$4"
    local asset_root="/dev/shm/mshell-detourbmi2-${BASHPID}" manifest entry filename compressed_sha image_sha actual image_tmp
    mkdir -m 700 "${asset_root}" || return 1
    manifest="${asset_root}/manifest.json"
    image_tmp="${asset_root}/image.raw.tmp"
    trap 'rm -f "${image_tmp:-}"' EXIT HUP INT TERM

    if ! detourBmi2FetchPublicAsset manifest.json "${manifest}"; then
        echo "[detourbmi2] failed to download the public release manifest" >&2
        return 1
    fi
    actual="$(sha256sum "${manifest}" | awk '{print $1}')" || return 1
    [ "${actual}" = "${DETOURBMI2_MANIFEST_SHA256}" ] || {
        echo "[detourbmi2] manifest SHA-256 mismatch" >&2
        return 1
    }

    entry="$(jq -er --arg model "${model}" --arg platform "${platform}" --arg release "${release}" \
        --arg kernel "${kernel%+}+" \
        '[.assets[] | select(.model==$model and .platform==$platform and .dsm_release==$release and .kernel_release==$kernel)] | if length==1 then .[0] else error("no unique compatible asset") end | [.filename,.sha256,.image_sha256] | @tsv' "${manifest}")" || {
        echo "[detourbmi2] no unique asset for ${model}/${platform}/${release}/${kernel}" >&2
        return 1
    }
    IFS=$'\t' read -r filename compressed_sha image_sha <<< "${entry}"
    [[ "${filename}" =~ ^bzImage-${platform}-7\.[34]-5\.10\.55\.gz$ ]] && \
        [[ "${compressed_sha}" =~ ^[[:xdigit:]]{64}$ ]] && [[ "${image_sha}" =~ ^[[:xdigit:]]{64}$ ]] || {
            echo "[detourbmi2] asset manifest entry is malformed" >&2
            return 1
        }
    if ! detourBmi2FetchPublicAsset "${filename}" "${asset_root}/${filename}"; then
        echo "[detourbmi2] failed to download public release asset ${filename}" >&2
        return 1
    fi
    actual="$(sha256sum "${asset_root}/${filename}" | awk '{print $1}')" || return 1
    [ "${actual}" = "${compressed_sha}" ] || { echo "[detourbmi2] compressed asset SHA-256 mismatch" >&2; return 1; }
    gzip -t "${asset_root}/${filename}" || { echo "[detourbmi2] downloaded asset is not valid gzip" >&2; return 1; }
    gzip -dc "${asset_root}/${filename}" > "${image_tmp}" || return 1
    actual="$(sha256sum "${image_tmp}" | awk '{print $1}')" || return 1
    [ "${actual}" = "${image_sha}" ] || { echo "[detourbmi2] decompressed image SHA-256 mismatch" >&2; return 1; }
    rm -f "${image_tmp}"
    printf '%s\n' "${asset_root}"
)

# redpill-load의 brp_pack_cpiord()는 기본적으로 find/cpio stderr를 /dev/null로 버려서
# "Failed to repack flat ramdisk" 실패시 원인(디스크 공간부족/OOM 등)을 알 수 없다.
# 또한 rpt_download_remote()도 curl의 stderr를 캡처하지 않아, raw.githubusercontent.com
# 다운로드가 실패해도 DNS/연결/TLS/타임아웃 중 무엇이 원인인지 로그에 전혀 남지 않는다
# (152 실기에서 rpext-index.json 다운로드 반복 실패, 원인 불명 확인, 2026-07-19).
# /home/tc/redpill-load는 tmpfs 위에 매 빌드마다 새로 clone되므로, clone 직후 이
# 함수를 통해 로그가 남도록 패치한다 (원본 저장소를 직접 수정할 수 없어 로컬 패치).
function patchredpillload() {
    local f="${1:-/home/tc/redpill-load/include/file.sh}"
    [ -f "$f" ] || return 0

    # (1) cpio 리패킹 실패 원인 로그 캡처
    if ! grep -q 'cpio -o -H newc -R root:root 2>>/tmp/strerr.log' "$f"; then
        local cpio_line find_line
        cpio_line=$(grep -n 'cpio -o -H newc -R root:root 2>/dev/null 1> "\${1}")' "$f" | head -1 | cut -d: -f1)
        if [ -n "$cpio_line" ]; then
            find_line=$((cpio_line - 1))
            sed -i "${find_line}s|2>/dev/null|2>/tmp/strerr.log|" "$f"
            sed -i "${cpio_line}s|2>/dev/null|2>>/tmp/strerr.log|" "$f"
        fi
    fi

    # (2) 원격 다운로드 실패 원인(DNS/연결/TLS 소요시간, HTTP 코드, curl 에러메시지) 로그 캡처
    # 2026-07-22: 이 로그 캡처로 실제 원인이 curl의 -n(--netrc) 플래그였음을 발견
    # (152 실기, "eudev bundled extension" 다운로드가 ".netrc error: no such file"로
    # 매번 즉시 실패, http_code=000). ~/.netrc가 없는 diskless 환경에서 이 플래그는
    # 네트워크 시도 자체를 막는 명백한 버그라 -kns를 -ks로 수정(원본 redpill-load
    # include/file.sh도 동일하게 수정, 이 함수는 매 clone마다 통째로 줄을 치환하므로
    # 여기 하드코딩된 값도 함께 고쳐야 함).
    if ! grep -q 'curl-diag' "$f"; then
        local dl_line indent newline
        dl_line=$(grep -n -- '--progress-bar --retry 5 --output' "$f" | head -1 | cut -d: -f1)
        if [ -n "$dl_line" ]; then
            indent=$(sed -n "${dl_line}p" "$f" | sed 's/[^ ].*//')
            newline=$(cat <<EOF
${indent}out=\$("\${CURL_PATH}" -ks --location --fail --retry 5 --output "\${2}" --write-out ' [curl-diag] http_code=%{http_code} dns=%{time_namelookup}s connect=%{time_connect}s tls=%{time_appconnect}s total=%{time_total}s errormsg=%{errormsg} url=%{url_effective}' "\${1}" 2>&1)
EOF
)
            awk -v n="$dl_line" -v repl="$newline" 'NR==n{print repl; next} {print}' "$f" > "${f}.tmp" && mv "${f}.tmp" "$f"
        fi
    fi

    # Keep the Alpine-specific retry policy after preparing the test checkout.
    if is_alpine; then
        sed -i 's/--retry 5 /--retry 8 --retry-delay 3 --retry-all-errors /g' "$f"
    fi
}

function gitdownload() {

    cd /home/tc
    git config --global http.sslVerify false    
    if [ "${rploaderver}" = "${DETOURBMI2_TEST_VERSION}" ] && [ -f /tmp/test_mode ]; then
        # Test mode uses the master checkout already prepared by menu.sh.
        prepareDetourBmi2Loader
        return $?
    fi
    if [ -d "/home/tc/redpill-load" ]; then
        cecho y "Loader sources already downloaded, pulling latest"
        cd /home/tc/redpill-load
        if ! git pull; then
           cd /home/tc
           if ! resetRedpillCheckout update; then
               echo "[ERROR] Unable to update loader sources; existing checkout was retained." >&2
               return 1
           fi
        fi   
        cd /home/tc
    else
        gitclone
    fi
    
}

function _pat_process() {

  PATURL="${URL}"
  PAT_FILE="${SYNOMODEL}.pat"
  PAT_PATH="${patfile}"
  #mirrors=("global.synologydownload.com" "global.download.synology.com" "cndl.synology.cn")
  mirrors=("global.synologydownload.com" "global.download.synology.com")

  fastest=$(_get_fastest "${mirrors[@]}")
  echo "fastest = " "${fastest}"
  mirror="$(echo ${PATURL} | sed 's|^http[s]*://\([^/]*\).*|\1|')"
  echo "mirror = " "${mirror}"
  if echo "${mirrors[@]}" | grep -wq "${mirror}" && [ "${mirror}" != "${fastest}" ]; then
      echo "Based on the current network situation, switch to ${fastest} mirror to downloading."
      PATURL="$(echo ${PATURL} | sed "s/${mirror}/${fastest}/")"
  fi

  # Discover remote file size
  echo "BUS type = ${BUS} (Discover remote file size)"

  if [[ $BIOS_CNT -eq 1 ]] && [ "$FRKRNL" = "YES" ]; then
      msgnormal "Skip Checking Pat files on xTCRP with Synoboot Injected."
  else
      if [ "${BUS}" != "block"  ]; then
          SPACELEFT=$(df --block-size=1 | awk '/'${loaderdisk}'3/{print $4}') # Check disk space left
          FILESIZE=$(curl -k -sLI "${PATURL}" | grep -i Content-Length | awk '{print$2}')
    
          FILESIZE=$(echo "${FILESIZE}" | tr -d '\r')
          SPACELEFT=$(echo "${SPACELEFT}" | tr -d '\r')
    
          FILESIZE_FORMATTED=$(printf "%'d" "${FILESIZE}")
          SPACELEFT_FORMATTED=$(printf "%'d" "${SPACELEFT}")
          FILESIZE_MB=$((FILESIZE / 1024 / 1024))
          SPACELEFT_MB=$((SPACELEFT / 1024 / 1024))    
        
          echo "FILESIZE  = ${FILESIZE_FORMATTED} bytes (${FILESIZE_MB} MB)"
          echo "SPACELEFT = ${SPACELEFT_FORMATTED} bytes (${SPACELEFT_MB} MB)"
        
          if [ 0${FILESIZE} -ge 0${SPACELEFT} ]; then
              # No disk space to download, change it to RAMDISK
              echo "No adequate space on ${local_cache} to download file into cache folder, clean up PAT file now ....."
              sudo sh -c "$([ "$FRKRNL" = "NO" ] && echo "sudo ")rm -vf $(ls -t "${local_cache}"/*.pat | head -n 1)"
          fi
      fi
  fi    
  
  echo "PATURL = " "${PATURL}"
  STATUS=$(sudo curl -k -w "%{http_code}" -L "${PATURL}" -o "${PAT_PATH}" --progress-bar)
  if [ $? -ne 0 -o ${STATUS} -ne 200 ]; then
      sudo rm -f "${PAT_PATH}"
      echo "Check internet or cache disk space.\nError: ${STATUS}"
      exit 99
  fi

}

function setnetwork() {

    if [ -f /opt/eth*.sh ] && [ "$(grep dhcp /opt/eth*.sh | wc -l)" -eq 0 ]; then

        ipset="static"
        ipgw="$(route | grep default | head -1 | awk '{print $2}')"
        ipprefix="$(grep /sbin/ifconfig /opt/eth*.sh | head -1 | awk '{print "ipcalc -p " $3 " " $5 }' | sh - | awk -F= '{print $2}')"
        myip="$(grep /sbin/ifconfig /opt/eth*.sh | head -1 | awk '{print $3 }')"
        ipaddr="${myip}/${ipprefix}"
        ipgw="$(grep route /opt/eth*.sh | head -1 | awk '{print  $5 }')"
        ipdns="$(grep nameserver /opt/eth*.sh | head -1 | awk '{print  $3 }')"
        ipproxy="$(env | grep -i http | awk -F= '{print $2}' | uniq)"

        for field in ipset ipaddr ipgw ipdns ipproxy; do
            jsonfile=$(jq ".ipsettings+={\"$field\":\"${!field}\"}" "$userconfigfile") || return 1
            write_user_config_json "$userconfigfile" "$jsonfile" || return 1
        done

    fi

}

function check_r8168_once() {
    if [ "$R8168_DETECTED" != "Y" ] && [[ "$DRIVER" == r816* ]]; then
        R8168_YN="Y"
        R8168_DETECTED="Y"
    elif [ "$R8168_DETECTED" != "Y" ]; then
        R8168_YN="N"
    fi
}

function monitor_static_address() {
    local iface="$1" addr="$2" cfg="${userconfigfile:-/home/tc/user_config.json}"
    [ -n "$addr" ] && [ -r "$cfg" ] || return 1
    jq -e --arg iface "$iface" --arg addr "$addr" '
        (if (.ipsettings | type) == "array" then .ipsettings
         elif (.ipsettings | type) == "object" then [.ipsettings]
         else [] end)
        | any(.[]; type == "object" and (.ipset // "static") == "static"
          and (.ipiface // "") == $iface
          and ((.ipaddr // "") | split("/")[0]) == $addr)
    ' "$cfg" >/dev/null 2>&1
}

function monitor_ip_label() {
    local iface="$1" addr="$2"
    [ -n "$addr" ] || return 0
    if monitor_static_address "$iface" "$addr"; then
        printf '%s (Static)' "$addr"
    else
        printf '%s (Dynamic)' "$addr"
    fi
}

function getip() {
    ethdevs=$(ls /sys/class/net/ | grep eth || true)
    for eth in $ethdevs; do 
        DRIVER=$(ls -ld /sys/class/net/${eth}/device/driver 2>/dev/null | awk -F '/' '{print $NF}')
        if [ $(ls -l /sys/class/net/${eth}/device | grep "0000:" | wc -l) -gt 0 ]; then
            BUSID=$(ls -ld /sys/class/net/${eth}/device 2>/dev/null | awk -F '0000:' '{print $NF}')
        else
            BUSID=""
        fi
        IP="$(/sbin/ifconfig ${eth} | grep inet | awk '{print $2}' | awk -F \: '{print $2}')"
        HWADDR="$(/sbin/ifconfig ${eth} | grep HWaddr | awk '{print $5}')"
        if [ -f /sys/class/net/${eth}/device/vendor ] && [ -f /sys/class/net/${eth}/device/device ]; then
            VENDOR=$(cat /sys/class/net/${eth}/device/vendor | sed 's/0x//')
            DEVICE=$(cat /sys/class/net/${eth}/device/device | sed 's/0x//')
            if [ ! -z "${VENDOR}" ] && [ ! -z "${DEVICE}" ]; then
                MATCHDRIVER=$(echo "$(matchpciidmodule ${VENDOR} ${DEVICE})")
                if [ ! -z "${MATCHDRIVER}" ]; then
                    if [ "${MATCHDRIVER}" != "${DRIVER}" ]; then
                        DRIVER=${MATCHDRIVER}
                    fi
                fi
            fi    
        fi    
        check_r8168_once
        local ip_label="${IP}"
        if [ "${1:-}" = "monitor" ] && [ -n "$IP" ]; then
            ip_label=$(monitor_ip_label "$eth" "$IP")
        fi
        echo "IP Addr : $(msgnormal "${ip_label}"), ${HWADDR}, ${BUSID}, ${eth} (${DRIVER})"
    done
}

function listpci() {

    lspci -n | while read line; do

        bus="$(echo $line | cut -c 1-7)"
        class="$(echo $line | cut -c 9-12)"
        vendor="$(echo $line | cut -c 15-18)"
        device="$(echo $line | cut -c 20-23)"

        #echo "PCI : $bus Class : $class Vendor: $vendor Device: $device"
        case $class in
#        0100)
#            echo "Found SCSI Controller : pciid ${vendor}d0000${device}  Required Extension : $(matchpciidmodule ${vendor} ${device})"
#            ;;
#        0106)
#            echo "Found SATA Controller : pciid ${vendor}d0000${device}  Required Extension : $(matchpciidmodule ${vendor} ${device})"
#            ;;
#        0101)
#            echo "Found IDE Controller : pciid ${vendor}d0000${device}  Required Extension : $(matchpciidmodule ${vendor} ${device})"
#            ;;
        0104)
            msgnormal "RAID bus Controller : Required Extension : $(matchpciidmodule ${vendor} ${device})"
            echo `lspci -nn |grep ${vendor}:${device}|awk 'match($0,/0104/) {print substr($0,RSTART+7,100)}'`| sed 's/\['"$vendor:$device"'\]//' | sed 's/(rev 05)//'
            ;;
        0107)
            msgnormal "SAS Controller : Required Extension : $(matchpciidmodule ${vendor} ${device})"
            echo `lspci -nn |grep ${vendor}:${device}|awk 'match($0,/0107/) {print substr($0,RSTART+7,100)}'`| sed 's/\['"$vendor:$device"'\]//' | sed 's/(rev 03)//'
            ;;
#        0200)
#            msgnormal "Ethernet Interface : Required Extension : $(matchpciidmodule ${vendor} ${device})"
#            ;;
#        0680)
#            msgnormal "Ethernet Interface : Required Extension : $(matchpciidmodule ${vendor} ${device})"
#            ;;
#        0300)
#            echo "Found VGA Controller : pciid ${vendor}d0000${device}  Required Extension : $(matchpciidmodule ${vendor} ${device})"
#            ;;
#        0c04)
#            echo "Found Fibre Channel Controller : pciid ${vendor}d0000${device}  Required Extension : $(matchpciidmodule ${vendor} ${device})"
#            ;;
        esac
    done

}

function monitor_md0_snapshot() {
    local snapshot="$1" roots="" member="" assembled=0 mounted=0 mount_dir="" version_file=""
    local detail="" product="" build="" update="" raid_level="" raid_state="" raid_total="" raid_active="" raid_failed="" raid_members="" dsm_model="Unknown" synoinfo_file="" fs_available=""
    local read_dev=/dev/md0 member_view=0 member_uuid="" array_uuid="" matched_members=0 candidate_uuid="" candidate_array_uuid="" candidate_type="" fs_type="" mount_options=""

    : > "${snapshot}" || return 1
    if [ ! -b /dev/md0 ]; then
        roots="$(findDSMRoot)"
    fi
    if ! command -v mdadm >/dev/null 2>&1; then
        printf 'Model / DSM:\t\t%s / mdadm unavailable\n' "${dsm_model}" > "${snapshot}"
        return 0
    fi

    # The menu's open_md0() recreates the array and changes ext4 features;
    # monitoring must not make either modification.
    if [ ! -b /dev/md0 ]; then
        if [ -z "${roots}" ]; then
            printf 'Model / DSM:\t\t%s / md0 not found\n' "${dsm_model}" > "${snapshot}"
            return 0
        fi
        for member in ${roots}; do
            case "${member}" in /dev/*) [ -b "${member}" ] || { printf 'Model / DSM:\t\t%s / md0 member unavailable\n' "${dsm_model}" > "${snapshot}"; return 0; } ;;
                *) printf 'Model / DSM:\t\t%s / invalid md0 member\n' "${dsm_model}" > "${snapshot}"; return 0 ;;
            esac
        done
        if ! sudo mdadm --assemble --readonly --run /dev/md0 ${roots} >/dev/null 2>&1; then
            # Some Synology 0.90 RAID1 members expose ext4 at offset zero even
            # though this mdadm cannot assemble them. Read one mirror directly,
            # but never claim the unassembled RAID is healthy.
            for member in ${roots}; do
                candidate_type="$(sudo blkid -p -s TYPE -o value "${member}" 2>/dev/null)"
                candidate_array_uuid="$(sudo blkid -p -s UUID -o value "${member}" 2>/dev/null)"
                fs_type="$(sudo blkid -p -O 0 -S 4096 -s TYPE -o value "${member}" 2>/dev/null)"
                candidate_uuid="$(sudo blkid -p -O 0 -S 4096 -s UUID -o value "${member}" 2>/dev/null)"
                [ "${candidate_type}" = linux_raid_member ] && [ -n "${candidate_array_uuid}" ] && [ "${fs_type}" = ext4 ] && [ -n "${candidate_uuid}" ] || continue
                if [ -z "${member_uuid}" ]; then
                    member_uuid="${candidate_uuid}"
                    array_uuid="${candidate_array_uuid}"
                    read_dev="${member}"
                fi
                if [ "${member_uuid}" = "${candidate_uuid}" ] && [ "${array_uuid}" = "${candidate_array_uuid}" ]; then
                    matched_members=$((matched_members + 1))
                    raid_members="${raid_members}${raid_members:+, }${member#/dev/}"
                fi
            done
            if [ "${matched_members}" -eq 0 ]; then
                printf 'Model / DSM:\t\t%s / md0 assembly unavailable\n' "${dsm_model}" > "${snapshot}"
                return 0
            fi
            member_view=1
        else
            assembled=1
        fi
    fi

    if [ "${member_view}" -eq 0 ]; then
        detail="$(sudo mdadm --detail /dev/md0 2>/dev/null)"
        raid_level="$(printf '%s\n' "${detail}" | awk -F: '/^[[:space:]]*Raid Level[[:space:]]*:/ {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}')"
        raid_state="$(printf '%s\n' "${detail}" | awk -F: '/^[[:space:]]*State[[:space:]]*:/ {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}')"
        raid_total="$(printf '%s\n' "${detail}" | awk -F: '/^[[:space:]]*Raid Devices[[:space:]]*:/ {print $2+0; exit}')"
        raid_active="$(printf '%s\n' "${detail}" | awk -F: '/^[[:space:]]*Active Devices[[:space:]]*:/ {print $2+0; exit}')"
        raid_failed="$(printf '%s\n' "${detail}" | awk -F: '/^[[:space:]]*Failed Devices[[:space:]]*:/ {print $2+0; exit}')"
        raid_members="$(printf '%s\n' "${detail}" | awk '$NF ~ /^\/dev\// {sub(/^\/dev\//, "", $NF); printf "%s%s", (n++ ? ", " : ""), $NF}')"
    fi

    # Reuse an existing mount without taking ownership of it.  Otherwise,
    # mount only long enough to read VERSION and then release our mount.
    mount_dir="$(mount | awk -v d="${read_dev}" '$1 == d {print $3; exit}')"
    if [ -z "${mount_dir}" ]; then
        mount_dir="$(mktemp -d /tmp/mshell-monitor-md0.XXXXXX)" || {
            [ "${assembled}" -eq 1 ] && sudo mdadm --stop /dev/md0 >/dev/null 2>&1
            return 1
        }
        fs_type="$(sudo blkid -o value -s TYPE "${read_dev}" 2>/dev/null)"
        [ "${member_view}" -eq 1 ] && fs_type=ext4
        mount_options=ro
        [ "${fs_type}" = ext4 ] && mount_options=ro,noload
        if sudo mount -t "${fs_type:-ext4}" -o "${mount_options}" "${read_dev}" "${mount_dir}" 2>/dev/null; then
            mounted=1
        fi
    fi

    if [ "${mounted}" -eq 1 ] || mount | awk -v d="${read_dev}" -v p="${mount_dir}" '$1 == d && $3 == p {found=1} END {exit !found}'; then
        # df available excludes ext4 reserved blocks. Keep this separate from
        # partition size and filesystem size; those are not free space.
        fs_available="$(df -Pk "${mount_dir}" 2>/dev/null | awk 'NR==2 && $4 ~ /^[0-9]+$/ {print $4}')"
        # Read the model from DSM's defaults file only. The runtime
        # /etc/synoinfo.conf can contain a transient/overridden model name.
        synoinfo_file="${mount_dir}/etc.defaults/synoinfo.conf"
        if [ -r "${synoinfo_file}" ]; then
            dsm_model="$(awk -F= '$1 == "upnpmodelname" {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); gsub(/^"|"$/, "", $2); print $2; exit}' "${synoinfo_file}")"
        fi
        for version_file in "${mount_dir}/etc/VERSION" "${mount_dir}/etc.defaults/VERSION"; do
            [ -r "${version_file}" ] && break
        done
        if [ -r "${version_file}" ]; then
            product="$(awk -F= '$1 == "productversion" {gsub(/"/, "", $2); print $2; exit}' "${version_file}")"
            build="$(awk -F= '$1 == "buildnumber" {gsub(/"/, "", $2); print $2; exit}' "${version_file}")"
            update="$(awk -F= '$1 == "smallfixnumber" {gsub(/"/, "", $2); print $2; exit}' "${version_file}")"
            if [ -n "${product}" ]; then
                printf 'Model / DSM:\t\t%s / %s' "${dsm_model}" "${product}" > "${snapshot}"
                [ -n "${build}" ] && printf -- '-%s' "${build}" >> "${snapshot}"
                case "${update}" in ''|0) ;; *) printf ' Update %s' "${update}" >> "${snapshot}" ;; esac
                printf '\n' >> "${snapshot}"
            fi
        fi
    fi
    [ -s "${snapshot}" ] || printf 'Model / DSM:\t\t%s / version unavailable\n' "${dsm_model}" > "${snapshot}"
    if [ -n "${fs_available:-}" ]; then
        printf 'md0 available:\t\t%s MiB\n' "$((fs_available / 1024))" >> "${snapshot}"
    fi
    if [ "${member_view}" -eq 1 ]; then
        printf 'md0 RAID:\t\tRAID1, state unverified (%s)\n' "${raid_members}" >> "${snapshot}"
    elif [ -n "${raid_level}" ]; then
        printf 'md0 RAID:\t\t%s, %s, active %s/%s, failed %s' \
            "${raid_level}" "${raid_state:-unknown}" "${raid_active:-?}" "${raid_total:-?}" "${raid_failed:-?}" >> "${snapshot}"
        [ -n "${raid_members}" ] && printf ' (%s)' "${raid_members}" >> "${snapshot}"
        printf '\n' >> "${snapshot}"
    fi

    [ "${mounted}" -eq 1 ] && sudo umount "${mount_dir}" >/dev/null 2>&1
    if [ -d "${mount_dir}" ] && [ "${mount_dir#/tmp/mshell-monitor-md0.}" != "${mount_dir}" ]; then
        rmdir "${mount_dir}" 2>/dev/null
    fi
    [ "${assembled}" -eq 1 ] && sudo mdadm --stop /dev/md0 >/dev/null 2>&1
    return 0
}

function warnLowMd0Space() {
    local snapshot available
    snapshot="$(mktemp /tmp/mshell-md0-space.XXXXXX)" || return 0
    monitor_md0_snapshot "${snapshot}"
    available="$(awk '/^md0 available:/ && $3 ~ /^[0-9]+$/ {print $3; exit}' "${snapshot}")"
    rm -f "${snapshot}"
    if [ -n "${available}" ] && [ "${available}" -lt 750 ]; then
        msgwarning "[md0] Only ${available} MiB available on the DSM system partition. DSM installation may fail; free at least 750 MiB before installing."
    fi
    return 0
}

function monitor() {

    getloaderdisk
    if [ -z "${loaderdisk}" ]; then
        echo "Not Supported Loader BUS Type, program Exit!!!"
        exit 99
    fi

    getBus "${loaderdisk}" 

    ensure_loader_partitions_mounted

    # Connect once per monitor launch; the worker owns its own lock and runs
    # outside the refresh loop so rendering never restarts DHCP or WPA.
    if is_alpine && [ -r "$userconfigfile" ] && [ -f /home/tc/tools/alpine-wifi-monitor.sh ] && jq -e '.wifi != null' "$userconfigfile" >/dev/null 2>&1; then
        sudo -n /bin/sh /home/tc/tools/alpine-wifi-monitor.sh start "$userconfigfile" >/dev/null 2>&1 &
    fi

    local md0_snapshot
    md0_snapshot="$(mktemp /tmp/mshell-monitor-info.XXXXXX)" || return 1
    monitor_md0_snapshot "${md0_snapshot}"

    HYPERVISOR=$(sudo dmesg | grep -i "Hypervisor detected" | awk '{print $5}')

    while true; do
        clear
        echo -e "-------------------------------System Information----------------------------"
        echo -e "Hostname:\t\t"$(hostname) 
        echo -e "uptime:\t\t\t"$(uptime | awk '{print $3}' | sed 's/,//')" min"
        local board_vendor board_name board_version board_serial
        board_vendor="$(cat /sys/class/dmi/id/board_vendor 2>/dev/null)"
        board_name="$(cat /sys/class/dmi/id/board_name 2>/dev/null)"
        board_version="$(cat /sys/class/dmi/id/board_version 2>/dev/null)"
        board_serial="$(sudo cat /sys/class/dmi/id/board_serial 2>/dev/null)"
        case "${board_vendor}" in ''|[Nn][Oo][Nn][Ee]) ;; *) echo -e "Board Manufacturer:\t${board_vendor}" ;; esac
        case "${board_name}" in ''|[Nn][Oo][Nn][Ee]) ;; *) echo -e "Board Name:\t\t${board_name}" ;; esac
        case "${board_version}" in ''|[Nn][Oo][Nn][Ee]) ;; *) echo -e "Board Version:\t\t${board_version}" ;; esac
        case "${board_serial}" in ''|[Nn][Oo][Nn][Ee]) ;; *) echo -e "Board Serial Number:\t${board_serial}" ;; esac
        echo -e "Operating System:\t"$(grep PRETTY_NAME /etc/os-release | awk -F \= '{print $2}')
        echo -e "Kernel:\t\t\t"$(uname -r)
        echo -e "Processor Name:\t\t"$(awk -F':' '/^model name/ {print $2}' /proc/cpuinfo | uniq | sed -e 's/^[ \t]*//')
        echo -e "Machine Type:\t\t"$(
            vserver=$(lscpu | grep Hypervisor | wc -l)
            [ $vserver -gt 0 ] && echo -e "VM (${HYPERVISOR})\n" || echo -e "Physical\n"
            [ -d /sys/firmware/efi ] && echo ": EFI" || echo ": LEGACY(CSM,BIOS)"
        ) 
        msgnormal "CPU Threads:\t\t"$(nproc)
        echo -e "Current Date Time:\t"$(date)
        #msgnormal "System Main IP:\t\t"$(/sbin/ifconfig | grep inet | grep -v 127.0.0.1 | awk '{print $2}' | awk -F \: '{print $2}' | tr '\n' ',' | sed 's#,$##')
        getip monitor
        if is_alpine && [ -f /home/tc/tools/alpine-wifi-monitor.sh ]; then
            /bin/sh /home/tc/tools/alpine-wifi-monitor.sh status "$userconfigfile"
        fi
        listpci
        # Match FRIEND boot.sh: show every VGA-class (PCI class 0300) device.
        GPU_NUM=0
        while IFS= read -r GPU_ITEM; do
            [ -z "${GPU_ITEM}" ] && continue
            GPU_NUM=$((GPU_NUM + 1))
            printf 'GPU %s: ' "${GPU_NUM}"
            msgnormal "${GPU_ITEM}"
        done <<GPU_LIST
$(lspci -nn 2>/dev/null | sed -n 's/.*\[0300\]: //p')
GPU_LIST
        if [ "${GPU_NUM}" -eq 0 ]; then
            printf 'GPU: '
            msgnormal "N/A"
        fi
        echo -e "-------------------------------Loader boot entries---------------------------"
        grep -i menuentry /mnt/${loaderdisk}1/boot/grub/grub.cfg | awk -F \' '{print $2}'
        echo -e "-------------------------------Installed DSM / md0 RAID----------------------"
        cat "${md0_snapshot}"
        echo -e "-------------------------------CPU / Memory----------------------------------"
        msgnormal "Total Memory (MB):\t"$(cat /proc/meminfo |grep MemTotal | awk '{printf("%.2f"), $2/1000}')
        free | awk '/^Swap:/ && $2 > 0 {printf "Swap Usage:\t\t%.2f%%\n", $3/$2*100}'
        echo -e "Ramdisk Size (/):\t"$(df -h / | awk 'NR==2{print $2}')
        echo -e "Ramdisk Usage (/):\t"$(df -h / | awk 'NR==2{printf "%s (%s)", $3, $5}')
        echo -e "CPU Usage:\t\t"$(cat /proc/stat | awk '/cpu/{printf("%.2f%\n"), ($2+$4)*100/($2+$4+$5)}' | awk '{print $0}' | head -1)
        echo -e "-------------------------------Disk Usage >80%-------------------------------"
        df -Ph /mnt/${loaderdisk}1 /mnt/${loaderdisk}2 /mnt/${loaderdisk}3

        echo "Press ctrl-c to exit"
        sleep 10
    done

}

function savesession() {

    lastsessiondir="/mnt/${tcrppart}/lastsession"

    echo -n "Saving user session for future use. "

    [ ! -d "${lastsessiondir}" ] && sudo mkdir -p "${lastsessiondir}"

    echo -n "Saving current extensions "

    if [ "$FRKRNL" = "NO" ]; then
        # Partition 3 is mounted with root-owned vfat permissions.  Build the
        # list in /tmp first, then let sudo perform the destination write.
        # A shell redirect after a sudo command is still performed by tc.
        _extensions_tmp="$(mktemp /tmp/mshell-extensions.XXXXXX)" || return 1
        if ! cat /home/tc/redpill-load/custom/extensions/*/*json | jq '.url' > "${_extensions_tmp}"; then
            rm -f "${_extensions_tmp}"
            echo " -> FAILED"
            return 1
        fi
        if ! sudo dd if="${_extensions_tmp}" of="${lastsessiondir}/extensions.list" conv=fsync status=none; then
            rm -f "${_extensions_tmp}"
            echo " -> FAILED"
            return 1
        fi
        rm -f "${_extensions_tmp}"
    else
        echo
    fi

    [ -f ${lastsessiondir}/extensions.list ] && echo " -> OK !"

    echo -n "Saving current user_config.json "

    if ! sudo dd if=/home/tc/user_config.json of="${lastsessiondir}/user_config.json" conv=fsync status=none; then
        echo " -> FAILED"
        return 1
    fi
    [ -f ${lastsessiondir}/user_config.json ] && echo " -> OK !"

}

function copyextractor() {
    local_cache="/mnt/${tcrppart}/auxfiles"
    sudo mkdir -p "${local_cache}/extractor" || return 1
    local synoxtract="/home/tc/synoxtract"
    local synoxtract_url="https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/${build}/extractor-new/synoxtract"
    local expected_sha="66503d9d61e99cd2534e6ab39b880c83d5466322ea294efb700e9ac2e90cbe90"
    if [ ! -x "${synoxtract}" ] || [ "$(sha256sum "${synoxtract}" 2>/dev/null | awk '{print $1}')" != "${expected_sha}" ]; then
        local temp_synoxtract="${synoxtract}.download"
        rm -f "${temp_synoxtract}"
        curl -kLf --retry 3 --progress-bar "${synoxtract_url}" -o "${temp_synoxtract}" || { rm -f "${temp_synoxtract}"; return 1; }
        [ "$(sha256sum "${temp_synoxtract}" | awk '{print $1}')" = "${expected_sha}" ] || { rm -f "${temp_synoxtract}"; echo "[SynoXtract] SHA-256 mismatch" >&2; return 1; }
        chmod 755 "${temp_synoxtract}" && mv -f "${temp_synoxtract}" "${synoxtract}" || return 1
    fi
    sudo cp -f "${synoxtract}" "${local_cache}/extractor/synoxtract" || return 1
    sudo chmod 755 "${local_cache}/extractor/synoxtract"
}

function downloadextractor() {
    st "extractor" "SynoXtract" "SynoXtract ready"
    [ "${BUS}" != "block" ] && log_build_step "SynoXtract" 3 12
    copyextractor || { echo "[SynoXtract] download or verification failed" >&2; return 99; }
    echo "[SynoXtract] verified static extractor ready: $(sha256sum /home/tc/synoxtract | awk '{print $1}')"
}

function run_synoxtract() {
    local pat="$1" outdir="$2" backend="${MSHELL_SYNOXTRACT_BACKEND:-auto}" args=()
    shift 2
    args=("$@")
    # The disk BUS describes the loader medium, not the environment in which
    # SynoXtract should run. Prefer the bundled static binary inside MSHELL's
    # Docker rebuilder, even when its mapped loader image reports BUS=block.
    # Callers may explicitly select a backend when running in another container.
    case "${backend}" in
      auto)
        if [ "${MSHELL_DOCKER_BUILDER:-0}" = "1" ]; then
            backend="native"
        elif [ "${BUS}" = "block" ]; then
            backend="docker"
        else
            backend="native"
        fi
        ;;
      native|docker) ;;
      *) echo "[SynoXtract] Invalid backend: ${backend}" >&2; return 1 ;;
    esac
    if [ "${backend}" = "docker" ]; then
        local data_dir="$HOME/data" host_pat host_out
        mkdir -p "${data_dir}/in" "${data_dir}/out"
        host_pat="${data_dir}/in/$(basename "${pat}")"
        cp -f "${pat}" "${host_pat}" || return 1
        rm -rf "${data_dir}/out"/*
        local command
        if [ "${args[0]:-}" = "-l" ]; then
            command="/tools/synoxtract -i '/data/in/$(basename "${pat}")' -l"
        else
            command="/tools/synoxtract -i '/data/in/$(basename "${pat}")' -d /data/out ${args[*]}"
        fi
        sudo docker run --rm --platform linux/amd64 --entrypoint /bin/bash \
          -v "${data_dir}:/data" -v "/home/tc/synoxtract:/tools/synoxtract:ro" \
          dante90/syno-compiler:7.4 -lc "${command}" || return 1
        [ "${args[0]:-}" = "-l" ] && return 0
        sudo rsync -a --remove-source-files "${data_dir}/out/" "${outdir}/" || return 1
        return 0
    fi
    if [ "${args[0]:-}" = "-l" ]; then
        sudo /home/tc/synoxtract -i "${pat}" -l
    else
        sudo /home/tc/synoxtract -i "${pat}" -d "${outdir}" "${args[@]}"
    fi
}

function prepare_synology_smallfix_modules() {
    [ "$(readConfigKey general synology_module_restore)" = "true" ] || return 0
    local base_release="${productversion}-${buildnumber}" api_json updates update_no archive_page pat_url update_pat list_file entry layer_dir content_file module_list layer_tar model_file update_info expected_update=1 synology_platform="${ORIGIN_PLATFORM}"
    local model_token="$(printf '%s' "${MODEL}" | tr '[:upper:]' '[:lower:]' | sed 's/+/%2B/g')" base_info_dir="/dev/shm/hda1-base-info" base_unique base_model base_magic
    local bundle="/dev/shm/hda1-smallfix" snapshot_dir base_list base_module_list base_extract u0_sha256 snapshot_file base_file relpath delta_dir changed_list delete_list layer_sha delete_sha
    if [ -z "${productversion}" ] || [ -z "${buildnumber}" ]; then
        local base_version_file="/dev/shm/hda1-base-VERSION" magic
        magic="$(od -An -tx1 -N6 /dev/shm/hda1.tgz 2>/dev/null | tr -d ' \n')"
        case "${magic}" in
          fd377a585a00) tar -xJOf /dev/shm/hda1.tgz etc.defaults/VERSION > "${base_version_file}" 2>/dev/null ;;
          1f8b*) tar -xzOf /dev/shm/hda1.tgz etc.defaults/VERSION > "${base_version_file}" 2>/dev/null ;;
          *) return 99 ;;
        esac
        productversion="$(awk -F= '$1=="productversion" {gsub(/["\r]/,"",$2);print $2;exit}' "${base_version_file}")"
        buildnumber="$(awk -F= '$1=="buildnumber" {gsub(/["\r]/,"",$2);print $2;exit}' "${base_version_file}")"
        rm -f "${base_version_file}"
    fi
    [ -n "${productversion}" ] && [ -n "${buildnumber}" ] || { echo "[synology-module-restore] DSM release fields unavailable" >&2; return 99; }
    [ -n "${synology_platform}" ] || { echo "[synology-module-restore] DSM platform identity unavailable" >&2; return 99; }
    base_release="${productversion}-${buildnumber}"
    rm -rf "${bundle}.new"
    mkdir -p "${bundle}.new" || return 99
    base_magic="$(od -An -tx1 -N6 /dev/shm/hda1.tgz 2>/dev/null | tr -d ' \n')"
    mkdir -p "${base_info_dir}"
    case "${base_magic}" in
      fd377a585a00) tar -xJOf /dev/shm/hda1.tgz etc.defaults/synoinfo.conf > "${base_info_dir}/synoinfo.conf" 2>/dev/null ;;
      1f8b*) tar -xzOf /dev/shm/hda1.tgz etc.defaults/synoinfo.conf > "${base_info_dir}/synoinfo.conf" 2>/dev/null ;;
      *) return 99 ;;
    esac
    base_unique="$(awk -F= '$1=="unique" {gsub(/["\r]/,"",$2);print $2;exit}' "${base_info_dir}/synoinfo.conf")"
    base_model="$(awk -F= '$1=="upnpmodelname" {gsub(/["\r]/,"",$2);print $2;exit}' "${base_info_dir}/synoinfo.conf")"
    rm -rf "${base_info_dir}"
    [ -n "${base_unique}" ] && [ "${base_model}" = "${MODEL}" ] || { echo "[synology-module-restore] base PAT model identity mismatch" >&2; rm -rf "${bundle}.new"; return 99; }
    api_json="$(curl -kLf --retry 3 --get --data-urlencode "identify=DSM" --data-urlencode "lang=en-us" --data-urlencode "model=${MODEL}" "https://www.synology.com/api/releaseNote/findChangeLog")" || { echo "[synology-module-restore] release-note lookup failed" >&2; return 99; }
    updates="$(printf '%s' "${api_json}" | jq -r --arg rel "${base_release}" '
      .info.versions.DSM[][] | .version | select(startswith($rel + " Update ")) | capture(" Update (?<n>[0-9]+)$").n
    ' | sort -n -u)"
    snapshot_dir="${bundle}.new/.snapshot"
    base_extract="${bundle}.new/.base-extract"
    base_list="${bundle}.new/.base-list"
    base_module_list="${bundle}.new/.base-modules.list"
    mkdir -p "${snapshot_dir}/usr/lib/modules" "${base_extract}"
    base_magic="$(od -An -tx1 -N6 /dev/shm/hda1.tgz 2>/dev/null | tr -d ' \n')"
    case "${base_magic}" in
      fd377a585a00) tar -tJf /dev/shm/hda1.tgz > "${base_list}" && awk '$0 ~ /^\.\/usr\/lib\/modules(\/|$)/ || $0 ~ /^usr\/lib\/modules(\/|$)/ {print}' "${base_list}" > "${base_module_list}" && tar -xJf /dev/shm/hda1.tgz -C "${base_extract}" -T "${base_module_list}" ;;
      1f8b*) tar -tzf /dev/shm/hda1.tgz > "${base_list}" && awk '$0 ~ /^\.\/usr\/lib\/modules(\/|$)/ || $0 ~ /^usr\/lib\/modules(\/|$)/ {print}' "${base_list}" > "${base_module_list}" && tar -xzf /dev/shm/hda1.tgz -C "${base_extract}" -T "${base_module_list}" ;;
      *) rm -rf "${bundle}.new"; echo "[synology-module-restore] unsupported base hda1 compression" >&2; return 99 ;;
    esac || { rm -rf "${bundle}.new"; echo "[synology-module-restore] failed to seed U0 module snapshot" >&2; return 99; }
    [ -d "${base_extract}/usr/lib/modules" ] || { rm -rf "${bundle}.new"; return 99; }
    cp -a "${base_extract}/usr/lib/modules/." "${snapshot_dir}/usr/lib/modules/" || { rm -rf "${bundle}.new"; return 99; }
    tar -cf "${bundle}.new/U0.tar" -C "${base_extract}" usr/lib/modules || { rm -rf "${bundle}.new"; return 99; }
    u0_sha256="$(sha256sum "${bundle}.new/U0.tar" | awk '{print $1}')"
    [ -n "${u0_sha256}" ] || { rm -rf "${bundle}.new"; return 99; }
    printf 'base=%s\nplatform=%s\nmodel=%s\nunique=%s\nu0_sha256=%s\nartifact=U0-modules-only\n' "${base_release}" "${synology_platform}" "${base_model}" "${base_unique}" "${u0_sha256}" > "${bundle}.new/manifest"
    if [ -z "${updates}" ]; then
        rm -rf "${snapshot_dir}" "${base_extract}" "${base_list}" "${base_module_list}"
        rm -rf "${bundle}"
        mv "${bundle}.new" "${bundle}" || return 99
        echo "[synology-module-restore] staged U0 modules; no smallfix updates published for ${base_release}"
        return 0
    fi
    for update_no in ${updates}; do
        [ "${update_no}" = "${expected_update}" ] || { echo "[synology-module-restore] non-consecutive Update sequence: expected ${expected_update}, found ${update_no}" >&2; rm -rf "${bundle}.new"; return 99; }
        expected_update=$((expected_update + 1))
        archive_page="https://archive.synology.com/download/Os/DSM/${base_release}-${update_no}"
        pat_url="$(curl -kLf --retry 3 "${archive_page}" | grep -oE 'https://global\.synologydownload\.com/download/DSM/criticalupdate/update_pack/[^" ]+' | sed 's/&amp;/\&/g' | grep "/synology_${synology_platform}_${model_token}\.pat$" | head -1)"
        [ -n "${pat_url}" ] || { echo "[synology-module-restore] PAT URL missing for ${base_release} Update ${update_no}" >&2; rm -rf "${bundle}.new"; return 99; }
        update_pat="${bundle}.new/update-${update_no}.pat"
        curl -kLf --retry 3 --progress-bar "${pat_url}" -o "${update_pat}" || { rm -rf "${bundle}.new"; return 99; }
        list_file="${bundle}.new/update-${update_no}.list"
        run_synoxtract "${update_pat}" "${bundle}.new" -l > "${list_file}" || { rm -rf "${bundle}.new"; return 99; }
        model_file="${bundle}.new/update-${update_no}-info"
        run_synoxtract "${update_pat}" "${bundle}.new" -f INFO || { rm -rf "${bundle}.new"; return 99; }
        [ -f "${bundle}.new/INFO" ] && mv "${bundle}.new/INFO" "${model_file}"
        [ -s "${model_file}" ] || { echo "[synology-module-restore] Update ${update_no} INFO missing" >&2; rm -rf "${bundle}.new"; return 99; }
        update_info="$(tr -d '\r"' < "${model_file}")"
        for _field in "archive_type=update_pack" "platform=${synology_platform}" "buildnum=${buildnumber}" "productversion=${productversion}" "smallfixnum=${update_no}"; do
            printf '%s\n' "${update_info}" | grep -Fqx "${_field}" || { echo "[synology-module-restore] Update ${update_no} INFO mismatch: ${_field}" >&2; rm -rf "${bundle}.new"; return 99; }
        done
        if printf '%s\n' "${update_info}" | grep -q '^unique='; then
            printf '%s\n' "${update_info}" | grep -Fqx "unique=${base_unique}" || { echo "[synology-module-restore] Update ${update_no} model identity mismatch" >&2; rm -rf "${bundle}.new"; return 99; }
        else
            echo "[synology-module-restore] Update ${update_no} INFO has no model identity" >&2
            rm -rf "${bundle}.new"; return 99
        fi
        # Extract every hda1 platform/model update archive named by SynoXtract.
        local hda1_entries=()
        while IFS= read -r entry; do
            case "${entry}" in hda1-*.tar) hda1_entries+=("${entry}");; esac
        done < <(awk '$NF ~ /^hda1-.*\.tar$/ {print $NF}' "${list_file}")
        local extracted="${bundle}.new/extracted-${update_no}"
        mkdir -p "${extracted}"
        layer_dir="${bundle}.new/U${update_no}"
        mkdir -p "${layer_dir}/usr/lib/modules"
        if [ "${#hda1_entries[@]}" -gt 0 ]; then
            run_synoxtract "${update_pat}" "${extracted}" -f "${hda1_entries[@]}" || { rm -rf "${bundle}.new"; return 99; }
        fi
        for entry in "${hda1_entries[@]}"; do
            [ -f "${extracted}/${entry}" ] || { echo "[synology-module-restore] missing extracted ${entry}" >&2; rm -rf "${bundle}.new"; return 99; }
            content_file="${extracted}/${entry}.content.txz"
            tar -xOf "${extracted}/${entry}" content.txz > "${content_file}" || { rm -rf "${bundle}.new"; return 99; }
            xz -t "${content_file}" >/dev/null 2>&1 || { echo "[synology-module-restore] invalid content.txz in ${entry}" >&2; rm -rf "${bundle}.new"; return 99; }
            module_list="${content_file}.modules.list"
            tar -tJf "${content_file}" > "${content_file}.list" || { rm -rf "${bundle}.new"; return 99; }
            if ! awk '{p=$0; sub(/^\.\//,"",p); if (p ~ /^\// || p ~ /(^|\/)\.\.(\/|$)/) exit 1}' "${content_file}.list"; then
                echo "[synology-module-restore] unsafe path in Update ${update_no} content" >&2
                rm -rf "${bundle}.new"; return 99
            fi
            awk '{p=$0; sub(/^\.\//,"",p); if (p ~ /^usr\/lib\/modules(\/|$)/) print $0}' "${content_file}.list" > "${module_list}"
            if [ -s "${module_list}" ]; then
                local expanded="${content_file}.expanded"
                mkdir -p "${expanded}"
                tar -xJf "${content_file}" -C "${expanded}" -T "${module_list}" || { rm -rf "${bundle}.new"; return 99; }
                [ -d "${expanded}/usr/lib/modules" ] && cp -a "${expanded}/usr/lib/modules/." "${layer_dir}/usr/lib/modules/" || { rm -rf "${bundle}.new"; return 99; }
            fi
        done
        cp -a "${layer_dir}/usr/lib/modules/." "${snapshot_dir}/usr/lib/modules/" || { rm -rf "${bundle}.new"; return 99; }

        # Save only the files needed to transform the U0 baseline into this
        # exact Update state. Runtime starts from hda1 U0 and applies one U<n>
        # delta; it never layers U1, U2, ... at boot.
        delta_dir="${bundle}.new/.delta-U${update_no}"
        changed_list="${bundle}.new/.U${update_no}.files"
        delete_list="${bundle}.new/U${update_no}.delete"
        mkdir -p "${delta_dir}" || { rm -rf "${bundle}.new"; return 99; }
        : > "${changed_list}"
        : > "${delete_list}"
        while IFS= read -r snapshot_file; do
            relpath="${snapshot_file#${snapshot_dir}/}"
            case "${relpath}" in usr/lib/modules/*) ;; *) echo "[synology-module-restore] unsafe changed path ${relpath}" >&2; rm -rf "${bundle}.new"; return 99 ;; esac
            base_file="${base_extract}/${relpath}"
            if [ -L "${snapshot_file}" ]; then
                if [ ! -L "${base_file}" ] || [ "$(readlink "${snapshot_file}")" != "$(readlink "${base_file}")" ]; then
                    mkdir -p "${delta_dir}/$(dirname "${relpath}")" || { rm -rf "${bundle}.new"; return 99; }
                    cp -a "${snapshot_file}" "${delta_dir}/${relpath}" || { rm -rf "${bundle}.new"; return 99; }
                    printf '%s\n' "${relpath}" >> "${changed_list}"
                fi
            elif [ ! -f "${base_file}" ] || ! cmp -s "${snapshot_file}" "${base_file}"; then
                mkdir -p "${delta_dir}/$(dirname "${relpath}")" || { rm -rf "${bundle}.new"; return 99; }
                cp -a "${snapshot_file}" "${delta_dir}/${relpath}" || { rm -rf "${bundle}.new"; return 99; }
                printf '%s\n' "${relpath}" >> "${changed_list}"
            fi
        done < <(find "${snapshot_dir}/usr/lib/modules" \( -type f -o -type l \) -print)
        while IFS= read -r base_file; do
            relpath="${base_file#${base_extract}/}"
            if [ ! -e "${snapshot_dir}/${relpath}" ] && [ ! -L "${snapshot_dir}/${relpath}" ]; then
                printf '%s\n' "${relpath}" >> "${delete_list}"
            fi
        done < <(find "${base_extract}/usr/lib/modules" \( -type f -o -type l \) -print)
        if ! awk '{if ($0 !~ /^usr\/lib\/modules(\/|$)/ || $0 ~ /(^|\/)\.\.(\/|$)/) exit 1}' "${changed_list}" "${delete_list}"; then
            echo "[synology-module-restore] unsafe path in U${update_no} sparse delta" >&2
            rm -rf "${bundle}.new"; return 99
        fi
        layer_tar="${bundle}.new/U${update_no}.tar"
        if [ -s "${changed_list}" ]; then
            tar -cf "${layer_tar}" -C "${delta_dir}" -T "${changed_list}" || { rm -rf "${bundle}.new"; return 99; }
        else
            tar -cf "${layer_tar}" -T /dev/null || { rm -rf "${bundle}.new"; return 99; }
        fi
        layer_sha="$(sha256sum "${layer_tar}" | awk '{print $1}')"
        delete_sha="$(sha256sum "${delete_list}" | awk '{print $1}')"
        [ -n "${layer_sha}" ] && [ -n "${delete_sha}" ] || { rm -rf "${bundle}.new"; return 99; }
        printf 'update=%s sha256=%s delete_sha256=%s\n' "${update_no}" "${layer_sha}" "${delete_sha}" >> "${bundle}.new/manifest"
        rm -rf "${extracted}" "${layer_dir}" "${delta_dir}" "${changed_list}" "${content_file}"* "${update_pat}" "${list_file}" "${model_file}"
    done
    rm -rf "${snapshot_dir}" "${base_extract}" "${base_list}" "${base_module_list}"
    rm -rf "${bundle}"
    mv "${bundle}.new" "${bundle}" || return 99
    echo "[synology-module-restore] staged smallfix layers: $(tr '\n' ' ' < "${bundle}/manifest")"
}

function testarchive() {

    archive="$1"
    if [ "${BUS}" != "block" ]; then
        archiveheader="$(od -bcN2 ${archive} | awk 'NR==1 {print $3; exit}')"
    
        case ${archiveheader} in
        105)
            echo "${archive}, is a Tar file"
            isencrypted="no"
            return 0
            ;;
        255)
            echo "File ${archive}, is  encrypted"
            isencrypted="yes"
            return 1
            ;;
        213)
            echo "File ${archive}, is a compressed tar"
            isencrypted="no"
            ;;
        057)
            echo "File ${archive}, is a compressed tar (from GNU friend kernel)"
            isencrypted="no"
            ;;
        *)
            echo "Could not determine if file ${archive} is encrypted or not, maybe corrupted"
            ls -ltr ${archive}
            echo ${archiveheader}
            exit 99
            ;;
        esac
    else
        if [ ${TARGET_REVISION} -gt 42218 ]; then
            echo "Found build request for revision greater than 42218"
            echo "File ${archive}, is  encrypted"
            isencrypted="yes"
            return 1
        else
            echo "Found build request for revision less equal than 42218"
            echo "${archive}, is a Tar file"
            isencrypted="no"
            return 0
        fi
    fi

}

function verify_synology_hda1_archive() {
    local archive="$1" magic
    magic=$(od -An -tx1 -N6 "$archive" 2>/dev/null | tr -d ' \n')
    case "$magic" in
        fd377a585a00) tar -tJf "$archive" >/dev/null 2>&1 ;;
        1f8b*)       tar -tzf "$archive" >/dev/null 2>&1 ;;
        *)           echo "[synology-module-restore] Unsupported hda1.tgz compression: $magic" >&2; return 1 ;;
    esac
}

function processpat() {

#    loaderdisk="$(mount | grep -i optional | grep cde | awk -F / '{print $3}' | uniq | cut -c 1-3)"
#    tcrppart="$(mount | grep -i optional | grep cde | awk -F / '{print $3}' | uniq | cut -c 1-3)3"
    if [[ $BIOS_CNT -eq 1 ]] && [ "$FRKRNL" = "YES" ]; then
        local_cache="/dev/shm"
    else
        local_cache="/mnt/${tcrppart}/auxfiles"
    fi    
    if [ "${MSHELL_DOCKER_BUILDER:-0}" = "1" ]; then
        # The isolated Docker builder has no CAP_SYS_ADMIN, so sudo cannot
        # mount tmpfs. Docker already provides /dev/shm as a bounded tmpfs.
        temp_pat_folder="/dev/shm/mshell-pat"
        temp_dsmpat_folder="/dev/shm/mshell-dsmpat"
        sudo rm -rf -- "${temp_pat_folder}" "${temp_dsmpat_folder}"
        mkdir -p "${temp_pat_folder}" "${temp_dsmpat_folder}" || return 99
        echo "[Docker builder] Using /dev/shm PAT scratch directories (no mount)."
    else
        temp_pat_folder="/tmp/pat"
        temp_dsmpat_folder="/tmp/dsmpat"
    fi

    setplatform

    if [ "${MSHELL_DOCKER_BUILDER:-0}" != "1" ] && [ ! -d "${temp_pat_folder}" ]; then
        msgnormal "Creating temp folder ${temp_pat_folder} "
        mkdir ${temp_pat_folder} && sudo mount -t tmpfs -o size=512M tmpfs ${temp_pat_folder} && cd ${temp_pat_folder}
        mkdir ${temp_dsmpat_folder} && sudo mount -t tmpfs -o size=512M tmpfs ${temp_dsmpat_folder}
    fi

    echo "Checking for cached pat file"
    [ -d $local_cache ] && msgnormal "Found tinycore cache folder, linking to home/tc/custom-module" && [ ! -h /home/tc/custom-module ] && sudo ln -s $local_cache /home/tc/custom-module

    # A minipat cannot supply hda1.tgz. Fetch and verify the original PAT once
    # per build, before considering either the persistent or redpill cache.
    if [ "$(readConfigKey general synology_module_restore)" = "true" ] && \
       [ "${MSHELL_HDA1_FRESH_PAT:-}" != "${SYNOMODEL}" ]; then
        local original_url original_sum fresh_pat actual_sum
        original_url=$(jq -er --arg model "$MODEL" --arg build "$BUILD" \
          '.[$model] | to_entries | map(select(.key | startswith($build))) | .[0].value.url' "$configfile") || return 99
        original_sum=$(jq -er --arg model "$MODEL" --arg build "$BUILD" \
          '.[$model] | to_entries | map(select(.key | startswith($build))) | .[0].value.sum' "$configfile") || return 99
        fresh_pat="/dev/shm/${SYNOMODEL}.original-pat-download"
        sudo rm -f /dev/shm/hda1.tgz "$fresh_pat"
        echo "[synology-module-restore] Downloading original PAT from ${original_url}"
        if ! sudo curl -kLf --retry 3 --progress-bar "$original_url" -o "$fresh_pat"; then
            sudo rm -f "$fresh_pat"
            return 99
        fi
        actual_sum=$(md5sum "$fresh_pat" | awk '{print $1}')
        if [ "$actual_sum" != "$original_sum" ]; then
            echo "[synology-module-restore] Original PAT MD5 mismatch" >&2
            sudo rm -f "$fresh_pat"
            return 99
        fi
        sudo mkdir -p "$local_cache" /home/tc/redpill-load/cache
        sudo mv -f "$fresh_pat" "$local_cache/${SYNOMODEL}.pat" || return 99
        sudo chmod a+r "$local_cache/${SYNOMODEL}.pat"
        sudo rm -f "/home/tc/redpill-load/cache/${SYNOMODEL}.pat"
        MSHELL_HDA1_FRESH_PAT="${SYNOMODEL}"
    fi

    # [netconsole] 이 기능이 생기기 전에 만들어진 캐시(미니팻)는 netconsole.ko 를
    # 내장하고 있지 않다. 그런 캐시를 그대로 쓰면 buildloader() 가 이번 빌드에서도
    # netconsole.ko 를 못 찾으므로, 캐시된 pat 에 없으면 지워서 아래 로직이
    # "캐시 없음"으로 보고 원본을 새로 받아 다시 만들도록 강제한다.
    # 주의: 이 함수는 재귀 호출된다(암호화 pat 다운로드 직후 재호출) - 그 시점의
    # 캐시는 아직 암호화된 상태라 tar -tf 가 실패(빈 리스팅)하는데, 그걸 "netconsole.ko
    # 없음"으로 오판해 방금 받은 파일을 지우면 무한 재다운로드 루프에 빠진다.
    # tar 리스팅이 실제로 비어있지 않을 때(=유효한 tar, 이미 복호화됨)만 검사한다.
    if [ "$(readConfigKey general synology_module_restore)" != "true" ]; then
        for _nc_cached in ${local_cache}/*${SYNOMODEL}*.pat ${local_cache}/*${MODEL}*${TARGET_REVISION}*.pat; do
            [ -f "${_nc_cached}" ] || continue
            _nc_listing="$(tar -tf "${_nc_cached}" 2>/dev/null)"
            if [ -n "${_nc_listing}" ] && ! echo "${_nc_listing}" | grep -q "usr/lib/modules/netconsole\.ko\$"; then
                echo "[netconsole] cached pat ${_nc_cached} predates netconsole.ko bundling - removing to force full re-download"
                rm -f "${_nc_cached}"
            fi
        done
    fi

    if [ -d ${local_cache} ] && [ -f ${local_cache}/*${SYNOMODEL}*.pat ] || [ -f ${local_cache}/*${MODEL}*${TARGET_REVISION}*.pat ]; then

        [ -f /home/tc/custom-module/*${SYNOMODEL}*.pat ] && patfile=$(ls /home/tc/custom-module/*${SYNOMODEL}*.pat | head -1)
        [ -f ${local_cache}/*${MODEL}*${TARGET_REVISION}*.pat ] && patfile=$(ls /home/tc/custom-module/*${MODEL}*${TARGET_REVISION}*.pat | head -1)

        msgnormal "Found locally cached pat file ${patfile}"
st "iscached" "Caching pat file" "Patfile ${SYNOMODEL}.pat is cached"
[ "${BUS}" != "block" ] && log_build_step "Caching pat file" 4 12
        testarchive "${patfile}"
        if [ ${isencrypted} = "no" ]; then
            echo "File ${patfile} is already decrypted"
            msgnormal "Copying file to /home/tc/redpill-load/cache folder"
            sudo mv -f ${patfile} /home/tc/redpill-load/cache/
        elif [ ${isencrypted} = "yes" ]; then
            [ -f /home/tc/redpill-load/cache/${SYNOMODEL}.pat ] && testarchive /home/tc/redpill-load/cache/${SYNOMODEL}.pat
            if [ -f /home/tc/redpill-load/cache/${SYNOMODEL}.pat ] && [ ${isencrypted} = "no" ]; then
                echo "Decrypted file is already cached in :  /home/tc/redpill-load/cache/${SYNOMODEL}.pat"
            else
                echo "Extracting encrypted PAT with SynoXtract: ${patfile}"
                if [ "${BUS}" = "block" ]; then
                    run_synoxtract "${patfile}" "${temp_pat_folder}" || return 99
                else
                    mv -f "${patfile}" "${temp_dsmpat_folder}/${SYNOMODEL}.pat" || return 99
                    run_synoxtract "${temp_dsmpat_folder}/${SYNOMODEL}.pat" "${temp_pat_folder}" || return 99
                fi
                echo "Decrypted pat file tar compression in progress ${SYNOMODEL}.pat to /home/tc/redpill-load/cache folder (multithreaded comporession)"
                mkdir -p /home/tc/redpill-load/cache/
                echo "threads = ${threads}"
                if [ "${BUS}" = "block"  ]; then
                  cd ${temp_pat_folder} && tar -cf ${temp_dsmpat_folder}/${SYNOMODEL}.pat ./ && cp -f ${temp_dsmpat_folder}/${SYNOMODEL}.pat /home/tc/redpill-load/cache/${SYNOMODEL}.pat
                else
                  if [ "$FRKRNL" = "NO" ]; then
                      cd ${temp_pat_folder} && sudo sh -c "tar -cf - ./ | pigz -p ${threads} > ${temp_dsmpat_folder}/${SYNOMODEL}.pat" && sudo cp -f ${temp_dsmpat_folder}/${SYNOMODEL}.pat /home/tc/redpill-load/cache/${SYNOMODEL}.pat
                  else    
                      cd ${temp_pat_folder} && sudo sh -c "tar -cf ${temp_dsmpat_folder}/${SYNOMODEL}.pat ./" && sudo cp -f ${temp_dsmpat_folder}/${SYNOMODEL}.pat /home/tc/redpill-load/cache/${SYNOMODEL}.pat
                  fi    
                fi
            fi
            patfile="/home/tc/redpill-load/cache/${SYNOMODEL}.pat"
            # every branch above that reaches here wrote this via sudo
            # (mv/cp), leaving it root-owned and unreadable to tc -
            # ext-manager.sh/build-loader.sh unpack it without sudo later.
            sudo chmod a+r "${patfile}" 2>/dev/null

        else
            echo "Something went wrong, please check cache files"
            exit 99
        fi

        cd /home/tc/redpill-load/cache
st "patextraction" "Pat file extracted" "VERSION:${BUILD}"
[ "${BUS}" != "block" ] && log_build_step "Pat file extracted" 5 12
        sudo tar xvf /home/tc/redpill-load/cache/${SYNOMODEL}.pat ./VERSION && sudo chmod a+r ./VERSION && . ./VERSION && cat ./VERSION && rm ./VERSION
        os_md5=$(md5sum /home/tc/redpill-load/cache/${SYNOMODEL}.pat | awk '{print $1}')
        msgnormal "Pat file md5sum is : $os_md5"

        echo -n "Checking config file existence -> "
        if [ -f "${configfile}" ]; then
            echo "OK"
        else
            echo "No config file(pats.json) found, The download may be corrupted or may not be run the original repo. Please re-download from original repo."
            exit 99
        fi

        msgnormal "Editing config file !!!!!"
       
        echo -n "Verifying config file -> "
        verifyid=$(jq -e -r ".\"${MODEL}\" | to_entries | map(select(.key | startswith(\"${BUILD}\"))) | map(.value.sum) | .[0]" "${configfile}")
        sed -i "s/${verifyid}/$os_md5/" ${configfile}
        verifyid="$os_md5"

        if [ "$os_md5" == "$verifyid" ]; then
            echo "OK ! "
        else
            echo "config file, os md5 verify FAILED, check ${configfile} "
            exit 99
        fi

        if [ "$(readConfigKey general synology_module_restore)" = "true" ]; then
            local hda1_entry hda1_temp="/dev/shm/hda1.tgz.extracting"
            hda1_entry=$(tar -tf "/home/tc/redpill-load/cache/${SYNOMODEL}.pat" 2>/dev/null | grep -E '(^|/)hda1\.tgz$' | head -1)
            [ -n "$hda1_entry" ] || { echo "[synology-module-restore] hda1.tgz missing from extracted PAT" >&2; return 99; }
            rm -f "$hda1_temp"
            tar -xOf "/home/tc/redpill-load/cache/${SYNOMODEL}.pat" "$hda1_entry" > "$hda1_temp" && verify_synology_hda1_archive "$hda1_temp" || { rm -f "$hda1_temp"; return 99; }
            mv -f "$hda1_temp" /dev/shm/hda1.tgz || return 99
            echo "[synology-module-restore] Preserved /dev/shm/hda1.tgz"
            prepare_synology_smallfix_modules || return 99
        fi

        msgnormal "Clearing temp folders"
        if [ "${MSHELL_DOCKER_BUILDER:-0}" = "1" ]; then
            sudo rm -rf -- "${temp_pat_folder}" "${temp_dsmpat_folder}"
        else
            sudo umount ${temp_pat_folder} && sudo rm -rf ${temp_pat_folder}
            sudo umount ${temp_dsmpat_folder} && sudo rm -rf ${temp_dsmpat_folder}
        fi

        return

    else

        echo "Could not find pat file locally cached"
        
        pat_url=$(jq -e -r ".\"${MODEL}\" | to_entries | map(select(.key | startswith(\"${BUILD}\"))) | map(.value.url) | .[0]" "${configfile}")
        echo -e "Configfile: $configfile \nPat URL : $pat_url"
        echo "Downloading pat file from URL : ${pat_url} "

        chkavail
        if [ $avail_num -le 370 ]; then
            echo "No adequate space on ${local_cache} to download file into cache folder, clean up the space and restart"
            exit 99
        fi

        [ -n "$pat_url" ] && sudo curl -kL# "$pat_url" -o "${local_cache}/${SYNOMODEL}.pat"
        patfile="/${local_cache}/${SYNOMODEL}.pat"
        if [ -f ${patfile} ]; then
            testarchive ${patfile}
        else
            echo "Failed to download PAT file $patfile from ${pat_url} "
            exit 99
        fi

        if [ "${isencrypted}" = "yes" ]; then
            echo "File ${patfile}, has been cached but its encrypted, re-running decrypting process"
            processpat || return 99
        else
            if [ "$(readConfigKey general synology_module_restore)" = "true" ]; then
                # The newly downloaded PAT is already an unencrypted tar.
                local hda1_entry hda1_temp
                hda1_entry=$(tar -tf "$patfile" 2>/dev/null | grep -E '(^|/)hda1\.tgz$' | head -1)
                [ -n "$hda1_entry" ] || return 99
                hda1_temp="/dev/shm/hda1.tgz.extracting"
                tar -xOf "$patfile" "$hda1_entry" > "$hda1_temp" && \
                  verify_synology_hda1_archive "$hda1_temp" && \
                  mv -f "$hda1_temp" /dev/shm/hda1.tgz || { rm -f "$hda1_temp"; return 99; }
                prepare_synology_smallfix_modules || return 99
            fi
            return
        fi

    fi

}

function addrequiredexts() {

    echo "Processing add_extensions entries found on models.json file : ${EXTENSIONS}"
    for extension in ${EXTENSIONS_SOURCE_URL}; do
        echo "Adding extension ${extension} "
        cd /home/tc/redpill-load/ && ./ext-manager.sh add "$(echo $extension | sed -s 's/"//g' | sed -s 's/,//g')"
        if [ $? -ne 0 ]; then
            echo "FAILED : Processing add_extensions failed check the output for any errors"
            rploader clean
            exit 99
        fi
    done
    for extension in ${EXTENSIONS}; do
        echo "Updating extension : ${extension} contents for platform, kernel : ${ORIGIN_PLATFORM}, ${DSMVER}, ${KVER}  "
        # Add Use RR's custom kernel module
        DSMVER_NOTDOT="$(echo ${DSMVER} | sed 's/\.//g')"
        nkver="$(echo ${KVER} | sed 's/\.//g')"
        echo "nkver = ${nkver}"
        cd /home/tc/redpill-load/ && ./ext-manager.sh _update_platform_exts ${ORIGIN_PLATFORM} ${DSMVER_NOTDOT} ${nkver} ${extension}
        if [ $? -ne 0 ]; then
            echo "FAILED : Processing add_extensions failed check the output for any errors"
            rploader clean
            exit 99
        fi
    done

    # MSHELL Manager is not model-specific.  It must be collected here, before
    # build-loader packages custom.gz; relying only on bundled-exts.json can
    # register it after this collection stage.
    local mshell_addon_url="https://raw.githubusercontent.com/PeterSuh-Q3/tcrp-modules/main/aeudev/rpext-index.json"
    jsonfile=$(jq --arg url "${mshell_addon_url}" '. + {"aeudev": $url}' /home/tc/redpill-load/bundled-exts.json) \
      && echo "${jsonfile}" | jq . > /home/tc/redpill-load/bundled-exts.json
    echo "Adding required MSHELL Manager addon"
    cd /home/tc/redpill-load/ && ./ext-manager.sh add "${mshell_addon_url}" \
      && ./ext-manager.sh _update_platform_exts "${ORIGIN_PLATFORM}" "${DSMVER_NOTDOT}" "${nkver}" aeudev
    if [ $? -ne 0 ]; then
        echo "FAILED : MSHELL Manager addon preparation failed"
        rploader clean
        exit 99
    fi

#m shell only
 #Use user define dts file instaed of dtbpatch ext now
    #if [ ${ORIGIN_PLATFORM} = "geminilake" ] || [ ${ORIGIN_PLATFORM} = "v1000" ] || [ ${ORIGIN_PLATFORM} = "r1000" ]; then
    #    echo "For user define dts file instaed of dtbpatch ext"
    #    patchdtc
    #    echo "Patch dtc is superseded by fbelavenuto dtbpatch"
    #fi
    
}

function updateuserconfig() {

    echo "Checking user config for general block"
    generalblock="$(jq -r -e '.general' $userconfigfile)"
    if [ "$generalblock" = "null" ] || [ -n "$generalblock" ]; then
        echo "Result=${generalblock}, File does not contain general block, adding block"

        for field in model version smallfixnumber redpillmake zimghash rdhash usb_line sata_line; do
            jsonfile=$(jq ".general+={\"$field\":\"\"}" "$userconfigfile") || return 1
            write_user_config_json "$userconfigfile" "$jsonfile" || return 1
        done
    fi

}
function updateuserconfigfield() {

    block="$1"
    field="$2"
    value="$3"

    if [ -n "$1 " ] && [ -n "$2" ]; then
        jsonfile=$(jq ".$block+={\"$field\":\"$value\"}" "$userconfigfile") || return 1
        write_user_config_json "$userconfigfile" "$jsonfile" || return 1
    else
        echo "No values to update specified"
    fi
}

function postupdate() {

#    loaderdisk="$(mount | grep -i optional | grep cde | awk -F / '{print $3}' | uniq | cut -c 1-3)"

    cd /home/tc

    updateuserconfig
    setnetwork

    updateuserconfigfield "general" "model" "$MODEL"
    updateuserconfigfield "general" "version" "${BUILD}"
    updateuserconfigfield "general" "smallfixnumber" "${smallfixnumber}"
    updateuserconfigfield "general" "redpillmake" "${redpillmake}-${TAG}"
    echo "Creating temp ramdisk space" && mkdir /home/tc/ramdisk

    echo "Mounting partition ${loaderdisk}1" && ensure_loader_partition_mounted 1
    echo "Mounting partition ${loaderdisk}2" && ensure_loader_partition_mounted 2
    echo "Mounting partition ${loaderdisk}3" && ensure_loader_partition_mounted 3

    zimghash=$(sha256sum /mnt/${loaderdisk}2/zImage | awk '{print $1}')
    updateuserconfigfield "general" "zimghash" "$zimghash"
    rdhash=$(sha256sum /mnt/${loaderdisk}2/rd.gz | awk '{print $1}')
    updateuserconfigfield "general" "rdhash" "$rdhash"

    zimghash=$(sha256sum /mnt/${loaderdisk}2/zImage | awk '{print $1}')
    updateuserconfigfield "general" "zimghash" "$zimghash"
    rdhash=$(sha256sum /mnt/${loaderdisk}2/rd.gz | awk '{print $1}')
    updateuserconfigfield "general" "rdhash" "$rdhash"
    echo "Backing up $userconfigfile "
    cp $userconfigfile /mnt/${loaderdisk}3

    cd /home/tc/ramdisk

    echo "Extracting update ramdisk"

    if [ $(od /mnt/${loaderdisk}2/rd.gz | head -1 | awk '{print $2}') == "000135" ]; then
        sudo unlzma -c /mnt/${loaderdisk}2/rd.gz | cpio -idm 2>&1 >/dev/null
    else
        sudo cat /mnt/${loaderdisk}2/rd.gz | cpio -idm 2>&1 >/dev/null
    fi

    . ./etc.defaults/VERSION && echo "Found Version : ${productversion}-${buildnumber}-${smallfixnumber}"

#    echo -n "Do you want to use this for the loader ? [yY/nN] : "
#    readanswer

#    if [ "$answer" == "y" ] || [ "$answer" == "Y" ]; then

        echo "Extracting redpill ramdisk"

        if [ $(od /mnt/${loaderdisk}3/rd.gz | head -1 | awk '{print $2}') == "000135" ]; then
            sudo unlzma -c /mnt/${loaderdisk}3/rd.gz | cpio -idm
            RD_COMPRESSED="yes"
        else
            sudo cat /mnt/${loaderdisk}3/rd.gz | cpio -idm
        fi

        . ./etc.defaults/VERSION && echo "The new smallupdate version will be  : ${productversion}-${buildnumber}-${smallfixnumber}"

#        echo -n "Do you want to use this for the loader ? [yY/nN] : "
#        readanswer

#        if [ "$answer" == "y" ] || [ "$answer" == "Y" ]; then

            echo "Recreating ramdisk "

            if [ "$RD_COMPRESSED" = "yes" ]; then
                sudo find . 2>/dev/null | sudo cpio -o -H newc -R root:root | xz -9 --format=lzma >../rd.gz
            else
                sudo find . 2>/dev/null | sudo cpio -o -H newc -R root:root >../rd.gz
            fi

            cd ..

            echo "Adding fake sign" && sudo dd if=/dev/zero of=rd.gz bs=68 count=1 conv=notrunc oflag=append

            echo "Putting ramdisk back to the loader partition ${loaderdisk}1" && sudo cp -f rd.gz /mnt/${loaderdisk}3/rd.gz

            echo "Removing temp ramdisk space " && rm -rf ramdisk

            echo "Done"
#        else
#            echo "Removing temp ramdisk space " && rm -rf ramdisk
#            exit 0
#        fi
#    fi

}

function getgrubbkg() {

    curl -kLO# "https://github.com/PeterSuh-Q3/tinycore-redpill/raw/${build}/grub/grubbkg.cfg"
    if [ ! -f /home/tc/grubbkg.png ]; then
        curl -kLO# "https://github.com/PeterSuh-Q3/tinycore-redpill/raw/${build}/grub/grubbkg.png"
        if [ "${MSHELL_DOCKER_BUILDER:-0}" = "1" ]; then
            echo "[Docker builder] Skipping P4 grubbkg.png write (P4 is read-only)."
        else
            sudo cp -vf /home/tc/grubbkg.png /mnt/alpine/grubbkg.png
        fi
    fi
}

function getbspatch() {

    chmod 777 /home/tc/tools/bspatch
    # 2026-07-22: "sudo cp"는 원본(777) 권한을 보존하지 않고 root의 umask를 따라
    # 복사한다. 이 환경(xTCRP/Buildroot)의 root umask가 엄격해 결과물이 -rwx------
    # (700)로 복사되어, tc 계정에서 which/실행이 안 되고 "Some tools weren't
    # available"로 빌드가 실패하는 사고를 실측 확인(152 실기). cp 직후 명시적으로
    # chmod를 추가해 모든 사용자가 실행 가능하도록 보장.
    if [ "$FRKRNL" = "YES" ]; then
        if [ ! -x /usr/bin/bspatch ]; then
            echo "bspatch does not exist, copy from tools"
            sudo cp -vf /home/tc/tools/bspatch /usr/bin/
            sudo chmod 755 /usr/bin/bspatch
        fi
    else
        if [ ! -x /usr/local/bin/bspatch ]; then
            echo "bspatch does not exist, copy from tools"
            sudo cp -vf /home/tc/tools/bspatch /usr/local/bin/
            sudo chmod 755 /usr/local/bin/bspatch
        fi
    fi

}

function getpigz() {

    if [ ! -n "$(which pigz)" ]; then
        echo "pigz does not exist, bringing over from repo"
        curl -skLO "https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/$build/tools/pigz"
        chmod 777 /home/tc/pigz
        sudo cp -vf /home/tc/pigz /usr/bin/
    fi

}

function removemodelexts() {                                                                             
                                                                                        
    echo "Entering redpill-load directory to remove exts"                                                            
    cd /home/tc/redpill-load/
    echo "Removing all exts directories..."
    sudo rm -rf /home/tc/redpill-load/custom/extensions/*
                                                                                                                              
    #echo "Removing model exts directories..."
    #for modelextdir in ${EXTENSIONS}; do
    #    if [ -d /home/tc/redpill-load/custom/extensions/${modelextdir} ]; then                                                         
    #        echo "Removing : ${modelextdir}"
    #        sudo rm -rf /home/tc/redpill-load/custom/extensions/${modelextdir}            
    #    fi                                                                                            
    #done                                                           

} 

function getPlatforms() {

    platform_versions=$(jq -s '.[0].build_configs=(.[1].build_configs + .[0].build_configs | unique_by(.id)) | .[0]'  custom_config.json | jq -r '.build_configs[].id')
    echo "platform_versions=$platform_versions"

}

function selectPlatform() {

    platform_selected=$(jq -r ".${1}" models.json)
    echo "platform_selected=${platform_selected}"

}
function getValueByJsonPath() {

    local JSONPATH=${1}
    local CONFIG=${2}
    jq -c -r "${JSONPATH}" <<<${CONFIG}

}
function readConfig() {

    if [ ! -e custom_config.json ]; then
        cat global_config.json
    else
        jq -s '.[0].build_configs=(.[1].build_configs + .[0].build_configs | unique_by(.id)) | .[0]'  custom_config.json
    fi

}

function setplatform() {

    SYNOMODEL=${TARGET_PLATFORM}_${TARGET_REVISION}
    #MODEL=$(echo "${TARGET_PLATFORM}" | sed 's/ds/DS/' | sed 's/rs/RS/' | sed 's/p/+/' | sed 's/dva/DVA/' | sed 's/fs/FS/' | sed 's/sa/SA/' )
    #ORIGIN_PLATFORM="$(echo $platform_selected | jq -r -e '.platform_name')"

}

function getvars() {

    KVER="$(jq -r -e '.general.kver' $userconfigfile)"

    CONFIG=$(readConfig)
    selectPlatform $1

    GETTIME=$(curl -k -v -s https://google.com/ 2>&1 | grep Date | sed -e 's/< Date: //')
    INTERNETDATE=$(date +"%d%m%Y" -d "$GETTIME")
    LOCALDATE=$(date +"%d%m%Y")

    #EXTENSIONS="$(echo $platform_selected | jq -r -e '.add_extensions[]')"
    EXTENSIONS="$(echo $platform_selected | jq -r -e '.add_extensions[]' | grep json | awk -F: '{print $1}' | sed -s 's/"//g')"
    #EXTENSIONS_SOURCE_URL="$(echo $platform_selected | jq '.add_extensions[] .url')"
    EXTENSIONS_SOURCE_URL="$(echo $platform_selected | jq '.add_extensions[]' | grep json | awk '{print $2}')"
    #TARGET_PLATFORM="$(echo $platform_selected | jq -r -e '.id | split("-")' | jq -r -e .[0])"
    #TARGET_VERSION="$(echo $platform_selected | jq -r -e '.id | split("-")' | jq -r -e .[1])"
    #TARGET_REVISION="$(echo $platform_selected | jq -r -e '.id | split("-")' | jq -r -e .[2])"

    tcrppart="${tcrpdisk}3"
    local_cache="/mnt/${tcrppart}/auxfiles"
    usbpart1uuid=$(/sbin/blkid /dev/${tcrpdisk}1 | awk '{print $3}' | sed -e "s/\"//g" -e "s/UUID=//g")
    usbpart3uuid="6234-C863"

    # gcompat 등이 /lib64를 이미 실제 디렉토리로 만들어두는 경우, "-h /lib64"는
    # 항상 참(=/lib64 자체는 심볼릭 링크가 아님)이 되어 매번 ln이 재시도되고
    # "/lib64/lib: File exists"로 실패한다(ln이 기존 디렉토리 안에 이름을 만듦).
    # 실제 결과 경로(/lib64/lib)의 존재 여부로 확인해야 재실행에도 안전함.
    [ ! -e /lib64/lib ] && [ ! -L /lib64/lib ] && sudo ln -s /lib /lib64

    sudo chown -R tc:staff /home/tc

    getgrubbkg
    getbspatch
    getpigz

    if [ "${offline}" = "NO" ]; then
        echo "Redownload the latest module.alias.4.json file ..."    
        echo
        curl -ksL "$modalias4" -o modules.alias.4.json.gz
        [ -f modules.alias.4.json.gz ] && gunzip -f modules.alias.4.json.gz    
    fi    

    [ ! -d ${local_cache} ] && sudo mkdir -p ${local_cache}
    [ -h /home/tc/custom-module ] && unlink /home/tc/custom-module
    [ ! -h /home/tc/custom-module ] && sudo ln -s $local_cache /home/tc/custom-module

    if [ -z "$TARGET_PLATFORM" ] || [ -z "$TARGET_VERSION" ] || [ -z "$TARGET_REVISION" ]; then
        echo "Error : Platform not found "
        showhelp
        exit 99
    fi

    if echo ${kver3platforms} | grep -qw ${ORIGIN_PLATFORM}; then
        KERNEL_MAJOR="3"
        MODULE_ALIAS_FILE="modules.alias.3.json"
    else
        KERNEL_MAJOR="4"
        MODULE_ALIAS_FILE="modules.alias.4.json"
    fi

    setplatform

    threads="$(nproc)"
    [ -z "$threads" ] && threads="1"

    #echo "Platform : $platform_selected"
    echo "Verbose Mode      : $VERBOSE_MODE"
    echo "Rploader Version  : ${rploaderver}"
    echo "Extensions        : $EXTENSIONS "
    echo "Extensions URL    : $EXTENSIONS_SOURCE_URL"
    echo "TARGET_PLATFORM   : $TARGET_PLATFORM"
    echo "TARGET_VERSION    : $TARGET_VERSION"
    echo "TARGET_REVISION   : $TARGET_REVISION"
    echo "KERNEL_MAJOR      : $KERNEL_MAJOR"
    echo "MODULE_ALIAS_FILE : $MODULE_ALIAS_FILE"
    echo "SYNOMODEL         : $SYNOMODEL"
    echo "MODEL             : $MODEL"
    echo "KERNEL VERSION    : $KVER"
    echo "Local Cache Folder : $local_cache"
    echo "CPU THREADS       : $threads"
    echo "DATE Internet     : $INTERNETDATE Local : $LOCALDATE"

  if [ "${offline}" = "NO" ]; then
    if [ "$INTERNETDATE" != "$LOCALDATE" ]; then
        echo "ERROR ! System DATE is not correct"
        synctime
        echo "Current time after communicating with NTP server ${ntpserver} :  $(date) "
    fi

    LOCALDATE=$(date +"%d%m%Y")
    if [ "$INTERNETDATE" != "$LOCALDATE" ]; then
        echo "Sync with NTP server ${ntpserver} :  $(date) Fail !!!"
        echo "ERROR !!! The system date is incorrect."
        exit 99        
    fi
  fi
    #getvarsmshell "$MODEL"

}

function resetRedpillCheckout() {
    local base="/home/tc" repo="/home/tc/redpill-load" stage="" backup="" branch="" remote="" old_head="" new_head="" mode="${1:-local}"
    local git_kb files_kb required_kb available_kb memory_kb
    local current_bundled="${repo}/bundled-exts.json"
    case "${mode}" in local|update) ;; *) return 1 ;; esac
    if [ ! -e "${repo}" ] && [ ! -L "${repo}" ]; then
        echo "[cleanloader] Loader checkout is absent; it will be downloaded before the next build."
        return 0
    fi
    if [ -L "${repo}" ] || [ ! -d "${repo}/.git" ]; then
        echo "[cleanloader] Invalid loader checkout; retaining existing files." >&2
        return 1
    fi
    if [ -e "${current_bundled}" ] && ! jq -e 'type == "object"' "${current_bundled}" >/dev/null 2>&1; then
        echo "[cleanloader] Invalid addon selection list; retaining existing checkout." >&2
        return 1
    fi
    branch=$(git -C "${repo}" symbolic-ref --quiet --short HEAD) || {
        echo "[cleanloader] Detached or invalid checkout; retaining existing files." >&2; return 1;
    }
    old_head=$(git -C "${repo}" rev-parse --verify HEAD) || return 1
    remote=$(git -C "${repo}" remote get-url origin) || {
        echo "[cleanloader] Missing origin URL; retaining existing checkout." >&2; return 1;
    }
    git_kb=$(du -sk "${repo}/.git" 2>/dev/null | awk '{print $1}')
    files_kb=$(git -C "${repo}" ls-tree -rl HEAD | awk '{sum += $4} END {printf "%.0f", (sum + 1023) / 1024}')
    available_kb=$(df -Pk "${base}" 2>/dev/null | awk 'NR == 2 {print $4}')
    memory_kb=$(awk '/^MemAvailable:/ {print $2; exit}' /proc/meminfo 2>/dev/null)
    case "${git_kb}:${files_kb}:${available_kb}:${memory_kb}" in
        *[!0-9:]*|::*|:*|*:) echo "[cleanloader] Cannot verify free space and memory; original retained." >&2; return 1 ;;
    esac
    required_kb=$((git_kb + files_kb + 32768))
    if [ "${available_kb}" -lt "${required_kb}" ] || [ "${memory_kb}" -lt "${required_kb}" ]; then
        echo "[cleanloader] Insufficient space or available RAM for a safe checkout; original retained." >&2
        return 1
    fi
    stage=$(mktemp -d "${base}/.redpill-load.new.XXXXXX") || return 1
    if [ "${mode}" = update ]; then
        if ! GIT_TERMINAL_PROMPT=0 git clone --quiet --depth 1 --filter=blob:none --single-branch --branch "${branch}" "${remote}" "${stage}"; then
            echo "[cleanloader] Remote checkout could not be prepared; original retained." >&2
            sudo rm -rf -- "${stage}"
            return 1
        fi
    elif ! GIT_ALLOW_PROTOCOL=file GIT_TERMINAL_PROMPT=0 git clone --quiet --no-hardlinks --no-local --single-branch --branch "${branch}" "${repo}" "${stage}" 2>/dev/null; then
        # A partial clone can be missing objects. Fetch the same committed
        # revision from origin into a separate staging checkout if possible.
        echo "[cleanloader] Offline objects unavailable; trying origin for the same revision."
        sudo rm -rf -- "${stage}" || return 1
        stage=$(mktemp -d "${base}/.redpill-load.new.XXXXXX") || return 1
        if ! GIT_TERMINAL_PROMPT=0 git clone --quiet --depth 1 --filter=blob:none --single-branch --branch "${branch}" "${remote}" "${stage}" || \
           { [ "$(git -C "${stage}" rev-parse HEAD 2>/dev/null)" != "${old_head}" ] && \
             ! (git -C "${stage}" fetch --quiet --depth 1 origin "${old_head}" && git -C "${stage}" checkout --quiet -B "${branch}" FETCH_HEAD); }; then
            echo "[cleanloader] Checkout could not be prepared; original retained." >&2
            sudo rm -rf -- "${stage}"
            return 1
        fi
    fi
    new_head=$(git -C "${stage}" rev-parse --verify HEAD) || new_head=""
    if { [ "${mode}" = local ] && [ "${new_head}" != "${old_head}" ]; } || [ -z "${new_head}" ] || [ ! -f "${stage}/bundled-exts.json" ] || \
       ! jq -e 'type == "object"' "${stage}/bundled-exts.json" >/dev/null 2>&1 || \
       ! git -C "${stage}" remote set-url origin "${remote}"; then
        echo "[cleanloader] Fresh checkout validation failed; original retained." >&2
        sudo rm -rf -- "${stage}"
        return 1
    fi
    if [ -f "${current_bundled}" ]; then
        if [ "${mode}" = update ]; then
            if ! git -C "${repo}" show HEAD:bundled-exts.json > "${stage}/.mshell-bundled-base" || \
               ! jq -e 'type == "object"' "${stage}/.mshell-bundled-base" >/dev/null 2>&1 || \
               ! jq -s '.[0] as $base | .[1] as $saved | .[2] as $fresh |
                 reduce (($base | keys_unsorted) + ($saved | keys_unsorted) | unique[]) as $key ($fresh;
                   if ($base | has($key)) and (($saved | has($key)) | not) then del(.[$key])
                   elif ($saved | has($key)) and ((($base | has($key)) | not) or $base[$key] != $saved[$key]) then .[$key] = $saved[$key]
                   else . end)' "${stage}/.mshell-bundled-base" "${current_bundled}" "${stage}/bundled-exts.json" > "${stage}/.mshell-bundled-merged" || \
               ! mv "${stage}/.mshell-bundled-merged" "${stage}/bundled-exts.json"; then
                echo "[cleanloader] Could not merge addon selections; original retained." >&2
                sudo rm -rf -- "${stage}"
                return 1
            fi
            rm -f "${stage}/.mshell-bundled-base"
        elif ! cp -p "${current_bundled}" "${stage}/bundled-exts.json"; then
            echo "[cleanloader] Could not preserve addon selections; original retained." >&2
            sudo rm -rf -- "${stage}"
            return 1
        fi
    fi
    if ! patchredpillload "${stage}/include/file.sh"; then
        echo "[cleanloader] Loader preparation failed; original retained." >&2
        sudo rm -rf -- "${stage}"
        return 1
    fi
    backup=$(mktemp -d "${base}/.redpill-load.old.XXXXXX") || { sudo rm -rf -- "${stage}"; return 1; }
    if ! rmdir "${backup}" || ! mv "${repo}" "${backup}"; then
        echo "[cleanloader] Could not reserve original checkout; original retained." >&2
        sudo rm -rf -- "${stage}"
        return 1
    fi
    if ! mv "${stage}" "${repo}"; then
        if ! mv "${backup}" "${repo}"; then
            echo "[cleanloader] WARNING: restore failed; original is at ${backup}." >&2
        fi
        echo "[cleanloader] Could not activate fresh checkout." >&2
        sudo rm -rf -- "${stage}"
        return 1
    fi
    if ! sudo rm -rf -- "${backup}"; then
        echo "[cleanloader] Fresh checkout ready; previous checkout remains at ${backup}." >&2
        return 1
    fi
    echo "[cleanloader] Fresh local checkout ready; addon selections preserved."
}

function cleanloader() {
    local result=0
    echo "Preparing a clean local redpill checkout"
    resetRedpillCheckout || result=$?
    cleanupmemory
    return "${result}"
}

# 빌드(성공/실패 무관) 직후 메모리 정리: 페이지캐시/dentry/inode 캐시를 반환하고,
# 스왑을 껐다 켜서 더 이상 필요없어진 스왑아웃 페이지를 회수한다.
# 연속으로 여러 모델을 빌드할 때 스왑 사용량이 줄지 않고 누적되는 현상을 완화하기 위함.
function cleanupmemory() {

    # The Docker builder shares the host kernel and its /proc view, so
    # /proc/swaps lists DSM's host swap devices rather than container-owned
    # swap. The container also lacks CAP_SYS_ADMIN; attempting to cycle those
    # devices makes an otherwise completed build report a false failure.
    # There is no loader-runtime memory state to reclaim in this build-only
    # container, so leave host caches and swap untouched.
    if [ "${MSHELL_DOCKER_BUILDER:-0}" = "1" ]; then
        echo "[cleanupmemory] Skipping host cache/swap cleanup in Docker builder."
        return 0
    fi

    sync
    echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null 2>&1

    # zram(1차, 우선순위 200) + 디스크 스왑파일(2차, 우선순위 100)이 동시에
    # 있을 수 있으므로 첫 번째 장치만이 아니라 전체를 순회하며 각자의 기존
    # 우선순위를 유지한 채 off/on 한다.
    swapon --show=NAME,PRIO --noheadings 2>/dev/null | while read -r swap_dev swap_prio; do
        [ -z "${swap_dev}" ] && continue
        sudo swapoff "${swap_dev}" 2>/dev/null
        sudo swapon -p "${swap_prio:-100}" "${swap_dev}" 2>/dev/null
    done

}

function backupxtcrp() {

    TGZ_FILE="${1}/xtcrp.tgz"
    BACKUP_FILE="/dev/shm/xtcrp.tgz.bak"
    TAR_UNZIPPED="/dev/shm/xtcrp.tar"
    SOURCE_FILE="/home/tc/user_config.json"
    
    if [ -f "$TGZ_FILE" ]; then
        if [ ! -f "$SOURCE_FILE" ]; then
            echo "Error: Source file ${SOURCE_FILE} does not exist!"
            exit 1
        fi
    
        echo "Adding ${SOURCE_FILE} to ${TGZ_FILE} !!!"
    
        # 백업 생성
        sudo cp "$TGZ_FILE" "$BACKUP_FILE"

        sudo cp "$TGZ_FILE" /dev/shm/xtcrp.tgz
    
        # Decompress the existing archive
        if ! sudo gunzip /dev/shm/xtcrp.tgz; then
            echo "Error: Failed to decompress ${TGZ_FILE}. Restoring backup."
            sudo mv "$BACKUP_FILE" "$TGZ_FILE"
            exit 1
        fi
    
        # Add the file to the archive with relative path
        if ! sudo tar --append -C "$(dirname "$SOURCE_FILE")" --file="$TAR_UNZIPPED" "$(basename "$SOURCE_FILE")"; then
            echo "Error: Failed to add ${SOURCE_FILE} to archive."
            sudo mv "$BACKUP_FILE" "$TGZ_FILE"
            exit 1
        fi
    
        # Compress the archive again and save with the original name
        if ! sudo sh -c "gzip -c $TAR_UNZIPPED > $TGZ_FILE"; then
            echo "Error: Failed to compress ${TAR_UNZIPPED}. Restoring original file."
            sudo mv "$BACKUP_FILE" "$TGZ_FILE"
            exit 1
        fi
    
        # Replace original file with compressed archive and clean up temporary files
        sudo rm -f "$TAR_UNZIPPED" "$BACKUP_FILE"
    
        echo "Successfully added ${SOURCE_FILE} to ${TGZ_FILE}."
    else
        echo "Error: Target archive ${TGZ_FILE} does not exist!"
    fi

}

# ============================================================================
# 개선된 backuploader() 함수
# 
# 기능 개선사항:
# 1. /mnt/${tcrppart} 여유공간 사전 계산
# 2. xtcrp.tgz 및 mydata.tgz를 /dev/shm/ 에서 압축
# 3. 용량 초과 시 /mnt/${tcrppart}/auxfiles/*.pat 파일 임의 1개 삭제
# 4. 기존 sudo 권한 삭제 로직 참조
# ============================================================================
function migrate_p3_apkovl_baseline() {
    is_alpine || return 0

    local dir="${1:-/mnt/tcrp}"
    local legacy="${dir}/localhost.apkovl.tar.gz"
    local baseline="${dir}/localhost.apkovl.baseline.tar.gz"
    local withdrawn

    if [ "${dir}" = /mnt/tcrp ]; then
        [ -n "${loaderdisk:-}" ] || getloaderdisk >/dev/null 2>&1 || return 1
        ensure_loader_partition_mounted 3 || return 1
        [ -L /mnt/tcrp ] && mountpoint -q "$(readlink -f /mnt/tcrp)" || return 1
    fi
    [ -f "${legacy}" ] || return 0
    tar -tzf "${legacy}" >/dev/null 2>&1 || {
        echo "[APKVOL] Invalid legacy P3 overlay; leaving it untouched: ${legacy}" >&2
        return 1
    }
    if [ -e "${baseline}" ]; then
        tar -tzf "${baseline}" >/dev/null 2>&1 || {
            echo "[APKVOL] Invalid P3 baseline; leaving the legacy file untouched." >&2
            return 1
        }
        withdrawn="${dir}/localhost.apkovl.withdrawn.$(date +%Y%m%d%H%M%S).$$.tar.gz"
        [ ! -e "${withdrawn}" ] || return 1
        sudo mv "${legacy}" "${withdrawn}" || return 1
        echo "[APKVOL] Preserved the former P3 overlay as ${withdrawn}."
    else
        sudo mv "${legacy}" "${baseline}" || return 1
        echo "[APKVOL] Renamed the P3 comparison overlay to ${baseline}."
    fi
    [ ! -e "${legacy}" ]
}

# Record every extracted member's numeric owner, group, mode, type and path.
# The caller compares this manifest with a fresh extraction of the repacked
# archive so any metadata drift fails closed before P4 is replaced.
function write_apkovl_metadata_manifest() {
    local tree="$1" manifest="$2" raw="${2}.raw" paths="${2}.paths" expected_count actual_count
    if ! sudo find "${tree}" -print > "${paths}"; then
        rm -f "${paths}"
        return 1
    fi
    expected_count=$(wc -l < "${paths}" | tr -d '[:space:]')
    rm -f "${paths}"
    case "${expected_count}" in ''|*[!0-9]*) return 1 ;; esac
    [ "${expected_count}" -gt 0 ] || return 1
    if ! sudo sh -c 'cd "$1" && find . -exec stat -c "%u:%g:%a:%F:%n" {} \;' _ "${tree}" > "${raw}"; then
        rm -f "${raw}"
        return 1
    fi
    actual_count=$(wc -l < "${raw}" | tr -d '[:space:]')
    if [ "${actual_count}" != "${expected_count}" ]; then
        echo "[APKVOL] Metadata manifest is incomplete (${actual_count}/${expected_count} entries)." >&2
        rm -f "${raw}"
        return 1
    fi
    if ! LC_ALL=C sort "${raw}" > "${manifest}"; then
        rm -f "${raw}" "${manifest}"
        return 1
    fi
    rm -f "${raw}"
}

# Persist Alpine only through a transaction. The P3 baseline is never
# unpacked into the live root; P4 alone holds the boot-discoverable overlay.
# lbu writes a candidate under /tmp, validated before P4 is replaced.
function persist_alpine_apkovl_safely() {
    is_alpine || return 0

    if [ "${MSHELL_DOCKER_BUILDER:-0}" = "1" ]; then
        local host_apkovl="${MSHELL_P4_APKOVL_SOURCE:-}"
        local expected_host_hash="${MSHELL_P4_APKOVL_SHA256:-}"
        local actual_host_hash
        if [ "${host_apkovl}" != "/run/mshell/host-p4/localhost.apkovl.tar.gz" ] ||
           [ ! -f "${host_apkovl}" ] || [ -L "${host_apkovl}" ] ||
           [[ ! "${expected_host_hash}" =~ ^[0-9a-f]{64}$ ]] ||
           ! tar -tzf "${host_apkovl}" >/dev/null 2>&1; then
            echo "[APKVOL] Verified read-only host P4 persistence input is unavailable; persistence cancelled." >&2
            return 1
        fi
        actual_host_hash="$(sha256sum "${host_apkovl}" | awk '{print $1}')" || return 1
        if [ "${actual_host_hash}" != "${expected_host_hash}" ]; then
            echo "[APKVOL] Host P4 persistence input checksum changed; persistence cancelled." >&2
            return 1
        fi
        echo "[APKVOL] Docker builder: verified host P4 archive ${actual_host_hash}; skipping container lbu commit."
        return 0
    fi

    local baseline="/mnt/tcrp/localhost.apkovl.baseline.tar.gz"
    local active="/mnt/alpine/$(hostname).apkovl.tar.gz"
    local stage incoming candidate active_backup url lbu_conf lbu_conf_backup extract repacked preflight verify metadata_before metadata_after
    local managed_source managed_target managed_owner managed_mode
    local netifaces_service_source netifaces_service_target netifaces_runlevel_target netifaces_link_target netifaces_service_owner netifaces_service_mode netifaces_link_owner
    local remote_hash local_hash baseline_next path owner

    command -v curl >/dev/null 2>&1 || return 1
    ensure_alpine_partition_mounted || return 1
    migrate_p3_apkovl_baseline || return 1
    [ -d /mnt/tcrp ] || return 1

    # Never serialize a live system whose privileged files have lost root
    # ownership. A syntactically valid apkovl can otherwise make sudo unusable
    # after the next boot.
    for path in /etc/passwd /etc/group /etc/shadow /etc/sudoers.d/tc /etc/lbu/lbu.conf; do
        owner=$(sudo stat -c '%u' "${path}" 2>/dev/null) || {
            echo "[APKVOL] Cannot verify ownership of ${path}; persistence cancelled." >&2
            return 1
        }
        if [ "${owner}" != 0 ]; then
            echo "[APKVOL] ${path} is not root-owned; persistence cancelled." >&2
            return 1
        fi
    done

    stage=$(mktemp -d /tmp/mshell-apkovl.XXXXXX) || return 1
    incoming="${stage}/baseline.download"
    candidate="${stage}/$(hostname).apkovl.tar.gz"
    active_backup="${stage}/active.before.tar.gz"
    preflight="${stage}/active.inspect"
    lbu_conf="/etc/lbu/lbu.conf"
    lbu_conf_backup="${stage}/lbu.conf.before"
    url="https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/${build}/localhost.apkovl.tar.gz"

    # A prior malformed P4 backup must not be silently replaced. Inspect its
    # archived ownership before any new persistence or baseline write begins.
    if [ -e "${active}" ]; then
        if ! sudo mkdir -p "${preflight}" \
            || ! sudo tar -xzf "${active}" -C "${preflight}"; then
            echo "[APKVOL] Cannot inspect the existing P4 archive; persistence cancelled." >&2
            sudo rm -rf -- "${stage}"
            return 1
        fi
        for path in . etc/passwd etc/group etc/shadow etc/sudoers.d etc/sudoers.d/tc etc/lbu/lbu.conf; do
            owner=$(sudo stat -c '%u' "${preflight}/${path}" 2>/dev/null) || owner=""
            if [ "${owner}" != 0 ]; then
                echo "[APKVOL] Existing P4 archive has invalid ownership for ${path}; persistence cancelled." >&2
                sudo rm -rf -- "${stage}"
                return 1
            fi
        done
        owner=$(sudo stat -c '%a' "${preflight}" 2>/dev/null) || owner=""
        if [ "${owner}" != 755 ]; then
            echo "[APKVOL] Existing P4 archive root directory is not mode 0755; persistence cancelled." >&2
            sudo rm -rf -- "${stage}"
            return 1
        fi
        owner=$(sudo stat -c '%g' "${preflight}/etc/shadow" 2>/dev/null) || owner=""
        if [ "${owner}" != 42 ]; then
            echo "[APKVOL] Existing P4 archive has an invalid shadow group; persistence cancelled." >&2
            sudo rm -rf -- "${stage}"
            return 1
        fi
        if [ -L "${preflight}/etc/sudoers.d/tc" ] || [ ! -f "${preflight}/etc/sudoers.d/tc" ]; then
            echo "[APKVOL] Existing P4 archive has an invalid sudoers file type; persistence cancelled." >&2
            sudo rm -rf -- "${stage}"
            return 1
        fi
        owner=$(sudo stat -c '%a' "${preflight}/etc/sudoers.d/tc" 2>/dev/null) || owner=""
        case "${owner}" in 400|440) ;; *)
            echo "[APKVOL] Existing P4 archive has unsafe sudoers permissions; persistence cancelled." >&2
            sudo rm -rf -- "${stage}"
            return 1 ;;
        esac
        if [ ! -L "${preflight}/home/tc/user_config.json" ] ||
           [ "$(sudo readlink "${preflight}/home/tc/user_config.json" 2>/dev/null)" != /mnt/tcrp/user_config.json ]; then
            echo "[APKVOL] Existing P4 archive is missing the expected user_config.json link; persistence cancelled." >&2
            sudo rm -rf -- "${stage}"
            return 1
        fi
        sudo rm -rf -- "${preflight}" || { sudo rm -rf -- "${stage}"; return 1; }
    fi

    # P3 is the local baseline, but it must follow the current repository
    # overlay. Download into staging first, then replace P3 only after the
    # archive is valid and its hash differs. A failed remote check keeps the
    # existing baseline so an offline boot is not blocked.
    if curl -skL --fail --connect-timeout 15 --max-time 180 \
        -o "${incoming}" "${url}?_cb=$(date +%s)" && \
       tar -tzf "${incoming}" >/dev/null 2>&1; then
        remote_hash="$(sha256sum "${incoming}" | awk '{print $1}')"
        local_hash=""
        [ -f "${baseline}" ] && local_hash="$(sha256sum "${baseline}" | awk '{print $1}')"
        if [ "${remote_hash}" != "${local_hash}" ]; then
            echo "[APKVOL] Repository overlay differs; updating P3 baseline."
            # P3 is VFAT: cp -p attempts chown and can fail after copying the
            # data. Stage on P3, verify bytes, then rename without preserving
            # POSIX ownership that the filesystem cannot represent.
            baseline_next="${baseline}.new.$$"
            if ! sudo cp "${incoming}" "${baseline_next}" \
                || [ "$(sha256sum "${baseline_next}" 2>/dev/null | awk '{print $1}')" != "${remote_hash}" ] \
                || ! sudo mv -f "${baseline_next}" "${baseline}"; then
                sudo rm -f "${baseline_next}"
                echo "[APKVOL] Failed to verify or activate the P3 baseline." >&2
                rm -rf "${stage}"
                return 1
            fi
        else
            echo "[APKVOL] Repository overlay matches P3 baseline."
        fi
    elif [ ! -f "${baseline}" ]; then
        echo "[APKVOL] Repository overlay unavailable and P3 baseline is missing."
        rm -rf "${stage}"
        return 1
    else
        echo "[APKVOL] Repository overlay unavailable; keeping existing P3 baseline."
    fi
    tar -tzf "${baseline}" >/dev/null 2>&1 || { rm -rf "${stage}"; return 1; }

    if [ -e "${active}" ]; then
        if [ ! -f "${active}" ] || [ -L "${active}" ] ||
           ! sudo cp -p "${active}" "${active_backup}" ||
           ! sudo cmp -s "${active}" "${active_backup}"; then
            echo "[APKVOL] Cannot create and verify a rollback copy of the existing P4 archive." >&2
            sudo rm -rf -- "${stage}"
            return 1
        fi
    fi

    # lbu.conf overrides inherited LBU_BACKUPDIR. Redirect it only for the
    # staging run and restore the live configuration immediately afterwards.
    # Minimal Alpine images commonly ship this variable commented out; a sed
    # replacement alone then succeeds without changing anything, and lbu
    # prints usage because it has no destination. Replace an active setting
    # or append one, then verify the effective line before committing.
    sudo cp -p "${lbu_conf}" "${lbu_conf_backup}" || { rm -rf "${stage}"; return 1; }
    if sudo grep -q '^LBU_BACKUPDIR=' "${lbu_conf}"; then
        if ! sudo sed -i "s|^LBU_BACKUPDIR=.*|LBU_BACKUPDIR=${stage}|" "${lbu_conf}"; then
            sudo cp -p "${lbu_conf_backup}" "${lbu_conf}"
            rm -rf "${stage}"
            return 1
        fi
    elif ! printf '\nLBU_BACKUPDIR=%s\n' "${stage}" | sudo tee -a "${lbu_conf}" >/dev/null; then
        sudo cp -p "${lbu_conf_backup}" "${lbu_conf}"
        rm -rf "${stage}"
        return 1
    fi
    if ! sudo grep -Fqx "LBU_BACKUPDIR=${stage}" "${lbu_conf}"; then
        sudo cp -p "${lbu_conf_backup}" "${lbu_conf}"
        rm -rf "${stage}"
        return 1
    fi
    if ! sudo lbu commit || [ ! -s "${candidate}" ]; then
        sudo cp -p "${lbu_conf_backup}" "${lbu_conf}"
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        rm -rf "${stage}"
        return 1
    fi
    sudo cp -p "${lbu_conf_backup}" "${lbu_conf}" || {
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        rm -rf "${stage}"
        return 1
    }

    # Compose the refreshed repository overlay as the base layer, then apply
    # the current runtime snapshot over it. This keeps user/runtime settings
    # authoritative while adding newly shipped files from the remote apkovl.
    # Do this only in the private staging directory; never unpack an archive
    # directly into the running root or an active partition.
    extract="${stage}/extract"
    repacked="${stage}/candidate.repacked"
    if ! sudo mkdir -p "${extract}" \
        || ! sudo chown root:root "${extract}" \
        || ! sudo chmod 0700 "${extract}" \
        || ! sudo tar -xzf "${baseline}" -C "${extract}"; then
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1
    fi

    # This is a repository-managed boot-time system script, not user state.
    # Keep the fresh baseline copy aside so an older live-root copy cannot
    # overwrite it when the lbu snapshot is layered over the baseline.
    managed_source="${stage}/rebuildnetifaces.repository"
    managed_target="${extract}/usr/local/sbin/rebuildnetifaces"
    netifaces_service_source="${stage}/mshell-netifaces.repository"
    netifaces_service_target="${extract}/etc/init.d/mshell-netifaces"
    netifaces_runlevel_target="${extract}/etc/runlevels/boot/mshell-netifaces"
    if [ -L "${managed_target}" ] || [ ! -f "${managed_target}" ] || [ ! -x "${managed_target}" ]; then
        echo "[APKVOL] Repository baseline is missing a regular executable rebuildnetifaces; persistence cancelled." >&2
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1
    fi
    managed_owner=$(sudo stat -c '%u:%g' "${managed_target}" 2>/dev/null) || managed_owner=""
    managed_mode=$(sudo stat -c '%a' "${managed_target}" 2>/dev/null) || managed_mode=""
    if [ "${managed_owner}" != "0:0" ] || [ "${managed_mode}" != "755" ] ||
       ! sudo cp -p "${managed_target}" "${managed_source}"; then
        echo "[APKVOL] Repository rebuildnetifaces has unexpected ownership or mode; persistence cancelled." >&2
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1
    fi

    # The early OpenRC service and its boot runlevel link are one managed
    # unit. The service must survive the runtime snapshot overlay, otherwise
    # the runlevel link becomes dangling and NIC reconciliation never runs.
    if [ -L "${netifaces_service_target}" ] || [ ! -f "${netifaces_service_target}" ] ||
       [ ! -x "${netifaces_service_target}" ] ||
       [ ! -L "${netifaces_runlevel_target}" ] ||
       [ "$(sudo readlink "${netifaces_runlevel_target}" 2>/dev/null)" != /etc/init.d/mshell-netifaces ]; then
        echo "[APKVOL] Repository baseline is missing a valid mshell-netifaces service or boot link; persistence cancelled." >&2
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1
    fi
    netifaces_service_owner=$(sudo stat -c '%u:%g' "${netifaces_service_target}" 2>/dev/null) || netifaces_service_owner=""
    netifaces_service_mode=$(sudo stat -c '%a' "${netifaces_service_target}" 2>/dev/null) || netifaces_service_mode=""
    if [ "${netifaces_service_owner}" != "0:0" ] || [ "${netifaces_service_mode}" != "755" ] ||
       ! sudo cp -p "${netifaces_service_target}" "${netifaces_service_source}" ||
       ! sudo cmp -s "${netifaces_service_target}" "${netifaces_service_source}"; then
        echo "[APKVOL] Repository mshell-netifaces service has unexpected content, ownership, or mode; persistence cancelled." >&2
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1
    fi
    netifaces_link_target="$(sudo readlink "${netifaces_runlevel_target}" 2>/dev/null)" || netifaces_link_target=""
    netifaces_link_owner=$(sudo stat -c '%u:%g' "${netifaces_runlevel_target}" 2>/dev/null) || netifaces_link_owner=""
    if [ "${netifaces_link_target}" != /etc/init.d/mshell-netifaces ] || [ "${netifaces_link_owner}" != "0:0" ]; then
        echo "[APKVOL] Cannot preserve the repository mshell-netifaces boot link; persistence cancelled." >&2
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1
    fi

    if ! sudo tar -xzf "${candidate}" -C "${extract}" \
        || ! sudo cp -p "${lbu_conf_backup}" "${extract}/etc/lbu/lbu.conf" \
        || ! sudo chown root:root "${extract}" \
        || ! sudo chmod 0755 "${extract}"; then
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1
    fi

    # Restore both pieces after applying the runtime snapshot. A snapshot may
    # contain a stale/missing service or a dangling runlevel link; neither is
    # allowed to replace the repository-managed pre-network hook.
    if [ ! -d "${extract}/etc/init.d" ] || [ -L "${extract}/etc/init.d" ] ||
       [ ! -d "${extract}/etc/runlevels/boot" ] || [ -L "${extract}/etc/runlevels/boot" ] ||
       { [ -e "${netifaces_service_target}" ] && [ ! -f "${netifaces_service_target}" ] && [ ! -L "${netifaces_service_target}" ]; } ||
       { [ -e "${netifaces_runlevel_target}" ] && [ ! -L "${netifaces_runlevel_target}" ] && [ ! -f "${netifaces_runlevel_target}" ]; }; then
        echo "[APKVOL] Runtime snapshot has unsafe mshell-netifaces service paths; persistence cancelled." >&2
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1
    fi
    if ! sudo rm -f -- "${netifaces_service_target}" "${netifaces_runlevel_target}" ||
       ! sudo cp -p "${netifaces_service_source}" "${netifaces_service_target}" ||
       ! sudo ln -s /etc/init.d/mshell-netifaces "${netifaces_runlevel_target}" ||
       ! sudo cmp -s "${netifaces_service_source}" "${netifaces_service_target}" ||
       [ "$(sudo stat -c '%u:%g:%a' "${netifaces_service_target}" 2>/dev/null)" != "${netifaces_service_owner}:755" ] ||
       [ ! -L "${netifaces_runlevel_target}" ] ||
       [ "$(sudo readlink "${netifaces_runlevel_target}" 2>/dev/null)" != /etc/init.d/mshell-netifaces ] ||
       [ "$(sudo stat -c '%u:%g' "${netifaces_runlevel_target}" 2>/dev/null)" != "${netifaces_link_owner}" ]; then
        echo "[APKVOL] Could not restore and verify the repository mshell-netifaces service and boot link; persistence cancelled." >&2
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1
    fi
    echo "[APKVOL] Preserved and verified mshell-netifaces service plus boot runlevel link."

    # Runtime configuration remains authoritative, but this one shipped
    # system helper must always come from the repository baseline. Reject
    # unexpected parent symlinks/non-directories rather than following them.
    if [ ! -d "${extract}/usr/local" ] || [ -L "${extract}/usr/local" ] ||
       [ ! -d "${extract}/usr/local/sbin" ] || [ -L "${extract}/usr/local/sbin" ] ||
       { [ -e "${managed_target}" ] && [ ! -f "${managed_target}" ] && [ ! -L "${managed_target}" ]; }; then
        echo "[APKVOL] Runtime snapshot has an unsafe rebuildnetifaces path; persistence cancelled." >&2
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1
    fi
    if [ -L "${managed_target}" ] && ! sudo rm -f -- "${managed_target}"; then
        echo "[APKVOL] Cannot replace the runtime rebuildnetifaces symlink; persistence cancelled." >&2
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1
    fi
    if ! sudo cp -p "${managed_source}" "${managed_target}" ||
       ! sudo cmp -s "${managed_source}" "${managed_target}" ||
       [ "$(sudo stat -c '%u:%g:%a' "${managed_target}" 2>/dev/null)" != "${managed_owner}:755" ]; then
        echo "[APKVOL] Could not restore and verify repository rebuildnetifaces; persistence cancelled." >&2
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1
    fi
    echo "[APKVOL] Preserved repository-managed rebuildnetifaces over the runtime snapshot."
    metadata_before="${stage}/metadata.before"
    metadata_after="${stage}/metadata.after"
    verify="${stage}/verify"
    if ! write_apkovl_metadata_manifest "${extract}" "${metadata_before}"; then
        echo "[APKVOL] Cannot record staged UID/GID/mode metadata; persistence cancelled." >&2
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1
    fi
    if ! sudo sh -c "cd '${extract}' && tar -czf '${repacked}' ." \
        || ! sudo mv -f "${repacked}" "${candidate}" \
        || ! sudo mkdir -p "${verify}" \
        || ! sudo chown root:root "${verify}" \
        || ! sudo chmod 0700 "${verify}" \
        || ! sudo tar -xzf "${candidate}" -C "${verify}" \
        || [ -L "${verify}/etc/init.d/mshell-netifaces" ] \
        || [ ! -f "${verify}/etc/init.d/mshell-netifaces" ] \
        || [ ! -x "${verify}/etc/init.d/mshell-netifaces" ] \
        || ! sudo cmp -s "${netifaces_service_source}" "${verify}/etc/init.d/mshell-netifaces" \
        || [ ! -L "${verify}/etc/runlevels/boot/mshell-netifaces" ] \
        || [ "$(sudo readlink "${verify}/etc/runlevels/boot/mshell-netifaces" 2>/dev/null)" != /etc/init.d/mshell-netifaces ] \
        || [ "$(sudo stat -c '%u:%g:%a' "${verify}/etc/init.d/mshell-netifaces" 2>/dev/null)" != "${netifaces_service_owner}:755" ] \
        || [ "$(sudo stat -c '%u:%g' "${verify}/etc/runlevels/boot/mshell-netifaces" 2>/dev/null)" != "${netifaces_link_owner}" ] \
        || ! write_apkovl_metadata_manifest "${verify}" "${metadata_after}" \
        || ! cmp -s "${metadata_before}" "${metadata_after}"; then
        echo "[APKVOL] Repacked archive changed member ownership or metadata; persistence cancelled." >&2
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1
    fi
    echo "[APKVOL] Verified UID/GID, mode, type, and path for every staged archive member."
    echo "[APKVOL] Refreshed repository overlay and current user state composed in staging."
    # Root extraction must preserve the original tar owners. Refuse to
    # activate an archive if any privileged member became tc-owned.
    for path in . etc/passwd etc/group etc/shadow etc/sudoers.d etc/sudoers.d/tc etc/lbu/lbu.conf; do
        owner=$(sudo stat -c '%u' "${extract}/${path}" 2>/dev/null) || owner=""
        if [ "${owner}" != 0 ]; then
            echo "[APKVOL] Candidate has invalid ownership for ${path}; persistence cancelled." >&2
            [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
            sudo rm -rf -- "${stage}"
            return 1
        fi
    done
    owner=$(sudo stat -c '%a' "${extract}" 2>/dev/null) || owner=""
    if [ "${owner}" != 755 ]; then
        echo "[APKVOL] Candidate root directory is not mode 0755; persistence cancelled." >&2
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1
    fi
    owner=$(sudo stat -c '%g' "${extract}/etc/shadow" 2>/dev/null) || owner=""
    if [ "${owner}" != 42 ]; then
        echo "[APKVOL] Candidate has an invalid shadow group; persistence cancelled." >&2
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1
    fi
    if [ -L "${extract}/etc/sudoers.d/tc" ] || [ ! -f "${extract}/etc/sudoers.d/tc" ]; then
        echo "[APKVOL] Candidate has an invalid sudoers file type; persistence cancelled." >&2
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1
    fi
    owner=$(sudo stat -c '%a' "${extract}/etc/sudoers.d/tc" 2>/dev/null) || owner=""
    case "${owner}" in 400|440) ;; *)
        echo "[APKVOL] Candidate has unsafe sudoers permissions; persistence cancelled." >&2
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1 ;;
    esac
    if [ ! -L "${extract}/home/tc/user_config.json" ] ||
       [ "$(sudo readlink "${extract}/home/tc/user_config.json" 2>/dev/null)" != /mnt/tcrp/user_config.json ]; then
        echo "[APKVOL] Candidate is missing the expected user_config.json link; persistence cancelled." >&2
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1
    fi
    tar -tzf "${candidate}" >/dev/null 2>&1 || {
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1
    }
    if ! tar -tvzf "${candidate}" | awk '
        $NF == "./" {
            found = 1
            root_owner = ($2 == "root/root" || $2 == "0/0" || ($2 == "0" && $3 == "root" && $4 == "root"))
            if ($1 != "drwxr-xr-x" || !root_owner) bad = 1
        }
        END { exit (!found || bad) }
    '; then
        echo "[APKVOL] Candidate root directory is not root:root mode 0755; persistence cancelled." >&2
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1
    fi

    # Copy within P4 and rename only after the candidate is known-good.
    sudo cp "${candidate}" "${active}.new" || {
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1
    }
    if ! sudo tar -tzf "${active}.new" >/dev/null 2>&1 || ! sudo mv -f "${active}.new" "${active}"; then
        sudo rm -f "${active}.new"
        [ -f "${active_backup}" ] && sudo cp "${active_backup}" "${active}"
        sudo rm -rf -- "${stage}"
        return 1
    fi
    if ! sudo sync || ! sudo cmp -s "${candidate}" "${active}" ||
       ! sudo tar -tzf "${active}" >/dev/null 2>&1; then
        echo "[APKVOL] Activated P4 archive failed read-back verification; restoring the previous archive." >&2
        if [ -f "${active_backup}" ]; then
            sudo cp "${active_backup}" "${active}" || return 1
        else
            sudo rm -f "${active}" || return 1
        fi
        sudo rm -rf -- "${stage}"
        return 1
    fi
    sudo rm -rf -- "${stage}"
    echo "[APKVOL] Staged Alpine persistence verified and activated."
}
function ensure_alpine_partition_recovery_before_backup() {
    # A Docker build container shares the host mount namespace and works on a
    # mapped private loader image. Its P3/P4 mounts are build inputs, not the
    # booted Alpine system's recovery targets.
    if [ "${MSHELL_DOCKER_BUILDER:-0}" = "1" ]; then
        echo "[RECOVERY] Skipping P3/P4 recovery before backup in Docker builder mode."
        return 0
    fi

    is_alpine || return 0

    local recovery_helper="/home/tc/tools/recover-alpine-p3.sh"
    if [ ! -r "${recovery_helper}" ] ||
       ! grep -q 'p3_state_ok()' "${recovery_helper}" 2>/dev/null ||
       ! grep -q -- '--ensure' "${recovery_helper}" 2>/dev/null ||
       ! sh -n "${recovery_helper}" 2>/dev/null; then
        echo "[RECOVERY] Valid P3/P4 recovery helper is unavailable at ${recovery_helper}; refusing persistence backup." >&2
        return 1
    fi

    echo "[RECOVERY] Verifying P3/P4 before persistence backup..."
    if ! sudo sh "${recovery_helper}" --ensure; then
        echo "[RECOVERY] P3/P4 verification or repair failed; persistence backup is cancelled." >&2
        return 1
    fi
}

function backup_alpine_persistence() {
    # Docker builder mode operates on a mapped loader image. Never write its
    # container overlay or remote baseline into host P4.
    if [ "${MSHELL_DOCKER_BUILDER:-0}" = "1" ]; then
        echo "[BACKUP] Docker builder: skipping Alpine apkovl persistence."
        return 0
    fi
    is_alpine || return 0

    ensure_alpine_partition_recovery_before_backup || return 1
    echo "[BACKUP] Alpine: syncing the repository baseline and staging a verified P4 apkovl..."
    persist_alpine_apkovl_safely
}

function backuploader() {

    # getlatestmshell() may update my.sh.gz while an older menu.sh process is
    # still running. That process cannot execute the newly extracted menu.sh,
    # but it re-sources the new functions.sh and immediately calls
    # `rploader backup`. Guard here so first-run post-update backups cannot
    # persist a damaged P3/P4 state before the updated menu's startup check.
    ensure_alpine_partition_recovery_before_backup || return 1

    # Define the path to the file
    local FILE_PATH="/opt/.filetool.lst"

    sudo ln -sf /home/tc/menu.sh /usr/bin/menu.sh
    sudo ln -sf /home/tc/monitor.sh /usr/bin/monitor.sh
    sudo ln -sf /home/tc/ntp.sh /usr/bin/ntp.sh

    # Define the patterns to be added
    PATTERNS=("etc/motd" "usr/bin/menu.sh" "usr/bin/monitor.sh" "usr/bin/ntp.sh" "usr/sbin/sz" "usr/sbin/rz" "usr/local/bin/bspatch" "usr/bin/pigz")
    
    # 파일이 존재하고 FILE_PATH에 없는 경우만 추가
    for pattern in "${PATTERNS[@]}"; do
        if [ -f "/$pattern" ]; then
            # 중복 확인 후 추가
            if [ -f "$FILE_PATH" ] && grep -qF "$pattern" "$FILE_PATH"; then
                echo "Already exists in list: $pattern" >&2
            else
                echo "$pattern" >> "$FILE_PATH"
                echo "Added to backup list: $pattern" >&2
            fi
        else
            echo "File not found, skipping: /$pattern" >&2
        fi
    done 2>/dev/null  # 전체 오류 출력 억제


    local thread=$(nproc)
    local backup_path="/mnt/${tcrppart}"
    local auxfiles_path="${backup_path}/auxfiles"
    local shm_path="/dev/shm"
    
    # 로깅 함수 (기존 코드와 호환)
    local log_prefix="[BACKUP]"
    
    echo "${log_prefix} Backup loader process starting..."
    
    # ========================================================================
    # STEP 1: /mnt/${tcrppart}의 여유공간 계산
    # ========================================================================
    echo "${log_prefix} Calculating available space on ${backup_path}..."
    
    local avail_space_kb=$(df "${backup_path}" | tail -1 | awk '{print $4}')
    local avail_space_mb=$((avail_space_kb / 1024))
    
    echo "${log_prefix} Available space: ${avail_space_mb} MB"
    
    # 필요한 최소 여유공간 (버퍼: 100MB)
    local min_required_space=$((150 + 100))  # xtcrp.tgz + mydata.tgz + 버퍼
    
    if [ ${avail_space_mb} -lt ${min_required_space} ]; then
        echo "${log_prefix} WARNING: Low disk space (${avail_space_mb}MB < ${min_required_space}MB)"
        echo "${log_prefix} Will attempt to free up space by removing old .pat files..."
    fi
    
    # ========================================================================
    # STEP 2: /dev/shm에서 xtcrp.tgz 압축
    # ========================================================================
    echo "${log_prefix} Compressing xtcrp to ${shm_path}/xtcrp.tgz..."
    
    local xtcrp_shm="${shm_path}/xtcrp.tgz"
    local xtcrp_dest="${backup_path}/xtcrp.tgz"
    local alpine_no_mydata=0

    # The Docker image's loop number is disposable. Preserve the stable P3
    # alias in xtcrp.tgz so a later restore on the physical loader does not
    # recreate a dangling /mnt/loopNp3/auxfiles link.
    if [ "${MSHELL_DOCKER_BUILDER:-0}" = "1" ] && [ -L /home/tc/custom-module ]; then
        local custom_module_target
        custom_module_target="$(readlink /home/tc/custom-module)"
        if [ "${custom_module_target}" = "${backup_path}/auxfiles" ]; then
            ln -sfn /mnt/tcrp/auxfiles /home/tc/custom-module || return 1
        elif [ "${custom_module_target}" != "/mnt/tcrp/auxfiles" ]; then
            echo "${log_prefix} ERROR: Unexpected custom-module link: ${custom_module_target}" >&2
            return 1
        fi
    fi
    
    # 기존 /dev/shm 파일 정리
    if [ -f "${xtcrp_shm}" ]; then
        sudo rm -f "${xtcrp_shm}"
    fi
    
    # xtcrp 압축 (ramdisk에서 수행하여 속도 향상)
    if [ "${BUS}" != "block" ]; then
        # BIOS_CNT가 1이고 FRKRNL이 YES인 경우 특별 처리
        if [ ${BIOS_CNT} -eq 1 ] && [ "${FRKRNL}" = "YES" ]; then
            backupxtcrp "${backup_path}"
            return $?
        else
            # 표준 백업: tar + pigz 사용
            if ! sudo sh -c "cd . && tar -cf - . | pigz -p ${thread}" > "${xtcrp_shm}" 2>/dev/null; then
                echo "${log_prefix} ERROR: Failed to create xtcrp.tgz in ${shm_path}!"
                return 1
            fi
        fi
    else
        # BUS == block 인 경우
        if ! sudo sh -c "cd . && tar -cf - . | pigz -p ${thread}" > "${xtcrp_shm}" 2>/dev/null; then
            echo "${log_prefix} ERROR: Failed to create xtcrp.tgz in ${shm_path}!"
            return 1
        fi
    fi
    
    echo "${log_prefix} xtcrp.tgz created successfully in ${shm_path}"
    
    # ========================================================================
    # STEP 3: /dev/shm에서 mydata.tgz 압축
    # ========================================================================
    echo "${log_prefix} Compressing mydata to ${shm_path}/mydata.tgz..."
    
    local mydata_shm="${shm_path}/mydata.tgz"
    local mydata_dest="${backup_path}/mydata.tgz"
    
    # 기존 /dev/shm 파일 정리
    if [ -f "${mydata_shm}" ]; then
        sudo rm -f "${mydata_shm}"
    fi
    
    if [ "${FRKRNL}" = "YES" ]; then
        # 기존 mydata.tgz가 있으면 먼저 처리
        if [ -f "${mydata_dest}" ]; then
            local home_size=$(du -sh /home/tc | awk '{print $1}')
            echo "${log_prefix} Current /home/tc size: ${home_size}"
            echo "${log_prefix} Please ensure using latest 1GB img before backup"
            echo "${log_prefix} Note: Keep /home/tc size less than 1GB for image compatibility"
            
            # 기존 파일에 새로운 userconfig.json 추가
            echo "${log_prefix} Adding updated userconfig.json to mydata.tgz..."
        else
            echo "${log_prefix} Creating new mydata.tgz..."
        fi

        local existing_file="/mnt/tcrp/mydatab.tgz"
        local extract_dir="${shm_path}/mydatab"
        
        # /mnt/tcrp/mydatab.tgz 존재 확인 및 처리
        if [ -f "${existing_file}" ]; then
            sudo rm -rf "${extract_dir}"
            sudo mkdir -p "${extract_dir}"
            if ! sudo tar -xzf "${existing_file}" -C "${extract_dir}"; then
                echo "${log_prefix} ERROR: Failed to extract ${existing_file} to ${extract_dir}!"
                read answer
                return 1
            fi
            
            # /home/tc 내용을 /dev/shm/mydatab에 overwrite copy
            if ! sudo cp -a /home/tc/ "${extract_dir}/home/"; then
                echo "${log_prefix} ERROR: Failed to rsync /home/tc to ${extract_dir}!"
                read answer
                return 1
            fi
            
            # /dev/shm/mydatab를 루트처럼 사용해 압축 (절대경로처럼 동작)
            if ! sudo sh -c \
                "cd ${extract_dir} && \\
                 tar -cf - . | \\
                 pigz -p ${thread}" > "${mydata_shm}" 2>/dev/null; then
                echo "${log_prefix} ERROR: Failed to create mydata.tgz from ${extract_dir}!"
                read answer
                return 1
            fi
            sudo rm -rf "${extract_dir}"
        fi
        
    else
        if is_alpine; then
            backup_alpine_persistence || return 1
            alpine_no_mydata=1
        else
            sudo /bin/tar -C / -T /opt/.filetool.lst -X /opt/.xfiletool.lst -cf - | pigz -p ${thread} > ${shm_path}/mydata.tgz
        fi
    fi
    
    if [ ${alpine_no_mydata} -eq 0 ]; then
        echo "${log_prefix} mydata.tgz created successfully in ${shm_path}"
    else
        echo "${log_prefix} Alpine: skipping mydata.tgz (using apkovl)"
    fi
    
    # ========================================================================
    # STEP 4: /dev/shm 파일 크기 확인 및 공간 부족 시 처리
    # ========================================================================
    echo "${log_prefix} Checking total backup size..."
    
    local xtcrp_size=0
    local mydata_size=0
    local total_backup_size=0
    
    if [ -f "${xtcrp_shm}" ]; then
        xtcrp_size=$(stat -f%z "${xtcrp_shm}" 2>/dev/null || stat -c%s "${xtcrp_shm}" 2>/dev/null)
        xtcrp_size=$((xtcrp_size / 1024 / 1024))  # Convert to MB
    fi
    
    if [ ${alpine_no_mydata} -eq 0 ] && [ -f "${mydata_shm}" ]; then
        mydata_size=$(stat -f%z "${mydata_shm}" 2>/dev/null || stat -c%s "${mydata_shm}" 2>/dev/null)
        mydata_size=$((mydata_size / 1024 / 1024))  # Convert to MB
    fi
    
    total_backup_size=$((xtcrp_size + mydata_size))
    
    echo "${log_prefix} Backup sizes - xtcrp: ${xtcrp_size}MB, mydata: ${mydata_size}MB, total: ${total_backup_size}MB"
    echo "${log_prefix} Available space: ${avail_space_mb}MB"
    
    # 여유공간이 부족한 경우 처리
    if [ ${avail_space_mb} -lt $((total_backup_size + 50)) ]; then
        echo "${log_prefix} WARNING: Insufficient space detected!"
        echo "${log_prefix} Attempting to free space by removing old .pat files..."
        
        # 여유공간 충분할 때까지 .pat 파일 삭제
        while [ ${avail_space_mb} -lt $((total_backup_size + 50)) ]; do
            if [ ! -d "${auxfiles_path}" ]; then
                echo "${log_prefix} ERROR: ${auxfiles_path} directory not found!"
                return 1
            fi
            
            # .pat 파일 목록 확인
            local pat_files=($(find "${auxfiles_path}" -maxdepth 1 -name "*.pat" -type f 2>/dev/null))
            
            if [ ${#pat_files[@]} -eq 0 ]; then
                echo "${log_prefix} ERROR: No .pat files found to delete!"
                echo "${log_prefix} Backup aborted due to insufficient space!"
                return 1
            fi
            
            # 임의의 .pat 파일 선택 (RANDOM 사용)
            local random_idx=$((RANDOM % ${#pat_files[@]}))
            local pat_file_to_delete="${pat_files[${random_idx}]}"
            local pat_filename=$(basename "${pat_file_to_delete}")
            
            echo "${log_prefix} Deleting ${pat_filename}..."
            
            # sudo 권한으로 파일 삭제 (기존 로직 참조)
            if sudo rm -vf "${pat_file_to_delete}" 2>/dev/null; then
                local pat_size=$(stat -f%z "${pat_file_to_delete}" 2>/dev/null || stat -c%s "${pat_file_to_delete}" 2>/dev/null)
                pat_size=$((pat_size / 1024 / 1024))
                echo "${log_prefix} Successfully deleted ${pat_filename} (${pat_size}MB recovered)"
                
                # 여유공간 재계산
                avail_space_kb=$(df "${backup_path}" | tail -1 | awk '{print $4}')
                avail_space_mb=$((avail_space_kb / 1024))
                echo "${log_prefix} Available space after cleanup: ${avail_space_mb}MB"
            else
                echo "${log_prefix} ERROR: Failed to delete ${pat_filename}!"
                return 1
            fi
        done
    fi
    
    # ========================================================================
    # STEP 5: /dev/shm에서 최종 목적지로 파일 이동
    # ========================================================================
    echo "${log_prefix} Moving backup files to ${backup_path}..."
    backup_loader
    # xtcrp.tgz 이동
    if [ -f "${xtcrp_shm}" ]; then
        if sudo dd if="${xtcrp_shm}" of="${xtcrp_dest}" conv=fsync status=progress 2>/dev/null; then
            echo "${log_prefix} xtcrp.tgz moved successfully"
        else
            echo "${log_prefix} ERROR: Failed to move xtcrp.tgz!"
            return 1
        fi
    fi
    
    # mydata.tgz 이동 (Alpine은 lbu/apkovl을 사용하므로 생략)
    if [ ${alpine_no_mydata} -eq 0 ] && [ -f "${mydata_shm}" ]; then
        if sudo dd if="${mydata_shm}" of="${mydata_dest}" conv=fsync status=progress 2>/dev/null; then
            echo "${log_prefix} mydata.tgz moved successfully"
        else
            echo "${log_prefix} ERROR: Failed to move mydata.tgz!"
            return 1
        fi
    fi
    
    # ========================================================================
    # STEP 6: /dev/shm 정리 및 마무리
    # ========================================================================
    echo "${log_prefix} Cleaning up temporary files..."
    
    sudo rm -f "${xtcrp_shm}" "${mydata_shm}"
    
    # fsync로 디스크 동기화
    sync
    sudo sync
    
    if [ $? -eq 0 ]; then
        echo "${log_prefix} Backup completed successfully!"
        return 0
    else
        echo "${log_prefix} ERROR: Backup completed with errors!"
        return 1
    fi
}

function backuploader_old() {

  thread=$(nproc)
  if [ "${BUS}" != "block"  ]; then
#Apply pigz for fast backup  
    getpigz

    # backup xtcrp together
    if [[ $BIOS_CNT -eq 1 ]] && [ "$FRKRNL" = "YES" ]; then
        backupxtcrp "/mnt/${tcrppart}"
        return
    else
        sudo sh -c "tar -cf - ./ | pigz -p ${thread} > /mnt/${tcrppart}/xtcrp.tgz"
        if [ $? -ne 0 ]; then
            cecho r "An error occurred while backing up the loader!!!"
        else
            cecho y "Successfully backed up the loader!!!"
        fi
    fi    

    if [ "$FRKRNL" = "YES" ]; then
        TGZ_FILE="/mnt/${tcrppart}/mydata.tgz"
        TAR_UNZIPPED="/mnt/${tcrppart}/mydata.tar"
        SOURCE_FILE="/home/tc/user_config.json"
        # Check if the compressed file exists
        if [ -f "$TGZ_FILE" ]; then
            echo "Adding ${SOURCE_FILE} to ${TGZ_FILE} !!!"
            # Decompress the existing archive
            sudo gunzip "$TGZ_FILE"
            # Add the file to the archive
            sudo tar --append -C / --file="$TAR_UNZIPPED" "$SOURCE_FILE"
            # Compress the archive again and save with the original name
            sudo sh -c "gzip -c $TAR_UNZIPPED > $TGZ_FILE"
            # Remove the decompressed temporary file
            sudo rm "$TAR_UNZIPPED"
        fi
        return
    fi
    
    #if [ $(cat /usr/bin/filetool.sh | grep pigz | wc -l ) -eq 0 ]; then
    #    sudo sed -i "s/\-czvf/\-cvf \- \| pigz -p "${thread}" \> \/dev\/shm\/\${MYDATA}.tgz \&\& cp \/dev\/shm\/\${MYDATA}.tgz /g" /usr/bin/filetool.sh
    #    sudo sed -i "s/\-czf/\-cf \- \| pigz -p "${thread}" \> \/dev\/shm\/\${MYDATA}.tgz \&\& cp \/dev\/shm\/\${MYDATA}.tgz /g" /usr/bin/filetool.sh
    #fi
  fi  
#    loaderdisk=$(mount | grep -i optional | grep cde | awk -F / '{print $3}' | uniq | cut -c 1-3)
    homesize=$(du -sh /home/tc | awk '{print $1}')

    echo "Please make sure you are using the latest 1GB img before using backup option"
    echo "Current /home/tc size is $homesize , try to keep it less than 1GB as it might not fit into your image"

    echo "Should i update the $loaderdisk with your current files [Yy/Nn]"
    readanswer
    if [ -n "$answer" ] && [ "$answer" = "Y" ] || [ "$answer" = "y" ]; then
        # Define the path to the file
        FILE_PATH="/opt/.filetool.lst"

        sudo ln -sf /home/tc/menu.sh /usr/bin/menu.sh
        sudo ln -sf /home/tc/monitor.sh /usr/bin/monitor.sh
        sudo ln -sf /home/tc/ntp.sh /usr/bin/ntp.sh

        # Define the patterns to be added
        PATTERNS=("etc/motd" "usr/bin/menu.sh" "usr/bin/monitor.sh" "usr/bin/ntp.sh" "usr/sbin/sz" "usr/sbin/rz" "usr/local/bin/bspatch" "usr/bin/pigz")
        
        # 파일이 존재하고 FILE_PATH에 없는 경우만 추가
        for pattern in "${PATTERNS[@]}"; do
            if [ -f "/$pattern" ]; then
                # 중복 확인 후 추가
                if [ -f "$FILE_PATH" ] && grep -qF "$pattern" "$FILE_PATH"; then
                    echo "Already exists in list: $pattern" >&2
                else
                    echo "$pattern" >> "$FILE_PATH"
                    echo "Added to backup list: $pattern" >&2
                fi
            else
                echo "File not found, skipping: /$pattern" >&2
            fi
        done 2>/dev/null  # 전체 오류 출력 억제

        if is_alpine; then
            backup_alpine_persistence || return 1
            backup_loader
        else
            cecho y "Backing up home files to /mnt/${tcrppart}/mydata.tgz"
            sudo /bin/tar -C / -T /opt/.filetool.lst -X /opt/.xfiletool.lst -cf - | pigz -p ${thread} > /dev/shm/mydata.tgz
            backup_loader
            sudo dd if=/dev/shm/mydata.tgz of=/mnt/${tcrppart}/mydata.tgz conv=fsync status=progress
            if [ $? -ne 0 ]; then
                echo "Error: Couldn't backup files"
            fi
        fi
    else
        echo "OK, keeping last status"
    fi

}

function checkfilechecksum() {

    local FILE="${1}"
    local EXPECTED_SHA256="${2}"
    local SHA256_RESULT=$(sha256sum ${FILE})
    if [ "${SHA256_RESULT%% *}" != "${EXPECTED_SHA256}" ]; then
        echo "The ${FILE} is corrupted, expected sha256 checksum ${EXPECTED_SHA256}, got ${SHA256_RESULT%% *}"
        #rm -f "${FILE}"
        #echo "Deleted corrupted file ${FILE}. Please re-run your action!"
        echo "Please delete the file ${FILE} manualy and re-run your command!"
        exit 99
    fi

}

function mshell_wifi_variant() {
    local target="$1" aliases="$2" dev modalias row_target variant pattern found="" matched
    [ -r "$aliases" ] || return 1
    for dev in /sys/bus/pci/devices/*; do
        [ -r "$dev/class" ] && [ -r "$dev/modalias" ] || continue
        case "$(cat "$dev/class")" in 0x0280*) ;; *) continue ;; esac
        modalias=$(cat "$dev/modalias") || return 1
        matched=""
        while read -r row_target variant pattern; do
            [ "$row_target" = "$target" ] || continue
            case "$variant" in wifi|wifi-intel|wifi-intel-legacy) ;; *) return 1 ;; esac
            if [[ "$modalias" == $pattern ]]; then
                # Exact DVM device/subsystem matches take precedence over
                # the modern driver's broad PCI aliases.
                if [ -z "$matched" ] || [ "$variant" = wifi-intel-legacy ]; then matched=$variant; fi
            fi
        done < "$aliases"
        if [ -z "$matched" ]; then
            case "$modalias" in pci:v00008086*bc02sc80*) echo '[wifi] Unsupported Intel PCI device' >&2; return 1 ;; esac
            continue
        fi
        [ -z "$found" ] || [ "$found" = "$matched" ] || { echo '[wifi] Conflicting Wi-Fi stacks' >&2; return 1; }
        found=$matched
    done
    # USB Wi-Fi and non-Intel devices without a PCI match use the generic pack.
    printf '%s\n' "${found:-wifi}"
}

function tcrpfriendentry() {
    local wifi_args= wifi_initrd= wifi_title=
    if [ "${1:-0}" = 1 ]; then
        wifi_args=' mshell.friend_wifi=1'
        wifi_initrd=' /firmwarewifi.cpio.gz'
        wifi_title=' Wi-Fi'
    fi
    cat <<EOF
menuentry 'Tiny Core Friend${wifi_title} $MODEL ${BUILD} Update ${smallfixnumber} ${DMPM} ${MDLNAME}:${MLMETHOD} v${rploaderver}' {
        savedefault
        search --set=root --fs-uuid $usbpart3uuid --hint hd0,msdos3
        echo Loading Linux...
        linux /bzImage-friend loglevel=3 waitusb=5 vga=791 net.ifnames=0 biosdevname=0 console=ttyS0,115200n8${wifi_args}
        echo Loading initramfs...
        initrd /initrd-friend${wifi_initrd}
        echo Booting TinyCore Friend
        set gfxpayload=1024x768x16,1024x768
}
EOF
}

function tcrpentry_junior() {
    local wifi_args= wifi_initrd= wifi_title=
    if [ "${1:-0}" = 1 ]; then
        wifi_args=' mshell.friend_wifi=1'
        wifi_initrd=' /firmwarewifi.cpio.gz'
        wifi_title=' Wi-Fi'
    fi
    cat <<EOF
menuentry 'Re-Install DSM${wifi_title} of $MODEL ${BUILD} Update ${smallfixnumber} ${DMPM} ${MDLNAME}:${MLMETHOD}' {
        savedefault
        search --set=root --fs-uuid $usbpart3uuid --hint hd0,msdos3
        echo Loading Linux...
        linux /bzImage-friend loglevel=3 waitusb=5 vga=791 net.ifnames=0 biosdevname=0 console=ttyS0,115200n8 force_junior${wifi_args}
        echo Loading initramfs...
        initrd /initrd-friend${wifi_initrd}
        echo Booting TinyCore Friend
        set gfxpayload=1024x768x16,1024x768
}
EOF
}

function mshell_friend_wifi_entry_ready() {
    local cfg="$1" dir="$2" expected actual
    [ -r "$cfg" ] && [ -s "$dir/firmwarewifi.cpio.gz" ] && [ -r "$dir/firmwarewifi.cpio.gz.sha256" ] || return 1
    jq -e '(.wifi.ssid | type == "string" and length > 0) and (.wifi.psk | type == "string" and length == 64 and (explode | all((. >= 48 and . <= 57) or (. >= 65 and . <= 70) or (. >= 97 and . <= 102))))' "$cfg" >/dev/null 2>&1 || return 1
    expected=$(awk '$2 == "firmwarewifi.cpio.gz" && length($1) == 64 && $1 !~ /[^[:xdigit:]]/ {print tolower($1)}' "$dir/firmwarewifi.cpio.gz.sha256")
    [ "${#expected}" -eq 64 ] || return 1
    actual=$(sha256sum "$dir/firmwarewifi.cpio.gz" | awk '{print tolower($1)}') || return 1
    [ "$actual" = "$expected" ] && gzip -t "$dir/firmwarewifi.cpio.gz" 2>/dev/null
}

function mshell_friend_wifi_prepare_archive() {
    local cfg="$1" dir="$2" tmp stage_pack stage_hash result=1
    local base="${MSHELL_FRIEND_WIFI_BASE_URL:-https://raw.githubusercontent.com/PeterSuh-Q3/tcrp-modules/main/firmware/common}"
    mshell_friend_wifi_entry_ready "$cfg" "$dir" && return 0
    tmp=$(mktemp -d /tmp/mshell-friend-firmware.XXXXXX) || return 1
    if curl -fsSL --retry 2 --connect-timeout 15 "$base/firmwarewifi.cpio.gz.sha256" -o "$tmp/firmwarewifi.cpio.gz.sha256" && \
       curl -fsSL --retry 2 --connect-timeout 15 "$base/firmwarewifi.cpio.gz" -o "$tmp/firmwarewifi.cpio.gz" && \
       mshell_friend_wifi_entry_ready "$cfg" "$tmp"; then
        stage_pack=$(sudo mktemp "$dir/.firmwarewifi-pack.XXXXXX") || stage_pack=
        stage_hash=$(sudo mktemp "$dir/.firmwarewifi-hash.XXXXXX") || stage_hash=
        if [ -n "$stage_pack" ] && [ -n "$stage_hash" ] && \
           sudo install -m 644 "$tmp/firmwarewifi.cpio.gz" "$stage_pack" && \
           sudo install -m 644 "$tmp/firmwarewifi.cpio.gz.sha256" "$stage_hash" && \
           sudo mv -f "$stage_pack" "$dir/firmwarewifi.cpio.gz" && \
           sudo mv -f "$stage_hash" "$dir/firmwarewifi.cpio.gz.sha256" && \
           mshell_friend_wifi_entry_ready "$cfg" "$dir"; then
            result=0
        fi
        [ -z "$stage_pack" ] || sudo rm -f "$stage_pack"
        [ -z "$stage_hash" ] || sudo rm -f "$stage_hash"
    fi
    rm -f "$tmp/firmwarewifi.cpio.gz" "$tmp/firmwarewifi.cpio.gz.sha256"
    rmdir "$tmp" 2>/dev/null || true
    return "$result"
}

function xtcrpconfigureentry() {
    local entry_title="${1:-xTCRP Configure Boot Loader (Loader Build)}"
    cat <<EOF
menuentry '${entry_title}' {
        savedefault
        search --set=root --fs-uuid $usbpart3uuid --hint hd0,msdos3
        echo Loading Linux...
        linux /bzImage-friend loglevel=3 waitusb=5 vga=791 net.ifnames=0 biosdevname=0 console=ttyS0,115200n8 IWANTTOCONFIGURE
        echo Loading initramfs to configure loader...
        initrd /initrd-friend
        echo Loding RAMDISK to configure loader...
        set gfxpayload=1024x768x16,1024x768
}
EOF
}

function postupdateentry() {
    cat <<EOF
menuentry 'Tiny Core PostUpdate (RamDisk Update) $MODEL ${BUILD} Update ${smallfixnumber} ${DMPM} ${MDLNAME}:${MLMETHOD}' {
        savedefault
        search --set=root --fs-uuid $usbpart3uuid --hint hd0,msdos3
        echo Loading Linux...
        linux /bzImage-friend loglevel=3 waitusb=5 vga=791 net.ifnames=0 biosdevname=0 
        echo Loading initramfs...
        initrd /initrd-friend
        echo Booting TinyCore Friend
        set gfxpayload=1024x768x16,1024x768
}
EOF
}

function tinyjotfunc() {
    cat <<EOF
function savedefault {
    saved_entry="\${chosen}"
    save_env --file \$prefix/grubenv saved_entry
    set gfxpayload=keep
    set color_normal=green/black    
    echo "TCRP-MSHELL Direct-Boot Version : ${rploaderver}"
    echo "BUS Type:   ${BUS}"
    echo -n "Boot Time: "; date
    echo ""
    echo "Model   : ${MODEL}(${ORIGIN_PLATFORM})"
    echo "Version : ${BUILD}"
    echo "Kernel  : ${KVER}"
    echo "Module  : ${MDLNAME}-${MLMETHOD}"
    echo "DMI     : $(dmesg 2>/dev/null | grep -i "DMI:" | head -1 | sed 's/\[.*\] DMI: //i')"
    echo "CPU     : $(awk -F': ' '/model name/ {print $2}' /proc/cpuinfo | uniq)"
    echo "MEM     : $(awk '/MemTotal:/ {printf "%.2f", $2 / 1024}' /proc/meminfo) MB"
    echo ""
    set color_normal=light-cyan/black
    echo "Cmdline:"
    echo "${CMD_LINE}"
    echo ""
    echo "Access http://find.synology.com/ or http://${IP}:5000 to connect the DSM via web."
    echo ""
}    
EOF
}

function tcrpjotentry() {
    cat <<EOF
menuentry 'RedPill $MODEL ${BUILD} Direct-Boot (USB/SATA, Verbose, ${DMPM} ${MDLNAME}-${MLMETHOD})' {
        savedefault
        search --set=root --fs-uuid 6234-C863 --hint hd0,msdos3
        echo Loading DSM Linux... ${DMPM}
        linux /zImage-dsm ${CMD_LINE}
        echo Loading DSM initramfs...
        initrd /initrd-dsm
        echo Starting kernel with USB/SATA boot
        echo
        echo "HTTP, Synology Web Assistant (BusyBox httpd) service may take 20 - 40 seconds."
        echo "(Network access is not immediately available)"
        echo "Kernel loading has started, nothing will be displayed here anymore ..."
        echo -en "Enter the following address in your web browser :"
        echo " http://${IP}:5000"
}
EOF
}

function tcrpjot_junior() {
    cat <<EOF
menuentry 'Re-Install DSM of $MODEL ${BUILD} Direct-Boot Update 0 ${DMPM} ${MDLNAME}-${MLMETHOD}' {    
        savedefault
        search --set=root --fs-uuid 6234-C863 --hint hd0,msdos3
        echo Loading DSM Linux... ${DMPM}
        linux /zImage-dsm ${CMD_LINE} force_junior
        echo Loading DSM initramfs...
        initrd /initrd-dsm
        echo Starting kernel with USB/SATA boot
        echo
        echo "HTTP, Synology Web Assistant (BusyBox httpd) service may take 20 - 40 seconds."
        echo "(Network access is not immediately available)"
        echo "Kernel loading has started, nothing will be displayed here anymore ..."
        echo -en "Enter the following address in your web browser :"
        echo " http://${IP}:5000"
}
EOF
}

function showsyntax() {
    cat <<EOF
$(basename ${0})

Version : $rploaderver
----------------------------------------------------------------------------------------

Usage: ${0} <action> <platform version> <static or compile module> [extension manager arguments]

Actions: build, ext, download, clean, listmod, serialgen, identifyusb, patchdtc, 
satamap, backup, backuploader, restoreloader, restoresession, mountdsmroot, postupdate,
mountshare, version, monitor, getgrubconf, help

----------------------------------------------------------------------------------------
Available platform versions:
----------------------------------------------------------------------------------------
$(getPlatforms)
----------------------------------------------------------------------------------------
Check custom_config.json for platform settings.
EOF
}

function showhelp() {
    cat <<EOF
$(basename ${0})

Version : $rploaderver
----------------------------------------------------------------------------------------
Usage: ${0} <action> <platform version> <static or compile module> [extension manager arguments]

Actions: build, ext, download, clean, listmod, serialgen, identifyusb, patchdtc, 
satamap, backup, backuploader, restoreloader, restoresession, mountdsmroot, postupdate, 
mountshare, version, monitor, bringfriend, downloadupgradepat, help 

- build <platform> <option> : 
  Build the 💊 RedPill LKM and update the loader image for the specified platform version and update
  current loader.

  Valid Options:     static/compile/manual/junmod/withfriend

  ** withfriend add the TCRP friend and a boot option for auto patching 
  
- ext <platform> <option> <URL> 
  Manage extensions using redpill extension manager. 

  Valid Options:  add/force_add/info/remove/update/cleanup/auto . Options after platform 
  
  Example: 
  rploader ext apollolake-7.0.1-42218 add https://raw.githubusercontent.com/PeterSuh-Q3/rp-ext/master/e1000/rpext-index.json
  or for auto detect use 
  rploader ext apollolake-7.0.1-42218 auto 
  
- download <platform> :
  Download redpill sources only
  
- clean :
  Removes all cached and downloaded files and starts over clean
 
- listmods <platform>:
  Tries to figure out any required extensions. This usually are device modules
  
- serialgen <synomodel> <option> :
  Generates a serial number and mac address for the following platforms 
  DS3615xs DS3617xs DS916+ DS918+ DS920+ DS3622xs+ FS6400 DVA3219 DVA3221 DS1621+ DVA1622 DS2422+ RS4021xs+ DS923+
  
  Valid Options :  realmac , keeps the real mac of interface eth0
  
- identifyusb :    
  Tries to identify your loader usb stick VID:PID and updates the user_config.json file 
  
- patchdtc :       
  Tries to identify and patch your dtc model for your disk and nvme devices. If you want to have 
  your manually edited dts file used convert it to dtb and place it under /home/tc/custom-modules
  
- satamap :
  Tries to identify your SataPortMap and DiskIdxMap values and updates the user_config.json file 
  
- backup :
  Backup and make changes /home/tc changed permanent to your loader disk. Next time you boot,
  your /home will be restored to the current state.
  
- backuploader :
  Backup current loader partitions to your TCRP partition
  
- restoreloader :
  Restore current loader partitions from your TCRP partition
  
- restoresession :
  Restore last user session files. (extensions and user_config.json)
  
- mountdsmroot :
  Mount DSM root for manual intervention on DSM root partition
  
- postupdate :
  Runs a postupdate process to recreate your rd.gz, zImage and custom.gz for junior to match root
  
- mountshare :
  Mounts a remote CIFS working directory

- version <option>:
  Prints rploader version and if the history option is passed then the version history is listed.

  Valid Options : history, shows rploader release history.

- monitor :
  Prints system statistics related to TCRP loader 

- getgrubconf :
  Checks your user_config.json file variables against current grub.cfg variables and updates your
  user_config.json accordingly

- bringfriend
  Downloads TCRP friend and makes it the default boot option. TCRP Friend is here to assist with
  automated patching after an upgrade. No postupgrade actions will be required anymore, if TCRP
  friend is left as the default boot option.

- downloadupgradepat
  Downloads a specific upgade pat that can be used for various troubleshooting purposes

- removefriend
  Reverse bringfriend actions and remove TCRP from your loader 

- help:           Show this page

----------------------------------------------------------------------------------------
Version : $rploaderver
EOF

}

function checkUserConfig() {

  SN=$(jq -r -e '.extra_cmdline.sn' "$userconfigfile")
  MACADDR1=$(jq -r -e '.extra_cmdline.mac1' "$userconfigfile")
  netif_num=$(jq -r -e '.extra_cmdline.netif_num' $userconfigfile)
  netif_num_cnt=$(cat $userconfigfile | grep \"mac | wc -l)
  
  tz="US"

  if [ "${BUS}" = "block"  ]; then
    [ ! -n "${SN}" ] && SN=$(echo $(generateSerial ${MODEL})) && writeConfigKey "extra_cmdline" "sn" "${SN}"
    [ ! -n "${MACADDR1}" ] && MACADDR1=`./macgen.sh "randommac" "eth0" ${MODEL}` && writeConfigKey "extra_cmdline" "mac1" "${MACADDR1}"
  fi

  if [ ! -n "${SN}" ]; then
    eval "echo \${MSG${tz}36}"
    msgalert "Synology serial number not set. Check user_config.json again. Abort the loader build !!!!!!"
    exit 99
  fi
  
  if [ ! -n "${MACADDR1}" ]; then
    eval "echo \${MSG${tz}37}"
    msgalert "The first MAC address is not set. Check user_config.json again. Abort the loader build !!!!!!"
    exit 99
  fi

  if [ "${BUS}" != "block"  ]; then
      if [ $netif_num != $netif_num_cnt ]; then
        echo "netif_num = ${netif_num}"
        echo "number of mac addresses = ${netif_num_cnt}"       
        eval "echo \${MSG${tz}38}"
        msgalert "The netif_num and the number of mac addresses do not match. Check user_config.json again. Abort the loader build !!!!!!"
        exit 99
      fi  
  fi
}

###############################################################################
# Replace/remove/add values in .conf K=V file
# 1 - file
# 2 - key
# 3 - value
function _set_conf_kv() {
  # Delete
  if [ -z "${3}" ]; then
    sed -i "/^${2}=/d" "${1}" 2>/dev/null
    return $?
  fi

  # Replace
  if grep -q "^${2}=" "${1}" 2>/dev/null; then
    sed -i "s#^${2}=.*#${2}=\"${3}\"#" "${1}" 2>/dev/null
    return $?
  fi

  # Add if doesn't exist
  mkdir -p "$(dirname "${1}" 2>/dev/null)" 2>/dev/null
  echo "${2}=\"${3}\"" >>"${1}" 2>/dev/null
  return $?
}

function stageWifiPmlPack() (
    local variant name fw base="https://raw.githubusercontent.com/PeterSuh-Q3/tcrp-modules/main" tmp file hash expected
    tmp=$(mktemp -d /dev/shm/mshell-wifi-pack.XXXXXXXX) || return 99
    trap 'rm -rf "$tmp"' EXIT
    if [ -f /dev/shm/tcrp-modules/wifi-modules/wifi-pci-aliases.txt ]; then
        cp /dev/shm/tcrp-modules/wifi-modules/wifi-pci-aliases.txt "$tmp/aliases" || return 99
    else
        curl -kfsSL --retry 3 "$base/wifi-modules/wifi-pci-aliases.txt" -o "$tmp/aliases" || return 99
    fi
    variant=$(mshell_wifi_variant "${ORIGIN_PLATFORM}-${DSMVER}-${KVER}" "$tmp/aliases") || return 99
    name="${ORIGIN_PLATFORM}-${DSMVER}-${KVER}-$variant.tgz"
    fw="firmware$variant"
    [[ "$name" =~ ^[a-z0-9]+-7\.[0-9]-[0-9.]+-wifi(-intel(-legacy)?)?\.tgz$ ]] || return 99
    for file in "wifi-modules/wifi-sha256.txt" "wifi-modules/$name" "firmware/common/$fw.sha256" "firmware/common/$fw.tgz"; do
        if [ -f "/dev/shm/tcrp-modules/$file" ]; then cp "/dev/shm/tcrp-modules/$file" "$tmp/${file##*/}" || return 99
        else curl -kfsSL --retry 3 "$base/$file" -o "$tmp/${file##*/}" || return 99; fi
    done
    for file in "$name" "$fw.tgz"; do
        if [ "$file" = "$name" ]; then hash="$tmp/wifi-sha256.txt"; else hash="$tmp/$fw.sha256"; fi
        [ "$(awk -v n="$file" '$2==n {c++} END {print c+0}' "$hash")" = 1 ] || return 99
        expected=$(awk -v n="$file" '$2==n {print $1}' "$hash")
        [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || return 99
        [ "$(sha256sum "$tmp/$file" | awk '{print $1}')" = "$expected" ] || return 99
        tar -tzf "$tmp/$file" > "$tmp/list" || return 99
        [ -s "$tmp/list" ] && ! grep -Eq '(^/|(^|/)\.\.(/|$))' "$tmp/list" || return 99
        [ "$(wc -l < "$tmp/list")" -eq "$(sort -u "$tmp/list" | wc -l)" ] || return 99
        if ! tar -tvzf "$tmp/$file" | awk '
          substr($1,1,1)=="-" { regular[$NF]=1; next }
          substr($1,1,1)=="l" && $(NF-1)=="->" {
            link=$(NF-2); target=$NF
            if (link=="brcm/brcmfmac4356-pcie.bin" && target=="../cypress/cyfmac4356-pcie.bin") { need["cypress/cyfmac4356-pcie.bin"]=1; next }
            if (link=="brcm/brcmfmac43570-pcie.bin" && target=="../cypress/cyfmac43570-pcie.bin") { need["cypress/cyfmac43570-pcie.bin"]=1; next }
          }
          { bad=1; print "[wifi] unsupported archive entry: " $0 > "/dev/stderr" }
          END { for (target in need) if (!(target in regular)) { bad=1; print "[wifi] missing firmware link target: " target > "/dev/stderr" } exit bad }
        '; then echo "[wifi] invalid archive members: $file" >&2; return 99; fi
    done
    mkdir -p "$rdtemp/addons" || return 99
    sudo mkdir -p "$rdtemp/usr/lib/modules" "$rdtemp/usr/lib/firmware" || return 99
    sudo rm -f "$rdtemp/usr/lib/modules/iwlwifi.ko" "$rdtemp/usr/lib/modules/iwlmvm.ko" \
        "$rdtemp/usr/lib/modules/iwldvm.ko" "$rdtemp/usr/lib/modules/compat.ko" || return 99
    sudo cp "$tmp/$name" "$rdtemp/addons/" && sudo cp "$tmp/$fw.tgz" "$rdtemp/addons/firmwarewifi.tgz" || return 99
    { printf 'variant=%s\nfilename=%s\nsha256=%s\n' "$variant" "$name" "$(awk -v n="$name" '$2==n {print $1}' "$tmp/wifi-sha256.txt")"; printf 'firmware_sha256=%s\n' "$(awk -v n="$fw.tgz" '$2==n {print $1}' "$tmp/$fw.sha256")"; } | sudo tee "$rdtemp/addons/wifi-modules.pack" >/dev/null || return 99
    sudo tar -xzf "$tmp/$name" -C "$rdtemp/usr/lib/modules" && sudo tar -xzf "$tmp/$fw.tgz" -C "$rdtemp/usr/lib/firmware" || return 99
    echo "[wifi] staged $name and $fw.tgz"
)

function stageDetourBmi2PmlPack() {
    local name="${ORIGIN_PLATFORM}-${DSMVER}-${KVER}-detour.tgz"
    local base="https://raw.githubusercontent.com/PeterSuh-Q3/tcrp-modules/main/detour-modules"
    local tmp manifest archive expected actual count listing
    [[ "${name}" =~ ^[a-z0-9]+-7\.[34]-5\.10\.55-detour\.tgz$ ]] || return 99
    tmp=$(mktemp -d /dev/shm/mshell-detour-pack.XXXXXXXX) || return 99
    manifest="${tmp}/detour-sha256.txt"
    archive="${tmp}/${name}"
    listing="${tmp}/members"
    if [ -f "/dev/shm/tcrp-modules/detour-modules/${name}" ] &&
       [ -f /dev/shm/tcrp-modules/detour-modules/detour-sha256.txt ]; then
        cp /dev/shm/tcrp-modules/detour-modules/detour-sha256.txt "$manifest" &&
        cp "/dev/shm/tcrp-modules/detour-modules/${name}" "$archive" || return 99
    else
        curl -kfsSL --retry 3 "${base}/detour-sha256.txt" -o "$manifest" &&
        curl -kfsSL --retry 3 "${base}/${name}" -o "$archive" || return 99
    fi
    count=$(awk -v n="$name" '$2==n {c++} END {print c+0}' "$manifest")
    [ "$count" -eq 1 ] || { echo "[detourbmi2] missing/ambiguous pack manifest entry: $name" >&2; return 99; }
    expected=$(awk -v n="$name" '$2==n {print $1}' "$manifest")
    actual=$(sha256sum "$archive" | awk '{print $1}')
    [ "$actual" = "$expected" ] || { echo "[detourbmi2] pack SHA-256 mismatch: $name" >&2; return 99; }
    tar -tzf "$archive" > "$listing" || return 99
    [ -s "$listing" ] && ! grep -Ev '^[A-Za-z0-9_.+-]+\.ko$' "$listing" &&
        [ "$(wc -l < "$listing")" -eq "$(sort -u "$listing" | wc -l)" ] || {
        echo "[detourbmi2] unsafe/duplicate archive member: $name" >&2; return 99;
    }
    tar -tvzf "$archive" | awk 'substr($1,1,1)!="-" {bad=1} END {exit bad}' || return 99
    # Later build steps write addon metadata as tc. Do not create this
    # directory as root, or those writes fail even though staging succeeds.
    mkdir -p "${rdtemp}/addons" || return 99
    [ -w "${rdtemp}/addons" ] || { echo "[detourbmi2] addons directory is not writable by the build user" >&2; return 99; }
    sudo mkdir -p "${rdtemp}/usr/lib/modules" || return 99
    sudo cp "$archive" "${rdtemp}/addons/${name}" || return 99
    printf 'filename=%s\nsha256=%s\n' "$name" "$expected" |
        sudo tee "${rdtemp}/addons/detourbmi2.pack" >/dev/null || return 99
    sudo tar -xzf "$archive" -C "${rdtemp}/usr/lib/modules" || return 99
    echo "[detourbmi2] staged $name in /addons and overlaid DSM initrd modules"
    rm -rf "$tmp"
}

function mshellCleanupRdTemp() {
    local d="/home/tc/rd.temp"
    # Leave the directory first so a removed cwd cannot break later commands.
    case "$PWD" in "$d"|"$d"/*) cd /home/tc ;; esac
    [ -e "$d" ] || return 0
    sudo rm -rf "$d" 2>/dev/null
    if [ -e "$d" ]; then
        # Retry after releasing anything still mounted below the directory.
        grep -F " $d/" /proc/mounts 2>/dev/null | awk '{print $2}' | sort -r | while read -r m; do sudo umount -l "$m" 2>/dev/null; done
        sudo rm -rf "$d"
    fi
    [ ! -e "$d" ] || echo "WARNING: could not remove $d" >&2
}

function buildloader() {
    local _rc _old_exit_trap
    # Remove leftovers from an earlier failed build; the build reuses an existing rd.temp.
    mshellCleanupRdTemp
    _old_exit_trap="$(trap -p EXIT)"
    trap 'mshellCleanupRdTemp' EXIT
    mshellBuildloaderBody "$@"
    _rc=$?
    trap - EXIT
    [ -n "$_old_exit_trap" ] && eval "$_old_exit_trap"
    [ "$_rc" -ne 0 ] && mshellCleanupRdTemp
    return "$_rc"
}

function mshellBuildloaderBody() {
    warnLowMd0Space
    local resolver_selection detour_options detour_candidate detour_method detour_release
    local friend_wifi_enabled=0
    local DETOURBMI2_ASSET_DIR="" DETOURBMI2_PROFILE=""
    local DETOURBMI2_LOADER_PREPARED=0
    local ALLMOD_PML_DETOUR_PACK=0
    # The processpat recursion may reuse the same download within this build,
    # but every new build must obtain its own original PAT.
    unset MSHELL_HDA1_FRESH_PAT
    if [ "$(readConfigKey general synology_module_restore)" = "true" ]; then
        sudo rm -f /dev/shm/hda1.tgz
    fi
    if [ "${rploaderver}" = "${DETOURBMI2_TEST_VERSION}" ] && [ -f /tmp/test_mode ]; then
        prepareDetourBmi2Loader || return 99
        DETOURBMI2_LOADER_PREPARED=1
    fi
    mshellLoadDsmResolver || return $?
    MDLNAME=$(jq -r '.general.modulename // "all-modules"' "$userconfigfile")
    MLMETHOD=$(jq -r '.general.mlmethod // "IML"' "$userconfigfile")
    # The published detour module packs currently cover DSM 7.3/7.4 on
    # kernel 5.10.55. Include the matching pack for every all-modules:PML
    # build in that supported matrix, not only when the BMI2 fallback kernel
    # is selected. The fallback kernel decision below remains CPU/resolver
    # dependent; this flag controls only the module-pack inclusion.
    if [ "${MDLNAME}" = "all-modules" ] && [ "${MLMETHOD}" = "PML" ] && \
       [ "${KVER}" = "5.10.55" ] && \
       [[ "${TARGET_VERSION}" == 7.3* || "${TARGET_VERSION}" == 7.4* ]]; then
        ALLMOD_PML_DETOUR_PACK=1
    fi
    detour_release="${TARGET_VERSION}-${TARGET_REVISION}"
    if [ "${MDLNAME}" = "all-modules" ] && \
       [ "${MLMETHOD}" = "PML" ] && \
       [[ "${KVER}" == 5.* ]] && [[ "${TARGET_VERSION}" == 7.3* || "${TARGET_VERSION}" == 7.4* ]]; then
        # Use the replacement kernel only when the resolver rejected this
        # exact all-modules:PML selection solely because BMI2 is unavailable.
        detour_options="$(mshellDsmResolve options "${MODEL}" "${detour_release}")" || return 99
        detour_method="PML"
        detour_candidate="$(mshellDsmDetourBmi2Candidate "${MODEL}" "${detour_release}" \
            all-modules:PML "${detour_options}")" || detour_candidate=""
        if [ -n "${detour_candidate}" ]; then
            if [ "${DETOURBMI2_LOADER_PREPARED}" -eq 0 ]; then
                prepareDetourBmi2Loader || return 99
                DETOURBMI2_LOADER_PREPARED=1
            fi
            DETOURBMI2_ASSET_DIR="$(fetchDetourBmi2Asset "${MODEL}" "${ORIGIN_PLATFORM}" "${detour_release}" "${KVER}")" || return 99
            [ -n "${DETOURBMI2_ASSET_DIR}" ] || { echo "[detourbmi2] asset download returned no directory" >&2; return 99; }
            resolver_selection="$(printf '%s' "${detour_options}" | jq --argjson selected "${detour_candidate}" '.selected_mode=$selected')" || return 99
            MLMETHOD="${detour_method}"
            if [ "$(jq -r '.general.modulename // "all-modules"' "$userconfigfile")" != "all-modules" ]; then
                writeConfigKey "general" "modulename" "all-modules" || return 99
            fi
            if [ "$(jq -r '.general.mlmethod // "IML"' "$userconfigfile")" != "${MLMETHOD}" ]; then
                writeConfigKey "general" "mlmethod" "${MLMETHOD}" || return 99
            fi
            DETOURBMI2_PROFILE="detourbmi2"
            if [ "$(readConfigKey general synology_module_restore)" = "true" ]; then
                writeConfigKey "general" "synology_module_restore" "false" || return 99
                echo "[detourbmi2] Disabled Synology U0 module recovery for this build."
            fi
            MDLNAME="all-modules"
            echo "[detourbmi2] Using all-modules:PML with the verified replacement kernel."
        else
            resolver_selection="$(mshellDsmValidate "$MODEL" "${detour_release}" "$MDLNAME" "$MLMETHOD")" || return $?
        fi
    else
        resolver_selection="$(mshellDsmValidate "$MODEL" "${detour_release}" "$MDLNAME" "$MLMETHOD")" || return $?
    fi


#    tcrppart="$(mount | grep -i optional | grep cde | awk -F / '{print $3}' | uniq | cut -c 1-3)3"
    local_cache="/mnt/${tcrppart}/auxfiles"

checkmachine

    [ "$1" == "junmod" ] && JUNLOADER="YES" || JUNLOADER="NO"

    [ -d $local_cache ] && echo "Found tinycore cache folder, linking to home/tc/custom-module" && [ ! -d /home/tc/custom-module ] && ln -s $local_cache /home/tc/custom-module

    DMPM="$(jq -r -e '.general.devmod' $userconfigfile)"
    msgnormal "Device Module Processing Method is ${DMPM}"

    # 대화형(my())과 MSHELL Manager 헤드리스 재빌드(rploader()) 양쪽 모두
    # buildloader() 를 거치므로, 여기서 한 번 호출해 두면 어느 경로로 빌드하든
    # general.vmtools-qemuga=true 인데 bundled-exts.json 에서 빠진 상태를 놓치지 않는다.
    reconcile_addon_flags

    cd /home/tc

    echo -n "Checking user_config.json : "
    if jq -s . user_config.json >/dev/null; then
        echo "Done"
    else
        echo "Error : Problem found in user_config.json"
        exit 99
    fi

    echo "Clean up extension files before building!!!"
    removemodelexts    

    [ ! -e /lib64 ] && [ ! -L /lib64 ] && sudo ln -s /lib /lib64
    [ ! -e /lib64/libbz2.so.1 ] && [ ! -L /lib64/libbz2.so.1 ] && sudo ln -s /usr/local/lib/libbz2.so.1.0.8 /lib64/libbz2.so.1
    [ ! -f /home/tc/redpill-load/user_config.json ] && ln -s /home/tc/user_config.json /home/tc/redpill-load/user_config.json
    [ ! -d cache ] && mkdir -p /home/tc/redpill-load/cache
    cd /home/tc/redpill-load

# download commands...
    if [ ${TARGET_REVISION} -gt 42218 ] || \
       [ "$(readConfigKey general synology_module_restore)" = "true" ]; then
        echo "Processing PAT (revision ${TARGET_REVISION}; original module recovery: $(readConfigKey general synology_module_restore))"
        downloadextractor
        processpat || return 99
    else
        [ -d /home/tc/custom-module ] && sudo cp -adp /home/tc/custom-module/*${TARGET_REVISION}*.pat /home/tc/redpill-load/cache/
    fi

    [ -d /home/tc/redpill-load ] && cd /home/tc/redpill-load

    [ ! -d /home/tc/redpill-load/custom/extensions ] && mkdir -p /home/tc/redpill-load/custom/extensions

# compilation commands...       
st "extensions" "Extensions collection" "Extensions collection..."
[ "${BUS}" != "block" ] && log_build_step "Collecting extensions" 6 12
    addrequiredexts
    mshellDsmPinRecipe "$resolver_selection" || return $?

# image creation commands...
st "make loader" "Creation boot loader" "Compile n make boot file."
[ "${BUS}" != "block" ] && log_build_step "Creation boot loader" 7 12
st "copyfiles" "Copying files to P1,P2" "Copied boot files to the loader"
[ "${BUS}" != "block" ] && log_build_step "Copying files to P1,P2" 8 12
    UPPER_ORIGIN_PLATFORM=$(echo ${ORIGIN_PLATFORM} | tr '[:lower:]' '[:upper:]')

    #if echo ${kver5platforms} | grep -qw ${ORIGIN_PLATFORM}; then
    #    vkersion=${major}${minor}_${KVER}
    #else
    #    vkersion=${KVER}
    #fi

    #if [ "$WITHFRIEND" != "YES" ]; then
    #    jsonfile=$(jq "del(.[\"localrss\"])" /home/tc/redpill-load/bundled-exts.json) && echo $jsonfile | jq . > /home/tc/redpill-load/bundled-exts.json
    #fi 
    
    # Keep the persistent selection unchanged; swap only this test build's manifest.
    local nvme_build_manifest="/home/tc/redpill-load/bundled-exts.json" nvme_test_manifest="" nvme_build_status
    if [ -f /tmp/test_mode ] && jq -e 'has("nvmesystem")' "$nvme_build_manifest" >/dev/null 2>&1; then
        case "${MODEL^^}" in
            SA6400) [ "$TARGET_REVISION" = "90080" ] || { echo "[nvmesystem-test] SA6400 requires build 90080." >&2; return 99; } ;;
            DS3622XS+|DS920+|DS918+) echo "[nvmesystem-test] Kernel 4 baseline diagnostics only; NULL guard is not applied." ;;
            *) echo "[nvmesystem-test] Unsupported test model: $MODEL" >&2; return 99 ;;
        esac
        if jq -e '(.extensions // []) | index("nvmesystem") != null' "$userconfigfile" >/dev/null 2>&1; then
            echo "[nvmesystem-test] Remove nvmesystem from the custom extensions list before this test." >&2
            return 99
        fi
        if [ -d /home/tc/redpill-load/custom/extensions/nvmesystem ]; then
            echo "[nvmesystem-test] Production nvmesystem was added by another source; refusing to combine addons." >&2
            return 99
        fi
        nvme_test_manifest=$(mktemp /tmp/nvmesystem-test-exts.XXXXXXXX) || return 99
        if ! jq 'del(.nvmesystem) | .["nvmesystem-test"] = "https://raw.githubusercontent.com/PeterSuh-Q3/tcrp-addons/main/nvmesystem-test/rpext-index.json"' "$nvme_build_manifest" > "$nvme_test_manifest"; then
            rm -f "$nvme_test_manifest"
            return 99
        fi
        chmod 644 "$nvme_test_manifest" || { rm -f "$nvme_test_manifest"; return 99; }
        nvme_build_manifest="$nvme_test_manifest"
        echo "[nvmesystem-test] Test addon selected for this build; check junior logs for actual applied features."
    fi

    if [ "$JUNLOADER" == "YES" ]; then
        echo "jun build option has been specified, so JUN MOD loader will be created"
        # jun's mod must patch using custom.gz from the first partition, so you need to fix the partition.
        sed -i "s/BRP_OUT_P2}\/\${BRP_CUSTOM_RD_NAME/BRP_OUT_P1}\/\${BRP_CUSTOM_RD_NAME/g" /home/tc/redpill-load/build-loader.sh
        if [ -n "${DETOURBMI2_PROFILE}" ]; then
            if [ "$FRKRNL" = "NO" ]; then
                sudo env RPT_BUNDLED_EXTS_CFG="$nvme_build_manifest" BRP_JUN_MOD=1 BRP_DEBUG=0 BRP_USER_CFG=user_config.json \
                    BRP_KERNEL_PROFILE=detourbmi2 BRP_DETOURBMI2_DIR="${DETOURBMI2_ASSET_DIR}" \
                    BRP_DETOURBMI2_MANIFEST_SHA256="${DETOURBMI2_MANIFEST_SHA256}" \
                    ./build-loader.sh "$MODEL" "${detour_release}" loader.img "${UPPER_ORIGIN_PLATFORM}" "${KVER}" "${SYNOMODEL}"
            else
                env RPT_BUNDLED_EXTS_CFG="$nvme_build_manifest" BRP_JUN_MOD=1 BRP_DEBUG=0 BRP_USER_CFG=user_config.json \
                    BRP_KERNEL_PROFILE=detourbmi2 BRP_DETOURBMI2_DIR="${DETOURBMI2_ASSET_DIR}" \
                    BRP_DETOURBMI2_MANIFEST_SHA256="${DETOURBMI2_MANIFEST_SHA256}" \
                    ./build-loader.sh "$MODEL" "${detour_release}" loader.img "${UPPER_ORIGIN_PLATFORM}" "${KVER}" "${SYNOMODEL}"
            fi
        else
            $( [ "$FRKRNL" = "NO" ] && echo sudo ) env RPT_BUNDLED_EXTS_CFG="$nvme_build_manifest" BRP_JUN_MOD=1 BRP_DEBUG=0 BRP_USER_CFG=user_config.json ./build-loader.sh $MODEL $TARGET_VERSION-$TARGET_REVISION loader.img ${UPPER_ORIGIN_PLATFORM} ${KVER} ${SYNOMODEL}
        fi
    else
        if [ -n "${DETOURBMI2_PROFILE}" ]; then
            if [ "$FRKRNL" = "NO" ]; then
                sudo env RPT_BUNDLED_EXTS_CFG="$nvme_build_manifest" BRP_DEBUG=0 BRP_USER_CFG=user_config.json \
                    BRP_KERNEL_PROFILE=detourbmi2 BRP_DETOURBMI2_DIR="${DETOURBMI2_ASSET_DIR}" \
                    BRP_DETOURBMI2_MANIFEST_SHA256="${DETOURBMI2_MANIFEST_SHA256}" \
                    ./build-loader.sh "$MODEL" "${detour_release}" loader.img "${UPPER_ORIGIN_PLATFORM}" "${KVER}" "${SYNOMODEL}"
            else
                env RPT_BUNDLED_EXTS_CFG="$nvme_build_manifest" BRP_DEBUG=0 BRP_USER_CFG=user_config.json \
                    BRP_KERNEL_PROFILE=detourbmi2 BRP_DETOURBMI2_DIR="${DETOURBMI2_ASSET_DIR}" \
                    BRP_DETOURBMI2_MANIFEST_SHA256="${DETOURBMI2_MANIFEST_SHA256}" \
                    ./build-loader.sh "$MODEL" "${detour_release}" loader.img "${UPPER_ORIGIN_PLATFORM}" "${KVER}" "${SYNOMODEL}"
            fi
        else
            $( [ "$FRKRNL" = "NO" ] && echo sudo ) env RPT_BUNDLED_EXTS_CFG="$nvme_build_manifest" ./build-loader.sh $MODEL $TARGET_VERSION-$TARGET_REVISION loader.img ${UPPER_ORIGIN_PLATFORM} ${KVER} ${SYNOMODEL}
        fi
    fi

    nvme_build_status=$?
    [ -z "$nvme_test_manifest" ] || rm -f "$nvme_test_manifest"
    [ "$nvme_build_status" -ne 0 ] && echo "FAILED : Loader creation failed check the output for any errors" && exit 99
    msgnormal "Chkeck Result of build-loader"
    ls -l /mnt/${loaderdisk}1/
    ls -l /mnt/${loaderdisk}2/
    ls -l /mnt/${loaderdisk}3/

    msgnormal "Modify Jot Menu entry"
    # backup Jot menuentry to tempentry
    # Get Only USB Part from line 61 to 80
    tempentry=$(cat /tmp/grub.cfg | head -n 80 | tail -n 20)
    #if [ "$MACHINE" = "VIRTUAL" ] && [ "$HYPERVISOR" = "KVM" ]; then
    #    sudo sed -i '61,80d' /tmp/grub.cfg
    #else
        sudo sed -i '43,80d' /tmp/grub.cfg
    #fi
    echo "$tempentry" > /tmp/tempentry.txt
    # Append background to grub.cfg
    #if [ "$MACHINE" = "VIRTUAL" ] && [ "$HYPERVISOR" = "KVM" ]; then
    #    echo
    #else
        sudo tee -a /tmp/grub.cfg < /home/tc/grubbkg.cfg
    #fi
    
    if [ "$WITHFRIEND" = "YES" ]; then
        echo
    else
        sudo sed -i "s/light-magenta/white/" /tmp/grub.cfg
        sudo sed -i '31,34d' /tmp/grub.cfg
        # Check dom size and set max size accordingly for jot
        if [ "$(echo "${KVER:-4}" | cut -d'.' -f1)" -lt 5 ]; then
            if [ "${BUS}" != "usb" ]; then
                DOM_PARA="dom_szmax=$(sudo /sbin/fdisk -l /dev/${loaderdisk_raw:-${loaderdisk%p}} | head -1 | awk -F: '{print $2}' | awk '{ print $1*1024}')"
                sed -i "s/earlyprintk/${DOM_PARA} earlyprintk/" /tmp/tempentry.txt
            fi
        fi    
        sed -i "s/${ORIGIN_PLATFORM}/${MODEL}/" /tmp/tempentry.txt
        sed -i "s/earlyprintk/syno_hw_version=${MODEL} earlyprintk/" /tmp/tempentry.txt
    fi

    msgnormal "Replacing set root with filesystem UUID instead"
    sudo sed -i "s/set root=(hd0,msdos1)/search --set=root --fs-uuid $usbpart1uuid --hint hd0,msdos1/" /tmp/tempentry.txt
    sudo sed -i "s/Verbose/Verbose, ${DMPM}/" /tmp/tempentry.txt
    sudo sed -i "s/Linux.../Linux... ${DMPM}/" /tmp/tempentry.txt

    # Share RD of friend kernel with JOT 2023.05.01
    if [ ! -f /home/tc/friend/initrd-friend ] && [ ! -f /home/tc/friend/bzImage-friend ]; then
st "frienddownload" "Friend downloading" "TCRP friend copied to /mnt/${loaderdisk}3"
[ "${BUS}" != "block" ] && log_build_step "Friend downloading" 9 12
        bringoverfriend
        #upgrademan v0.1.3m
    fi

    if [ -f /home/tc/friend/initrd-friend ] && [ -f /home/tc/friend/bzImage-friend ]; then
      if [[ $BIOS_CNT -eq 1 ]] && [ "$FRKRNL" = "YES" ]; then 
        sudo dd if=/home/tc/friend/initrd-friend of=/mnt/${loaderdisk}1/initrd-friend conv=fsync status=progress
        sudo dd if=/home/tc/friend/bzImage-friend of=/mnt/${loaderdisk}1/bzImage-friend conv=fsync status=progress
      else
        sudo dd if=/home/tc/friend/initrd-friend of=/mnt/${loaderdisk}3/initrd-friend conv=fsync status=progress
        sudo dd if=/home/tc/friend/bzImage-friend of=/mnt/${loaderdisk}3/bzImage-friend conv=fsync status=progress
      fi  
    fi

    USB_LINE="$(grep -A 5 "USB," /tmp/tempentry.txt | grep linux | cut -c 16-999)"
    if [ "$(echo "${KVER:-4}" | cut -d'.' -f1)" -lt 5 ]; then
        SATA_LINE="$(grep -A 5 "SATA," /tmp/tempentry.txt | grep linux | cut -c 16-999)"
        SATA_DOM=$(echo "$SATA_LINE" | grep -oE 'synoboot_satadom=[^ ]+' | cut -d= -f2)
        if [ -n "$SATA_DOM" ]; then
            SATA_LINE="$(cmdline_append "" "synoboot_satadom=${SATA_DOM}")"
        fi
    fi

    if echo "apollolake geminilake purley" | grep -wq "${ORIGIN_PLATFORM}"; then
        USB_LINE="$(cmdline_append "${USB_LINE}" "nox2apic")"
    fi

    if echo "apollolake geminilake geminilakenk" | grep -wq "${ORIGIN_PLATFORM}"; then
        USB_LINE="$(cmdline_append "${USB_LINE}" "intel_iommu=igfx_off")"
    fi

    if [ "$KVER" == "4.4.180" ]; then
        USB_LINE="$(cmdline_append "${USB_LINE}" "i915.enable_guc=0")"
    fi

    #if echo "geminilake v1000 r1000" | grep -wq "${ORIGIN_PLATFORM}"; then
    #    echo "add modprobe.blacklist=mpt3sas for Device-tree based platforms"
    #    USB_LINE="$(cmdline_append "${USB_LINE}" "modprobe.blacklist=mpt3sas")"
    #fi

    USB_LINE="$(cmdline_append "${USB_LINE}" "pcie_aspm=off")"

    if [ -v CPU ]; then
        if [ "${CPU}" == "AMD" ]; then
            echo "Add configuration disable_mtrr_trim for AMD"
            USB_LINE="$(cmdline_append "${USB_LINE}" "disable_mtrr_trim=1")"
        else
            #if echo "epyc7002 apollolake geminilake" | grep -wq "${ORIGIN_PLATFORM}"; then
            #    if [ "$MACHINE" = "VIRTUAL" ]; then
            #        USB_LINE="$(cmdline_append "${USB_LINE}" "intel_iommu=igfx_off")"
            #    fi
            #fi

            if [ -d "/home/tc/redpill-load/custom/extensions/nvmesystem" ] || [ -d "/home/tc/redpill-load/custom/extensions/nvmesystem-test" ]; then
                echo "Add configuration pci=nommconf for nvmesystem addon"
                USB_LINE="$(cmdline_append "${USB_LINE}" "pci=nommconf")"
            fi
        fi
    fi

    if detect_amd_gpu; then
        if [ "${MDLNAME}" == "custom-modules" ]; then
            USB_LINE="$(cmdline_append "${USB_LINE}" "amdgpu.exp_hw_support=1" "pci=nocrs")"
        fi
    fi

    [ "$WITHFRIEND" == "YES" ] && USB_LINE="$(cmdline_append "${USB_LINE}" "syno_hw_version=${MODEL}")"

    # /tmp/tempentry.txt only has generated defaults. Merge back options that
    # exist solely in general.usb_line before using and persisting CMD_LINE.
    USB_LINE="$(preserve_usb_line_options "${USB_LINE}")"
    USB_LINE="$(filter_stale_usb_line_options "${USB_LINE}")"

    if [ "${BUS}" = "usb" ]; then
        CMD_LINE="${USB_LINE}"
    else
        # 이전엔 CMD_LINE=${USB_LINE}+" "+${SATA_LINE} 로 되어 있었는데, bash는
        # +를 문자열 연결 연산자로 취급하지 않아 리터럴 +/" 문자가 그대로
        # CMD_LINE에 섞여 들어가는 버그였다(2026-08-23 발견, static IP cmdline
        # 조립 작업 중). cmdline_append()로 정확히 스페이스 1칸으로 결합한다.
        if [ "$(echo "${KVER:-4}" | cut -d'.' -f1)" -lt 5 ]; then
            CMD_LINE="$(cmdline_append "${USB_LINE}" "${SATA_LINE}")"
        else
            CMD_LINE="${USB_LINE}"
        fi
    fi

    #if echo ${nosas5platforms} | grep -qw ${ORIGIN_PLATFORM}; then
    #    writeConfigKey "synoinfo" "supportsas" "no"
    #else
    #    writeConfigKey "synoinfo" "supportsas" "yes"
    #fi

    if [ "$WITHFRIEND" = "YES" ]; then
        if jq -e '.wifi != null' "$userconfigfile" >/dev/null 2>&1; then
            if ! mshell_friend_wifi_prepare_archive "$userconfigfile" "/mnt/${loaderdisk}3"; then
                msgwarning "Wi-Fi FRIEND configuration failed: verified firmware initramfs or Wi-Fi settings are missing.\n"
                return 99
            fi
            friend_wifi_enabled=1
            echo "Enabling Wi-Fi in FRIEND entry at GRUB index 0"
        fi
        echo "Creating tinycore friend entry"
        tcrpfriendentry "$friend_wifi_enabled" | sudo tee --append /tmp/grub.cfg || return 99
    else
        #Create Jot Information
        tinyjotfunc | sudo tee --append /tmp/grub.cfg    
        echo "Creating tinycore Jot entry"
        tcrpjotentry | sudo tee --append /tmp/grub.cfg        
    fi

    if [ "$FRKRNL" != "YES" ] || lsblk -rno LABEL | grep -Fxq alpine; then
        echo "Creating alpinecore configure loader entry"
        alpineentry | sudo tee --append /tmp/grub.cfg
    else
        echo "Creating xTCRP compatibility entry in the Alpine menu slot"
        xtcrpconfigureentry "xTCRP Configure Boot Loader (Compatibility Entry)" | sudo tee --append /tmp/grub.cfg
    fi
    
    echo "Creating xTCRP configure loader entry"
    xtcrpconfigureentry | sudo tee --append /tmp/grub.cfg

    if [ "$WITHFRIEND" = "YES" ]; then
        echo "Creating tinycore friend Junior Boot entry"    
        tcrpentry_junior "$friend_wifi_enabled" | sudo tee --append /tmp/grub.cfg
    else
        echo "Creating tinycore Jot Junior Boot entry"
        tcrpjot_junior | sudo tee --append /tmp/grub.cfg
    fi

    cd /home/tc/redpill-load

    msgnormal "Entries in Localdisk bootloader : "
    echo "======================================================================="
    grep menuentry /tmp/grub.cfg

    ### Updating user_config.json
    updateuserconfigfield "general" "model" "$MODEL"
    updateuserconfigfield "general" "version" "${BUILD}"
    updateuserconfigfield "general" "redpillmake" "${redpillmake}-${TAG}"
    updateuserconfigfield "general" "smallfixnumber" "${smallfixnumber}"
    zimghash=$(sha256sum /mnt/${loaderdisk}2/zImage | awk '{print $1}')
    updateuserconfigfield "general" "zimghash" "$zimghash"
    rdhash=$(sha256sum /mnt/${loaderdisk}2/rd.gz | awk '{print $1}')
    updateuserconfigfield "general" "rdhash" "$rdhash"

    # Some legacy build helpers can rebuild USB_LINE after the first merge.
    # Reconcile it once more at the persistence boundary, then rebuild
    # CMD_LINE from the same clean input so config and generated cmdline stay
    # identical for validation.
    USB_LINE="$(filter_stale_usb_line_options "${USB_LINE}")"
    if [ "${BUS}" = "usb" ] || [ "$(echo "${KVER:-4}" | cut -d'.' -f1)" -ge 5 ]; then
        CMD_LINE="${USB_LINE}"
    else
        CMD_LINE="$(cmdline_append "${USB_LINE}" "${SATA_LINE}")"
    fi

    msgwarning "Updated user_config with USB Command Line : $USB_LINE"
    json=$(jq --arg var "${USB_LINE}" '.general.usb_line = $var' "$userconfigfile") && write_user_config_json "$userconfigfile" "$json" || return 1
    if [ "$(echo "${KVER:-4}" | cut -d'.' -f1)" -lt 5 ]; then
        msgwarning "Updated user_config with SATA Command Line : $SATA_LINE"
        json=$(jq --arg var "${SATA_LINE}" '.general.sata_line = $var' "$userconfigfile") && write_user_config_json "$userconfigfile" "$json" || return 1
    else
        msgwarning "Starting with kernel 5, the unused sata_line element is removed."
        json=$(jq 'del(.general.sata_line)' "$userconfigfile") && write_user_config_json "$userconfigfile" "$json" || return 1
    fi    

    # A failed cmdline check must abort the build.  The caller presents this
    # file in a dialog, while cat keeps the same details in zlastbuild.log.
    local CMDLINE_CHECK_LOG="/tmp/cmdline-check.log"
    : > "${CMDLINE_CHECK_LOG}"
    if ! validate_loader_cmdline config > "${CMDLINE_CHECK_LOG}" 2>&1; then
        cat "${CMDLINE_CHECK_LOG}"
        exit 99
    fi
    if ! validate_loader_cmdline built "${CMD_LINE}" >> "${CMDLINE_CHECK_LOG}" 2>&1; then
        cat "${CMDLINE_CHECK_LOG}"
        exit 99
    fi
    cat "${CMDLINE_CHECK_LOG}"

    sudo cp $userconfigfile /mnt/${loaderdisk}3/

    # Share RD of friend kernel with JOT 2023.05.01
    sudo cp /mnt/${loaderdisk}1/zImage /mnt/${loaderdisk}3/zImage-dsm

    # Repack custom.gz including /usr/lib/modules and /usr/lib/firmware in all_modules 2024.02.18
    # Compining rd.gz and custom.gz

    declare -A SYNOINFO    
    # Read synoinfo from user config
    # SYNOINFO["SN"]="${SN}"
    while read -r KEY VALUE; do
      SYNOINFO["$KEY"]="$VALUE"
    done < <(jq -r '.synoinfo | to_entries[] | "\(.key) \(.value)"' "${userconfigfile}")

    rdtemp="/home/tc/rd.temp"
    
    [ ! -d $rdtemp ] && mkdir $rdtemp
    [ -d $rdtemp ] && cd $rdtemp
    RD_COMPRESSED=$(cat /home/tc/redpill-load/config/${ORIGIN_PLATFORM}/${BUILD}/config.json | jq -r -e ' .extra .compress_rd')

    if [[ $BIOS_CNT -eq 1 ]] && [ "$FRKRNL" = "YES" ]; then
        gzs_path="/dev/shm"  
    else
        gzs_path="/mnt/${loaderdisk}3"
    fi

    if [ "$RD_COMPRESSED" = "false" ]; then
        echo "Ramdisk in not compressed "
        cat ${gzs_path}/rd.gz | sudo cpio -idm
    else    
        echo "Ramdisk in compressed " 
        unlzma -dc ${gzs_path}/rd.gz | sudo cpio -idm
    fi

    # 1.0.2.2 Recycle initrd-dsm instead of custom.gz (extract /exts), The priority starts from custom.gz
    if [ -f ${gzs_path}/custom.gz ]; then
        echo "Found custom.gz, so extract from custom.gz " 
        cat ${gzs_path}/custom.gz | sudo cpio -idm  >/dev/null 2>&1
    else
        echo "Not found custom.gz, extract /exts from initrd-dsm" 
        cat ${gzs_path}/initrd-dsm | sudo cpio -idm "*exts*"  >/dev/null 2>&1
        cat ${gzs_path}/initrd-dsm | sudo cpio -idm "*modprobe*"  >/dev/null 2>&1
        cat ${gzs_path}/initrd-dsm | sudo cpio -idm "*rp.ko*"  >/dev/null 2>&1
    fi

    # Network card configuration file
    # 2026-08-23: DSM 램디스크 안의 ifcfg-ethN에 BOOTPROTO=none/IPADDR을
    # 직접 써넣어 static IP를 주려던 시도는 실기 검증 결과 무효한 것으로
    # 확인됐다 - initrd 시점엔 파일이 정확히 들어가 있어도, DSM 부팅 후
    # 자체 systemd 네트워크 매니저("eth0 DHCP Client" 유닛)가 별도 저장된
    # 설정으로 다시 덮어써서 반영이 안 됐다. RR(RROrg/rr) 프로젝트 조사
    # 결과, RR도 정확히 같은 이유로 ifcfg 접근을 쓰지 않고 커널 cmdline의
    # network.<MAC>=ip/netmask/gw/dns 파라미터로 넘기는 방식을 쓴다는 걸
    # 확인 - static IP는 이제 tcrpfriend의 boot.sh가 kexec cmdline 조립
    # 시점에 ipsettings를 직접 읽어 동적으로 처리한다(CMDLINE_LINE 조립부).
    # 여기서는 예전처럼 모든 NIC에 DHCP만 쓴다.
    local junior_ipv6_dhcp=""
    if [ -x "$rdtemp/sbin/dhcp6c" ]; then
      junior_ipv6_dhcp="IPV6INIT=dhcp"
    else
      echo "[network] Junior dhcp6c unavailable; skipping IPv6 DHCP configuration (IPv6 RA setting retained)"
    fi
    for N in $(seq 0 7); do
      printf 'DEVICE=eth%s\nBOOTPROTO=dhcp\nONBOOT=yes\n' "$N" >"/home/tc/ifcfg-eth${N}"
      [ -z "$junior_ipv6_dhcp" ] || printf '%s\n' "$junior_ipv6_dhcp" >>"/home/tc/ifcfg-eth${N}"
      printf 'IPV6_ACCEPT_RA=1\n' >>"/home/tc/ifcfg-eth${N}"
    done
    sudo cp -vf /home/tc/ifcfg-eth* $rdtemp/etc/sysconfig/network-scripts/

    # SA6400 patches for JOT Mode
    if echo ${kver5platforms} | grep -qw ${ORIGIN_PLATFORM}; then
        echo -e "Apply Epyc7002, v1000nk, r1000nk, geminilakenk  Fixes"
        echo -e "Please wait; processing initrd-dsm may take several minutes."
        sudo sed -i 's#/dev/console#/var/log/lrc#g' $rdtemp/usr/bin/busybox
        sudo sed -i '/^echo "START/a \\nmknod -m 0666 /dev/console c 1 3' $rdtemp/linuxrc.syno
    fi

    # [netconsole-early] usb_line 의 netconsole= 를 linuxrc.syno 최초 실행 시점에 바로
    # insmod 한다 - on_early 확장 훅보다도 이른 지점(DSM 파티션 마운트/확장 매니저
    # 실행 전)이라 커널 패닉을 더 넓게 잡을 수 있다. netconsole.ko 는 부트타임
    # ramdisk 계열(rd.gz/all-modules/custom-modules)에는 없고 DSM 자체 .pat 안에만
    # 있다. processpat() 의 "이미 캐시됨" 분기는 auxfiles 의 pat 을
    # /home/tc/redpill-load/cache/ 로 mv 하면서도 patfile 변수 자체는 갱신하지
    # 않는 기존 버그가 있어(실기 확인: 캐시 재사용 빌드에서 netconsole.ko 추출
    # 실패), 그 변수에 의존하지 않고 processpat() 과 동일한 우선순위로 직접
    # 경로를 고른다: auxfiles(영구 캐시, 미니팻이면 netconsole.ko 내장되어 있음)
    # 가 있으면 그걸 쓰고, 없으면(첫 빌드라 아직 미니팻화 전) 이번 빌드용으로
    # 막 받은/복호화된 /home/tc/redpill-load/cache/${SYNOMODEL}.pat 을 쓴다.
    NETCONSOLE_KO_SRC="/mnt/${tcrppart}/auxfiles/${SYNOMODEL}.pat"
    [ -f "${NETCONSOLE_KO_SRC}" ] || NETCONSOLE_KO_SRC="/home/tc/redpill-load/cache/${SYNOMODEL}.pat"
    NETCONSOLE_KO_FOUND=0
    if [ -f "${NETCONSOLE_KO_SRC}" ]; then
        _NC_TMPDIR="$(mktemp -d)"
        # BusyBox tar 는 아카이브 멤버명을 정확히 일치시켜야 하는데, 이 .pat 은
        # tar -cf x.pat ./ 로 만들어져 내부 경로가 "./usr/lib/modules/netconsole.ko"
        # (선행 "./" 포함)이다. "./" 없이 요청하면 "not found in archive" 로 매번
        # 조용히 실패해 항상 hda1.tgz 폴백만 타는 것을 실기로 확인했다.
        if tar -xf "${NETCONSOLE_KO_SRC}" -C "${_NC_TMPDIR}" ./usr/lib/modules/netconsole.ko 2>/dev/null \
           && [ -f "${_NC_TMPDIR}/usr/lib/modules/netconsole.ko" ]; then
            NETCONSOLE_KO_FOUND=1
        else
            _nc_hda1_entry="$(tar -tf "${NETCONSOLE_KO_SRC}" 2>/dev/null | grep -E '(^|/)hda1\.tgz$' | head -1)"
            if [ -n "${_nc_hda1_entry}" ] \
               && tar -xf "${NETCONSOLE_KO_SRC}" -C "${_NC_TMPDIR}" "${_nc_hda1_entry}" 2>/dev/null \
               && tar -xf "${_NC_TMPDIR}/${_nc_hda1_entry}" -C "${_NC_TMPDIR}" usr/lib/modules/netconsole.ko 2>/dev/null \
               && [ -f "${_NC_TMPDIR}/usr/lib/modules/netconsole.ko" ]; then
                NETCONSOLE_KO_FOUND=1
            fi
        fi
        if [ "${NETCONSOLE_KO_FOUND}" -eq 1 ]; then
            sudo mkdir -p $rdtemp/usr/lib/modules
            sudo cp -f "${_NC_TMPDIR}/usr/lib/modules/netconsole.ko" $rdtemp/usr/lib/modules/netconsole.ko
            echo "[netconsole] bundled netconsole.ko into ramdisk"
        else
            echo "[netconsole] netconsole.ko not found in ${NETCONSOLE_KO_SRC} - insmod will be skipped at boot"
        fi
        rm -rf "${_NC_TMPDIR}"
    else
        echo "[netconsole] patfile ${NETCONSOLE_KO_SRC} not found - insmod will be skipped at boot"
    fi
    cat >/tmp/netconsole-early.sh <<'NCEOF'
#!/bin/sh
# Run asynchronously while the normal boot path loads the NIC. Never let
# netpoll bring the interface up itself: require IFF_UP and carrier first.
_nc_cmdline="${MSHELL_NETCONSOLE_CMDLINE:-/proc/cmdline}"
_nc_sysnet="${MSHELL_NETCONSOLE_SYSNET:-/sys/class/net}"
_nc_module_sys="${MSHELL_NETCONSOLE_MODULE_SYS:-/sys/module/netconsole}"
_nc_log="${MSHELL_NETCONSOLE_LOG:-/var/log/netconsole.err}"
_nc_lock="${MSHELL_NETCONSOLE_LOCK:-/dev/.mshell-netconsole.lock}"
_nc_wait="${MSHELL_NETCONSOLE_WAIT:-60}"
NETCONSOLE_PARAM=""
for _nc_tok in $(cat "${_nc_cmdline}" 2>/dev/null); do
  case "${_nc_tok}" in netconsole=*) NETCONSOLE_PARAM="${_nc_tok#netconsole=}";; esac
done
[ -n "${NETCONSOLE_PARAM}" ] || exit 0
case "${_nc_wait}" in ''|*[!0-9]*) _nc_wait=60;; esac
_nc_source="${NETCONSOLE_PARAM%%,*}"
case "${_nc_source}" in */*) _nc_dev="${_nc_source#*/}";; *) _nc_dev="";; esac
case "${_nc_dev}" in
  ''|*[!a-zA-Z0-9_.:-]*) echo '[netconsole] invalid interface in configuration' >> "${_nc_log}"; exit 1;;
esac
if ! mkdir "${_nc_lock}" 2>/dev/null; then
  echo '[netconsole] another initializer is running' >> "${_nc_log}"
  exit 0
fi
trap 'rmdir "${_nc_lock}" 2>/dev/null || true' EXIT
KO=""
for _cand in "${MSHELL_NETCONSOLE_KO:-/usr/lib/modules/netconsole.ko}" /lib/modules/netconsole.ko; do
  if [ -f "${_cand}" ]; then KO="${_cand}"; break; fi
done
if [ -z "${KO}" ]; then
  echo '[netconsole] module not found' >> "${_nc_log}"
  exit 1
fi
echo "[netconsole] waiting for ${_nc_dev} to be UP with carrier (max ${_nc_wait}s)" >> "${_nc_log}"
_nc_i=0
while [ "${_nc_i}" -lt "${_nc_wait}" ]; do
  if [ -d "${_nc_module_sys}" ]; then
    echo '[netconsole] module already loaded' >> "${_nc_log}"
    exit 0
  fi
  _nc_flags="" _nc_carrier=""
  [ ! -r "${_nc_sysnet}/${_nc_dev}/flags" ] || read -r _nc_flags < "${_nc_sysnet}/${_nc_dev}/flags"
  [ ! -r "${_nc_sysnet}/${_nc_dev}/carrier" ] || read -r _nc_carrier < "${_nc_sysnet}/${_nc_dev}/carrier"
  _nc_hex="${_nc_flags#0x}"
  case "${_nc_flags}:${_nc_hex}" in
    0x*:*[!0-9a-fA-F]*|0x:|[!0]*:*) _nc_up=0;;
    0x*:*) _nc_up=$((0x${_nc_hex} & 1));;
    *) _nc_up=0;;
  esac
  if [ "${_nc_up}" -eq 1 ] && [ "${_nc_carrier}" = 1 ]; then
    echo "[netconsole] ${_nc_dev} ready after ${_nc_i}s; loading module" >> "${_nc_log}"
    if insmod "${KO}" netconsole="${NETCONSOLE_PARAM}" 2>> "${_nc_log}"; then
      echo '[netconsole] module loaded' >> "${_nc_log}"
      exit 0
    fi
    echo '[netconsole] module load failed' >> "${_nc_log}"
    exit 1
  fi
  _nc_i=$((_nc_i + 1))
  sleep 1
done
echo "[netconsole] timed out waiting for ${_nc_dev}: flags=${_nc_flags:-unavailable} carrier=${_nc_carrier:-unavailable}" >> "${_nc_log}"
exit 1
NCEOF
    sudo cp /tmp/netconsole-early.sh $rdtemp/netconsole-early.sh
    sudo chmod +x $rdtemp/netconsole-early.sh
    # "echo START" 직후(파일 맨 위)는 WithTypedMounted 가 아직 /proc 를 마운트하기
    # 전이라 netconsole-early.sh 의 `cat /proc/cmdline` 이 조용히 실패해 아무 것도
    # 안 하고 끝나는 것을 실기로 확인(실제 부팅에서 insmod 자체가 시도되지 않음 -
    # 수동 실행 시엔 이미 /proc 가 있는 완전 부팅 상태라 성공했던 것과 대조됨).
    # linuxrc.syno 는 "WithTypedMounted proc ... WithTypedMounted sysfs ...
    # WithTypedMounted devtmpfs ... Main" 체인으로 /proc/sys/dev 를 먼저 마운트한
    # 뒤에야 Main() 을 호출하므로, Main() 함수 본문 첫 줄에 넣으면 /proc 는 이미
    # 마운트돼 있으면서도 여전히 Main() 안의 RunWithLog .../linuxrc.syno.impl
    # (DSM 파티션 마운트 등 본 로직) 보다는 이르다 - 이게 이 파일 구조에서 실제로
    # 도달 가능한 가장 이른 지점이다.
    # Run asynchronously so normal boot can load and bring up the NIC. The
    # helper waits for IFF_UP and carrier before attempting module insertion.
    sudo sed -i '/^Main() {/a \\n/netconsole-early.sh \&' $rdtemp/linuxrc.syno
    rm -f /tmp/netconsole-early.sh
    # The DSM junior kernel may not expose DMI. Restrict installation to a
    # loader built on the tested Apple model; the helper checks PCI identity
    # and the exact routing masks again at boot before writing anything.
    if [ "$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null)" = "Apple Inc." ] && \
       [ "$(cat /sys/class/dmi/id/product_name 2>/dev/null)" = "MacBookPro11,1" ]; then
        _apple_xhci_helper="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/tools/apple-a1502-xhci-route-early.sh"
        [ -f "$_apple_xhci_helper" ] || { echo '[apple-xhci-route] helper missing' >&2; return 99; }
        [ "$(grep -c '^Main() {' "$rdtemp/linuxrc.syno")" -eq 1 ] || { echo '[apple-xhci-route] Main() hook missing or ambiguous' >&2; return 99; }
        sudo cp "$_apple_xhci_helper" "$rdtemp/apple-a1502-xhci-route-early.sh" || return 99
        sudo chmod 755 "$rdtemp/apple-a1502-xhci-route-early.sh" || return 99
        if ! grep -Fq '/apple-a1502-xhci-route-early.sh' "$rdtemp/linuxrc.syno"; then
            sudo sed -i '/^Main() {/a \\n/apple-a1502-xhci-route-early.sh' "$rdtemp/linuxrc.syno" || return 99
        fi
        echo '[apple-xhci-route] staged synchronous early routing fix for MacBookPro11,1'
    fi
    # linuxrc.syno 최종 확인용 - SA6400 mknod 패치와 이 netconsole-early 패치가
    # 모두 적용된 뒤의 완성본을 빌드 로그에서 그대로 확인할 수 있도록 여기로 옮김.
    sudo cat $rdtemp/linuxrc.syno
    if [ "${ORIGIN_PLATFORM}" = "broadwellntbap" ]; then
        sudo sed -i 's/IsUCOrXA="yes"/XIsUCOrXA="yes"/g; s/IsUCOrXA=yes/XIsUCOrXA=yes/g' "$rdtemp/usr/syno/share/environments.sh"
    fi
    if [ "${BUS}" != "block" ]; then
        if [ "${DETOURBMI2_PROFILE:-}" != "detourbmi2" ] && \
           [ "${ALLMOD_PML_DETOUR_PACK}" -ne 1 ]; then
            # A cached/custom ramdisk must not carry a previous test's marker.
            sudo rm -f "${rdtemp}/addons/detourbmi2.pack" "${rdtemp}/addons/"*-detour.tgz
        fi
        if [ "${MLMETHOD}" = "PML" ]; then
            echo "Use Persistent Module Loading (PML) methods on firmware and module ..."
            [ ! -d $rdtemp/usr/lib/firmware ] && sudo mkdir $rdtemp/usr/lib/firmware
            if [ "${MDLNAME}" == "custom-modules" ]; then
                sudo tar xvfz $rdtemp/exts/custom-modules/${ORIGIN_PLATFORM}*${KVER}.tgz -C $rdtemp/usr/lib/modules/  >/dev/null 2>&1
                sudo tar xvfz $rdtemp/exts/custom-modules/firmware.tgz -C $rdtemp/usr/lib/firmware/ >/dev/null 2>&1
            else
                sudo tar xvfz $rdtemp/exts/all-modules/${ORIGIN_PLATFORM}*${KVER}.tgz -C $rdtemp/usr/lib/modules/  >/dev/null 2>&1
                sudo tar xvfz $rdtemp/exts/all-modules/firmware.tgz -C $rdtemp/usr/lib/firmware/ >/dev/null 2>&1
                [ -f $rdtemp/exts/all-modules/firmwarei915.tgz ] && sudo tar xvfz $rdtemp/exts/all-modules/firmwarei915.tgz -C $rdtemp/usr/lib/firmware/ >/dev/null 2>&1
                if [ "${ALLMOD_PML_DETOUR_PACK}" -eq 1 ]; then
                    stageDetourBmi2PmlPack || return 99
                    st "Detour pack" "Included in initrd-dsm" "${ORIGIN_PLATFORM}-${DSMVER}-${KVER}-detour.tgz"
                fi
                if [ "${MDLNAME}" = all-modules ] && jq -e '.wifi != null' "$userconfigfile" >/dev/null; then
                    stageWifiPmlPack || { echo '[wifi] failed to stage Wi-Fi modules and firmware' >&2; return 99; }
                fi
                # Local-only Broadcom pilot, built against this exact DSM target.
                # Stage after the PML pack so its copies cannot replace the pilot.
                if [ "${MDLNAME}" = "all-modules" ] && [ -d /home/tc/wl ]; then
                    if [ "${ORIGIN_PLATFORM}" = "epyc7002" ] && \
                       [ "${TARGET_VERSION}" = "7.4.1" ] && \
                       [ "${TARGET_REVISION}" = "90080" ] && [ "${KVER}" = "5.10.55" ]; then
                        for _WL_MOD in wl.ko cfg80211.ko ccm.ko gcm.ko cmac.ko; do
                            if [ ! -s "/home/tc/wl/${_WL_MOD}" ]; then
                                echo "[wl-pilot] Missing or empty /home/tc/wl/${_WL_MOD}; refusing incomplete module set" >&2
                                return 99
                            fi
                        done
                        for _WL_MOD in wl.ko cfg80211.ko ccm.ko gcm.ko cmac.ko; do
                            sudo cp -f "/home/tc/wl/${_WL_MOD}" "${rdtemp}/usr/lib/modules/${_WL_MOD}" || return 99
                        done
                        echo "[wl-pilot] Staged five local modules in initrd-dsm (epyc7002 7.4.1-90080)"
                    else
                        echo "[wl-pilot] Skipped: local pilot is only for epyc7002 DSM 7.4.1-90080 / 5.10.55"
                    fi
                fi
                # End local-only Broadcom pilot.
            fi

        fi

        #epyc7003ntb 듀얼-native(하이브리드): microP SED 하드웨어 잠금만 무력화한다.
        #com1 시리얼 캡처로 확인 — ramdisk 'Handle SED for FSDN' 단계에서
        #  microPLock=$(synomulticontroller --up_lock_ctrl GET_LOCK SYNO_UP_LOCK_SED)
        #  while [ "$microPLock" = "0" ]; do sleep 1; ... done
        #이 무한 루프에 걸려 hang. 이 잠금은 섀시 백플레인 microP(물리 i2c 마이크로컨트롤러)가
        #두 컨트롤러 SED 를 중재하는 하드웨어 호출이라, 일반 박스엔 칩이 없어 영원히 0 이다.
        #ntb_eth0 피어(synoaa/HA 네트워크 조율)로는 대체 불가 → GET_LOCK 대입을 1(획득됨)로
        #치환해 SED 루프만 통과시킨다. IsFSDN=yes(=ramdisk-004 제거)는 유지되어 synoaa
        #이중 컨트롤러 네트워크 조율은 그대로 native 로 동작한다. (구 5a1c2227 방식 복구)
        #SED 는 이 박스들에 없으므로 '획득됨' 처리는 무해하다.
        if echo "epyc7003ntb" | grep -wq "${ORIGIN_PLATFORM}"; then
            sudo sed -i 's#microPLock=$(/usr/syno/bin/synomulticontroller --up_lock_ctrl GET_LOCK SYNO_UP_LOCK_SED)#microPLock=1#g' "$rdtemp/linuxrc.syno.impl"
            echo "[NTB-fix] forced microP SED UP-lock acquired (hardware chip absent) in linuxrc.syno.impl"
            #btrfs 이후 xtrace 를 ttyS0 로 유지 — SED 통과 후 다음 정지 지점을 계속 추적.
            sudo sed -i '/SYNOLoadModules xor raid6_pq zstd_compress syno_cache_protection btrfs/a exec 2>/dev/ttyS0; set -x; echo "=== NTB-TRACE-START ===" >/dev/ttyS0' "$rdtemp/linuxrc.syno.impl"
            echo "[NTB-trace] instrumented linuxrc.syno.impl (xtrace -> ttyS0 after btrfs load)"
        fi

        # Replace modules in the extracted DSM ramdisk before compression: USB
        # drivers load before the all-modules install hook can overwrite them.
        # Keep the legacy DSM 7.3 custom-kernel path and also cover the DSM
        # 7.3/7.4 detour kernel, whose signature is in P3 zImage-dsm, not P1.
        if echo "${kver5platforms}" | grep -qw "${ORIGIN_PLATFORM}" && \
           { { [ "${DSMVER}" = "7.3" ] && strings /mnt/${loaderdisk}1/zImage 2>/dev/null | grep -q "PeterSuh-Q3"; } || \
             [ "${DETOURBMI2_PROFILE:-}" = "detourbmi2" ]; }; then
            _USB_TGZ="${rdtemp}/exts/${MDLNAME}/${ORIGIN_PLATFORM}-${DSMVER}-${KVER}.tgz"
            if [ -s "${_USB_TGZ}" ]; then
                _USB_MODS="usbcore.ko usb-common.ko usb-storage.ko ehci-hcd.ko ehci-pci.ko uhci-hcd.ko xhci-hcd.ko xhci-pci.ko hid.ko hid-generic.ko usbhid.ko uas.ko fat.ko vfat.ko adt7475.ko cdc-acm.ko e1000e.ko i40e.ko igb.ko ip_tables.ko ixgbe.ko mpt3sas.ko nf_conntrack.ko nf_defrag_ipv4.ko r8168.ko sg.ko sunrpc.ko vxlan.ko loop.ko sha256_generic.ko leds-atmega1608.ko leds-atmega1608-seg7.ko leds-lp3943.ko nfs.ko nfsv2.ko nfsv3.ko nfsv4.ko"
                if [ "${MLMETHOD}" = "PML" ]; then
                    # PML already unpacked the selected exact archive into the
                    # DSM initrd above. Verify critical detour boot modules,
                    # but do not extract/copy them a second time.
                    if [ "${DETOURBMI2_PROFILE:-}" = "detourbmi2" ]; then
                        # Do not inspect the four designated built-in modules
                        # (usb-common, usbcore, xhci-hcd, xhci-pci); require
                        # only the two loadable early-storage modules.
                        for _MOD in usb-storage.ko uas.ko; do
                            if [ -s "$rdtemp/usr/lib/modules/${_MOD}" ]; then
                                continue
                            fi
                            echo "[BMI2-fix] PML archive did not stage required early module ${_MOD}" >&2
                            return 99
                        done
                    fi
                    echo "[BMI2-fix] ${MDLNAME}:PML already staged early modules; skipped duplicate copy"
                else
                    echo "[BMI2-fix] Replacing early DSM modules from ${_USB_TGZ} before initrd compression"
                    _TMPUSB=$(mktemp -d) || return 99
                    sudo tar xfz "${_USB_TGZ}" -C "${_TMPUSB}" ${_USB_MODS} >/dev/null 2>&1
                    if [ "${DETOURBMI2_PROFILE:-}" = "detourbmi2" ]; then
                        # Skip the four designated built-in modules and
                        # validate only the loadable early-storage modules.
                        for _MOD in usb-storage.ko uas.ko; do
                            if [ -s "${_TMPUSB}/${_MOD}" ]; then
                                continue
                            fi
                            echo "[BMI2-fix] missing required early module ${_MOD} in ${_USB_TGZ}" >&2
                            rm -rf "${_TMPUSB}"
                            return 99
                        done
                    fi
                    for _MOD in ${_USB_MODS}; do
                        if [ -f "${_TMPUSB}/${_MOD}" ]; then
                            sudo cp -f "${_TMPUSB}/${_MOD}" "$rdtemp/usr/lib/modules/${_MOD}" || { rm -rf "${_TMPUSB}"; return 99; }
                            echo "[BMI2-fix] Replaced: ${_MOD}"
                        fi
                    done
                    rm -rf "${_TMPUSB}"
                fi
            elif [ "${DETOURBMI2_PROFILE:-}" = "detourbmi2" ]; then
                echo "[BMI2-fix] all-modules archive is missing; cannot safely boot detour kernel" >&2
                return 99
            fi
        fi
    fi
    sudo chmod +x $rdtemp/usr/sbin/modprobe    

    # add dummy loop0 test
    #sudo curl -kL# https://raw.githubusercontent.com/PeterSuh-Q3/tcrpfriend/main/buildroot/board/tcrpfriend/rootfs-overlay/root/boot-image-dummy-sda.img.gz -o $rdtemp/root/boot-image-dummy-sda.img.gz
    #sudo curl -kL# https://raw.githubusercontent.com/PeterSuh-Q3/tcrpfriend/main/buildroot/board/tcrpfriend/rootfs-overlay/root/load-sda-first.sh -o $rdtemp/root/load-sda-first.sh
    #sudo chmod +x $rdtemp/root/load-sda-first.sh 
    #sudo mkdir -p $rdtemp/etc/udev/rules.d
    #sudo curl -kL# https://raw.githubusercontent.com/PeterSuh-Q3/tcrpfriend/main/buildroot/board/tcrpfriend/rootfs-overlay/etc/udev/rules.d/99-custom.rules -o $rdtemp/etc/udev/rules.d/99-custom.rules
    #sudo curl -kL# https://raw.githubusercontent.com/PeterSuh-Q3/losetup/master/sbin/libsmartcols.so.1 -o $rdtemp/usr/lib/libsmartcols.so.1
    #sudo curl -kL# https://raw.githubusercontent.com/PeterSuh-Q3/losetup/master/sbin/losetup -o $rdtemp/usr/sbin/losetup
    #sudo chmod +x $rdtemp/usr/sbin/losetup

    RAMDISK_PATH="$rdtemp"
    # Wi-Fi configuration must remain root-only, but the surrounding addons
    # staging directory and build-generated metadata must be writable by the
    # current builder.  Do not recursively change extracted archive owners.
    [ ! -L "$rdtemp/addons" ] || { echo '[addons] Refusing symlink staging directory' >&2; return 99; }
    sudo mkdir -p "$rdtemp/addons" || return 99
    sudo chown "$(id -u):$(id -g)" "$rdtemp/addons" || return 99
    local _addon_file
    for _addon_file in VERSION LKM_VERSION MODULES_VERSION MODULE_TYPE DMI synoinfo.conf mshell-manager.json synosmartinfo.json amdgpu-driver.json; do
        [ ! -L "$rdtemp/addons/$_addon_file" ] || { echo "[addons] Refusing symlink: $_addon_file" >&2; return 99; }
        if [ -e "$rdtemp/addons/$_addon_file" ]; then
            [ -f "$rdtemp/addons/$_addon_file" ] || return 99
            sudo chown "$(id -u):$(id -g)" "$rdtemp/addons/$_addon_file" || return 99
        fi
    done
    [ -w "$rdtemp/addons" ] || { echo '[addons] Staging directory is not writable' >&2; return 99; }
    # Encode SSID and validate the stored derived PSK before writing the addon.
    sudo rm -f "$rdtemp/addons/mshell-wifi.conf"
    if jq -e '.wifi != null' "$userconfigfile" >/dev/null; then
        (
            set +x
            umask 077
            jq -e '(.wifi.ssid|type)=="string" and (.wifi.ssid|utf8bytelength)>0 and (.wifi.ssid|utf8bytelength)<=32 and (.wifi.psk|type)=="string" and (.wifi.psk|length)==64 and (.wifi.psk|explode|all((. >= 48 and . <= 57) or (. >= 65 and . <= 70) or (. >= 97 and . <= 102)))' "$userconfigfile" >/dev/null || exit 1
            ssid_hex=$(jq -j '.wifi.ssid' "$userconfigfile" | od -An -tx1 | tr -d ' \n')
            [ -s "$rdtemp/exts/wifi-tools/wifi-tools.tgz" ] || { echo '[wifi] wifi-tools addon is required when Wi-Fi is configured' >&2; exit 1; }
            psk=$(jq -r '.wifi.psk' "$userconfigfile") || exit 1
            printf 'update_config=0\nnetwork={\n ssid=%s\n scan_ssid=1\n key_mgmt=WPA-PSK\n psk=%s\n}\n' "$ssid_hex" "$psk" | sudo sh -c 'umask 077; cat > "$1"' sh "$rdtemp/addons/mshell-wifi.conf"
        ) || { echo "[wifi] Invalid configuration or staging failure" >&2; return 99; }
    fi
    # Patch synoinfo.conf
    mkdir -p "${RAMDISK_PATH}/addons" || return 99
    if [ "$(readConfigKey general synology_module_restore)" = "true" ]; then
        [ -d /dev/shm/hda1-smallfix ] || { echo "[synology-module-restore] missing smallfix bundle" >&2; return 99; }
        [ -s /dev/shm/hda1-smallfix/U0.tar ] || { echo "[synology-module-restore] missing staged U0.tar" >&2; return 99; }
        sudo cp -a /dev/shm/hda1-smallfix "${RAMDISK_PATH}/addons/" || return 99
        echo "[synology-module-restore] Embedded U0 module archive and smallfix layers in initrd-dsm"
    fi
    echo "v${rploaderver}" >"${RAMDISK_PATH}/addons/VERSION" || return 99
    # MSHELL Manager 의 System Info 탭에서 표시할 빌드 시점 스냅샷.
    # user_config.json(라이브 설정)과는 별개로, 이 커스텀 램디스크가
    # 실제로 어떤 LKM/모듈팩/모듈 로딩 방식으로 빌드됐는지를 기록한다 -
    # 재빌드 전까지는 라이브 설정이 바뀌어도 이 값은 그대로여야 정확하다.
    echo "${redpillmake}-${TAG}" >"${RAMDISK_PATH}/addons/LKM_VERSION" || return 99
    echo "${MODULES_TAG}" >"${RAMDISK_PATH}/addons/MODULES_VERSION" || return 99
    echo "${MDLNAME} (${MLMETHOD})" >"${RAMDISK_PATH}/addons/MODULE_TYPE" || return 99
    # menu_m.sh records current board DMI in general.board before an
    # interactive build. Headless builds use the last saved value, if any.
    local board_snapshot
    board_snapshot="$(readConfigKey "general" "board")"
    if [ -n "${board_snapshot}" ]; then
      printf '%s\n' "${board_snapshot}" >"${RAMDISK_PATH}/addons/DMI" || return 99
      chmod 644 "${RAMDISK_PATH}/addons/DMI" || return 99
    fi
    echo -n "."
    echo -n "" >"${RAMDISK_PATH}/addons/synoinfo.conf" || return 99
    for KEY in "${!SYNOINFO[@]}"; do
      echo "Set synoinfo ${KEY}"
      echo "${KEY}=\"${SYNOINFO[${KEY}]}\"" >>"${RAMDISK_PATH}/addons/synoinfo.conf" || return 99
      _set_conf_kv "${RAMDISK_PATH}/etc/synoinfo.conf" "${KEY}" "${SYNOINFO[${KEY}]}"
      _set_conf_kv "${RAMDISK_PATH}/etc.defaults/synoinfo.conf" "${KEY}" "${SYNOINFO[${KEY}]}"
    done
    cat "${RAMDISK_PATH}/addons/synoinfo.conf"

    #copy redoill lkm rp.ko.
    sudo cp -vf /home/tc/custom-module/redpill.ko "${RAMDISK_PATH}/addons/rp.ko"

    #copy bmi2_emul.ko for BMI2 instruction emulation on Ivy Bridge / J4125 (5.10.55+)
    #if [ -f /home/tc/redpill-load/src/bmi2_emul/bmi2_emul.ko ]; then
    #    sudo mkdir -p "${RAMDISK_PATH}/usr/lib/modules"
    #    sudo cp -vf /home/tc/redpill-load/src/bmi2_emul/bmi2_emul.ko "${RAMDISK_PATH}/usr/lib/modules/bmi2_emul.ko"
    #fi

    #copy user dts file.
    [ -f /home/tc/model.dts ] && sudo cp /home/tc/model.dts "${RAMDISK_PATH}/addons/model.dts"

    # Package versions and checksums are centrally maintained by tcrp-modules.
    # This avoids three independent release/API lookups during every build.
    LATEST_PACKAGE_MANIFEST="/tmp/mshell-tcrp-latest.json"
    LATEST_PACKAGE_MANIFEST_URL="https://raw.githubusercontent.com/PeterSuh-Q3/tcrp-modules/main/aeudev/recipes/latest.json"
    # aeudev's universal recipe downloads this file together with install.sh.
    # Prefer that verified local copy; only use Raw GitHub as a fallback for
    # older extension caches that predate the manifest file.
    # Extension files are stored below the platform/kernel-specific recipe
    # directory (for example aeudev/apollolake_44302/latest.json), not at the
    # aeudev directory root.
    LATEST_PACKAGE_MANIFEST_LOCAL="$(find /home/tc/redpill-load/custom/extensions/aeudev \
      -type f -name latest.json -print -quit 2>/dev/null)"
    if [ -s "${LATEST_PACKAGE_MANIFEST_LOCAL}" ]; then
      cp -f "${LATEST_PACKAGE_MANIFEST_LOCAL}" "${LATEST_PACKAGE_MANIFEST}"
      echo "Using aeudev bundled latest.json"
    else
      curl -kfsSL --retry 3 --connect-timeout 15 "${LATEST_PACKAGE_MANIFEST_URL}" \
        -o "${LATEST_PACKAGE_MANIFEST}" 2>/dev/null || rm -f "${LATEST_PACKAGE_MANIFEST}"
      echo "Using Raw GitHub fallback for latest.json"
    fi
    if [ ! -s "${LATEST_PACKAGE_MANIFEST}" ] || ! jq -e '.schema == 1 and (.packages | type == "object")' "${LATEST_PACKAGE_MANIFEST}" >/dev/null 2>&1; then
      echo "[!] Central package manifest unavailable or invalid; SPK staging skipped."
      rm -f "${LATEST_PACKAGE_MANIFEST}"
    fi
    # Ensure a reused build tree cannot carry older embedded package payloads
    # into initrd-dsm. Only the small pinned metadata is retained here.
    sudo rm -f "${RAMDISK_PATH}/addons"/mshellmanager-x86_64-*.spk \
      "${RAMDISK_PATH}/addons"/Synosmartinfo-x86_64-*.spk \
      "${RAMDISK_PATH}/addons"/syno-amdgpu-runtime-*.spk

    MSHELL_MANAGER_ASSET_JSON="$(jq -c '
      def version($prefix): select(type == "string" and startswith($prefix) and endswith(".spk"))
        | .[($prefix | length):-4] | select((split(".") | length) == 3 and
          (split(".") | all(length > 0 and (explode | all(. >= 48 and . <= 57)))));
      .packages.mshell_manager.assets[]? | (.name | version("mshellmanager-x86_64-")) as $version |
      . + {package_id: "mshellmanager", version: $version}
    ' "${LATEST_PACKAGE_MANIFEST}" 2>/dev/null | head -n 1)"
    MSHELL_MANAGER_SPK="$(printf '%s' "${MSHELL_MANAGER_ASSET_JSON}" | jq -r '.name // empty' 2>/dev/null)"
    MSHELL_MANAGER_URL="$(printf '%s' "${MSHELL_MANAGER_ASSET_JSON}" | jq -r '.url // empty' 2>/dev/null)"
    MSHELL_MANAGER_SHA256="$(printf '%s' "${MSHELL_MANAGER_ASSET_JSON}" | jq -r '.sha256 // empty' 2>/dev/null)"
    MSHELL_MANAGER_SIZE="$(printf '%s' "${MSHELL_MANAGER_ASSET_JSON}" | jq -r '.size // empty' 2>/dev/null)"
    if ! echo "${MSHELL_MANAGER_SPK}" | grep -Eq '^mshellmanager-x86_64-[0-9]+\.[0-9]+\.[0-9]+\.spk$' || \
        [ "${MSHELL_MANAGER_URL##*/}" != "${MSHELL_MANAGER_SPK}" ] || \
        ! echo "${MSHELL_MANAGER_SHA256}" | grep -Eq '^[a-f0-9]{64}$' || \
        ! echo "${MSHELL_MANAGER_SIZE}" | grep -Eq '^[1-9][0-9]*$'; then
      echo "[!] MSHELL Manager latest release metadata is missing or invalid; skipped."
    else
      printf '%s' "${MSHELL_MANAGER_ASSET_JSON}" > "${RAMDISK_PATH}/addons/mshell-manager.json" || return 99
      echo "MSHELL Manager metadata saved; SPK will be downloaded after DSM boots"
    fi

    SSI_ASSET_JSON="$(jq -c '
      def version($prefix): select(type == "string" and startswith($prefix) and endswith(".spk"))
        | .[($prefix | length):-4] | select((split(".") | length) == 3 and
          (split(".") | all(length > 0 and (explode | all(. >= 48 and . <= 57)))));
      .packages.syno_smart_info.assets[]? | (.name | version("Synosmartinfo-x86_64-")) as $version |
      . + {package_id: "Synosmartinfo", version: $version}
    ' "${LATEST_PACKAGE_MANIFEST}" 2>/dev/null | head -n 1)"
    SSI_SPK="$(printf '%s' "${SSI_ASSET_JSON}" | jq -r '.name // empty' 2>/dev/null)"
    SSI_URL="$(printf '%s' "${SSI_ASSET_JSON}" | jq -r '.url // empty' 2>/dev/null)"
    SSI_SHA256="$(printf '%s' "${SSI_ASSET_JSON}" | jq -r '.sha256 // empty' 2>/dev/null)"
    SSI_SIZE="$(printf '%s' "${SSI_ASSET_JSON}" | jq -r '.size // empty' 2>/dev/null)"
    if ! echo "${SSI_SPK}" | grep -Eq '^Synosmartinfo-x86_64-[0-9]+\.[0-9]+\.[0-9]+\.spk$' || \
        [ "${SSI_URL##*/}" != "${SSI_SPK}" ] || \
        ! echo "${SSI_SHA256}" | grep -Eq '^[a-f0-9]{64}$' || \
        ! echo "${SSI_SIZE}" | grep -Eq '^[1-9][0-9]*$'; then
      echo "[!] Syno Smart Info latest release metadata is missing or invalid; skipped."
    else
      printf '%s' "${SSI_ASSET_JSON}" > "${RAMDISK_PATH}/addons/synosmartinfo.json" || return 99
      echo "Syno Smart Info metadata saved; SPK will be downloaded after DSM boots"
    fi

    # Intel GPU Top and AMDGPU Top are bundled and managed by MSHELL Manager,
    # so neither SPK is staged into /addons or installed by aeudev. If a
    # supported AMD display controller is present, stage only the AMD runtime.
    if [ ! -x "/home/tc/tools/install-amdgpu-addon.sh" ]; then
      echo "[amdgpu] staging helper is absent from my.sh.gz; AMD packages were not embedded"
    else
      /home/tc/tools/install-amdgpu-addon.sh "${ORIGIN_PLATFORM}" "${DSMVER}" "${KVER}" \
        "${RAMDISK_PATH}/addons" "${LATEST_PACKAGE_MANIFEST}" || echo "[amdgpu] package staging failed; continuing loader build"
      if detect_amd_gpu && [ ! -s "${RAMDISK_PATH}/addons/amdgpu-driver.json" ]; then
        echo "[amdgpu] AMD GPU detected, but the verified AMD runtime was not embedded"
      fi
    fi

    # nvidiadriver addon: junior can't read user_config.json, so bake the menu
    # choice (published SPK driver / optional FFmpeg and container runtime) into
    # /addons/nvidia.conf for its install.sh (on_patches). Empty driver => Auto
    # (install.sh detects the GPU).
    if grep -q '"nvidiadriver"' /home/tc/redpill-load/bundled-exts.json 2>/dev/null; then
      NVDRV=$(jq -r '.general.nvidia_driver // empty' "${userconfigfile}" 2>/dev/null)
      NVFLAVOR=$(jq -r '.general.nvidia_flavor // "proprietary"' "${userconfigfile}" 2>/dev/null)
      NVFF=$(jq -r '.general.nvidia_ffmpeg // empty' "${userconfigfile}" 2>/dev/null)
      NVCR=$(jq -r '.general.nvidia_container_runtime // empty' "${userconfigfile}" 2>/dev/null)
      NVSPK=$(jq -r '.general.nvidia_spk_delivery // "true"' "${userconfigfile}" 2>/dev/null)
      NVVOL=$(jq -r '.general.nvidia_data_volume // empty' "${userconfigfile}" 2>/dev/null)
      [[ -z "$NVDRV" || "$NVDRV" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || NVDRV=""
      [[ "$NVFLAVOR" = open || "$NVFLAVOR" = proprietary ]] || NVFLAVOR=proprietary
      [[ "$NVFF" = true || "$NVFF" = false ]] || NVFF=false
      [[ "$NVCR" = true || "$NVCR" = false ]] || NVCR=false
      [[ "$NVSPK" = true || "$NVSPK" = false ]] || NVSPK=true
      [[ -z "$NVVOL" || "$NVVOL" =~ ^volume[0-9]+$ ]] || NVVOL=""
      { if [ -n "$NVDRV" ]; then echo "nvidia_driver=$NVDRV"; fi
        echo "nvidia_flavor=$NVFLAVOR"
        echo "nvidia_ffmpeg=$NVFF"
        echo "nvidia_container_runtime=$NVCR"
        echo "nvidia_spk_delivery=$NVSPK"
        if [ -n "$NVVOL" ]; then echo "nvidia_data_volume=$NVVOL"; fi
      } | sudo tee "${RAMDISK_PATH}/addons/nvidia.conf" >/dev/null
      echo "nvidiadriver: baked /addons/nvidia.conf (driver=${NVDRV:-auto} flavor=$NVFLAVOR ffmpeg=$NVFF container-runtime=$NVCR spk=$NVSPK volume=${NVVOL:-volume1})"
    fi

    # epyc7003ntb (PAS7700): 단일(single) standalone 방식으로 통일 — 피어/이중 컨트롤러
    # 조율을 쓰지 않으므로 ntb_eth0.json(컨트롤러 역할 파일) 베이킹은 제거했다.
    # (misc addon 이 단일 노드용 synomulticontroller 래퍼로 apply-lock 을 통과시키고,
    #  IsFSDN 은 junior=ramdisk-004, 설치본=misc late 에서 각각 off 처리)

    [ ! -f "${RAMDISK_PATH}/etc.defaults/rc.sas" ] && sudo touch "${RAMDISK_PATH}/etc.defaults/rc.sas"

    #mark PML or not
    if [ "${BUS}" != "block" ]; then
        [ "${MLMETHOD}" = "PML" ] && sudo touch "${RAMDISK_PATH}/addons/pml_on" || sudo rm -f "${RAMDISK_PATH}/addons/pml_on"
    fi

    # 2026-08-21: exts/all-modules/firmwareamdgpu.tgz는 (kernel5 플랫폼 기준)
    # initrd-dsm 전체의 약 28%(28MB)를 차지하는데, tcrp-modules의
    # all-modules/src/install.sh는 하드웨어 감지 없이 "파일이 있으면 무조건
    # 설치"한다 - AMD GPU가 없는 대부분의 서버(예: epyc7002/SA6400은 AMD EPYC
    # CPU 서버 플랫폼일 뿐 AMD GPU 유무와는 무관)에서도 항상 그대로 실린다.
    # detect_amd_gpu()(위쪽 dlgmenuheight() 근처에 정의, install-amdgpu-addon.sh
    # 와 동일한 0300/0302/0380 클래스 판정)를 재사용해, 실제 AMD GPU가 없으면
    # cpio로 묶기 전에 이 파일만 제거한다. PML이든 IML이든 exts/ 트리 전체가
    # 그대로 initrd-dsm에 포함되므로 MLMETHOD와 무관하게 항상 확인한다.
    if [ -f "${rdtemp}/exts/all-modules/firmwareamdgpu.tgz" ] && ! detect_amd_gpu; then
        _AMDGPU_FW_SIZE=$(du -h "${rdtemp}/exts/all-modules/firmwareamdgpu.tgz" 2>/dev/null | awk '{print $1}')
        echo "No AMD GPU detected - dropping exts/all-modules/firmwareamdgpu.tgz (${_AMDGPU_FW_SIZE}) from initrd-dsm"
        sudo rm -f "${rdtemp}/exts/all-modules/firmwareamdgpu.tgz"
    fi

    # Request BCM4360 loading only when the selected module pack contains it.
    _bcm4360_present=0
    _bcm4360_dsm=$(printf '%s' "$TARGET_VERSION" | cut -d. -f1,2)
    _bcm4360_pack="$rdtemp/exts/${MDLNAME}/${ORIGIN_PLATFORM}-${_bcm4360_dsm}-${KVER}.tgz"
    if [ -f "$rdtemp/usr/lib/modules/bcm4360_open.ko" ]; then
        _bcm4360_present=1
    elif [ -f "$_bcm4360_pack" ] && sudo tar -tzf "$_bcm4360_pack" 2>/dev/null | grep -E '(^|/)bcm4360_open\.ko$' >/dev/null; then
        _bcm4360_present=1
    fi
    if [ "$_bcm4360_present" -eq 1 ]; then
        sudo mkdir -p "$rdtemp/usr/lib/modules-load.d" || return 99
        printf '%s\n' bcm4360_open | sudo tee "$rdtemp/usr/lib/modules-load.d/90-bcm4360-open.conf" >/dev/null || return 99
        echo '[wifi] Added bcm4360_open modules-load configuration'
    fi

    # Build and validate the archive in /tmp before replacing P3's initrd-dsm.
    # P3 is usually vfat mounted with root-owned emulated permissions: a `sudo
    # cpio ... > /mnt/...` redirect is still opened by tc and silently leaves
    # the old initrd in place.  Stage first, then use sudo for the final write.
    INITRD_TMP="$(mktemp /tmp/initrd-dsm.XXXXXX)" || { echo "ERROR: cannot create temporary initrd"; return 99; }
    if [ "$RD_COMPRESSED" = "false" ]; then
        echo "Ramdisk is not compressed; creating raw cpio archive"
        if ! (cd "$rdtemp" && sudo find . -print | sudo cpio -o -H newc -R root:root > "$INITRD_TMP"); then
            rm -f "$INITRD_TMP"
            echo "ERROR: initrd archive creation failed"
            return 99
        fi
        if ! cpio -it < "$INITRD_TMP" >/dev/null 2>&1; then
            rm -f "$INITRD_TMP"
            echo "ERROR: generated initrd archive validation failed"
            return 99
        fi
    else
        echo "Ramdisk is compressed; creating xz/lzma archive"
        if ! (cd "$rdtemp" && sudo find . -print | sudo cpio -o -H newc -R root:root | xz -9 --format=lzma > "$INITRD_TMP"); then
            rm -f "$INITRD_TMP"
            echo "ERROR: compressed initrd archive creation failed"
            return 99
        fi
        if ! xz -t "$INITRD_TMP"; then
            rm -f "$INITRD_TMP"
            echo "ERROR: generated compressed initrd validation failed"
            return 99
        fi
    fi
    # Advisory only: report the exact validated artifact, never change build status.
    if [ -n "${MSHELL_NEHALEM_REPORT:-}" ]; then
        : > "${MSHELL_NEHALEM_REPORT}.attempted" 2>/dev/null || true
        if [ -x /home/tc/tools/check-loader-build-nehalem.sh ]; then
            timeout 90 /home/tc/tools/check-loader-build-nehalem.sh --auto --initrd "$INITRD_TMP" --report "$MSHELL_NEHALEM_REPORT" || true
        else
            : # The final build result reports that the checker was unavailable.
        fi
    fi
    if ! sudo dd if="$INITRD_TMP" of="/mnt/${loaderdisk}3/initrd-dsm" conv=fsync status=progress; then
        rm -f "$INITRD_TMP"
        echo "ERROR: failed to publish initrd-dsm to loader partition"
        return 99
    fi
    rm -f "$INITRD_TMP"
    
    if [ "$WITHFRIEND" = "YES" ]; then
        msgnormal "Setting default boot entry to TCRP Friend"
    else
        msgnormal "Setting default boot entry to JOT ${BUS}"
    fi
    if [ -f /tmp/test_mode ]; then
        cecho g "###############################  This is Test Mode  ############################"
    fi
    sudo sed -i '/set default="*"/cset default="0"' /tmp/grub.cfg
    msgnormal "Default GRUB boot entry: 0"

    if [[ $BIOS_CNT -eq 1 ]] && [ "$FRKRNL" = "YES" ]; then
        sudo sed -i "s/6234-C863/1234-5678/g" /tmp/grub.cfg
    fi
    sudo cp -vf /tmp/grub.cfg /mnt/${loaderdisk}1/boot/grub/grub.cfg
st "gen grub     " "Gen GRUB entries" "Finished Gen GRUB entries : ${MODEL}"
[ "${BUS}" != "block" ] && log_build_step "Gen GRUB entries" 10 12

# finalization commands...
    [ -f /mnt/${loaderdisk}3/loader72.img ] && rm /mnt/${loaderdisk}3/loader72.img
    [ -f /mnt/${loaderdisk}3/grub72.cfg ] && rm /mnt/${loaderdisk}3/grub72.cfg
    [ -f /mnt/${loaderdisk}3/initrd-dsm72 ] && rm /mnt/${loaderdisk}3/initrd-dsm72

    sudo cp -vf $rdtemp/linuxrc.syno.impl /home/tc/linuxrc.syno.impl.${SYNOMODEL}
    sudo cp -vf $rdtemp/usr/sbin/init.post /home/tc/init.post.${SYNOMODEL}
    sudo rm -rf $rdtemp /home/tc/friend /home/tc/cache/*.pat

    if [[ $BIOS_CNT -eq 1 ]] && [ "$FRKRNL" = "YES" ]; then 
        msgnormal "Skip Caching files on xTCRP with Synoboot Injected."
    else
        if [ "${BUS}" != "block" ]; then
            msgnormal "Caching files for future use"
            [ ! -d ${local_cache} ] && mkdir ${local_cache}
        
            # Discover remote file size
            patfile=$(ls /home/tc/redpill-load/cache/*${TARGET_REVISION}*.pat | head -1)    
            FILESIZE=$(stat -c%s "${patfile}")
            SPACELEFT=$(df --block-size=1 | awk '/'${loaderdisk}'3/{print $4}') # Check disk space left    
        
            FILESIZE_FORMATTED=$(printf "%'d" "${FILESIZE}")
            SPACELEFT_FORMATTED=$(printf "%'d" "${SPACELEFT}")
            FILESIZE_MB=$((FILESIZE / 1024 / 1024))
            SPACELEFT_MB=$((SPACELEFT / 1024 / 1024))    
        
            echo "FILESIZE  = ${FILESIZE_FORMATTED} bytes (${FILESIZE_MB} MB)"
            echo "SPACELEFT = ${SPACELEFT_FORMATTED} bytes (${SPACELEFT_MB} MB)"
        
            if [ 0${FILESIZE} -ge 0${SPACELEFT} ]; then
                # No disk space to download, change it to RAMDISK
                echo "No adequate space on ${local_cache} to backup cache pat file, clean up PAT file now ....."
                sudo sh -c "rm -vf $(ls -t ${local_cache}/*.pat | head -n 1)"
            fi
        
            if [ -f ${patfile} ]; then
                echo "Found ${patfile}, moving to cache directory : ${local_cache} "
                # 2026-07-22: .pat 전체(보통 300~400MB, 대부분 DSM 자체 설치용 페이로드로
                # 로더 빌드엔 불필요)를 그대로 영구 캐시하던 것을, 실제 참조되는 5개 파일
                # (zImage/rd.gz: redpill-load 커널·램디스크, GRUB_VER/grub_cksum.syno:
                # bootp1_copy/bootp2_copy, VERSION: 이 스크립트 자신이 3417번째 줄 근방에서
                # 직접 추출) 만 뽑아 재압축한 "미니 pat"으로 대체해 캐시 용량을 절감한다
                # (실측 398MB -> 약 9MB, 97%+ 절감). 파일명은 원본과 동일하게 유지해
                # redpill-load의 "파일이 이미 있으면 다운로드 스킵" 로직과 완전히 호환된다.
                # 5개 중 하나라도 못 찾으면 안전하게 원본 그대로 보존한다(폴백).
                #
                # 2026-07-22 실기 검증: testarchive()(암호화 여부 판별)가 파일의 2번째
                # 바이트만으로 tar/암호화 형식을 판별하는데(od -bcN2), 원본 .pat은
                # "tar -cf x.pat ./"처럼 디렉토리 자체를 아카이빙해 첫 엔트리가 "./"
                # (바이트 './' )로 시작하는 반면, 개별 파일명을 나열해 만든 첫 버전은
                # 첫 엔트리가 "zImage"(바이트 'zI')로 시작해 판별식 어디에도 안 걸려
                # "maybe corrupted"로 오판, 빌드가 깨지는 사고가 실측 확인됨
                # (sa6400_90075.pat, 12.9MB 미니 pat). 추출을 별도 하위 디렉토리에
                # 하고 그 디렉토리(".")를 통째로 아카이빙해 원본과 동일하게 "./" 로
                # 시작하는 tar를 만들도록 수정.
                MINIPAT_FILES="zImage rd.gz GRUB_VER grub_cksum.syno VERSION"
                MINIPAT_TMPDIR="$(mktemp -d)"
                MINIPAT_INNER="${MINIPAT_TMPDIR}/extracted"
                mkdir -p "${MINIPAT_INNER}"
                MINIPAT_OK=1
                MINIPAT_RESOLVED=""
                MINIPAT_LISTING="$(tar -tf "${patfile}" 2>/dev/null)"

                for _mp_f in ${MINIPAT_FILES}; do
                    _mp_resolved="$(echo "${MINIPAT_LISTING}" | grep -E "(^|/)${_mp_f}\$" | head -1)"
                    if [ -z "${_mp_resolved}" ]; then
                        echo "[minipat] ${_mp_f} not found in ${patfile} - keeping original pat as-is"
                        MINIPAT_OK=0
                        break
                    fi
                    MINIPAT_RESOLVED="${MINIPAT_RESOLVED}${MINIPAT_RESOLVED:+ }${_mp_resolved}"
                done

                # [netconsole] hda1.tgz 는 미니팻 대상 목록(MINIPAT_FILES)에 없어서
                # 그대로 두면 버려진다. 그 안의 netconsole.ko(부트타임 ramdisk 계열엔
                # 없고 DSM 자체 설치본에만 있는 모듈)를, 원본 .pat 이 아직 손 안에 있는
                # 지금 미리 뽑아 미니팻 본문(MINIPAT_INNER)에 usr/lib/modules/netconsole.ko
                # 로 같이 담아둔다 - 이렇게 미니팻 자체에 내장해야 다음 빌드가 이 미니팻
                # 캐시만 재사용해도(hda1.tgz 는 이미 사라진 뒤라도) 계속 꺼내 쓸 수 있다.
                # 주의: 이 함수가 "이미 netconsole.ko 를 내장한 미니팻"을 다시 patfile
                # 로 받아 재압축하는 경우(재실행/재캐싱)도 있는데, 그런 입력엔 애초에
                # hda1.tgz 가 없어 매번 hda1.tgz 로만 시도하면 재압축할 때마다
                # netconsole.ko 가 조용히 빠지는 회귀가 생긴다(실기 확인). patfile 에서
                # usr/lib/modules/netconsole.ko 를 직접 추출 시도부터 하고, 없을 때만
                # hda1.tgz 를 거친다. BusyBox tar 는 이 .pat 이 tar -cf x.pat ./ 로
                # 만들어져 내부 경로가 "./usr/lib/modules/netconsole.ko" 인 것을 "./"
                # 없이 요청하면 못 찾는 것을 실기로 확인 - 재압축 시마다 netconsole.ko
                # 가 빠지던 회귀의 진짜 원인이었다.
                if [ "${MINIPAT_OK}" -eq 1 ]; then
                    if tar -xf "${patfile}" -C "${MINIPAT_INNER}" ./usr/lib/modules/netconsole.ko 2>/dev/null \
                       && [ -f "${MINIPAT_INNER}/usr/lib/modules/netconsole.ko" ]; then
                        echo "[netconsole] embedded netconsole.ko into minipat cache (already present in patfile)"
                    else
                        _nc_hda1="$(echo "${MINIPAT_LISTING}" | grep -E "(^|/)hda1\.tgz\$" | head -1)"
                        if [ -n "${_nc_hda1}" ] \
                           && tar -xf "${patfile}" -C "${MINIPAT_TMPDIR}" "${_nc_hda1}" 2>/dev/null \
                           && tar -xf "${MINIPAT_TMPDIR}/${_nc_hda1}" -C "${MINIPAT_INNER}" usr/lib/modules/netconsole.ko 2>/dev/null \
                           && [ -f "${MINIPAT_INNER}/usr/lib/modules/netconsole.ko" ]; then
                            echo "[netconsole] embedded netconsole.ko into minipat cache (extracted from hda1.tgz)"
                        else
                            echo "[netconsole] netconsole.ko not embedded into minipat cache (not found in patfile or hda1.tgz)"
                        fi
                    fi
                fi

                if [ "${MINIPAT_OK}" -eq 1 ]; then
                    if tar -xf "${patfile}" -C "${MINIPAT_INNER}" ${MINIPAT_RESOLVED} 2>/dev/null \
                       && tar -cf "${MINIPAT_TMPDIR}/$(basename ${patfile})" -C "${MINIPAT_INNER}" . 2>/dev/null; then
                        echo "[minipat] Reduced $(basename ${patfile}) to 5 essential files (zImage/rd.gz/GRUB_VER/grub_cksum.syno/VERSION)"
                        sudo cp -vf "${MINIPAT_TMPDIR}/$(basename ${patfile})" "${local_cache}"
                    else
                        echo "[minipat] selective repack failed - keeping original pat as-is"
                        MINIPAT_OK=0
                    fi
                fi
                [ "${MINIPAT_OK}" -eq 0 ] && sudo cp -vf "${patfile}" "${local_cache}"
                rm -rf "${MINIPAT_TMPDIR}"
                $( [ "$FRKRNL" != "NO" ] && echo sudo ) rm -vf /home/tc/redpill-load/cache/*.pat
            fi
st "cachingpat" "Caching pat file" "Cached file to: ${local_cache}"
[ "${BUS}" != "block" ] && log_build_step "Caching pat file" 11 12
        fi
    fi

    cleanupmemory

}

function curlfriend() {
    REPO="PeterSuh-Q3/tcrpfriend"
    FRTAG=""

    if [ -f /tmp/test_mode ]; then
        cecho g "###############################  This is Test Mode  ############################"
        PRERELEASE_TAG=$(curl -sk "https://api.github.com/repos/$REPO/releases" | \
          jq -r '.[] | select(.prerelease == true) | .tag_name' | head -n 1)
        if [ -n "$PRERELEASE_TAG" ]; then
            echo "Pre-release tag found: $PRERELEASE_TAG"
            FRTAG="$PRERELEASE_TAG"
        fi
        writeConfigKey "general" "friendautoupd" "false"
    fi

    if [ -z "$FRTAG" ]; then
        LATESTURL=$(curl --connect-timeout 5 -skL -w %{url_effective} -o /dev/null "https://github.com/$REPO/releases/latest")
        FRTAG="${LATESTURL##*/}"
        [ -f /tmp/test_mode ] || echo "Latest tag: $FRTAG"
    fi

    # [ "${CPU}" = "HP" ] && FRTAG="${FRTAG}a"
    echo "FRIEND TAG is ${FRTAG}"

    curl -kLO# "https://github.com/$REPO/releases/download/${FRTAG}/chksum" \
         -O "https://github.com/$REPO/releases/download/${FRTAG}/bzImage-friend" \
         -O "https://github.com/$REPO/releases/download/${FRTAG}/initrd-friend"

    if [ $? -ne 0 ]; then
        msgalert "Download failed from github.com friend... !!!!!!!!"
    else
        msgnormal "Bringing over my friend from github.com Done!!!!!!!!!!!!!!"
    fi
}

function bringoverfriend() {
  local retval=0

  [ ! -d /home/tc/friend ] && mkdir -p /home/tc/friend && cd /home/tc/friend

  if [ ! -f /mnt/${tcrppart}/bzImage-friend ] || [ -f /tmp/test_mode ]; then
    # 파일 없음 → curlfriend 호출 후 리턴값 전달
    curlfriend || { retval=2; msgalert "curlfriend failed"; }
    return $retval
  fi

  echo -n "Checking for latest friend -> "
  URL="https://github.com/PeterSuh-Q3/tcrpfriend/releases/latest/download/chksum"
  curl --connect-timeout 5 -s -k -L "$URL" -O || { retval=3; msgalert "Failed to download chksum"; return $retval; }

  if [ -f chksum ]; then
    FRIENDVERSION="$(grep VERSION chksum | awk -F= '{print $2}')"
    BZIMAGESHA256="$(grep bzImage-friend chksum | awk '{print $1}')"
    INITRDSHA256="$(grep initrd-friend chksum | awk '{print $1}')"

    if [ "$(sha256sum /mnt/${tcrppart}/bzImage-friend | awk '{print $1}')" = "$BZIMAGESHA256" ] && \
       [ "$(sha256sum /mnt/${tcrppart}/initrd-friend | awk '{print $1}')" = "$INITRDSHA256" ]; then
      msgnormal "OK, latest \n"
      return 0  # 최신 버전
    else
      msgwarning "Found new version, bringing over new friend version : $FRIENDVERSION \n"
      curlfriend || { retval=2; msgalert "curlfriend update failed"; return $retval; }
      
      # 체크섬 검증
      if [ -f bzImage-friend ] && [ -f initrd-friend ] && [ -f chksum ]; then
        [ "$(sha256sum bzImage-friend | awk '{print $1}')" != "$BZIMAGESHA256" ] && { retval=2; msgalert "bzImage-friend checksum ERROR!"; return $retval; }
        [ "$(sha256sum initrd-friend | awk '{print $1}')" != "$INITRDSHA256" ] && { retval=2; msgalert "initrd-friend checksum ERROR!"; return $retval; }
        msgnormal "Update successful: $FRIENDVERSION"
        return 1  # 업데이트 성공
      else
        retval=2
        msgalert "Could not find friend files!"
        return $retval
      fi
    fi
  else
    retval=3
    msgalert "No chksum file downloaded"
    return $retval
  fi
}

function synctime() {

    if [ "$FRKRNL" = "NO" ]; then
        #Get Timezone
        tz=$(curl -s ipinfo.io | grep timezone | awk '{print $2}' | sed 's/,//')
        if [ $(echo $tz | grep Seoul | wc -l ) -gt 0 ]; then
            ntpserver="asia.pool.ntp.org"
        else
            ntpserver="pool.ntp.org"
        fi
    
        if [ "$(which ntpclient)_" == "_" ]; then
            tce-load -iw ntpclient 2>&1 >/dev/null
        fi    
        export TZ="${timezone}"
        echo "Synchronizing dateTime with ntp server $ntpserver ......"
        sudo ntpclient -s -h ${ntpserver} 2>&1 >/dev/null
    else
        GOOGLETIME=$(curl -k -v -s https://google.com/ 2>&1 | grep Date | sed -e 's/< Date: //')
        sudo date -u -s "$(date -d "$GOOGLETIME" "+%Y-%m-%d %H:%M:%S")"
    fi
    echo
    echo "DateTime synchronization complete!!!"

}

function matchpciidmodule() {

    MODULE_ALIAS_FILE="modules.alias.4.json"

    vendor="$(echo $1 | sed 's/[a-z]/\U&/g')"
    device="$(echo $2 | sed 's/[a-z]/\U&/g')"

    pciid="${vendor}d0000${device}"

    #jq -e -r ".modules[] | select(.alias | test(\"(?i)${1}\")?) |   .name " modules.alias.json
    # Correction to work with tinycore jq
    matchedmodule=$(jq -e -r ".modules[] | select(.alias | contains(\"${pciid}\")?) | .name " $MODULE_ALIAS_FILE)

    # Call listextensions for extention matching

    echo "$matchedmodule"

    #listextension $matchedmodule

}

function getmodaliasfile() {

    echo "{"
    echo "\"modules\" : ["

    grep -ie pci -ie usb /lib/modules/$(uname -r)/modules.alias | while read line; do

        read alias pciid module <<<"$line"
        echo "{"
        echo "\"name\" :  \"${module}\"",
        echo "\"alias\" :  \"${pciid}\""
        echo "}",
        #       echo "},"

    done | sed '$ s/,//'

    echo "]"
    echo "}"

}

function listmodules() {

    local alias_url alias_gz alias_tmp

    if [ ! -s "$MODULE_ALIAS_FILE" ]; then
        case "$MODULE_ALIAS_FILE" in
            modules.alias.3.json) alias_url="$modalias3" ;;
            modules.alias.4.json) alias_url="$modalias4" ;;
            *)
                echo "Warning: unsupported module alias index '$MODULE_ALIAS_FILE'; PCI module suggestions skipped."
                return 0
                ;;
        esac

        alias_gz="${MODULE_ALIAS_FILE}.gz.$$"
        alias_tmp="${MODULE_ALIAS_FILE}.tmp.$$"
        echo "Module alias index $MODULE_ALIAS_FILE is missing; downloading the matching index..."
        if curl -kfsSL "$alias_url" -o "$alias_gz" \
            && gzip -dc "$alias_gz" > "$alias_tmp" \
            && jq -e '.modules | type == "array"' "$alias_tmp" >/dev/null 2>&1; then
            mv "$alias_tmp" "$MODULE_ALIAS_FILE"
            rm -f "$alias_gz"
        else
            rm -f "$alias_gz" "$alias_tmp"
        fi
    fi

    if [ ! -s "$MODULE_ALIAS_FILE" ]; then
        echo "Warning: $MODULE_ALIAS_FILE is unavailable; skipping optional PCI module suggestions. DDSML uses its separately packaged alias indexes."
        return 0
    fi

    echo -n "Testing $MODULE_ALIAS_FILE -> "
    if jq -e '.modules | type == "array"' "$MODULE_ALIAS_FILE" >/dev/null 2>&1; then
        echo "File OK"
        echo "------------------------------------------------------------------------------------------------"
        echo -e "It looks that you will need the following modules : \n\n"

        if [ "$WITHFRIEND" = "YES" ]; then
            echo "Block listpci for using all-modules. 2022.11.09"
        else    
            listpci
        fi

        echo "------------------------------------------------------------------------------------------------"
    else
        echo "Warning: $MODULE_ALIAS_FILE is invalid; skipping optional PCI module suggestions. DDSML uses its separately packaged alias indexes."
    fi

}

function ext_manager() {

    local _SCRIPTNAME="${0}"
    local _ACTION="${1}"
    local _PLATFORM_VERSION="${2}"
    shift 2
    local _REDPILL_LOAD_SRC="/home/tc/redpill-load"
    export MRP_SRC_NAME="${_SCRIPTNAME} ${_ACTION} ${_PLATFORM_VERSION}"
    ${_REDPILL_LOAD_SRC}/ext-manager.sh $@
    exit $?

}

function getredpillko() {

    DSMVER=$(echo "$TARGET_VERSION" | cut -d. -f1,2)
    echo "KERNEL VERSION of getredpillko() is ${KVER}, DSMVER is ${DSMVER}"
    v=""

    REPO="PeterSuh-Q3/redpill-lkm"
    TAG=""
    MODULES_TAG="unknown"
    if [ "${offline}" = "NO" ]; then
        echo "Downloading ${ORIGIN_PLATFORM} ${KVER}+ redpill.ko ..."

        # TAG 해석: test_mode 시 pre-release 우선 조회
        if [ -f /tmp/test_mode ]; then
            cecho g "###############################  This is Test Mode  ############################"
            [ "${DSMVER}" = "7.3" ] && redpillmake="dev"
            LKM_PRERELEASE_TAG=$(curl --connect-timeout 10 -sk "https://api.github.com/repos/$REPO/releases" | \
              jq -r '.[] | select(.prerelease == true) | .tag_name' | head -n 1)
            if [ -n "$LKM_PRERELEASE_TAG" ]; then
                echo "Pre-release tag found: $LKM_PRERELEASE_TAG"
                TAG="$LKM_PRERELEASE_TAG"
            fi
        fi

        # TAG 미확정 시 GitHub API로 latest 조회 (안정적)
        if [ -z "${TAG}" ]; then
            TAG=$(curl --connect-timeout 10 -skL \
              "https://api.github.com/repos/${REPO}/releases/latest" \
              | jq -r '.tag_name')
        fi

        # API 실패 시 redirect URL 방식으로 fallback
        if [ -z "${TAG}" ] || [ "${TAG}" = "null" ]; then
            echo "API tag resolution failed, trying redirect fallback..."
            LATESTURL=$(curl --connect-timeout 10 -skL -w '%{url_effective}' -o /dev/null \
              "https://github.com/${REPO}/releases/latest")
            TAG="${LATESTURL##*/}"
        fi

        # TAG 최종 검증
        if [ -z "${TAG}" ] || [ "${TAG}" = "null" ] || [ "${TAG}" = "latest" ]; then
            echo "[ERROR] Failed to resolve latest release tag for ${REPO}" >&2
            return 1
        fi

        echo "TAG is ${TAG}"
        updateuserconfigfield "general" "redpillmake" "${redpillmake}-${TAG}"

        # tcrp-modules 의 실제 다운로드(all-modules/custom-modules/aeudev
        # rpext-index.json 등)는 release asset 이 아니라 main 브랜치 raw
        # 콘텐츠에서 이뤄지므로, 엄밀히는 "최신 릴리즈 태그"가 이 빌드가
        # 실제로 받은 내용과 다를 수 있다(main 이 태그 이후 앞서갈 때).
        # 그래도 화면/System Info 표기는 "26.8.15" 같은 짧은 태그명으로
        # 보여주는 게 목적이므로, 커밋 SHA 비교 없이 최신 릴리즈 태그명을
        # 그대로 기록한다.
        #
        # tcrp-modules 의 releases/latest 응답은 (에셋 목록이 많아)
        # ~380KB 로, redpill-lkm 쪽과 달리 셸 변수에 담아 파이프로
        # 넘기면 "jq/sudo: Argument list too long" 로 죽는 게 실기에서
        # 재현됨(같은 세션의 뒤이은 무관한 sudo 호출까지 함께 실패하는
        # 것으로 보아 인자 목록이 아니라 환경/스택 한도 문제로 추정).
        # 변수+파이프 대신 임시 파일에 받아 jq 가 파일을 직접 읽게 해서
        # 이 한도 자체를 우회한다.
        _modules_json_file="/tmp/.mshell_tcrp_modules_latest.json"
        curl --connect-timeout 10 -skL \
          "https://api.github.com/repos/PeterSuh-Q3/tcrp-modules/releases/latest" \
          -o "${_modules_json_file}" 2>/dev/null
        MODULES_TAG=$(jq -r '.tag_name // empty' "${_modules_json_file}" 2>/dev/null)
        rm -f "${_modules_json_file}"
        [ -z "${MODULES_TAG}" ] && MODULES_TAG="unknown"
        echo "tcrp-modules TAG is ${MODULES_TAG}"

        # 다운로드: --retry 3, connect-timeout 15s, max-time 120s, HTTP 오류 검증
        local ZIP_PATH="/mnt/${tcrppart}/rp-lkms${v}.zip"
        local DOWNLOAD_URL="https://github.com/${REPO}/releases/download/${TAG}/rp-lkms.zip"
        echo "Downloading: ${DOWNLOAD_URL}"

        #RR_VER="26.3.1"
        #STATUS=`sudo curl --connect-timeout 5 -skL -w "%{http_code}" "https://github.com/PeterSuh-Q3/redpill-lkm${v}/releases/download/${TAG}/rp-lkms-${RR_VER}.zip" -o "/mnt/${tcrppart}/rp-lkms${v}.zip"`
        STATUS=$(sudo curl \
            --connect-timeout 15 \
            --max-time 120 \
            --retry 3 \
            --retry-delay 5 \
            --retry-connrefused \
            -skL -w "%{http_code}" \
            "${DOWNLOAD_URL}" \
            -o "${ZIP_PATH}")

        # HTTP 상태코드 검증
        if [ "${STATUS}" != "200" ]; then
            echo "[ERROR] rp-lkms.zip 다운로드 실패 (HTTP ${STATUS})" >&2
            echo "[ERROR] URL: ${DOWNLOAD_URL}" >&2
            sudo rm -f "${ZIP_PATH}"
            return 1
        fi

        # 파일 크기 검증 (손상된 파일 방어)
        local ZIPSIZE
        ZIPSIZE=$(stat -c%s "${ZIP_PATH}" 2>/dev/null || echo 0)
        if [ "${ZIPSIZE}" -lt 10240 ]; then
            echo "[ERROR] rp-lkms.zip 크기 이상 (${ZIPSIZE} bytes) - 손상된 파일" >&2
            sudo rm -f "${ZIP_PATH}"
            return 1
        fi

        echo "Download OK: ${ZIPSIZE} bytes (HTTP ${STATUS})"
    else
        echo "Unzipping ${ORIGIN_PLATFORM} ${KVER}+ redpill.ko ..."
    fi

    sudo rm -f /home/tc/custom-module/*.gz
    sudo rm -f /home/tc/custom-module/*.ko

    # 오류 발생 즉시 중단 + 파이프 오류도 감지
    set -euo pipefail
    
    # 오류 발생 위치 출력 함수
    die() {
        echo "[ERROR] $1" >&2
        echo "[ERROR] Line ${BASH_LINENO[0]} 에서 중단됨" >&2
        exit 1
    }

    rp_file="rp-${ORIGIN_PLATFORM}-${DSMVER}-${KVER}-${redpillmake}.ko"
    rp_gz_file="${rp_file}.gz"
    echo "${rp_gz_file}"
    # 1. ko.gz 파일 추출
    sudo unzip /mnt/${tcrppart}/rp-lkms${v}.zip \
        "${rp_gz_file}" \
        -d /tmp >/dev/null 2>&1 \
        || die "unzip 실패: rp-lkms${v}.zip 에서 ko.gz 추출 오류"
    
    # 2. gunzip 압축 해제
    sudo gunzip -f "/tmp/${rp_gz_file}" >/dev/null 2>&1 \
        || die "gunzip 실패: ko.gz 압축 해제 오류"
    
    # 3. redpill.ko 복사
    sudo cp -vf "/tmp/${rp_file}" \
        /home/tc/custom-module/redpill.ko \
        || die "cp 실패: redpill.ko 복사 오류"
    
    # 4. TAG가 없으면 VERSION 파일에서 추출
    if [ -z "${TAG:-}" ]; then
        rm -f /tmp/VERSION
        unzip /mnt/${tcrppart}/rp-lkms${v}.zip VERSION -d /tmp >/dev/null 2>&1 \
            || die "unzip 실패: VERSION 파일 추출 오류"
    
        [ -f /tmp/VERSION ] || die "VERSION 파일이 존재하지 않음"
    
        TAG=$(cat /tmp/VERSION)
        [ -n "${TAG}" ] || die "VERSION 파일이 비어 있음"
    
        echo "TAG of VERSION is ${TAG}"
    fi
    
    # 5. 커널 버전에 따라 모듈 이름 결정
    KVER_MAJOR="$(echo "${KVER:-3}" | cut -d'.' -f1)"
    if [ "${KVER_MAJOR}" -eq 3 ]; then
        REDPILL_MOD_NAME="redpill-linux-v${KVER}.ko"
    else
        REDPILL_MOD_NAME="redpill-linux-v${KVER}+.ko"
    fi
    
    # 6. 최종 위치로 복사
    sudo cp -vf /home/tc/custom-module/redpill.ko \
        /home/tc/redpill-load/ext/rp-lkm/${REDPILL_MOD_NAME} \
        || die "cp 실패: ${REDPILL_MOD_NAME} 복사 오류"
    
    # 7. 디버그 심볼 제거
    sudo strip --strip-debug \
        /home/tc/redpill-load/ext/rp-lkm/${REDPILL_MOD_NAME} \
        || die "strip 실패: ${REDPILL_MOD_NAME}"

    set +euo pipefail    

}

function changeautoupdate {
    if [ -z "$1" ]; then
      echo -en "\r$(msgalert "There is no on or off parameter.!!!")\n"
      exit 99
    elif [ "$1" != "on" ] && [ "$1" != "off" ]; then
      echo -en "\r$(msgalert "There is no on or off parameter.!!!")\n"
      exit 99
    fi

    getloaderdisk
    tcrppart="${loaderdisk}3"

    echo -n "friendautoupd on User config file needs update, updating -> "
    if [ "$1" = "on" ]; then
        writeConfigKey "general" "friendautoupd" "true"
    else
        writeConfigKey "general" "friendautoupd" "false"
    fi
    sudo dd if="$userconfigfile" of="/mnt/${tcrppart}/user_config.json" conv=fsync status=none && echo "Done" || echo "Failed"
    
    cat $userconfigfile | grep friendautoupd
}

function upgrademan() {
    if [ -z "$1" ]; then
      echo -en "\r$(msgalert "There is no TCRP Friend version.!!!")\n"
      exit 99
    fi

    getloaderdisk
    tcrppart="${loaderdisk}3"

    [ ! -d /home/tc/friend ] && mkdir /home/tc/friend/ && cd /home/tc/friend
    
    friendautoupd="$(jq -r -e '.general.friendautoupd' $userconfigfile)"
    if [ "${friendautoupd}" = "false" ]; then
        echo -en "\r$(msgwarning "TCRP Friend auto update disabled")\n"
    else
        echo -en "\r$(msgwarning "TCRP Friend auto update enabled")\n"	
    fi
    FRIENDVERSION="$1"
    msgwarning "Found target version, bringing over new friend version : $FRIENDVERSION \n"
    echo -n "Checking for version $FRIENDVERSION friend -> "
    URL=$(curl --connect-timeout 15 -s --insecure -L https://api.github.com/repos/PeterSuh-Q3/tcrpfriend/releases/tags/"${FRIENDVERSION}" | jq -r -e .assets[].browser_download_url | grep chksum)
    if [ $? -ne 0 ]; then
        msgalert "Error downloading version of $FRIENDVERSION friend...\n"
        exit 99
    fi

    # download file chksum
    [ -n "$URL" ] && curl -s --insecure -L $URL -O
    if [ $? -ne 0 ]; then
        msgalert "Error downloading version of $FRIENDVERSION friend...\n"
        exit 99
    fi
    URLS=$(curl --insecure -s https://api.github.com/repos/PeterSuh-Q3/tcrpfriend/releases/tags/"${FRIENDVERSION}" | jq -r ".assets[].browser_download_url")
    for file in $URLS; do curl --insecure --location --progress-bar "$file" -O; done
    FRIENDVERSION="$(grep VERSION chksum | awk -F= '{print $2}')"
    BZIMAGESHA256="$(grep bzImage-friend chksum | awk '{print $1}')"
    INITRDSHA256="$(grep initrd-friend chksum | awk '{print $1}')"
    [ "$(sha256sum bzImage-friend | awk '{print $1}')" = "$BZIMAGESHA256" ] && [ "$(sha256sum initrd-friend | awk '{print $1}')" = "$INITRDSHA256" ] && sudo cp -f bzImage-friend /mnt/${tcrppart}/ && msgnormal "bzImage OK! \n"
    [ "$(sha256sum bzImage-friend | awk '{print $1}')" = "$BZIMAGESHA256" ] && [ "$(sha256sum initrd-friend | awk '{print $1}')" = "$INITRDSHA256" ] && sudo cp -f initrd-friend /mnt/${tcrppart}/ && msgnormal "initrd-friend OK! \n"
    echo -e "$(msgnormal "TCRP FRIEND HAS BEEN UPDATED!!!")"
    changeautoupdate "off"

    if [ -f /home/tc/friend/initrd-friend ] && [ -f /home/tc/friend/bzImage-friend ]; then
        sudo dd if=/home/tc/friend/initrd-friend of=/mnt/${tcrppart}/initrd-friend conv=fsync status=progress
        sudo dd if=/home/tc/friend/bzImage-friend of=/mnt/${tcrppart}/bzImage-friend conv=fsync status=progress
        sudo rm -rf /home/tc/friend
    fi

}

function returnto() {
    echo "${1}"
    read answer
    cd ~
}

function spacechk() {
  # Discover file size
  SPACEUSED=$(df --block-size=1 | awk '/'${1}'/{print $3}') # Check disk space used
  SPACELEFT=$(df --block-size=1 | awk '/'${2}'/{print $4}') # Check disk space left

  SPACEUSED_FORMATTED=$(printf "%'d" "${SPACEUSED}")
  SPACELEFT_FORMATTED=$(printf "%'d" "${SPACELEFT}")
  SPACEUSED_MB=$(awk "BEGIN {printf \"%.1f\", ${SPACEUSED} / 1024 / 1024}")
  SPACELEFT_MB=$(awk "BEGIN {printf \"%.1f\", ${SPACELEFT} / 1024 / 1024}")      

  msgwarning "SOURCE SPACE USED = ${SPACEUSED_FORMATTED} bytes (${SPACEUSED_MB} MB)"
  msgwarning "TARGET SPACE LEFT = ${SPACELEFT_FORMATTED} bytes (${SPACELEFT_MB} MB)"
}

function get_partition() {
    local disk=$1
    local num=$2
    if [[ "$disk" =~ ^/dev/nv ]]; then
        echo "${disk}p${num}"
    else
        echo "${disk}${num}"
    fi
}

function tcrpfriendentry_hdd() {
    
    cat <<EOF
menuentry 'Tiny Core Friend ${MODEL} ${BUILD} Update 0 ${DMPM}' {
        savedefault
        search --set=root --fs-uuid "1234-5678" --hint hd0,msdos${1}
        echo Loading Linux...
        linux /bzImage-friend loglevel=3 waitusb=5 vga=791 net.ifnames=0 biosdevname=0 console=ttyS0,115200n8
        echo Loading initramfs...
        initrd /initrd-friend
        echo Booting TinyCore Friend
}
EOF

}

function xtcrpconfigureentry_hdd() {
    cat <<EOF
menuentry 'xTCRP Configure Boot Loader (Loader Build)' {
        savedefault
        search --set=root --fs-uuid "1234-5678" --hint hd0,msdos${1}
        echo Loading Linux...
        linux /bzImage-friend loglevel=3 waitusb=5 vga=791 net.ifnames=0 biosdevname=0 console=ttyS0,115200n8 IWANTTOCONFIGURE
        echo Loading initramfs to configure loader...
        initrd /initrd-friend
        echo Loding xTCRP RAMDISK to configure loader...
}
EOF
}

function wr_part1() {

    fediskpart="$(get_partition "${edisk}" ${1})"
    mdiskpart=$(echo "${fediskpart}" | sed 's/dev/mnt/')
    
    [ ! -d "${mdiskpart}" ] && sudo mkdir "${mdiskpart}"
    while true; do
        sleep 1
        echo "Mounting ${fediskpart} ..."
        sudo mount "${fediskpart}" "${mdiskpart}"
        if [ $? -ne 0 ]; then
            echo -e "Failed to mount the 4th partition ${fediskpart}. Stop processing!!!\n"
            remove_loader
            return 1
        fi
        [ $( mount | grep "${fediskpart}" | wc -l ) -gt 0 ] && break
    done
    sudo rm -rf "${mdiskpart}"/*

    diskid=$(echo "${fediskpart}" | sed 's#/dev/##')
    spacechk "${loaderdisk}1" "${diskid}"
    FILESIZE1=$(ls -l /mnt/${loaderdisk}3/bzImage-friend | awk '{print$5}')
    FILESIZE2=$(ls -l /mnt/${loaderdisk}3/initrd-friend | awk '{print$5}')
    
    a_num=$(echo $FILESIZE1 | bc)
    b_num=$(echo $FILESIZE2 | bc)
    c_num=$(echo $SPACEUSED | bc)
    t_num=$(($a_num + $b_num + $c_num))

    # 2026-08-21: wr_part3()의 "Files to copy onto..." 항목별 표기와 동일한
    # 스타일로, FRIEND 커널 두 파일의 크기도 여기서 보여준다.
    msgwarning "Files to copy onto ${fediskpart}:"
    msgwarning "  bzImage-friend = $(printf "%'d" "${a_num}") bytes ($(awk "BEGIN {printf \"%.1f\", ${a_num} / 1024 / 1024}") MB)"
    msgwarning "  initrd-friend  = $(printf "%'d" "${b_num}") bytes ($(awk "BEGIN {printf \"%.1f\", ${b_num} / 1024 / 1024}") MB)"

    TOTALUSED=$(echo $t_num)
    TOTALUSED_FORMATTED=$(printf "%'d" "${TOTALUSED}")
    TOTALUSED_MB=$(awk "BEGIN {printf \"%.1f\", ${TOTALUSED} / 1024 / 1024}")
    msgwarning "TARGET TOTAL USED = ${TOTALUSED_FORMATTED} bytes (${TOTALUSED_MB} MB)"

    ZIMAGESIZE=""
    if [ 0${TOTALUSED} -ge 0${SPACELEFT} ]; then
        ZIMAGESIZE=$(ls -l /mnt/${loaderdisk}1/zImage | awk '{print$5}')
        z_num=$(echo $ZIMAGESIZE | bc)
        t_num=$(($t_num - $z_num))

        TOTALUSED=$(echo $t_num)
        TOTALUSED_FORMATTED=$(printf "%'d" "${TOTALUSED}")
        TOTALUSED_MB=$((TOTALUSED / 1024 / 1024))
        echo "FIXED TOTALUSED = ${TOTALUSED_FORMATTED} bytes (${TOTALUSED_MB} MB)"

        if [ 0${TOTALUSED} -ge 0${SPACELEFT} ]; then
            mountpoint -q "${mdiskpart}" && sudo umount "${mdiskpart}"
            returnto "Source Partition is too big ${TOTALUSED}, Space left ${SPACELEFT} !!!. Stop processing!!! " 
            false
        fi   
    fi

    if [ -z ${ZIMAGESIZE} ]; then
        cd /mnt/${loaderdisk}1 && sudo find . | sudo cpio -pdm "${mdiskpart}" 2>/dev/null
    else
        cd /mnt/${loaderdisk}1 && sudo find . -not -name "zImage" | sudo cpio -pdm "${mdiskpart}" 2>/dev/null
    fi

    echo "Modifying grub.cfg for new loader boot..."
    sudo sed -i '61,$d' "${mdiskpart}"/boot/grub/grub.cfg
    tcrpfriendentry_hdd ${1} | sudo tee --append "${mdiskpart}"/boot/grub/grub.cfg
    # 2026-08-21: 데이터 디스크 주입 부팅에는 FRIEND 커널 진입점 하나면 충분하고,
    # "xTCRP Configure Boot Loader" 항목은 xtcrp.tgz(방금 제거한 다운로드/백업
    # 단계)를 전제로 한 로더 재설정 경로라 여기서는 의미가 없어 같이 뺀다.

    sudo cp -vf /mnt/${loaderdisk}3/bzImage-friend  "${mdiskpart}"
    sudo cp -vf /mnt/${loaderdisk}3/initrd-friend  "${mdiskpart}"

    sudo mkdir -p /usr/local/share/locale

    true
}

function wr_part2() {

    fediskpart="$(get_partition "${edisk}" ${1})"
    mdiskpart=$(echo "${fediskpart}" | sed 's/dev/mnt/')
    
    [ ! -d "${mdiskpart}" ] && sudo mkdir "${mdiskpart}"
    while true; do
        sleep 1
        echo "Mounting ${fediskpart} ..."
        sudo mount "${fediskpart}" "${mdiskpart}"
        if [ $? -ne 0 ]; then
            echo -e "Failed to mount the 6th partition ${fediskpart}. Stop processing!!!\n"
            remove_loader
            return 1
        fi
        [ $( mount | grep "${fediskpart}" | wc -l ) -gt 0 ] && break
    done
    sudo rm -rf "${mdiskpart}"/*

    diskid=$(echo "${fediskpart}" | sed 's#/dev/##')        
    spacechk "${loaderdisk}2" "${diskid}"

    TOTALUSED_FORMATTED=$(printf "%'d" "${SPACEUSED}")
    TOTALUSED_MB=$(awk "BEGIN {printf \"%.1f\", ${SPACEUSED} / 1024 / 1024}")
    msgwarning "TARGET TOTAL USED = ${TOTALUSED_FORMATTED} bytes (${TOTALUSED_MB} MB)"

    if [ 0${SPACEUSED} -ge 0${SPACELEFT} ]; then
        mountpoint -q "${mdiskpart}" && sudo umount "${mdiskpart}"
        returnto "Source Partition is too big ${SPACEUSED}, Space left ${SPACELEFT} !!!. Stop processing!!! " 
        false
    fi   
  
    cd /mnt/${loaderdisk}2 && sudo find . | sudo cpio -pdm "${mdiskpart}" 2>/dev/null
    true
}

function wr_part3() {

    fediskpart="$(get_partition "${edisk}" ${1})"
    mdiskpart=$(echo "${fediskpart}" | sed 's/dev/mnt/')
    
    [ ! -d "${mdiskpart}" ] && sudo mkdir "${mdiskpart}"
    while true; do
        sleep 1
        echo "Mounting ${fediskpart} ..."
        sudo mount "${fediskpart}" "${mdiskpart}"
        if [ $? -ne 0 ]; then
            echo -e "Failed to mount the 7th partition ${fediskpart}. Stop processing!!!\n"
            remove_loader
            return 1
        fi
        [ $( mount | grep "${fediskpart}" | wc -l ) -gt 0 ] && break
    done
    sudo rm -rf "${mdiskpart}"/*

    diskid=$(echo "${fediskpart}" | sed 's#/dev/##')

    # 2026-08-20: spacechk()가 찍던 "SOURCE SPACE USED"는 로더 파티션3
    # 전체 디스크 사용량(캐시/pat 파일 등 포함)이라, 실제로 이 파티션에
    # 복사되는 zImage-dsm+initrd-dsm 크기와는 무관한데도 마치 전송량인 것처럼
    # 보여서 혼란을 줬다(실기에서 "1.17GB 필요"로 오인한 사례). 목적지 여유
    # 공간만 직접 계산하고, 실제 복사 대상 파일은 항목별로 보여준다.
    SPACELEFT=$(df --block-size=1 | awk '/'${diskid}'/{print $4}')
    SPACELEFT_FORMATTED=$(printf "%'d" "${SPACELEFT}")
    SPACELEFT_MB=$(awk "BEGIN {printf \"%.1f\", ${SPACELEFT} / 1024 / 1024}")
    msgwarning "TARGET SPACE LEFT = ${SPACELEFT_FORMATTED} bytes (${SPACELEFT_MB} MB)"

    FILESIZE1=$(ls -l /mnt/${loaderdisk}3/zImage-dsm | awk '{print$5}')
    FILESIZE2=$(ls -l /mnt/${loaderdisk}3/initrd-dsm | awk '{print$5}')

    a_num=$(echo $FILESIZE1 | bc)
    b_num=$(echo $FILESIZE2 | bc)
    t_num=$(($a_num + $b_num + 2000 ))
    TOTALUSED=$(echo $t_num)

    msgwarning "Files to copy onto ${fediskpart}:"
    msgwarning "  zImage-dsm = $(printf "%'d" "${a_num}") bytes ($(awk "BEGIN {printf \"%.1f\", ${a_num} / 1024 / 1024}") MB)"
    msgwarning "  initrd-dsm = $(printf "%'d" "${b_num}") bytes ($(awk "BEGIN {printf \"%.1f\", ${b_num} / 1024 / 1024}") MB)"

    TOTALUSED_FORMATTED=$(printf "%'d" "${TOTALUSED}")
    TOTALUSED_MB=$(awk "BEGIN {printf \"%.1f\", ${TOTALUSED} / 1024 / 1024}")
    msgwarning "TARGET TOTAL USED = ${TOTALUSED_FORMATTED} bytes (${TOTALUSED_MB} MB)"

    if [ 0${TOTALUSED} -ge 0${SPACELEFT} ]; then
        mountpoint -q "${mdiskpart}" && sudo umount "${mdiskpart}"
        returnto "Source Partition is too big ${TOTALUSED}, Space left ${SPACELEFT} !!!. Stop processing!!! " 
        remove_loader
        return 1
    fi   

    cd /mnt/${loaderdisk}3 && find . -name "*dsm*" -o -name "user_config.json" | sudo cpio -pdm "${mdiskpart}" 2>/dev/null

    # 2026-08-21: xtcrp.tgz(약 264MB) 다운로드+백업(backupxtcrp) 단계를 제거했다.
    # 이 파티션(7번)은 애초에 79~83MB 안팎의 여유공간만 있어 xtcrp.tgz가 들어갈
    # 수조차 없고(공간 부족 시 조용히 skip되긴 하지만), 설령 이전에 남은
    # /dev/shm/xtcrp.tar 잔재가 있으면 backupxtcrp() 내부의 `gunzip`(-f 없이
    # 호출)이 "File exists"로 실패해 "Failed to decompress ... Restoring
    # backup."로 죽는 문제도 실기에서 확인됨. 이 주입 기능 자체가 xtcrp.tgz를
    # 필요로 하지 않으므로 아예 시도하지 않는다.
    true
}

function prepare_grub() {

    tce-load -i grub2-multi 
    if [ $? -eq 0 ]; then
        echo "Install grub2-multi OK !!!"
    else
        tce-load -iw grub2-multi
        [ $? -ne 0 ] && returnto "Install grub2-multi failed. Stop processing!!! " && false
    fi
    #sudo echo "grub2-multi.tcz" >> /mnt/${tcrppart}/cde/onboot.lst

    true
}

function prepare_img() {

    echo "Downloading tempelete disk image to ${imgpath}..."
    imgpath="/dev/shm/boot-image-to-hdd.img"  
    if [ -f ${imgpath} ]; then
        echo "Image file ${imgpath} Already Exist..."
     else
        sudo curl -kL# https://github.com/PeterSuh-Q3/rp-ext/releases/download/temp/boot-image-to-hdd.img.gz -o "${imgpath}.gz"
        [ $? -ne 0 ] && returnto "Download failed. Stop processing!!! ${imgpath}" && false
        echo "Unpacking image ${imgpath}..."
        sudo gunzip -f "${imgpath}.gz"
    fi

     if [ -z "$(losetup | grep -i ${imgpath})" ]; then
        if [ ! -n "$(losetup -j ${imgpath} | awk '{print $1}' | sed -e 's/://')" ]; then
            echo -n "Setting up ${imgpath} loop -> "
            sudo losetup -fP ${imgpath}
            [ $? -ne 0 ] && returnto "Mount loop device for ${imgpath} failed. Stop processing!!! " && false
        else
            echo -n "Loop device exists..."
        fi
    fi
    loopdev=$(losetup -j ${imgpath} | awk '{print $1}' | sed -e 's/://')
    echo "$loopdev"
 
    true
}

function get_disk_type_cnt() {

    RAID_CNT="$(sudo $FDISK -l | grep -e "Linux RAID" -e "fd Linux raid" | grep ${1} | wc -l )"
    DOS_CNT="$(sudo $FDISK -l | grep -e "83 Linux" -e "Linux filesystem" | grep ${1} | wc -l )"
    W95_CNT="$(sudo $FDISK -l | grep "95 Ext" | grep ${1} | wc -l )" 
    EXT_CNT="$(sudo $FDISK -l | grep "Extended" | grep ${1} | wc -l )"
    BIOS_CNT="$(sudo $FDISK -l | grep "BIOS" | grep ${1} | wc -l )"
    
    if [ "${2}" = "Y" ]; then
        echo "RAID_CNT=$RAID_CNT"
        echo "DOS_CNT=$DOS_CNT"
        echo "W95_CNT=$W95_CNT"
        echo "EXT_CNT=$EXT_CNT"
        echo "BIOS_CNT=$BIOS_CNT"
        echo "TB2T_CNT=$TB2T_CNT"
    fi
}

# SHR/RAID 데이터 디스크는 보통 mdadm 이 자동조립한 md 배열과 그 위의 LVM VG가
# 이미 활성 상태다. 이 상태에서 fdisk/gdisk 로 파티션을 새로 만들고
# blockdev --rereadpt 를 하면 커널이 "Resource busy"로 거부한다(실기에서
# 재현). 한 번만 정지시켜도 안심할 수 없다 - 파티션 테이블 변경 자체가
# udev change 이벤트를 유발해 mdadm 이 rereadpt 시도 직전에 다시 자동조립을
# 걸어버리는 레이스도 실기에서 확인됐다. 그래서 rereadpt 직전마다 매번
# 다시 정지시키고, 실패하면 짧게 대기 후 재시도한다. 데이터 자체는 건드리지
# 않고 단순히 비활성화만 하므로(vgchange -an / mdadm --stop) 안전하게
# 재시도 가능하다.
function rereadPartitionTable() {
    local edisk="${1}"
    local _mdd _vg _try

    for _try in 1 2 3; do
        for _mdd in $(lsblk -ln -o NAME,TYPE "${edisk}" 2>/dev/null | awk '$2 ~ /^raid/{print $1}'); do
            for _vg in $(sudo pvs --noheadings -o vg_name "/dev/${_mdd}" 2>/dev/null); do
                echo "Deactivating LVM VG ${_vg} on /dev/${_mdd}..."
                sudo vgchange -an "${_vg}" >/dev/null 2>&1
            done
            echo "Stopping md array /dev/${_mdd} (built on ${edisk}) before rereading partition table..."
            sudo mdadm --stop "/dev/${_mdd}" >/dev/null 2>&1
        done
        sudo blockdev --rereadpt "${edisk}" && return 0
        sleep 2
    done
    return 1
}

function inject_loader() {

  # Keep cleanup variables defined even when disk classification rejects every
  # candidate; set -u must not terminate the menu while reporting the error.
  synop1=""
  synop2=""
  synop3=""

  if [ ! -f /mnt/${loaderdisk}3/bzImage-friend ] || [ ! -f /mnt/${loaderdisk}3/initrd-friend ] || [ ! -f /mnt/${loaderdisk}3/zImage-dsm ] || [ ! -f /mnt/${loaderdisk}3/initrd-dsm ] || [ ! -f /mnt/${loaderdisk}3/user_config.json ] || [ ! $(grep -i "Tiny Core Friend" /mnt/${loaderdisk}1/boot/grub/grub.cfg | wc -l) -eq 1 ]; then
    returnto "The loader has not been built yet. Start with the build.... Stop processing!!! " && return
  fi

  plat=$(cat /mnt/${loaderdisk}1/GRUB_VER | grep PLATFORM | cut -d "=" -f2 | tr '[:upper:]' '[:lower:]' | sed 's/"//g')
  # ORIGIN_PLATFORM은 getvarsmshell()(my() 빌드 흐름)에서만 설정되는 변수라,
  # my()를 거치지 않고 바로 호출되는 이 "부트로더 주입" 기능에서는 정의된 적이
  # 없어 set -u 하에서 "unbound variable"로 즉시 죽었다(실기에서 재현). 바로
  # 위에서 이미 빌드된 로더의 GRUB_VER에서 읽어온 plat을 검사해야 한다.
  if echo ${kver5platforms} | grep -qw ${plat}; then
      returnto "${plat} is not supported... Stop processing!!! "
      return
  fi

  #[ "$MACHINE" = "VIRTUAL" ] &&    returnto "Virtual system environment is not supported. Two or more BASIC type hard disks are required on bare metal. (SSD not possible)... Stop processing!!! " && return

  SHR=0
  SHR_EX=0
  GPT=0 
  GPT_EX=0 
  TB2T_CNT=0
  DETECTED_DISKS=()  # SHR 또는 SHR_EX 디스크를 저장할 배열
  FIRST_SHR=""      # 사용자가 선택한 첫 번째 SHR 디스크
  
  while read -r edisk; do
      get_disk_type_cnt "${edisk}" "N"
      
      if [ $RAID_CNT -eq 3 ]; then
          # GPT layouts may label the EFI/system partitions differently across
          # fdisk versions (for example 2 Linux filesystem entries plus one
          # EFI System entry).  Do not reject a valid GPT disk solely because
          # DOS_CNT/W95_CNT does not match the historical 3/0 layout.
          case "$DOS_CNT $W95_CNT" in
              "0 1")
                  echo "This is SHR Type Hard Disk. $edisk"
                  ((SHR++))
                  DETECTED_DISKS+=("$edisk")  # 배열에 추가
                  ;;
              "3 1")
                  echo "This is SHR Type Hard Disk and Has synoboot1, synoboot2 and synoboot3 Boot Partition $edisk"
                  ((SHR_EX++))
                  DETECTED_DISKS+=("$edisk")  # 배열에 추가
                  FIRST_SHR="$edisk"
                  ;;
              *\ 0)
                  EXPECTED_START_1=8192
                  EXPECTED_START_2=16785408
  
                  EXPECTED_START_11=2048
                  EXPECTED_START_22=4982528
  
                  partition_table=$(sudo fdisk -l "$edisk" | grep -E 'dos|gpt' | awk '{print $NF}')
                  
                  IS_GPT="OFF"
                  if [[ "$partition_table" == "gpt" ]]; then
                      IS_GPT="ON"
                  fi
  
                  partitions=$(sudo fdisk -l "$edisk" | grep "^$edisk[0-9]")
          
                  start_1=$(echo "$partitions" | grep "${edisk}1" | awk '{print $2}')
                  start_2=$(echo "$partitions" | grep "${edisk}2" | awk '{print $2}')
          
                  if { [ "$start_1" == "$EXPECTED_START_1" ] && [ "$start_2" == "$EXPECTED_START_2" ] && [ "$IS_GPT" == "ON" ]; } || \
                     { [ "$start_1" == "$EXPECTED_START_11" ] && [ "$start_2" == "$EXPECTED_START_22" ] && [ "$IS_GPT" == "ON" ]; }; then
                      echo -e "Detected GPT Type Hard Disk (larger than 2TB). $edisk \n"
                      if [ $BIOS_CNT -eq 1 ]; then 
                          ((GPT_EX++))
                          DETECTED_DISKS+=("$edisk")  # 배열에 추가
                          FIRST_SHR="$edisk"
                      else
                          ((GPT++))
                          DETECTED_DISKS+=("$edisk")  # 배열에 추가
                      fi
                      ((W95_CNT++))
                      TB2T_CNT=$((GPT + GPT_EX))
                  fi
                  ;;
              *)
                  echo "Unknown disk type for $edisk"
                  ;;                  
          esac
      fi
  done < <(sudo $FDISK -l | grep -e "Disk /dev/sd" -e "Disk /dev/nv" | awk '{print $2}' | sed 's/://' | sort -k1.6 -r)
  echo -e "GPT = $GPT, GPT_EX=$GPT_EX, MBR SHR = $SHR, MBR SHR_EX = $SHR_EX \n"

  SHR=$((SHR + GPT))
  SHR_EX=$((SHR_EX + GPT_EX))
  # 사용자 메뉴 제공 및 선택 처리
  # 2026-08-19: 텍스트 read -p 프롬프트를 dialog --menu 로 전환. 이 위의
  # 진단 echo(감지된 디스크 타입/파티션 시작섹터 등)는 진행 로그라 그대로
  # 두고, "선택"이라는 의사결정 지점만 다이얼로그로 바꾼다 - 전체를
  # 다이얼로그로 감싸면 이 함수에서 자주 나오는 에러 출력(fdisk/mount 등)이
  # 팝업 뒤로 숨어 원인 추적이 어려워질 위험이 커서 의도적으로 최소화함.
  if [ -z "$FIRST_SHR" ]; then
      if [ ${#DETECTED_DISKS[@]} -gt 0 ]; then
          echo "Detected SHR(MBR) or GPT disks:"
          : > "${TMP_PATH}/menu_injectdisk"
          for i in "${!DETECTED_DISKS[@]}"; do
              echo "$((i + 1)). ${DETECTED_DISKS[$i]}"
              echo "$((i + 1)) \"${DETECTED_DISKS[$i]}\"" >> "${TMP_PATH}/menu_injectdisk"
          done

          dialog --backtitle "$(backtitle)" --title "Select a disk" \
              --menu "Detected SHR(MBR) or GPT disks:" 0 0 $(dlgmenuheight ${#DETECTED_DISKS[@]}) \
              --file "${TMP_PATH}/menu_injectdisk" 2>"${TMP_PATH}/resp_injectdisk"

          if [ $? -eq 0 ]; then
              selection="$(cat "${TMP_PATH}/resp_injectdisk")"
              FIRST_SHR="${DETECTED_DISKS[$((selection - 1))]}"
              echo "You selected: $FIRST_SHR"
          else
              echo "No disk selected."
          fi
          rm -f "${TMP_PATH}/menu_injectdisk" "${TMP_PATH}/resp_injectdisk"
      else
          echo "No MBR SHR or GPT disks detected."
      fi
  fi

  # 예전 read -p 루프는 취소가 불가능해 FIRST_SHR이 항상 채워졌지만,
  # dialog --menu는 Cancel/Esc로 빈 값이 나올 수 있다 - 아래 SHR_EX/SHR
  # 카운트 체크는 FIRST_SHR 유무와 무관하게 통과해버리므로 여기서 명시적으로
  # 막아준다.
  if [ -z "$FIRST_SHR" ]; then
      returnto "No disk selected. Function Exit now!!! Press any key to continue..." && return
  fi

  [ -n "$FIRST_SHR" ] && echo -e "Selected Synodisk Bootloader Inject Disk: $FIRST_SHR \n"

  [ -n "$FIRST_SHR" ] && sudo $FDISK -l "${FIRST_SHR}"

  do_ex_first=""
  if [ $SHR_EX -eq 1 ]; then
    echo -e "There is at least one SHR type disk each with an injected bootloader...OK \n"
    do_ex_first="Y"
  elif [ $SHR -ge 1 ]; then
    echo -e "There is at least one disk of type SHR...OK \n"
    if [ -z "${do_ex_first}" ]; then
      do_ex_first="N"
    fi
  else
      echo
      returnto "There is not enough Type Disk. Function Exit now!!! Press any key to continue..." && return  
  fi

  echo -e "do_ex_first = ${do_ex_first} \n"

dialog --backtitle "$(backtitle)" --title "Inject Bootloader" \
    --yesno "(Warning) Do you want to port the bootloader to Syno disk?\n\nTarget disk: ${FIRST_SHR}" 0 0
if [ $? -eq 0 ]; then
    synomodel="$(jq -r -e '.general.model' $userconfigfile)"
    synoversion="$(jq -r -e '.general.version' $userconfigfile)"
    getvarsmshell "${synomodel}-${synoversion}" || return $?
    tce-load -i gdisk
    if [ $? -eq 0 ]; then
        echo "Install gdisk OK !!!"
    else
        tce-load -iw gdisk
        [ $? -ne 0 ] && returnto "Install gdisk failed. Stop processing!!! " && false
    fi
    tce-load -i bc
    if [ $? -eq 0 ]; then
        echo "Install bc OK !!!"
    else
        tce-load -iw bc
        [ $? -ne 0 ] && returnto "Install grub2-multi failed. Stop processing!!! " && return
    fi
    tce-load -i dosfstools
    if [ $? -eq 0 ]; then
        echo "Install dosfstools OK !!!"
    else
        tce-load -iw dosfstools
        [ $? -ne 0 ] && returnto "Install dosfstools failed. Stop processing!!! " && false
    fi

    if [ "${do_ex_first}" = "N" ]; then
        if [ $SHR -ge 1 ]; then
            echo -e "New bootloader injection (including /sbin/fdisk partition creation)...\n"

            BOOTMAKE=""
            SYNOP3MAKE=""

            # If there is a SHR disk, only process that disk.
            if [ -n "$FIRST_SHR" ]; then
                disk_list="$FIRST_SHR"
            else
                # descending sort from /dev/sd            
                disk_list=$(sudo $FDISK -l | grep -e "Disk /dev/sd" -e "Disk /dev/nv" | awk '{print $2}' | sed 's/://' | sort -k1.6 -r)
            fi
            
            for edisk in $disk_list; do
         
                model=$(lsblk -o PATH,MODEL | grep $edisk | head -1)
                get_disk_type_cnt "${edisk}" "Y"
                if [ $TB2T_CNT -ge 1 ]; then
                    W95_CNT=$TB2T_CNT
                fi
                
                if [ $RAID_CNT -eq 0 ] && [ $DOS_CNT -eq 3 ] && [ $W95_CNT -eq 0 ] && [ $EXT_CNT -eq 0 ]; then
                    echo "Skip this disk as it is a loader disk. $model"
                    continue
                elif [ -z "${BOOTMAKE}" ] && [ $RAID_CNT -eq 3 ] && { [ $DOS_CNT -eq 0 ] || [ $TB2T_CNT -ge 1 ]; }; then

                    prepare_grub
                    [ $? -ne 0 ] && return

                    if [ $W95_CNT -ge 1 ]; then
                        # SHR OR RAID can make primary partition
                        echo -e "Create primary partitions on disk. ${model} \n"
                        # get 1st partition's end sector
                        end_sector="$(sudo fdisk -l "${edisk}" | grep "$(get_partition "${edisk}" 1)" | awk '{print $3}')"

                        if [ "${end_sector}" = "4982527" ]; then
                        # Before DSM 7.0.1    
                            last_sector="9176832"
                        else
                        # After DSM 7.1.1
                            last_sector="20979712"
                        fi
                    
                        # +127M
                        echo -e "Create 4th partition on disks... $edisk\n"
                        if [ $TB2T_CNT -ge 1 ]; then
                            if [ -d /sys/firmware/efi ]; then
                                parttype="EF00"
                            else
                                parttype="8300"
                            fi
                            echo -e "n\n4\n$last_sector\n+127M\n$parttype\nw\ny\n" | sudo ${GDISK} "${edisk}" > /dev/null 2>&1
                        else
                            echo -e "n\np\n$last_sector\n+127M\nw\n" | sudo /sbin/fdisk -w always -W always "${edisk}" > /dev/null 2>&1
                        fi

                        # gdisk 명령의 성공 여부 확인
                        if [ $? -ne 0 ]; then
                            echo  -e "Failed to create the 4th partition on ${edisk}. Stop processing!!!\n"
                            remove_loader
                            return
                        fi
                        sleep 2
                        rereadPartitionTable "${edisk}"

                        if [ $? -ne 0 ]; then
                            echo -e "Failed to reread partition table on ${edisk}. Stop processing!!!\n"
                            remove_loader
                            return
                        fi
                        sleep 4         

                        # make 6th partition
                        last_sector="$(sudo fdisk -l "${edisk}" | grep "$(get_partition "${edisk}" 5)" | awk '{print $3}')"
                        # for RAID 1, RAID 5, RAID 6, BASIC ETC...
                        [ -z "${last_sector}" ] && last_sector="$(sudo fdisk -l "${edisk}" | grep "$(get_partition "${edisk}" 3)" | awk '{print $3}')"

                        if [ $TB2T_CNT -ge 1 ]; then
                            # +1 sectors
                            [ -n $last_sector ] && last_sector=$((${last_sector} + 1))
                        else
                            # 2026-08-20: 이전에는 플랫폼별로 +513/+65 섹터의 고정
                            # 오프셋을 뒀는데, 이 값들은 예전 fdisk 버전에서만 우연히
                            # 맞던 매직넘버였다. 최신 util-linux fdisk(2.42.1, 새 로지컬
                            # 파티션에 1MiB 정렬을 강제)에서는 +513으로 부족해 "Sector
                            # X is already allocated"로 거부되고, 스크립트가 예상 못 한
                            # 재입력 프롬프트가 뜨면서 이후 모든 파이프 입력(+13M, w)이
                            # 한 칸씩 밀려 fdisk 자신의 기본값(짜투리 공간 시작부의 작은
                            # 갭)으로 파티션이 엉뚱하게 생기는 문제가 실기에서 재현됨.
                            # 고정 오프셋 대신 1MiB(2048섹터) 경계로 올림한다. 실기에서
                            # 최소 허용 시작 섹터가 딱 다음 경계(+1칸)보다도 더 뒤였던
                            # 것을 확인했으므로(정확한 예약 크기는 알 수 없어 안전하게)
                            # 한 칸 더(+2칸) 여유를 둔다 - 짜투리 공간이 수십~수백MB라
                            # 1MiB 정도 더 쓰는 건 무시할 수준이다.
                            [ -n "${last_sector}" ] && last_sector=$(( (last_sector / 2048 + 2) * 2048 ))
                        fi

                        # +13M
                        echo -e "Create 6th partition on disks... $edisk\n"
                        if [ $TB2T_CNT -ge 1 ]; then
                            echo -e "n\n6\n$last_sector\n+13M\n8300\nw\ny\n" | sudo ${GDISK} "${edisk}" > /dev/null 2>&1
                        else
                            if [ ${ORIGIN_PLATFORM} = "geminilake" ] || [ ${ORIGIN_PLATFORM} = "v1000" ] || [ ${ORIGIN_PLATFORM} = "geminilakenk" ] || [ ${ORIGIN_PLATFORM} = "v1000nk" ] || [ ${ORIGIN_PLATFORM} = "r1000nk" ]; then
                                partsize="12800K"
                            else
                                partsize="13M"
                            fi
                            echo -e "n\n$last_sector\n+$partsize\nw\n" | sudo /sbin/fdisk -w always -W always "${edisk}" > /dev/null 2>&1
                        fi

                        # gdisk 명령의 성공 여부 확인 (6th partition)
                        if [ $? -ne 0 ]; then
                            echo -e "Failed to create the 6th partition on ${edisk}. Stop processing!!!\n"
                            remove_loader
                            return
                        fi
                        sleep 2
                        rereadPartitionTable "${edisk}"

                        if [ $? -ne 0 ]; then
                            echo -e "Failed to reread partition table on ${edisk}. Stop processing!!!\n"
                            remove_loader
                            return
                        fi
                        sleep 4

                        echo -e "Create 7th partition on disks... $edisk\n"
                        if [ $(/sbin/blkid | grep "8765-4321" | wc -l) -eq 0 ]; then
                            # make 7th partition
                            last_sector="$(sudo fdisk -l "${edisk}" | grep "$(get_partition "${edisk}" 6)" | awk '{print $3}')"

                            if [ $TB2T_CNT -ge 1 ]; then
                                # +1 sectors
                                [ -n "${last_sector}" ] && last_sector=$((${last_sector} + 1))
                            else
                                # 6th 파티션과 동일한 이유(고정 섹터 오프셋이 최신 fdisk의
                                # 1MiB 정렬 강제를 못 넘음) - 다음 1MiB 경계로 올림한다.
                                [ -n "${last_sector}" ] && last_sector=$(( (last_sector / 2048 + 2) * 2048 ))
                            fi

                            # about +79M ~ +83M (last all space)
                            if [ $TB2T_CNT -ge 1 ]; then
                                echo -e "n\n7\n\n\n8300\nw\ny\n" | sudo ${GDISK} "${edisk}" > /dev/null 2>&1
                            else
                                echo -e "n\n$last_sector\n\n\nw\n" | sudo /sbin/fdisk -w always -W always "${edisk}" > /dev/null 2>&1
                            fi

                            # gdisk 명령의 성공 여부 확인 (7th partition)
                            if [ $? -ne 0 ]; then
                                echo -e "Failed to create the 7th partition on ${edisk}. Stop processing!!!\n"
                                remove_loader
                                return
                            fi
                            sleep 2
                            rereadPartitionTable "${edisk}"

                            if [ $? -ne 0 ]; then
                                echo -e "Failed to reread partition table on ${edisk}. Stop processing!!!\n"
                                remove_loader
                                return
                            fi
                            sleep 4
                        else
                            echo -e "The synoboot3 was already made!!!\n"
                        fi

                        # Make BIOS Boot Parttion (EF02,GPT) or Activate (MBR)
                        if [ $TB2T_CNT -ge 1 ]; then
                            if [ -d /sys/firmware/efi ]; then
                                echo -e "UEFI does not require a Bios Boot Partition...\n"
                            else
                                if sudo gdisk -l "${edisk}" | grep -q 'EF02'; then
                                    echo -e "EF02 Partition is already exists!!!\n"
                                else
                                    echo -e "n\n\n\n+1M\nEF02\nw\ny" | sudo ${GDISK} "${edisk}" > /dev/null 2>&1
                                fi
                            fi    
                        else
                            echo -e "a\n4\nw" | sudo /sbin/fdisk -w always -W always "${edisk}" > /dev/null 2>&1
                        fi
                        sleep 2
                        rereadPartitionTable "${edisk}"
                        [ $? -ne 0 ] && returnto "Make BIOS Boot Parttion (GPT) or Activate (MBR) on ${edisk} failed. Stop processing!!! " && remove_loader && return
                        sleep 2

                        if [[ $TB2T_CNT -ge 1 ]] && [ -d /sys/firmware/efi ]; then
                            echo "Creating FAT32 filesystem on partition $(get_partition "${edisk}" 4)"
                            sudo mkfs.vfat -i 12345678 -F32 "$(get_partition "${edisk}" 4)" > /dev/null 2>&1
                        else
                            echo "Creating FAT16 filesystem on partition $(get_partition "${edisk}" 4)"
                            sudo mkfs.vfat -i 12345678 -F16 "$(get_partition "${edisk}" 4)" > /dev/null 2>&1
                        fi
                        if [ $? -ne 0 ]; then
                            echo -e "Failed to create filesystem on $(get_partition "${edisk}" 4). Stop processing!!!\n"
                            remove_loader
                            return
                        fi
                        synop1=$(get_partition "${edisk}" 4)
                        wr_part1 "4"
                        [ $? -ne 0 ] && remove_loader && return

                        # 6/7번 파티션은 남는 공간을 그러모아 만드는 몇 MB짜리 스테이징
                        # 공간이라 -F16 을 강제하면 dosfstools가 "too small ... filesystem"
                        # 으로 거부한다(실기에서 재현, 5.9MB 파티션). 크기를 강제하지 않고
                        # mkfs.vfat 이 크기에 맞는 FAT 종류를 알아서 고르게 하고, 실패하면
                        # (구 코드는 여기서 exit code 를 버려서 실패해도 그대로 마운트를
                        # 시도하다 "wrong fs type"으로 뒤늦게 죽었다) 여기서 바로 멈춘다.
                        sudo mkfs.vfat "$(get_partition "${edisk}" 6)" > /dev/null 2>&1
                        if [ $? -ne 0 ]; then
                            echo -e "Failed to create filesystem on $(get_partition "${edisk}" 6). Stop processing!!!\n"
                            remove_loader
                            return
                        fi
                        synop2=$(get_partition "${edisk}" 6)
                        wr_part2 "6"
                        [ $? -ne 0 ] && remove_loader && return

                        #prepare_img
                        sudo mkfs.vfat -i 87654321 "$(get_partition "${edisk}" 7)" > /dev/null 2>&1
                        if [ $? -ne 0 ]; then
                            echo -e "Failed to create filesystem on $(get_partition "${edisk}" 7). Stop processing!!!\n"
                            remove_loader
                            return
                        fi
                        synop3=$(get_partition "${edisk}" 7)
                        wr_part3 "7"
                        [ $? -ne 0 ] && remove_loader && return
                        
                        SYNOP3MAKE="YES"
                        break
                    fi    
           
                else
                    echo "The conditions for adding a fat partition are not met (3 rd, 0 83). $model"
                    continue
                fi
            done
        fi
    elif [ "${do_ex_first}" = "Y" ]; then
        if [ $SHR_EX -eq 1 ]; then
            echo -e "Reinject bootloader (into existing partition)... \n"

            # If there is a SHR disk, only process that disk.
            if [ -n "$FIRST_SHR" ]; then
                disk_list="$FIRST_SHR"
            else
                # descending sort from /dev/sd            
                disk_list=$(sudo $FDISK -l | grep -e "Disk /dev/sd" -e "Disk /dev/nv" | awk '{print $2}' | sed 's/://' | sort -k1.6 -r)
            fi
            
            for edisk in $disk_list; do
         
                model=$(lsblk -o PATH,MODEL | grep $edisk | head -1)
                get_disk_type_cnt "${edisk}" "Y"
                if [ $TB2T_CNT -ge 1 ]; then
                    W95_CNT=$TB2T_CNT
                fi
                
                echo
                if [ $RAID_CNT -eq 0 ] && [ $DOS_CNT -eq 3 ] && [ $W95_CNT -eq 0 ] && [ $EXT_CNT -eq 0 ]; then
                    echo "Skip this disk as it is a loader disk. $model"
                    continue
                elif [ $RAID_CNT -eq 3 ] && [ $W95_CNT -ge 1 ] && [ $EXT_CNT -eq 0 ] && { [ $DOS_CNT -eq 3 ] || [ $TB2T_CNT -ge 1 ]; }; then
                    # single SHR 
                    prepare_grub
                    [ $? -ne 0 ] && remove_loader && return

                    synop1=$(get_partition "${edisk}" 4)                    
                    wr_part1 "4"
                    [ $? -ne 0 ] && remove_loader && return                    

                    synop2=$(get_partition "${edisk}" 6)                 
                    wr_part2 "6"
                    [ $? -ne 0 ] && remove_loader && return

                    synop3=$(get_partition "${edisk}" 7)
                    wr_part3 "7"
                    [ $? -ne 0 ] && remove_loader && return
                    
                    break
              
                fi
            done
        fi
    fi 
    #sudo losetup -d ${loopdev}
    #[ -z "$(losetup | grep -i ${imgpath})" ] && echo "boot-image-to-hdd.img losetup OK !!!"
    sync
    echo -e "unmount synoboot partitions...${synop1}, ${synop2}, ${synop3} \n"
    synop1=$(echo "${synop1}" | sed 's/dev/mnt/')
    synop2=$(echo "${synop2}" | sed 's/dev/mnt/')
    synop3=$(echo "${synop3}" | sed 's/dev/mnt/')

    sudo rm -rf ${synop1}/boot/grub/locale
    if [ -d /sys/firmware/efi ]; then
        cecho y "Installing BIOS & EFI GRUB-INSTALL..."
        sudo grub-install --target=x86_64-efi --boot-directory=${synop1}/boot --efi-directory=${synop1} --removable
        [ $? -ne 0 ] && returnto "excute grub-install ${synop1} for EFI failed. Stop processing!!! " && false
    else
        cecho y "Installing BIOS GRUB-INSTALL..."
        sudo grub-install --target=i386-pc --boot-directory=${synop1}/boot ${edisk}
        [ $? -ne 0 ] && returnto "excute grub-install ${synop1} for BIOS(CSM,LEGACY) failed. Stop processing!!! " && false
    fi    

    echo
    
    mountpoint -q "${synop1}" && sudo umount ${synop1} 
    mountpoint -q "${synop2}" && sudo umount ${synop2} 
    mountpoint -q "${synop3}" && sudo umount ${synop3}

    sudo $FDISK -l "${edisk}"
    
    returnto "The entire process of injecting the boot loader into the disk has been completed! Press any key to continue..." && return
fi

}

function debug_msg() {
    echo "[DEBUG] $1" >&2
}

function remove_loader() {

  dialog --backtitle "$(backtitle)" --title "Remove Injected Bootloader" \
      --yesno "(Warning) Do you want to remove partitions from Syno disk?" 0 0
  if [ $? -eq 0 ]; then

    tce-load -i gdisk
    if [ $? -eq 0 ]; then
        echo "Install gdisk OK !!!"
    else
        tce-load -iw gdisk
        [ $? -ne 0 ] && returnto "Install gdisk failed. Stop processing!!! " && false
    fi
    
    # Delete partitions with GUID codes 8300 (Linux filesystem) or EF02 (BIOS boot)
    # 모든 디스크 스캔
    LC_ALL=C sudo fdisk -l | grep -E '^Disk /dev/s' | awk '{print $2}' | tr -d ':' | while read -r disk; do
        echo "Processing $disk..."
        
        # 파티션 테이블 유형 확인 (GPT 또는 MBR)
        partition_table=$(sudo fdisk -l "$disk" | grep -E 'dos|gpt' | awk '{print $NF}')
        
        if [[ "$partition_table" == "gpt" ]]; then
            echo "Detected GPT partition table on $disk"
            
            # GPT 디스크의 대상 파티션 찾기 및 삭제
            target_partitions=$(
              sudo sgdisk -p "$disk" | awk '
                ($6 == "EF02" && $1 == 3) || 
                ($6 == "EF00" && $1 == 4) || 
                ($6 == "EF02" && $1 == 5) || 
                ($6 == "8300" && $1 >=4) {print $1}
              ' | sort -nr | tr '\n' ' '
            )
            
            if [[ -n "$target_partitions" ]]; then
                IFS=' ' read -ra partitions <<< "$target_partitions"
                for part in "${partitions[@]}"; do
                    echo "Processing Delete: Partition $part on GPT disk"
                    # 이전 실패한 주입 시도가 이 파티션을 마운트해 둔 채 남아있을 수
                    # 있다(실기에서 재현: /mnt/sdb4가 언마운트 안 된 채로 남아있어서
                    # 다음 재시도의 재파티션이 "Resource busy"로 죽었다). 삭제 전에
                    # 먼저 언마운트한다.
                    sudo umount -f "${disk}${part}" > /dev/null 2>&1
                    sudo sgdisk -d "$part" "$disk" > /dev/null 2>&1
                done
                rereadPartitionTable "$disk" > /dev/null 2>&1
            fi

        elif [[ "$partition_table" == "dos" ]]; then
            echo "Detected MBR (DOS) partition table on $disk"
            
            # MBR 디스크의 대상 파티션 찾기 (4번 파티션 이후로 Linux 타입만)
            target_partitions=$(
              sudo sgdisk -p "$disk" | awk '
                ($6 == "8300" && $1 >=4) {print $1}
              ' | sort -nr | tr '\n' ' '
            )
            
            if [[ -n "$target_partitions" ]]; then
                IFS=' ' read -ra partitions <<< "$target_partitions"
                for part in "${partitions[@]}"; do
                    echo "Processing Delete: Partition $part on MBR disk"
                    # GPT 쪽과 동일한 이유로 삭제 전에 먼저 언마운트한다.
                    sudo umount -f "${disk}${part}" > /dev/null 2>&1
                    echo -e "d\n${part}\nw\n" | sudo fdisk -w always -W always "$disk" > /dev/null 2>&1
                done
                rereadPartitionTable "$disk" > /dev/null 2>&1
            fi

        else
            echo "Unknown partition table type for $disk. Skipping..."
        fi
        
    done
  
  fi
  returnto "The entire process of removing the partition is completed! Press any key to continue..." && return

}

function mshellDsmDetourBmi2Candidate() {
    local model="$1" release="$2" mode="$3" options="${4:-}"
    # Only platforms whose standard pack carries the early USB modules are enabled.
    [ "${mode}" = "all-modules:PML" ] || return 1
    [ -n "${options}" ] || options=$(mshellDsmResolve options "${model}" "${release}") || return $?
    printf '%s' "${options}" | jq -ce --arg id "${mode}" '
        select(.target.kernel|startswith("5."))
        | select(.target.platform|IN("epyc7002","geminilakenk"))
        | select(.target.legacy_version|startswith("7.3") or startswith("7.4"))
        | [.rejected_modes[] | select(.id==$id and (.cpu_flags|index("bmi2")!=null)
            and (.reasons|length)==1 and .reasons[0].code=="CPU_FEATURE_MISSING")]
        | if length==1 then .[0] else empty end' 2>/dev/null
}

function mshellDsmValidateBuildSelection() {
    local model="$1" release="$2" module="$3" method="$4" options candidate
    if [ "${module}:${method}" != "all-modules:PML" ]; then
        mshellDsmValidate "${model}" "${release}" "${module}" "${method}"
        return $?
    fi
    options=$(mshellDsmResolve options "${model}" "${release}") || return $?
    candidate=$(mshellDsmDetourBmi2Candidate "${model}" "${release}" "${module}:${method}" "${options}") || candidate=""
    if [ -n "${candidate}" ]; then
        printf '%s' "${options}" | jq --argjson selected "${candidate}" \
            '. + {selected_mode:$selected} | del(.allowed_modes,.rejected_modes)'
        return $?
    fi
    mshellDsmValidate "${model}" "${release}" "${module}" "${method}"
}

function rploader() {

    getip
    echo "LOADER DISK = ${loaderdisk}"
    [ -z "${loaderdisk}" ] && getloaderdisk
    if [ -z "${loaderdisk}" ]; then
        echo "Not Supported Loader BUS Type, program Exit!!!"
        exit 99
    fi
    
    #getBus "${loaderdisk}" 
    echo -ne "Loader BUS: $(msgnormal "${BUS}")\n"

    tcrppart="${loaderdisk}3"
    tcrpdisk=$loaderdisk

    case $1 in

    build)
        getvarsmshell "$(jq -r '.general.model' "$userconfigfile")-$(jq -r '.general.version' "$userconfigfile")" || return $?
        mshellDsmValidateBuildSelection "$MODEL" "$TARGET_VERSION-$TARGET_REVISION" \
            "$(jq -r '.general.modulename // "all-modules"' "$userconfigfile")" \
            "$(jq -r '.general.mlmethod // "IML"' "$userconfigfile")" >/dev/null || return $?
        getvars $ORIGIN_PLATFORM
        # getvars reads the legacy saved KVER. The catalog remains authoritative.
        KVER=$(mshellDsmResolve identity "$MODEL" "$TARGET_VERSION-$TARGET_REVISION" | jq -r '.target.kernel')
        if [ -d /dev/shm/tcrp-modules/ ]; then
            offline="YES"
        else
            offline="NO"
            check_github
        fi
#        getlatestrploader
#        gitdownload     # When called from the parent my.sh, -d flag authority check is not possible, pre-downloaded in advance
        # rploader() build는 MSHELL Manager의 su -c 자동재빌드가 쓰는 헤드리스
        # 진입점으로, my()와 완전히 별개 경로다 - my():7891의 models.json
        # 재다운로드를 거치지 않아 자동재빌드는 이 세션에 이미 있던(구버전일 수
        # 있는) 로컬 models.json을 계속 재사용해 왔다(2026-08-22 발견, geminilakenk
        # powersched 누락 조사 중). curl()은 raw.githubusercontent.com 호출에
        # 자동으로 캐시버스팅 쿼리를 붙이므로(functions.sh:19) my()와 동일하게
        # 안전하다.
        [ "${offline}" = "NO" ] && curl -skLO# https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/${build}/models.json
        checkUserConfig
        mshellLoadDsmResolver || return $?
        local resolver_selection
        resolver_selection=$(mshellDsmValidateBuildSelection "$MODEL" "$TARGET_VERSION-$TARGET_REVISION" \
            "$(jq -r '.general.modulename // "all-modules"' "$userconfigfile")" \
            "$(jq -r '.general.mlmethod // "IML"' "$userconfigfile")") || return $?
        getredpillko
#for test getredpillko
#exit 0
echo "$3"

        [ "$3" = "withfriend" ] && WITHFRIEND="YES" || WITHFRIEND="NO"

        case $3 in

        manual)

            echo "Using static compiled redpill extension"
            echo "Got $REDPILL_MOD_NAME "
            echo "Manual extension handling,skipping extension auto detection "
            echo "Starting loader creation "
            buildloader "manual"
            [ $? -eq 0 ] && savesession
            ;;

        jun)
            echo "Using static compiled redpill extension"
            echo "Got $REDPILL_MOD_NAME "
            listmodules
            echo "Starting loader creation "
            buildloader "junmod"
            [ $? -eq 0 ] && savesession
            ;;

        static | *)
            echo "No extra build option or static specified, using default <static> "
            echo "Using static compiled redpill extension"
            echo "Got $REDPILL_MOD_NAME "
            listmodules 
            echo "Starting loader creation "
            buildloader "static"
            [ $? -eq 0 ] && savesession
            ;;

        esac
        ;;

    clean)
        cleanloader
        ;;

    backup)
        backuploader
        ;;

    postupdate)
        getvars $ORIGIN_PLATFORM
        check_github
        gitdownload || return 99
        postupdate
        [ $? -eq 0 ] && savesession
        ;;
    help)
        showhelp
        exit 99
        ;;
    monitor)
        monitor
        exit 0
        ;;    
    *)
        showsyntax
        exit 99
        ;;

    esac
}

function add-addons() {
    jsonfile=$(jq ". |= .+ {\"${1}\": \"https://raw.githubusercontent.com/PeterSuh-Q3/tcrp-addons/main/${1}/rpext-index.json\"}" /home/tc/redpill-load/bundled-exts.json) && echo $jsonfile | jq . > /home/tc/redpill-load/bundled-exts.json
}

# NON-DT 모델에서 rploader satamap(실기 SATA 컨트롤러 스캔) 실행 전, user_config.json에
# SataPortMap/DiskIdxMap이 아직 비어 있으면 synoinfo.maxdisks 기준의 넉넉한 기본값을
# 선제로 채워 둔다. 단일 컨트롤러가 maxdisks만큼의 포트를 모두 커버한다고 가정하는
# "안전망" 값이라 실제 컨트롤러 구성과는 다를 수 있지만, 값이 부족해 디스크를 아예
# 인식 못 하는 것보다 과다 매핑(빈 베이 표시 정도)이 안전하다는 판단. satamap이
# 정상 동작하면 이 값은 실측 결과로 덮어써진다. 이미 값이 있으면 건드리지 않는다.
function prefillDefaultSataPortMap() {
    local maxdisks curmap curidx portchar

    maxdisks=$(jq -r '.synoinfo.maxdisks // empty' user_config.json)
    case "$maxdisks" in ''|*[!0-9]*) return 0 ;; esac
    [ "$maxdisks" -lt 1 ] && return 0

    curmap=$(jq -r '.extra_cmdline.SataPortMap // empty' user_config.json)
    curidx=$(jq -r '.extra_cmdline.DiskIdxMap // empty' user_config.json)
    if [ -n "$curmap" ] && [ -n "$curidx" ]; then
        cecho p "SataPortMap/DiskIdxMap already set (${curmap}/${curidx}), skip default prefill."
        return 0
    fi

    # 9포트 초과는 rploader satamap과 동일한 방식(포트수+48을 ASCII 문자로)으로 인코딩.
    if [ "$maxdisks" -gt 9 ]; then
        portchar=$(printf \\$(printf "%o" $((maxdisks + 48))))
    else
        portchar="$maxdisks"
    fi

    cecho p "Pre-filling generous default SataPortMap/DiskIdxMap for maxdisks=${maxdisks} (single-controller blanket: ${portchar}/00)"
    json="$(jq --arg m "$portchar" '.extra_cmdline.SataPortMap = $m | .extra_cmdline.DiskIdxMap = "00"' user_config.json)" && write_user_config_json "${userconfigfile:-user_config.json}" "$json" || return 1

    # writeConfigKey()를 거치지 않고 jq로 직접 썼기 때문에, 그 함수가 항상 같이
    # 호출해 주는 sync_usb_line()이 자동으로 따라오지 않는다. 이걸 빼먹으면
    # extra_cmdline에는 값이 들어가도 general.usb_line에는 반영이 안 되는 상태로
    # 남는다 - 직접 호출로 맞춰준다.
    sync_usb_line
}

function my() {
  # Headless rploader builds do not pass through make_with_progress().
  local nehalem_owns_report=0 nehalem_dir="" nehalem_attempt=""
  if [ -z "${MSHELL_NEHALEM_REPORT:-}" ]; then
      nehalem_dir=$(mktemp -d /tmp/mshell-nehalem-headless.XXXXXXXX 2>/dev/null) || nehalem_dir=""
      nehalem_attempt=$(basename "${nehalem_dir:-none}")
      export MSHELL_NEHALEM_ATTEMPT="$nehalem_attempt"
      export MSHELL_NEHALEM_REPORT="${nehalem_dir:+${nehalem_dir}/report.json}"
      nehalem_owns_report=1
  fi

  echo "$1"
  echo "$2"
  echo "$3"

  if [ "${1:-}" != update ] && [ -n "${1:-}" ]; then
  getvarsmshell "$1" || return $?
  local dsm_selection dsm_module dsm_method
  dsm_module=$(jq -r '.general.modulename // "all-modules"' "$userconfigfile")
  dsm_method=$(jq -r '.general.mlmethod // "IML"' "$userconfigfile")
  dsm_selection=$(mshellDsmValidateBuildSelection "$MODEL" "${1#*-}" "$dsm_module" "$dsm_method") || return $?


  fi

  echo "LOADER DISK = ${loaderdisk}"
  [ -z "${loaderdisk}" ] && getloaderdisk
  if [ -z "${loaderdisk}" ]; then
      echo "Not Supported Loader BUS Type, program Exit!!!"
      exit 99
  fi

  echo "${loaderdisk}" > /tmp/loaderdisk
  
  #getBus "${loaderdisk}" 
    
  tcrppart="${loaderdisk}3"

  if [ "${BUS}" = "block" ]; then
    # clone 실패를 확인하지 않으면 이어지는 mv -f ./tcrp-addons/* 가
    # "no such file or directory" 로 조용히 실패하거나 아무것도 옮기지
    # 못한 채 넘어가, /dev/shm/tcrp-addons 가 빈 상태로 빌드가 계속
    # 진행되다가 한참 뒤 확장 설치 단계에서야 실패가 드러난다.
    if ! git clone --depth=1 "https://github.com/PeterSuh-Q3/tcrp-addons.git" || \
       [ ! -d ./tcrp-addons/.git ]; then
      echo "[ERROR] Failed to clone tcrp-addons from GitHub. Check network connectivity and try again."
      exit 99
    fi
    mkdir -p /dev/shm/tcrp-addons
    rm -rf ./tcrp-addons/.git/
    mv -f ./tcrp-addons/* /dev/shm/tcrp-addons/
  fi
  
  if [ -d /dev/shm/tcrp-modules/ ]; then
      offline="YES"
  else
      offline="NO"
      check_github
      if [ "$gitdomain" = "raw.githubusercontent.com" ]; then
          if [ $# -lt 1 ]; then
              getlatestmshell "ask"
          else
              if [ "$1" = "update" ]; then 
                  getlatestmshell "noask"
                  exit 0
              else
                  if [ "${BUS}" != "block" ]; then
                      [ "$TCB" = "true" ] && getlatestmshell "noask"
                  fi    
              fi
          fi
      fi
      gitdownload || return 99
  fi
  
  if [ $# -lt 1 ]; then
      showhelp 
      exit 99
  fi
  
  #echo "$TARGET_REVISION"                                                      
  #echo "$TARGET_PLATFORM"                                            
  #echo "$SYNOMODEL"                                      
  
  postupdate="N"
  userdts="N"
  noconfig="N"
  jot="N"
  prevent_param="N"
  
  shift
      while [[ "$#" > 0 ]] ; do
  
          case $1 in
          postupdate)
              postupdate="Y"
              ;;
              
          userdts)
              userdts="Y"
              ;;
  
          noconfig)
              noconfig="Y"
              ;;
           
          jot)
              jot="Y"
              ;;
  
          fri)
              jot="N"
              ;;
  
          prevent_param)
              prevent_param="Y"
              ;;
  
          *)
              echo "Syntax error, not valid arguments or not enough options"
              exit 99
              ;;
  
          esac
          shift
      done
  
  #echo $postupdate
  #echo $userdts
  #echo $noconfig
  
  echo
  
  if [ "$tcrppart" = "mmc3" ]; then
      tcrppart="mmcblk0p3"
  fi
  
  echo
  echo "loaderdisk is" "${loaderdisk}"
  echo
  
  if [ ! -d "/mnt/${tcrppart}/auxfiles" ]; then
      cecho g "making directory  /mnt/${tcrppart}/auxfiles"  
      sudo mkdir -p /mnt/${tcrppart}/auxfiles
  fi
  if [ ! -h /home/tc/custom-module ]; then
      cecho y "making link /home/tc/custom-module"  
      sudo ln -s /mnt/${tcrppart}/auxfiles /home/tc/custom-module 
  fi
  
  local_cache="/mnt/${tcrppart}/auxfiles"
  
  echo
  cecho y "TARGET_PLATFORM is $TARGET_PLATFORM"
  cecho r "ORIGIN_PLATFORM is $ORIGIN_PLATFORM"
  cecho c "TARGET_VERSION is $TARGET_VERSION"
  cecho p "TARGET_REVISION is $TARGET_REVISION"
  cecho g "SYNOMODEL is $SYNOMODEL"  
  cecho c "KERNEL VERSION is $KVER"  
  cecho c "ZPAD KERNEL VERSION is $ZPADKVER"

  if [ "$ZPADKVER" -le 4004059 ]; then
    if [ "${BUS}" != "block" ]; then
        if [ -d /sys/firmware/efi ]; then
          msgalert "It does not work in UEFI boot mode on kernel versions 4.4.59 and earlier.\n"
          msgalert "Change to CSM Enabled Legacy Mode (Not Legacy Boot Mode). Aborting the loader build!!!\n"
          echo "press any key to continue..."      
          read answer 
          exit 99
        fi  
    fi    
    if [ "${BUS}" = "nvme" ] || [ "${BUS}" = "mmc" ]; then
      msgalert "Kernel versions 4.4.59 and earlier have restrictions on the use of NVME or MMC type bootloaders!!!\n"
      echo "Aborting the loader build, press any key to continue..."
      read answer
      exit 99
    fi
    if [ "${BUS}" != "block" ]; then
        if [ "${DMPM}" != "DDSML" ]; then    
          msgalert "Kernel versions 4.4.59 and earlier have restricted 'EUDEV' usage.!!!\n"
          echo "Aborting the loader build, press any key to continue..."
          read answer
          exit 99
        fi
    fi    
    if echo ${dsm6notsupported} | grep -qw ${ORIGIN_PLATFORM}; then
      msgalert "DSM 6.2.4 ${ORIGIN_PLATFORM} will be temporarily unavailable until system instability is confirmed!!!\n"
      echo "Aborting the loader build, press any key to continue..."
      read answer
      exit 99
    fi
  fi
    
  st "buildstatus" "Building started" "Model :$MODEL-$TARGET_VERSION-$TARGET_REVISION"
  [ "${BUS}" != "block" ] && log_build_step "Building started" 1 12
  
  #fullupgrade="Y"
  
  cecho y "If fullupgrade is required, please handle it separately."
  
  cecho g "Downloading Peter Suh's custom configuration files.................."
  
  writeConfigKey "general" "kver" "${KVER}"
  
  DMPM="$(jq -r -e '.general.devmod' $userconfigfile)"
  if [ "${DMPM}" = "null" ]; then
      DMPM="DDSML"
      writeConfigKey "general" "devmod" "${DMPM}"
  fi
  cecho y "Device Module Processing Method is ${DMPM}"

  MDLNAME="$(jq -r -e '.general.modulename' $userconfigfile)"
  if [ "${MDLNAME}" = "null" ]; then
      MDLNAME="all-modules"
      writeConfigKey "general" "modulename" "${MDLNAME}"
  fi
  cecho y "The selected integrated module pack is ${MDLNAME}"
  
  # Rename the legacy addon key before capturing user addons; otherwise the
  # generic preserve/restore step would carry the old vmtools ID into the next build.
  if ! migrate_vmtools_addon; then
    echo "[ERROR] Failed to migrate vmtools addon settings before bundled-exts reset."
    exit 99
  fi

  # Preserve ALL user-toggled addons across the GitHub reset via a generated
  # /home/tc/merged-addons.json (= current bundled-exts MINUS the fresh GitHub
  # default MINUS module packs). This replaces the old hardcoded capture list,
  # so ANY addon (mac-spoof, dbgutils, nvidiadriver, future ones) survives
  # generically with no per-addon code.
  echo  "download original bundled-exts.json file..."
  if [ -f /tmp/test_mode ]; then
    cecho g "###############################  This is Test Mode  ############################"
    curl -skL# https://raw.githubusercontent.com/PeterSuh-Q3/redpill-load/master/bundled-exts_t.json -o /tmp/default-bundled-exts.json
  else
    curl -skL# https://raw.githubusercontent.com/PeterSuh-Q3/redpill-load/master/bundled-exts.json -o /tmp/default-bundled-exts.json
  fi
  # user addons = keys present now but NOT in the fresh default, minus module packs
  if [ -s /tmp/default-bundled-exts.json ] && jq -e . /tmp/default-bundled-exts.json >/dev/null 2>&1; then
    jq -s '
      .[0] as $cur | .[1] as $def |
      ["all-modules","custom-modules","anodrm-modules"] as $excl |
      $cur | with_entries( .key as $k | select( (($def|has($k))|not) and (($excl|index($k))==null) ) )
    ' /home/tc/redpill-load/bundled-exts.json /tmp/default-bundled-exts.json > /home/tc/merged-addons.json
    cecho y "merged-addons.json (preserved): $(jq -r 'keys | join(", ") // "(none)"' /home/tc/merged-addons.json)"
    cp -f /tmp/default-bundled-exts.json /home/tc/redpill-load/bundled-exts.json
  else
    cecho p "[!] default bundled-exts.json download failed - keeping existing file (addons intact)"
  fi

  if [ "${DMPM}" = "DDSML" ]; then
      jq 'del(.eudev, .aeudev)' \
        /home/tc/redpill-load/bundled-exts.json > /tmp/bundled-exts.tmp && \
        mv /tmp/bundled-exts.tmp /home/tc/redpill-load/bundled-exts.json
  elif [ "${DMPM}" = "EUDEV" ]; then
      jsonfile=$(jq 'del(.ddsml)' /home/tc/redpill-load/bundled-exts.json) && echo $jsonfile | jq . > /home/tc/redpill-load/bundled-exts.json
  elif [ "${DMPM}" = "DDSML+EUDEV" ]; then
      cecho p "It uses both ddsml and eudev from /home/tc/redpill-load/bundled-exts.json file"
  else
      cecho p "Device Module Processing Method is Undefined, Program Exit!!!!!!!!"
      exit 99
  fi

  # bundled-exts.json 의 *-modules 키를 selectldrmode() 가 저장한 MDLNAME 으로 재적용.
  # 위 curl 이 GitHub 원본으로 덮어썼으므로 여기서 다시 정정해야
  # custom-modules 선택이 보존된다. 모듈별로 저장소가 다름:
  #   all-modules    → tcrp-modules/main/all-modules/rpext-index.json
  #   custom-modules → tcrp-modules/main/custom-modules/rpext-index.json
  case "${MDLNAME}" in
    all-modules)    _MDLURL="https://raw.githubusercontent.com/PeterSuh-Q3/tcrp-modules/main/all-modules/rpext-index.json" ;;
    custom-modules) _MDLURL="https://raw.githubusercontent.com/PeterSuh-Q3/tcrp-modules/main/custom-modules/rpext-index.json" ;;
    *) _MDLURL="" ;;
  esac
  if [ -n "${_MDLURL}" ] && [ -f /home/tc/redpill-load/bundled-exts.json ]; then
    jsonfile=$(jq --arg name "${MDLNAME}" --arg url "${_MDLURL}" '
        del(.["all-modules"])
      | del(.["custom-modules"])
      | . + {($name): $url}
    ' /home/tc/redpill-load/bundled-exts.json) && echo "${jsonfile}" | jq . > /home/tc/redpill-load/bundled-exts.json
    cecho y "bundled-exts.json: *-modules entry set to ${MDLNAME}"
  fi
  unset _MDLURL

  #if [ "$MACHINE" = "VIRTUAL" ]; then
  #    jsonfile=$(jq 'del(.acpid)' /home/tc/redpill-load/bundled-exts.json) && echo $jsonfile | jq . > /home/tc/redpill-load/bundled-exts.json
  #fi
  
  # re-apply ALL preserved user addons generically from merged-addons.json
  if [ -s /home/tc/merged-addons.json ]; then
    jsonfile=$(jq -s '.[0] * .[1]' /home/tc/redpill-load/bundled-exts.json /home/tc/merged-addons.json) && echo "${jsonfile}" | jq . > /home/tc/redpill-load/bundled-exts.json
    cecho y "bundled-exts.json: re-applied user addons -> $(jq -r 'keys | join(", ") // "(none)"' /home/tc/merged-addons.json)"
  fi

  [ "${offline}" = "NO" ] && curl -skLO# https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/${build}/models.json

  if [ "${MDLNAME}" = "all-modules" ]; then
      sed -i "s/rr-modules/all-modules/g" models.json
  elif [ "${MDLNAME}" = "rr-modules" ]; then
      sed -i "s/all-modules/rr-modules/g" models.json
  fi  
  
  echo
  if [ "$jot" = "N" ]; then    
  cecho y "This is TCRP friend mode"
  else    
  cecho y "This is TCRP original jot mode"
  fi
  
  if [ -f /home/tc/custom-module/${TARGET_PLATFORM}.dts ]; then
      sed -i "s/dtbpatch/redpill-dtb-static/g" models.json
  fi
  
  if [ "$postupdate" = "Y" ]; then
      cecho y "Postupdate in progress..."  
      sudo rploader postupdate ${TARGET_PLATFORM}-7.1.1-${TARGET_REVISION}
  
      echo                                                                                                                                        
      cecho y "Backup in progress..."
      echo                                                                                                                                        
      echo "y"|rploader backup    
      exit 0
  fi
  
  if [ "$userdts" = "Y" ]; then
      
      cecho y "user-define dts file make in progress..."  
      echo
      
      cecho g "copy and paste user dts contents here, press any key to continue..."      
      read answer
      sudo vi /home/tc/custom-module/${TARGET_PLATFORM}.dts
  
      cecho p "press any key to continue..."
      read answer
  
      echo                                                                                                                                        
      cecho y "Backup in progress..."
      echo                                                                                                                                        
      echo "y"|rploader backup    
      exit 0
  fi
  
  echo

  checkmachine

  # DT(Device-Tree) 모델 여부. noconfig/non-noconfig 두 분기 모두에서 SataPortMap
  # 관련 처리 대상인지 판단하는 데 같은 기준을 쓴다.
  # 2026-08-19: 하드코딩된 v1000/r1000/geminilake(nk) 목록이 실제 공식
  # DT/kernel5 플랫폼 목록(kver5platforms, functions.sh:165)과 어긋나 있어
  # epyc7002(SA6400)/epyc7003/epyc7003ntb/icelaked 이 빠져 있었다 - 이
  # 플랫폼들은 DT(model.dts의 internal_slot)로 디스크를 매핑해서
  # SataPortMap/DiskIdxMap 을 아예 안 쓰는데도 prefillDefaultSataPortMap()이
  # 불필요하게 채워 넣고 있었다(svrforum.com/all_nas/3173289, N54L+SA6400
  # HBA 조합에서 온보드 SATA SSD 하나가 누락되는 문의 중 발견). 실제
  # 플랫폼 목록을 그대로 재사용해 어긋날 일이 없게 한다.
  DT_MODEL="N"
  if [ "$ORIGIN_PLATFORM" = "v1000" ] || [ "$ORIGIN_PLATFORM" = "r1000" ] || [ "$ORIGIN_PLATFORM" = "geminilake" ] || \
     echo "${kver5platforms}" | grep -qw "${ORIGIN_PLATFORM}"; then
      DT_MODEL="Y"
  fi

  if [ "$noconfig" = "Y" ]; then
      cecho r "SN Gen/Mac Gen/Vid/Pid/SataPortMap detection skipped!!"
      if [ "${prevent_param}" = "N" ]; then
          cecho p "Remove Sataportmap,DiskIdxMap"
          # Delete through the shared path so the corresponding stale tokens
          # are removed from general.usb_line as well.
          DeleteConfigKey "extra_cmdline" "SataPortMap"
          DeleteConfigKey "extra_cmdline" "DiskIdxMap"
          sync_part_config
      fi
      # menu_m.sh의 실제 빌드 메뉴는 항상 noconfig 인자를 붙여서 my()를 호출하므로
      # (menu_m.sh:1561/1563), 이 분기가 실사용자의 정상 빌드 경로다. satamap 실측
      # 탐지 자체가 이 분기에서는 절대 돌지 않으므로, 여기서도 넉넉한 기본값을
      # 채워야 한다 - 예전에는 else 분기(non-noconfig, CLI에서만 접근 가능)에만
      # 있어 메뉴 빌드에서는 죽은 코드였다(실기 45.34에서 재현/확인됨).
      [ "${DT_MODEL}" = "N" ] && prefillDefaultSataPortMap
  else
      cecho c "Before changing user_config.json"
      jq 'del(.wifi.password, .wifi.psk)' user_config.json
      echo "y"|rploader identifyusb

      if [ "${DT_MODEL}" = "Y" ]; then
          cecho p "Device Tree based model does not need SataPortMap setting...."
      else
          prefillDefaultSataPortMap
          rploader satamap
      fi
      cecho y "After changing user_config.json"
  fi
  jq 'del(.wifi.password, .wifi.psk)' user_config.json
  
  echo
  echo
  DN_MODEL="$(echo $MODEL | sed 's/+/%2B/g')"
  echo "DN_MODEL is $DN_MODEL"

  BUILD=$(jq -r -e '.general.version' "$userconfigfile")

  echo "BUILD is $BUILD"
  
  cecho p "DSM PAT file pre-downloading in progress..."
  
  echo  "download original pats.json file..."
  pats_url="https://raw.githubusercontent.com/PeterSuh-Q3/redpill-load/master/config/pats.json"
  pats_t_url="https://raw.githubusercontent.com/PeterSuh-Q3/redpill-load/master/config/pats_t.json"
  if [ "$MACHINE" = "VIRTUAL" ] && [ "$HYPERVISOR" = "KVM" ]; then
    curl -skL# $pats_t_url -o $configfile
  else
    if [ -f /tmp/test_mode ]; then
        cecho g "###############################  This is Test Mode  ############################"
        curl -skL# $pats_t_url -o $configfile
    else
        [ "${BUS}" == "block" ] && curl -skL# $pats_t_url -o $configfile || curl -skL# $pats_url -o $configfile
    fi
  fi
  # mirror the persistent copy into redpill-load/config for the loader build
  [ -s "$configfile" ] && [ -d /home/tc/redpill-load/config ] && cp -f "$configfile" "$configfile_loader"

  URL=$(jq -e -r ".\"${MODEL}\" | to_entries | map(select(.key | startswith(\"${BUILD}\"))) | map(.value.url) | .[0]" "${configfile}")
  cecho y "$URL"
  if [[ $BIOS_CNT -eq 1 ]] && [ "$FRKRNL" = "YES" ]; then 
      patfile="/dev/shm/${SYNOMODEL}.pat"
  else
      patfile="/mnt/${tcrppart}/auxfiles/${SYNOMODEL}.pat"
  fi    
  
  if [ "$TARGET_VERSION" = "7.2" ]; then
      TARGET_VERSION="7.2.0"
  fi
  if [ "$TARGET_VERSION" = "7.3" ]; then
      TARGET_VERSION="7.3.0"
  fi
  
#  if [[ "${BUS}" != "block" ]] && [[ "$TARGET_VERSION" == "7.3"* ]]; then
#      msgnormaltty "We recommend using the Synology Control Panel update for DSM 7.2.2 and earlier, rather than the loader build for DSM 7.3.X.\n"
#      msgnormaltty "After this Control Panel update, FRIEND kernels v0.1.3w and later will automatically upgrade to DSM 7.3.2.\n"
#      msgnormaltty "If you still want this build, it will only be allowed if the corresponding version of DSM 7.3.X has been pre-installed on your Synology Disk.\n"
#      msgnormaltty "Please note that building the loader without prior updates may result in network unresponsiveness and system partition initialization.\n"
#      msgwarningtty "(Warning) If you build without checking the version, the system partition may be initialized.\n"
#      msgwarningtty "(Warning) Do you want to continue building this version? or Skip version checking? [yY/nN/sS] : "
#
#      if [ "${ucode}" == "ko_KR" ]; then
#          msgnormaltty "DSM 7.3.X 의 로더빌드 보다는 DSM 7.2.2 이하에서 시놀로지 제어판의 업데이트 사용을 권장합니다.\n"
#          msgnormaltty "이 제어판 업데이트 이후 FRIEND 커널 v0.1.3w 이상에서 DSM 7.3.2 로의 업그레이드가 자동진행됩니다.\n"
#          msgnormaltty "그래도 이 빌드를 원하신다면, 해당 버전의 DSM 7.3.X 를 시노디스크에 미리 설치한 경우만 빌드를 허용합니댜.\n"
#          msgnormaltty "사전 업데이트 없이 로더부터 빌드하면, 네트워크 무반응, 시스템 파티션 초기화 현상을 동반할 수 있으므로 주의하시기 바랍니다.\n"
#          msgwarningtty "(경고) 버전 확인 없이 빌드하면 시스템 파티션이 초기화될 수 있습니다.\n"
#          msgwarningtty "(경고) 이 버전을 계속 빌드하시겠습니까? 아니면 버전 확인을 건너뛰시겠습니까? [yY/nN/sS] : "
#      fi      
#      readanswerwithskip
#      if [ "${answer}" = "S" ] || [ "${answer}" = "s" ]; then
#          printf "[OK] Now skip checking DSM version. Continue...\n" > /dev/tty
#      elif [ "${answer}" = "N" ] || [ "${answer}" = "n" ]; then
#          exit 99
#      elif [ "${answer}" = "Y" ] || [ "${answer}" = "y" ]; then
#          if chkDsmversion; then
#              printf "[OK] The DSM versions match. Or, there is no DSM. Continue...\n" > /dev/tty
#          else
#              msgalerttty "[FAIL] Pre Installed DSM version mismatch or verification failed. Exiting.\n"
#              [ "${ucode}" == "ko_KR" ] && msgwarningtty "[FAIL] 사전설치된 DSM version 이 불일치 하거나 검증에 실패했습니다. 종료합니다.\n"
#              exit 99
#          fi    
#      fi    
#  fi

  #if [ "$ORIGIN_PLATFORM" = "apollolake" ] || [ "$ORIGIN_PLATFORM" = "geminilake" ]; then
  #   jsonfile=$(jq 'del(.drivedatabase)' /home/tc/redpill-load/bundled-exts.json) && echo $jsonfile | jq . > /home/tc/redpill-load/bundled-exts.json
  #   sudo rm -rf /home/tc/redpill-load/custom/extensions/drivedatabase
  #   jsonfile=$(jq 'del(.reboottotcrp)' /home/tc/redpill-load/bundled-exts.json) && echo $jsonfile | jq . > /home/tc/redpill-load/bundled-exts.json
  #   sudo rm -rf /home/tc/redpill-load/custom/extensions/reboottotcrp
  #fi   

  [ -f /mnt/${tcrppart}/auxfiles/sa6400_86009.pat ] && sudo rm -f /mnt/${tcrppart}/auxfiles/sa6400_86009.pat

  if [ "${BUS}" != "block" ]; then
    if [[ "${MLMETHOD}" = "PML" && "${MDLNAME}" != "all-modules" ]]; then
        echo "Discover left space for ${MDLNAME} initrd-dsm ... "        
        SPACELEFT=$(df --block-size=1 | awk '/'${loaderdisk}'3/{print $4}') # Check disk space left    
        SPACELEFT_FORMATTED=$(printf "%'d" "${SPACELEFT}")
        SPACELEFT_MB=$((SPACELEFT / 1024 / 1024))    
        echo "SPACELEFT = ${SPACELEFT_FORMATTED} bytes (${SPACELEFT_MB} MB)"
    
        SPACELEFT_MB=$(df -BM --output=avail /dev/"${loaderdisk}"3 | tail -1 | sed 's/M//')
        if [ "${SPACELEFT_MB%.*}" -le 800 ]; then  # 800MB 기준
            echo "Insufficient space (${SPACELEFT_MB}MB), cleaning up... Space has been freed up. Now, please rebuild."
            sudo rm -rf /mnt/${tcrppart}/auxfiles/*.pat
            exit 99
        fi    
    fi    
  fi  
  if [ "$(readConfigKey general synology_module_restore)" = "true" ]; then
      echo "[synology-module-restore] Skipping PAT pre-download/cache; buildloader will fetch a fresh Synology PAT."
  elif [ -f ${patfile} ]; then
      cecho r "Found locally cached pat file ${SYNOMODEL}.pat in /mnt/${tcrppart}/auxfiles"
      cecho b "Downloadng Skipped!!!"
  st "download pat" "Found pat    " "Found ${SYNOMODEL}.pat"
  [ "${BUS}" != "block" ] && log_build_step "Found pat file" 2 12
  else
  
  st "download pat" "Downloading pat  " "${SYNOMODEL}.pat"        
  [ "${BUS}" != "block" ] && log_build_step "Download pat file" 2 12
      #if [ 1 = 0 ]; then
      #  STATUS=`curl --insecure -w "%{http_code}" -L "${URL}" -o ${patfile} --progress-bar`
      #  if [ $? -ne 0 -o ${STATUS} -ne 200 ]; then
      #    echo  "Check internet or cache disk space"
      #    exit 99
      #  fi
      #else
      echo "offline = ${offline}"
        [ "${offline}" = "NO" ] && _pat_process    
      #fi
  
      os_md5=$(md5sum ${patfile} | awk '{print $1}')                                
      cecho y "Pat file md5sum is : $os_md5"                                       
       
      verifyid=$(jq -e -r ".\"${MODEL}\" | to_entries | map(select(.key | startswith(\"${BUILD}\"))) | map(.value.sum) | .[0]" "${configfile}")
      cecho p "verifyid md5sum is : $verifyid"                                        
  
      if [ "$os_md5" = "$verifyid" ]; then                                            
          cecho y "pat file md5sum is OK ! "                                           
      else                                                                                
          cecho y "os md5sum verify FAILED, check ${patfile} "
          exit 99                                                                         
      fi
  fi
  
  echo
  cecho g "Loader Building in progress..."
  echo
  
  if [ "$MODEL" = "SA6400" ] && [ "${BUS}" = "usb" ] && [ "${MDLNAME}" != "custom-modules" ]; then
      cecho g "Remove Exts for SA6400 (thethorgroup.boot-wait) ..."
      jsonfile=$(jq 'del(.["thethorgroup.boot-wait"])' /home/tc/redpill-load/bundled-exts.json) && echo $jsonfile | jq . > /home/tc/redpill-load/bundled-exts.json
      sudo rm -rf /home/tc/redpill-load/custom/extensions/thethorgroup.boot-wait

      cecho g "Remove Exts for SA6400 (automount) ..."
      jsonfile=$(jq 'del(.["automount"])' /home/tc/redpill-load/bundled-exts.json) && echo $jsonfile | jq . > /home/tc/redpill-load/bundled-exts.json
      sudo rm -rf /home/tc/redpill-load/custom/extensions/automount
  fi
  
  if [ "$jot" = "N" ]; then
      echo "n"|rploader build ${TARGET_PLATFORM}-${BUILD} withfriend
  else
      echo "n"|rploader build ${TARGET_PLATFORM}-${BUILD} static
  fi

  errorcode=$?
  echo "errorcode = $errorcode"

  if [ "$errorcode" != "0" ]; then
      cecho r "An error occurred while building the loader!!! Clean the redpill-load directory!!! "
      echo "y"|rploader clean
  else
      cleanupmemory
      if [ "${BUS}" = "block" ]; then
          if [ "$nehalem_owns_report" = 1 ]; then
              /home/tc/tools/nehalem-report-summary.sh "$MSHELL_NEHALEM_REPORT" "$MSHELL_NEHALEM_ATTEMPT" 2>/dev/null || echo 'Nehalem compatibility: UNTESTED — summary unavailable'
          fi
          exit 0
      fi
      [ "$MACHINE" != "VIRTUAL" ] && sleep 2
      # rploader is the final pipeline command, so the pipeline reports its
      # backup status. Keep the answer available for legacy error prompts.
      echo "y"|rploader backup
      backup_rc=$?
      if [ "$backup_rc" -ne 0 ]; then
          cecho r "Loader backup failed after build."
          if [ "$nehalem_owns_report" = 1 ]; then
              /home/tc/tools/nehalem-report-summary.sh "$MSHELL_NEHALEM_REPORT" "$MSHELL_NEHALEM_ATTEMPT" 2>/dev/null || echo 'Nehalem compatibility: UNTESTED — summary unavailable'
          fi
          return "$backup_rc"
      fi
  fi
  if [ "$nehalem_owns_report" = 1 ]; then
      /home/tc/tools/nehalem-report-summary.sh "$MSHELL_NEHALEM_REPORT" "$MSHELL_NEHALEM_ATTEMPT" 2>/dev/null || echo 'Nehalem compatibility: UNTESTED — summary unavailable'
  fi
  return $errorcode
#[ "$FRKRNL" = "YES" ] && readanswer  
}

if [ $# -gt 1 ]; then
    case $1 in
    
    my) 
        getloaderdisk
        getBus "${loaderdisk}"
        my "$2" "${3:-}" "${4:-}"
        exit $?
        ;;
    update)
        upgrademan "$2"
        ;;
    autoupdate)
        changeautoupdate "$2"
        ;;
    *)
        ;;
    esac    
fi

# 2026-08-01: gfxpayload=1280x960 고정은 QEMU/virtio-gpu(가상 디스플레이는 어떤
# 모드든 받아줌) 기준으로 정해진 값이라, 이 4:3 해상도를 EDID에 갖고 있지 않은
# 실물 FHD/HD 모니터에서 "지원되지 않는 해상도"로 거부당하는 사례가 실사용자
# (N54L, 모니터 2대 다 재현)에게서 보고됨. keep 으로 바꿔 펌웨어가 이미 잡아둔
# 모드를 그대로 이어받게 한다 - sx 안의 터미널 4개는 픽셀좌표가 아니라 글자단위
# 크기 + openbox Smart 배치라 해상도가 달라져도 안전(참고: xorg.conf.d/
# 20-monitor.conf 의 Virtual-1 프리퍼드모드도 동일한 가상환경 전제라 실기에서는
# 원래도 매칭 안 되고 무시됨 - 별도 처리 불필요).
# 아래 heredoc 은 grub.cfg 에 그대로 append 되는 실제 텍스트이므로 절대 그
# 안쪽에 셸/설명용 주석을 넣지 말 것 - GRUB 파서가 menuentry 블록 내부의
# 줄을 어떻게 다룰지 보장이 없어 예기치 않은 파싱 오류를 일으킬 수 있다.
function alpineentry() {
    cat <<EOF
menuentry 'Alpine Redpill Image Build' {
        savedefault
        search --set=root --label alpine --hint hd0,msdos4
        set gfxpayload=keep
        echo Loading Linux...
        linux /vmlinuz-lts loglevel=3 console=ttyS0 console=tty1 video=Virtual-1:1280x960 modules=nvme,nvme-core,hwmon kexec_load_disabled=0
        echo Loading initramfs...
        initrd /initramfs-lts
        echo Booting Alpine for loader creation
}
EOF
}

# mshellSymlinkUserConfig()(위쪽, is_alpine() 바로 다음에 정의)는
# 반드시 파일 맨 끝에서 호출해야 한다 - getloaderdisk/getBus/
# ensure_loader_partition_mounted 를 내부에서 쓰는데 이 함수들은 전부
# 이 지점보다 한참 뒤가 아니라 이미 위에서 정의가 끝난 상태라야 호출
# 가능하다. bash는 파일을 위에서 아래로 순차 실행하므로, 정의보다 먼저
# 호출하면(테스트 트랙에서 과거 자기 정의 바로 다음 줄에 호출을 뒀다가
# 이 증상으로 깨진 적이 있다) "command not found"로 즉시 죽는다 -
# 실기에서 정확히 이 증상으로 재현/확인됨.
mshellSymlinkUserConfig
