#!/usr/bin/env bash

set -u # Unbound variable errors are not allowed

##### INCLUDES #####################################################################################################
. /home/tc/functions.sh
. /home/tc/i18n.h
. /home/tc/dts_mapping.sh
. /home/tc/tools/alpine-wired-guard.sh || exit 1
#####################################################################################################
export PATH='/home/tc/.local/bin:/usr/local/sbin:/usr/local/bin:/apps/bin:/usr/sbin:/usr/bin:/sbin:/bin'

# A completed Docker build is a one-shot operation. ttyd may open another PTY
# after the first menu exits; never allow that PTY to modify the private image
# or publish a second package for the same host apply session.
if [ "${MSHELL_DOCKER_BUILDER:-0}" = "1" ]; then
  for completed_package in /out/remote.updatepack.*.tgz; do
    if [ -s "${completed_package}" ] && [ -s "${completed_package%.tgz}.manifest.json" ]; then
      echo "Remote loader package is complete. Builder menu is closed; apply the package from MSHELL Manager."
      exit 0
    fi
  done
fi

# Alpine 이식: /etc/init.d/tc-functions는 TinyCore 전용 복구 스크립트라 Alpine에 존재하지
#않는 게 정상이며, tinycorelinux.net에서 받아올 필요도 없음. is_alpine()이면 이 체크를 skip.
if ! is_alpine && [ ! -f "/etc/init.d/tc-functions" ]; then
  echo "/etc/init.d/tc-functions is missing recover file..."
  sudo /usr/local/bin/curl -kL https://raw.githubusercontent.com/tinycorelinux/Core-scripts/refs/heads/master/etc/init.d/tc-functions -o /etc/init.d/tc-functions
  source /etc/init.d/tc-functions
  sudo filetool.sh -b
  exit
fi

kver3explatforms="bromolow braswell cedarview"
kver5explatforms=$(jq -er '.platform_policy.dt_platforms | map(. + "(DT)") | join(" ")' "${MSHELL_DSM_CATALOG:-${MSHELL_SCRIPT_ROOT:-/home/tc}/config/dsm-targets.v1.json}" 2>/dev/null) || kver5explatforms=""

# pats.json is kept at a persistent location (/home/tc) so a redpill-load
# clean/re-clone after a failed build does not wipe the DSM version source.
configfile="/home/tc/pats.json"
configfile_loader="/home/tc/redpill-load/config/pats.json"

# Function to be called on Ctrl+C or ESC
function ctrl_c() {
  echo ", Ctrl+C key pressed. Press Enter to return menu..."
}

function readanswer() {
    while true; do
        read answ
        case $answ in
            [Yy]* ) answer="$answ"; break;;
            [Nn]* ) answer="$answ"; break;;
            * ) echo "Please answer yY/nN.";;
        esac
    done
}

function read_with_timeout() {
    local prompt="$1"
    local varname="$2"
    local default="$3"
    
    eval "$varname="
    
    echo -n "$prompt"
    
    # 한 문자만 읽고 바로 처리 (y/Y/n/N)
    if read -t 7 -n 1 -r "$varname"; then
        local input
        input=$(eval echo \$$varname)
        case "$input" in
            [yY]) eval "$varname=Y"; echo "Y"; return 0 ;;
            [nN]) eval "$varname=N"; echo "N"; return 0 ;;
            *) echo ""; return 1 ;;  # 잘못된 입력
        esac
    else
        # 타임아웃
        eval "$varname=$default"
        echo " $default (timeout)"
        return 1
    fi
}

# Capture the configuration before menu operations.  The loader copy may now
# be the same file as /home/tc/user_config.json, so comparing two paths cannot
# detect a change.
userconfig_before_hash="$(sha256sum "$userconfigfile" 2>/dev/null | awk '{print $1}')"

function chk_filetime_n_backup() {
  local before_hash after_hash

  before_hash="${userconfig_before_hash:-}"
  after_hash="$(sha256sum "$userconfigfile" 2>/dev/null | awk '{print $1}')"

  echo "user_config.json before: ${before_hash:-unavailable}"
  echo "user_config.json after : ${after_hash:-unavailable}"

  if [ -n "$before_hash" ] && [ -n "$after_hash" ] && [ "$before_hash" != "$after_hash" ]; then
    echo "$userconfigfile changed, need to backup!"
    sync_part_config
    backuploader
  fi
}
 
function restart() {
    chk_filetime_n_backup "$userconfig_before_hash"
    echo "A reboot is required. Press any key to reboot..."
    read -n 1 -s  # Wait for a key press
    clear
    writebackcache
    sudo reboot
}

function byebye() {
    chk_filetime_n_backup "$userconfig_before_hash"
    writebackcache 
    sudo poweroff
}

function writebackcache() {
    while true; do
        clear
        grep -E 'Dirty|Writeback:' /proc/meminfo
        echo "Writing data that has not yet been written to disk (data waiting in the cache)."
        
        dirty_kb=$(grep '^Dirty:' /proc/meminfo | awk '{print $2}')
        
        if [ "$dirty_kb" -le 5000 ]; then
            echo "Dirty cache is below 5000 kB: $dirty_kb kB, exiting loop."
            break
        fi
        
        sleep 1
    done
}

function installtcz() {
  tczpack="${1}"
  cd /mnt/${tcrppart}/cde/optional
  sudo curl -kLO# http://tinycorelinux.net/12.x/x86_64/tcz/${tczpack}
  sudo md5sum ${tczpack} > ${tczpack}.md5.txt
  echo "${tczpack}" >> /mnt/${tcrppart}/cde/onboot.lst
  cd ~
}

function restoresession() {
    lastsessiondir="/mnt/${tcrppart}/lastsession"
    if [ -d $lastsessiondir ]; then
        echo "Found last user session, restoring session..."
    if [ -d $lastsessiondir ] && [ -f ${lastsessiondir}/user_config.json ]; then
        echo "Copying last stored user_config.json"
        cp -f ${lastsessiondir}/user_config.json /home/tc
    fi
    else
        echo "There is no last session stored!!!"
    fi
}

if [ -f /home/tc/my.sh ]; then
  rm /home/tc/my.sh
fi
if [ -f /home/tc/myv.sh ]; then
  rm /home/tc/myv.sh
fi

# Prevent SataPortMap/DiskIdxMap initialization - loaded from user_config.json

# Trap Ctrl+C (SIGINT) signals and call ctrl_c function
trap ctrl_c INT

VERSION=v`cat /home/tc/functions.sh | grep rploaderver= | cut -d\" -f2`

getloaderdisk
if [ -z "${loaderdisk}" ]; then
    echo "Not Supported Loader BUS Type, program Exit!!!"
    echo "press any key to continue..."
    read answer    
    exit 99
fi
getBus "${loaderdisk}"

tcrppart="${loaderdisk}3"

if [[ "$(uname -a | grep -c tcrpfriend)" -gt 0 ]]; then
    FRKRNL="YES"
else
    FRKRNL="NO"
fi

# update tinycore 14.0 2023.12.18
# Alpine 이식: update_tinycore/update_motd 는 TC 14.0 자체 부트이미지(corepure64.gz/
# vmlinuz64)와 TC 전용 motd 배너를 대상으로 하는 순수 TinyCore 기능이라 skip.
if ! is_alpine && [ "$FRKRNL" = "NO" ]; then
    update_tinycore
    update_motd
fi

# restore user_config.json file from /mnt/sd#/lastsession directory 2023.10.21
#restoresession

TMP_PATH=/tmp
LOG_FILE="${TMP_PATH}/log.txt"

if [ ! -f "${userconfigfile}" ]; then
    echo "Not Found User config file, program Exit!!!"
    echo "press any key to continue..."
    read answer    
    exit 99
fi

MODEL=$(readConfigKey "general" "model")
BUILD=$(readConfigKey "general" "version")
SN=$(readConfigKey "extra_cmdline" "sn")
MACADDR1=$(readConfigKey "extra_cmdline" "mac1")
MACADDR2=$(readConfigKey "extra_cmdline" "mac2")
MACADDR3=$(readConfigKey "extra_cmdline" "mac3")
MACADDR4=$(readConfigKey "extra_cmdline" "mac4")
MACADDR5=$(readConfigKey "extra_cmdline" "mac5")
MACADDR6=$(readConfigKey "extra_cmdline" "mac6")
MACADDR7=$(readConfigKey "extra_cmdline" "mac7")
MACADDR8=$(readConfigKey "extra_cmdline" "mac8")
NETNUM="1"

LAYOUT=$(readConfigKey "general" "layout")
KEYMAP=$(readConfigKey "general" "keymap")

I915MODE=$(readConfigKey "general" "i915mode")
BFBAY=$(readConfigKey "general" "bay")
SSDBAY=$(readConfigKey "general" "ssdbay")
DMPM=$(readConfigKey "general" "devmod")
NVMES=$(readConfigKey "general" "nvmesystem")
migrate_vmtools_addon
VMTOOLS=$(readConfigKey "general" "vmtools-qemuga")
SANMANAGER_REPAIR=$(readConfigKey "general" "sanmanager-repair")
SYNO_MODULE_RESTORE=$(readConfigKey "general" "synology_module_restore")
LDRMODE=$(readConfigKey "general" "loadermode")
MDLNAME=$(readConfigKey "general" "modulename")
MLMETHOD=$(readConfigKey "general" "mlmethod")
ucode=$(readConfigKey "general" "ucode")
TCB=$(readConfigKey "general" "tcbautoupd")
FKC=$(readConfigKey "general" "friendautoupd")
CONFIG_BUILDDATE=$(readConfigKey "general" "builddate")
CONFIG_BOARD=$(readConfigKey "general" "board")

# MSHELL Manager System Info 탭의 "Build:"는 이 값을 그대로 보여준다 - "이
# 로더가 최초로 만들어진 날짜"가 아니라 "가장 최근에 실제로 빌드된 날짜"를
# 사용자가 기대하므로, 메뉴 진입 시 매번 functions.sh 의 현재 builddate 로
# 갱신한다(예전의 "최초 1회만 기록" 방식은 재빌드해도 날짜가 안 바뀌어
# 오해를 샀다 - 실기 확인).
# ${builddate:-unknown}: builddate 변수 자체가 아직 없던 구버전 functions.sh
# 와 짝을 이루는 과도기적인 경우에도 set -u 로 메뉴가 죽지 않도록 방어.
CONFIG_BUILDDATE="${builddate:-unknown}"
writeConfigKey "general" "builddate" "${CONFIG_BUILDDATE}"

# SSD 캐시 패널 레이아웃은 선택하지 않은 기존 설정에도 기본값을 명시적으로
# 저장해, 메뉴 라벨과 실제 user_config.json 값이 항상 일치하게 한다.
if [ -z "${SSDBAY}" ]; then
    SSDBAY="1X1"
    writeConfigKey "general" "ssdbay" "${SSDBAY}"
fi

# 시스템 DMI 필드는 BIOS 기본 문자열인 경우가 많아, 실물 메인보드를 식별할 때는
# board_vendor와 board_name을 사용한다. 하드웨어가 바뀌었을 수 있으므로 메뉴
# 진입 때마다 현재 값을 읽어 general.board를 생성 또는 갱신한다.
BOARD_VENDOR=$(cat /sys/class/dmi/id/board_vendor 2>/dev/null)
BOARD_NAME=$(cat /sys/class/dmi/id/board_name 2>/dev/null)
if [ -n "${BOARD_VENDOR}" ] && [ -n "${BOARD_NAME}" ]; then
    CONFIG_BOARD="${BOARD_VENDOR}, ${BOARD_NAME}"
elif [ -n "${BOARD_VENDOR}" ]; then
    CONFIG_BOARD="${BOARD_VENDOR}"
else
    CONFIG_BOARD="${BOARD_NAME:-Unknown board}"
fi
writeConfigKey "general" "board" "${CONFIG_BOARD}"

if [ -z "${KEYMAP}" ]; then
    LAYOUT="qwerty"
    KEYMAP="us"
    writeConfigKey "general" "layout" "${LAYOUT}"
    writeConfigKey "general" "keymap" "${KEYMAP}"
fi

if [ -z "${I915MODE}" ]; then
    I915MODE="1"
    writeConfigKey "general" "i915mode" "${I915MODE}"
fi

if [ -z "${DMPM}" ]; then
    DMPM="DDSML"
    writeConfigKey "general" "devmod" "${DMPM}"          
fi

if [ "${BUS}" = "mmc"  ]; then
    DMPM="EUDEV"
    writeConfigKey "general" "devmod" "${DMPM}"          
fi

if [ -z "${NVMES}" ]; then
    NVMES="false"
    writeConfigKey "general" "nvmesystem" "${NVMES}"
fi

if [ -z "${VMTOOLS}" ]; then
    VMTOOLS="false"
    writeConfigKey "general" "vmtools-qemuga" "${VMTOOLS}"
fi

if [ -z "${SANMANAGER_REPAIR}" ]; then
    SANMANAGER_REPAIR="false"
    writeConfigKey "general" "sanmanager-repair" "${SANMANAGER_REPAIR}"
fi

if [ -z "${SYNO_MODULE_RESTORE}" ]; then
    SYNO_MODULE_RESTORE="false"
    writeConfigKey "general" "synology_module_restore" "false"
fi

# nvidiaMenu(최상위 g) 의 설정을 다른 항목들과 같은 방식으로
# 전역변수화 + general.* 영구저장한다. 이전 버전은 .nvidia_driver /
# .nvidia_ffmpeg 를 writeConfigKey 컨벤션과 다르게 최상위(top-level)에
# 저장했다 - general 쪽이 비어 있고 구 최상위 키가 남아있으면 옮기고
# 구 키는 지운다(실기 box 152 에서 nvidia_driver=580.173.02,
# nvidia_ffmpeg=true 로 이렇게 저장돼 있던 것 확인).
NVIDIA_DRIVER=$(readConfigKey "general" "nvidia_driver")
if [ -z "${NVIDIA_DRIVER}" ]; then
    _legacy_nvd=$(jq -r '.nvidia_driver // empty' "${userconfigfile}" 2>/dev/null)
    if [ -n "${_legacy_nvd}" ]; then
        NVIDIA_DRIVER="${_legacy_nvd}"
        writeConfigKey "general" "nvidia_driver" "${NVIDIA_DRIVER}"
        jsonfile=$(jq 'del(.nvidia_driver)' "${userconfigfile}") && echo -E "${jsonfile}" | jq . > "${userconfigfile}"
    fi
fi

NVIDIA_FLAVOR=$(readConfigKey "general" "nvidia_flavor")
case "${NVIDIA_FLAVOR}" in
    open|proprietary) ;;
    *) NVIDIA_FLAVOR="proprietary"; writeConfigKey "general" "nvidia_flavor" "${NVIDIA_FLAVOR}" ;;
esac

NVIDIA_FFMPEG=$(readConfigKey "general" "nvidia_ffmpeg")
if [ -z "${NVIDIA_FFMPEG}" ]; then
    _legacy_nvf=$(jq -r '.nvidia_ffmpeg // empty' "${userconfigfile}" 2>/dev/null)
    if [ -n "${_legacy_nvf}" ]; then
        NVIDIA_FFMPEG="${_legacy_nvf}"
    else
        NVIDIA_FFMPEG="false"
    fi
    writeConfigKey "general" "nvidia_ffmpeg" "${NVIDIA_FFMPEG}"
    jsonfile=$(jq 'del(.nvidia_ffmpeg)' "${userconfigfile}") && echo -E "${jsonfile}" | jq . > "${userconfigfile}"
fi

# Docker(Container Manager)용 NVIDIA 컨테이너 런타임 SPK. 기본 off.
# 켜면 DSM 부팅 후 애드온이 드라이버 활성화를 확인하고 SPK를 설치한다.
NVIDIA_CR=$(readConfigKey "general" "nvidia_container_runtime")
if [ -z "${NVIDIA_CR}" ]; then
    NVIDIA_CR="false"
    writeConfigKey "general" "nvidia_container_runtime" "${NVIDIA_CR}"
fi

# NVIDIA 애드온의 enable/disable 은 다른 general.* 값들과 성격이 다르다.
# bay/VMTOOLS/NVMES 는 user_config.json 이 유일한 소비처라 저장값이 곧
# 진실이지만, 이 항목의 실제 소비처는 bundled-exts.json 이다 - 빌드(my())
# 가 "현재 bundled-exts 에는 있고 GitHub 기본값에는 없는 키" 를 골라
# merged-addons.json 으로 캡처한 뒤 재적용하기 때문에, 그 파일에 키가
# 없으면 general.nvidia_enabled 가 무엇이든 빌드에서 그냥 누락된다.
#
# 그래서 bundled-exts.json 을 진실의 원천으로 삼고 general.nvidia_enabled
# 는 표시용 거울값으로 매 실행마다 재동기화한다. 한때 이 재계산을
# "다른 항목과 컨벤션이 다르다" 는 이유로 제거했는데, 그게 사실은 두
# 파일의 드리프트를 자동 치유하던 안전장치였다 - 제거하자 box 152 에서
# general.nvidia_enabled=true 인데 bundled-exts 에는 키가 없어
# merged-addons.json 이 {} 가 되고 빌드에서 애드온이 통째로 빠지는 상태가
# 고착됐다.
NVIDIA_ENABLED_SAVED=$(readConfigKey "general" "nvidia_enabled")
NVIDIA_ENABLED=$(jq -r 'if has("nvidiadriver") then "true" else "false" end' ~/redpill-load/bundled-exts.json 2>/dev/null)
[ -z "${NVIDIA_ENABLED}" ] && NVIDIA_ENABLED="false"
# 자동 복구: 사용자가 메뉴에서 ENABLED 로 켜둔 기록(general.nvidia_enabled)
# 이 있는데 bundled-exts.json 에 키가 없다면 위와 같은 드리프트 상태다.
# 사용자의 의도는 "켜둔 것" 이므로 파일 쪽을 사용자 의도에 맞춘다.
if [ "${NVIDIA_ENABLED_SAVED}" = "true" ] && [ "${NVIDIA_ENABLED}" != "true" ]; then
    add-addons "nvidiadriver"
    NVIDIA_ENABLED="true"
fi
writeConfigKey "general" "nvidia_enabled" "${NVIDIA_ENABLED}"
unset NVIDIA_ENABLED_SAVED

[ "${NVMES}" = "false" ] && BLOCK_DDSML="N" || BLOCK_DDSML="Y"

# FIX FRIEND, No Jot Mode
LDRMODE="FRIEND"
writeConfigKey "general" "loadermode" "${LDRMODE}"   

if [ -z "${MDLNAME}" ]; then
    MDLNAME="all-modules"
    writeConfigKey "general" "modulename" "${MDLNAME}"          
fi

if [ -z "${MLMETHOD}" ]; then
    MLMETHOD="IML"
    writeConfigKey "general" "mlmethod" "${MLMETHOD}"          
fi

if [ -z "${TCB}" ]; then
    TCB="true"
    writeConfigKey "general" "tcbautoupd" "${TCB}"          
fi

if [ -z "${FKC}" ]; then
    FKC="true"
    writeConfigKey "general" "friendautoupd" "${FKC}"
fi

PREVENT_INIT=$(readConfigKey "general" "prevent_init")
if [ -z "${PREVENT_INIT}" ]; then
    PREVENT_INIT="OFF"
    writeConfigKey "general" "prevent_init" "${PREVENT_INIT}"
fi

lcode=$(echo $ucode | cut -c 4-)
BLOCK_EUDEV="N"
BLOCK_DDSML="N"

# for test gettext
#path_i="/usr/local/share/locale/ko_KR/LC_MESSAGES"
#sudo mkdir -p "${path_i}"
#cat "tcrp.po"
#msgfmt "tcrp.po" -o "tcrp.mo"
#sudo cp -vf "tcrp.mo" "${path_i}/tcrp.mo"


###############################################################################
# Mounts backtitle dynamically
function backtitle() {
  BACKTITLE="TCRP-mshell ${VERSION}"
  BACKTITLE+=" ${DMPM}"
  BACKTITLE+=" ${ucode}"
  BACKTITLE+=" ${LDRMODE}"
  BACKTITLE+=" ${MDLNAME}"
  BACKTITLE+=" ${MLMETHOD}"
  
  [ -n "${MODEL}" ] && BACKTITLE+=" ${MODEL}" || BACKTITLE+=" (no model)"
  [ -n "${BUILD}" ] && BACKTITLE+=" ${BUILD}" || BACKTITLE+=" (no build)"
  [ -n "${SN}" ] && BACKTITLE+=" ${SN}" || BACKTITLE+=" (no SN)"
  [ -n "${IP}" ] && BACKTITLE+=" ${IP}" || BACKTITLE+=" (no IP)"

  for i in 1 2 3 4 5 6 7 8; do
    varname="MACADDR${i}"
    [[ -n "${!varname}" && "${!varname}" != "null" ]] && BACKTITLE+=" ${!varname}"
  done
  
  # 모델에 지정된 저장소 패널 크기를 표시한다.
  [ -n "${bay}" ] && BACKTITLE+=" (${bay})" || BACKTITLE+=" (no panel size)"
  echo ${BACKTITLE}
}

###############################################################################
# identify usb's pid vid
function usbidentify() {

    checkmachine

    if [ "$MACHINE" = "VIRTUAL" ] && [ "$HYPERVISOR" = "VMware" ]; then
        echo "Running on VMware, no need to set USB VID and PID, you should SATA shim instead"
    elif [ "$MACHINE" = "VIRTUAL" ] && [ "$HYPERVISOR" = "KVM" ]; then
        echo "Running on Proxmox/QEMU(KVM), If you are using USB shim, VID 0x46f4 and PID 0x0001 should work for you"
        vendorid="0x46f4"
        productid="0x0001"
        echo "Vendor ID : $vendorid Product ID : $productid"
        # Always use the shared extra_cmdline writer.  Besides changing the
        # JSON value it synchronizes general.usb_line, which is the cmdline
        # template consumed by the loader build.
        writeConfigKey "extra_cmdline" "pid" "${productid}"
        writeConfigKey "extra_cmdline" "vid" "${vendorid}"
        sync_part_config
    else            

        lsusb -v 2>&1 | grep -B 33 -A 1 SCSI >/tmp/lsusb.out

        usblist=$(grep -B 33 -A 1 SCSI /tmp/lsusb.out)
        vendorid=$(grep -B 33 -A 1 SCSI /tmp/lsusb.out | grep -i idVendor | awk '{print $2}')
        productid=$(grep -B 33 -A 1 SCSI /tmp/lsusb.out | grep -i idProduct | awk '{print $2}')

        if [ $(echo $vendorid | wc -w) -gt 1 ]; then
            echo "Found more than one USB disk devices."
        echo "Please leave it to the FRIEND kernel." 
            echo "Automatically obtains the VID/PID of the required bootloader USB."
        rm /tmp/lsusb.out
        else
            usbdevice="$(grep iManufacturer /tmp/lsusb.out | awk '{print $3}') $(grep iProduct /tmp/lsusb.out | awk '{print $3}') SerialNumber: $(grep iSerial /tmp/lsusb.out | awk '{print $3}')"
            if [ -n "$usbdevice" ] && [ -n "$vendorid" ] && [ -n "$productid" ]; then
                echo "Found $usbdevice"
                echo "Vendor ID : $vendorid Product ID : $productid"
                # Keep extra_cmdline and general.usb_line in sync here too;
                # the physical USB discovery path must behave exactly like
                # the KVM/Proxmox path above.
                writeConfigKey "extra_cmdline" "pid" "${productid}"
                writeConfigKey "extra_cmdline" "vid" "${vendorid}"
                sync_part_config
            else
                echo "Sorry, no usb disk could be identified"
                rm /tmp/lsusb.out
            fi
        fi
    fi      
}

###############################################################################
# Shows available between DDSML and EUDEV
function seleudev() {
  
  eval "MSG27=\"\${MSG${tz}27}\""
  eval "MSG26=\"\${MSG${tz}26}\""
  eval "MSG40=\"\${MSG${tz}40}\""

  checkforsas

  if [ "${BLOCK_DDSML}" = "Y" ] || [ "${BUS}" = "mmc" ] || echo ${kver5explatforms} | grep -qw ${platform} || [[ "${platform}" == *"(DT)"* ]]; then
    menu_options=("e" "${MSG26}" "f" "${MSG40}")
  elif [ ${BLOCK_EUDEV} = "Y" ]; then  
    menu_options=("d" "${MSG27}" "f" "${MSG40}")
  else
    menu_options=("d" "${MSG27}" "e" "${MSG26}" "f" "${MSG40}")
  fi

  while true; do
    dialog --clear --backtitle "`backtitle`" \
      --menu "Choose a option" 0 0 $(dlgmenuheight $((${#menu_options[@]}/2))) \
      "${menu_options[@]}" \
      2>${TMP_PATH}/resp
    [ $? -ne 0 ] && return
    resp=$(<${TMP_PATH}/resp)
    [ -z "${resp}" ] && return
    if [ "${resp}" = "d" ]; then
      DMPM="DDSML"
      break
    elif [ "${resp}" = "e" ]; then
      DMPM="EUDEV"
      break
    elif [ "${resp}" = "f" ]; then
      DMPM="DDSML+EUDEV"
      break
    fi
  done

  del-addon "eudev"
  del-addon "ddsml"
  if [ "${DMPM}" = "DDSML" ]; then
      add-addons "ddsml"
  elif [ "${DMPM}" = "EUDEV" ]; then
      add-addons "eudev"
  elif [ "${DMPM}" = "DDSML+EUDEV" ]; then
      add-addons "ddsml"
      add-addons "eudev"
  fi
  
  #curl -kL# https://raw.githubusercontent.com/PeterSuh-Q3/redpill-load/master/bundled-exts.json -o /home/tc/redpill-load/bundled-exts.json
  sudo rm -rf /home/tc/redpill-load/custom/extensions/ddsml
  sudo rm -rf /home/tc/redpill-load/custom/extensions/eudev
  writeConfigKey "general" "devmod" "${DMPM}"
  notify_config_saved rebuild

}

function resolveLiveKver() {
    local result
    mshellLoadDsmResolver || return $?
    result=$(mshellDsmResolve identity "$(readConfigKey general model)" "$(readConfigKey general version)") || return $?
    printf '%s' "$result" | jq -r '.target.kernel + "|" + .target.platform'
}

# Return a rejected all-modules catalog entry only for the precise detour case:
# BMI2 is its sole rejection reason, and the target is DSM 7.3/7.4 on kernel 5.
function mshellDetourBmi2ModeCandidate() {
    local model="$1" release="$2" mode="$3" options
    case "${mode}" in all-modules:PML|custom-modules:PML) ;; *) return 1 ;; esac
    options=$(mshellDsmResolve options "${model}" "${release}") || return 1
    if [ "${mode}" = "all-modules:PML" ]; then
        mshellDsmDetourBmi2Candidate "${model}" "${release}" "${mode}" "${options}"
        return $?
    fi
    # custom-modules:PML stays on its resolver-approved kernel route.
    printf '%s' "${options}" | jq -ce --arg id "${mode}" '
        select(.target.kernel|startswith("5."))
        | select(.target.legacy_version|startswith("7.3") or startswith("7.4"))
        | [.allowed_modes[] | select(.id==$id)]
        | if length==1 then .[0] else empty end' 2>/dev/null
}

# The production helper keeps the detour allowlist narrow for non-menu callers.
# In the interactive menu, allow every platform present in the published
# detour-kernel set; fetchDetourBmi2Asset() still verifies the exact model,
# platform, DSM release, kernel, and SHA-256 before the build can proceed.
function mshellDsmDetourBmi2Candidate() {
    local model="$1" release="$2" mode="$3" options="${4:-}"
    [ "${mode}" = "all-modules:PML" ] || return 1
    [ -n "${options}" ] || options=$(mshellDsmResolve options "${model}" "${release}") || return $?
    printf '%s' "${options}" | jq -ce --arg id "${mode}" '
        select(.target.kernel|startswith("5."))
        | select(.target.platform|IN("epyc7002","epyc7003","icelaked","v1000nk","r1000nk","geminilakenk"))
        | select(.target.legacy_version|startswith("7.3") or startswith("7.4"))
        | [.rejected_modes[] | select(.id==$id and (.cpu_flags|index("bmi2")!=null)
            and (.reasons|length)==1 and .reasons[0].code=="CPU_FEATURE_MISSING")]
        | if length==1 then .[0] else empty end' 2>/dev/null
}

function mshellDsmAvailableModes() {
    local model="$1" release="$2" result candidate_all_pml candidate_custom_pml
    local mode
    local -a regular_modes=() custom_modes=()
    result=$(mshellDsmResolve options "${model}" "${release}") || return $?

    # Prefer all-modules:PML, then custom-modules:PML. This exception is shown
    # only when all-modules is rejected solely for missing BMI2. IML is hidden.
    candidate_all_pml=$(mshellDetourBmi2ModeCandidate "${model}" "${release}" all-modules:PML) || candidate_all_pml=""
    if [ -z "${candidate_all_pml}" ]; then
        printf '%s' "${result}" | jq -r '.allowed_modes[].id'
        return 0
    fi
    candidate_custom_pml=$(mshellDetourBmi2ModeCandidate "${model}" "${release}" custom-modules:PML) || candidate_custom_pml=""

    # Prefer all-modules:PML, then custom-modules:PML. The custom choice keeps
    # its regular kernel route; other resolver-approved modes remain available.
    [ -n "${candidate_all_pml}" ] && printf '%s' "${candidate_all_pml}" | jq -r '.id'
    [ -n "${candidate_custom_pml}" ] && printf '%s' "${candidate_custom_pml}" | jq -r '.id'
    while IFS= read -r mode; do
        case "${mode}" in all-modules:IML|all-modules:PML|custom-modules:PML) continue ;; esac
        case "${mode}" in
            custom-modules:*) custom_modes+=("${mode}") ;;
            *) regular_modes+=("${mode}") ;;
        esac
    done < <(printf '%s' "${result}" | jq -r '.allowed_modes[].id')
    for mode in "${regular_modes[@]}"; do printf '%s\n' "${mode}"; done
    for mode in "${custom_modes[@]}"; do printf '%s\n' "${mode}"; done
}

# Ordinary selections use standard validation. The detour exception wraps only
# the resolver's exact BMI2-rejected entry as selected_mode; recipe data remains
# catalog sourced.
function mshellDsmSelectionResult() {
    local result options candidate rc
    if result=$(mshellDsmValidate "$1" "$2" "$3" "$4" 2>/dev/null); then
        printf '%s\n' "${result}"
        return 0
    else
        rc=$?
    fi
    candidate=$(mshellDetourBmi2ModeCandidate "$1" "$2" "$3:$4") || return "${rc}"
    options=$(mshellDsmResolve options "$1" "$2") || return $?
    printf '%s' "${options}" | jq --argjson selected "${candidate}" \
        '. + {selected_mode:$selected} | del(.allowed_modes,.rejected_modes)'
}

# Read-only validation: never silently substitute an unsupported module pack.
function checkAndResetModuleName() {
    mshellLoadDsmResolver || return $?
    mshellDsmSelectionResult "$(readConfigKey general model)" "$(readConfigKey general version)" \
        "$(readConfigKey general modulename)" "$(readConfigKey general mlmethod)" >/dev/null
}

function selectldrmode() {
    local result mode resp
    local -a menu_options=()
    mshellLoadDsmResolver || return $?
    result=$(mshellDsmResolve options "$(readConfigKey general model)" "$(readConfigKey general version)") || return $?
    while IFS= read -r mode; do
        menu_options+=("$mode" "$mode")
    done < <(mshellDsmAvailableModes "$(readConfigKey general model)" "$(readConfigKey general version)")
    if [ "${#menu_options[@]}" -eq 0 ]; then
        dialog --msgbox "No supported module mode for this target CPU/release." 8 70
        return 5
    fi
    dialog --clear --backtitle "$(backtitle)" --menu "Choose module mode" 0 0 \
        "$(dlgmenuheight $((${#menu_options[@]}/2)))" "${menu_options[@]}" 2>"${TMP_PATH}/resp" || return 1
    resp=$(<"${TMP_PATH}/resp")
    mshellDsmSelectionResult "$(readConfigKey general model)" "$(readConfigKey general version)" \
        "${resp%:*}" "${resp##*:}" >/dev/null || return $?
    MDLNAME="${resp%:*}"; MLMETHOD="${resp##*:}"
    mshellSaveDsmSelection "$(readConfigKey general model)" "$(readConfigKey general version)" "$MDLNAME" "$MLMETHOD" || return $?
    notify_config_saved rebuild
}

# Commit related selection fields together; build validation remains authoritative.
function mshellSaveDsmSelection() {
    local result tmp previous
    previous=$(cat "$userconfigfile") || return 6
    result=$(mshellDsmSelectionResult "$1" "$2" "$3" "$4") || return $?
    tmp=$(mktemp "${userconfigfile}.resolver.XXXXXX") || return 6
    jq --arg model "$1" --arg version "$2" --arg module "$3" --arg method "$4" \
       --arg kernel "$(printf '%s' "$result" | jq -r '.target.kernel')" \
       --arg platform "$(printf '%s' "$result" | jq -r '.target.platform')" \
       '.general += {model:$model,version:$version,modulename:$module,mlmethod:$method,kver:$kernel,resolver_platform:$platform}' \
       "$userconfigfile" > "$tmp" && write_user_config_json "$userconfigfile" "$(cat "$tmp")"
    local rc=$?
    rm -f "$tmp"
    [ "$rc" -eq 0 ] || return "$rc"
    if ! syncBundledExtsModule "$3"; then
        write_user_config_json "$userconfigfile" "$previous"
        return 6
    fi
}

# bundled-exts.json 의 *-modules 키를 ${1} 로 통일한다.
# selectldrmode() 와 functions_t.sh::my() 양쪽에서 호출해 두 경로의 동작을 일치시킨다.
function syncBundledExtsModule() {
  local mdlname="${1}"
  local bex="/home/tc/redpill-load/bundled-exts.json"
  [ -f "${bex}" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  local mdlurl
  case "${mdlname}" in
    all-modules)    mdlurl="https://raw.githubusercontent.com/PeterSuh-Q3/tcrp-modules/main/all-modules/rpext-index.json" ;;
    custom-modules) mdlurl="https://raw.githubusercontent.com/PeterSuh-Q3/tcrp-modules/main/custom-modules/rpext-index.json" ;;
    anodrm-modules)  mdlurl="https://raw.githubusercontent.com/PeterSuh-Q3/tcrp-modules/main/anodrm-modules/rpext-index.json" ;;
    *) return 0 ;;
  esac
  local tmp
  tmp=$(jq --arg name "${mdlname}" --arg url "${mdlurl}" '
      del(.["all-modules"])
    | del(.["custom-modules"])
    | del(.["anodrm-modules"])
    | . + {($name): $url}
  ' "${bex}") && echo "${tmp}" | jq . > "${bex}"
}

###############################################################################
# Shows available dsm verwsion 
function selectversion () {
    local result release selected mode method candidate label
    local -a menu_items=()
    mshellLoadDsmResolver || return $?
    result=$(mshellDsmResolve list "$MODEL") || return $?
    while IFS=$'\t' read -r release label; do
        menu_items+=("$release" "$label")
    done < <(printf '%s' "$result" | jq -r '.targets[:12][] | [.target.version, (if .target.test_build == true then .target.version + " [PHYSICAL TEST]" else .target.version end)] | @tsv')
    if [ "${#menu_items[@]}" -eq 0 ]; then
        dialog --msgbox "No selectable DSM release for this model and target CPU." 8 70
        return 5
    fi
    dialog --clear --backtitle "$(backtitle)" --menu "Choose DSM version" 0 0 \
        "$(dlgmenuheight $((${#menu_items[@]}/2)))" "${menu_items[@]}" 2>"${TMP_PATH}/resp" || return 1
    selected=$(<"${TMP_PATH}/resp")
    mode="$(readConfigKey general modulename):$(readConfigKey general mlmethod)"
    if { [ "${mode%:*}" = "all-modules" ] || [ "${mode%:*}" = "custom-modules" ]; }; then
        candidate=$(mshellDetourBmi2ModeCandidate "$MODEL" "$selected" "${mode%:*}:PML") || candidate=""
        [ -n "${candidate}" ] && mode="${mode%:*}:PML"
    fi
    # Choosing a new release may require an explicit new mode selection.
    result=$(mshellDsmResolve options "$MODEL" "$selected") || return $?
    if ! printf '%s' "$result" | jq -e --arg mode "$mode" '.allowed_modes|any(.id==$mode)' >/dev/null && \
       ! mshellDetourBmi2ModeCandidate "$MODEL" "$selected" "$mode" >/dev/null 2>&1; then
        menu_items=()
        while IFS= read -r mode; do menu_items+=("$mode" "$mode"); done < <(mshellDsmAvailableModes "$MODEL" "$selected")
        dialog --menu "Choose a compatible module mode" 0 0 4 "${menu_items[@]}" 2>"${TMP_PATH}/resp" || return 1
        mode=$(<"${TMP_PATH}/resp")
    fi
    mshellSaveDsmSelection "$MODEL" "$selected" "${mode%:*}" "${mode##*:}" || return $?
    BUILD="$selected"; MDLNAME="${mode%:*}"; MLMETHOD="${mode##*:}"
}

# Reconcile a persisted module choice against the CPU that is actually running
# the loader before the first main-menu frame is drawn. In particular, do not
# leave all-modules as the displayed/default choice when the CPU is known to
# lack BMI2 and the selected catalog mode requires it. This changes only the
# module pack/method for the saved DSM target; it never silently changes DSM
# model or version.
function autoCorrectBmi2ModuleMode() {
    local result current_mode bmi2_missing fallback old_module old_method
    [ -n "${MODEL:-}" ] && [ -n "${BUILD:-}" ] || return 0
    mshellLoadDsmResolver || return 0

    local detour_pml
    detour_pml=$(mshellDetourBmi2ModeCandidate "${MODEL}" "${BUILD}" all-modules:PML) || detour_pml=""
    # Prefer the verified all-modules:PML detour on a BMI2-lacking CPU, even
    # when the previous session saved a different module pack.
    if [ -n "${detour_pml}" ]; then
        if [ "${SYNO_MODULE_RESTORE:-false}" = "true" ]; then
            SYNO_MODULE_RESTORE="false"
            writeConfigKey "general" "synology_module_restore" "false"
            echo "[detourbmi2] Disabled Synology U0 module recovery for this build."
        fi
        old_module="${MDLNAME:-all-modules}"
        old_method="${MLMETHOD:-IML}"
        if { [ "${old_module}" != "all-modules" ] || [ "${old_method}" != "PML" ]; } && \
           mshellSaveDsmSelection "${MODEL}" "${BUILD}" all-modules PML; then
            MDLNAME="all-modules"
            MLMETHOD="PML"
            printf '[BMI2] CPU lacks BMI2; selected all-modules:PML with the detour kernel profile.\n'
        fi
        return 0
    fi

    current_mode="${MDLNAME:-all-modules}:${MLMETHOD:-IML}"
    result=$(mshellDsmResolve options "${MODEL}" "${BUILD}") || return 0
    if printf '%s' "${result}" | jq -e --arg mode "${current_mode}" \
        '.allowed_modes | any(.id == $mode)' >/dev/null 2>&1; then
        return 0
    fi

    # Only auto-switch for a confirmed missing BMI2 requirement. Other
    # incompatibilities (unknown CPU data, missing recipe, etc.) must not be
    # disguised as a BMI2 fallback.
    bmi2_missing=$(printf '%s' "${result}" | jq -r --arg mode "${current_mode}" '
        [.rejected_modes[] | select(.id == $mode and (.cpu_flags | index("bmi2") != null))
         | .reasons[]? | select(.code == "CPU_FEATURE_MISSING")] | length')
    [ "${bmi2_missing:-0}" -gt 0 ] || return 0

    # Prefer the BMI2-free custom module pack, choosing PML when the catalog
    # exposes it (the current supported fallback for the affected targets).
    fallback=$(printf '%s' "${result}" | jq -r '
        ([.allowed_modes[] | select(.module == "custom-modules" and .method == "PML")] +
         [.allowed_modes[] | select(.module == "custom-modules")]) | .[0].id // empty')
    [ -n "${fallback}" ] || return 0

    old_module="${MDLNAME:-all-modules}"
    old_method="${MLMETHOD:-IML}"
    if mshellSaveDsmSelection "${MODEL}" "${BUILD}" "${fallback%:*}" "${fallback##*:}"; then
        MDLNAME="${fallback%:*}"
        MLMETHOD="${fallback##*:}"
        printf '[BMI2] CPU lacks BMI2; changed module mode %s:%s -> %s:%s before showing the loader menu.\n' \
            "${old_module}" "${old_method}" "${MDLNAME}" "${MLMETHOD}"
    fi
}

###############################################################################
# Shows available models to user choose one
function modelMenu() {
  # MODEL → Version → SN → MAC is the baseline loader-build wizard.  Do not
  # emit save-result dialogs here even though model selection persists several
  # related defaults; the following build step is mandatory by design.

  # Set the path for the models.json file
  MODELS_JSON="/home/tc/models.json"
  
  # Define platform groups
  M_GRP1="epyc7002 epyc7003ntb epyc7003 icelaked v1000nk r1000nk geminilakenk broadwellnk"
  M_GRP2="broadwell broadwellnkv2 broadwellntbap purley bromolow avoton braswell cedarview"
  M_GRP3="denverton"
  M_GRP4="apollolake"
  M_GRP5="r1000"
  M_GRP6="v1000"
  M_GRP7="geminilake"
  
  RESTRICT=1
  
  # Initialize the mdl file
  > "${TMP_PATH}/mdl"
  
  # Determine which platforms to use based on AFTERHASWELL
  if [ "${AFTERHASWELL}" == "OFF" ]; then
    platforms="${M_GRP1} ${M_GRP5} ${M_GRP6} ${M_GRP2}"
  else
    platforms="${M_GRP1} ${M_GRP4} ${M_GRP7} ${M_GRP5} ${M_GRP6} ${M_GRP3} ${M_GRP2}"
    RESTRICT=0
  fi
  
  # Extract models for each platform and add them to the mdl file
  for platform in $platforms; do
    models=$(jq -r ".$platform.models[]" "$MODELS_JSON" 2>/dev/null)
    if [ -n "$models" ]; then
      echo "$models" >> "${TMP_PATH}/mdl"
    fi
  done
  
  # Add restriction release option if RESTRICT is 1
  if [ ${RESTRICT} -eq 1 ]; then
    echo "Release-model-restriction" >> "${TMP_PATH}/mdl"
  fi
  
  # Create the final model list with suggestions
  > "${TMP_PATH}/mdl_final"
  line_number=1
  model_list=$(tail -n +$line_number "${TMP_PATH}/mdl")
  while read -r model; do
    suggestion=$(setSuggest $model)
    echo "$model \"\Zb$suggestion\Zn\"" >> "${TMP_PATH}/mdl_final"
  done <<< "$model_list"

  MSG00="${MSGZZ00}"
  
  #header="Supported Models for your Hardware (v = supported / + = need Addons)\n$(printf "\Zb%-16s\Zn \Zb%-15s\Zn \Zb%-5s\Zn \Zb%-5s\Zn \Zb%-5s\Zn \Zb%-10s\Zn \Zb%-12s\Zn" "Model" "Platform" "DT" "iGPU" "HBA" "M.2 Cache" "M.2 Volume")"
  
  # Display dialog for model selection
  dialog --backtitle "`backtitle`" --default-item "${MODEL}" --colors \
    --menu "${MSG00} [Except SA6400]\n" 0 0 $(dlgmenuheight $(wc -l < "${TMP_PATH}/mdl_final")) \
    --file "${TMP_PATH}/mdl_final" 2>${TMP_PATH}/resp
  
  # Check for dialog exit status
  [ $? -ne 0 ] && return
  resp=$(<${TMP_PATH}/resp)
  [ -z "${resp}" ] && return
  
  # Handle the case when "Release-model-restriction" is selected
  if [ "${resp}" = "Release-model-restriction" ]; then
    RESTRICT=0
    # Additional actions can be performed here if needed
  fi
    
  local previous_model="$MODEL"
  MODEL="$(<"${TMP_PATH}/resp")"
  if [ "$MODEL" = "Release-model-restriction" ]; then MODEL="$previous_model"; return; fi
  if ! selectversion; then MODEL="$previous_model"; return; fi
  setSuggest "$MODEL"
  resetNvidiaIfUnsupported

  if [ "${BLOCK_DDSML}" = "Y" ] || [ "${BUS}" = "mmc" ] || echo ${kver5explatforms} | grep -qw ${platform} || [[ "${platform}" == *"(DT)"* ]]; then
    if [ "$HBADETECT" = "ON" ]; then
        DMPM="DDSML+EUDEV"
    else
        DMPM="EUDEV"
    fi 
  else
    DMPM="DDSML"
  fi
  getip
  if [ "${R8168_YN}" = "Y" ] && echo "${kver5explatforms}" | grep -qw "${platform}"; then
    DMPM="DDSML+EUDEV"
  fi
  writeConfigKey "general" "devmod" "${DMPM}"
}

# Set Describe model-specific requirements or suggested hardware
function setSuggest() {

  case $1 in
    SA6400)      platform="epyc7002(DT)";bay="RACK_12_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
    FS6420)      platform="epyc7003(DT)";bay="RACK_24_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
    FS3420)      platform="icelaked(DT)";bay="RACK_20_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
    RS1626xs+)   platform="icelaked(DT)";bay="RACK_4_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
    RS3626xs)    platform="icelaked(DT)";bay="RACK_6_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
    RS4826xs+)   platform="icelaked(DT)";bay="RACK_8_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
    RS6426xs+)   platform="icelaked(DT)";bay="RACK_12_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
    DS925+)      platform="v1000nk(DT)";bay="TOWER_4_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
    DS925neo+)   platform="v1000nk(DT)";bay="TOWER_4_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
    DS1525+)     platform="v1000nk(DT)";bay="TOWER_4_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
    DS1525neo+)  platform="v1000nk(DT)";bay="TOWER_4_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
    DS1825+)     platform="v1000nk(DT)";bay="TOWER_4_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
    DS1825neo+)  platform="v1000nk(DT)";bay="TOWER_4_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
    DS725+)      platform="r1000nk(DT)";bay="TOWER_4_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
    DS725neo+)   platform="r1000nk(DT)";bay="TOWER_4_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
    DS425+)      platform="geminilakenk(DT)";bay="TOWER_4_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;    
    DS225+)      platform="geminilakenk(DT)";bay="TOWER_2_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;    
    FS200T)      platform="geminilakenk(DT)";bay="TOWER_2_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
    DS1019+)     platform="apollolake";bay="TOWER_5_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}17}\"";;
    DS620slim)   platform="apollolake";bay="TOWER_6_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}17}\"";;
    DS218+)      platform="apollolake";bay="TOWER_2_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}17}\"";;
    DS418play)   platform="apollolake";bay="TOWER_4_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}17}\"";;
    DS718+)      platform="apollolake";bay="TOWER_2_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}17}\"";;
    DS918+)      platform="apollolake";bay="TOWER_4_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}17}\"";;
    DS1520+)     platform="geminilake(DT)";bay="TOWER_5_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}17}\"";;    
    DS220+)      platform="geminilake(DT)";bay="TOWER_2_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}17}\"";;
    DS224+)      platform="geminilake(DT)";bay="TOWER_2_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}17}\"";;
    DS420+)      platform="geminilake(DT)";bay="TOWER_4_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}17}\"";;
    DS423+)      platform="geminilake(DT)";bay="TOWER_4_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}17}\"";;    
    DS720+)      platform="geminilake(DT)";bay="TOWER_2_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}17}\"";;    
    DS920+)      platform="geminilake(DT)";bay="TOWER_4_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}17}\"";;    
    DVA1622)     platform="geminilake(DT)";bay="TOWER_2_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}17}, \${MSG${tz}21}\"";;
    DS1621xs+)   platform="broadwellnk";bay="TOWER_6_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    DS3622xs+)   platform="broadwellnk";bay="TOWER_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    FS3600)      platform="broadwellnk";bay="RACK_24_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    RS1619xs+)   platform="broadwellnk";bay="RACK_4_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    RS3621RPxs)  platform="broadwellnk";bay="RACK_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    RS3621xs+)   platform="broadwellnk";bay="RACK_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    RS4021xs+)   platform="broadwellnk";bay="RACK_16_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    SA3400)      platform="broadwellnk";bay="RACK_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    SA3600)      platform="broadwellnk";bay="RACK_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    DS3018xs)    platform="broadwellnk";bay="TOWER_6_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    FS1018)      platform="broadwellnk";bay="TOWER_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    DS1522+)     platform="r1000(DT)";bay="TOWER_5_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}20}\"";;    
    DS723+)      platform="r1000(DT)";bay="TOWER_2_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}20}\"";;
    DS923+)      platform="r1000(DT)";bay="TOWER_4_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}20}\"";;
    RS422+)      platform="r1000(DT)";bay="RACK_4_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}20}\"";;
    DS1621+)     platform="v1000(DT)";bay="TOWER_6_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;    
    DS1821+)     platform="v1000(DT)";bay="TOWER_8_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    DS1823xs+)   platform="v1000(DT)";bay="TOWER_8_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;            
    DS2422+)     platform="v1000(DT)";bay="TOWER_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;    
    FS2500)      platform="v1000(DT)";bay="RACK_12_Bay_2";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS1221+)     platform="v1000(DT)";bay="RACK_8_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;    
    RS1221RP+)   platform="v1000(DT)";bay="RACK_8_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;    
    RS2421+)     platform="v1000(DT)";bay="RACK_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS2421RP+)   platform="v1000(DT)";bay="RACK_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";; 
    RS2423+)     platform="v1000(DT)";bay="RACK_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;        
    RS2423RP+)   platform="v1000(DT)";bay="RACK_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS2821RP+)   platform="v1000(DT)";bay="RACK_16_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS822+)      platform="v1000(DT)";bay="RACK_4_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS822RP+)    platform="v1000(DT)";bay="RACK_4_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    DS1819+)     platform="denverton";bay="TOWER_8_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}23}, \${MSG${tz}25}, \${MSG${tz}21}\"";;
    DS2419+)     platform="denverton";bay="TOWER_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}23}, \${MSG${tz}25}, \${MSG${tz}21}\"";;  
    DS2419+II)   platform="denverton";bay="TOWER_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}23}, \${MSG${tz}25}, \${MSG${tz}21}\"";;
    DVA3219)     platform="denverton";bay="TOWER_4_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}23}, \${MSG${tz}25}, \${MSG${tz}21}\"";;    
    DVA3221)     platform="denverton";bay="TOWER_4_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}23}, \${MSG${tz}24}, \${MSG${tz}21}\"";; 
    DVA7400)     platform="v1000nk(DT)";bay="RACK_12_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}199}, \${MSG${tz}21}\"";;
    RS1226+)     platform="v1000nk(DT)";bay="RACK_8_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
    RS1226RP+)   platform="v1000nk(DT)";bay="RACK_8_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
    RS2423RP+II) platform="v1000nk(DT)";bay="RACK_12_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
    RS2825RP+)   platform="v1000nk(DT)";bay="RACK_16_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
    RS826+)      platform="v1000nk(DT)";bay="RACK_4_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
    RS826RP+)    platform="v1000nk(DT)";bay="RACK_4_Bay";mcpu="KERNEL 5.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
    RS820+)      platform="denverton";bay="RACK_4_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}23}, \${MSG${tz}24}, \${MSG${tz}21}\"";;
    RS820RP+)    platform="denverton";bay="RACK_4_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}23}, \${MSG${tz}24}, \${MSG${tz}21}\"";;
    DS1618+)     platform="denverton";bay="TOWER_6_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}23}, \${MSG${tz}25}, \${MSG${tz}21}\"";;
    RS2418+)     platform="denverton";bay="RACK_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}23}, \${MSG${tz}24}, \${MSG${tz}21}\"";;
    RS2418RP+)   platform="denverton";bay="RACK_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}23}, \${MSG${tz}24}, \${MSG${tz}21}\"";;
    RS2818RP+)   platform="denverton";bay="RACK_16_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}23}, \${MSG${tz}24}, \${MSG${tz}21}\"";;
    RS3618xs)    platform="broadwell";bay="RACK_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    DS3617xs)    platform="broadwell";bay="TOWER_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    DS3617xsII)  platform="broadwell";bay="TOWER_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    FS2017)      platform="broadwell";bay="RACK_24_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    FS3400)      platform="broadwell";bay="RACK_24_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;    
    RS18017xs+)  platform="broadwell";bay="RACK_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    RS3617RPxs)  platform="broadwell";bay="RACK_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    RS3617xs+)   platform="broadwell";bay="RACK_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    RS4017xs+)   platform="broadwell";bay="RACK_16_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    FS3410)      platform="broadwellnkv2(DT)";bay="RACK_24_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    SA3410)      platform="broadwellnkv2(DT)";bay="RACK_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    SA3610)      platform="broadwellnkv2(DT)";bay="RACK_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    SA3200D)     platform="broadwellntbap";bay="RACK_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    SA3400D)     platform="broadwellntbap";bay="RACK_12_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    FS6400)      platform="purley(DT)";bay="RACK_24_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    HD6500)      platform="purley(DT)";bay="RACK_60_Bay";mcpu="KERNEL 4.4";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}16}\"";;
    DS1515+)     platform="avoton";bay="TOWER_5_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    DS1517+)     platform="avoton";bay="TOWER_5_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    DS1815+)     platform="avoton";bay="TOWER_8_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    DS1817+)     platform="avoton";bay="TOWER_8_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    DS2415+)     platform="avoton";bay="TOWER_12_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    DS415+)      platform="avoton";bay="TOWER_4_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS1219+)     platform="avoton";bay="RACK_8_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS2416+)     platform="avoton";bay="RACK_12_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS2416RP+)   platform="avoton";bay="RACK_12_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS815+)      platform="avoton";bay="RACK_4_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS815RP+)    platform="avoton";bay="RACK_4_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS818+)      platform="avoton";bay="RACK_8_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS818RP+)    platform="avoton";bay="RACK_8_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    DS713+)      platform="cedarview";bay="TOWER_2_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    DS1513+)     platform="cedarview";bay="TOWER_5_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    DS1813+)     platform="cedarview";bay="TOWER_8_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    DS2413+)     platform="cedarview";bay="TOWER_12_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS2414+)     platform="cedarview";bay="RACK_12_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS2414RP+)   platform="cedarview";bay="RACK_12_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS814+)      platform="cedarview";bay="RACK_4_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS814RP+)    platform="cedarview";bay="RACK_4_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    DS916+)      platform="braswell";bay="TOWER_4_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    DS716+)      platform="braswell";bay="TOWER_2_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    DS216+)      platform="braswell";bay="TOWER_2_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    DS416play)   platform="braswell";bay="TOWER_4_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    DS716+II)    platform="braswell";bay="TOWER_2_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    DS216+II)    platform="braswell";bay="TOWER_2_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    DS3615xs)    platform="bromolow";bay="TOWER_12_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RC18015xs+)  platform="bromolow";bay="RACK_12_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS10613xs+)  platform="bromolow";bay="RACK_12_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS18016xs+)  platform="bromolow";bay="RACK_12_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS3413xs+)   platform="bromolow";bay="RACK_12_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS3614rpxs)  platform="bromolow";bay="RACK_12_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS3614xs+)   platform="bromolow";bay="RACK_12_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS3614xs)    platform="bromolow";bay="RACK_12_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    RS3617xs)    platform="bromolow";bay="RACK_12_Bay";mcpu="KERNEL 3.10";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu}, \${MSG${tz}22}\"";;
    *)    platform="Any platform";bay="Any Bay";mcpu="KERNEL X.X";eval "desc=\"[${MODEL}]:${platform},${bay},${mcpu} \"";;
  esac

  #if [ $(echo ${platform} | grep "(DT)" | wc -l) -gt 0 ]; then
  #  eval "MSG00=\"\${MSG${tz}00}\""
  #else
  #  MSG00="\n"
  #fi  
  
  result="${desc}"
  echo "${platform} : ${bay} : ${mcpu}"
}

# Set Cache Panel Size. Values mirror ChangePanelSize's #X#.png template names.
function cachepanel() {
  local CACHESIZE="${SSDBAY:-1X1}"
  local CACHE_SIZES=(1X1 1X2 1X3 1X4 1X6 1X8 2X2 2X3 2X4 2X6 2X8 3X4 4X4)

  eval "MSG132=\"\${MSG${tz}132}\""

  # --no-items에서는 각 tag만 한 번씩 전달해야 한다. tag/description 쌍을
  # 넘기면 description도 tag로 취급돼 같은 레이아웃이 두 번 표시된다.
  dialog --backtitle "$(backtitle)" --default-item "${CACHESIZE}" --no-items \
    --menu "${MSG132}" 0 0 "$(dlgmenuheight "${#CACHE_SIZES[@]}")" \
    "${CACHE_SIZES[@]}" 2>"${TMP_PATH}/resp"
  [ $? -ne 0 ] && return
  CACHESIZE=$(<"${TMP_PATH}/resp")
  [ -z "${CACHESIZE}" ] && return

  SSDBAY="${CACHESIZE}"
  writeConfigKey "general" "ssdbay" "${SSDBAY}"
  notify_config_saved deferred
}

###############################################################################
# User-visible configuration-save result handling.
#
# writeConfigKey() is also used during menu startup for internal bookkeeping,
# so notifications deliberately live at completed user actions rather than in
# the generic writer.  Command-line actions use a small transaction: retain a
# pre-change snapshot, validate the synchronized config, and restore it if the
# new value is invalid.  The failure dialog contains the old and rejected JSON
# lines, allowing the user to see exactly what was rolled back.
CONFIG_CHANGE_SNAPSHOT=""
CONFIG_CHANGE_LABEL=""

function config_change_begin() {
  CONFIG_CHANGE_LABEL="$1"
  CONFIG_CHANGE_SNAPSHOT="${TMP_PATH}/user_config.before.$$"
  cp "${userconfigfile}" "${CONFIG_CHANGE_SNAPSHOT}" || {
    CONFIG_CHANGE_SNAPSHOT=""
    return 1
  }
}

function notify_config_saved() {
  local mode="$1" message
  case "${mode}" in
    now)      message="${MSGZZ192}" ;;
    cmdline)  message="${MSGZZ193}" ;;
    deferred) message="${MSGZZ194}" ;;
    rebuild)  message="${MSGZZ195}" ;;
    *) return 2 ;;
  esac
  dialog --clear --backtitle "`backtitle`" --msgbox "${message}" 0 0
}

function config_change_reject() {
  local validation_log="${TMP_PATH}/cmdline-validation.$$"
  local report="${TMP_PATH}/config-save-error.$$"
  local changes errors

  validate_loader_cmdline config >"${validation_log}" 2>&1
  errors=$(cat "${validation_log}" 2>/dev/null)
  changes=$(diff -u "${CONFIG_CHANGE_SNAPSHOT}" "${userconfigfile}" 2>/dev/null | \
    sed -n '/^[-+][[:space:]]*"/p' | sed 's/^-/Previous: /; s/^+/Rejected: /')
  [ -n "${changes}" ] || changes="${MSGZZ198}"

  # cp follows the P3 user_config.json symbolic link, unlike mv/redirection.
  cp "${CONFIG_CHANGE_SNAPSHOT}" "${userconfigfile}" && sync_part_config
  {
    printf '%s\n\n' "${MSGZZ196}"
    printf "${MSGZZ197}\n" "${changes}" "${errors}"
  } >"${report}"
  dialog --clear --backtitle "`backtitle`" --title "${MSGZZ196}" --textbox "${report}" 0 0
  rm -f "${validation_log}" "${report}" "${CONFIG_CHANGE_SNAPSHOT}"
  CONFIG_CHANGE_SNAPSHOT=""
  return 1
}

function config_change_finish() {
  local mode="$1"
  if [ "${mode}" = "cmdline" ] && ! validate_loader_cmdline config >/dev/null 2>&1; then
    config_change_reject
    return 1
  fi
  rm -f "${CONFIG_CHANGE_SNAPSHOT}"
  CONFIG_CHANGE_SNAPSHOT=""
  notify_config_saved "${mode}"
}

###############################################################################
# 넷콘솔(netconsole) 조기 로그 설정 - 시리얼 포트 없이도 커널 부팅 로그를
# 패닉 직전까지 UDP 로 다른 PC(리스너)에 실시간 전송한다. 사용자에게 물어보는
# 건 리스너 IP 하나뿐이고, 나머지(자기 인터페이스/IP, 포트, 리스너 MAC 주소)는
# 전부 자동으로 채운다. 리스너 MAC 은 ping 으로 ARP 테이블을 채운 뒤 ip neigh/
# arp 로 조회 - 이건 부팅/패닉 시점의 ARP 가 아니라 지금 이 설정 시점에 딱
# 한 번 하는 것이라 안정성 문제가 없다(부팅 시엔 이렇게 알아낸 MAC 을 고정값
# 으로 커맨드라인에 박아 쓴다).
function netconsoleMenu() {
  local existing status_str target_ip target_port src_port src_dev src_ip target_mac netconsole_val resp

  eval "MSG135=\"\${MSG${tz}135}\""
  eval "MSG136=\"\${MSG${tz}136}\""
  eval "MSG137=\"\${MSG${tz}137}\""
  eval "MSG138=\"\${MSG${tz}138}\""
  eval "MSG139=\"\${MSG${tz}139}\""
  eval "MSG140=\"\${MSG${tz}140}\""
  eval "MSG141=\"\${MSG${tz}141}\""
  eval "MSG142=\"\${MSG${tz}142}\""
  eval "MSG143=\"\${MSG${tz}143}\""
  eval "MSG144=\"\${MSG${tz}144}\""
  eval "MSG145=\"\${MSG${tz}145}\""
  eval "MSG146=\"\${MSG${tz}146}\""

  existing=$(jq -r '.extra_cmdline.netconsole // empty' "${userconfigfile}" 2>/dev/null)
  status_str="${existing:-${MSG136}}"

  dialog --clear --backtitle "`backtitle`" \
    --menu "$(printf "${MSG135}" "${status_str}")" 0 0 $(dlgmenuheight 2) \
    e "${MSG137}" \
    d "${MSG138}" \
  2>${TMP_PATH}/resp
  [ $? -ne 0 ] && return
  resp=$(<${TMP_PATH}/resp)
  [ -z "${resp}" ] && return

  if [ "${resp}" = "d" ]; then
    config_change_begin "NetConsole" || return
    DeleteConfigKey "extra_cmdline" "netconsole"
    config_change_finish cmdline || return
    dialog --clear --backtitle "`backtitle`" --msgbox "${MSG139}" 0 0
    return
  fi
  [ "${resp}" = "e" ] || return

  while true; do
    dialog --backtitle "`backtitle`" \
      --inputbox "${MSG140}" 0 0 "" \
      2>${TMP_PATH}/resp
    [ $? -ne 0 ] && return
    target_ip=$(<${TMP_PATH}/resp)
    [ -z "${target_ip}" ] && return
    if echo "${target_ip}" | grep -qE '^[0-9]{1,3}(\.[0-9]{1,3}){3}$'; then
      break
    fi
    dialog --backtitle "`backtitle`" --msgbox "${MSG141}" 0 0
  done

  src_dev=$(ip route show default 2>/dev/null | awk '{print $5; exit}')
  [ -z "${src_dev}" ] && src_dev=$(ip -o link show up 2>/dev/null | awk -F': ' '$2 != "lo" {print $2; exit}')
  if [ -z "${src_dev}" ]; then
    dialog --clear --backtitle "`backtitle`" --msgbox "${MSG142}" 0 0
    return
  fi
  src_ip=$(ip -4 addr show dev "${src_dev}" 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | head -1)

  # 리스너 MAC 자동 조회: 먼저 ping 으로 ARP 테이블을 채우고 조회한다.
  ping -c1 -W1 "${target_ip}" >/dev/null 2>&1
  target_mac=$(ip neigh show "${target_ip}" dev "${src_dev}" 2>/dev/null \
    | awk '{for(i=1;i<=NF;i++){if($i ~ /^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$/){print $i; exit}}}')
  if [ -z "${target_mac}" ]; then
    target_mac=$(arp -n "${target_ip}" 2>/dev/null \
      | awk '{for(i=1;i<=NF;i++){if($i ~ /^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$/){print $i; exit}}}')
  fi

  if [ -z "${target_mac}" ]; then
    dialog --clear --backtitle "`backtitle`" \
      --yesno "$(printf "${MSG143}" "${target_ip}")" 0 0
    if [ $? -eq 0 ]; then
      dialog --backtitle "`backtitle`" --inputbox "${MSG144}" 0 0 "" \
        2>${TMP_PATH}/resp
      [ $? -ne 0 ] && return
      target_mac=$(<${TMP_PATH}/resp)
      [ -z "${target_mac}" ] && return
    else
      return
    fi
  fi

  src_port="6665"
  target_port="6666"
  netconsole_val="${src_port}@${src_ip}/${src_dev},${target_port}@${target_ip}/${target_mac}"

  dialog --clear --backtitle "`backtitle`" \
    --yesno "$(printf "${MSG145}" "${netconsole_val}" "${target_port}" "${target_port}")" 0 0
  [ $? -ne 0 ] && return

  config_change_begin "NetConsole" || return
  writeConfigKey "extra_cmdline" "netconsole" "${netconsole_val}"
  config_change_finish cmdline || return
}

###############################################################################
# Static IP 설정 메뉴 (2026-08-27: 최대 8포트까지 NIC별로 개별 설정하는
# 멀티 NIC 버전으로 전환). 스키마는 functions.sh의 migrate_ipsettings_schema()가
# 설명하는 대로 .ipsettings가 배열이고, 배열 원소 중 정확히 하나만
# primary:true(기본 게이트웨이 소유자)를 가진다. 프록시는 NIC 개념이 아니라서
# 최상위 .netproxy.ipproxy로 분리했다. 이 함수는 "사용자가 설정값을 입력해
# user_config.json에 저장"하는 캡처 단계까지만 담당하고, 실제 부팅 적용은
# tcrpfriend의 boot.sh(buildStaticNetworkCmdline/setnetwork)가 맡는다.
function wifiScanSelect() {
  local path iface selected was_up=0 scanfile row ssid freq signal security bssid n=0 choice link_state
  local sys_root=${MSHELL_WIFI_SYS_ROOT:-/sys}
  local -a radios=() options=() ssids=()
  command -v iw >/dev/null 2>&1 && command -v ip >/dev/null 2>&1 || {
    dialog --msgbox "${MSGZZ258}" 0 0; return 1; }
  for path in "$sys_root"/class/net/*/phy80211; do
    [ -e "$path" ] || continue
    iface=${path%/phy80211}; iface=${iface##*/}
    case "$iface" in p2p*) continue ;; esac
    radios+=("$iface" "$(cat "$sys_root/class/net/$iface/address" 2>/dev/null)")
  done
  [ ${#radios[@]} -gt 0 ] || { dialog --msgbox "${MSGZZ259}" 0 0; return 1; }
  if [ ${#radios[@]} -gt 2 ]; then
    dialog --menu "${MSGZZ260}" 0 0 8 "${radios[@]}" 2>"$wifi_tmp/choice" || return 1
    iface=$(<"$wifi_tmp/choice")
  else iface=${radios[0]}; fi
  case "$(cat "$sys_root/class/net/$iface/flags" 2>/dev/null)" in 0x*)
    if (( $(cat "$sys_root/class/net/$iface/flags") & 1 )); then was_up=1; fi ;;
    *) return 1 ;;
  esac
  if [ "$was_up" -eq 0 ]; then
    sudo ip link set dev "$iface" up || { dialog --msgbox "${MSGZZ261}" 0 0; return 1; }
  fi
  scanfile="$wifi_tmp/scan"
  if ! sudo iw dev "$iface" scan >"$scanfile" 2>"$wifi_tmp/scan-error"; then
    dialog --msgbox "${MSGZZ262}" 0 0
  else
    # iw escapes non-printable SSIDs; do not silently save their display form.
    while IFS=$'\t' read -r bssid freq signal security ssid; do
      [ -n "$ssid" ] || continue
      case "$ssid" in *\\*|*$'\033'*|*$'\r'*|*$'\n'*|*$'\t'*) continue ;; esac
      n=$((n + 1)); ssids+=("$ssid")
      options+=("$n" "$ssid | ${freq} MHz | ${signal} dBm | $security | $bssid")
    done < <(awk '
      function emit() { if (bssid && ssid != "") printf "%s\t%s\t%s\t%s\t%s\n", bssid, freq, signal, security, ssid }
      /^BSS / { emit(); bssid=$2; sub(/\(.*/, "", bssid); freq="?"; signal="?"; security="Open/unknown"; ssid=""; next }
      /^[[:space:]]*freq:/ { freq=$2 }
      /^[[:space:]]*signal:/ { signal=$2 }
      /^[[:space:]]*SSID:/ { sub(/^[[:space:]]*SSID: /, ""); ssid=$0 }
      /^[[:space:]]*RSN:/ { security="RSN (check WPA2)" }
      END { emit() }
    ' "$scanfile")
  fi
  link_state=$(sudo iw dev "$iface" link 2>/dev/null) || link_state=unknown
  if [ "$was_up" -eq 0 ] && [ "$(cat "$sys_root/class/net/$iface/carrier" 2>/dev/null)" = 0 ] && [[ "$link_state" == 'Not connected.'* ]] && ! ps 2>/dev/null | grep -E "[w]pa_supplicant.*(-i[ =]*${iface}|-i${iface})" >/dev/null; then
    sudo ip link set dev "$iface" down || true
  fi
  [ "$n" -gt 0 ] || { dialog --msgbox "${MSGZZ263}" 0 0; return 1; }
  dialog --menu "${MSGZZ264}" 0 0 "$(dlgmenuheight "$n")" "${options[@]}" 2>"$wifi_tmp/choice" || return 1
  choice=$(<"$wifi_tmp/choice"); case "$choice" in ''|*[!0-9]*) return 1 ;; esac
  [ "$choice" -ge 1 ] && [ "$choice" -le "$n" ] || return 1
  WIFI_SELECTED_SSID=${ssids[$((choice-1))]}
}

function wifiAutoConnectMenu() {
  local wifi_tmp cfg_target temp_target ssid selected current action wifi_devmod wifi_switch wifi_selection wifi_model wifi_version wifi_kernel wifi_platform
  WIFI_CONFIG_SAVED=false
  local -a wifi_menu
  wifi_tmp=$(mktemp -d /tmp/mshell-wifi-menu.XXXXXX) || return 1
  chmod 700 "$wifi_tmp"
  while true; do
    wifi_switch=0
    current=$(jq -r '.wifi.ssid // empty | gsub("[[:cntrl:]]"; "?")' "$userconfigfile" 2>/dev/null)
    dialog --menu "${MSGZZ265}\n${MSGZZ266} ${current:-${MSGZZ267}}" 0 0 5 \
      s "${MSGZZ268}" \
      m "${MSGZZ269}" \
      d "${MSGZZ270}" \
      q "${MSGZZ214}" 2>"$wifi_tmp/choice" || break
    action=$(<"$wifi_tmp/choice"); ssid=
    case "$action" in
      q) break ;;
      d)
        dialog --yesno "${MSGZZ271}" 0 0 || continue
        jq 'del(.wifi)' "$userconfigfile" >"$wifi_tmp/config" || continue ;;
      s)
        WIFI_SELECTED_SSID=
        wifiScanSelect || continue
        ssid=$WIFI_SELECTED_SSID ;;
      m)
        dialog --inputbox "${MSGZZ272}" 0 0 2>"$wifi_tmp/ssid" || continue
        ssid=$(<"$wifi_tmp/ssid") ;;
      *) continue ;;
    esac
    if [ "$action" != d ]; then
      [ -n "$ssid" ] || { dialog --msgbox "${MSGZZ273}" 0 0; continue; }
      if ! dialog --insecure --passwordbox "${MSGZZ274}" 0 0 2>"$wifi_tmp/password"; then
        rm -f "$wifi_tmp/password"
        continue
      fi
      if ! jq -n --arg ssid "$ssid" --rawfile password "$wifi_tmp/password" '
        if ($ssid | utf8bytelength) < 1 or ($ssid | utf8bytelength) > 32 or ($ssid | explode | any(. < 32 or . == 127)) or
           ($password | length) < 8 or ($password | length) > 63 or ($password | explode | any(. < 32 or . > 126))
        then error("invalid Wi-Fi credentials") else true end
      ' >/dev/null 2>&1 || ! sh "${MSHELL_WIFI_PSK_TOOL:-/home/tc/tools/wifi-psk.sh}" "$ssid" <"$wifi_tmp/password" >"$wifi_tmp/psk" || \
        ! jq --arg ssid "$ssid" --rawfile psk "$wifi_tmp/psk" '.wifi = ((.wifi // {}) + {ssid:$ssid,psk:$psk})' "$userconfigfile" >"$wifi_tmp/config"; then
        rm -f "$wifi_tmp/password" "$wifi_tmp/psk"
        dialog --msgbox "${MSGZZ275}" 0 0; continue
      fi
      rm -f "$wifi_tmp/password" "$wifi_tmp/psk"
      dialog --yesno "${MSGZZ276}" 0 0 || continue
      wifi_model=$(jq -r '.general.model // empty' "$userconfigfile")
      wifi_version=$(jq -r '.general.version // empty' "$userconfigfile")
      if ! mshellLoadDsmResolver || ! wifi_selection=$(mshellDsmSelectionResult "$wifi_model" "$wifi_version" all-modules PML); then
        dialog --msgbox "$(gettext "tcrp" "Wi-Fi requires all-modules (PML), but that mode is unavailable for the selected model and DSM version.")" 0 0
        continue
      fi
      wifi_kernel=$(printf '%s' "$wifi_selection" | jq -er '.target.kernel') || continue
      wifi_platform=$(printf '%s' "$wifi_selection" | jq -er '.target.platform') || continue
      if [ "$(jq -r '.general.modulename // empty' "$userconfigfile")" != all-modules ] || [ "$(jq -r '.general.mlmethod // empty' "$userconfigfile")" != PML ]; then
        dialog --msgbox "$(gettext "tcrp" "Wi-Fi modules require all-modules (PML). The module mode will be changed. Rebuild the loader to apply this change.")" 0 0
      fi
      if ! jq --arg kernel "$wifi_kernel" --arg platform "$wifi_platform" '.general += {modulename:"all-modules",mlmethod:"PML",kver:$kernel,resolver_platform:$platform}' "$wifi_tmp/config" > "$wifi_tmp/config.mode" || ! mv "$wifi_tmp/config.mode" "$wifi_tmp/config"; then
        dialog --msgbox "${MSGZZ280}" 0 0; continue
      fi
      wifi_devmod=$(jq -r '.general.devmod // "DDSML"' "$userconfigfile" 2>/dev/null)
      if [ "$wifi_devmod" = "DDSML" ]; then
        dialog --msgbox "$(gettext "tcrp" "Wi-Fi driver detection requires EUDEV. Device detection will be changed from DDSML to DDSML+EUDEV. Rebuild the loader to apply this change.")" 0 0
        if ! jq '.general.devmod = "DDSML+EUDEV"' "$wifi_tmp/config" > "$wifi_tmp/config.devmod" || ! mv "$wifi_tmp/config.devmod" "$wifi_tmp/config"; then
          dialog --msgbox "${MSGZZ280}" 0 0; continue
        fi
        wifi_switch=1
      fi
    fi
    cfg_target=$userconfigfile
    if [ -L "$cfg_target" ]; then cfg_target=$(readlink -f "$cfg_target") || continue; fi
    temp_target=$(sudo mktemp "${cfg_target}.wifi.XXXXXX") || { dialog --msgbox "${MSGZZ277}" 0 0; continue; }
    if sudo cp -p "$cfg_target" "$temp_target" && sudo chmod 600 "$temp_target" && sudo cp "$wifi_tmp/config" "$temp_target" && sudo mv "$temp_target" "$cfg_target"; then
      if [ "$action" != d ]; then
        MDLNAME=all-modules
        MLMETHOD=PML
        if ! syncBundledExtsModule all-modules; then
          dialog --msgbox "$(gettext "tcrp" "Could not update the all-modules addon selection. Check the addon configuration before rebuilding.")" 0 0
          continue
        fi
      fi
      if [ "$wifi_switch" -eq 1 ]; then
        DMPM="DDSML+EUDEV"
        if ! add-addons "eudev"; then
          dialog --msgbox "$(gettext "tcrp" "Could not enable EUDEV. Check the addon configuration before rebuilding.")" 0 0
          continue
        fi
      fi
      sync_part_config || dialog --msgbox "${MSGZZ278}" 0 0
      WIFI_CONFIG_SAVED=true
      dialog --msgbox "${MSGZZ279}" 0 0
      [ "${FORCE_WIFI_SETUP:-false}" = true ] && [ "$action" != d ] && break
    else
      sudo rm -f "$temp_target"
      dialog --msgbox "${MSGZZ280}" 0 0
    fi
  done
  rm -rf "$wifi_tmp"
}

function staticIpMenu() {
  local cfg="${userconfigfile}"
  migrate_ipsettings_schema "${cfg}"
  STATIC_IP_CONFIGURED="false"

  eval "MSG150=\"\${MSG${tz}150}\""
  eval "MSG152=\"\${MSG${tz}152}\""
  eval "MSG153=\"\${MSG${tz}153}\""
  eval "MSG154=\"\${MSG${tz}154}\""
  eval "MSG156=\"\${MSG${tz}156}\""
  eval "MSG157=\"\${MSG${tz}157}\""
  eval "MSG159=\"\${MSG${tz}159}\""
  eval "MSG160=\"\${MSG${tz}160}\""
  eval "MSG162=\"\${MSG${tz}162}\""
  eval "MSG164=\"\${MSG${tz}164}\""
  eval "MSG165=\"\${MSG${tz}165}\""
  eval "MSG166=\"\${MSG${tz}166}\""
  eval "MSG167=\"\${MSG${tz}167}\""
  eval "MSG168=\"\${MSG${tz}168}\""
  eval "MSG170=\"\${MSG${tz}170}\""
  eval "MSG171=\"\${MSG${tz}171}\""
  eval "MSG172=\"\${MSG${tz}172}\""
  eval "MSG173=\"\${MSG${tz}173}\""
  eval "MSG174=\"\${MSG${tz}174}\""
  eval "MSG175=\"\${MSG${tz}175}\""
  eval "MSG176=\"\${MSG${tz}176}\""
  eval "MSG177=\"\${MSG${tz}177}\""
  eval "MSG178=\"\${MSG${tz}178}\""
  eval "MSG179=\"\${MSG${tz}179}\""
  eval "MSG180=\"\${MSG${tz}180}\""
  eval "MSG181=\"\${MSG${tz}181}\""
  eval "MSG182=\"\${MSG${tz}182}\""
  eval "MSG183=\"\${MSG${tz}183}\""
  eval "MSG184=\"\${MSG${tz}184}\""
  eval "MSG185=\"\${MSG${tz}185}\""
  eval "MSG186=\"\${MSG${tz}186}\""

  while true; do
    local count n
    count=$(jq -r '(.ipsettings // [] | length)' "${cfg}" 2>/dev/null)
    case "${count}" in ''|*[!0-9]*) count=0 ;; esac

    : > "${TMP_PATH}/menuip"
    for ((n = 0; n < count; n++)); do
      local iface addr isprimary label
      iface=$(jq -r ".ipsettings[${n}].ipiface" "${cfg}" 2>/dev/null)
      addr=$(jq -r ".ipsettings[${n}].ipaddr" "${cfg}" 2>/dev/null)
      isprimary=$(jq -r ".ipsettings[${n}].primary // false" "${cfg}" 2>/dev/null)
      label="${iface}  ${addr}"
      [ "${isprimary}" = "true" ] && label="${label} *"
      echo "\"${n}\" \"${label}\"" >> "${TMP_PATH}/menuip"
    done

    # DNS는 NIC 개념이 아니라 전역 값 하나다(2026-08-28 설계 정정 - Linux
    # resolv.conf는 인터페이스를 구분하지 않아 NIC별로 둬도 그 NIC 전용으로
    # 격리되지 않는다). NIC이 1개라도 설정돼 있으면 필수값이라 값이 없을 때
    # 라벨에 경고 표시를 하고, "완료" 선택 시 아래에서 강제로 막는다.
    local dnsval
    dnsval=$(jq -r '.netdns.ipdns // empty' "${cfg}" 2>/dev/null)
    echo "\"d\" \"${MSG180}: ${dnsval:-${MSG184}}\"" >> "${TMP_PATH}/menuip"

    local proxyval
    proxyval=$(jq -r '.netproxy.ipproxy // empty' "${cfg}" 2>/dev/null)
    echo "\"x\" \"${MSG174}: ${proxyval:-${MSG179}}\"" >> "${TMP_PATH}/menuip"
    [ "${count}" -lt 8 ] && echo "\"a\" \"${MSG164}\"" >> "${TMP_PATH}/menuip"
    echo "\"q\" \"${MSG165}\"" >> "${TMP_PATH}/menuip"

    dialog --clear --backtitle "`backtitle`" \
      --menu "${MSG176}" 0 0 $(dlgmenuheight $((count + 4))) --file "${TMP_PATH}/menuip" \
      2>${TMP_PATH}/resp
    [ $? -ne 0 ] && break
    local resp
    resp=$(<${TMP_PATH}/resp)
    [ -z "${resp}" ] && break

    case "${resp}" in
      q)
        if [ "${count}" -gt 0 ] && [ -z "${dnsval}" ]; then
          dialog --clear --backtitle "`backtitle`" --msgbox "${MSG182}" 0 0
          continue
        fi
        break
        ;;
      d) staticIpDnsMenu "${cfg}" ;;
      x) staticIpProxyMenu "${cfg}" ;;
      a) staticIpAddEntry "${cfg}" ;;
      *[0-9]*) staticIpManageEntry "${cfg}" "${resp}" ;;
    esac
  done

  # done 등으로 메뉴를 빠져나가는 순간 실행 중인 FRIEND 커널에 즉시
  # 반영한다(2026-08-29) - 지금까지는 FORCE_STATIC_IP_SETUP(오프라인 첫
  # 부팅 강제 경로)에서만 apply_static_ip_now()를 호출했고, 메인 메뉴에서
  # 일반적으로 들어오는 이 경로는 user_config.json 저장만 하고 실제 적용은
  # 다음 kexec/재부팅까지 미뤄지고 있었다.
  STATIC_IP_APPLIED="false"
  if [ "${STATIC_IP_CONFIGURED:-false}" = "true" ]; then
    if apply_static_ip_now; then
      STATIC_IP_APPLIED="true"
      notify_config_saved now
    else
      dialog --clear --backtitle "`backtitle`" --msgbox "${MSG186}" 0 0
    fi
  fi
}

# Select the GitHub resolver strategy used by Alpine loader downloads.
function githubDnsModeMenu() {
  local choice current
  current=$(jq -r '.github_access.mode // "standard"' /home/tc/user_config.json 2>/dev/null)
  dialog --clear --backtitle "`backtitle`" --menu \
    "${MSGZZ187}" 0 0 2 \
    standard "${MSGZZ188}" \
    doh "${MSGZZ189}" 2>${TMP_PATH}/resp
  [ $? -ne 0 ] && return
  choice=$(<${TMP_PATH}/resp)
  case "${choice}" in
    standard)
      writeConfigKey "github_access" "mode" "${choice}"
      # menu_m.sh runs as a child of menu.sh, so perform the immediate part
      # here too.  Only MSHELL-tagged DoH host records are removed.
      sudo sed -i '/[[:space:]]# MSHELL DoH$/d' /etc/hosts 2>/dev/null
      sudo sed -i '/^[[:space:]]*nameserver[[:space:]]\+1\.1\.1\.1[[:space:]]\+# MSHELL DoH$/d' /etc/resolv.conf 2>/dev/null
      notify_config_saved now
      ;;
    doh)
      writeConfigKey "github_access" "mode" "${choice}"
      # Apply the choice now, not only after the next menu.sh restart.  The
      # DoH endpoint is pinned with --resolve so this works even when normal
      # DNS cannot resolve cloudflare-dns.com.
      sudo sed -i '/[[:space:]]# MSHELL DoH$/d' /etc/hosts 2>/dev/null
      sudo sed -i '/^[[:space:]]*nameserver[[:space:]]\+1\.1\.1\.1[[:space:]]\+# MSHELL DoH$/d' /etc/resolv.conf 2>/dev/null
      grep -qF 'nameserver 1.1.1.1' /etc/resolv.conf 2>/dev/null || \
        printf 'nameserver 1.1.1.1 # MSHELL DoH\n' | sudo tee -a /etc/resolv.conf >/dev/null
      for domain in github.com raw.githubusercontent.com api.github.com release-assets.githubusercontent.com; do
        ip=$(command curl -fsSkL --connect-timeout 5 --resolve cloudflare-dns.com:443:1.1.1.1 \
          "https://cloudflare-dns.com/dns-query?name=${domain}&type=A" \
          -H 'accept: application/dns-json' 2>/dev/null | \
          command jq -r '.Answer[]? | select(.type == 1) | .data' 2>/dev/null | head -n 1)
        if echo "${ip}" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
          printf '%s\t%s\t# MSHELL DoH\n' "${ip}" "${domain}" | sudo tee -a /etc/hosts >/dev/null
        fi
      done
      notify_config_saved now
      ;;
  esac
}

# 전역 DNS 설정 - NIC과 무관하게 하나만 존재하며, NIC이 1개라도 설정돼
# 있으면 필수값이다(staticIpMenu()의 "완료" 처리에서 강제).
function staticIpDnsMenu() {
  local cfg="$1" cur newval

  cur=$(jq -r '.netdns.ipdns // empty' "${cfg}" 2>/dev/null)

  while true; do
    dialog --backtitle "`backtitle`" --inputbox "${MSG181}" 12 70 "${cur}" \
      2>${TMP_PATH}/resp
    [ $? -ne 0 ] && return
    newval=$(<${TMP_PATH}/resp)

    if [ -n "${newval}" ] && ! echo "${newval}" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
      dialog --backtitle "`backtitle`" --msgbox "${MSG183}" 0 0
      continue
    fi
    break
  done

  local json
  if [ -z "${newval}" ]; then
    json=$(jq 'del(.netdns.ipdns)' "${cfg}")
  else
    json=$(jq --arg d "${newval}" '.netdns.ipdns = $d' "${cfg}")
  fi
  write_user_config_json "${cfg}" "${json}"
  STATIC_IP_CONFIGURED="true"
}

# 전역 프록시(HTTP_PROXY 등) 설정 - NIC과 무관하게 하나만 존재한다.
function staticIpProxyMenu() {
  local cfg="$1" cur newval
  cur=$(jq -r '.netproxy.ipproxy // empty' "${cfg}" 2>/dev/null)

  while true; do
    dialog --backtitle "`backtitle`" --inputbox "${MSG175}" 12 70 "${cur}" \
      2>${TMP_PATH}/resp
    [ $? -ne 0 ] && return
    newval=$(<${TMP_PATH}/resp)

    if [ -n "${newval}" ] && ! echo "${newval}" | grep -qE '^https?://'; then
      dialog --backtitle "`backtitle`" --msgbox "${MSG162}" 0 0
      continue
    fi
    break
  done

  local json
  if [ -z "${newval}" ]; then
    json=$(jq 'del(.netproxy.ipproxy)' "${cfg}")
  else
    json=$(jq --arg p "${newval}" '.netproxy.ipproxy = $p' "${cfg}")
  fi
  write_user_config_json "${cfg}" "${json}"
  STATIC_IP_CONFIGURED="true"
}

# 아직 .ipsettings[]에 없는 실물 NIC 중 하나를 골라 새로 추가한다.
function staticIpAddEntry() {
  local cfg="$1" dev already target_iface

  : > "${TMP_PATH}/menuip"
  for dev in $(ls /sys/class/net 2>/dev/null | grep -E '^(eth|en|em)'); do
    already=$(jq -r --arg d "${dev}" '[.ipsettings[]? | select(.ipiface == $d)] | length' "${cfg}" 2>/dev/null)
    [ "${already}" = "0" ] && echo "\"${dev}\" \"${dev}\"" >> "${TMP_PATH}/menuip"
  done

  if [ ! -s "${TMP_PATH}/menuip" ]; then
    if [ "$(ls /sys/class/net 2>/dev/null | grep -cE '^(eth|en|em)')" = "0" ]; then
      dialog --clear --backtitle "`backtitle`" --msgbox "${MSG150}" 0 0
    else
      dialog --clear --backtitle "`backtitle`" --msgbox "${MSG171}" 0 0
    fi
    return
  fi

  dialog --clear --backtitle "`backtitle`" \
    --menu "$(printf "${MSG178}" "NIC")" 0 0 $(dlgmenuheight $(wc -l < "${TMP_PATH}/menuip")) --file "${TMP_PATH}/menuip" \
    2>${TMP_PATH}/resp
  [ $? -ne 0 ] && return
  target_iface=$(<${TMP_PATH}/resp)
  [ -z "${target_iface}" ] && return

  staticIpEditForm "${cfg}" "${target_iface}" ""
}

# 이미 목록에 있는 항목(인덱스 $2)을 편집/주-지정/삭제하는 서브메뉴.
function staticIpManageEntry() {
  local cfg="$1" idx="$2" iface

  iface=$(jq -r ".ipsettings[${idx}].ipiface" "${cfg}" 2>/dev/null)
  [ -z "${iface}" ] || [ "${iface}" = "null" ] && return

  dialog --clear --backtitle "`backtitle`" \
    --menu "$(printf "${MSG178}" "${iface}")" 0 0 $(dlgmenuheight 3) \
    e "${MSG167}" \
    p "${MSG166}" \
    d "${MSG168}" \
  2>${TMP_PATH}/resp
  [ $? -ne 0 ] && return
  local resp
  resp=$(<${TMP_PATH}/resp)

  case "${resp}" in
    e) staticIpEditForm "${cfg}" "${iface}" "${idx}" ;;
    p) staticIpSetPrimary "${cfg}" "${idx}" ;;
    d) staticIpDeleteEntry "${cfg}" "${idx}" ;;
  esac
}

# NIC 하나(신규 또는 기존 idx)의 ip/gw를 입력받아 저장한다. DNS는 NIC별
# 필드가 아니다(2026-08-28 설계 정정 - staticIpDnsMenu() 참고, 전역
# .netdns.ipdns 하나만 존재). idx가 비어있으면 새 항목을 배열 끝에
# 추가하고, 그게 유일한 항목이면 자동으로 primary가 된다. gw를 채웠는데
# 이미 다른 primary가 있으면 교체 확인을 받는다.
function staticIpEditForm() {
  local cfg="$1" target_iface="$2" idx="$3"
  local cur_ipaddr="" cur_ipgw=""

  if [ -n "${idx}" ]; then
    cur_ipaddr=$(jq -r ".ipsettings[${idx}].ipaddr // empty" "${cfg}" 2>/dev/null)
    cur_ipgw=$(jq -r ".ipsettings[${idx}].ipgw // empty" "${cfg}" 2>/dev/null)
  fi

  while true; do
    dialog --backtitle "`backtitle`" --form "$(printf "${MSG177}" "${target_iface}")" 16 76 2 \
      "${MSG152}:" 1 1 "${cur_ipaddr}" 1 24 40 0 \
      "${MSG153}:" 2 1 "${cur_ipgw}"   2 24 40 0 \
      2>${TMP_PATH}/resp
    [ $? -ne 0 ] && return

    cur_ipaddr=$(sed -n '1p' "${TMP_PATH}/resp")
    cur_ipgw=$(sed -n '2p' "${TMP_PATH}/resp")

    if ! echo "${cur_ipaddr}" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$'; then
      dialog --backtitle "`backtitle`" --msgbox "${MSG156}" 0 0
      continue
    fi
    if [ -n "${cur_ipgw}" ] && ! echo "${cur_ipgw}" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
      dialog --backtitle "`backtitle`" --msgbox "${MSG157}" 0 0
      continue
    fi
    break
  done

  # primary 승격 여부: 기존 primary가 없거나(첫 NIC) 자기 자신을 편집하는
  # 중이면 gw 입력 여부와 무관하게 항상 primary. 다른 NIC이 이미 primary면
  # gw를 입력했을 때만 교체 의사를 확인한다(안 그러면 아무 NIC이나 편집할
  # 때마다 매번 승격 여부를 물어보게 됨).
  local want_primary="false" existing_primary_iface existing_primary_gw
  existing_primary_iface=$(jq -r '[.ipsettings[]? | select(.primary == true)][0].ipiface // empty' "${cfg}" 2>/dev/null)
  existing_primary_gw=$(jq -r '[.ipsettings[]? | select(.primary == true)][0].ipgw // empty' "${cfg}" 2>/dev/null)

  if [ -z "${existing_primary_iface}" ] || [ "${existing_primary_iface}" = "${target_iface}" ]; then
    want_primary="true"
  elif [ -n "${cur_ipgw}" ]; then
    dialog --clear --backtitle "`backtitle`" \
      --yesno "$(printf "${MSG172}" "${existing_primary_iface}" "${target_iface}")" 0 0
    [ $? -eq 0 ] && want_primary="true"
  fi

  # non-primary는 gw 생략 가능이라고 폼에서 안내해놓고, 막상 이 NIC이
  # primary로 승격되는데 자기 gw가 비어있으면 인터넷이 끊긴다 - 이전
  # primary가 있었다면(=다른 NIC을 교체하는 경우) 그 gw를 그대로 물려받는다.
  if [ "${want_primary}" = "true" ] && [ -z "${cur_ipgw}" ] \
      && [ -n "${existing_primary_gw}" ] && [ "${existing_primary_iface}" != "${target_iface}" ]; then
    cur_ipgw="${existing_primary_gw}"
  fi

  local json
  if [ -n "${idx}" ]; then
    json=$(jq --argjson i "${idx}" --arg a "${cur_ipaddr}" --arg g "${cur_ipgw}" \
      '.ipsettings[$i].ipset = "static" | .ipsettings[$i].ipaddr = $a | .ipsettings[$i].ipgw = $g' \
      "${cfg}")
  else
    json=$(jq --arg f "${target_iface}" --arg a "${cur_ipaddr}" --arg g "${cur_ipgw}" \
      '.ipsettings += [{"ipset":"static","ipiface":$f,"ipaddr":$a,"ipgw":$g,"primary":false}]' \
      "${cfg}")
  fi

  if [ "${want_primary}" = "true" ]; then
    json=$(echo "${json}" | jq --arg f "${target_iface}" \
      '.ipsettings = [.ipsettings[] | .primary = (.ipiface == $f)]')
  fi

  write_user_config_json "${cfg}" "${json}"
  STATIC_IP_CONFIGURED="true"
  dialog --clear --backtitle "`backtitle`" --msgbox "${MSG159}" 0 0
}

# 지정한 인덱스를 primary(기본 게이트웨이 소유자)로 교체한다.
function staticIpSetPrimary() {
  local cfg="$1" idx="$2" iface existing_primary_iface existing_primary_gw json

  iface=$(jq -r ".ipsettings[${idx}].ipiface" "${cfg}" 2>/dev/null)
  existing_primary_iface=$(jq -r '[.ipsettings[]? | select(.primary == true)][0].ipiface // empty' "${cfg}" 2>/dev/null)

  if [ "${existing_primary_iface}" = "${iface}" ]; then
    return
  fi
  existing_primary_gw=$(jq -r '[.ipsettings[]? | select(.primary == true)][0].ipgw // empty' "${cfg}" 2>/dev/null)
  if [ -n "${existing_primary_iface}" ]; then
    dialog --clear --backtitle "`backtitle`" \
      --yesno "$(printf "${MSG172}" "${existing_primary_iface}" "${iface}")" 0 0
    [ $? -ne 0 ] && return
  fi

  # 승격되는 NIC 자신의 gw가 비어있으면(non-primary는 gw 생략 가능하다고
  # 안내했으므로) 이전 primary의 gw를 그대로 물려받는다 - primary인데
  # 게이트웨이가 없어 인터넷이 끊기는 걸 방지.
  json=$(jq --arg f "${iface}" --arg g "${existing_primary_gw}" \
    '.ipsettings = [.ipsettings[] | .primary = (.ipiface == $f)]
     | .ipsettings = [.ipsettings[] | if (.ipiface == $f) and ((.ipgw // "") == "") and ($g != "") then .ipgw = $g else . end]' \
    "${cfg}")
  write_user_config_json "${cfg}" "${json}"
  STATIC_IP_CONFIGURED="true"
}

# 배열에서 항목 하나를 지운다. 지운 게 primary였다면 남은 첫 항목을 자동
# 승격한다(migrate_ipsettings_schema의 "primary는 항상 정확히 1개" 규칙과 동일).
function staticIpDeleteEntry() {
  local cfg="$1" idx="$2" iface json

  iface=$(jq -r ".ipsettings[${idx}].ipiface" "${cfg}" 2>/dev/null)
  dialog --clear --backtitle "`backtitle`" --yesno "$(printf "${MSG173}" "${iface}")" 0 0
  [ $? -ne 0 ] && return

  json=$(jq --argjson i "${idx}" 'del(.ipsettings[$i])' "${cfg}")
  json=$(echo "${json}" | jq \
    'if ((.ipsettings|length) > 0) and (([.ipsettings[] | select(.primary==true)] | length) == 0)
        then .ipsettings[0].primary = true
        else . end')
  write_user_config_json "${cfg}" "${json}"
  # apply_static_ip_now()는 .ipsettings[]에 남아있는 NIC만 처리하므로, 방금
  # 지운 이 NIC은 여기서 직접 DHCP로 되돌려야 한다 - 안 그러면 예전 고정
  # IP가 그대로 붙어있고 DHCP 클라이언트도 안 뜬 채로 남는다(2026-08-29,
  # 실기에서 eth2~eth4 삭제 후 재현됨).
  revert_iface_to_dhcp "${iface}"
}

# This branch is reached before the normal repository/model initialization.
# Keep it immediately after staticIpMenu() so an offline first boot never
# reaches gitclone(), addon checkout, or any other Internet-dependent step.
if [ "${FORCE_STATIC_IP_SETUP:-false}" = "true" ]; then
  # The normal language-selection routine has not run yet.  i18n.h exposes
  # the gettext-backed fallback messages as MSGZZ*, so initialize that set
  # instead of indexing the nonexistent MSGUS147 variables.
  tz="${tz:-ZZ}"
  load_zz
  # staticIpMenu() 자체가 이제 "완료"로 빠져나가는 순간 apply_static_ip_now()를
  # 호출하고 성공/실패 메시지도 직접 보여준다(2026-08-29) - 여기서 다시
  # 호출하면 같은 안내가 두 번 뜬다. 이 강제 첫부팅 경로에 남은 역할은 오직
  # "적용됐으면 menu.sh를 재실행해 정상 흐름으로 넘어가는 것" 뿐이다.
  staticIpMenu
  if [ "${STATIC_IP_APPLIED:-false}" = "true" ]; then
    # The flag was exported by menu.sh only for this one-shot setup path.
    # Clear it before re-entering menu.sh, otherwise the child process would
    # reopen staticIpMenu() forever even after the address was applied.
    unset FORCE_STATIC_IP_SETUP
    exec /home/tc/menu.sh
  fi
  exit 0
fi

###############################################################################
# Shows menu to user type one or generate randomly
function serialMenu() {
  # MODEL → Version → SN → MAC is the normal loader-build wizard.  Its
  # writes are intentionally excluded from save-result dialogs; the user is
  # expected to continue directly to the build step.
  eval "MSG30=\"\${MSG${tz}30}\""
  eval "MSG31=\"\${MSG${tz}31}\""  
  while true; do
    dialog --clear --backtitle "`backtitle`" \
      --menu "Choose a option" 0 0 $(dlgmenuheight 2) \
      a "${MSG30}" \
      m "${MSG31}" \
    2>${TMP_PATH}/resp
    [ $? -ne 0 ] && return
    resp=$(<${TMP_PATH}/resp)
    [ -z "${resp}" ] && return
    if [ "${resp}" = "m" ]; then
      while true; do
        dialog --backtitle "`backtitle`" \
          --inputbox "Please enter a serial number " 0 0 "" \
          2>${TMP_PATH}/resp
        [ $? -ne 0 ] && return
        SERIAL=`cat ${TMP_PATH}/resp`
        if [ -z "${SERIAL}" ]; then
          return
        else
          break
        fi
      done
      break
    elif [ "${resp}" = "a" ]; then
      SERIAL=`./sngen.sh "${MODEL}"-"${BUILD}"`
      break
    fi
  done
  SN="${SERIAL}"
  writeConfigKey "extra_cmdline" "sn" "${SN}"
  sync_part_config
}

###############################################################################
# Shows menu to generate randomly or to get realmac
function macMenu() {
  # See serialMenu(): MAC and netif_num writes belong to the baseline build
  # wizard and must not show a separate save/rebuild dialog.
  eval "MSG32=\"\${MSG${tz}32}\""
  eval "MSG33=\"\${MSG${tz}33}\""
  eval "MSG34=\"\${MSG${tz}34}\""  
  while true; do
    dialog --clear --backtitle "`backtitle`" \
      --menu "Choose a option" 0 0 $(dlgmenuheight 3) \
      c "${MSG32}" \
      d "${MSG33}" \
      m "${MSG34}" \
    2>${TMP_PATH}/resp
    [ $? -ne 0 ] && return
    resp=$(<${TMP_PATH}/resp)
    [ -z "${resp}" ] && return
    if [ "${resp}" = "d" ]; then
      MACADDR=`./macgen.sh "randommac" $1 ${MODEL}`
      break
    elif [ "${resp}" = "c" ]; then
      MACADDR=`./macgen.sh "realmac" $1 ${MODEL}`
      break
    elif [ "${resp}" = "m" ]; then
      while true; do
        dialog --backtitle "`backtitle`" \
          --inputbox "Please enter a mac address " 0 0 "" \
          2>${TMP_PATH}/resp
        [ $? -ne 0 ] && return
        MACADDR=`cat ${TMP_PATH}/resp`
        if [ -z "${MACADDR}" ]; then
          return
        else
          break
        fi
      done
      break
    fi
  done
  
  if [ "$1" = "eth0" ]; then
      MACADDR1="${MACADDR}"
      writeConfigKey "extra_cmdline" "mac1" "${MACADDR1}"
  fi
  
  if [ "$1" = "eth1" ]; then
      MACADDR2="${MACADDR}"
      writeConfigKey "extra_cmdline" "mac2" "${MACADDR2}"
      writeConfigKey "extra_cmdline" "netif_num" "2"
  fi
  
  if [ "$1" = "eth2" ]; then
      MACADDR3="${MACADDR}"
      writeConfigKey "extra_cmdline" "mac3" "${MACADDR3}"
      writeConfigKey "extra_cmdline" "netif_num" "3"
  fi

  if [ "$1" = "eth3" ]; then
      MACADDR4="${MACADDR}"
      writeConfigKey "extra_cmdline" "mac4" "${MACADDR4}"
      writeConfigKey "extra_cmdline" "netif_num" "4"
  fi

  if [ "$1" = "eth4" ]; then
      MACADDR5="${MACADDR}"
      writeConfigKey "extra_cmdline" "mac5" "${MACADDR5}"
      writeConfigKey "extra_cmdline" "netif_num" "5"
  fi
  
  if [ "$1" = "eth5" ]; then
      MACADDR6="${MACADDR}"
      writeConfigKey "extra_cmdline" "mac6" "${MACADDR6}"
      writeConfigKey "extra_cmdline" "netif_num" "6"
  fi
  
  if [ "$1" = "eth6" ]; then
      MACADDR7="${MACADDR}"
      writeConfigKey "extra_cmdline" "mac7" "${MACADDR7}"
      writeConfigKey "extra_cmdline" "netif_num" "7"
  fi

  if [ "$1" = "eth7" ]; then
      MACADDR8="${MACADDR}"
      writeConfigKey "extra_cmdline" "mac8" "${MACADDR8}"
      writeConfigKey "extra_cmdline" "netif_num" "8"
  fi

  sync_part_config
}

# MAC 주소 선택 하위메뉴 - 최대 8개(eth0~eth7) 인터페이스를 순차가 아니라
# 목록에서 골라 설정한다. 문자키(a f g h i o t d)와 안내문(MSG${tz}04)은
# 기존 메인메뉴에서 쓰던 것을 그대로 재사용 - MSGID 변경 없음. 실제
# 네트워크 인터페이스가 있는 것만 나열하고(핫플러그 없는 환경이라 진입
# 시점 스냅샷이면 충분), 하나 처리한 뒤에는 다음 NIC가 기본 선택되며
# 마지막 NIC를 처리하면 x(종료)가 기본 선택된다. ESC/Cancel 로 메인메뉴로 복귀.
function macAddressMenu() {
  local LETTERS="abcdefgh"
  local default_item="a"
  while true; do
    eval "MSG04=\"\${MSG${tz}04}\""
    eval "MSG73=\"\${MSG${tz}73}\""
    # 인덱스는 a 부터 순차 증가(eth 번호와 무관하게 목록에 실제로 올라간
    # 순서대로 a,b,c...) - 최대 8개(eth0~eth7). eth0 은 항상 포함, 나머지는
    # 실제 존재하는 것만.
    local -a keys=() targets=()
    keys+=("${LETTERS:0:1}"); targets+=("eth0")
    local n
    for n in 1 2 3 4 5 6 7; do
      [ $(/sbin/ifconfig | grep "eth${n}" | wc -l) -gt 0 ] || continue
      keys+=("${LETTERS:${#keys[@]}:1}")
      targets+=("eth${n}")
    done
    set --
    local i=0
    while [ $i -lt ${#keys[@]} ]; do
      set -- "$@" "${keys[$i]}" "${MSG04} $((i+1))"
      i=$((i+1))
    done
    set -- "$@" x "${MSG73}"
    dialog --clear --backtitle "`backtitle`" \
      --default-item "${default_item}" \
      --menu "${MSG04}" 0 0 $(dlgmenuheight $(($#/2))) \
      "$@" \
      2>${TMP_PATH}/resp
    [ $? -ne 0 ] && return
    resp=$(<${TMP_PATH}/resp)
    [ -z "${resp}" ] && return
    [ "${resp}" = "x" ] && return
    i=0
    while [ $i -lt ${#keys[@]} ]; do
      if [ "${resp}" = "${keys[$i]}" ]; then
        macMenu "${targets[$i]}"
        if [ $((i + 1)) -lt ${#keys[@]} ]; then
          default_item="${keys[$((i + 1))]}"
        else
          default_item="x"
        fi
        break
      fi
      i=$((i+1))
    done
  done
}

function prevent() {
    if [ "${PREVENT_INIT}" = "OFF" ]; then
        PREVENT_INIT="ON"
        echo "SataPortMap/DiskIdxMap initialization protection: Enabled"
    else
        PREVENT_INIT="OFF"
        echo "SataPortMap/DiskIdxMap initialization protection: Disabled"
    fi
    writeConfigKey "general" "prevent_init" "${PREVENT_INIT}"
    notify_config_saved deferred
}

###############################################################################
# Permits user edit the user config
function editUserConfig() {
  # A manual edit can add, replace, or remove arbitrary extra_cmdline keys.
  # Keep the pre-edit key list so removed keys can also be removed from the
  # mirrored general.usb_line rather than surviving as stale boot arguments.
  local old_extra_keys new_extra_keys key
  old_extra_keys="$(jq -r '.extra_cmdline // {} | keys[]?' "${userconfigfile}" 2>/dev/null)"
  config_change_begin "Manual user_config.json edit" || return
  while true; do
    dialog --backtitle "`backtitle`" --title "Edit with caution" \
      --editbox "${userconfigfile}" 0 0 2>"${TMP_PATH}/userconfig"
    
    [ $? -ne 0 ] && { rm -f "${CONFIG_CHANGE_SNAPSHOT}"; CONFIG_CHANGE_SNAPSHOT=""; return; }

    # JSON format validation
    if jq . "${TMP_PATH}/userconfig" > /dev/null 2>&1; then
        # mv 는 목적지가 심볼릭 링크(mshellSymlinkUserConfig() 적용시)여도
        # 링크 자체를 새 일반 파일로 교체해버린다 - cp 는 심볼릭 링크를
        # 따라가 타깃 내용만 덮어써서 링크가 유지된다.
        cp "${TMP_PATH}/userconfig" "${userconfigfile}"
        [ $? -eq 0 ] && rm -f "${TMP_PATH}/userconfig" && break
    else
        dialog --backtitle "`backtitle`" --title "Invalid JSON format" --msgbox "The JSON format is invalid." 0 0
    fi
  done

  sync_part_config
  # writeConfigKey() normally calls sync_usb_line(), but manual editing
  # bypasses it.  First drop keys that disappeared, then mirror all remaining
  # keys.  This makes manual editing obey the same safe cmdline contract as
  # every menu-driven extra_cmdline update.
  new_extra_keys=" $(jq -r '.extra_cmdline // {} | keys[]?' "${userconfigfile}" 2>/dev/null | tr '\n' ' ') "
  while IFS= read -r key; do
    [ -z "${key}" ] && continue
    [[ "${new_extra_keys}" == *" ${key} "* ]] || strip_usb_line_key "${key}"
  done <<< "${old_extra_keys}"
  sync_usb_line
  sync_part_config
  config_change_finish cmdline || return

  MODEL=$(readConfigKey "general" "model")
  SN=$(readConfigKey "extra_cmdline" "sn")
  MACADDR1=$(readConfigKey "extra_cmdline" "mac1")
  MACADDR2=$(readConfigKey "extra_cmdline" "mac2")
  MACADDR3=$(readConfigKey "extra_cmdline" "mac3")
  MACADDR4=$(readConfigKey "extra_cmdline" "mac4")
  MACADDR5=$(readConfigKey "extra_cmdline" "mac5")
  MACADDR6=$(readConfigKey "extra_cmdline" "mac6")
  MACADDR7=$(readConfigKey "extra_cmdline" "mac7")
  MACADDR8=$(readConfigKey "extra_cmdline" "mac8")
  NETNUM=$(readConfigKey "extra_cmdline" "netif_num")
  
}

###############################################################################
# view linuxrc.syno.log file with textbox
function viewerrorlog() {

  if [ -f "/mnt/${loaderdisk}1/logs/jr/linuxrc.syno.log" ]; then

    while true; do
      dialog --backtitle "`backtitle`" --title "View linuxrc.syno.log file" \
        --textbox "/mnt/${loaderdisk}1/logs/jr/linuxrc.syno.log" 0 0 
      [ $? -eq 0 ] && break
    done
    
  else

    echo "/mnt/${loaderdisk}1/logs/jr/linuxrc.syno.log file not found!"
    echo "press any key to continue..."
    read answer
  
  fi

  return 0
}

function checkUserConfig() {

  if [ ! -n "${SN}" ]; then
    #eval "echo \${MSG${tz}36}"
    #eval "echo \${MSG${tz}35}"
    #read answer
    #return 1     
    SN=`./sngen.sh "${MODEL}"-"${BUILD}"`
    writeConfigKey "extra_cmdline" "sn" "${SN}"
  fi
  
  if [ ! -n "${MACADDR1}" ]; then
    #eval "echo \${MSG${tz}37}"
    #eval "echo \${MSG${tz}35}"
    #read answer
    #return 1     
    MACADDR1=`./macgen.sh "realmac" "eth0" ${MODEL}`
    writeConfigKey "extra_cmdline" "mac1" "${MACADDR1}"
  fi

  if [ $(/sbin/ifconfig | grep eth1 | wc -l) -gt 0 ] && [ ! -n "${MACADDR2}" ]; then
    MACADDR2=`./macgen.sh "realmac" "eth1" ${MODEL}`
    writeConfigKey "extra_cmdline" "mac2" "${MACADDR2}"
  fi

  if [ $(/sbin/ifconfig | grep eth2 | wc -l) -gt 0 ] && [ ! -n "${MACADDR3}" ]; then
    MACADDR3=`./macgen.sh "realmac" "eth2" ${MODEL}`
    writeConfigKey "extra_cmdline" "mac3" "${MACADDR3}"
  fi

  if [ $(/sbin/ifconfig | grep eth3 | wc -l) -gt 0 ] && [ ! -n "${MACADDR4}" ]; then
    MACADDR4=`./macgen.sh "realmac" "eth3" ${MODEL}`
    writeConfigKey "extra_cmdline" "mac4" "${MACADDR4}"
  fi

  if [ $(/sbin/ifconfig | grep eth4 | wc -l) -gt 0 ] && [ ! -n "${MACADDR5}" ]; then
    MACADDR5=`./macgen.sh "realmac" "eth4" ${MODEL}`
    writeConfigKey "extra_cmdline" "mac5" "${MACADDR5}"
  fi

  if [ $(/sbin/ifconfig | grep eth5 | wc -l) -gt 0 ] && [ ! -n "${MACADDR6}" ]; then
    MACADDR6=`./macgen.sh "realmac" "eth5" ${MODEL}`
    writeConfigKey "extra_cmdline" "mac6" "${MACADDR6}"
  fi

  if [ $(/sbin/ifconfig | grep eth6 | wc -l) -gt 0 ] && [ ! -n "${MACADDR7}" ]; then
    MACADDR7=`./macgen.sh "realmac" "eth6" ${MODEL}`
    writeConfigKey "extra_cmdline" "mac7" "${MACADDR7}"
  fi

  if [ $(/sbin/ifconfig | grep eth7 | wc -l) -gt 0 ] && [ ! -n "${MACADDR8}" ]; then
    MACADDR8=`./macgen.sh "realmac" "eth7" ${MODEL}`
    writeConfigKey "extra_cmdline" "mac8" "${MACADDR8}"
  fi

  netif_num=$(readConfigKey "extra_cmdline" "netif_num")
  netif_num_cnt=$(cat $userconfigfile | grep \"mac | wc -l)
                    
  if [ $netif_num != $netif_num_cnt ]; then
    echo "netif_num = ${netif_num}"
    echo "number of mac addresses = ${netif_num_cnt}"       
    eval "echo \${MSG${tz}38}"
    eval "echo \${MSG${tz}35}"
    read answer
    return 1     
  fi  

  if [ "$netif_num" -ge 1 ] && [ "$netif_num" -le 8 ]; then
      declare -A mac_array
      duplicate_found=false
    
      # Loop through all MAC addresses
      for i in $(seq 1 $netif_num); do
        mac_var="MACADDR$i"
        mac_value="${!mac_var}"
        
        # Check if the MAC address is not NULL
        if [ -n "$mac_value" ]; then
          # Check if this MAC address already exists in our array
          if [ -n "${mac_array[$mac_value]+x}" ]; then
            duplicate_found=true
            break
          else
            # If not, add it to the array
            mac_array[$mac_value]=$i
          fi
        fi
      done
    
      # If a duplicate was found, print an error message and return
      if $duplicate_found; then
        echo "Duplicate MAC addresses found among the interfaces."
        read answer
        return 1
      fi
  else
    # If netif_num is out of valid range, print an error message and return
    echo "netif_num must be between 1 and 8."
    read answer
    return 1
  fi

}

###############################################################################
# Post Update for jot mode 
function postupdate() {
  my "${MODEL}" postupdate | tee "/home/tc/zpostupdate.log"
  echo "press any key to continue..."
  read answer
  return 0
}

###############################################################################
# Shows available language to user choose one
function langMenu() {

  dialog --backtitle "`backtitle`" --default-item "${LAYOUT}" --no-items \
    --menu "Choose a language" 0 0 $(dlgmenuheight 18) "English" "한국어" "日本語" "简体中文" "正體中文" "Русский" \
    "Français" "Deutsch" "Español" "Italiano" "brasileiro" \
    "Magyar" "bahasa_Indonesia" "Türkçe" "हिंदी" "عربي" \
    "አማርኛ" "ไทย" \
    2>${TMP_PATH}/resp
    
  [ $? -ne 0 ] && return
  resp=$(<${TMP_PATH}/resp)
  [ -z "${resp}" ] && return  
  
  case `<"${TMP_PATH}/resp"` in
    English) tz="US"; ucode="en_US";;
    한국어) tz="KR"; ucode="ko_KR";;
    日本語) tz="JP"; ucode="ja_JP";;
    简体中文) tz="CN"; ucode="zh_CN";;
    正體中文) tz="TW"; ucode="zh_TW";;
    Русский) tz="RU"; ucode="ru_RU";;
    Français) tz="FR"; ucode="fr_FR";;
    Deutsch) tz="DE"; ucode="de_DE";;
    Español) tz="ES"; ucode="es_ES";;
    Italiano) tz="IT"; ucode="it_IT";;
    brasileiro) tz="BR"; ucode="pt_BR";;
    Magyar) tz="HU"; ucode="hu_HU";;
    bahasa_Indonesia) tz="ID"; ucode="id_ID";;
    Türkçe) tz="TR"; ucode="tr_TR";;
    हिंदी) tz="IN"; ucode="hi_IN";;
    عربي) tz="EG"; ucode="ar_EG";;
    አማርኛ) tz="ET"; ucode="am_ET";;
    ไทย) tz="TH"; ucode="th_TH";;
  esac
  
  [ ! -d /usr/lib/locale ] && sudo mkdir /usr/lib/locale
  sudo localedef -c -i ${ucode} -f UTF-8 ${ucode}.UTF-8 > /dev/null 2>&1
  sudo localedef -f UTF-8 -i ${ucode} ${ucode}.UTF-8 > /dev/null 2>&1

  export LANG=${ucode}.UTF-8
  export LC_ALL=${ucode}.UTF-8
  set -o allexport
  
  writeConfigKey "general" "ucode" "${ucode}"  

  tz="ZZ"
  load_zz
  notify_config_saved now
  
  setSuggest $MODEL
  resetNvidiaIfUnsupported

  return 0

}

###############################################################################
# Shows available keymaps to user choose one
function keymapMenu() {
  dialog --backtitle "`backtitle`" --default-item "${LAYOUT}" --no-items \
    --menu "Choose a layout" 0 0 $(dlgmenuheight 7) "azerty" "colemak" \
    "dvorak" "fgGIod" "olpc" "qwerty" "qwertz" \
    2>${TMP_PATH}/resp
  [ $? -ne 0 ] && return
  LAYOUT="`<${TMP_PATH}/resp`"
  OPTIONS=""
  while read KM; do
    OPTIONS+="${KM::-5} "
  done < <(cd /usr/share/kmap/${LAYOUT}; ls *.kmap)
  dialog --backtitle "`backtitle`" --no-items --default-item "${KEYMAP}" \
    --menu "Choice a keymap" 0 0 $(dlgmenuheight $(echo ${OPTIONS} | wc -w)) ${OPTIONS} \
    2>/tmp/resp
  [ $? -ne 0 ] && return
  resp=`cat /tmp/resp 2>/dev/null`
  [ -z "${resp}" ] && return
  KEYMAP=${resp}
  writeConfigKey "general" "layout" "${LAYOUT}"
  writeConfigKey "general" "keymap" "${KEYMAP}"
  sed -i "/loadkmap/d" /opt/bootsync.sh
  echo "loadkmap < /usr/share/kmap/${LAYOUT}/${KEYMAP}.kmap &" >> /opt/bootsync.sh
  refresh_userconfig_hash
  notify_config_saved deferred
  restart
}

function backup() {

  echo "Cleaning redpill-load/cache directory for backup!"
  if [ -d /home/tc/old ]; then
    rm -rf /home/tc/old
  fi
  if [ -f /home/tc/oldpat.tar.gz ]; then
    rm -f /home/tc/oldpat.tar.gz
  fi  
  if [ -d /home/tc/redpill-load/cache ]; then
    rm -f /home/tc/redpill-load/cache/*
  fi  
  if [ -f /home/tc/custom-module ]; then
    rm -f /home/tc/custom-module
  fi

  echo "y"|rploader backup
  echo "press any key to continue..."
  read answer
  return 0
}

. /home/tc/burnloader.sh

# 2026-08-17: 부정확했던 부분 4가지를 보완.
#  1) DUMMY(팬텀) 판정을 ahci_port_cmd(AHCI 전용 sysfs 속성)에서 dmesg의
#     "<ataX>: DUMMY" 커널 메시지로 교체 - rploader.sh의 satamap과 동일한 기준이고,
#     드라이버 종류(AHCI 여부)와 무관하게 libata 코어가 남기는 메시지라 비-AHCI
#     컨트롤러에서 파일이 없어 조용히 "연결됨"으로 오분류되던 문제가 없다.
#  2) scsi_host 인덱스(P)로부터 libata ataN 번호를 "P+1"이라 추정하지 않고,
#     /sys/class/scsi_host/hostN/ata_port/ataX 심볼릭 경로에서 실제 번호를 읽는다.
#     컨트롤러가 섞여 있으면 P+1 가정이 실측과 어긋날 수 있었음.
#  3) 링크다운 포트를 목록에서 통째로 숨기던 것을 그만두고, 실재하는 빈 베이는
#     그대로(무색) 표시한다 - "숨김"이 오히려 실제 존재하는 빈 베이 수를 사용자가
#     과소평가하게 만드는 원인이었다. DUMMY로 확인된 포트만 빨간색으로 표시.
#  4) LSI/USB/NVME 구간에서 컨트롤러 하나가 scsi_host를 여러 개 노출하는 경우
#     PORT 변수에 개행 포함 여러 줄이 들어가 grep 리터럴 멀티라인 패턴이 되어
#     매칭이 깨지던 문제 - host 번호별로 개별 루프를 돌며 합산하도록 수정.
function showsata () {
      MSG=""
      NUMPORTS=0
      [ $(lspci -d ::106 | wc -l) -gt 0 ] && MSG+="\nATA:\n"
      for PCI in $(lspci -d ::106 | awk '{print $1}'); do
        NAME=$(lspci -s "${PCI}" | sed "s/\ .*://")
        MSG+="\Zb${NAME}\Zn\nPorts: "
        PORTS=$(ls -l /sys/class/scsi_host 2>/dev/null | grep "${PCI}" | awk -F'/' '{print $NF}' | sed 's/host//' | sort -n)
        for P in ${PORTS}; do
          ataid=$(basename "$(ls -d /sys/class/scsi_host/host${P}/ata_port/ata* 2>/dev/null | head -1)" 2>/dev/null)
          [ -z "${ataid}" ] && ataid="ata$((P + 1))"

          if dmesg 2>/dev/null | grep -q "${ataid}: DUMMY\$"; then
            MSG+="\Z1$(printf "%02d" ${P})\Zn "
          elif lsscsi -b 2>/dev/null | grep -v - | grep -q "\[${P}:"; then
            MSG+="\Z2$(printf "%02d" ${P})\Zn "
          else
            MSG+="$(printf "%02d" ${P}) "
          fi
          NUMPORTS=$((${NUMPORTS} + 1))
        done
        MSG+="\n"
      done
      [ $(lspci -d ::107 | wc -l) -gt 0 ] && MSG+="\nLSI:\n"
      for PCI in $(lspci -d ::107 | awk '{print $1}'); do
        NAME=$(lspci -s "${PCI}" | sed "s/\ .*://")
        PORTS=$(ls -l /sys/class/scsi_host 2>/dev/null | grep "${PCI}" | awk -F'/' '{print $NF}' | sed 's/host//' | sort -n)
        PORTNUM=0
        for PORT in ${PORTS}; do
          PORTNUM=$((PORTNUM + $(lsscsi -b 2>/dev/null | grep -v - | grep -c "\[${PORT}:")))
        done
        MSG+="\Zb${NAME}\Zn\nNumber: ${PORTNUM}\n"
        NUMPORTS=$((${NUMPORTS} + ${PORTNUM}))
      done
      [ $(ls -l /sys/class/scsi_host 2>/dev/null | grep usb | wc -l) -gt 0 ] && MSG+="\nUSB:\n"
      for PCI in $(lspci -d ::c03 | awk '{print $1}'); do
        NAME=$(lspci -s "${PCI}" | sed "s/\ .*://")
        PORTS=$(ls -l /sys/class/scsi_host 2>/dev/null | grep "${PCI}" | awk -F'/' '{print $NF}' | sed 's/host//' | sort -n)
        PORTNUM=0
        for PORT in ${PORTS}; do
          PORTNUM=$((PORTNUM + $(lsscsi -b 2>/dev/null | grep -v - | grep -c "\[${PORT}:")))
        done
        [ ${PORTNUM} -eq 0 ] && continue
        MSG+="\Zb${NAME}\Zn\nNumber: ${PORTNUM}\n"
        NUMPORTS=$((${NUMPORTS} + ${PORTNUM}))
      done
      [ $(lspci -d ::108 | wc -l) -gt 0 ] && MSG+="\nNVME:\n"
      for PCI in $(lspci -d ::108 | awk '{print $1}'); do
        NAME=$(lspci -s "${PCI}" | sed "s/\ .*://")
        PORTS=$(ls -l /sys/class/nvme 2>/dev/null | grep "${PCI}" | awk -F'/' '{print $NF}' | sed 's/nvme//' | sort -n)
        PORTNUM=0
        for PORT in ${PORTS}; do
          PORTNUM=$((PORTNUM + $(lsscsi -b 2>/dev/null | grep -v - | grep -c "\[N:${PORT}:")))
        done
        MSG+="\Zb${NAME}\Zn\nNumber: ${PORTNUM}\n"
        NUMPORTS=$((${NUMPORTS} + ${PORTNUM}))
      done
      MSG+="\n"
      MSG+="$(printf "\nTotal of ports: %s\n")" "${NUMPORTS}"
      MSG+="\nPorts with color \Z1red\Zn are confirmed DUMMY (phantom, kernel-flagged), color \Z2\Zbgreen\Zn has a drive connected, uncolored is a real empty bay."
      dialog --backtitle "$(backtitle)" --colors --title "Show SATA(s) # ports and drives" \
        --msgbox "${MSG}" 0 0
}

function cloneloader() {

  # 로더 디스크는 getloaderdisk() 가 blkid 의 파티션 UUID(6234-C863) 로 찾아
  # 전역 loaderdisk 에 넣어둔 값을 쓴다. 예전의
  #   mount | grep -i optional | grep cde
  # 는 TinyCore 의 마운트 구조(/mnt/sdX1/tce/optional)에만 맞는 패턴이라
  # Alpine(/media/sdb4, /mnt/alpine)에서는 아무것도 매칭되지 않는다. 그러면
  # tcrpdev 가 '/dev/' 가 되고, 아래 grep -v 가 후보를 전부 지워버려 "기록할
  # 디스크가 없다"로 조용히 끝난다(실기 80번 Alpine 에서 확인).
  #
  # 굽기와 달리 복제는 로더를 원본으로 읽어야 한다(아래 dd if=). 원본을
  # 특정하지 못하면 할 수 있는 일이 없으므로 여기서 중단한다.
  if [ -z "${loaderdisk}" ]; then
    echo "Cannot identify the running loader disk - clone aborted."
    echo "press any key to continue..."
    read answer
    return 1
  fi
  # 목록에서 제외할 실제 디스크 경로. 일반 NVMe/mmc/block 장치는
  # loaderdisk 끝의 'p'를 제거하고, Docker loop 모드에서는 별도 원본 이름을 쓴다.
  tcrpdev="/dev/${loaderdisk_raw:-${loaderdisk%p}}"
  # dd 원본으로 쓸 파티션 접두사는 반대로 'p' 를 살려야 한다
  # (/dev/nvme0n1p1 이지 /dev/nvme0n11 이 아니다).
  tcrpsrc="/dev/${loaderdisk}"
  listusb=()
  listusb+=( $(lsblk -o PATH,ROTA,TRAN | grep '/dev/sd' | grep -v ${tcrpdev} | grep -E '(1 usb|0 sata)' | awk '{print $1}' ) )

  if [ ${#listusb[@]} -eq 0 ]; then 
    echo "No Available USB or SSD, press any key continue..."
    read answer                       
    return 0   
  fi

  dialog --backtitle "`backtitle`" --no-items --colors \
    --menu "Choose a USB Stick or SSD for Clone Loader\n\Z1(Caution!) In the case of SSD, be sure to check whether it is a cache or data disk.\Zn" 0 0 $(dlgmenuheight ${#listusb[@]}) "${listusb[@]}" \
    2>${TMP_PATH}/resp
  [ $? -ne 0 ] && return
  resp=$(<${TMP_PATH}/resp)
  [ -z "${resp}" ] && return 

  loaderdev="`<${TMP_PATH}/resp`"

  echo "Backup Current TCRP-mshell loader to img file..."  
  sudo dd if=${tcrpsrc}1 of=${TMP_PATH}/tinycore-redpill.backup_p1.img status=progress bs=4M
  sudo dd if=${tcrpsrc}2 of=${TMP_PATH}/tinycore-redpill.backup_p2.img status=progress bs=4M
  sudo dd if=${tcrpsrc}3 of=${TMP_PATH}/tinycore-redpill.backup_p3.img status=progress bs=4M
  
  echo "Please wait a moment. Cloning is in progress..."  
  sudo dd if=${TMP_PATH}/tinycore-redpill.backup_p1.img of=${loaderdev}1 status=progress bs=4M
  sudo dd if=${TMP_PATH}/tinycore-redpill.backup_p2.img of=${loaderdev}2 status=progress bs=4M
  sudo dd if=${TMP_PATH}/tinycore-redpill.backup_p3.img of=${loaderdev}3 status=progress bs=4M
  
  echo "Cloning completed, press any key to continue..."
  read answer
  return 0
}

function add-addon() {

  [ "${1}" = "mac-spoof" ] && echo -n "(Warning) Enabling mac-spoof may compromise San Manager and VMM. Do you still want to add it? [yY/nN] : "
  [ "${1}" = "nvmesystem" ] && echo -n "Would you like to add nvmesystem? [yY/nN] : "
  if [ "${1}" = "vmtools-qemuga" ]; then
    if [ "${DMPM}" = "DDSML" ]; then
      echo "vmtools-qemuga requires EUDEV or DDSML+EUDEV mode. Aborting the add addon."
      echo "press any key to continue..."
      read answer
      return 1
    fi
    echo -n "Would you like to add vmtools-qemuga? [yY/nN] : "
  fi
  [ "${1}" = "dbgutils" ] && echo -n "Would you like to add dbgutils for error analysis? [yY/nN] : "

  readanswer
  if [ "${answer}" = "Y" ] || [ "${answer}" = "y" ]; then    
    jsonfile=$(jq ". |= .+ {\"${1}\": \"https://raw.githubusercontent.com/PeterSuh-Q3/tcrp-addons/main/${1}/rpext-index.json\"}" /home/tc/redpill-load/bundled-exts.json) && echo $jsonfile | jq . > /home/tc/redpill-load/bundled-exts.json    
    return 0
  else
    return 1
  fi
}

function del-addon() {
  jsonfile=$(jq "del(.[\"${1}\"])" ~/redpill-load/bundled-exts.json) && echo $jsonfile | jq . > ~/redpill-load/bundled-exts.json
}

# nvidiadriver 애드온이 발행하지 않는 플랫폼 목록. tcrp-addons 의
# nvidia-index.json 이 실제 발행 대상이라 여기가 진실의 원천이어야 맞지만,
# 매 모델선택마다 네트워크로 확인하는 건 무겁고 메뉴 조작 자체를 네트워크
# 의존으로 만든다. 대신 그 파일이 의도적으로 빼둔 플랫폼(denverton 은 DVA
# 순정모듈 요구사항 때문에, avoton/braswell/bromolow/cedarview 는 커널
# 3.10 이라 애초에 빌드 대상이 아님)을 여기 그대로 미러링한다. 이 목록이
# nvidia-index.json 과 벌어지면(신규 플랫폼 추가/제외) 여기도 같이
# 갱신해야 한다.
NVIDIA_UNSUPPORTED_PLATFORMS="denverton avoton braswell bromolow cedarview"

# 모델 확정 직후(플랫폼이 막 갱신된 시점) 호출한다. 지금 platform 이 위
# 목록에 있는데 NVIDIA_ENABLED 가 이전 세션에서 켜진 채로 남아있으면,
# 존재하지 않는 플랫폼의 애드온을 리빌드가 찾다가 실패한다 - DVA3219/
# DVA3221 을 고르기 전에 다른 모델에서 nvidiadriver 를 켜둔 적이 있으면
# 정확히 이 순서로 재현된다. bundled-exts.json 이 nvidiadriver 활성화의
# 진실의 원천이므로(주석 참고: NVIDIA_ENABLED 시작부 로직) del-addon 으로
# 직접 지우고, 표시용 거울값(general.nvidia_enabled)도 함께 되돌린다.
# setSuggest() 자체가 아니라 여기 별도 함수로 둔 이유: setSuggest 는 모델
# 목록을 그릴 때 후보 전체를 서브셸에서 미리보기용으로도 호출하는데(940번
# 줄), 그 시점에 del-addon 을 실행하면 사용자가 아직 아무것도 고르지 않은
# 상태에서 파일이 바뀌어버린다. 그래서 실제로 모델이 확정되는 지점에서만
# 명시적으로 불러야 한다.
function resetNvidiaIfUnsupported() {
  local base="${platform%%(*}"
  case " ${NVIDIA_UNSUPPORTED_PLATFORMS} " in
    *" ${base} "*)
      if [ "${NVIDIA_ENABLED}" = "true" ]; then
        del-addon "nvidiadriver"
        NVIDIA_ENABLED="false"
        writeConfigKey "general" "nvidia_enabled" "false"
        echo "nvidiadriver: ${base} 는 미지원 플랫폼이라 자동으로 비활성화했습니다 (빌드 오류 방지)"
      fi
      ;;
  esac
}

###############################################################################
# NVIDIA H/W transcoding driver — published SPK selection submenu.
# Writes the selected driver flavor/version and optional packages to user_config.json;
# functions.sh bakes them to /addons/nvidia.conf for the junior addon.
# Auto = leave nvidia_driver unset -> install.sh detects the GPU at boot.
function nvidiaMenu() {
  # $1 = 현재 선택된 모델의 커널버전(예: 5.10.55 / 4.4.302 / 4.4.180),
  # resolveLiveKver 로 호출부(메인 루프)에서 이미 계산해 전달한다.
  # 게시된 SPK 변형은 커널별로 분리되어 있으므로 그 교집합만 표시한다.
  local mykver="${1:-}"
  eval "MSG77=\"\${MSG${tz}77}\""
  eval "MSG78=\"\${MSG${tz}78}\""
  eval "MSG79=\"\${MSG${tz}79}\""
  eval "MSG80=\"\${MSG${tz}80}\""
  eval "MSG81=\"\${MSG${tz}81}\""
  eval "MSG82=\"\${MSG${tz}82}\""
  eval "MSG83=\"\${MSG${tz}83}\""
  eval "MSG84=\"\${MSG${tz}84}\""
  eval "MSG85=\"\${MSG${tz}85}\""
  eval "MSG131=\"\${MSG${tz}131}\""
  local RAW="https://raw.githubusercontent.com/PeterSuh-Q3/tcrp-addons/main/nvidiadriver/src"
  local plat="${platform%%(*}" idx=/tmp/nv-spk-index.json sup=/tmp/nv-support.json variant=""
  case "$mykver" in
    4.4.180) variant=kver4-dsm70 ;;
    4.4.302) variant=kver4-dsm72 ;;
    5.10.55) variant=kver5 ;;
  esac
  # Keep a failed or partial download from turning into an apparent version
  # list. The addon recipe independently pins the exact manifest checksum.
  if curl -fskL "${RAW}/nvidia-spk-index.json" -o "$idx.part" 2>/dev/null \
     && jq -e '.variants | type == "object"' "$idx.part" >/dev/null 2>&1; then
    mv -f "$idx.part" "$idx"
  else
    rm -f "$idx.part" "$idx"
  fi
  curl -fskL "${RAW}/nvidia-gpu-support.json" -o "$sup" 2>/dev/null

  # detect NVIDIA GPU on this box (= target for TCRP) via sysfs
  local gpuid=""
  for d in /sys/bus/pci/devices/*; do
    [ "$(cat "$d/vendor" 2>/dev/null)" = "0x10de" ] || continue
    case "$(cat "$d/class" 2>/dev/null)" in 0x0300*|0x0302*)
      gpuid="10de:$(sed 's/^0x//' "$d/device" 2>/dev/null)"; break ;; esac
  done
  local gname="Unknown" garch="" branch="" branches=""
  if [ -s "$sup" ]; then
    branch=$(jq -r --arg k "${mykver%%.*}" '.default_branch_by_kernel[$k] // .default_branch // empty' "$sup" 2>/dev/null)
    [ -n "$gpuid" ] && {
      gname=$(jq -r --arg g "$gpuid" '.gpus[$g].name // "Unknown"' "$sup")
      garch=$(jq -r --arg g "$gpuid" '.gpus[$g].arch // empty' "$sup" 2>/dev/null)
      branches=$(jq -r --arg g "$gpuid" '.gpus[$g].branches // [] | .[]' "$sup" 2>/dev/null)
    }
  fi
  local vers=""
  [ -n "$variant" ] && [ -s "$idx" ] && vers=$(jq -r --arg p "$plat" --arg v "$variant" '
    .variants[$v] as $entry |
    select($entry != null and (($entry.platforms // []) | index($p)) != null) |
    $entry.drivers | keys | reverse[]' "$idx" 2>/dev/null)
  local autover="" preferred
  for preferred in $branches; do
    autover=$(printf '%s\n' "$vers" | grep "^${preferred}\." | head -1)
    [ -n "$autover" ] && break
  done
  if [ -z "$autover" ] && [ -z "$branches" ]; then
    autover=$(printf '%s\n' "$vers" | grep "^${branch}\." | head -1)
    [ -n "$autover" ] || autover=$(printf '%s\n' "$vers" | head -1)
  fi

  local LETTERS="abcdefghijklmnopqrstuvwxy"   # z 는 Exit 전용으로 예약
  while true; do
    local cur ffon cron has flavon
    # bay/VMTOOLS/NVMES 등과 동일한 방식 - 매번 파일을 다시 읽지 않고
    # 시작 시점에 초기화해둔 전역변수(NVIDIA_DRIVER/NVIDIA_FFMPEG/
    # NVIDIA_ENABLED)를 그대로 쓴다. 변경 시에도 이 전역변수를 갱신하고
    # writeConfigKey 로 general.* 에 영구저장한다(아래 dispatch 참고).
    cur="${NVIDIA_DRIVER}"
    flavon="${NVIDIA_FLAVOR}"
    ffon="Off"; [ "${NVIDIA_FFMPEG}" = "true" ] && ffon="On"
    cron="Off"; [ "${NVIDIA_CR}" = "true" ] && cron="On"
    # enable/disable 상태만은 전역변수가 아니라 bundled-exts.json 을 직접
    # 본다 - 이 파일이 빌드가 실제로 읽는 곳이라 여기가 진실이고, 전역변수를
    # 믿었다가 둘이 어긋나면 "메뉴엔 ENABLED 인데 빌드엔 누락" 이 된다.
    has="no"
    [ "$(jq 'has("nvidiadriver")' ~/redpill-load/bundled-exts.json 2>/dev/null)" = "true" ] && has="yes"
    NVIDIA_ENABLED="false"; [ "$has" = "yes" ] && NVIDIA_ENABLED="true"

    local autolbl autosel=""
    [ -z "$cur" ] && autosel=" *"
    if [ -n "$gpuid" ]; then
      autolbl="$(printf "${MSG79}" "${gname}" "${gpuid}" "${autover:-none}")${autosel}"
    else
      autolbl="$(printf "${MSG78}" "${branch:-535}")${autosel}"
    fi

    # 문자키를 버전 문자열 자체가 아니라 목록에 오르는 순서대로 a,b,c...
    # 순차 부여(macAddressMenu 와 동일한 방식). kind[] 로 각 항목의 실제
    # 의미(auto/버전 고정값/ffmpeg 토글/enable-disable)를 함께 기록해두고
    # 응답을 받은 뒤 배열을 순회해 매칭한다.
    local -a keys=() labels=() kind=() verval=()
    keys+=("${LETTERS:0:1}"); labels+=("${autolbl}"); kind+=("auto"); verval+=("")
    local v mk sel
    for v in ${vers}; do
      mk=""
      [ -n "$gpuid" ] && [ "$(jq -r --arg g "$gpuid" --arg v "$v" '(.gpus[$g].verified // []) | index($v)' "$sup" 2>/dev/null)" != "null" ] && mk=" (verified)"
      [ -z "$mk" ] && [ -n "$gpuid" ] && [ "$(jq -r --arg g "$gpuid" --arg v "$v" '(.gpus[$g].build_ok // []) | index($v)' "$sup" 2>/dev/null)" != "null" ] && mk=" (build-ok)"
      sel=""; [ "$v" = "$cur" ] && sel=" *"
      keys+=("${LETTERS:${#keys[@]}:1}"); labels+=("${v}${mk}${sel}"); kind+=("ver"); verval+=("$v")
    done
    keys+=("${LETTERS:${#keys[@]}:1}"); labels+=("$(printf "${MSG80}" "${ffon}")"); kind+=("ffmpeg"); verval+=("")
    keys+=("${LETTERS:${#keys[@]}:1}"); labels+=("$(printf "${MSG131}" "${cron}")"); kind+=("crt"); verval+=("")
    if [ "$mykver" = "5.10.55" ] && printf '%s\n' "$vers" | grep -Eq '^(580|595)\.'; then
      sel=""; [ "$flavon" = "proprietary" ] && sel=" *"
      keys+=("${LETTERS:${#keys[@]}:1}")
      labels+=("Proprietary kernel module${sel} (broader GPU support)")
      kind+=("flavor"); verval+=("proprietary")
      sel=""; [ "$flavon" = "open" ] && sel=" *"
      keys+=("${LETTERS:${#keys[@]}:1}")
      labels+=("Open kernel module${sel} (Turing or newer)")
      kind+=("flavor"); verval+=("open")
    fi
    if [ "$has" = "yes" ]; then
      keys+=("${LETTERS:${#keys[@]}:1}"); labels+=("${MSG81}")
    else
      keys+=("${LETTERS:${#keys[@]}:1}"); labels+=("${MSG82}")
    fi
    kind+=("toggle"); verval+=("")
    # Exit 는 위치와 무관하게 항상 z 고정, 문구도 언어별 MSGID 를 쓰지 않고
    # "Exit" 리터럴로만 표기한다(요청사항).
    keys+=("z"); labels+=("Exit"); kind+=("exit"); verval+=("")

    > "${TMP_PATH}/menun"
    local i=0
    while [ $i -lt ${#keys[@]} ]; do
      echo "${keys[$i]} \"${labels[$i]}\"" >> "${TMP_PATH}/menun"
      i=$((i+1))
    done

    local status
    if [ "$has" = "yes" ]; then
      status="\Z2ENABLED\Zn — $(printf "${MSG84}" "${cur:-Auto}" "${ffon}")"
    else
      status="\Z1DISABLED\Zn — $(printf "${MSG84}" "${cur:-Auto}" "${ffon}")  ${MSG85}"
    fi
    [ "$mykver" = "5.10.55" ] && status="${status}  | module flavor: ${flavon}"
    if [ ! -s "$idx" ]; then
      status="${status}  \Z1SPK manifest unavailable\Zn"
    fi
    if [ -n "$cur" ] && ! printf '%s\n' "$vers" | grep -Fxq "$cur"; then
      status="${status}  \Z1${cur}: SPK unavailable for ${plat}/${mykver}\Zn"
    fi
    # 표준 OK/Cancel 방식(--no-cancel 미사용) - Cancel 버튼과 ESC 모두
    # 아래 [ $? -ne 0 ] 로 잡혀 상위 메뉴로 복귀한다. 목록 맨 아래 z(Exit)
    # 항목은 같은 동작을 명시적 메뉴 항목으로도 제공한다(가시성 목적).
    # --no-tags 를 빼서 a/b/c...z 태그 열을 화면에 그대로 보여준다. 이걸
    # 켜두면 태그값은 내부적으론 살아있지만 화면엔 안 보이고, 대신 dialog
    # 가 설명 문구의 첫 글자를 임의로 강조 표시해 인덱스가 아예 없는
    # 것처럼 보인다(실측 확인).
    dialog --clear --backtitle "`backtitle`" --colors \
      --menu "${MSG77}\n  ${MSG83}: ${status}" 0 0 \
      $(dlgmenuheight $(wc -l < "${TMP_PATH}/menun")) --file "${TMP_PATH}/menun" \
      2>${TMP_PATH}/respn
    [ $? -ne 0 ] && return
    local r; r=$(<${TMP_PATH}/respn); [ -z "$r" ] && return

    local matched="" i=0
    while [ $i -lt ${#keys[@]} ]; do
      if [ "$r" = "${keys[$i]}" ]; then
        matched="${kind[$i]}"
        case "$matched" in
          # version / Auto / ffmpeg = preference only (user_config); they do
          # NOT change the Status. Only Enable/Disable toggles the addon.
          # 다른 설정들(bay/vmtools-qemuga/nvmesystem 등)과 동일하게 전역변수를
          # 갱신하고 writeConfigKey 로 general.* 에 영구저장한다.
          auto)   NVIDIA_DRIVER=""; writeConfigKey "general" "nvidia_driver" "${NVIDIA_DRIVER}" ;;
          ver)    NVIDIA_DRIVER="${verval[$i]}"; writeConfigKey "general" "nvidia_driver" "${NVIDIA_DRIVER}" ;;
          ffmpeg) if [ "${NVIDIA_FFMPEG}" = "true" ]; then NVIDIA_FFMPEG="false"; else NVIDIA_FFMPEG="true"; fi
                  writeConfigKey "general" "nvidia_ffmpeg" "${NVIDIA_FFMPEG}" ;;
          crt)    if [ "${NVIDIA_CR}" = "true" ]; then NVIDIA_CR="false"; else NVIDIA_CR="true"; fi
                  writeConfigKey "general" "nvidia_container_runtime" "${NVIDIA_CR}" ;;
          flavor)
                  if [ "${verval[$i]}" = "open" ]; then
                    case "$garch" in Maxwell|Pascal|Volta|Kepler|Fermi|Tesla)
                      echo "Open NVIDIA kernel modules require a Turing-or-newer GPU; detected ${garch}."
                      sleep 2
                      continue ;;
                    esac
                  fi
                  NVIDIA_FLAVOR="${verval[$i]}"
                  writeConfigKey "general" "nvidia_flavor" "${NVIDIA_FLAVOR}" ;;
          toggle) if [ "$has" = "yes" ]; then
                    del-addon "nvidiadriver"; NVIDIA_ENABLED="false"          # Disable
                  else
                    add-addons "nvidiadriver"; NVIDIA_ENABLED="true"         # Enable (stays in submenu to show new Status)
                  fi
                  writeConfigKey "general" "nvidia_enabled" "${NVIDIA_ENABLED}" ;;
          exit)   return ;;
        esac
        notify_config_saved rebuild
        break
      fi
      i=$((i+1))
    done
    # exit 항목만 위에서 직접 return 하고, 나머지는 전부 루프 맨 위로
    # 돌아가 같은 하위메뉴를 갱신된 상태로 다시 그린다(요청사항) - 매번
    # 상위 메뉴로 튕겨나가 g 를 다시 눌러야 했던 것을 없앴다.
  done
}

function remote_package_source_revision() {
    local revision="${MSHELL_SOURCE_REVISION:-}" image_revision

    if [ -r /etc/mshell-builder.json ]; then
        image_revision="$(jq -er '.source_revision | select(type == "string")' /etc/mshell-builder.json)" || {
            echo "Remote package: builder image source revision is unavailable" >&2
            return 1
        }
        if [ -n "${revision}" ] && [ "${revision}" != "${image_revision}" ]; then
            echo "Remote package: source revision conflicts with builder image metadata" >&2
            return 1
        fi
        revision="${image_revision}"
    fi
    if [[ ! "${revision}" =~ ^[0-9a-f]{40}$ ]]; then
        echo "Remote package: a verified 40-character source revision is required" >&2
        return 1
    fi
    printf '%s\n' "${revision}"
}

function remote_package_builder_image_digest() {
    local digest="${MSHELL_BUILDER_IMAGE_DIGEST:-}"
    if [[ ! "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
        echo "Remote package: a verified sha256 builder image digest is required" >&2
        return 1
    fi
    printf '%s\n' "${digest}"
}

function remote_package_stage_files() {
    local stage="$1" p1_root="$2" p2_root="$3" p3_root="$4" automatic="${5:-false}"
    local part part_root file required friend_part rel size hash source_revision="" builder_image_digest=""

    if [ "${automatic}" = "true" ]; then
        source_revision="$(remote_package_source_revision)" || return 1
        builder_image_digest="$(remote_package_builder_image_digest)" || return 1
    fi

    # A package is an explicit replacement plan, so never derive paths from
    # an unchecked model/build string or silently accept an unknown boot mode.
    [[ "${MODEL:-}" =~ ^[A-Za-z0-9+_.-]+$ ]] &&
    [[ "${BUILD:-}" =~ ^[A-Za-z0-9+_.-]+$ ]] || {
        echo "Remote package: invalid model or DSM build" >&2
        return 1
    }
    [[ "${BIOS_CNT:-}" =~ ^[0-9]+$ ]] || {
        echo "Remote package: BIOS boot state is unknown" >&2
        return 1
    }
    case "${FRKRNL:-}" in
        YES|NO) ;;
        *) echo "Remote package: FRIEND boot state is unknown" >&2; return 1 ;;
    esac
    friend_part=3
    [ "${BIOS_CNT}" -eq 1 ] && [ "${FRKRNL}" = "YES" ] && friend_part=1

    mkdir -p "${stage}/p1/boot/grub" "${stage}/p2" "${stage}/p3" || return 1
    for part in 1 2 3; do
        case "${part}" in
            1) part_root="${p1_root}"; required="GRUB_VER zImage boot/grub/grub.cfg" ;;
            2) part_root="${p2_root}"; required="GRUB_VER zImage rd.gz grub_cksum.syno" ;;
            3) part_root="${p3_root}"; required="custom.gz initrd-dsm rd.gz zImage-dsm user_config.json xtcrp.tgz" ;;
        esac
        [ "${part}" -eq "${friend_part}" ] && required="${required} bzImage-friend initrd-friend"
        for file in ${required}; do
            if [ ! -f "${part_root}/${file}" ] || [ -L "${part_root}/${file}" ] ||
               [ ! -s "${part_root}/${file}" ] ||
               ! cp -- "${part_root}/${file}" "${stage}/p${part}/${file}"; then
                echo "Remote package: missing or unreadable P${part}/${file}" >&2
                return 1
            fi
        done
    done

    if ! tar -tzf "${stage}/p3/xtcrp.tgz" >/dev/null 2>&1; then
        echo "Remote package: invalid P3/xtcrp.tgz backup archive" >&2
        return 1
    fi
    if [ "${automatic}" = "true" ] &&
       tar -tvzf "${stage}/p3/xtcrp.tgz" 2>/dev/null |
         grep -Eq ' -> /mnt/loop[0-9]+p3/'; then
        echo "Remote package: P3/xtcrp.tgz still contains a disposable Docker loop path" >&2
        return 1
    fi
    if ! jq -e --arg model "${MODEL}" --arg build "${BUILD}" \
      '.general.model == $model and .general.version == $build' \
      "${stage}/p3/user_config.json" >/dev/null 2>&1; then
        echo "Remote package: P3 user_config.json does not match model/DSM build" >&2
        return 1
    fi
    # GRUB starts FRIEND; FRIEND later loads zImage-dsm/initrd-dsm from P3.
    # The base Alpine-only GRUB must not pass as a completed DSM build.
    if ! grep -Fq "menuentry 'Tiny Core Friend ${MODEL} ${BUILD}" "${stage}/p1/boot/grub/grub.cfg" ||
       ! grep -Eq '^[[:space:]]*linux[[:space:]]+/bzImage-friend([[:space:]]|$)' "${stage}/p1/boot/grub/grub.cfg" ||
       ! grep -Eq '^[[:space:]]*initrd[[:space:]]+/initrd-friend([[:space:]]|$)' "${stage}/p1/boot/grub/grub.cfg"; then
        echo "Remote package: P1 GRUB is not a completed DSM build" >&2
        return 1
    fi

    jq -n --arg model "${MODEL}" --arg dsm_build "${BUILD}" \
      --arg loader_build "${rploaderver:-}" --arg source_revision "${source_revision}" \
      --arg builder_image_digest "${builder_image_digest}" \
      '{schema:1,model:$model,dsm_build:$dsm_build,loader_build:$loader_build,files:[]} + (if $source_revision != "" then
          {source_revision:$source_revision,builder_image_digest:$builder_image_digest}
        else {} end)' \
      > "${stage}/manifest.json" || return 1
    for rel in p1/GRUB_VER p1/zImage p1/boot/grub/grub.cfg \
      p2/GRUB_VER p2/zImage p2/rd.gz p2/grub_cksum.syno \
      p3/custom.gz p3/initrd-dsm p3/rd.gz p3/zImage-dsm p3/user_config.json p3/xtcrp.tgz \
      "p${friend_part}/bzImage-friend" "p${friend_part}/initrd-friend"; do
        size="$(wc -c < "${stage}/${rel}" | tr -d '[:space:]')" || return 1
        hash="$(sha256sum "${stage}/${rel}" | awk '{print $1}')" || return 1
        jq --arg path "${rel}" --argjson size "${size}" --arg sha256 "${hash}" \
          '.files += [{source:$path,destination:$path,size:$size,sha256:$sha256}]' \
          "${stage}/manifest.json" > "${stage}/manifest.tmp" || return 1
        mv -- "${stage}/manifest.tmp" "${stage}/manifest.json" || return 1
    done
}

function remote_package_log() {
    printf '[REMOTE PACKAGE] %s\n' "$1"
}

function remote_package_publish() {
    local stage="$1" archive="$2" publish_sidecar="${3:-false}"
    local manifest manifest_tmp archive_tmp lock_dir manifest_published=false
    manifest="${archive%.tgz}.manifest.json"
    archive_tmp="${archive}.tmp.$$"
    manifest_tmp="${manifest}.tmp.$$"
    lock_dir="${archive}.publish-lock"

    if [ -e "${archive}" ] || [ -L "${archive}" ] ||
       { [ "${publish_sidecar}" = "true" ] && { [ -e "${manifest}" ] || [ -L "${manifest}" ]; }; }; then
        echo "Remote package: output archive or manifest already exists; refusing overwrite" >&2
        return 1
    fi
    if ! mkdir -m 0700 -- "${lock_dir}" 2>/dev/null; then
        echo "Remote package: another publisher owns ${lock_dir}; refusing to race" >&2
        return 1
    fi
    if [ -e "${archive}" ] || [ -L "${archive}" ] ||
       { [ "${publish_sidecar}" = "true" ] && { [ -e "${manifest}" ] || [ -L "${manifest}" ]; }; }; then
        rmdir -- "${lock_dir}"
        echo "Remote package: output appeared during publication; refusing overwrite" >&2
        return 1
    fi

    # Write both files under hidden temporary names on the shared output
    # filesystem. The manager only sees the final names after verification.
    [ "${publish_sidecar}" = "true" ] && remote_package_log "Creating and verifying package archive..."
    if ! tar -czf "${archive_tmp}" -C "${stage}" manifest.json p1 p2 p3 ||
       ! tar -tzf "${archive_tmp}" >/dev/null 2>&1; then
        rm -f -- "${archive_tmp}" "${manifest_tmp}"
        rmdir -- "${lock_dir}"
        echo "[REMOTE PACKAGE] FAILED at archive creation or verification" >&2
        return 1
    fi
    [ "${publish_sidecar}" = "true" ] && remote_package_log "Archive created and verified. Staging manifest..."
    if [ "${publish_sidecar}" = "true" ] && {
       ! cp -- "${stage}/manifest.json" "${manifest_tmp}" ||
       ! jq -e '.schema == 1 and (.files | length > 0)' "${manifest_tmp}" >/dev/null 2>&1 ||
       ! cmp -s "${stage}/manifest.json" "${manifest_tmp}"; }; then
        rm -f -- "${archive_tmp}" "${manifest_tmp}"
        rmdir -- "${lock_dir}"
        echo "[REMOTE PACKAGE] FAILED at manifest staging or verification" >&2
        return 1
    fi

    # For Docker output, publish the sidecar first and the archive last.
    # Manager discovery is keyed by the archive name, so its appearance means
    # both verified outputs are already present. Manual menu behavior remains
    # unchanged: its archive already contains manifest.json, without a sidecar.
    if [ "${publish_sidecar}" = "true" ]; then
        remote_package_log "Publishing manifest to shared output..."
        if ! mv -n -- "${manifest_tmp}" "${manifest}" || [ -e "${manifest_tmp}" ]; then
            rm -f -- "${archive_tmp}" "${manifest_tmp}"
            rmdir -- "${lock_dir}"
            echo "[REMOTE PACKAGE] FAILED at manifest publication" >&2
            return 1
        fi
        manifest_published=true
        remote_package_log "Publishing archive to shared output..."
    fi
    if ! mv -n -- "${archive_tmp}" "${archive}" || [ -e "${archive_tmp}" ]; then
        rm -f -- "${archive_tmp}" "${manifest_tmp}"
        if [ "${manifest_published}" = "true" ]; then rm -f -- "${manifest}"; fi
        rmdir -- "${lock_dir}"
        echo "[REMOTE PACKAGE] FAILED at archive publication" >&2
        return 1
    fi
    if ! tar -tzf "${archive}" >/dev/null 2>&1; then
        rm -f -- "${archive_tmp}" "${manifest_tmp}"
        rm -f -- "${archive}"
        if [ "${manifest_published}" = "true" ]; then rm -f -- "${manifest}"; fi
        rmdir -- "${lock_dir}"
        echo "[REMOTE PACKAGE] FAILED at final published archive verification" >&2
        return 1
    fi
    rmdir -- "${lock_dir}"

    echo "Remote package archive: ${archive}"
    [ "${publish_sidecar}" = "true" ] && echo "Remote package manifest: ${manifest}"
    return 0
}

function package_docker_build_after_backup() {
    local build_rc="${1:-1}"
    [ "${MSHELL_DOCKER_BUILDER:-0}" = "1" ] || return 0
    if [ "${build_rc}" -ne 0 ]; then
        echo "Remote package: build/backup did not complete successfully (rc=${build_rc}); packaging skipped." >&2
        return "${build_rc}"
    fi
    packing_loader --automatic
}

function packing_loader() {
    local part part_root stage stage_base archive output_dir automatic=false
    if [ "${1:-}" = "--automatic" ]; then
        [ "${MSHELL_DOCKER_BUILDER:-0}" = "1" ] || {
            echo "Remote package: automatic mode is restricted to Docker builder." >&2
            return 64
        }
        automatic=true
        remote_package_log "Starting automatic Docker package..."
        output_dir="${MSHELL_SHARED_OUTPUT_DIR:-${MSHELL_OUTPUT_DIR:-/out}}"
        if [ ! -d "${output_dir}" ] || [ ! -w "${output_dir}" ]; then
            echo "[REMOTE PACKAGE] FAILED at output directory check: ${output_dir}" >&2
            return 1
        fi
        archive="${output_dir}/remote.updatepack.${MODEL:-unknown}-${BUILD:-unknown}.tgz"
        remote_package_log "Output: ${archive}"
    else
        archive="/home/tc/remote.updatepack.${MODEL}-${BUILD}.tgz"
    fi

    [[ "${MODEL:-}" =~ ^[A-Za-z0-9+_.-]+$ ]] &&
    [[ "${BUILD:-}" =~ ^[A-Za-z0-9+_.-]+$ ]] || {
        echo "[REMOTE PACKAGE] FAILED at model/DSM build validation" >&2
        return 1
    }

    if [ "${automatic}" != "true" ]; then
        dialog --clear --backtitle "$(backtitle)" --yesno \
          "Pack the current loader's P1-P3 files for remote TCRP?\n\nOutput: ${archive}" 0 0 || return 0
    fi

    if [ -e "${archive}" ] || [ -L "${archive}" ] ||
       { [ "${automatic}" = "true" ] && { [ -e "${archive%.tgz}.manifest.json" ] || [ -L "${archive%.tgz}.manifest.json" ]; }; }; then
        echo "[REMOTE PACKAGE] FAILED at output collision check: ${archive} already exists" >&2
        if [ "${automatic}" != "true" ]; then
            dialog --clear --backtitle "$(backtitle)" --msgbox \
              "The package or manifest already exists and will not be overwritten:\n${archive}" 0 0
        fi
        return 1
    fi

    stage_base="${MSHELL_TMPDIR:-/dev/shm}"
    [ -d "${stage_base}" ] && [ -w "${stage_base}" ] || stage_base="${TMPDIR:-/tmp}"
    stage="$(mktemp -d "${stage_base%/}/remote.updatepack.XXXXXX")" || {
        echo "[REMOTE PACKAGE] FAILED at staging directory creation" >&2
        return 1
    }
    [ "${automatic}" = "true" ] && remote_package_log "Checking P1-P3 mounts..."
    for part in 1 2 3; do
        part_root="/mnt/${loaderdisk}${part}"
        if ! mount | grep -Fq " on ${part_root} "; then
            echo "[REMOTE PACKAGE] FAILED at P${part} mount check: ${part_root} is not mounted" >&2
            rm -rf -- "${stage}"
            if [ "${automatic}" != "true" ]; then
                dialog --clear --backtitle "$(backtitle)" --msgbox \
                  "P${part} is not mounted. No package was created." 0 0
            fi
            return 1
        fi
    done

    [ "${automatic}" = "true" ] && remote_package_log "P1-P3 mounts verified. Validating and staging required files and manifest..."
    if ! remote_package_stage_files "${stage}" \
      "/mnt/${loaderdisk}1" "/mnt/${loaderdisk}2" "/mnt/${loaderdisk}3" "${automatic}"; then
        rm -rf -- "${stage}"
        echo "[REMOTE PACKAGE] FAILED at required file or manifest validation/staging" >&2
        if [ "${automatic}" != "true" ]; then
            dialog --clear --backtitle "$(backtitle)" --msgbox \
              "Required loader files or provenance are missing/invalid. No package was created." 0 0
        fi
        return 1
    fi
    [ "${automatic}" = "true" ] && remote_package_log "Required files and manifest verified and staged."

    if ! remote_package_publish "${stage}" "${archive}" "${automatic}"; then
        rm -rf -- "${stage}"
        echo "[REMOTE PACKAGE] FAILED at archive/manifest publication" >&2
        if [ "${automatic}" != "true" ]; then
            dialog --clear --backtitle "$(backtitle)" --msgbox \
              "Remote loader package creation failed. No complete package was published." 0 0
        fi
        return 1
    fi
    rm -rf -- "${stage}"
    if [ "${automatic}" = "true" ]; then
        remote_package_log "Complete: archive ${archive} ($(wc -c < "${archive}" | tr -d '[:space:]') bytes); manifest ${archive%.tgz}.manifest.json ($(wc -c < "${archive%.tgz}.manifest.json" | tr -d '[:space:]') bytes)"
    fi
    if [ "${automatic}" != "true" ]; then
        dialog --clear --backtitle "$(backtitle)" --msgbox \
          "Remote loader package created and verified:\n${archive}" 0 0
        returnto "The entire process of packing the boot loader has been completed! Press any key to continue..."
    fi
}

function satadom_edit() {
    # SATA DOM is a SATA-only boot option.  The shared token updater removes
    # stale duplicates, preserves the config symlink, persists P3, and runs a
    # configuration consistency check.
    set_loader_cmdline_option sata "synoboot_satadom" "${1}"
    refresh_userconfig_hash
}

function i915_edit() {

  config_change_begin "i915 PSR" || return

  if [ "${I915MODE}" == "1" ]; then
      I915MODE="0"
      writeConfigKey "general" "i915mode" "${I915MODE}"
      # This option must apply whichever legacy USB/SATA boot path is used.
      # The common updater de-duplicates it and validates the resulting lines.
      set_loader_cmdline_option both "i915.enable_psr" "0"
      DISPLAYI915="Enable" 
  else
      I915MODE="1"
      writeConfigKey "general" "i915mode" "${I915MODE}"
      set_loader_cmdline_option both "i915.enable_psr" ""
      DISPLAYI915="Disable"
  fi

  sync_part_config
  refresh_userconfig_hash
  config_change_finish cmdline || return
}

function defaultchange() {

  [ "$(mount | grep /dev/${loaderdisk}1 | wc -l)" -eq 0 ] && mount /dev/${loaderdisk}1
  [ "$(mount | grep /dev/${loaderdisk}2 | wc -l)" -eq 0 ] && mount /dev/${loaderdisk}2

  # Get the list of boot entries and write to /tmp/menub
  grep -i menuentry /mnt/${loaderdisk}1/boot/grub/grub.cfg | awk -F \' '{print $2}' | sed 's/.*/"&"/' > /tmp/menub
  
  # Create an array of menu options with (*) for the default entry and index
  index=97 # ASCII code for 'a'
  echo "" > /tmp/menub2
  # Initialize default item
  default_item="a"
  
  while true; do
    # Get the default entry index from grub.cfg
    default_index=$(grep -m 1 -i "set default=" /mnt/${loaderdisk}1/boot/grub/grub.cfg | cut -d '=' -f2- | tr -d '[:space:]' | tr -d '"')
    
    # Update menu options with (*) for the default entry and index
    echo "" > /tmp/menub2
    
    while IFS= read -r line; do
        if [ $((index-97)) -eq $default_index ]; then
            echo "$(printf \\$(printf '%03o' $index)) \"(*) ${line:1:-1}\"" >> /tmp/menub2
        else
            echo "$(printf \\$(printf '%03o' $index)) \"${line:1:-1}\"" >> /tmp/menub2
        fi
        ((index++))
    done < /tmp/menub
    index=97 # Reset index for next iteration

    # Display the menu and get the selection
    dialog --clear --default-item ${default_item} --backtitle "`backtitle`" --colors \
    --menu "Choose a boot entry" 0 0 $(dlgmenuheight $(wc -l < /${TMP_PATH}/menub2)) --file /${TMP_PATH}/menub2 \
    2>${TMP_PATH}/resp
    [ $? -ne 0 ] && return
    
    case `<"${TMP_PATH}/resp"` in
      a) sudo sed -i "/set default=/cset default=\"0\"" /mnt/${loaderdisk}1/boot/grub/grub.cfg; default_item="a" ;;
      b) sudo sed -i "/set default=/cset default=\"1\"" /mnt/${loaderdisk}1/boot/grub/grub.cfg; default_item="b" ;;
      c) sudo sed -i "/set default=/cset default=\"2\"" /mnt/${loaderdisk}1/boot/grub/grub.cfg; default_item="c" ;;
      d) sudo sed -i "/set default=/cset default=\"3\"" /mnt/${loaderdisk}1/boot/grub/grub.cfg; default_item="d" ;;
      e) sudo sed -i "/set default=/cset default=\"4\"" /mnt/${loaderdisk}1/boot/grub/grub.cfg; default_item="e" ;;
      f) sudo sed -i "/set default=/cset default=\"5\"" /mnt/${loaderdisk}1/boot/grub/grub.cfg; default_item="f" ;;
      g) sudo sed -i "/set default=/cset default=\"6\"" /mnt/${loaderdisk}1/boot/grub/grub.cfg; default_item="g" ;;
      *) return;;
    esac
    
  done
  echo "GRUB configuration file modified successfully."
}

function changesatadom() {
  rm -f "${TMP_PATH}/menub"
  {
    echo "0 \"Disable SATA DOM\""
    echo "1 \"Native SATA DOM(SYNO)\""
    echo "2 \"Fake SATA DOM(Redpill)\""
  } >"${TMP_PATH}/menub"
  dialog --clear --default-item "${SATADOM}" --backtitle "`backtitle`" --colors --menu "Choose a mode(Only supported for kernel version 4)" 0 0 $(dlgmenuheight $(wc -l < "${TMP_PATH}/menub")) --file /${TMP_PATH}/menub  2>${TMP_PATH}/resp
  [ $? -ne 0 ] && return
  resp="$(cat "${TMP_PATH}/resp" 2>/dev/null)"
  [ -z "${resp}" ] && return
  config_change_begin "SATA DOM" || return
  satadom_edit "${resp}"
  config_change_finish cmdline || return
  
  SATADOM="${resp}"
  if [ "${SATADOM}" = "0" ]; then
    DOMKIND="Disable"
  elif [ "${SATADOM}" = "1" ]; then
    DOMKIND="Native"
  else
    DOMKIND="Fake"
  fi
}

function additional() {

  [ $(cat ~/redpill-load/bundled-exts.json | jq 'has("mac-spoof")') = true ] && spoof="Remove" || spoof="Add"
  [ $(cat ~/redpill-load/bundled-exts.json | jq 'has("dbgutils")') = true ] && dbgutils="Remove" || dbgutils="Add"
  SATADOM=$(jq -r '.general.sata_line | split(" ")[] | select(startswith("synoboot_satadom=")) | ltrimstr("synoboot_satadom=") | .[0:1]' /home/tc/user_config.json)
  if [ "${SATADOM}" = "0" ]; then
    DOMKIND="Disable"
  elif [ "${SATADOM}" = "1" ]; then
    DOMKIND="Native"
  else
    DOMKIND="Fake"
  fi
  
  [ "${I915MODE}" == "1" ] && DISPLAYI915="Disable" || DISPLAYI915="Enable"

  eval "MSG50=\"\${MSG${tz}50}\""
  eval "MSG51=\"\${MSG${tz}51}\""
  eval "MSG53=\"\${MSG${tz}53}\""
  eval "MSG54=\"\${MSG${tz}54}\""
  eval "MSG55=\"\${MSG${tz}55}\""
  eval "MSG11=\"\${MSG${tz}11}\""  
  eval "MSG60=\"\${MSG${tz}60}\""
  eval "MSG61=\"\${MSG${tz}61}\""
  eval "MSG62=\"\${MSG${tz}62}\""
  eval "MSG63=\"\${MSG${tz}63}\""
  eval "MSG121=\"\${MSG${tz}121}\""
  eval "MSG122=\"\${MSG${tz}122}\""
  eval "MSG123=\"\${MSG${tz}123}\""
  eval "MSG88=\"\${MSG${tz}88}\""
  eval "MSG87=\"\${MSG${tz}87}\""
  local acpi_sensor_status acpi_sensor_enabled acpi_sensor_value

  default_resp="l"

  while true; do
    [ "${PREVENT_INIT}" = "ON" ] && PREVENT_STATUS="Enabled" || PREVENT_STATUS="Disabled"
    # dtsmapping(구 c) 은 최상위 z(build-pre-option) 하위메뉴 3번 항목으로
    # 이동했다 - 여기서는 제거.
    eval "echo \"l \\\"${MSG60}\\\"\"" > "${TMP_PATH}/menua"
    eval "echo \"a \\\"${spoof} ${MSG50}\\\"\"" >> "${TMP_PATH}/menua"
    eval "echo \"y \\\"${dbgutils} ${MSG121}\\\"\"" >> "${TMP_PATH}/menua"
    eval "echo \"j \\\"$(printf "${MSG122}" "${DOMKIND}") \\\"\"" >> "${TMP_PATH}/menua"
    [ "${platform}" = "geminilake(DT)" ]||[ "${platform}" = "apollolake" ] && eval "echo \"z \\\"$(printf "${MSG123}" "${DISPLAYI915}") \\\"\"" >> "${TMP_PATH}/menua"
    if jq -e '(.general.usb_line // "" | split(" ") | index("acpi_enforce_resources=lax")) != null or (.general.sata_line // "" | split(" ") | index("acpi_enforce_resources=lax")) != null' "${userconfigfile}" >/dev/null 2>&1; then
      acpi_sensor_enabled="true"
      acpi_sensor_status="${MSGZZ201}"
    else
      acpi_sensor_enabled="false"
      acpi_sensor_status="${MSGZZ202}"
    fi
    echo "v \"$(printf "${MSGZZ200}" "${acpi_sensor_status}")\"" >> "${TMP_PATH}/menua"
    eval "echo \"b \\\"${MSG51}: ${PREVENT_STATUS}\\\"\"" >> "${TMP_PATH}/menua"
    eval "echo \"d \\\"${MSG53}\\\"\"" >> "${TMP_PATH}/menua"
    eval "echo \"e \\\"${MSG54}\\\"\"" >> "${TMP_PATH}/menua"
    eval "echo \"f \\\"${MSG55}\\\"\"" >> "${TMP_PATH}/menua"
    eval "echo \"i \\\"${MSG63}\\\"\"" >> "${TMP_PATH}/menua"
    eval "echo \"k \\\"${MSG11}\\\"\"" >> "${TMP_PATH}/menua"
    eval "echo \"q \\\"${MSG88}\\\"\"" >> "${TMP_PATH}/menua"
    eval "echo \"w \\\"${MSG87}\\\"\"" >> "${TMP_PATH}/menua"
    dialog --clear --default-item ${default_resp} --backtitle "`backtitle`" --colors \
      --menu "Choose a option" 0 0 $(dlgmenuheight $(wc -l < "${TMP_PATH}/menua")) --file "${TMP_PATH}/menua" \
    2>${TMP_PATH}/resp
    [ $? -ne 0 ] && return

    case `<"${TMP_PATH}/resp"` in
    l) defaultchange; default_resp="l";;
    a) 
      [ "${spoof}" = "Add" ] && add-addon "mac-spoof" || del-addon "mac-spoof"
      [ $(cat ~/redpill-load/bundled-exts.json | jq 'has("mac-spoof")') = true ] && spoof="Remove" || spoof="Add"
      notify_config_saved rebuild
      default_resp="a"
      ;;
    y) 
      [ "${dbgutils}" = "Add" ] && add-addon "dbgutils" || del-addon "dbgutils"
      [ $(cat ~/redpill-load/bundled-exts.json | jq 'has("dbgutils")') = true ] && dbgutils="Remove" || dbgutils="Add"
      notify_config_saved rebuild
      default_resp="y"
      ;;
    j) changesatadom; default_resp="j";;
    z)
      #[ "$MACHINE" = "VIRTUAL" ] && echo "VIRTUAL Machine is not supported..." && read answer && continue
      i915_edit
      default_resp="z"
      ;;
    v)
      if [ "${acpi_sensor_enabled}" = "false" ]; then
        dialog --clear --backtitle "`backtitle`" --colors --title "ACPI" --yesno "${MSGZZ203}" 0 0 || continue
        acpi_sensor_value="lax"
      else
        acpi_sensor_value=""
      fi
      config_change_begin "ACPI sensor resource checks" || return
      if ! set_loader_cmdline_option both "acpi_enforce_resources" "${acpi_sensor_value}"; then
        config_change_reject
        continue
      fi
      config_change_finish cmdline || continue
      default_resp="v"
      ;;
    b) prevent; default_resp="b";;
    d) viewerrorlog; default_resp="d";;
    e) burnloader; default_resp="e";;
    f) cloneloader; default_resp="f";;
    i) packing_loader; default_resp="i";;
    k) keymapMenu; default_resp="k";;
    q) showAutoUpdateMenu; default_resp="q";;
    w) select_and_run_menu_dynamic; default_resp="w";;
    *) return;;
    esac
    
  done
}

function synopart() {

  default_resp="a"
  cfg_file="/mnt/${loaderdisk}1/boot/grub/grub.cfg"
  entry_title="menuentry 'Mount Syno BTRFS Vol Rescue (with Alpine 3.8)'"

  eval "MSG08=\"\${MSG${tz}08}\""
  eval "MSG09=\"\${MSG${tz}09}\""
  eval "MSG19=\"\${MSG${tz}19}\""
  eval "MSG64=\"\${MSG${tz}64}\""
  eval "MSG65=\"\${MSG${tz}65}\""
  eval "MSG66=\"\${MSG${tz}66}\""
  eval "MSG68=\"\${MSG${tz}68}\""
  eval "MSG69=\"\${MSG${tz}124}\""
  eval "MSG61=\"\${MSG${tz}61}\""
  eval "MSG62=\"\${MSG${tz}62}\""

  while true; do
    eval "echo \"a \\\"${MSG08}\\\"\""                  > "${TMP_PATH}/menuc"
    eval "echo \"b \\\"${MSG09}\\\"\""                  >> "${TMP_PATH}/menuc"
    eval "echo \"c \\\"${MSG19}\\\"\""                  >> "${TMP_PATH}/menuc"
    eval "echo \"d \\\"${MSG64}\\\"\""                  >> "${TMP_PATH}/menuc"
    eval "echo \"f \\\"${MSG65}\\\"\""                  >> "${TMP_PATH}/menuc"
    eval "echo \"g \\\"${MSG66}\\\"\""                  >> "${TMP_PATH}/menuc"
    # h/m were moved here from Additional Features. The existing h format
    # action moves to j to avoid a key collision.
    if [ "$FRKRNL" = "NO" ] && [ "${platform}" != "epyc7002(DT)" ] && \
       [ "${platform}" != "epyc7003ntb(DT)" ] && [ "${platform}" != "epyc7003(DT)" ] && \
       [ "${platform}" != "icelaked(DT)" ]; then
      eval "echo \"h \\\"${MSG61}${SHR_EX_TEXT}\\\"\"" >> "${TMP_PATH}/menuc"
    fi
    eval "echo \"i \\\"${MSG69}\\\"\""                  >> "${TMP_PATH}/menuc"
    eval "echo \"j \\\"${MSG68}\\\"\""                  >> "${TMP_PATH}/menuc"
    printf 'k "%s"\n' "$(gettext 'tcrp' 'Initialize Disks (excluding loader)')" >> "${TMP_PATH}/menuc"
    if [ "$FRKRNL" = "NO" ] && [ "${platform}" != "epyc7002(DT)" ] && \
       [ "${platform}" != "epyc7003ntb(DT)" ] && [ "${platform}" != "epyc7003(DT)" ] && \
       [ "${platform}" != "icelaked(DT)" ]; then
      eval "echo \"m \\\"${MSG62}\\\"\"" >> "${TMP_PATH}/menuc"
    fi
    dialog --clear --default-item ${default_resp} --backtitle "`backtitle`" --colors \
      --menu "Choose a option" 0 0 $(dlgmenuheight $(wc -l < "${TMP_PATH}/menuc")) --file "${TMP_PATH}/menuc" \
    2>${TMP_PATH}/respc
    [ $? -ne 0 ] && return

    case `<"${TMP_PATH}/respc"` in
    a) changeDSMPassword; default_resp="a" ;;
    b) addNewDSMUser; default_resp="b" ;;
    c) CleanSystemPart clean; default_resp="c" ;;
    d) fixBootEntry; default_resp="d" ;;
    k) diskInitializeMenu; default_resp="k";;
    f) mountvol; default_resp="f";;
    g) 
       if ! grep -qF "$entry_title" "$cfg_file"; then
         alpine38entry | sudo tee --append "$cfg_file"
       fi
       get_alpine38
       default_resp="g"
       ;;
    j) CleanSystemPart format; default_resp="j" ;;
    i) checkExpandMd0; default_resp="i" ;;
    h) inject_loader && chk_shr_ex; default_resp="h";;
    m) remove_loader && chk_shr_ex; default_resp="m";;
    *) return;;
    esac
    
  done
}

# Restore the saved nvmesystem choice after redpill-load is freshly cloned.
# Never interpret a missing/invalid addon list as a successful restoration.
function setNvmeSystemAddon() {
  local bundled="/home/tc/redpill-load/bundled-exts.json" tmp operation="${1:-}"
  case "$operation" in enable|disable) ;; *) return 1 ;; esac
  # A cleaned checkout is recreated before the next build. The persistent
  # user_config selection remains authoritative until that happens.
  if [ ! -e /home/tc/redpill-load ] && [ ! -L /home/tc/redpill-load ]; then
    return 0
  fi
  [ -f "$bundled" ] && jq -e 'type == "object"' "$bundled" >/dev/null 2>&1 || return 1
  tmp=$(mktemp "${bundled}.nvmesystem.XXXXXX") || return 1
  if jq --arg operation "$operation" --arg url 'https://raw.githubusercontent.com/PeterSuh-Q3/tcrp-addons/main/nvmesystem/rpext-index.json' \
      'if $operation == "enable" then . + {nvmesystem:$url} elif $operation == "disable" then del(.nvmesystem) else error("invalid operation") end' \
      "$bundled" > "$tmp" && mv -f "$tmp" "$bundled"; then
    return 0
  else
    rm -f "$tmp"
    return 1
  fi
}

function reconcileNvmeSystemMenu() {
  local bundled="/home/tc/redpill-load/bundled-exts.json"
  [ "$(readConfigKey general nvmesystem)" = "true" ] || return 0
  if [ ! -e /home/tc/redpill-load ] && [ ! -L /home/tc/redpill-load ]; then
    return 0
  fi
  [ -f "$bundled" ] && jq -e 'type == "object"' "$bundled" >/dev/null 2>&1 || return 1
  jq -e 'has("nvmesystem")' "$bundled" >/dev/null 2>&1 && return 0
  setNvmeSystemAddon enable || return 1
  echo '[nvmesystem] Restored saved selection in bundled-exts.json.'
}

# A failed build can clean the checkout while leaving the menu running.
# Recreate it before validating/applying selections, not on every menu redraw.
function prepareNvmeSystemSources() {
  local repo="/home/tc/redpill-load" bundled="/home/tc/redpill-load/bundled-exts.json"
  if [ ! -e "$repo" ] && [ ! -L "$repo" ]; then
    if ! (cd /home/tc && gitclone); then
      dialog --msgbox "$(gettext 'tcrp' 'Could not download the loader source. Check network and DNS connectivity, then retry.')" 0 0
      return 1
    fi
  fi
  if [ ! -f "$bundled" ] || ! jq -e 'type == "object"' "$bundled" >/dev/null 2>&1; then
    dialog --msgbox "$(gettext 'tcrp' 'The loader addon list is missing or invalid. Check the loader source and file permissions.')" 0 0
    return 1
  fi
  return 0
}

function nvmeSystemMenuEnabled() {
  local bundled="/home/tc/redpill-load/bundled-exts.json"
  if [ ! -e /home/tc/redpill-load ] && [ ! -L /home/tc/redpill-load ]; then
    [ "$(readConfigKey general nvmesystem)" = "true" ]
  else
    jq -e 'type == "object" and has("nvmesystem")' "$bundled" >/dev/null 2>&1
  fi
}

# Only offer guidance when every discovered data disk is NVMe, and the loader
# disk is positively identified. Optical, loop and device-mapper nodes are not
# disks; a missing/unknown transport or any non-NVMe disk makes this fail safe.
function onlyNvmeDataDisks() {
  local loader="${loaderdisk_raw:-${loaderdisk:-}}" disks
  [ "${MSHELL_DOCKER_BUILDER:-0}" != "1" ] || return 1
  loader="${loader#/dev/}"
  [[ "$loader" =~ ^(nvme[0-9]+n[0-9]+|mmcblk[0-9]+)p$ ]] && loader="${loader%p}"
  [ -n "$loader" ] || return 1
  disks=$(lsblk -dn -o NAME,TYPE,TRAN 2>/dev/null) || return 1
  printf '%s\n' "$disks" | awk -v loader="$loader" '
    $2 == "disk" {
      if ($1 == loader) { found=1; next }
      count++
      if ($1 !~ /^nvme[0-9]+n[0-9]+$/ || $3 != "nvme") other=1
    }
    END { exit !(found && count > 0 && !other) }
  '
}

function offerNvmeSystemBeforeBuild() {
  local bundled="/home/tc/redpill-load/bundled-exts.json" message
  reconcileNvmeSystemMenu || return 1
  jq -e 'type == "object" and has("nvmesystem")' "$bundled" >/dev/null 2>&1 && return 1
  onlyNvmeDataDisks || return 1
  message=$(gettext 'tcrp' 'Only NVMe data disks were detected. The nvmesystem addon may be required for an NVMe-only system. Open the build options to review and enable it?')
  if dialog --backtitle "$(backtitle)" --title 'nvmesystem' --yesno "$message" 0 0; then
    build-pre-option f
    return 0
  fi
  return 1
}

function build-pre-option() {

  # a(selectldrmode), b(seleudev) 는 최상위 메뉴의 k/c 가 여기로 종속된
  # 것이다 - 문구(MSG06/MSG01)는 원래 최상위에서 쓰던 것을 그대로 재사용
  # (MSGID 변경 없음). 최초 진입 시 a(구 k)가 디폴트 인덱스로 선택된다.
  # 캐시 패널 크기는 e, NVMe/vmtools-qemuga/sanmanager-repair 항목은 f/g/h에 배치.
  default_resp="${1:-a}"

  MSG64="vmtools-qemuga addon"
  MSG65="sanmanager repair (Use only when package issue occurs)"

  while true; do
    reconcileNvmeSystemMenu || echo '[nvmesystem] Could not restore saved addon selection.' >&2
    # vmtoolsaction/nvmeaction 은 최상위 Main loop 에서만 재계산되므로, 이
    # 함수 자신의 while 루프 안에서 f)/g)/h) 토글을 반복해도 그 값이 갱신되지
    # 않아 화면에는 한 번 나갔다 다시 들어와야 반영되는 문제가 실기에서
    # 확인됐다(2026-08-27). 매 반복마다 bundled-exts.json을 직접 다시
    # 확인해 최신 상태를 보장한다.
    if jq -e 'has("vmtools-qemuga")' /home/tc/redpill-load/bundled-exts.json >/dev/null 2>&1; then
      VMTOOLS="true"; vmtoolsaction="Enabled"
    else
      VMTOOLS="false"; vmtoolsaction="Disabled"
    fi
    if jq -e 'has("sanmanager-repair")' /home/tc/redpill-load/bundled-exts.json >/dev/null 2>&1; then
      SANMANAGER_REPAIR="true"; sanmanagerrepairaction="Enabled"
    else
      SANMANAGER_REPAIR="false"; sanmanagerrepairaction="Disabled"
    fi
    if nvmeSystemMenuEnabled; then
      NVMES="true"; nvmeaction="Enabled"
    else
      NVMES="false"; nvmeaction="Disabled"
    fi
    eval "echo \"a \\\"\${MSG${tz}06} (${drmmode}, ${MDLNAME}:${MLMETHOD})\\\"\""  > "${TMP_PATH}/menud"
    eval "echo \"b \\\"\${MSG${tz}01}, (${DMPM})\\\"\""                          >> "${TMP_PATH}/menud"
    # c(dtsmapping) 는 additional() 메뉴(n) 의 1번 항목이었던 것이 여기 3번
    # 항목으로 옮겨온 것 - 문구(MSG52) 그대로 재사용, MSGID 변경 없음.
    eval "echo \"c \\\"\${MSG${tz}52}\\\"\""                                    >> "${TMP_PATH}/menud"
    eval "echo \"e \\\"\${MSG${tz}132} (${SSDBAY:-1X1})\\\"\""                  >> "${TMP_PATH}/menud"
    eval "echo \"f \\\"\${MSG${tz}57} (${nvmeaction})\\\"\""                    >> "${TMP_PATH}/menud"
    eval "echo \"g \\\"\${MSG64} (${vmtoolsaction})\\\"\""                     >> "${TMP_PATH}/menud"
    echo "h \"${MSG65} (${sanmanagerrepairaction})\""                       >> "${TMP_PATH}/menud"
    SYNO_MODULE_RESTORE=$(readConfigKey "general" "synology_module_restore")
    if [ "${SYNO_MODULE_RESTORE}" = "true" ]; then
      synologyrestoreaction="$(gettext "tcrp" "Enabled")"
    else
      synologyrestoreaction="$(gettext "tcrp" "Disabled")"
    fi
    if [ "$(readConfigKey general modulename)" != "all-modules" ] || \
       [ "$(readConfigKey general mlmethod)" != "PML" ] || \
       ! mshellDetourBmi2ModeCandidate "$(readConfigKey general model)" \
        "$(readConfigKey general version)" all-modules:PML >/dev/null 2>&1; then
      echo "i \"${MSGZZ255} (${synologyrestoreaction})\"" >> "${TMP_PATH}/menud"
    fi
    echo "z exit"                                                               >> "${TMP_PATH}/menud"

    dialog --clear --default-item ${default_resp} --backtitle "`backtitle`" --colors \
      --menu "Choose a option" 0 0 $(dlgmenuheight $(wc -l < "${TMP_PATH}/menud")) --file "${TMP_PATH}/menud" \
    2>${TMP_PATH}/respd
    [ $? -ne 0 ] && return

    case `<"${TMP_PATH}/respd"` in
    a) selectldrmode ;    NEXT="z" ;;
    b) seleudev      ;    NEXT="z" ;;
    c) dtsmapping    ;    NEXT="z" ;;
    e) cachepanel;        NEXT="z" ;;
    f)
      # g)(vmtools-qemuga)와 동일한 방식 - add-addon()의 "추가하시겠습니까? [yY/nN]"
      # 프롬프트는 여기선 건너뛴다(위험 경고 dialog가 이미 실질적인 확인
      # 역할을 하므로 이중 확인은 불필요, menu.sh test에서 이 프롬프트 때문에
      # 토글이 막히는 문제도 vmtools-qemuga에서 실기로 확인됨). bundled-exts.json을
      # 직접 다뤄 확실히 반영한다.
      if [ "${NVMES}" = "false" ]; then
        dialog --colors --title "\Z1WARNING - EXPERIMENTAL FEATURE\Zn" --yesno \
          "\Z1\ZbUsing NVMe as a STANDALONE (single) volume is still EXPERIMENTAL and HIGHLY RISKY.\Zn\n\n\
This configuration is NOT officially supported and may cause data loss or boot failure.\n\n\
\Z1\ZbFor a STABLE setup, it is STRONGLY RECOMMENDED to install at least ONE additional SATA disk.\Zn\n\n\
Do you really want to continue enabling nvmesystem?" 0 0
        if [ $? -ne 0 ]; then
          continue
        fi
        setNvmeSystemAddon enable || {
            dialog --msgbox "$(gettext 'tcrp' 'Could not update or save the nvmesystem selection. Check the loader configuration.')" 0 0
            continue
          }
        NVMES="true"
        BLOCK_DDSML="Y"
        DMPM="EUDEV"
      else
        setNvmeSystemAddon disable || {
          dialog --msgbox "$(gettext 'tcrp' 'Could not update or save the nvmesystem selection. Check the loader configuration.')" 0 0
          continue
        }
        NVMES="false"
        BLOCK_DDSML="N"
        DMPM="DDSML"
      fi
      if ! writeConfigKey "general" "nvmesystem" "${NVMES}"; then
        if [ "${NVMES}" = "true" ]; then setNvmeSystemAddon disable || true; else setNvmeSystemAddon enable || true; fi
        dialog --msgbox "$(gettext 'tcrp' 'Could not update or save the nvmesystem selection. Check the loader configuration.')" 0 0
        continue
      fi
      writeConfigKey "general" "devmod" "${DMPM}"
      notify_config_saved rebuild
      NEXT="z" ;;
    g)
      # 메뉴 표시가 이미 (Enabled)/(Disabled)로 현재 상태를 보여주고 있으니,
      # "추가하시겠습니까? [yY/nN]" 확인 질문 없이 그 자리에서 바로 토글한다
      # (add-addon()의 대화형 확인은 여기선 생략 - menu.sh test에서 이 프롬프트
      # 때문에 토글 자체가 막히는 것도 실기에서 확인됨).
      if [ "${VMTOOLS}" = "false" ]; then
        if [ "${DMPM}" = "DDSML" ]; then
          dialog --clear --backtitle "`backtitle`" --msgbox "vmtools-qemuga requires EUDEV or DDSML+EUDEV mode." 0 0
        else
          del-addon "vmtools-qemuga"
          jsonfile=$(jq --arg url "https://raw.githubusercontent.com/PeterSuh-Q3/tcrp-addons/main/vmtools-qemuga/rpext-index.json" \
            '. + {"vmtools-qemuga": $url}' /home/tc/redpill-load/bundled-exts.json) \
            && echo "${jsonfile}" | jq . > /home/tc/redpill-load/bundled-exts.json
          VMTOOLS="true"
        fi
      else
        del-addon "vmtools-qemuga"
        VMTOOLS="false"
      fi
      writeConfigKey "general" "vmtools-qemuga" "${VMTOOLS}"
      notify_config_saved rebuild
      NEXT="z" ;;
    h)
      # vmtools-qemuga와 같이 현재 선택을 즉시 토글하고, 다음 빌드에서도 유지할
      # 사용자 의도를 general.sanmanager-repair에 기록한다.
      if [ "${SANMANAGER_REPAIR}" = "false" ]; then
        del-addon "sanmanager-repair"
        jsonfile=$(jq --arg url "https://raw.githubusercontent.com/PeterSuh-Q3/tcrp-addons/main/sanmanager-repair/rpext-index.json" \
          '. + {"sanmanager-repair": $url}' /home/tc/redpill-load/bundled-exts.json) \
          && echo "${jsonfile}" | jq . > /home/tc/redpill-load/bundled-exts.json
        SANMANAGER_REPAIR="true"
      else
        del-addon "sanmanager-repair"
        SANMANAGER_REPAIR="false"
      fi
      writeConfigKey "general" "sanmanager-repair" "${SANMANAGER_REPAIR}"
      notify_config_saved rebuild
      NEXT="z" ;;
    i)
      if [ "$(readConfigKey general modulename)" = "all-modules" ] && \
          [ "$(readConfigKey general mlmethod)" = "PML" ] && \
          mshellDetourBmi2ModeCandidate "$(readConfigKey general model)" \
          "$(readConfigKey general version)" all-modules:PML >/dev/null 2>&1; then
        SYNO_MODULE_RESTORE="false"
        writeConfigKey "general" "synology_module_restore" "false"
      else
        dialog --backtitle "$(backtitle)" --title "${MSGZZ255}" --msgbox "${MSGZZ256}" 0 0
        if [ "${SYNO_MODULE_RESTORE}" = "true" ]; then
          SYNO_MODULE_RESTORE="false"
        else
          SYNO_MODULE_RESTORE="true"
        fi
        writeConfigKey "general" "synology_module_restore" "${SYNO_MODULE_RESTORE}"
        notify_config_saved rebuild
      fi
      NEXT="z" ;;
    z) return;;
    *) return;;
    esac

  done

}

function dtsmapping() {
  dts_init
  platform_fix="${platform%(DT)}"
  DTSMODEL="synology_${platform_fix}_${MODEL}"
  COMPATIBLE="Synology"
  OUTPUT_DTS="/home/tc/model.dts"
  main_menu
}

function sortnetif() {
  local ETHLIST ETHX ETH MAC BUSINFO IDX needs_sort count detail prompt title
  ETHLIST=$(mktemp "${TMP_PATH:-/tmp}/ethlist.XXXXXX") || return 1
  ETHX=$(ls /sys/class/net/ 2>/dev/null | grep -E '^eth[0-9]+$')
  set -- ${ETHX}
  count=$#
  if [ "$count" -lt 2 ]; then rm -f "$ETHLIST"; return 0; fi

  for ETH in ${ETHX}; do
    MAC=$(cat "/sys/class/net/${ETH}/address" 2>/dev/null | sed 's/://g' | tr '[:upper:]' '[:lower:]')
    BUSINFO=$(ethtool -i "$ETH" 2>/dev/null | awk '$1 == "bus-info:" {print $2; exit}')
    if ! printf '%s\n' "$BUSINFO" | grep -Eq '^[[:xdigit:]]{4}:[[:xdigit:]]{2}:[[:xdigit:]]{2}\.[0-7]$'; then
      rm -f "$ETHLIST"
      echo "NIC PCI ordering skipped: invalid bus-info for ${ETH}." >&2
      return 0
    fi
    printf '%s %s %s\n' "$BUSINFO" "$MAC" "$ETH" >> "$ETHLIST"
  done
  if [ "$(awk '{print $1}' "$ETHLIST" | sort -u | wc -l)" -ne "$count" ]; then
    rm -f "$ETHLIST"
    echo 'NIC PCI ordering skipped: duplicate PCI bus addresses.' >&2
    return 0
  fi
  LC_ALL=C sort -o "$ETHLIST" "$ETHLIST"
  needs_sort=0
  IDX=0
  while [ "$IDX" -lt "$count" ]; do
    if [ ! -d "/sys/class/net/eth${IDX}" ]; then
      rm -f "$ETHLIST"
      echo 'NIC PCI ordering skipped: eth indices are not contiguous.' >&2
      return 0
    fi
    ETH=$(sed -n "$((IDX + 1))p" "$ETHLIST" | awk '{print $3}')
    [ "$ETH" = "eth${IDX}" ] || needs_sort=1
    IDX=$((IDX + 1))
  done
  if [ "$needs_sort" -eq 0 ]; then rm -f "$ETHLIST"; return 0; fi

  if [ -e /sys/class/net/tmp ]; then
    rm -f "$ETHLIST"
    echo 'NIC PCI ordering skipped: temporary interface name is already in use.' >&2
    return 0
  fi

  detail=$(awk '{printf "eth%d <- %s (%s)\n", NR-1, $3, $1}' "$ETHLIST")
  title=$(gettext 'tcrp' 'NIC PCI ordering')
  prompt=$(gettext 'tcrp' 'Network interface names differ from PCI bus order. Reordering temporarily disconnects network interfaces and resets DHCP and default routes. SSH sessions may disconnect. Continue?')
  if [ ! -t 0 ] || [ ! -t 1 ] || ! dialog --backtitle "$(backtitle)" --title "$title" --yesno "${detail}\n${prompt}" 20 78; then
    rm -f "$ETHLIST"
    return 0
  fi
  
  # sort
  IDX=0
  while true; do
    cat "$ETHLIST"
    [ ${IDX} -ge $(wc -l <"$ETHLIST") ] && break
    ETH=$(sed -n "$((${IDX} + 1))p" "$ETHLIST" | awk '{print $3}')
    echo "ETH: ${ETH}"
    if [ -n "${ETH}" ] && [ ! "${ETH}" = "eth${IDX}" ]; then
      echo "change ${ETH} <=> eth${IDX}"
        if ! sudo ip link set dev "eth${IDX}" down; then rm -f "$ETHLIST"; return 1; fi
        if ! sudo ip link set dev "$ETH" down; then sudo ip link set dev "eth${IDX}" up; rm -f "$ETHLIST"; return 1; fi
        sleep 1
        if ! sudo ip link set dev "eth${IDX}" name tmp; then
          sudo ip link set dev "eth${IDX}" up; sudo ip link set dev "$ETH" up
          rm -f "$ETHLIST"; return 1
        fi
        if ! sudo ip link set dev "$ETH" name "eth${IDX}"; then
          sudo ip link set dev tmp name "eth${IDX}"
          sudo ip link set dev "eth${IDX}" up; sudo ip link set dev "$ETH" up
          rm -f "$ETHLIST"; return 1
        fi
        if ! sudo ip link set dev tmp name "$ETH"; then
          sudo ip link set dev "eth${IDX}" name "$ETH"
          sudo ip link set dev tmp name "eth${IDX}"
          sudo ip link set dev "eth${IDX}" up; sudo ip link set dev "$ETH" up
          rm -f "$ETHLIST"; return 1
        fi
        sleep 1
        sudo ip link set dev eth${IDX} up
        sudo ip link set dev ${ETH} up
        sleep 1
        awk -v a="eth${IDX}" -v b="$ETH" '{if ($3 == a) $3 = b; else if ($3 == b) $3 = a; print}' "$ETHLIST" > "${ETHLIST}.new" && mv "${ETHLIST}.new" "$ETHLIST" || { rm -f "$ETHLIST" "${ETHLIST}.new"; return 1; }
        sleep 1
    fi
    IDX=$((${IDX} + 1))
  done
  # ── 멀티 NIC default route metric 차등 ────────────────────────────────
  # 기존: eth0 에 단발 udhcpc 만 수행 → DHCP 안 되는 NIC 이 있어도 그 포트로
  #       default route 가 걸려 인터넷이 새는 문제.
  # 개선: 인터페이스별로 개별 DHCP 시도 후, 성공한 NIC 은 낮은 metric(우선
  #       순위 높음), 실패한 NIC 은 높은 metric(우선순위 낮음)을 default
  #       route 에 부여한다. 실패 NIC 은 default route 자체가 없거나 큰
  #       metric 이라 정상 NIC 이 항상 우선 선택된다. (sortnetif 은 NIC 이
  #       2개 이상일 때만 여기까지 도달 — 위에서 단일 NIC 은 early return)
  IDX=0
  for ETH in $(ls /sys/class/net/ 2>/dev/null | grep -E '^eth' | sort); do
    # 재취득 전 해당 NIC 의 stale default route 제거
    while sudo ip route del default dev ${ETH} 2>/dev/null; do :; done
    echo "DHCP request on ${ETH} ..."
    if sudo timeout 12s udhcpc -i ${ETH} -n -q -t 4 -T 2 >/dev/null 2>&1; then
      METRIC=$(( 100 + IDX ))      # 성공 → 우선순위 높음
      STATE="OK"
    else
      METRIC=$(( 1000 + IDX ))     # 실패 → 우선순위 낮음
      STATE="FAIL"
    fi
    # udhcpc 가 추가한 default route 의 gateway 를 읽어 metric 을 재지정.
    # (DHCP 실패 시 gateway 가 없으므로 default route 미생성 = 최저 우선순위)
    GW=$(sudo ip route show default dev ${ETH} 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); exit}}')
    if [ -n "${GW}" ]; then
      while sudo ip route del default dev ${ETH} 2>/dev/null; do :; done
      sudo ip route add default via ${GW} dev ${ETH} metric ${METRIC} 2>/dev/null
      echo "  ${ETH}: DHCP ${STATE} -> default via ${GW} metric ${METRIC} ($([ ${STATE} = OK ] && echo 'priority HIGH' || echo 'priority LOW'))"
    else
      echo "  ${ETH}: DHCP ${STATE} -> no default route (priority LOWEST)"
    fi
    IDX=$(( IDX + 1 ))
  done
  echo "=== resulting default routes (lower metric = preferred) ==="
  sudo ip route show default 2>/dev/null
  rm -f "$ETHLIST"
}

function nondtMappingInventory() {
  local report raw helper mode="${1:-summary}" loader_disk=""
  local -a inventory_args
  helper="${MSHELL_MAPPING_TOOLS_ROOT:-/home/tc/tools}/nondt-mapping-inventory.sh"
  if [ ! -r "$helper" ]; then
    dialog --backtitle "$(backtitle)" --title "${MSGZZ205}" --msgbox "${MSGZZ211}" 0 0
    return 1
  fi
  report=$(mktemp "${TMP_PATH}/nondt-inventory.XXXXXX") || return 1
  raw=$(mktemp "${TMP_PATH}/nondt-raw.XXXXXX") || { rm -f "$report"; return 1; }
  inventory_args=("$userconfigfile")
  if [ "${BUS:-}" = "sata" ]; then
    loader_disk="${loaderdisk_raw:-${loaderdisk:-}}"
    loader_disk="${loader_disk#/dev/}"
    [ -z "$loader_disk" ] || inventory_args+=("$loader_disk")
  fi
  if ! bash "$helper" "${inventory_args[@]}" >"$raw"; then
    rm -f "$report" "$raw"
    dialog --backtitle "$(backtitle)" --title "${MSGZZ205}" --msgbox "${MSGZZ212}" 0 0
    return 1
  fi
  if [ "$mode" = detail ]; then
    cp "$raw" "$report"
  elif ! jq -r --arg disks "$MSGZZ238" --arg down "$MSGZZ239" --arg unknown "$MSGZZ240" \
    --arg up "$MSGZZ241" --arg settings "$MSGZZ242" --arg caution "$MSGZZ243" '
      . as $inv |
      ($inv.controllers[] | . as $c |
       "\($c.pci) [\($c.class)]  \($c.driver // "?")",
       ("  \($disks): " + ([$inv.disks[] | select(.sysfs_path | contains("/" + $c.pci + "/")) | .name] | if length == 0 then "-" else join(", ") end)),
       (if $c.class | startswith("0x0106") then
          [$inv.ata_ports[] | select(.sysfs_path | contains("/" + $c.pci + "/"))] as $p |
          "  \($down): \([$p[] | select(.link_state == "down")] | length)  \($unknown): \([$p[] | select(.link_state == "unknown")] | length)  \($up): \([$p[] | select(.link_state == "up")] | length)"
        else empty end), ""),
      "\($settings): \($inv.settings | tojson)", "", $caution
    ' "$raw" >"$report"; then
    rm -f "$report" "$raw"; dialog --msgbox "${MSGZZ212}" 0 0; return 1
  fi
  dialog --backtitle "$(backtitle)" --title "${MSGZZ213}" --textbox "$report" 0 0
  rm -f "$report" "$raw"
}

function nondtMappingCandidate() {
  local helper inventory maxdisks input result portmap idxmap previous raw pci expected order default_order index i mapping_summary order_guide count suggested suggestion_text loader_disk="" loader_note="" loader_record="" loader_name="" loader_pci="" loader_ata_path="" loader_controller_selected=0
  local -a port_counts entries sata_pcis ordered_pcis order_entries inventory_args
  local -A selected=()
  helper="${MSHELL_MAPPING_TOOLS_ROOT:-/home/tc/tools}/nondt-mapping-calculate.sh"
  inventory="${MSHELL_MAPPING_TOOLS_ROOT:-/home/tc/tools}/nondt-mapping-inventory.sh"
  if [ ! -r "$helper" ] || [ ! -r "$inventory" ]; then
    dialog --backtitle "$(backtitle)" --title "${MSGZZ204}" --msgbox "${MSGZZ220}" 0 0
    return 1
  fi
  maxdisks=$(jq -r '.synoinfo.maxdisks // empty' "$userconfigfile") || return 1
  if ! [[ "$maxdisks" =~ ^[0-9]{1,3}$ ]] || [ "$((10#$maxdisks))" -lt 1 ] || [ "$((10#$maxdisks))" -gt 256 ]; then
    dialog --backtitle "$(backtitle)" --title "${MSGZZ204}" --msgbox "${MSGZZ219}" 0 0
    return 1
  fi
  raw=$(mktemp "${TMP_PATH}/nondt-candidate.XXXXXX") || return 1
  inventory_args=("$userconfigfile")
  if [ "${BUS:-}" = "sata" ]; then
    loader_disk="${loaderdisk_raw:-${loaderdisk:-}}"
    loader_disk="${loader_disk#/dev/}"
    [ -z "$loader_disk" ] || inventory_args+=("$loader_disk")
  fi
  if ! bash "$inventory" "${inventory_args[@]}" > "$raw"; then
    rm -f "$raw"; dialog --msgbox "${MSGZZ212}" 0 0; return 1
  fi
  sata_pcis=()
  while IFS= read -r pci; do [ -n "$pci" ] && sata_pcis+=("$pci"); done < <(jq -r '.controllers[] | select(.class | startswith("0x0106")) | .pci' "$raw")
  expected=${#sata_pcis[@]}
  if [ "$expected" -eq 0 ]; then
    rm -f "$raw"; dialog --msgbox "${MSGZZ246}" 0 0; return 1
  fi
  default_order=""
  order_guide=""
  for ((i=1; i<=expected; i++)); do
    [ -z "$default_order" ] || default_order+=','
    default_order+="$i"
    order_guide+="#$i ${sata_pcis[$((i-1))]}\n"
  done
  order=$(dialog --backtitle "$(backtitle)" --title "${MSGZZ204}" \
    --inputbox "${order_guide}\n${MSGZZ250}" 0 0 "$default_order" 3>&1 1>&2 2>&3) || { rm -f "$raw"; return 0; }
  if ! [[ "$order" =~ ^[1-9][0-9]*(,[1-9][0-9]*)*$ ]]; then
    rm -f "$raw"; dialog --msgbox "${MSGZZ245}" 0 0; return 1
  fi
  IFS=',' read -r -a order_entries <<< "$order"
  ordered_pcis=()
  for index in "${order_entries[@]}"; do
    if [ "${#index}" -gt 3 ] || [ "$index" -gt "$expected" ] || [[ ${selected[$index]+yes} ]]; then
      rm -f "$raw"; dialog --msgbox "${MSGZZ245}" 0 0; return 1
    fi
    selected["$index"]=1; ordered_pcis+=("${sata_pcis[$((index - 1))]}")
  done
  if [ "${#ordered_pcis[@]}" -ne "$expected" ]; then
    rm -f "$raw"; dialog --msgbox "${MSGZZ245}" 0 0; return 1
  fi
  [ "${BUS:-}" != "sata" ] || loader_note="$MSGZZ254"
  loader_record=$(jq -c '[.disks[] | select(.boot_role == "loader")][0] // empty' "$raw") || { rm -f "$raw"; return 1; }
  if [ -n "$loader_record" ]; then
    loader_name=$(jq -r '.name' <<<"$loader_record")
    loader_pci=$(jq -r '.controller_pci // empty' <<<"$loader_record")
    loader_ata_path=$(jq -r '.ata_path // empty | sub("^ata"; "")' <<<"$loader_record")
    for pci in "${sata_pcis[@]}"; do
      [ "$loader_pci" != "$pci" ] || { loader_controller_selected=1; break; }
    done
    if [ -n "$loader_pci" ] && [ -n "$loader_ata_path" ] && [ "$loader_controller_selected" -eq 1 ]; then
      printf -v loader_note "$MSGZZ253" "$loader_name" "$loader_pci" "$loader_ata_path"
    else
      loader_note="$MSGZZ254"
    fi
  fi
  mapping_summary=""; suggested=""; suggestion_text="${MSGZZ251}"
  for pci in "${ordered_pcis[@]}"; do
    count=$(jq -r --arg pci "$pci" '[.disks[] | select(.sysfs_path | contains("/" + $pci + "/"))] | length' "$raw") || { rm -f "$raw"; return 1; }
    [ -z "$mapping_summary" ] || mapping_summary+=", "
    mapping_summary+="${pci}=${count}"
    [ -z "$suggested" ] || suggested+=','
    suggested+="$count"
    if [ "$count" -lt 1 ] || [ "$count" -gt 9 ]; then suggestion_text="${MSGZZ252}"; fi
  done
  rm -f "$raw"
  if [ "$suggestion_text" = "$MSGZZ252" ]; then suggested=""; fi
  input=$(dialog --backtitle "$(backtitle)" --title "${MSGZZ204}" \
    --inputbox "${MSGZZ238}: ${mapping_summary}\n${loader_note}\n\n${suggestion_text}\n\n${MSGZZ244}" 0 0 "$suggested" 3>&1 1>&2 2>&3) || return 0
  if ! [[ "$input" =~ ^[1-9](,[1-9])*$ ]]; then
    dialog --msgbox "${MSGZZ217}" 0 0; return 1
  fi
  IFS=',' read -r -a port_counts <<< "$input"
  if [ "${#port_counts[@]}" -ne "$expected" ]; then
    dialog --msgbox "${MSGZZ217}" 0 0; return 1
  fi
  mapping_summary=""
  for ((i=0; i<expected; i++)); do
    mapping_summary+="${ordered_pcis[$i]}=${port_counts[$i]} "
  done
  if ! result=$(bash "$helper" "$maxdisks" "${port_counts[@]}"); then
    dialog --backtitle "$(backtitle)" --title "${MSGZZ204}" --msgbox "${MSGZZ217}" 0 0
    return 1
  fi
  portmap=$(jq -er '.SataPortMap' <<< "$result") || return 1
  idxmap=$(jq -er '.DiskIdxMap' <<< "$result") || return 1
  previous=$(jq -r '"SataPortMap=\(.extra_cmdline.SataPortMap // "(unset)")\nDiskIdxMap=\(.extra_cmdline.DiskIdxMap // "(unset)")"' "$userconfigfile") || return 1
  dialog --backtitle "$(backtitle)" --title "${MSGZZ218}" --yesno \
    "${previous}\n\n${mapping_summary}\nSataPortMap=${portmap}\nDiskIdxMap=${idxmap}\n\n${MSGZZ222}" 0 0 || return 0
  nondtMappingCommit apply "$portmap" "$idxmap"
}

# Update both managed keys together while preserving the user_config symlink.
function nondtMappingCommit() {
  local operation="$1" helper backup staged snapshot result
  helper="${MSHELL_MAPPING_TOOLS_ROOT:-/home/tc/tools}/nondt-mapping-config.sh"
  backup="${MSHELL_MAPPING_BACKUP:-/mnt/${tcrppart}/nondt-mapping-previous.json}"
  [ -r "$helper" ] || { dialog --msgbox "${MSGZZ220}" 0 0; return 1; }
  staged=$(mktemp "${TMP_PATH}/nondt-stage.XXXXXX") || return 1
  snapshot=$(mktemp "${TMP_PATH}/nondt-previous.XXXXXX") || { rm -f "$staged"; return 1; }
  if ! bash "$helper" snapshot "$userconfigfile" > "$snapshot"; then
    rm -f "$staged" "$snapshot"; return 1
  fi
  if [ "$operation" = apply ]; then
    result=$(bash "$helper" apply "$userconfigfile" "$2" "$3") || {
      rm -f "$staged" "$snapshot"; dialog --msgbox "${MSGZZ223}" 0 0; return 1; }
  else
    result=$(bash "$helper" restore "$userconfigfile" "$backup") || {
      rm -f "$staged" "$snapshot"; dialog --msgbox "${MSGZZ224}" 0 0; return 1; }
  fi
  printf '%s\n' "$result" > "$staged"
  config_change_begin "Non-DT disk mapping" || { rm -f "$staged" "$snapshot"; return 1; }
  if ! cp "$staged" "$userconfigfile" ||
     ! strip_usb_line_key SataPortMap || ! strip_usb_line_key DiskIdxMap ||
     ! sync_usb_line || ! sync_part_config ||
     ! validate_loader_cmdline config >/dev/null 2>&1; then
    cp "$CONFIG_CHANGE_SNAPSHOT" "$userconfigfile" && sync_part_config
    rm -f "$CONFIG_CHANGE_SNAPSHOT" "$staged" "$snapshot"
    CONFIG_CHANGE_SNAPSHOT=""
    dialog --msgbox "${MSGZZ225}" 0 0
    return 1
  fi
  if ! cp "$snapshot" "$backup"; then
    cp "$CONFIG_CHANGE_SNAPSHOT" "$userconfigfile" && sync_part_config
    rm -f "$CONFIG_CHANGE_SNAPSHOT" "$staged" "$snapshot"
    CONFIG_CHANGE_SNAPSHOT=""
    dialog --msgbox "${MSGZZ225}" 0 0
    return 1
  fi
  rm -f "$staged" "$snapshot"
  config_change_finish cmdline
}

function nondtMappingMenu() {
  local choice
  while true; do
    choice=$(dialog --clear --backtitle "$(backtitle)" --title "${MSGZZ204}" \
      --menu "${MSGZZ205}" 0 0 "$(dlgmenuheight 7)" \
      a "${MSGZZ206}" \
      b "${MSGZZ207}" \
      c "${MSGZZ208}" \
      d "${MSGZZ209}" \
      e "${MSGZZ210}" \
      f "${MSGZZ237}" \
      q "${MSGZZ214}" 3>&1 1>&2 2>&3) || return
    case "$choice" in
      a|d) nondtMappingInventory ;;
      f) nondtMappingInventory detail ;;
      b) nondtMappingCandidate ;;
      e) dialog --backtitle "$(backtitle)" --title "${MSGZZ204}" --yesno "${MSGZZ226}" 0 0 && nondtMappingCommit restore ;;
      c)
        if jq -e '((.extra_cmdline.SataPortMap // "") != "") or ((.extra_cmdline.DiskIdxMap // "") != "")' "$userconfigfile" >/dev/null 2>&1; then
          dialog --backtitle "$(backtitle)" --title "${MSGZZ204}" --yesno "${MSGZZ221}" 0 0 || continue
        fi
        remapsata ;;
      q) return ;;
    esac
  done
}

function remapsata() {
  local helper current input remap encoded json mode source_order target_order
  helper="${MSHELL_MAPPING_TOOLS_ROOT:-/home/tc/tools}/nondt-sata-remap.sh"
  [ -r "$helper" ] || { dialog --msgbox "${MSGZZ220}" 0 0; return 1; }
  current=$(jq -r '.extra_cmdline.sata_remap // ""' "$userconfigfile") || return 1
  current=${current//\\>/ >}
  current=${current// /}
  mode=$(dialog --backtitle "$(backtitle)" --title "${MSGZZ208}" --menu "${MSGZZ230}" 0 0 0 \
    a "${MSGZZ231}" b "${MSGZZ232}" 3>&1 1>&2 2>&3) || return 0
  case "$mode" in
    a)
      if [ -n "$current" ]; then
        dialog --msgbox "${MSGZZ235}" 0 0; return 1
      fi
      source_order=$(dialog --backtitle "$(backtitle)" --title "${MSGZZ208}" \
        --inputbox "${MSGZZ233}" 0 0 3>&1 1>&2 2>&3) || return 0
      target_order=$(dialog --backtitle "$(backtitle)" --title "${MSGZZ208}" \
        --inputbox "${MSGZZ234}" 0 0 3>&1 1>&2 2>&3) || return 0
      remap=$(bash "$helper" --generate "$source_order" "$target_order") || {
        dialog --msgbox "${MSGZZ236}" 0 0; return 1; }
      ;;
    b)
      input=$(dialog --backtitle "$(backtitle)" --title "${MSGZZ208}" \
        --inputbox "${MSGZZ227}" 0 0 "$current" 3>&1 1>&2 2>&3) || return 0
      remap=$(bash "$helper" "$input") || { dialog --msgbox "${MSGZZ228}" 0 0; return 1; }
      ;;
    *) return 0 ;;
  esac
  dialog --backtitle "$(backtitle)" --title "${MSGZZ208}" --yesno \
    "sata_remap=${remap}\n\n${MSGZZ229}" 0 0 || return 0
  # GRUB treats > as redirection. Keep one literal backslash in JSON/cmdline.
  encoded=${remap//>/\\>}
  json=$(jq --arg value "$encoded" '.extra_cmdline //= {} | .extra_cmdline.sata_remap=$value' "$userconfigfile") || return 1
  config_change_begin "SATA Remap" || return
  if ! write_user_config_json "$userconfigfile" "$json" || ! sync_usb_line || ! sync_part_config; then
    cp "$CONFIG_CHANGE_SNAPSHOT" "$userconfigfile" && sync_part_config
    rm -f "$CONFIG_CHANGE_SNAPSHOT"; CONFIG_CHANGE_SNAPSHOT=""
    dialog --msgbox "${MSGZZ225}" 0 0
    return 1
  fi
  config_change_finish cmdline
}

function chk_diskcnt() {

  DISKCNT=0

  # functions.sh 의 $FDISK(Alpine: /sbin/fdisk, TC: 아래 FRKRNL 분기)를 재사용.
  fdisk_path="${FDISK:-/sbin/fdisk}"
  ! is_alpine && [ "$FRKRNL" = "NO" ] && fdisk_path="/usr/local/sbin/fdisk"

  for edisk in $(sudo ${fdisk_path} -l | grep "Disk /dev/sd" | awk '{print $2}' | sed 's/://'); do
    if [ $(sudo ${fdisk_path} -l | grep "83 Linux" | grep ${edisk} | wc -l) -gt 0 ]; then
        continue
    else
        DISKCNT=$((DISKCNT+1))
    fi    
  done

  echo "Disk count: $DISKCNT"

}

function dsmBtrfsCheckMenu() {
  local helper="${MSHELL_BTRFS_HELPER:-/home/tc/tools/dsm-btrfs-readonly.py}"
  local cache="${MSHELL_BTRFS_CACHE:-/mnt/${tcrppart}/auxfiles}" tmp root="" candidate vol loop="" result rc=1
  local -a progress_status
  local -a options=()
  [ -r "$helper" ] && command -v python3 >/dev/null && [ -d "$cache" ] || {
    dialog --msgbox "$(gettext 'tcrp' 'The disk inventory helper or Python 3 is unavailable. No disk was changed.')" 0 0
    return 1
  }
  tmp="$(mktemp -d /tmp/mshell-btrfs-check.XXXXXX)" || return 1
  mkdir "$tmp/dsm" || { rmdir "$tmp"; return 1; }
  # Existing detection is read-only; never assemble, repair or write md0.
  while IFS= read -r candidate; do
    [ -b "$candidate" ] || continue
    if sudo -n mount -t ext4 -o ro,noload "$candidate" "$tmp/dsm" 2>/dev/null; then
      if [ -f "$tmp/dsm/etc.defaults/VERSION" ] && [ -f "$tmp/dsm/etc.defaults/synoinfo.conf" ]; then
        root="$candidate"
        break
      fi
      sudo -n umount "$tmp/dsm" || break
    fi
  done < <(findDSMRoot | tr ' ' '\n')
  if [ -n "$root" ]; then
    while IFS= read -r vol; do
      [ -b "$vol" ] || continue
      [ "$(sudo -n blkid -p -s TYPE -o value "$vol" 2>/dev/null)" = btrfs ] || continue
      sudo -n findmnt -rn -S "$vol" >/dev/null 2>&1 && continue
      options+=("$vol" "$(sudo -n lsblk -dn -o SIZE "$vol" 2>/dev/null)")
    done < <(sudo -n lvs --noheadings -o lv_path "$@" 2>/dev/null | awk '{print $1}')
    if [ "${#options[@]}" -gt 0 ] && dialog --title "$(gettext 'tcrp' 'DSM Btrfs read-only check')" \
      --menu "$(gettext 'tcrp' 'Select a volume')" 0 0 "$(dlgmenuheight "$((${#options[@]}/2))")" "${options[@]}" 2>"$tmp/choice"; then
      vol="$(cat "$tmp/choice")"
      if [[ " ${options[*]} " == *" $vol "* ]] && ! sudo -n findmnt -rn -S "$vol" >/dev/null 2>&1; then
        loop="$(sudo -n losetup --find --show --read-only "$vol")" || loop=""
        if [ -n "$loop" ]; then
          sudo -n env \
            MSHELL_BTRFS_SEARCH="$(gettext 'tcrp' 'Searching for a verified Mini PAT cache...')" \
            MSHELL_BTRFS_DOWNLOAD="$(gettext 'tcrp' '[1/4] Downloading and verifying the DSM PAT...')" \
            MSHELL_BTRFS_EXTRACT="$(gettext 'tcrp' '[2/4] Extracting DSM files and preparing Btrfs tools...')" \
            MSHELL_BTRFS_SAVE="$(gettext 'tcrp' '[3/4] Validating and saving the Mini PAT cache...')" \
            MSHELL_BTRFS_CHECK="$(gettext 'tcrp' '[4/4] Checking the Btrfs volume read-only...')" \
            MSHELL_BTRFS_ELAPSED="$(gettext 'tcrp' 'Still working. Elapsed seconds:')" \
            MSHELL_BTRFS_SELECTED="$(gettext 'tcrp' 'Selected verified cache:')" \
            python3 -u "$helper" --installed-root "$tmp/dsm" --cache-dir "$cache" --device "$loop" 2>&1 |
            tee "$tmp/result" | dialog --title "$(gettext 'tcrp' 'DSM Btrfs read-only check')" \
              --progressbox "$(gettext 'tcrp' 'DSM PAT download and read-only inspection may take several minutes.')" 20 78
          progress_status=("${PIPESTATUS[@]}")
          rc="${progress_status[0]}"
          [ "${progress_status[1]}" -eq 0 ] && [ "${progress_status[2]}" -eq 0 ] || rc=1
          sudo -n losetup -d "$loop" || rc=1
          loop=""
          dialog --title "$(gettext 'tcrp' 'DSM Btrfs read-only check')" --textbox "$tmp/result" 0 0
        fi
      fi
    else
      [ "${#options[@]}" -eq 0 ] || rc=2
    fi
    sudo -n umount "$tmp/dsm" || rc=1
  fi
  if [ "$rc" -eq 1 ]; then
    dialog --msgbox "$(gettext 'tcrp' 'Disk inspection failed. No disk was changed.')" 0 0
  fi
  [ -z "$loop" ] || sudo -n losetup -d "$loop"
  rm -f "$tmp/choice" "$tmp/result"
  rmdir "$tmp/dsm" "$tmp" 2>/dev/null || true
  return "$rc"
}

function diskInitializeValidateJSON() {
  local kind="$1" file="$2"
  jq -s -e --arg kind "$kind" '
    def str: type == "string";
    def nullable_str: . == null or str;
    def disk:
      type == "object" and (.device | str and test("^/dev/[a-zA-Z0-9._-]+$")) and
      (.size | type == "number" and . > 0 and floor == .) and
      (.model | nullable_str) and (.serial | nullable_str) and
      (.memberships | type == "array" and all(.[]; str)) and
      (.unverified_raid | type == "array") and (.raid_details | type == "array") and
      (.classification | type == "object" and (.initialization | str) and
        (.data_raid | str) and (.system_or_swap_raid | str));
    def group:
      type == "object" and (.uuid | str and length > 0) and
      (.name | nullable_str) and (.level | nullable_str) and
      (.active_device | nullable_str) and (.vg_name | nullable_str) and
      (.member_status | IN("complete", "incomplete", "duplicate", "unverified")) and
      (.expected | . == null or type == "string" or type == "number") and
      (.members | type == "array" and all(.[]; type == "object" and (.disk | str)));
    length == 1 and (.[0] |
      type == "object" and .version == 1 and
      (.disks | type == "array" and all(.[]; disk)) and
      (.raid_groups | type == "array" and all(.[]; group)) and
      (if $kind == "inventory" then
        (.views | type == "array" and all(.[]; type == "object" and
          (.vg_name | nullable_str) and (.kind | str) and
          (.raid_uuids | type == "array" and all(.[]; str)) and
          (.disks | type == "array" and all(.[]; str))))
       elif $kind == "plan" then
        (.disks | length > 0) and .recovery == true and
        (.scope | IN("individual", "group"))
       else false end))
  ' "$file" >/dev/null 2>&1
}

function diskInitializeSelectPool() {
  local inventory="$1" loader="$2" output="$3" dir="${3%/*}" title="$(gettext 'tcrp' 'Initialize Disks (excluding loader)')"
  local index count label choice group uuid disk i j state selected_count total rc
  local -a groups disks options
  local -A checked group_members disk_index shown
  # System/swap arrays span pools: never use them to infer a storage pool.
  jq --arg loader "$loader" '
    . as $root |
    [.views[] | select(.kind != "system_candidate") |
      .disks |= map(select(. != $loader)) | select(.disks | length > 0)] as $views |
    ([$views[].disks[]] | unique) as $covered |
    ([$root.disks[].device | select(. != $loader)] - $covered) as $unknown |
    $views + (if ($unknown | length) > 0 then
      [{vg_name: null, kind: "unknown", raid_uuids: [], disks: $unknown}] else [] end)
  ' "$inventory" >"$dir/pools.json" || return 1
  count="$(jq 'length' "$dir/pools.json")" || return 1
  [ "$count" -gt 0 ] || return 1
  options=()
  for ((i=0; i<count; i++)); do
    label="$(jq -r --argjson i "$i" '.[$i] | if .kind == "unknown" then "unused" elif (.vg_name // "" | test("^vg[0-9]+$")) then .vg_name | sub("^vg"; "") else "unknown" end' "$dir/pools.json")" || return 1
    case "$label" in
      unused) label="$(gettext 'tcrp' 'Unused Pool')" ;;
      unknown) label="$(gettext 'tcrp' 'Storage Pool (unknown)')" ;;
      *) label="$(gettext 'tcrp' 'Storage Pool') $label" ;;
    esac
    options+=("$i" "$label")
  done
  dialog --title "$title" --menu "$(gettext 'tcrp' 'Select a storage pool')" 0 0 "$(dlgmenuheight "$count")" "${options[@]}" 2>"$dir/choice" || return 1
  index="$(cat "$dir/choice")"
  [[ "$index" =~ ^[0-9]+$ ]] && [ "$index" -lt "$count" ] || return 1
  mapfile -t groups < <(jq -r --argjson i "$index" '.[$i].raid_uuids[]' "$dir/pools.json")
  mapfile -t disks < <(jq -r --argjson i "$index" '.[$i].disks[]' "$dir/pools.json")
  checked=(); group_members=(); disk_index=()
  for ((i=0; i<${#disks[@]}; i++)); do
    disk_index["${disks[i]}"]="$i"; checked["$i"]=off
  done
  for ((i=0; i<${#groups[@]}; i++)); do
    uuid="${groups[i]}"
    group_members["$i"]="$(jq -r --arg u "$uuid" '[.raid_groups[] | select(.uuid == $u) | .members[].disk] | unique | .[]' "$inventory")" || return 1
  done
  while true; do
    options=(); shown=()
    for ((i=0; i<${#groups[@]}; i++)); do
      selected_count=0; total=0
      while IFS= read -r disk; do
        [ -n "$disk" ] && [[ ${disk_index[$disk]+yes} ]] || continue
        j="${disk_index[$disk]}"; ((total++))
        [ "${checked[$j]}" != on ] || ((selected_count++))
      done <<<"${group_members[$i]}"
      state=' '; [ "$total" -gt 0 ] && [ "$selected_count" -eq "$total" ] && state=X
      options+=("g$i" "[$state] RAID ${groups[i]} ($selected_count/$total)")
      while IFS= read -r disk; do
        [ -n "$disk" ] && [[ ${disk_index[$disk]+yes} ]] || continue
        j="${disk_index[$disk]}"; [[ ! ${shown[$j]+yes} ]] || continue
        state=' '; [ "${checked[$j]}" != on ] || state=X
        label="$(jq -r --arg d "$disk" '.disks[] | select(.device == $d) | ((.size / 1073741824 | floor | tostring) + " GiB / " + (.model // "?") + " / " + (.serial // "?"))' "$inventory")" || return 1
        options+=("d$j" "    [$state] $disk $label")
        shown["$j"]=yes
      done <<<"${group_members[$i]}"
    done
    for ((i=0; i<${#disks[@]}; i++)); do
      [[ ! ${shown[$i]+yes} ]] || continue
      state=' '; [ "${checked[$i]}" != on ] || state=X
      label="$(jq -r --arg d "${disks[i]}" '.disks[] | select(.device == $d) | ((.size / 1073741824 | floor | tostring) + " GiB / " + (.model // "?") + " / " + (.serial // "?"))' "$inventory")" || return 1
      options+=("d$i" "  [$state] ${disks[i]} $label")
    done
    # The extra button accepts the selection; Enter on a row toggles it.
    dialog --title "$title" --ok-label "$(gettext 'tcrp' 'Toggle')" --extra-button --extra-label "$(gettext 'tcrp' 'Initialize (OK)')" --cancel-label "$(gettext 'tcrp' 'Cancel')" \
      --menu "$(gettext 'tcrp' 'Select RAID groups or individual disks')\n$(gettext 'tcrp' 'Irreversible: initialize these entire disks? All partitions and data may be lost. This is not secure erasure.')" 0 0 "$(dlgmenuheight "$((${#options[@]} / 2))")" "${options[@]}" 2>"$dir/choice"
    rc=$?; choice="$(cat "$dir/choice")"
    if [ "$rc" -eq 3 ]; then
      : >"$output"
      for ((i=0; i<${#disks[@]}; i++)); do
        [ "${checked[$i]}" != on ] || printf '%s\n' "${disks[i]}" >>"$output"
      done
      [ -s "$output" ]; return
    fi
    [ "$rc" -eq 0 ] || return 1
    if [[ "$choice" =~ ^d([0-9]+)$ ]]; then
      i="${BASH_REMATCH[1]}"; [ "$i" -lt "${#disks[@]}" ] || continue
      if [ "${checked[$i]}" = on ]; then checked[$i]=off; else checked[$i]=on; fi
    elif [[ "$choice" =~ ^g([0-9]+)$ ]]; then
      i="${BASH_REMATCH[1]}"; [ "$i" -lt "${#groups[@]}" ] || continue
      state=on; total=0; selected_count=0
      while IFS= read -r disk; do
        [ -n "$disk" ] && [[ ${disk_index[$disk]+yes} ]] || continue
        j="${disk_index[$disk]}"; ((total++))
        [ "${checked[$j]}" != on ] || ((selected_count++))
      done <<<"${group_members[$i]}"
      [ "$total" -gt 0 ] && [ "$selected_count" -eq "$total" ] && state=off
      while IFS= read -r disk; do
        [ -n "$disk" ] && [[ ${disk_index[$disk]+yes} ]] || continue
        checked["${disk_index[$disk]}"]="$state"
      done <<<"${group_members[$i]}"
    fi
  done
}

function diskInitializeMenu() {
  local tool="${MSHELL_DISK_INITIALIZE_HELPER:-/home/tc/tools/disk-initialize-inventory.py}" loader_path temp_dir selection index count
  local disk group title msg result idx name desc n paths_json plan_status group_mode group_details selection_scope
  local line percent stage detail label
  local t_missing t_duplicate t_verified t_unverified t_inactive
  local -a options selected
  title="$(gettext 'tcrp' 'Initialize Disks (excluding loader)')"
  t_missing="$(gettext 'tcrp' 'Missing RAID members')"
  t_duplicate="$(gettext 'tcrp' 'Duplicate RAID members')"
  t_verified="$(gettext 'tcrp' 'Metadata verified')"
  t_unverified="$(gettext 'tcrp' 'Metadata unverified')"
  t_inactive="$(gettext 'tcrp' 'Inactive or unverified')"
  if ! command -v python3 >/dev/null 2>&1 || [ ! -r "$tool" ]; then
    dialog --title "$title" --msgbox "$(gettext 'tcrp' 'The disk inventory helper or Python 3 is unavailable. No disk was changed.')" 0 0
    return 1
  fi
  loader_path="/dev/${loaderdisk_raw:-${loaderdisk}}"
  if [ ! -b "$loader_path" ] && [ "${loader_path%p}" != "$loader_path" ]; then loader_path="${loader_path%p}"; fi
  temp_dir="$(mktemp -d /tmp/mshell-disk-init.XXXXXX)" || return 1
  chmod 700 "$temp_dir"
  while true; do
    if ! sudo -n python3 "$tool" >"$temp_dir/inventory.json" 2>"$temp_dir/error"; then
      dialog --title "$title" --msgbox "$(gettext 'tcrp' 'Disk inspection failed. No disk was changed.')\n$(cat "$temp_dir/error")" 0 0
      break
    fi
    if ! diskInitializeValidateJSON inventory "$temp_dir/inventory.json"; then
      dialog --title "$title" --msgbox "$(gettext 'tcrp' 'Disk inspection failed. No disk was changed.')" 0 0
      break
    fi
    if ! diskInitializeSelectPool "$temp_dir/inventory.json" "$loader_path" "$temp_dir/selected"; then break; fi
    selected=()
    while IFS= read -r disk; do [ -n "$disk" ] && selected+=("$disk"); done <"$temp_dir/selected"
    [ "${#selected[@]}" -gt 0 ] || continue
    selection_scope="individual"
    msg="$(printf '%s\n' "${selected[@]}")"
    if ! sudo -n python3 "$tool" recovery-plan "$loader_path" "--$selection_scope" "${selected[@]}" >"$temp_dir/plan.json" 2>"$temp_dir/error"; then
      dialog --title "$title" --msgbox "$(gettext 'tcrp' 'Initialization is blocked; no disk was changed.')\n$(cat "$temp_dir/error")" 0 0
      continue
    fi
    if ! diskInitializeValidateJSON plan "$temp_dir/plan.json"; then
      dialog --title "$title" --msgbox "$(gettext 'tcrp' 'Initialization is blocked; no disk was changed.')" 0 0
      continue
    fi
    # Only offer a check for Btrfs LVs in VGs touched by this exact plan.
    local -a check_vgs=()
    while IFS= read -r name; do
      [[ "$name" =~ ^[A-Za-z0-9_+][A-Za-z0-9_.+-]*$ ]] && check_vgs+=("$name")
    done < <(jq -r '[.raid_groups[] | .vg_name // empty] | unique[]' "$temp_dir/plan.json")
    if [ "${#check_vgs[@]}" -gt 0 ]; then
      local check_vol="" check_type
      while IFS= read -r check_vol; do
        [ -b "$check_vol" ] || continue
        check_type="$(sudo -n blkid -p -s TYPE -o value "$check_vol" 2>/dev/null)"
        [ "$check_type" != btrfs ] || break
        check_vol=""
      done < <(sudo -n lvs --noheadings -o lv_path "${check_vgs[@]}" 2>/dev/null | awk '{print $1}')
      if [ -n "$check_vol" ] && dialog --title "$(gettext 'tcrp' 'DSM Btrfs read-only check')" --defaultno --yesno \
        "$(gettext 'tcrp' 'A selected disk belongs to a Btrfs volume. Run a read-only check before initialization?')" 0 0; then
        dsmBtrfsCheckMenu "${check_vgs[@]}" || continue
      fi
    fi
    if jq -e '(.deactivation.arrays | length > 0) or (.deactivation.vgs | length > 0)' "$temp_dir/plan.json" >/dev/null; then
      desc="$(jq -r '"LVM: " + (.deactivation.vgs | join(", ")) + "\nRAID: " + (.deactivation.arrays | join(", ")) + "\n" + ([.disks[].device] | join(", "))' "$temp_dir/plan.json")" || continue
      if jq -e '.pool_cleanup != null' "$temp_dir/plan.json" >/dev/null; then
        desc+=$'\n\n'"$(gettext 'tcrp' 'DSM system metadata on surviving mirrors will be modified. Failure or power loss may prevent DSM boot or cause data loss. No automatic backup or rollback is provided.')"
      fi
      dialog --title "$title" --cr-wrap --defaultno --yesno "$(gettext 'tcrp' 'Irreversible: initialize these entire disks? All partitions and data may be lost. This is not secure erasure.')\n$desc" 0 0 || continue
    fi
    # Keep the complete diagnostics while feeding only progress events to the gauge.
    # The operation runs independently of dialog: closing or losing the gauge
    # must never terminate a writer midway through a disk operation.
    (
      sudo -n python3 -u "$tool" recovery-apply "$loader_path" "$temp_dir/plan.json" >"$temp_dir/result" 2>&1
      printf '%s\n' "$?" >"$temp_dir/status"
    ) &
    local operation_pid=$! operation_started=$SECONDS
    while true; do
        line="$(awk '/^MSHELL_PROGRESS / { last=$0 } END { print last }' "$temp_dir/result" 2>/dev/null)"
        if [[ "$line" =~ ^MSHELL_PROGRESS\ ([0-9]+)\ ([a-z]+)(\ (.*))?$ ]]; then
          percent="${BASH_REMATCH[1]}"; stage="${BASH_REMATCH[2]}"; detail="${BASH_REMATCH[4]}"
          case "$stage" in
            inspect) label="$(gettext 'tcrp' 'Checking selected devices')" ;;
            copy) label="$(gettext 'tcrp' 'Copying system filesystem to temporary storage')" ;;
            prepare) label="$(gettext 'tcrp' 'Preparing DSM metadata')" ;;
            check) label="$(gettext 'tcrp' 'Checking temporary filesystem')" ;;
            compare) label="$(gettext 'tcrp' 'Comparing system RAID mirrors')" ;;
            write) label="$(gettext 'tcrp' 'Writing and verifying DSM metadata')" ;;
            deactivate) label="$(gettext 'tcrp' 'Deactivating selected RAID and LVM')" ;;
            wipe) label="$(gettext 'tcrp' 'Removing and verifying disk signatures')" ;;
            complete) label="$(gettext 'tcrp' 'Initialization completed')" ;;
            *) label="" ;;
          esac
          [ -z "$label" ] || printf 'XXX\n%s\n%s\n%s\n%s %s\nXXX\n' "$percent" "$label" "$detail" "$(gettext 'tcrp' 'Elapsed seconds:')" "$((SECONDS - operation_started))"
        else
          printf 'XXX\n0\n%s\n%s %s\nXXX\n' "$(gettext 'tcrp' 'Checking selected devices')" "$(gettext 'tcrp' 'Elapsed seconds:')" "$((SECONDS - operation_started))"
        fi
        [ ! -s "$temp_dir/status" ] || break
        kill -0 "$operation_pid" 2>/dev/null || break
        sleep 1
    done |
      dialog --title "$title" --gauge "$(gettext 'tcrp' 'Checking selected devices')" 10 78 0
    wait "$operation_pid" || true
    plan_status="$(cat "$temp_dir/status" 2>/dev/null)"
    [[ "$plan_status" =~ ^[0-9]+$ ]] || plan_status=1
    if [ "$plan_status" -eq 0 ]; then
      result="$(gettext 'tcrp' 'Initialization completed. Unrecognized residual metadata may remain.')"
      if jq -e '.pool_cleanup != null' "$temp_dir/plan.json" >/dev/null; then
        result+=$'\n\n'"$(gettext 'tcrp' 'After initialization, verify the storage pool and system status in DSM.')"
      else
        result+=$'\n\n'"$(gettext 'tcrp' 'If the disks belonged to a storage pool, check DSM Storage Manager for remaining pool or volume entries. Remove obsolete entries there after checking dependencies and backups. Alpine initialization does not remove DSM pool configuration.')"
      fi
    else
      result="$(gettext 'tcrp' 'Initialization stopped or partially failed. Review the per-device output; do not assume all disks were processed.')"
    fi
    dialog --title "$title" --msgbox "$result\n$(cat "$temp_dir/result")" 0 0
  done
  rm -f "$temp_dir/inventory.json" "$temp_dir/error" "$temp_dir/choice" "$temp_dir/plan.json" "$temp_dir/result" "$temp_dir/status" "$temp_dir/group-details" "$temp_dir/pools.json" "$temp_dir/selected"
  rmdir "$temp_dir" 2>/dev/null || true
}

function chk_shr_ex()
{
  [ $(/sbin/blkid | grep "1234-5678" | wc -l) -eq 1 ] && SHR_EX_TEXT=" (Existence)" || SHR_EX_TEXT=""
}

PREVIOUS_RELEASE_MIN_TAG="v1.2.7.7"
PREVIOUS_RELEASE_PAGE_SIZE=20

# Return stable MSHELL releases whose notes carry the three pinned dependency
# revisions required by menu.sh. v1.2.7.7 is the inclusive floor: it is the
# first release whose notes contain those hashes.
function load_previous_release_catalog() {
    local work_dir releases_file page_file merged_file catalog_file page page_count minimum
    PREVIOUS_RELEASE_TAGS=()
    PREVIOUS_RELEASE_SUMMARIES=()
    minimum="$(printf '%s' "${PREVIOUS_RELEASE_MIN_TAG#v}" | awk -F. '{printf "[%d,%d,%d,%d]",$1,$2,$3,$4}')"
    work_dir=$(mktemp -d "${TMPDIR:-/tmp}/mshell-previous-releases.XXXXXX") || return 1
    releases_file="${work_dir}/releases.json"
    printf '[]\n' > "${releases_file}"

    page=1
    while [ "${page}" -le 100 ]; do
        page_file="${work_dir}/page-${page}.json"
        if ! curl -kfsSL --connect-timeout 8 --max-time 30 --retry 2 \
            "https://api.github.com/repos/PeterSuh-Q3/tinycore-redpill/releases?per_page=100&page=${page}" \
            -o "${page_file}" || ! jq -e 'type == "array"' "${page_file}" >/dev/null 2>&1; then
            echo "[!] Could not retrieve a valid GitHub releases page (${page})."
            rm -rf "${work_dir}"
            return 1
        fi

        page_count=$(jq 'length' "${page_file}") || {
            rm -rf "${work_dir}"
            return 1
        }
        [ "${page_count}" -gt 0 ] || break

        merged_file="${work_dir}/merged.json"
        if ! jq -s '.[0] + .[1]' "${releases_file}" "${page_file}" > "${merged_file}"; then
            rm -rf "${work_dir}"
            return 1
        fi
        mv -f "${merged_file}" "${releases_file}"
        [ "${page_count}" -eq 100 ] || break
        page=$((page + 1))
    done

    catalog_file="${work_dir}/catalog.tsv"
    if ! jq -r --argjson minimum "${minimum}" '
        def version($tag): ($tag | ltrimstr("v") | split(".") | map(tonumber));
        [ .[]
          | select(.draft == false and .prerelease == false)
          | select((.tag_name // "") | test("^v[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$"))
          | select(version(.tag_name) >= $minimum)
          | select(.tag_name != "v1.2.9.4" and .tag_name != "v1.2.9.5" and .tag_name != "v1.2.9.6" and .tag_name != "v1.4.4.9")
          | . as $release
          | (($release.body // "") | split("\n")
              | map(gsub("\\r"; "")
                   | gsub("^[[:space:]]+"; "")
                   | gsub("[[:space:]]+$"; ""))) as $lines
          | select(($lines[0:3] | length) == 3)
          | select(all($lines[0:3][]; test("^[0-9a-fA-F]{40}$")))
          | {tag: $release.tag_name,
             summary: (([$lines[3:][] | select(length > 0)][0]) // "No release summary")}
        ]
        | sort_by(version(.tag)) | reverse | .[]
        | [.tag, (.summary | gsub("[\\t\\r]"; " ") | .[0:160])]
        | @tsv
    ' "${releases_file}" > "${catalog_file}"; then
        rm -rf "${work_dir}"
        return 1
    fi

    while IFS=$'\t' read -r release_tag release_summary; do
        [ -n "${release_tag}" ] || continue
        PREVIOUS_RELEASE_TAGS+=("${release_tag}")
        PREVIOUS_RELEASE_SUMMARIES+=("${release_summary:-No release summary}")
    done < "${catalog_file}"

    rm -rf "${work_dir}"
    [ "${#PREVIOUS_RELEASE_TAGS[@]}" -gt 0 ]
}

# A historical functions.sh may write user_config.json directly, so it must
# not write through the modern P3 symlink. Keep P3 unchanged until a build
# success marker is observed, then copy the validated RAM configuration back.
function previous_release_stage_config() {
    local config="/home/tc/user_config.json" p3="/mnt/tcrp/user_config.json"
    local staged
    [ -f "${p3}" ] && [ -f "${config}" ] || return 1
    [ "$(readlink -f "${config}")" = "$(readlink -f "${p3}")" ] || return 1
    PREVIOUS_RELEASE_LINK_TARGET="$(readlink "${config}")"
    [ -n "${PREVIOUS_RELEASE_LINK_TARGET}" ] || return 1
    PREVIOUS_RELEASE_CONFIG_BACKUP=$(mktemp /tmp/mshell-previous-config.XXXXXX) || return 1
    cp "${p3}" "${PREVIOUS_RELEASE_CONFIG_BACKUP}" || return 1
    staged=$(mktemp /home/tc/.mshell-previous-config.XXXXXX) || return 1
    if ! cp "${p3}" "${staged}" || ! jq -e . "${staged}" >/dev/null 2>&1; then
        rm -f "${staged}"
        return 1
    fi
    if ! chmod 600 "${staged}" || ! mv -f "${staged}" "${config}"; then
        rm -f "${staged}"
        return 1
    fi
}

function previous_release_publish_config() {
    local source="$1" target="/mnt/tcrp/user_config.json" staged
    staged="/mnt/tcrp/.mshell-previous-config.$$"
    jq -e . "${source}" >/dev/null 2>&1 || return 1
    if ! sudo cp -f "${source}" "${staged}"; then
        sudo rm -f "${staged}"
        return 1
    fi
    if ! sudo cmp -s "${source}" "${staged}"; then
        sudo rm -f "${staged}"
        return 1
    fi
    sudo mv -f "${staged}" "${target}"
}

function previous_release_restore_link() {
    local config="/home/tc/user_config.json" staged="/home/tc/.mshell-previous-link.$$"
    ln -s "${PREVIOUS_RELEASE_LINK_TARGET}" "${staged}" || return 1
    mv -f "${staged}" "${config}"
}

function select_and_run_menu_dynamic() {
    local MEM_MB MIN_MB TITLE RANGE_PROMPT TAG_PROMPT MSG_CANCEL MSG_RUN MSG_LOADING MSG_LOAD_FAILED
    MEM_MB=$(awk '/MemTotal/ {printf "%.0f", $2 / 1000}' /proc/meminfo)
    MIN_MB=6094

    if [ "${ucode}" = "ko_KR" ]; then
        TITLE="TCRP 이전 릴리즈 선택"
        RANGE_PROMPT="릴리즈 버전 구간을 선택하세요:"
        TAG_PROMPT="실행할 태그를 선택하세요:"
        MSG_CANCEL="취소되었습니다."
        MSG_RUN="이전 릴리즈 실행 중..."
        MSG_LOADING="${PREVIOUS_RELEASE_MIN_TAG} 이후의 안정 릴리즈를 불러오는 중..."
        MSG_LOAD_FAILED="GitHub에서 대상 릴리즈 목록을 가져오지 못했습니다. 네트워크 상태를 확인한 뒤 다시 시도하세요."
    else
        TITLE="TCRP Previous Release"
        RANGE_PROMPT="Select a release version range:"
        TAG_PROMPT="Select a release tag to run:"
        MSG_CANCEL="Cancelled."
        MSG_RUN="Running previous release..."
        MSG_LOADING="Loading stable releases from ${PREVIOUS_RELEASE_MIN_TAG}..."
        MSG_LOAD_FAILED="Could not load eligible release tags from GitHub. Check network access and try again."
    fi

    if [ "${MEM_MB}" -lt "${MIN_MB}" ]; then
        eval "MSG125=\"\${MSG${tz}125}\""
        eval "MSG126=\"\${MSG${tz}126}\""
        dialog --clear --backtitle "$(backtitle)" --colors \
            --msgbox "\\Z1${MSG125}\\Zn\\n\\n$(printf "${MSG126}" "${MEM_MB}")" 9 70
        clear
        return
    fi

    dialog --clear --backtitle "$(backtitle)" --infobox \
        "${MSG_LOADING}" 5 70
    if ! load_previous_release_catalog; then
        dialog --clear --backtitle "$(backtitle)" --msgbox \
            "${MSG_LOAD_FAILED}" 7 70
        return 1
    fi

    local screen_rows screen_cols page_size list_height box_height menu_width
    screen_rows=$(tput lines 2>/dev/null); screen_rows=${screen_rows:-32}
    screen_cols=$(tput cols 2>/dev/null); screen_cols=${screen_cols:-90}
    # Keep a two-row margin so dialog borders/title fit even on 24-row consoles.
    page_size=$((screen_rows - 10))
    [ "${page_size}" -gt "${PREVIOUS_RELEASE_PAGE_SIZE}" ] && page_size="${PREVIOUS_RELEASE_PAGE_SIZE}"
    [ "${page_size}" -lt 1 ] && page_size=1
    list_height="${page_size}"
    box_height=$((list_height + 8))
    menu_width="${screen_cols}"
    [ "${menu_width}" -gt 110 ] && menu_width=110
    [ "${menu_width}" -lt 40 ] && menu_width=40

    local group_starts=() group_ends=() group_items=()
    local start end idx group_no newest oldest release_count choice dialog_status selected_tag
    start=0
    group_no=1
    while [ "${start}" -lt "${#PREVIOUS_RELEASE_TAGS[@]}" ]; do
        end=$((start + page_size))
        [ "${end}" -gt "${#PREVIOUS_RELEASE_TAGS[@]}" ] && end="${#PREVIOUS_RELEASE_TAGS[@]}"
        newest="${PREVIOUS_RELEASE_TAGS[$start]}"
        oldest="${PREVIOUS_RELEASE_TAGS[$((end - 1))]}"
        release_count=$((end - start))
        group_starts+=("${start}")
        group_ends+=("${end}")
        group_items+=("${group_no}" "${newest} – ${oldest} (${release_count})")
        start="${end}"
        group_no=$((group_no + 1))
    done

    while true; do
        choice=$(dialog --clear --backtitle "$(backtitle)" --title "${TITLE}" \
            --menu "${RANGE_PROMPT}" "${box_height}" "${menu_width}" "${list_height}" \
            "${group_items[@]}" 2>&1 >/dev/tty)
        dialog_status=$?
        clear
        if [ "${dialog_status}" -ne 0 ] || [ -z "${choice}" ]; then
            echo "${MSG_CANCEL}"
            return 1
        fi

        local group_index=$((choice - 1))
        if [ "${group_index}" -lt 0 ] || [ "${group_index}" -ge "${#group_starts[@]}" ]; then
            continue
        fi

        start="${group_starts[$group_index]}"
        end="${group_ends[$group_index]}"
        local tag_items=()
        for ((idx=start; idx<end; idx++)); do
            local summary="${PREVIOUS_RELEASE_SUMMARIES[$idx]}"
            local summary_limit=$((menu_width - 24))
            [ "${summary_limit}" -lt 16 ] && summary_limit=16
            if [ "${#summary}" -gt "${summary_limit}" ]; then
                summary="${summary:0:$((summary_limit - 3))}..."
            fi
            tag_items+=("${PREVIOUS_RELEASE_TAGS[$idx]}" "${summary}")
        done

        selected_tag=$(dialog --clear --backtitle "$(backtitle)" --title "${TITLE}" \
            --menu "${TAG_PROMPT}" "${box_height}" "${menu_width}" "${list_height}" \
            "${tag_items[@]}" 2>&1 >/dev/tty)
        dialog_status=$?
        clear
        if [ "${dialog_status}" -ne 0 ] || [ -z "${selected_tag}" ]; then
            continue
        fi

        echo ">>> ${selected_tag}  ${MSG_RUN}"
        # Run in this terminal synchronously: do not create a second window,
        # but keep this menu process alive so it can return when the selected
        # historical menu exits (including an error exit).
        local previous_build_status_file previous_menu_status last_build_result config_result
        previous_build_status_file=$(mktemp /tmp/mshell-previous-build.XXXXXX) || return 1
        PREVIOUS_RELEASE_LINK_TARGET=""
        PREVIOUS_RELEASE_CONFIG_BACKUP=""
        if ! previous_release_stage_config; then
            [ -n "${PREVIOUS_RELEASE_CONFIG_BACKUP}" ] && rm -f "${PREVIOUS_RELEASE_CONFIG_BACKUP}"
            rm -f "${previous_build_status_file}"
            dialog --clear --backtitle "$(backtitle)" --msgbox \
                "Could not prepare a writable historical user_config.json. P3 was not changed." 7 78
            return 1
        fi
        MSHELL_PREVIOUS_RELEASE_SESSION=true MSHELL_PREVIOUS_BUILD_STATUS_FILE="${previous_build_status_file}" \
            /home/tc/menu.sh "${selected_tag}"
        previous_menu_status=$?
        last_build_result=$(cat "${previous_build_status_file}" 2>/dev/null)
        config_result="No successful build recorded; P3 configuration retained."
        if [ -L /home/tc/user_config.json ]; then
            config_result="Historical menu unexpectedly restored the config symlink; P3 will be rolled back."
            previous_menu_status=1
        elif [ "${last_build_result}" = "success" ] && \
             [ -s /mnt/tcrp/zImage-dsm ] && [ -s /mnt/tcrp/initrd-dsm ]; then
            if previous_release_publish_config /home/tc/user_config.json; then
                config_result="Verified build complete; configuration copied to P3."
            else
                config_result="Configuration copy to P3 failed; restoring the original P3 configuration."
                previous_menu_status=1
            fi
        elif ! cmp -s "${PREVIOUS_RELEASE_CONFIG_BACKUP}" /home/tc/user_config.json; then
            config_result="No successful build recorded; unsaved historical config changes were discarded."
            previous_menu_status=1
        fi
        if [ "${config_result}" != "Verified build complete; configuration copied to P3." ] && \
           ! cmp -s "${PREVIOUS_RELEASE_CONFIG_BACKUP}" /mnt/tcrp/user_config.json; then
            if ! previous_release_publish_config "${PREVIOUS_RELEASE_CONFIG_BACKUP}"; then
                config_result="ERROR: Could not restore the original P3 configuration."
                previous_menu_status=1
            fi
        fi
        if ! previous_release_restore_link; then
            config_result="ERROR: Could not restore the /home/tc/user_config.json symlink."
            previous_menu_status=1
        fi
        rm -f "${PREVIOUS_RELEASE_CONFIG_BACKUP}"
        rm -f "${previous_build_status_file}"
        printf '[previous-release] config=%s exit=%s\n' "${config_result}" "${previous_menu_status}"
        if [ "${previous_menu_status}" -ne 0 ]; then
            dialog --clear --backtitle "$(backtitle)" --msgbox \
                "The selected release menu exited with status ${previous_menu_status}.\n${config_result}" 8 78
        elif [ "${config_result}" = "Verified build complete; configuration copied to P3." ]; then
            dialog --clear --backtitle "$(backtitle)" --msgbox \
                "Historical build completed. user_config.json was saved to P3." 7 70
        fi
        return 0
    done
}

function addon_gitdown()
{
# add git download 2023.10.18
# Improved: timeout / retry / mirror-rotation 2025.06.09
 
  local MAX_RETRY=4          # 최대 재시도 횟수 (미러 × 2)
  local HARD_TIMEOUT=90      # git clone 최대 허용 시간(초) - 이 시간 초과 시 강제 중단
  local LOW_SPEED=1024       # 저속 판정 임계값 (bytes/sec)
  local LOW_SPEED_TIME=20    # 저속 지속 허용 시간(초) - 이 속도 미만 지속 시 중단
  local WAIT_SEC=5           # 재시도 간 대기 시간(초)
 
  # 미러 목록: 순서대로 번갈아 시도
  local mirrors=(
    "https://github.com/PeterSuh-Q3/tcrp-addons.git"
  )
  local mirror_count=${#mirrors[@]}
 
  rm -rf /dev/shm/tcrp-addons
  mkdir -p /dev/shm/tcrp-addons
 
  local attempt mirror_idx mirror ret
  for (( attempt=1; attempt<=MAX_RETRY; attempt++ )); do
 
    # 시도 횟수에 따라 미러를 순환 (0→GitHub, 1→Gitea, 2→GitHub, ...)
    mirror_idx=$(( (attempt - 1) % mirror_count ))
    mirror="${mirrors[$mirror_idx]}"
 
    echo "[addon_gitdown] Attempt ${attempt}/${MAX_RETRY} → ${mirror}"
 
    # GIT_HTTP_LOW_SPEED_*: 지정 속도 미만이 지정 시간 이상 지속되면 중단
    # timeout: 전체 작업 최대 시간 하드 캡
    GIT_HTTP_LOW_SPEED_LIMIT=${LOW_SPEED} \
    GIT_HTTP_LOW_SPEED_TIME=${LOW_SPEED_TIME} \
      timeout ${HARD_TIMEOUT} \
      git clone --depth 1 --filter=blob:none "${mirror}" /dev/shm/tcrp-addons
    ret=$?
 
    if [ ${ret} -eq 0 ]; then
      echo "[addon_gitdown] Download succeeded on attempt ${attempt}."
      return 0
    fi
 
    # timeout(124) 또는 git 오류 구분 메시지
    if [ ${ret} -eq 124 ]; then
      echo "[addon_gitdown] Attempt ${attempt} timed out after ${HARD_TIMEOUT}s."
    else
      echo "[addon_gitdown] Attempt ${attempt} failed (exit=${ret})."
    fi
 
    # 다음 시도 전 임시 디렉터리 초기화
    rm -rf /dev/shm/tcrp-addons
    mkdir -p /dev/shm/tcrp-addons
 
    if [ ${attempt} -lt ${MAX_RETRY} ]; then
      echo "[addon_gitdown] Waiting ${WAIT_SEC}s before next attempt..."
      sleep ${WAIT_SEC}
    fi
  done
 
  echo "[addon_gitdown] !! All ${MAX_RETRY} attempts failed. Check network and retry."
  return 1
}

# ON/OFF 라벨 반환
function getLabel() {
  [ "$1" = "true" ] && echo "ON" || echo "OFF"
}

# ─── 메인 메뉴 함수 ──────────────────────────────────────────────
function showAutoUpdateMenu() {

  eval "MSG109=\"\${MSG${tz}109}\""
  eval "MSG110=\"\${MSG${tz}110}\""
  eval "MSG111=\"\${MSG${tz}111}\""
  eval "MSG112=\"\${MSG${tz}112}\""
  eval "MSG113=\"\${MSG${tz}113}\""
  eval "MSG114=\"\${MSG${tz}114}\""
  eval "MSG115=\"\${MSG${tz}115}\""
  eval "MSG116=\"\${MSG${tz}116}\""
  eval "MSG117=\"\${MSG${tz}117}\""
  eval "MSG118=\"\${MSG${tz}118}\""
  eval "MSG119=\"\${MSG${tz}119}\""
  eval "MSG120=\"\${MSG${tz}120}\""
  eval "MSG127=\"\${MSG${tz}127}\""
  eval "MSG128=\"\${MSG${tz}128}\""
  eval "MSG129=\"\${MSG${tz}129}\""
  eval "MSG130=\"\${MSG${tz}130}\""

  # 누락 시 기본값 ON
  [[ "$TCB" != "true" && "$TCB" != "false" ]] && TCB="true"
  [[ "$FKC" != "true" && "$FKC" != "false" ]] && FKC="true"

  while true; do
    local TCB_LABEL FKC_LABEL CHOICE EXIT_CODE
    TCB_LABEL=$(getLabel "$TCB")
    FKC_LABEL=$(getLabel "$FKC")

    CHOICE=$(dialog \
      --clear \
      --backtitle "${MSG109}" \
      --title "${MSG127}" \
      --ok-label "${MSG128}" \
      --cancel-label "${MSG129}" \
      --menu "\n${MSG130}\n" \
      14 60 4 \
      "a" "${MSG110}  [ ${TCB_LABEL} ]" \
      "b" "${MSG111}    [ ${FKC_LABEL} ]" \
      "c" "${MSG112}" \
      "d" "${MSG113}" \
      3>&1 1>&2 2>&3)

    EXIT_CODE=$?

    # Save & Exit (Cancel 버튼 또는 ESC)
    if [ ${EXIT_CODE} -ne 0 ]; then
      writeConfigKey "general" "tcbautoupd"    "${TCB}"
      writeConfigKey "general" "friendautoupd" "${FKC}"
      notify_config_saved deferred
      refresh_userconfig_hash
      clear
      return 0
    fi

    # 토글 처리 → 즉시 파일에 반영
    case "${CHOICE}" in
      a)
        [ "$TCB" = "true" ] && TCB="false" || TCB="true"
        writeConfigKey "general" "tcbautoupd" "${TCB}"
        ;;
      b)
        [ "$FKC" = "true" ] && FKC="false" || FKC="true"
        writeConfigKey "general" "friendautoupd" "${FKC}"
        ;;
      c)
        getlatestmshell "noask"
        local retval=$?
        case $retval in
          0)
            dialog --msgbox "${MSG115}" 6 40
            ;;
          1)
            dialog --msgbox "\n${MSG116}" 9 50
            clear
            sudo reboot
            ;;
          2)
            dialog --msgbox "${MSG117}" 6 40
            ;;
          3)
            dialog --msgbox "$(printf "${MSG118}" "$retval")" 7 45
            ;;
        esac
        ;;
      d)
        bringoverfriend
        local retval=$?
        case $retval in
          0)
            dialog --msgbox "${MSG115}" 6 40
            ;;
          1)
            dialog --msgbox "${MSG119}" 9 50
            ;;
          2|3)
            dialog --msgbox "$(printf "${MSG120}" "$retval")" 7 45
            ;;
        esac
        ;;
    esac  # ← 이 `case "${CHOICE}"` 의 종료
  done    # ← 이 `while true` 의 종료
}

# Main loop ###########################################################################################

# Fix bug /opt/bootlocal.sh ownership 2025.09.15
# Alpine엔 이 TC 전용 부팅훅 파일이 없음(대신 /etc/local.d/*.start 사용) → 존재할 때만.
[ -f /opt/bootlocal.sh ] && sudo chown tc:118 /opt/bootlocal.sh

chk_diskcnt
writeConfigKey "general" "diskcount" "${DISKCNT}"
CHKDISK=$(readConfigKey "general" "check_diskcnt")
[ -z "${CHKDISK}" ] && writeConfigKey "general" "check_diskcnt" "false"

# add git download 2023.10.18
# addon_gitdown() 자체는 재시도/타임아웃/미러순환에 반환값(0/1)까지 이미
# 잘 갖추고 있는데, 정작 이 유일한 호출부가 그 반환값을 전혀 확인하지
# 않고 있었다 - 실패해도 그대로 cd /home/tc 로 넘어가 /dev/shm/tcrp-addons
# 가 비어있는 채로 빌드가 계속 진행되고, 한참 뒤 확장 설치 단계에서야
# "Failed to copy /dev/shm/tcrp-addons/.../rpext-index.json" 로 실패가
# 드러났다(실기에서 확인). 여기서 실패를 확인해 즉시 중단한다.
addon_gitdown
if [ $? -ne 0 ]; then
  cecho r "Failed to download tcrp-addons after retries. Check network connectivity and try again."
  exit 99
fi

#if [ -d /dev/shm/tcrp-modules ]; then
#  echo "tcrp-modules already downloaded!"    
#else    
#  git clone --depth=1 "https://github.com/PeterSuh-Q3/tcrp-modules.git"
#  if [ $? -ne 0 ]; then
#    git clone --depth=1 "https://gitea.com/PeterSuh-Q3/tcrp-modules.git"
#  fi    
#fi
cd /home/tc

#Start Locale Setting process
#Get Langugae code & country code
echo "current ucode = ${ucode}"

config_ucode="${ucode}"

# ipinfo.io 는 http→https 301 리다이렉트하므로 https 로 직접 조회한다.
# (기존 http 요청은 301 빈 본문이 와서 country 가 비어버려, lcode 와
#  불일치로 판정되어 ko_KR 처럼 이미 일치하는 언어에서도 오프롬프트 발생)
# Test override for locale/China DoH simulation.  Normal users continue to
# use the real public-IP country lookup; setting MSHELL_TEST_COUNTRY=CN makes
# the detected region deterministic without changing network routing.
if [ -n "${MSHELL_TEST_COUNTRY:-}" ]; then
  country="${MSHELL_TEST_COUNTRY^^}"
else
  country=$(curl -s -m 8 https://ipinfo.io/country 2>/dev/null | tr -d '[:space:]')
fi

# The first-run country question happens before the ordinary locale bootstrap
# below.  Make an already bundled lang.tgz available now, without downloading
# anything: a network-restricted user must still be able to select DoH later.
bootstrap_locale_catalog() {
  local lang_archive=""
  [ -f /home/tc/lang.tgz ] && lang_archive=/home/tc/lang.tgz
  [ -z "${lang_archive}" ] && [ -f lang.tgz ] && lang_archive=lang.tgz
  [ -z "${lang_archive}" ] && return 1

  sudo mkdir -p /usr/local/share/locale 2>/dev/null
  gunzip -c "${lang_archive}" | sudo tar -xf - -C /usr/local/share/locale >/dev/null 2>&1
}

if [ -z "${ucode}" ]; then
  # 저장된 언어가 없으면(최초 실행) 감지된 국가를 채택
  [ -n "${country}" ] && lcode="${country}"
elif [ "${ucode}" = "en_US" ] && [ "${MSHELL_LOCALE_PROMPT_DONE:-false}" != "true" ]; then
  # 기본값(en_US)일 때만 변경 여부를 묻는다. 유효한 다른 국가가 감지된 경우만.
  # 무입력(타임아웃) 시 Y 로 넘어가 감지된 지역으로 자동 전환된다.
  if [ -n "${country}" ] && [ "${lcode}" != "${country}" ]; then
    case "${country}" in
      US) prompt_ucode=en_US ;; KR) prompt_ucode=ko_KR ;;
      JP) prompt_ucode=ja_JP ;; CN) prompt_ucode=zh_CN ;;
      TW) prompt_ucode=zh_TW ;; RU) prompt_ucode=ru_RU ;;
      FR) prompt_ucode=fr_FR ;; DE) prompt_ucode=de_DE ;;
      ES) prompt_ucode=es_ES ;; IT) prompt_ucode=it_IT ;;
      BR) prompt_ucode=pt_BR ;; EG) prompt_ucode=ar_EG ;;
      IN) prompt_ucode=hi_IN ;; HU) prompt_ucode=hu_HU ;;
      ID) prompt_ucode=id_ID ;; TR) prompt_ucode=tr_TR ;;
      *) prompt_ucode=en_US ;;
    esac
    bootstrap_locale_catalog
    # Render using the detected region's catalogue rather than the still
    # unchanged saved locale.  This keeps the first-run prompt in the
    # language the user is being invited to select.
    locale_prompt=$(LANG="${prompt_ucode}.UTF-8" LANGUAGE="${prompt_ucode}" TEXTDOMAINDIR=/usr/local/share/locale gettext "tcrp" "Country code %s detected. Change the menu language to %s?")
    locale_prompt=$(printf "${locale_prompt}" "${country}" "${country}")
    if dialog --clear --yesno "${locale_prompt}" 0 0 2>/dev/null; then
      lcode="${country}"
    fi
  fi
fi
# ucode 가 이미 en_US 가 아닌 특정 언어(예: ko_KR)면 그대로 존중 → 프롬프트 없음

tz="${lcode}"

case "${lcode}" in
US) ucode="en_US";;
KR) ucode="ko_KR";;
JP) ucode="ja_JP";;
CN) ucode="zh_CN";;
TW) ucode="zh_TW";;
RU) ucode="ru_RU";;
FR) ucode="fr_FR";;
DE) ucode="de_DE";;
ES) ucode="es_ES";;
IT) ucode="it_IT";;
BR) ucode="pt_BR";;
EG) ucode="ar_EG";;
IN) ucode="hi_IN";;
HU) ucode="hu_HU";;
ID) ucode="id_ID";;
TR) ucode="tr_TR";;

*) lcode="US"; ucode="en_US";;
esac
writeConfigKey "general" "ucode" "${ucode}"

echo "current lcode = ${lcode}"

if [ -f ~/.dialogrc ]; then
  sed -i "s/screen_color = (CYAN,GREEN,ON)/screen_color = (CYAN,BLUE,ON)/g" ~/.dialogrc
else
  echo "screen_color = (CYAN,BLUE,ON)" > ~/.dialogrc
fi


# Alpine 이식: gettext는 이미 apk 매핑에서 설치되지만, 이 블록은 TC 전용
# onboot.lst/cde 파티션 영속화 + backuploader+restart(재부팅)까지 포함하는
# TinyCore 고유 흐름이라 is_alpine이면 skip. 실측 발견(2026-07-12): 가드
# 누락으로 tce-load shim이 gettext apk 설치를 성공시켜 exit 0 -> 조건 충족
# -> 불필요한 backuploader+재부팅이 실제로 발생함(menu.sh 대화형 실행 중 확인).
if ! is_alpine && [ "$FRKRNL" = "NO" ] && [ $(cat /mnt/${tcrppart}/cde/onboot.lst|grep gettext | wc -w) -eq 0 ]; then
    tce-load -wi gettext
    if [ $? -eq 0 ]; then
        echo "Download gettext.tcz OK, Permanent installation progress !!!"
        sudo cp -f /tmp/tce/optional/* /mnt/${tcrppart}/cde/optional
        sudo echo "" >> /mnt/${tcrppart}/cde/onboot.lst
        sudo echo "gettext.tcz" >> /mnt/${tcrppart}/cde/onboot.lst
        sudo echo "ncursesw.tcz" >> /mnt/${tcrppart}/cde/onboot.lst
        backuploader
        echo "You have finished installing TC gettext package."
        restart
     fi
fi

#if [ $(cat /mnt/${tcrppart}/cde/onboot.lst|grep dejavu-fonts-ttf | wc -w) -eq 0 ]; then
#    tce-load -wi dejavu-fonts-ttf notosansdevanagari-fonts-ttf setfont
#    if [ $? -eq 0 ]; then
#        echo "Download dejavu-fonts-ttf.tcz, notosansdevanagari-fonts-ttf, setfont OK, Permanent installation progress !!!"
#        sudo cp -f /tmp/tce/optional/* /mnt/${tcrppart}/cde/optional
#        sudo echo "" >> /mnt/${tcrppart}/cde/onboot.lst
#        sudo echo "dejavu-fonts-ttf.tcz" >> /mnt/${tcrppart}/cde/onboot.lst
#        sudo echo "notosansdevanagari-fonts-ttf.tcz" >> /mnt/${tcrppart}/cde/onboot.lst     
#        sudo echo "setfont.tcz" >> /mnt/${tcrppart}/cde/onboot.lst     
#        backuploader
#        echo "You have finished installing TC dejavu-fonts-ttf package."
#        restart
#     fi
#fi

# Alpine 이식: glibc_apps/glibc_i18n_locale/unifont/rxvt(tcz) 대신 apk lxterminal +
# musl-locales 설치. lxterminal은 Pango+fontconfig로 CJK를 렌더링해 glibc 로케일이
# 불필요 (X11 자체는 유지, urxvt만 교체).
if is_alpine; then
    sudo apk add lxterminal musl-locales musl-locales-lang xorg-server mesa-dri-gallium mesa-gl mesa-egl mesa-gbm >/dev/null 2>&1
    echo "lxterminal + musl-locales installed (urxvt replacement)."
fi

if ! is_alpine && [ "$FRKRNL" = "NO" ] && [ $(cat /mnt/${tcrppart}/cde/onboot.lst|grep rxvt | wc -w) -eq 0 ]; then
    tce-load -wi glibc_apps glibc_i18n_locale unifont rxvt
    if [ $? -eq 0 ]; then
        echo "Download glibc_apps.tcz and glibc_i18n_locale.tcz OK, Permanent installation progress !!!"
        sudo cp -f /tmp/tce/optional/* /mnt/${tcrppart}/cde/optional
        sudo echo "" >> /mnt/${tcrppart}/cde/onboot.lst
        sudo echo "glibc_apps.tcz" >> /mnt/${tcrppart}/cde/onboot.lst
        sudo echo "glibc_i18n_locale.tcz" >> /mnt/${tcrppart}/cde/onboot.lst
        sudo echo "unifont.tcz" >> /mnt/${tcrppart}/cde/onboot.lst
        sudo echo "rxvt.tcz" >> /mnt/${tcrppart}/cde/onboot.lst
        backuploader

        echo
        echo "You have finished installing TC Unicode package and urxvt."
        restart
    else
        echo "Download glibc_apps.tcz, glibc_i18n_locale.tcz FAIL !!!"
    fi
fi

# for 2Byte Language
[ ! -d /usr/lib/locale ] && sudo mkdir /usr/lib/locale

# Alpine: ~/.Xdefaults의 URxvt.* 리소스 설정과 localedef(glibc 전용)는 lxterminal에는
# 적용되지 않으므로(GTK 설정은 ~/.config/lxterminal/lxterminal.conf) 전체 skip.
if ! is_alpine && [ "$FRKRNL" = "NO" ] && [ $(cat /mnt/${tcrppart}/cde/onboot.lst|grep rxvt | wc -w) -gt 0 ]; then

  sudo localedef -c -i ${ucode} -f UTF-8 ${ucode}.UTF-8
  sudo localedef -f UTF-8 -i ${ucode} ${ucode}.UTF-8

  if [ $(cat ~/.Xdefaults|grep "URxvt.background: black" | wc -w) -eq 0 ]; then
    echo "URxvt.background: black"  >> ~/.Xdefaults
  fi
  if [ $(cat ~/.Xdefaults|grep "URxvt.foreground: white" | wc -w) -eq 0 ]; then    
    echo "URxvt.foreground: white"  >> ~/.Xdefaults
  fi
  if grep -q "^URxvt.transparent:" ~/.Xdefaults; then
    sed -i 's/^URxvt.transparent:.*/URxvt.transparent: false/' ~/.Xdefaults
  else
    echo "URxvt.transparent: false" >> ~/.Xdefaults
  fi
  if [ $(cat ~/.Xdefaults|grep "URxvt\*encoding: UTF-8" | wc -w) -eq 0 ]; then    
    echo "URxvt*encoding: UTF-8"  >> ~/.Xdefaults
  else
    sed -i "/URxvt\*encoding:/d" ~/.Xdefaults
    echo "URxvt*encoding: UTF-8"  >> ~/.Xdefaults  
  fi
  if [ $(cat ~/.Xdefaults|grep "URxvt\*inputMethod: ibus" | wc -w) -eq 0 ]; then    
    echo "URxvt*inputMethod: ibus"  >> ~/.Xdefaults
  fi
  if [ $(cat ~/.Xdefaults|grep "URxvt\*locale:" | wc -w) -eq 0 ]; then    
    echo "URxvt*locale: ${ucode}.UTF-8"  >> ~/.Xdefaults
  else
    sed -i "/URxvt\*locale:/d" ~/.Xdefaults
    echo "URxvt*locale: ${ucode}.UTF-8"  >> ~/.Xdefaults
  fi
fi

export LANG=${ucode}.UTF-8
export LC_ALL=${ucode}.UTF-8
set -o allexport


#gettext
[ ! -f /home/tc/lang.tgz ] && curl -kLO# https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/${build}/lang.tgz > /dev/null 2>&1
[ ! -d "/usr/local/share/locale" ] && sudo mkdir -p "/usr/local/share/locale"
gunzip -c lang.tgz | sudo tar -xvf - -C /usr/local/share/locale > /dev/null 2>&1
locale > /dev/null 2>&1
#End Locale Setting process
export TEXTDOMAINDIR="/usr/local/share/locale"
set -o allexport
tz="ZZ"
load_zz

if [ "$FRKRNL" = "NO" ] && [ "${ucode}" != "${config_ucode}" ]; then
  # 언어 변경 감지 시: 새 urxvt 창을 덧띄우지 않고 현재 창(이미 UTF-8 +
  # unifont 폴백으로 CJK 렌더 가능)에서 exec 로 프로세스를 교체한다.
  # 새 LANG/LC_ALL 로 menu.sh 가 fresh 재시작되어 gettext 카탈로그가
  # 새 언어로 로드되고, 창은 단일 유지되어 창 누적(trick) 이 사라진다.
  # 단, X(urxvt) 안에서 실행 중일 때만 exec; 아니면 기존 urxvt 방식 폴백.
  if [ -n "${DISPLAY:-}" ] && [ -n "${WINDOWID:-}" ]; then
    exec /home/tc/menu.sh
  else
    urxvt -geometry 78x32+10+0 -fg orange -title "TCRP-mshell urxvt Menu" -e /home/tc/menu.sh
  fi
fi

# Download ethtool
# tce-load(shim)는 Alpine에서도 apk로 정상 설치하므로 유지, onboot.lst(TC 전용
# cde 파티션 기록)만 skip.
if [ "$FRKRNL" = "NO" ] && [ "$(which ethtool)_" == "_" ]; then
   echo "ethtool does not exist, install from tinycore"
   tce-load -iw ethtool iproute2 2>&1 >/dev/null
   if ! is_alpine; then
     sudo echo "ethtool.tcz" >> /mnt/${tcrppart}/cde/onboot.lst
     sudo echo "iproute2.tcz" >> /mnt/${tcrppart}/cde/onboot.lst
   fi
fi

# Reorder only when PCI bus order differs and the user explicitly approves.
sortnetif

# Alpine엔 onboot.lst 자체가 없어 grep이 항상 0을 반환해 자연히 비활성화되지만
# backuploader+restart(재부팅)를 포함하므로 명시적으로도 가드.
if ! is_alpine && [ "$FRKRNL" = "NO" ] && [ $(cat /mnt/${tcrppart}/cde/onboot.lst|grep "kmaps.tczglibc_apps.tcz" | wc -w) -gt 0 ]; then
    sudo sed -i "/kmaps.tczglibc_apps.tcz/d" /mnt/${tcrppart}/cde/onboot.lst    
    sudo echo "glibc_apps.tcz" >> /mnt/${tcrppart}/cde/onboot.lst
    sudo echo "kmaps.tcz" >> /mnt/${tcrppart}/cde/onboot.lst
    backuploader
    
    echo
    echo "We have finished bug fix for /mnt/${tcrppart}/cde/onboot.lst."
    restart
fi    


# Get actual IP
IP="$(/sbin/ifconfig | grep -i "inet " | grep -v "127.0.0.1" | awk '{print $2}' | cut -c 6- )"

if is_alpine && [ "${MSHELL_DOCKER_BUILDER:-0}" != 1 ]; then
    mshell_wired_guard || exit 1
fi
if [ -z "${MACADDR1}" ]; then
    MACADDR1=$(./macgen.sh "realmac" "eth0" "${MODEL}" 2>/dev/null)
    if [[ "${MACADDR1}" =~ ^[[:xdigit:]]{12}$ ]] && [ "$MACADDR1" != 000000000000 ]; then
        writeConfigKey "extra_cmdline" "mac1" "${MACADDR1}" || exit 1
    else
        echo "No valid Ethernet or Wi-Fi MAC address found." >&2
        exit 1
    fi
fi

if [ $(/sbin/ifconfig | grep eth1 | wc -l) -gt 0 ]; then
    MACADDR2=$(readConfigKey "extra_cmdline" "mac2")
    NETNUM="2"
    if [ -z "${MACADDR2}" ]; then
        MACADDR2=$(./macgen.sh "realmac" "eth1" "${MODEL}")
        writeConfigKey "extra_cmdline" "mac2" "${MACADDR2}"
    fi
fi

if [ $(/sbin/ifconfig | grep eth2 | wc -l) -gt 0 ]; then
    MACADDR3=$(readConfigKey "extra_cmdline" "mac3")
    NETNUM="3"
    if [ -z "${MACADDR3}" ]; then
        MACADDR3=$(./macgen.sh "realmac" "eth2" "${MODEL}")
        writeConfigKey "extra_cmdline" "mac3" "${MACADDR3}"
    fi
fi

if [ $(/sbin/ifconfig | grep eth3 | wc -l) -gt 0 ]; then
    MACADDR4=$(readConfigKey "extra_cmdline" "mac4")
    NETNUM="4"
    if [ -z "${MACADDR4}" ]; then
        MACADDR4=$(./macgen.sh "realmac" "eth3" "${MODEL}")
        writeConfigKey "extra_cmdline" "mac4" "${MACADDR4}"
    fi
fi

if [ $(/sbin/ifconfig | grep eth4 | wc -l) -gt 0 ]; then
    MACADDR5=$(readConfigKey "extra_cmdline" "mac5")
    NETNUM="5"
    if [ -z "${MACADDR5}" ]; then
        MACADDR5=$(./macgen.sh "realmac" "eth4" "${MODEL}")
        writeConfigKey "extra_cmdline" "mac5" "${MACADDR5}"
    fi
fi

if [ $(/sbin/ifconfig | grep eth5 | wc -l) -gt 0 ]; then
    MACADDR6=$(readConfigKey "extra_cmdline" "mac6")
    NETNUM="6"
    if [ -z "${MACADDR6}" ]; then
        MACADDR6=$(./macgen.sh "realmac" "eth5" "${MODEL}")
        writeConfigKey "extra_cmdline" "mac6" "${MACADDR6}"
    fi
fi

if [ $(/sbin/ifconfig | grep eth6 | wc -l) -gt 0 ]; then
    MACADDR7=$(readConfigKey "extra_cmdline" "mac7")
    NETNUM="7"
    if [ -z "${MACADDR7}" ]; then
        MACADDR7=$(./macgen.sh "realmac" "eth6" "${MODEL}")
        writeConfigKey "extra_cmdline" "mac7" "${MACADDR7}"
    fi
fi

if [ $(/sbin/ifconfig | grep eth7 | wc -l) -gt 0 ]; then
    MACADDR8=$(readConfigKey "extra_cmdline" "mac8")
    NETNUM="8"
    if [ -z "${MACADDR8}" ]; then
        MACADDR8=$(./macgen.sh "realmac" "eth7" "${MODEL}")
        writeConfigKey "extra_cmdline" "mac8" "${MACADDR8}"
    fi
fi
CURNETNUM=$(readConfigKey "extra_cmdline" "netif_num")

if [ "$CURNETNUM" != "$NETNUM" ]; then
  if [ $NETNUM -ge 1 ] && [ $NETNUM -le 8 ]; then
    for i in $(seq 8 -1 $((NETNUM + 1))); do
      DeleteConfigKey "extra_cmdline" "mac$i"
    done
  else
    echo "NETNUM must be between 1 and 8."
    exit 1
  fi
  writeConfigKey "extra_cmdline" "netif_num" "$NETNUM"
fi

checkmachine
checkcpu

echo  "download original pats.json file..."
[ -f /tmp/test_mode ] && VERBOSE_MODE=ON
if { [[ "$MACHINE" = "VIRTUAL" && "$HYPERVISOR" = "KVM" ]] || [ -f /tmp/test_mode ]; }; then
  curl -skL# https://raw.githubusercontent.com/PeterSuh-Q3/redpill-load/master/config/pats_t.json -o $configfile
else
  curl -skL# https://raw.githubusercontent.com/PeterSuh-Q3/redpill-load/master/config/pats.json -o $configfile
fi
# mirror the persistent copy into redpill-load/config for the loader build
[ -s "$configfile" ] && [ -d /home/tc/redpill-load/config ] && cp -f "$configfile" "$configfile_loader"

if [ $tcrppart == "mmc3" ]; then
    tcrppart="mmcblk0p3"
fi    

# Download dialog
if is_alpine; then
    # apk dialog로 직접 설치 - TC .tcz/cde/optional 다운로드 경로는 불필요.
    [ "$(which dialog)_" == "_" ] && sudo apk add dialog >/dev/null 2>&1
elif [ "$FRKRNL" = "NO" ] && [ "$(which dialog)_" == "_" ]; then
    sudo curl -kL# https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/${build}/tce/optional/dialog.tcz -o /mnt/${tcrppart}/cde/optional/dialog.tcz
    sudo curl -kL# https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/${build}/tce/optional/dialog.tcz.dep -o /mnt/${tcrppart}/cde/optional/dialog.tcz.dep
    sudo curl -kL# https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/${build}/tce/optional/dialog.tcz.md5.txt -o /mnt/${tcrppart}/cde/optional/dialog.tcz.md5.txt
    tce-load -i dialog
    if [ $? -eq 0 ]; then
        echo "Install dialog OK !!!"
    else
        tce-load -iw dialog
    fi
    sudo echo "dialog.tcz" >> /mnt/${tcrppart}/cde/onboot.lst
fi

# Download ntpclient
# Alpine 이식: ntpclient -> chrony 매핑(tce-load shim)이라 `which ntpclient`가
# 항상 비어있어 재진입하지만, onboot.lst(TC 전용 cde 파티션)에 쓰는 부분만
# 실패했음(실측, 2026-07-12). tce-load는 shim이 이미 idempotent 처리하므로
# onboot.lst 기록만 skip.
if [ "$FRKRNL" = "NO" ] && [ "$(which ntpclient)_" == "_" ]; then
   echo "ntpclient does not exist, install from tinycore"
   tce-load -iw ntpclient
   ! is_alpine && sudo echo "ntpclient.tcz" >> /mnt/${tcrppart}/cde/onboot.lst
fi

# Download mdadm
if [ "$FRKRNL" = "NO" ] && [ "$(which mdadm)_" == "_" ]; then
    echo "mdadm does not exist, install from tinycore"
    tce-load -iw mdadm
    ! is_alpine && sudo echo "mdadm.tcz" >> /mnt/${tcrppart}/cde/onboot.lst
fi

# Download sqlite3-bin
if [ "$FRKRNL" = "NO" ] && [ "$(which sqlite3)_" == "_" ]; then
    echo "sqlite3 does not exist, install from tinycore"
    tce-load -iw sqlite3-bin
    ! is_alpine && sudo echo "sqlite3-bin.tcz" >> /mnt/${tcrppart}/cde/onboot.lst
fi

# Download pigz
if is_alpine; then
    [ "$(which pigz)_" == "_" ] && sudo apk add pigz >/dev/null 2>&1
elif [ "$FRKRNL" = "NO" ] && [ "$(which pigz)_" == "_" ]; then
    echo "pigz does not exist, bringing over from repo"
    curl -skLO# https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/${build}/tools/pigz
    chmod 700 pigz
    sudo mv -vf pigz /usr/local/bin/
    backuploader
fi

#if [ "$FRKRNL" = "YES" ]; then
    #overwrite GNU tar and patch for friend
#    sudo rm /usr/bin/tar
#    sudo curl -skL# https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/main/tools/tar -o /usr/bin/tar
#    sudo chmod +x /usr/bin/tar
    
#    sudo rm /usr/bin/patch
#    sudo curl -skL# https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/main/tools/patch -o /usr/bin/patch
#    sudo chmod +x /usr/bin/patch
#fi    

# Download dtc, Don't used anymore 24.9.13
#if [ "$(which dtc)_" == "_" ]; then
#    echo "dtc dos not exist, Downloading dtc binary"
#    curl -skLO# https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/main/tools/dtc
#    chmod 700 dtc
#    sudo mv -vf dtc /usr/local/bin/
#fi   

# Download bspatch
getbspatch

# Download kmaps
# Alpine: 콘솔 keymap이 아니라 X11(xorg)이 키보드 입력을 담당하므로 kmaps.tcz
# 자체가 불필요 - 전체 skip.
if ! is_alpine && [ "$FRKRNL" = "NO" ] && [ $(cat /mnt/${tcrppart}/cde/onboot.lst|grep kmaps | wc -w) -eq 0 ]; then
    sudo curl -kL# https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/${build}/tce/optional/kmaps.tcz -o /mnt/${tcrppart}/cde/optional/kmaps.tcz
    sudo curl -kL# https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/${build}/tce/optional/kmaps.tcz.md5.txt -o /mnt/${tcrppart}/cde/optional/kmaps.tcz.md5.txt
    tce-load -i kmaps
    if [ $? -eq 0 ]; then
        echo "Install kmaps OK !!!"
    else
        tce-load -iw kmaps
    fi
    sudo echo "kmaps.tcz" >> /mnt/${tcrppart}/cde/onboot.lst
fi

# Download firmware-broadcom_bnx2x
# Alpine: apk linux-firmware-broadcom 대응이 별도 필요한 하드웨어 특수 케이스라
# 현재 범위 밖 - 전체 skip(문서화 필요 시 별도 작업).
if ! is_alpine && [ "$FRKRNL" = "NO" ] && [ $(cat /mnt/${tcrppart}/cde/onboot.lst|grep firmware-broadcom_bnx2x | wc -w) -eq 0 ]; then
    installtcz "firmware-broadcom_bnx2x.tcz"
    echo "Install firmware-broadcom_bnx2x OK !!!"
    backuploader
fi

# Download btrfs-progs
if [ "$FRKRNL" = "NO" ] && [ "$(which mkfs.btrfs)_" == "_" ]; then
    echo "btrfs-progs does not exist, install from tinycore"
    tce-load -iw btrfs-progs
    ! is_alpine && sudo echo "btrfs-progs.tcz" >> /mnt/${tcrppart}/cde/onboot.lst
fi

# Download lvm2
if [ "$FRKRNL" = "NO" ] && [ "$(which lvm)_" == "_" ]; then
    echo "lvm2 does not exist, install from tinycore"
    tce-load -iw lvm2
    ! is_alpine && sudo echo "lvm2.tcz" >> /mnt/${tcrppart}/cde/onboot.lst
fi

# Download zstd
#if [ "$FRKRNL" = "NO" ] && [ "$(which zstd)_" == "_" ]; then  
#    echo "zstd does not exist, install from tinycore"
#    tce-load -iw zstd 
#    sudo echo "zstd.tcz" >> /mnt/${tcrppart}/cde/onboot.lst
#fi

# copy tinycore pack and backup, except scsi-6.1.2-tinycore64.tcz
# Alpine: /tmp/tce(TC tce-load 스테이징 영역) 자체가 없어 skip.
if ! is_alpine && [ $(ls /tmp/tce/optional/ 2>/dev/null | grep -v scsi-6.1.2-tinycore64.tcz | wc -l) -gt 0 ]; then
    sudo cp -f /tmp/tce/optional/* /mnt/${tcrppart}/cde/optional
    backuploader
fi

# Download scsi-6.1.2-tinycore64.tcz
# Alpine 이식: TinyCore 커널(6.1.2-tinycore64) 전용 .tcz라 apk 대응 없음. Alpine 커널의
# scsi 모듈은 커널 패키지에 내장되므로 이 블록은 skip. (docs/alpine-migration-plan.md 착수 체크리스트 §kernel)
if ! is_alpine && [ "$FRKRNL" = "NO" ] && [ $(lspci -d ::107 | wc -l) -gt 0 ]; then
    tce-load -iw scsi-6.1.2-tinycore64.tcz
fi

# Correct an incompatible persisted BMI2 module mode before rendering the
# first menu, so the user never sees all-modules as the default on a CPU that
# cannot execute that target's BMI2-requiring pack.
autoCorrectBmi2ModuleMode

NEXT="m"
setSuggest $MODEL
resetNvidiaIfUnsupported
bfbay=$(readConfigKey "general" "bay")
if [ -z "${bfbay}" ]; then
  bay=${bfbay}
fi
writeConfigKey "general" "bay" "${bay}"

chk_shr_ex

# Until urxtv is available, Korean menu is used only on remote terminals.
_gv=""; kver=""; origin_plat=""; drmmode=""

while true; do
  reconcileNvmeSystemMenu || echo '[nvmesystem] Could not restore saved addon selection.' >&2
  _gv="$(resolveLiveKver)" || _gv="unknown|unknown"
  kver="${_gv%%|*}"
  if [ "${MDLNAME}" = "all-modules" ]; then
    if [[ "$kver" = "5.10.55" || "$kver" = "4.4.302" ]]; then
      drmmode="i915+AMD dual DRM"
    else
      drmmode="Intel DRM"
    fi
  elif [ "${MDLNAME}" = "custom-modules" ]; then
    drmmode="i915+AMD dual DRM"
  elif [ "${MDLNAME}" = "anodrm-modules" ]; then
    drmmode="No DRM"
  else
    drmmode="Unknown DRM"
  fi
  # NVMES/VMTOOLS(general.nvmesystem/general.vmtools-qemuga)는 "다음 빌드 때
  # 자동으로 다시 넣어줄지"에 대한 의도 플래그일 뿐이다 - 실제로 빌드에
  # 포함되는지는 bundled-exts.json에 그 키가 있느냐가 유일한 진실이므로,
  # 표시는 항상 그 파일을 직접 확인해서 도출한다(nvidiadriver와 동일한
  # 패턴, functions.sh:reconcile_addon_flags 참고). 이러면 세션 간 파일
  # 리셋으로 플래그와 실제 상태가 어긋나도 메뉴 표시만큼은 항상 정확하다.
  if nvmeSystemMenuEnabled; then
    NVMES="true"; nvmeaction="Enabled"
  else
    NVMES="false"; nvmeaction="Disabled"
  fi
  if jq -e 'has("vmtools-qemuga")' /home/tc/redpill-load/bundled-exts.json >/dev/null 2>&1; then
    VMTOOLS="true"; vmtoolsaction="Enabled"
  else
    VMTOOLS="false"; vmtoolsaction="Disabled"
  fi
  eval "MSG74=\"\${MSG${tz}74}\""
  eval "MSG75=\"\${MSG${tz}75}\""
  eval "MSG76=\"\${MSG${tz}76}\""
  if [ "${NVIDIA_ENABLED}" = "true" ]; then
    nvsel="${NVIDIA_DRIVER:-Auto}"
    [ "${NVIDIA_FFMPEG}" = "true" ] && nvsel="${nvsel}+ffmpeg"
    [ "${NVIDIA_CR}" = "true" ] && nvsel="${nvsel}+docker"
    nvlabel="$(printf "${MSG74}" "${nvsel}")"
  else
    nvlabel="${MSG75}"
  fi
  # 커널별 NVIDIA 메뉴 가용성. 이 프로젝트가 다루는 세 커널 계열:
  #   5.10.x - 470/535/550/580 전부 발행 (nvidiaMenu 내부에서 자동 판별)
  #   4.4.x  - 550 만 발행. nvidiaMenu 는 이제 커널을 인자로 받아 index 의
  #            kernels[$k].drivers 를 우선 조회하므로 자동으로 550 만 뜬다
  #   3.10.x - NVIDIA 드라이버 자체가 이 커널로 빌드된 적이 없음. 메인메뉴
  #            라벨부터 (Not Supported) 로 표기하고 하위메뉴 진입을 막는다
  #            (nvidiaMenu 를 열어봐야 빈 목록만 보고 오해하게 두지 않음)
  case "${kver}" in
    5.10.*|4.4.*) nv_locked="no" ;;
    3.10.*)       nv_locked="yes"; nvlabel="${MSG76}" ;;
    *)            nv_locked="hide" ;;
  esac
  # ===== Main ===== (로더 빌드 워크플로 — 순차 진행 항목)
  echo '= "=============== Main ==============="'                              > "${TMP_PATH}/menu"
  eval "echo \"m \\\"\${MSG${tz}02}, (${MODEL})\\\"\""     >> "${TMP_PATH}/menu"
  if [ -n "${MODEL}" ]; then
    eval "echo \"j \\\"\${MSG${tz}05} (${BUILD})\\\"\""  >> "${TMP_PATH}/menu"
    eval "echo \"s \\\"\${MSG${tz}03}\\\"\""             >> "${TMP_PATH}/menu"
    eval "echo \"a \\\"\${MSG${tz}72}\\\"\""             >> "${TMP_PATH}/menu"
    eval "echo \"z \\\"\${MSGZZ67}\\\"\""                >> "${TMP_PATH}/menu"
    # Keep the established (DT) marker guard; the assistant is Non-DT only.
    if ! echo "${platform}" | grep -q "(DT)"; then
      printf 'h "%s"\n' "${MSGZZ204}" >> "${TMP_PATH}/menu"
    fi
    [ "${nv_locked}" != "hide" ] && eval "echo \"g \\\"${nvlabel}\\\"\"" >> "${TMP_PATH}/menu"
    # k(selectldrmode) 와 c(seleudev) 는 최상위에서 빠지고 z(build-pre-option)
    # 의 하위메뉴 1·2번 항목으로 종속됐다 - 아래 build-pre-option() 참고.
    eval "echo \"p \\\"\${MSG${tz}18} (${BUILD}, ${drmmode}, ${MDLNAME}:${MLMETHOD})\\\"\""   >> "${TMP_PATH}/menu"
  else
    # 'c' only *moved* - it does not depend on MODEL (seleudev just sets DMPM and
    # swaps the ddsml/eudev addons), so keep it reachable before a model is
    # picked instead of hiding it along with the build-workflow items above.
    eval "echo \"c \\\"\${MSG${tz}01}, (${DMPM})\\\"\""      >> "${TMP_PATH}/menu"
  fi
  [ "$FRKRNL" = "YES" ] && \
  eval "echo \"y \\\"\${MSG${tz}58}\\\"\""               >> "${TMP_PATH}/menu"

  # ===== Environment ===== (설정/환경 옵션)
  echo '= "=============== Environment ==============="'                     >> "${TMP_PATH}/menu"
  eval "echo \"t \\\"\${MSG${tz}134}\\\"\""              >> "${TMP_PATH}/menu"
  eval "echo \"u \\\"\${MSG${tz}10}\\\"\""               >> "${TMP_PATH}/menu"
  eval "MSG86=\"\${MSG${tz}86}\""
  eval "echo \"v \\\"$(printf "${MSG86}" "${VERBOSE_MODE}")\\\"\""   >> "${TMP_PATH}/menu"
  eval "echo \"l \\\"\${MSG${tz}39}\\\"\""               >> "${TMP_PATH}/menu"

  # ===== Misc ===== (유지보수/시스템)
  echo '= "=============== Misc ==============="'                            >> "${TMP_PATH}/menu"
  # 2026-08-27: ipsettings가 멀티 NIC 배열로 바뀌면서(최대 8포트) 상태 표시도
  # 항목 수에 맞춰 요약한다. 아직 flat object인 예전 설정이 남아 있을 수
  # 있으므로 배열/object 둘 다 사용자가 실제로 static 메뉴를 열기 전엔
  # 건드리지 않고 여기서는 읽기만 한다(마이그레이션은 staticIpMenu 진입 시
  # migrate_ipsettings_schema()가 수행). 2026-08-28: 추가기능 하위메뉴에서
  # 메인메뉴 "추가기능" 바로 위로 이동.
  ipsettings_type="$(jq -r '(.ipsettings // [] | type)' /home/tc/user_config.json 2>/dev/null)"
  if [ "${ipsettings_type}" = "array" ]; then
    ipsettings_n="$(jq -r '.ipsettings | length' /home/tc/user_config.json 2>/dev/null)"
    case "${ipsettings_n}" in
      ''|0) STATICIP_STATUS="DHCP" ;;
      1) STATICIP_STATUS="$(jq -r '.ipsettings[0].ipiface // "?"' /home/tc/user_config.json 2>/dev/null) $(jq -r '.ipsettings[0].ipaddr' /home/tc/user_config.json 2>/dev/null)" ;;
      *) STATICIP_STATUS="$(jq -r '[.ipsettings[]|select(.primary==true)][0].ipiface // "?"' /home/tc/user_config.json 2>/dev/null) $(jq -r '[.ipsettings[]|select(.primary==true)][0].ipaddr // "?"' /home/tc/user_config.json 2>/dev/null) (+$((ipsettings_n - 1)))" ;;
    esac
  elif [ "$(jq -r '.ipsettings.ipset // empty' /home/tc/user_config.json 2>/dev/null)" = "static" ] && \
     [ -n "$(jq -r '.ipsettings.ipaddr // empty' /home/tc/user_config.json 2>/dev/null)" ]; then
    STATICIP_STATUS="$(jq -r '.ipsettings.ipiface // "?"' /home/tc/user_config.json 2>/dev/null) $(jq -r '.ipsettings.ipaddr' /home/tc/user_config.json 2>/dev/null)"
  else
    STATICIP_STATUS="DHCP"
  fi
  eval "MSG161=\"\${MSG${tz}161}\""
  eval "echo \"i \\\"${MSG161}: ${STATICIP_STATUS}\\\"\""  >> "${TMP_PATH}/menu"
  printf 'w "%s"\n' "${MSGZZ257}" >> "${TMP_PATH}/menu"
  github_dns_mode=$(jq -r '.github_access.mode // "standard"' /home/tc/user_config.json 2>/dev/null)
  [ "${github_dns_mode}" = "doh" ] && github_dns_status="DoH" || github_dns_status="Standard DNS"
  eval "echo \"d \\\"${MSGZZ187} [${github_dns_status}]\\\"\"" >> "${TMP_PATH}/menu"
  eval "echo \"n \\\"\${MSG${tz}59}\\\"\""               >> "${TMP_PATH}/menu"
  eval "echo \"x \\\"\${MSG${tz}07}\\\"\""               >> "${TMP_PATH}/menu"
  eval "echo \"b \\\"\${MSG${tz}13}\\\"\""               >> "${TMP_PATH}/menu"
  eval "echo \"r \\\"\${MSG${tz}14}\\\"\""               >> "${TMP_PATH}/menu"
  eval "echo \"e \\\"\${MSG${tz}15}\\\"\""               >> "${TMP_PATH}/menu"
  eval "echo \"o \\\"\${MSG${tz}73}\\\"\""               >> "${TMP_PATH}/menu"
  # 화면 크기에 맞춰 박스를 1행(backtitle 아래)부터 꽉 차게 그려 중앙배치
  # 여백/그림자 제거. (footer 버튼행은 dialog --menu 구조상 필수라 제거 불가,
  # 빈 여백만 최소화하고 그만큼 리스트 표시 행을 늘림)
  SCR_H=$(tput lines 2>/dev/null); SCR_W=$(tput cols 2>/dev/null)
  [ -z "${SCR_H}" ] && SCR_H=$(stty size 2>/dev/null | awk '{print $1}')
  [ -z "${SCR_W}" ] && SCR_W=$(stty size 2>/dev/null | awk '{print $2}')
  [ -z "${SCR_H}" ] && SCR_H=24; [ -z "${SCR_W}" ] && SCR_W=80
  BOX_H=$(( SCR_H - 1 )); [ ${BOX_H} -lt 10 ] && BOX_H=10   # backtitle(0행) 보존
  MENU_H=$(( BOX_H - 8 )); [ ${MENU_H} -lt 3 ] && MENU_H=3
  dialog --clear --default-item ${NEXT} --backtitle "`backtitle`" --colors \
    --begin 1 0 --no-shadow \
    --menu "${result}" ${BOX_H} ${SCR_W} ${MENU_H} --file "${TMP_PATH}/menu" \
    2>${TMP_PATH}/resp
  dlgret=$?
  # 실측 확인(2026-07-16): 이 dialog 빌드(1.3-20260107)는 ESC와 Cancel
  # 버튼을 종료 코드로 구분하지 않음(--no-cancel, DIALOG_ESC 환경변수 모두
  # 무시하고 둘 다 1 반환). 종료는 메뉴의 별도 항목(e: byebye)으로만
  # 하도록 하고, ESC/Cancel은 메뉴를 다시 그리기만 함(프로그램 종료 안 함).
  [ ${dlgret} -ne 0 ] && continue
  case `<"${TMP_PATH}/resp"` in
    # 카테고리 구분선 — 세 섹션 모두 동일한 "=" 태그를 공유하는 장식용 행이라
    # (선택돼도 어느 섹션인지 구분 불가) 아무 동작 없이 메뉴를 그대로 다시 그린다.
    =) ;;
    c) seleudev;        NEXT="p" ;;   # c 는 이제 p 바로 위 → 다음은 빌드
    m) modelMenu;       NEXT="j" ;;
    j) selectversion ;    NEXT="s" ;;     
    s) serialMenu;      NEXT="a" ;;
    a) # NIC 1개(eth0 뿐)면 목록 하위메뉴를 거칠 이유가 없다 - 고를 대상이
       # 하나뿐이므로 바로 최하단 메뉴(macMenu, real/random/manual 선택)로
       # 진입한다. NIC 이 2개 이상일 때만 macAddressMenu 목록을 연다.
       if [ $(/sbin/ifconfig | grep eth1 | wc -l) -gt 0 ]; then
         macAddressMenu
       else
         macMenu "eth0"
       fi
       NEXT="p" ;;
    z) build-pre-option ; NEXT="p" ;;
    h) nondtMappingMenu; NEXT="h" ;;
    g) [ "${nv_locked}" = "yes" ] || nvidiaMenu "${kver}"; NEXT="g" ;;
    p) # epyc7003ntb (PAS7700): 단일(single) standalone 방식으로 통일 —
       if is_alpine && [ "${MSHELL_DOCKER_BUILDER:-0}" != 1 ] && ! mshell_wired_guard; then
         NEXT="p"
         continue
       fi
       # 이중 컨트롤러 역할 선택 다이얼로그(ntbfsdn)는 제거했다. 피어가 없으므로
       # 두 번째 박스도 불필요하며, 설치는 misc addon 의 단일 노드 우회로 진행된다.
       if ! prepareNvmeSystemSources; then
         NEXT="z"
         continue
       fi
       if ! reconcileNvmeSystemMenu; then
         dialog --msgbox "$(gettext 'tcrp' 'Could not update or save the nvmesystem selection. Check the loader configuration.')" 0 0
         NEXT="z"
         continue
       fi
       if offerNvmeSystemBeforeBuild; then
         NEXT="p"
         continue
       fi
       if [ "${LDRMODE}" == "FRIEND" ]; then
         make_with_progress "fri" "${PREVENT_INIT}"
       #else  
       #  make_with_progress "jot" "${PREVENT_INIT}"
       fi  
       if [ "$FRKRNL" = "YES" ]; then
         NEXT="y"
       else
         NEXT="r"
       fi  
       ;;
    v)
        # Verbose Mode Toggle
        toggle_verbose_menu
        NEXT="p"
        ;;           
    y) sudo /root/boot.sh normal ;;
    i) staticIpMenu;    NEXT="n" ;;
    w) wifiAutoConnectMenu; NEXT="w" ;;
    d) githubDnsModeMenu; NEXT="d" ;;
    n) additional;      NEXT="p" ;;
    x) synopart;        NEXT="r" ;;
    t) netconsoleMenu;  NEXT="p" ;;
    u) editUserConfig;  NEXT="p" ;;
    l) langMenu ;;
    b) backuploader;   NEXT="r" ;;
    r) restart ;;
    e) byebye ;;
    o) break ;;
  esac
done

clear
echo -e "Call \033[1;32m./menu.sh\033[0m to return to menu"
