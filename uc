#!/bin/bash
#
# uc — macOS 通用控制（Universal Control）体检与自愈
#
#   uc               体检报告
#   uc rf            射频与链路压测快照（调路由器/USB前后对比）
#   uc fix [--deep]  重置通用控制（--deep 连同 rapportd 一起重置）
#   uc watch         后台守候，掉线/断链/排列/模式自动恢复
#   uc arrange       显示器排列快照（save / apply / auto / uc）
#   uc mode          主屏模式守护（show / save / apply / auto）
#   uc log           查看最近日志
#
# 设计原则：只用系统真实机制，不模拟点击任何 UI。
#

VERSION="1.7.0"
UC_BIN="/System/Library/CoreServices/UniversalControl.app/Contents/MacOS/UniversalControl"
UC_APP="/System/Library/CoreServices/UniversalControl.app"

# 显示器排列快照
UC_CFG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/uc"
UC_ARRANGE="$UC_CFG_DIR/arrange.tsv"
UC_NOAUTO="$UC_CFG_DIR/arrange.noauto"
UC_NOKEEPALIVE="$UC_CFG_DIR/keepalive.noauto"

# 显示模式快照（uuid \t 宽 \t 高 \t 刷新率 \t 像素宽）
UC_MODE="$UC_CFG_DIR/mode.tsv"
UC_MODE_OFF="$UC_CFG_DIR/mode.noauto"
# 游戏模式自动切档（进程名 \t uuid \t 宽 \t 高 \t 刷新率 \t 缩放倍率）
UC_GAME_MODE="$UC_CFG_DIR/game-mode.tsv"

# launchd 启动时环境变量极简，显式补齐，保证 system_profiler 等能找到
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:$PATH"

if [ -t 1 ]; then
  BOLD=$'\033[1m'; DIM=$'\033[2m'; RED=$'\033[31m'; GRN=$'\033[32m'
  YEL=$'\033[33m'; CYA=$'\033[36m'; RST=$'\033[0m'
else
  BOLD=''; DIM=''; RED=''; GRN=''; YEL=''; CYA=''; RST=''
fi

# ─────────────────────────── 采集 ───────────────────────────

uc_pid() {
  pgrep -f "UniversalControl.app/Contents/MacOS/UniversalControl" 2>/dev/null | head -1
}

uc_uptime() {
  local pid; pid=$(uc_pid)
  [ -z "$pid" ] && return
  local e; e=$(ps -o etime= -p "$pid" 2>/dev/null | tr -d ' ')
  [ -z "$e" ] && return
  # etime 形如 05:12 / 1:05:12 / 2-03:04:05
  local days=${e%%-*} rest=$e
  case "$e" in
    *-*) rest=${e#*-} ;;
    *)   days=0 ;;
  esac
  local hh=0 mm=0 ss=0
  local n; n=$(echo "$rest" | awk -F: '{print NF}')
  if [ "$n" = "3" ]; then
    hh=$(echo "$rest" | cut -d: -f1); mm=$(echo "$rest" | cut -d: -f2); ss=$(echo "$rest" | cut -d: -f3)
  else
    mm=$(echo "$rest" | cut -d: -f1); ss=$(echo "$rest" | cut -d: -f2)
  fi
  if [ "$days" != "0" ]; then echo "${days} 天"
  elif [ "$hh" != "0" ]; then echo "${hh} 小时"
  elif [ "$mm" != "0" ]; then echo "${mm} 分钟"
  else echo "${ss} 秒"; fi
}

# 输出：band|channel|width|rssi|rate|noise|country
wifi_info() {
  system_profiler SPAirPortDataType 2>/dev/null | awk '
    /Current Network Information:/ {
      inblk = 1; band = ""; chan = ""; width = ""; rssi = ""; noise = ""; rate = ""; country = ""
      next
    }
    inblk && /^ *Channel:/ {
      v = $0; sub(/^ *Channel: */, "", v)
      chan = v; sub(/[^0-9].*$/, "", chan)
      if (v ~ /6GHz/)      band = "6GHz"
      else if (v ~ /5GHz/) band = "5GHz"
      else if (v ~ /2GHz/) band = "2.4GHz"
      width = ""
      if (match(v, /[0-9]+MHz/)) width = substr(v, RSTART, RLENGTH)
    }
    inblk && /^ *Country Code:/ {
      v = $0; sub(/^ *Country Code: */, "", v); sub(/[[:space:]]*$/, "", v)
      country = v
    }
    inblk && /Signal \/ Noise:/ {
      v = $0; sub(/.*Signal \/ Noise: */, "", v)
      rssi = v; sub(/ .*/, "", rssi)
      if (match(v, /\/ *-[0-9]+/)) {
        noise = substr(v, RSTART, RLENGTH)
        sub(/^\/ */, "", noise)
      }
    }
    inblk && /Transmit Rate:/ {
      v = $0; sub(/.*Transmit Rate: */, "", v)
      rate = v; sub(/ .*/, "", rate)
      if (band != "") print band "|" chan "|" width "|" rssi "|" rate "|" noise "|" country
      exit
    }
  '
}

# 按国家码返回 AWDL 主社交信道（5GHz）
awdl_social_channel() {
  case "$1" in
    CN|US|CA|TW|HK|AU|NZ|SG|KR) echo "149" ;;
    *) echo "44" ;;
  esac
}

# 最近 60 秒 Wi-Fi 空口质量：cca_avg|interf_avg|samples
wifi_lqm_recent() {
  /usr/bin/log show --last 60s --predicate 'process == "airportd" AND eventMessage CONTAINS "cca="' --style compact 2>/dev/null | awk '
    /cca=/ {
      c = ""; it = ""
      if (match($0, /cca=[0-9.]+/)) { c = substr($0, RSTART+4, RLENGTH-4) }
      if (match($0, /interferenceTotal=[0-9.]+/)) { it = substr($0, RSTART+18, RLENGTH-18) }
      if (c != "") { cs += c + 0; is += (it == "" ? 0 : it + 0); n++ }
    }
    END {
      if (n > 0) printf "%.0f|%.0f|%d\n", cs/n, is/n, n
    }
  '
}

# 最近 30 秒蓝牙 A2DP 重传/丢包率：retx_avg|nosync_avg|rssi_avg|samples
bt_a2dp_retx() {
  /usr/bin/log show --last 30s --predicate 'process == "bluetoothd" AND eventMessage CONTAINS "A2DP LinkQualityReport"' --style compact 2>/dev/null | awk '
    /ReTx =/ {
      r = ""; ns = ""; rs = ""
      if (match($0, /ReTx = *[0-9.]+/)) { r = substr($0, RSTART, RLENGTH); sub(/.*= */, "", r) }
      if (match($0, /NoSync = *[0-9]+/)) { ns = substr($0, RSTART, RLENGTH); sub(/.*= */, "", ns) }
      if (match($0, /RSSI = *-[0-9]+/)) { rs = substr($0, RSTART, RLENGTH); sub(/.*= */, "", rs) }
      if (r != "") { sr += r + 0; sn += (ns == "" ? 0 : ns + 0); srs += (rs == "" ? 0 : rs + 0); n++ }
    }
    END {
      if (n > 0) printf "%.1f|%.0f|%.0f|%d\n", sr/n, sn/n, srs/n, n
    }
  '
}

# USB 3.x 高速外设与 2.4GHz 接收器统计：usb3_cnt|dongle_cnt|ipad_usb|dongle_names
usb_rf_crowd() {
  ioreg -p IOUSB -w0 -l 2>/dev/null | awk '
    function flush() {
      if (prod == "") return
      if (prod ~ /iPad/) ipad = 1
      if (bcd + 0 >= 768 && prod !~ /^Apple/ && prod !~ /Root Hub/) usb3++
      if (prod ~ /Receiver|Wireless|Dongle|2\.4G|Gaming Keyboard|Direwolf|Logitech|Razer/ && prod !~ /Apple/) {
        dongles++
        if (dnames != "") dnames = dnames "、"
        dnames = dnames prod
      }
      prod = ""; bcd = 0
    }
    /"USB Product Name" = / {
      flush()
      v = $0; sub(/.*"USB Product Name" = "/, "", v); sub(/".*$/, "", v)
      prod = v
    }
    /"bcdUSB" = / {
      v = $0; sub(/.*"bcdUSB" = /, "", v); sub(/[^0-9].*$/, "", v)
      bcd = v + 0
    }
    END {
      flush()
      printf "%d|%d|%d|%s\n", usb3+0, dongles+0, ipad+0, dnames
    }
  '
}

# 检查 Apple USB Ethernet DirectLink (anriX，iPad 有线通道)
anri_state() {
  local iface st
  for iface in anri0 anri1 anri2 anri3; do
    st=$(ifconfig "$iface" 2>/dev/null | awk '/status:/{print $2; exit}')
    if [ "$st" = "active" ]; then
      echo "up|$iface"
      return 0
    fi
  done
  echo "none|"
}

# 检查通用控制当前 ESTABLISHED TCP 连接数（连接 iPad 时为 4 条流：SYNC/EVNT/CLIP/DRAG）
uc_estab_count() {
  local pid; pid=$(uc_pid)
  [ -z "$pid" ] && { echo "0"; return; }
  lsof -nP -a -p "$pid" -iTCP -sTCP:ESTABLISHED 2>/dev/null | awk 'NR>1{c++} END{print c+0}'
}

# 读取近 20 秒内通用控制最后一次关键链路事件：connected | dropped | failed | ble_found | none
uc_recent_event() {
  local secs="${1:-20}"
  [ "$secs" -lt 1 ] 2>/dev/null && secs=1
  [ "$secs" -gt 20 ] 2>/dev/null && secs=20
  /usr/bin/log show --last "${secs}s" --predicate 'process == "UniversalControl"' --style compact 2>/dev/null | awk '
    /Connected, update connections:.*\(connected\)/ || /Accepting \(Connected\)/ || /Connected links changed: \[\] to/ || /Connection Ready/ { st = "connected"; next }
    /Disconnected \(connectionControllerUpdateConfiguredDevices\)/ || /Deactivating due to idle timeout/ { st = "dropped"; next }
    /Activation Failed/ || /Synchronization Failure/ { st = "failed"; next }
    /Device Found SF.*iPad/ { if (st == "") st = "ble_found" }
    END { print (st == "" ? "none" : st) }
  '
}

# 最近 N 分钟通用控制链路事件：ble_lost|act_fail|idle_to|conn_ready|sync_fail
uc_link_health() {
  local mins="${1:-30}"
  /usr/bin/log show --last "${mins}m" --predicate 'process == "UniversalControl"' --style compact 2>/dev/null | awk '
    /Device Lost SF/ { lost++ }
    /Activation Failed/ { act_fail++ }
    /Deactivating due to idle timeout/ { idle_to++ }
    /Connection Ready/ { ready++ }
    /Synchronization Failure/ { sync_fail++ }
    END { printf "%d|%d|%d|%d|%d\n", lost+0, act_fail+0, idle_to+0, ready+0, sync_fail+0 }
  '
}

# 输出每行：name|minorType|rssi
bt_connected() {
  system_profiler SPBluetoothDataType 2>/dev/null | awk '
    BEGIN { sec = 0; name = ""; type = ""; rssi = "" }
    /^      Connected:/ { sec = 1; next }
    /^      Not Connected:/ {
      if (sec && name != "") print name "|" type "|" rssi
      sec = 0; name = ""; next
    }
    sec && /^          [^ ].*:$/ {
      if (name != "") print name "|" type "|" rssi
      name = $0; sub(/^ +/, "", name); sub(/:$/, "", name)
      type = ""; rssi = ""
      next
    }
    sec && /^              Minor Type:/ { v = $0; sub(/.*Minor Type: */, "", v); type = v }
    sec && /^              RSSI:/       { v = $0; sub(/.*RSSI: */, "", v); rssi = v; sub(/ .*/, "", rssi) }
    END { if (sec && name != "") print name "|" type "|" rssi }
  '
}

bt_state() {
  system_profiler SPBluetoothDataType 2>/dev/null | awk '/State:/{print $2; exit}'
}

awdl_state() {
  local f; f=$(ifconfig awdl0 2>/dev/null | head -1)
  if [ -z "$f" ]; then echo "missing"; return; fi
  case "$f" in
    *UP*RUNNING*) echo "up" ;;
    *)            echo "down" ;;
  esac
}

vpn_active() {
  local out=""
  # 系统 VPN 服务（NetworkExtension 注册的那种）
  out=$(scutil --nc list 2>/dev/null | grep -E '^[[:space:]]*\* \(Connected\)' | sed -E 's/.*"(.*)".*/\1/' | paste -sd '、' -)
  # TUN 模式代理（Shadowrocket / Clash / Surge）：scutil 看不到，只能看路由
  local tun
  tun=$(netstat -rn 2>/dev/null | awk '
    # 只认 IPv4 的 0/1、128.0/1 半区路由，或指向 fake-IP 网关的默认路由
    ($1=="0/1" || $1=="128.0/1") && $2 ~ /^[0-9]+\./ { for(i=1;i<=NF;i++) if ($i ~ /^utun[0-9]+$/) print $i; next }
    $1=="default" && $2 ~ /^198\.18\./ { for(i=1;i<=NF;i++) if ($i ~ /^utun[0-9]+$/) print $i }
  ' | sort -u | paste -sd ',' -)
  if [ -n "$tun" ]; then
    # 必须用 printf 传参：bash 3.2 里「变量展开后紧跟中文字符」会截断整串
    if [ -n "$out" ]; then
      out=$(printf '%s、TUN 代理（%s）' "$out" "$tun")
    else
      out=$(printf 'TUN 代理（%s）' "$tun")
    fi
  fi
  echo "$out"
}

# 找出被多个接口同时占用的网段（同网段多网卡会让 Bonjour 应答走错网卡）
dup_subnets() {
  netstat -rn 2>/dev/null | awk '
    {
      # 路由行末尾可能带 ! 标志，接口名要遍历字段找
      iface = ""
      for (i = 1; i <= NF; i++) if ($i ~ /^(en|bridge)[0-9]+$/) iface = $i
      if (iface == "") next
      if ($2 !~ /^link#/) next                # 只要网段路由，跳过 ARP 主机路由
      net = $1
      if (net !~ /^[0-9]+\.[0-9]+/) next      # 只看 IPv4
      if (net ~ /\/32$/) next                 # 只跳过 /32 主机路由，保留 /15 /24 等网段路由
      if (net ~ /^(22[4-9]|23[0-9])\./) next   # 跳过组播（224.0.0.251 是 mDNS，所有网卡都有）
      if (net ~ /^169\.254/) next              # 跳过链路本地（所有网卡都有）
      key = net SUBSEP iface
      if (key in seen) next
      seen[key] = 1
      list[net] = list[net] " " iface
      cnt[net]++
    }
    END { for (n in list) if (cnt[n] >= 2) print n "|" list[n] }
  '
}

ipad_names() {
  system_profiler SPBluetoothDataType 2>/dev/null \
    | grep -E '^ {10}.*iPad.*:$' | sed -E 's/^ +//; s/:$//'
}

# 按「显示宽度」右侧补空格（中文占 2 列，printf 的 %-12s 会错位）
# 纯 shell 实现：UTF-8 下 CJK 字符 3 字节 1 字符 2 列，故 宽度 = 字符数 + (字节数-字符数)/2
pad() {
  local s="$1" n="$2" chars bytes w
  bytes=$(printf '%s' "$s" | LC_ALL=C wc -c | tr -d ' ')
  chars=$(printf '%s' "$s" | LC_ALL=en_US.UTF-8 wc -m | tr -d ' ')
  w=$((chars + (bytes - chars) / 2))
  if [ "$w" -lt "$n" ]; then
    printf '%s%*s' "$s" $((n - w)) ''
  else
    printf '%s' "$s"
  fi
}

type_cn() {
  case "$1" in
    Headset|Headphones) echo "耳机" ;;
    Speaker)            echo "音箱" ;;
    Mouse)              echo "鼠标" ;;
    Keyboard)           echo "键盘" ;;
    Gamepad)            echo "手柄" ;;
    Trackpad)           echo "触控板" ;;
    *)                  echo "设备" ;;
  esac
}

# ─────────────────────────── 体检 ───────────────────────────

cmd_check() {
  local model osv
  model=$(sysctl -n hw.model 2>/dev/null)
  osv=$(sw_vers -productVersion 2>/dev/null)

  local is_tty=0
  if [ -t 1 ]; then is_tty=1; printf "%s正在采集系统信息…%s" "$DIM" "$RST" >&2; fi

  local w; w=$(wifi_info)
  local band chan width rssi rate noise country
  band=$(echo "$w" | cut -d'|' -f1)
  chan=$(echo "$w" | cut -d'|' -f2)
  width=$(echo "$w" | cut -d'|' -f3)
  rssi=$(echo "$w" | cut -d'|' -f4)
  rate=$(echo "$w" | cut -d'|' -f5)
  noise=$(echo "$w" | cut -d'|' -f6)
  country=$(echo "$w" | cut -d'|' -f7)

  local bts aw anri anri_st anri_if pid up ipads vpns btrows dups
  local lqm cca interf lqm_n a2dp retx nosync a2dp_n usb_rf usb3_cnt dongle_cnt ipad_usb dongle_names
  local lhealth ble_lost act_fail idle_to conn_ready sync_fail
  bts=$(bt_state); aw=$(awdl_state); anri=$(anri_state)
  anri_st=$(echo "$anri" | cut -d'|' -f1); anri_if=$(echo "$anri" | cut -d'|' -f2)
  pid=$(uc_pid); up=$(uc_uptime); ipads=$(ipad_names); vpns=$(vpn_active); btrows=$(bt_connected)
  dups=$(dup_subnets)
  lqm=$(wifi_lqm_recent)
  cca=$(echo "$lqm" | cut -d'|' -f1); interf=$(echo "$lqm" | cut -d'|' -f2); lqm_n=$(echo "$lqm" | cut -d'|' -f3)
  a2dp=$(bt_a2dp_retx)
  retx=$(echo "$a2dp" | cut -d'|' -f1); nosync=$(echo "$a2dp" | cut -d'|' -f2); a2dp_n=$(echo "$a2dp" | cut -d'|' -f4)
  usb_rf=$(usb_rf_crowd)
  usb3_cnt=$(echo "$usb_rf" | cut -d'|' -f1); dongle_cnt=$(echo "$usb_rf" | cut -d'|' -f2)
  ipad_usb=$(echo "$usb_rf" | cut -d'|' -f3); dongle_names=$(echo "$usb_rf" | cut -d'|' -f4)
  lhealth=$(uc_link_health 30)
  ble_lost=$(echo "$lhealth" | cut -d'|' -f1); act_fail=$(echo "$lhealth" | cut -d'|' -f2)
  idle_to=$(echo "$lhealth" | cut -d'|' -f3); conn_ready=$(echo "$lhealth" | cut -d'|' -f4)
  sync_fail=$(echo "$lhealth" | cut -d'|' -f5)

  [ "$is_tty" = 1 ] && printf "\r\033[K" >&2

  local LA LB LC LF LD LE
  LA=$(pad "Wi-Fi" 13); LB=$(pad "蓝牙" 13); LC=$(pad "点对点链路" 13)
  LF=$(pad "有线直连" 13); LD=$(pad "通用控制" 13); LE=$(pad "已配对 iPad" 13)

  local risks=0

  echo
  printf "%s通用控制体检%s  %s%s / macOS %s · uc %s%s\n" "$BOLD" "$RST" "$DIM" "$model" "$osv" "$VERSION" "$RST"
  printf "%s────────────────────────────────────────────────%s\n" "$DIM" "$RST"
  echo
  printf "%s基础条件%s\n" "$BOLD" "$RST"

  # Wi-Fi
  if [ -n "$band" ]; then
    local q="" nsuf=""
    if [ -n "$rssi" ] && [ "$rssi" -lt -70 ] 2>/dev/null; then q="  ← 信号偏弱"; fi
    if [ -n "$noise" ]; then nsuf=$(printf ' / 噪声 %sdBm' "$noise"); fi
    printf "  %s✓%s %s%s · 信道 %s%s · %sdBm%s · %sMbps%s\n" \
      "$GRN" "$RST" "$LA" "$band" "$chan" "${width:+ ($width)}" "$rssi" "$nsuf" "$rate" "$DIM$q$RST"
    if [ "$band" = "2.4GHz" ]; then
      printf "      %s!%s 2.4GHz 与蓝牙共用频段，通用控制容易卡顿\n" "$YEL" "$RST"
      risks=$((risks+1))
    fi
  else
    printf "  %s✗%s %s未连接 Wi-Fi —— 通用控制必须有 Wi-Fi\n" "$RED" "$RST" "$LA"
    risks=$((risks+1))
  fi

  # 蓝牙
  if [ "$bts" = "On" ]; then
    printf "  %s✓%s %s已开启\n" "$GRN" "$RST" "$LB"
  else
    printf "  %s✗%s %s已关闭 —— 通用控制必须有蓝牙\n" "$RED" "$RST" "$LB"
    risks=$((risks+1))
  fi

  # AWDL 点对点
  case "$aw" in
    up)   printf "  %s✓%s %sawdl0 正常\n" "$GRN" "$RST" "$LC" ;;
    down) printf "  %s✗%s %sawdl0 已停用 —— 关闭再打开 Wi-Fi 可恢复\n" "$RED" "$RST" "$LC"
          risks=$((risks+1)) ;;
    *)    printf "  %s✗%s %sawdl0 不存在\n" "$RED" "$RST" "$LC"
          risks=$((risks+1)) ;;
  esac

  # iPad USB 有线通道
  if [ "$anri_st" = "up" ]; then
    printf "  %s✓%s %s%s 已激活（数据面走 USB，但控制面仍依赖 BLE + AWDL）\n" "$GRN" "$RST" "$LF" "$anri_if"
  elif [ "${ipad_usb:-0}" = "1" ]; then
    printf "  %s·%s %s已接 USB 线，但 anri 接口未激活\n" "$DIM" "$RST" "$LF"
  fi

  # 通用控制进程
  if [ -n "$pid" ]; then
    local upsuf="" estab
    estab=$(uc_estab_count)
    if [ -n "$up" ]; then upsuf=" · 已运行 $up"; fi
    if [ "${estab:-0}" -ge 4 ] 2>/dev/null; then
      printf "  %s✓%s %s运行中 · pid %s%s · 已连 iPad (%s 条流)\n" "$GRN" "$RST" "$LD" "$pid" "$upsuf" "$estab"
    else
      printf "  %s!%s %s运行中 · pid %s%s · 当前未连接 iPad (%s 条流)\n" "$YEL" "$RST" "$LD" "$pid" "$upsuf" "${estab:-0}"
    fi
  else
    printf "  %s!%s %s未运行（按需拉起属正常；若光标跨不过去执行 uc fix）\n" "$YEL" "$RST" "$LD"
  fi

  # iPad
  if [ -n "$ipads" ]; then
    printf "  %s✓%s %s%s\n" "$GRN" "$RST" "$LE" "$(echo "$ipads" | paste -sd '、' -)"
  else
    printf "  %s!%s %s未发现已配对的 iPad\n" "$YEL" "$RST" "$LE"
  fi

  echo
  printf "%s风险项%s\n" "$BOLD" "$RST"

  # 1) 5GHz 信道与 AWDL 社交信道冲突 & 空口干扰
  if [ "$band" = "5GHz" ] && [ -n "$chan" ]; then
    local awdl_ch; awdl_ch=$(awdl_social_channel "${country:-CN}")
    if [ "$chan" != "$awdl_ch" ]; then
      printf "  %s⚠%s Wi-Fi 信道 %s 与 AWDL 社交信道 %s（%s）不一致，单射频需频繁跳频\n" \
        "$YEL" "$RST" "$chan" "$awdl_ch" "${country:-CN}"
      printf "      %s→ 把路由器 5GHz 固定到信道 %s（80MHz），可消除跳频延迟%s\n" "$DIM" "$awdl_ch" "$RST"
      risks=$((risks+1))
    fi
  fi
  if [ -n "$cca" ] && [ "${cca:-0}" -ge 50 ] 2>/dev/null; then
    printf "  %s⚠%s 5GHz 信道 %s 空口干扰严重：CCA %s%%（外来干扰 %s%%，底噪 %sdBm）\n" \
      "$YEL" "$RST" "${chan:-?}" "$cca" "${interf:-?}" "${noise:-?}"
    printf "      %s→ 切换到更干净的 5GHz 信道（优先 149），否则 AWDL 握手极易超时%s\n" "$DIM" "$RST"
    risks=$((risks+1))
  elif [ -n "$noise" ] && [ "$noise" -gt -82 ] 2>/dev/null; then
    printf "  %s⚠%s Wi-Fi 底噪偏高（%sdBm，正常应低于 -85dBm）\n" "$YEL" "$RST" "$noise"
    risks=$((risks+1))
  fi

  # 2) 蓝牙实测重传率 + 蓝牙拥塞
  if [ -n "$retx" ] && awk "BEGIN{exit !($retx >= 15.0)}" 2>/dev/null; then
    printf "  %s⚠%s 蓝牙 2.4GHz 严重丢包：A2DP 重传率 %s%%（NoSync %s/秒）\n" \
      "$YEL" "$RST" "$retx" "${nosync:-?}"
    printf "      %s→ 这会直接导致 iPad 的 BLE 广播丢失（BLE device lost）并拖垮通用控制%s\n" "$DIM" "$RST"
    risks=$((risks+1))
  fi

  local btcount audio weak
  btcount=$(printf '%s\n' "$btrows" | grep -c '|')
  audio=$(printf '%s\n' "$btrows" | awk -F'|' '$2=="Headset"||$2=="Headphones"||$2=="Speaker"{print $1}')
  weak=$(printf '%s\n' "$btrows" | awk -F'|' '$3!="" && $3+0 < -70 {print $1}')

  if [ "${btcount:-0}" -ge 3 ] 2>/dev/null || [ -n "$audio" ] || [ -n "$weak" ]; then
    if [ "${btcount:-0}" -ge 3 ] 2>/dev/null; then
      printf "  %s⚠%s 蓝牙同时连接 %s 个设备，会挤占通用控制的握手链路\n" "$YEL" "$RST" "$btcount"
    else
      printf "  %s⚠%s 蓝牙存在高占用音频或弱信号设备（当前连接 %s 个）\n" "$YEL" "$RST" "$btcount"
    fi
    printf '%s\n' "$btrows" | awk -F'|' 'NF>=2 && $1!=""' | while IFS='|' read -r n t r; do
      [ -z "$n" ] && continue
      local note=""
      case "$t" in
        Headset|Headphones|Speaker) note="  ← 音频流最占带宽，最该断" ;;
        *) if [ -n "$r" ] && [ "$r" -lt -70 ] 2>/dev/null; then note="  ← 信号偏弱，重传多"; fi ;;
      esac
      printf "      %s %s%s%s%s\n" "$(pad "$(type_cn "$t")" 6)" "$(pad "$n" 28)" \
        "$DIM" "${r:+${r}dBm}" "$RST$note"
    done
    printf "      %s→ 不用时断开蓝牙音频设备，能显著降低 BLE 丢包%s\n" "$DIM" "$RST"
    risks=$((risks+1))
  else
    printf "  %s✓%s 蓝牙负载正常（连接 %s 个设备）\n" "$GRN" "$RST" "${btcount:-0}"
  fi

  # 3) USB 3.x + 2.4GHz 接收器射频挤压
  if [ "${usb3_cnt:-0}" -ge 2 ] 2>/dev/null && [ "${dongle_cnt:-0}" -ge 1 ] 2>/dev/null; then
    printf "  %s⚠%s USB 3.x 高速外设（%s 个）与 2.4GHz 无线接收器（%s 个）共存\n" \
      "$YEL" "$RST" "$usb3_cnt" "$dongle_cnt"
    [ -n "$dongle_names" ] && printf "      %s接收器：%s%s\n" "$DIM" "$dongle_names" "$RST"
    printf "      %s→ USB 3.x 谐波落在 2.4GHz，建议把硬盘盒拉离 Mac 本体，接收器用 USB2 延长线引出%s\n" "$DIM" "$RST"
    risks=$((risks+1))
  fi

  # 4) 近 30 分钟通用控制真实断链事件（绝不假报健康）
  if [ "${act_fail:-0}" -gt 0 ] 2>/dev/null || [ "${ble_lost:-0}" -ge 3 ] 2>/dev/null; then
    printf "  %s⚠%s 近 30 分钟链路不稳定：BLE 丢失 %s 次 · 握手失败(-6727) %s 次 · 空闲断链 %s 次\n" \
      "$YEL" "$RST" "$ble_lost" "$act_fail" "$idle_to"
    if [ "${act_fail:-0}" -gt 0 ] 2>/dev/null; then
      printf "      %s→ 命中 -6727 说明 rapportd 设备表失步，建议执行 %suc fix --deep%s%s\n" "$DIM" "$CYA" "$RST" "$DIM"
    fi
    risks=$((risks+1))
  else
    printf "  %s✓%s 近 30 分钟无严重断链（BLE 丢失 %s 次 · 就绪 %s 次）\n" "$GRN" "$RST" "${ble_lost:-0}" "${conn_ready:-0}"
  fi

  # 同网段多网卡
  if [ -n "$dups" ]; then
    printf "  %s⚠%s 多个网卡在同一网段，Bonjour 应答可能走错网卡\n" "$YEL" "$RST"
    printf '%s\n' "$dups" | while IFS='|' read -r net ifs; do
      [ -z "$net" ] && continue
      printf "      %s%s→%s %s\n" "$(pad "$net" 15)" "$DIM" "$RST" "$(echo $ifs)"
    done
    printf "      %s→ 通用控制靠 Bonjour 发现设备，多路径会导致时好时坏%s\n" "$DIM" "$RST"
    printf "      %s→ 关掉多余网卡，只留一条到 iPad 所在网络的路径%s\n" "$DIM" "$RST"
    risks=$((risks+1))
  fi

  # VPN
  if [ -n "$vpns" ]; then
    printf "  %s⚠%s VPN 已启用：%s\n" "$YEL" "$RST" "$vpns"
    printf "      %s会改写默认路由，可能干扰 iCloud 设备发现与点对点链路%s\n" "$DIM" "$RST"
    printf "      %s→ 掉线时先关掉它试试；或给它开分流，让局域网直连%s\n" "$DIM" "$RST"
    risks=$((risks+1))
  else
    printf "  %s✓%s 未检测到活动的 VPN\n" "$GRN" "$RST"
  fi

  # 显示器排列（重连后被打回默认是常见抱怨）
  if [ -n "$(ucd_bin)" ]; then
    if [ ! -f "$UC_ARRANGE" ]; then
      printf "  %s·%s 显示器排列尚未保存快照\n" "$DIM" "$RST"
      printf "      %s→ 摆好位置后执行 %suc arrange save%s%s，以后重连可一键贴回%s\n" "$DIM" "$CYA" "$RST" "$DIM" "$RST"
    else
      local apl arc
      apl=$(arrange_plan); arc=$?
      if [ "$arc" = "2" ]; then
        printf "  %s⚠%s 显示器排列读不到（ucdisplay 失效）\n" "$YEL" "$RST"
        printf "      %s→ 重新运行一次 install.sh 重装 ucdisplay%s\n" "$DIM" "$RST"
        risks=$((risks+1))
      elif [ -z "$apl" ]; then
        printf "  %s✓%s 显示器排列与快照一致\n" "$GRN" "$RST"
      else
        printf "  %s⚠%s 显示器排列与快照不一致\n" "$YEL" "$RST"
        printf '%s\n' "$apl" | while IFS=$'\t' read -r _uuid _sx _sy _rest; do
          [ -z "$_uuid" ] && continue
          printf "      %s  快照 (%s, %s)  当前 (%s)\n" "$_uuid" "$_sx" "$_sy" "$_rest"
        done
        printf "      %s→ 执行 %suc arrange apply%s%s 还原%s\n" "$DIM" "$CYA" "$RST" "$DIM" "$RST"
        risks=$((risks+1))
      fi
    fi
  fi

  echo
  printf "%s────────────────────────────────────────────────%s\n" "$DIM" "$RST"
  if [ "$risks" -eq 0 ]; then
    printf "结论：未发现明显风险项。若仍掉线，执行 %suc fix%s 重置。\n" "$CYA" "$RST"
  else
    printf "结论：%s 个风险项。处理后可执行 %suc fix%s 重置通用控制。\n" "$risks" "$CYA" "$RST"
  fi
  echo
}

# ─────────────────────────── 射频与链路快照 ───────────────────────────

cmd_rf() {
  local mins="${1:-30}"
  case "$mins" in ''|*[!0-9]*) mins=30 ;; esac
  [ "$mins" -lt 1 ] && mins=1

  local is_tty=0
  if [ -t 1 ]; then is_tty=1; printf "%s正在采集射频与链路指标…%s" "$DIM" "$RST" >&2; fi

  local w; w=$(wifi_info)
  local band chan width rssi rate noise country
  band=$(echo "$w" | cut -d'|' -f1); chan=$(echo "$w" | cut -d'|' -f2)
  width=$(echo "$w" | cut -d'|' -f3); rssi=$(echo "$w" | cut -d'|' -f4)
  rate=$(echo "$w" | cut -d'|' -f5); noise=$(echo "$w" | cut -d'|' -f6)
  country=$(echo "$w" | cut -d'|' -f7)
  local awdl_ch; awdl_ch=$(awdl_social_channel "${country:-CN}")

  local lqm cca interf lqm_n
  lqm=$(wifi_lqm_recent)
  cca=$(echo "$lqm" | cut -d'|' -f1); interf=$(echo "$lqm" | cut -d'|' -f2); lqm_n=$(echo "$lqm" | cut -d'|' -f3)

  local a2dp retx nosync a2dp_rssi a2dp_n
  a2dp=$(bt_a2dp_retx)
  retx=$(echo "$a2dp" | cut -d'|' -f1); nosync=$(echo "$a2dp" | cut -d'|' -f2)
  a2dp_rssi=$(echo "$a2dp" | cut -d'|' -f3); a2dp_n=$(echo "$a2dp" | cut -d'|' -f4)

  local usb_rf usb3_cnt dongle_cnt ipad_usb dongle_names
  usb_rf=$(usb_rf_crowd)
  usb3_cnt=$(echo "$usb_rf" | cut -d'|' -f1); dongle_cnt=$(echo "$usb_rf" | cut -d'|' -f2)
  ipad_usb=$(echo "$usb_rf" | cut -d'|' -f3); dongle_names=$(echo "$usb_rf" | cut -d'|' -f4)

  local aw anri anri_st anri_if
  aw=$(awdl_state); anri=$(anri_state)
  anri_st=$(echo "$anri" | cut -d'|' -f1); anri_if=$(echo "$anri" | cut -d'|' -f2)

  local lh ble_lost act_fail idle_to conn_ready sync_fail
  lh=$(uc_link_health "$mins")
  ble_lost=$(echo "$lh" | cut -d'|' -f1); act_fail=$(echo "$lh" | cut -d'|' -f2)
  idle_to=$(echo "$lh" | cut -d'|' -f3); conn_ready=$(echo "$lh" | cut -d'|' -f4)
  sync_fail=$(echo "$lh" | cut -d'|' -f5)

  [ "$is_tty" = 1 ] && printf "\r\033[K" >&2

  echo
  printf "%s射频与链路压测快照%s  %s(%s · 近 %s 分钟)%s\n" "$BOLD" "$RST" "$DIM" "$(date '+%H:%M:%S')" "$mins" "$RST"
  printf "%s────────────────────────────────────────────────%s\n" "$DIM" "$RST"
  printf "  5GHz Wi-Fi   %s · 信道 %s%s（%s）· 信号 %sdBm / 底噪 %sdBm\n" \
    "${band:-无}" "${chan:-?}" "${width:+ ($width)}" "${country:-CN}" "${rssi:-?}" "${noise:-?}"
  if [ "$band" = "5GHz" ] && [ "$chan" = "$awdl_ch" ]; then
    printf "  AWDL 对齐    %s✓ 已与社交信道 %s 对齐（零跳频）%s\n" "$GRN" "$awdl_ch" "$RST"
  else
    printf "  AWDL 对齐    %s⚠ 当前信道 %s ≠ 目标 %s（建议路由器切到信道 %s）%s\n" \
      "$YEL" "${chan:-?}" "$awdl_ch" "$awdl_ch" "$RST"
  fi
  if [ -n "$cca" ]; then
    printf "  空口占用     CCA %s%% · 外来干扰 %s%%（采样 %s 条）\n" "$cca" "${interf:-?}" "${lqm_n:-0}"
  else
    printf "  空口占用     %s无近期 LQM 采样%s\n" "$DIM" "$RST"
  fi
  if [ -n "$retx" ]; then
    printf "  蓝牙 A2DP    重传率 %s%% · NoSync %s/s · RSSI %sdBm（采样 %s 条）\n" \
      "$retx" "${nosync:-?}" "${a2dp_rssi:-?}" "${a2dp_n:-0}"
  else
    printf "  蓝牙 A2DP    %s当前无活跃蓝牙音频流（最理想状态）%s\n" "$GRN" "$RST"
  fi
  if [ -n "$dongle_names" ]; then
    printf "  USB / 2.4G   USB3 外设 %s 个 · 无线接收器 %s 个（%s）\n" \
      "${usb3_cnt:-0}" "${dongle_cnt:-0}" "$dongle_names"
  else
    printf "  USB / 2.4G   USB3 外设 %s 个 · 无线接收器 %s 个\n" \
      "${usb3_cnt:-0}" "${dongle_cnt:-0}"
  fi
  local rf_estab; rf_estab=$(uc_estab_count)
  printf "  传输接口     awdl0=%s · iPad USB=%s%s · 活跃流=%s/4\n" \
    "$aw" "${anri_st}" "${anri_if:+ ($anri_if)}" "${rf_estab:-0}"
  printf "  UC 链路(%sm) BLE丢失=%s · -6727失败=%s · 空闲拆链=%s · 同步失败=%s · 就绪=%s\n" \
    "$mins" "$ble_lost" "$act_fail" "$idle_to" "$sync_fail" "$conn_ready"
  printf "%s────────────────────────────────────────────────%s\n" "$DIM" "$RST"
  printf "  %s提示：调完路由器信道或 USB 位置后过 5 分钟再跑一次 uc rf 对比。%s\n\n" "$DIM" "$RST"
}

# ─────────────────────── 显示器排列 ───────────────────────
#
# 重连、唤醒、显示器热插拔之后，macOS 常把副屏位置「重新居中」甚至丢到
# 主屏外面。这里做的是：把理想排列存成快照，发现漂移就贴回去（永久写入）。

# 找到 ucdisplay 二进制
ucd_bin() {
  if [ -n "$UC_DISPLAY" ] && [ -x "$UC_DISPLAY" ]; then printf '%s' "$UC_DISPLAY"; return 0; fi
  local d=""
  if [ -n "$0" ]; then d=$(cd "$(dirname "$0")" 2>/dev/null && pwd); fi
  local c
  for c in "$d/ucdisplay" "$d/tools/ucdisplay" "$HOME/bin/ucdisplay" \
           "/usr/local/bin/ucdisplay" "/opt/homebrew/bin/ucdisplay"; do
    if [ -x "$c" ]; then printf '%s' "$c"; return 0; fi
  done
  command -v ucdisplay 2>/dev/null
}

arrange_tsv() {
  local u; u=$(ucd_bin)
  [ -z "$u" ] && return 1
  "$u" list --tsv 2>/dev/null
}

# ── iPad 逻辑位置：为什么只能看、不能改 ──
#
# 这里曾经有过一套「整份备份 / 写回通用控制 Configuration」的实现，
# 后来整段删掉了，因为实测证明它没用而且有害：
#
#   · 边表 12 小时零变化。期间通用控制断连重连 4 次，边值一个都没动。
#     说明那张「设备↔显示器」边表记录的是**连接事件历史**，不是位置配置。
#   · 写回必须重启 UniversalControl 进程才会被重读，而一重启，iPad
#     断连重连，位置就被重置回 (0,0)——和主屏完全重叠。
#     等于花钱买罪受：什么都没改，反而把好位置弄没了。
#
# iPad 的真实逻辑位置在 WindowServer 的显示配置里：
#   ~/Library/Preferences/ByHost/com.apple.windowserver.displays.<uuid>.plist
#   → DisplaySets.Configs[].DisplayConfig[]，条目带 OriginX / OriginY。
# 但它没有 CGDirectDisplayID，CGConfigureDisplayOrigin 碰不到；
# 直接改 plist 又要重启 WindowServer（等于注销重登）。
# 所以结论是：**只能人手动在系统设置里拖，工具能做的是把现状读出来告诉你。**
#
# 下面保留的解码能力全部只读，不写任何东西。

ucblob_domain="com.apple.universalcontrol"

# 定位真实的 ByHost plist 文件
ucblob_path() {
  local f
  for f in "$HOME/Library/Preferences/ByHost/$ucblob_domain."*.plist; do
    if [ -f "$f" ]; then printf '%s' "$f"; return 0; fi
  done
  return 1
}

# 从 WindowServer 的显示配置里读 iPad 的逻辑位置（只读）。
#
# iPad 在通用控制下没有 CGDirectDisplayID，CGGetOnlineDisplayList 看不到它，
# 但 WindowServer 的持久化配置里会留一条带 OriginX/OriginY 的记录。
# 这条记录只用于「看」：能据此判断系统是不是又把它丢回 (0,0) 和主屏重叠了。
ipad_position() {
  if ! command -v python3 >/dev/null 2>&1; then
    printf "%s·%s 需要 python3 才能解析显示配置\n" "$DIM" "$RST"
    return 1
  fi
  local ws
  ws=$(ls -t "$HOME/Library/Preferences/ByHost/com.apple.windowserver.displays."*.plist 2>/dev/null | head -1)
  if [ -z "$ws" ]; then
    printf "%s✗%s 找不到 WindowServer 显示配置\n" "$RED" "$RST"
    return 1
  fi

  # 物理屏 UUID（前 8 位）与主屏原点，由 ucdisplay 提供
  local phys main
  phys=$(arrange_tsv 2>/dev/null | cut -f1 | tr '\n' ',' | sed 's/,$//')
  main=$(arrange_tsv 2>/dev/null | awk -F'\t' '$7=="1"{printf "%s,%s,%s,%s",$2,$3,$5,$6; exit}')

  printf "\niPad 逻辑位置\n\n"
  printf "  %s配置文件：%s%s\n" "$DIM" "$(basename "$ws")" "$RST"

  python3 - "$ws" "$phys" "$main" <<'PY'
import plistlib, sys
from collections import Counter

ws, phys_s, main_s = sys.argv[1], sys.argv[2], sys.argv[3]
phys = set(x for x in phys_s.split(',') if x)
main = None      # (x, y, w, h)
if main_s and main_s.count(',') == 3:
    try:
        a, b, w, h = [float(v) for v in main_s.split(',')]
        main = (a, b, w, h)
    except ValueError:
        main = None

d = plistlib.load(open(ws, 'rb'))
cfgs = (d.get('DisplaySets') or {}).get('Configs') or []

def origin(x):
    for key in ('CurrentInfo', 'UnmirrorInfo'):
        i = x.get(key) or {}
        if i.get('OriginX') is not None:
            return i.get('OriginX'), i.get('OriginY')
    return None

# iPad 条目 = UUID 不在物理屏列表里、且尺寸像 iPad 的那条
def is_ipad(x):
    u = (x.get('UUID') or '').upper()
    if not u: return False
    if u[:8] in phys: return False
    o = origin(x)
    return o is not None

print(f"  历史配置：{len(cfgs)} 条")

# 找「含当前物理屏排列」的那条，看里面有没有 iPad
cur_cfg = None
for c in cfgs:
    dc = c.get('DisplayConfig') or []
    ids = set((x.get('UUID') or '')[:8].upper() for x in dc if isinstance(x, dict))
    if phys and ids == phys:
        cur_cfg = c
        break

ipads_in_cur = []
if cur_cfg:
    ipads_in_cur = [x for x in (cur_cfg.get('DisplayConfig') or []) if isinstance(x, dict) and is_ipad(x)]

print()
if ipads_in_cur:
    for x in ipads_in_cur:
        ox, oy = origin(x)
        tag = ''
        if main and (ox, oy) == (main[0], main[1]):
            tag = '   ← 与主屏完全重叠'
        print(f"  当前排列里 iPad 在 ({int(ox)}, {int(oy)}){tag}")
        if tag:
            print("     这个位置就是它跟着主屏一起动的原因，鼠标在主屏上会直接穿过去。")
else:
    print("  当前排列里没有 iPad 条目")
    print("     · 要么这次连接还没落盘")
    print("     · 要么通用控制暂时没给它独立位置（下次连接会重新算）")

# 历史位置统计
# 注意：这里只能靠「UUID 不在当前物理屏列表里」来筛，所以会把其他
# 已经断开的显示器也算进来（它们同样是 1920x1080）。数字看趋势，
# 别当成精确的 iPad 历史。
c = Counter()
for cfg in cfgs:
    dc = cfg.get('DisplayConfig') or []
    ids = set((x.get('UUID') or '')[:8].upper() for x in dc if isinstance(x, dict))
    # 只统计和「当前物理屏」出现在同一条配置里的非物理屏，过滤掉纯历史设备
    if phys and not (ids & phys):
        continue
    for x in dc:
        if isinstance(x, dict) and is_ipad(x):
            o = origin(x)
            if o: c[(o[0], o[1])] += 1

if c:
    print()
    print("  历史上非物理屏条目出现的位置（含 iPad 和其他已断开的显示器）：")
    for (ox, oy), n in c.most_common(6):
        note = ''
        if main:
            mx, my, mw, mh = main
            if (ox, oy) == (mx, my):
                note = '  ⚠ 和主屏重叠'
            elif ox >= mx + mw * 0.5:
                note = '  主屏右侧'
            elif ox <= mx - mw * 0.5:
                note = '  主屏左侧'
            elif oy >= my + mh * 0.5:
                note = '  主屏下方'
            elif oy <= my - mh * 0.5:
                note = '  主屏上方'
        print(f"    ({int(ox):>6}, {int(oy):>6})  {n:>2} 次{note}")

print()
print("  怎么改：")
print("    系统设置 → 显示器 → 排列，iPad 连着时会作为第三个方块出现，")
print("    直接拖到想要的位置。命令行改不了——它没有 displayID，")
print("    而改配置文件要重启 WindowServer，等于注销重登。")
print()
PY
}

# 任一显示器休眠时输出 yes。休眠状态下 WindowServer 拒绝一切排列变更。
arrange_asleep() {
  local u; u=$(ucd_bin)
  if [ -z "$u" ]; then echo "no"; return 0; fi
  local r; r=$("$u" asleep 2>/dev/null)
  echo "${r:-no}"
}

# 输出：uuid \t 快照x \t 快照y \t 当前x,当前y  （只列有差异的）
#
# 返回码有含义，调用方必须区分：
#   0  正常，输出可能为空（= 一致）
#   1  没有快照
#   2  读不到显示器数据（ucdisplay 挂了 / 没有权限）
#
# 早期版本把 2 和「一致」混在一起，结果 ucdisplay 完全失效时
# uc arrange apply 照样报「✓ 排列一致」并返回 0 —— 静默失败。
arrange_plan() {
  [ -f "$UC_ARRANGE" ] || return 1
  local cur; cur=$(mktemp /tmp/uc-arrange.XXXXXX) || return 1
  arrange_tsv > "$cur" 2>/dev/null
  if [ ! -s "$cur" ]; then
    rm -f "$cur"
    return 2
  fi
  awk -F'\t' '
    NR == FNR { sx[$1] = $2; sy[$1] = $3; next }
    ($1 in sx) && ($2 != sx[$1] || $3 != sy[$1]) {
      printf "%s\t%s\t%s\t%s,%s\n", $1, sx[$1], sy[$1], $2, $3
    }
  ' "$UC_ARRANGE" "$cur"
  rm -f "$cur"
}

# 按快照还原，还原台数写入 ARRANGE_RESTORED
arrange_restore() {
  ARRANGE_RESTORED=0
  local plan rc
  plan=$(arrange_plan); rc=$?
  [ "$rc" = "2" ] && return 1
  [ -z "$plan" ] && return 0
  local u; u=$(ucd_bin)
  [ -z "$u" ] && return 1
  local uuid sx sy rest
  while IFS=$'\t' read -r uuid sx sy rest; do
    [ -z "$uuid" ] && continue
    # 不加 --permanent：CGCompleteDisplayConfiguration 是整份显示配置事务提交，
    # 提交那一刻各屏的模式会被一起捕获。带 permanent 就把它永久写进
    # windowserver plist —— 唤醒瞬间抓到降级模式就会被钉死成「新常态」。
    # 会话级同样能立刻生效，但重启/重连后系统还有机会回到原模式。
    if "$u" set "$uuid" "$sx" "$sy" >/dev/null 2>&1; then
      printf "  %s  (%s) → (%s, %s)  %s✓%s\n" "$uuid" "$rest" "$sx" "$sy" "$GRN" "$RST"
      ARRANGE_RESTORED=$((ARRANGE_RESTORED + 1))
    else
      printf "  %s  (%s) → (%s, %s)  %s✗%s\n" "$uuid" "$rest" "$sx" "$sy" "$RED" "$RST"
    fi
  done <<EOF
$plan
EOF
}

# ─────────────────────────── 主屏模式守护 ───────────────────────────
#
# 为什么需要这一节：
#
# arrange_restore 调的是 CGCompleteDisplayConfiguration —— 那不是「把 A 屏
# 挪到某个坐标」，而是一次**整份显示配置事务提交**，提交那一刻每台显示器
# 正在用的模式会被一起捕获并写盘。
#
# 而守候逻辑最常提交的时机恰恰是最坏的：
#   · 唤醒后 0.3 秒（4K@160Hz 的 DSC 链路还在重训练）
#   · 显示器刚重新上线（日志里的「显示配置变动」）
# 这时候抓到的往往是降级模式，配合 --permanent 就钉进了
# ~/Library/Preferences/ByHost/com.apple.windowserver.displays.*.plist。
# Mi Monitor 的历史记录里 160 → 144 → 120 → 60 的阶梯就是这么来的。
#
# 所以：动排列之前先确认模式没掉，掉了先拉回来。顺序反了就是在把坏的
# 现场拍照存档。

mode_bin() {
  if [ -n "${UC_MODE_BIN:-}" ] && [ -x "$UC_MODE_BIN" ]; then printf '%s' "$UC_MODE_BIN"; return 0; fi
  local d=""
  if [ -n "$0" ]; then d=$(cd "$(dirname "$0")" 2>/dev/null && pwd); fi
  local c
  for c in "$d/ucmode" "$d/tools/ucmode" "$HOME/bin/ucmode" \
           "/usr/local/bin/ucmode" "/opt/homebrew/bin/ucmode"; do
    if [ -x "$c" ]; then printf '%s' "$c"; return 0; fi
  done
  command -v ucmode 2>/dev/null
}

mode_cgs_bin() {
  local d=""
  if [ -n "$0" ]; then d=$(cd "$(dirname "$0")" 2>/dev/null && pwd); fi
  local c
  for c in "$d/ucmode-cgs" "$d/tools/ucmode-cgs" "$HOME/bin/ucmode-cgs" \
           "/usr/local/bin/ucmode-cgs" "/opt/homebrew/bin/ucmode-cgs"; do
    if [ -x "$c" ]; then printf '%s' "$c"; return 0; fi
  done
  command -v ucmode-cgs 2>/dev/null
}

mode_lines() {
  [ -f "$UC_MODE" ] || return 1
  awk -F'\t' 'NF>=5 && $1 !~ /^#/ {print}' "$UC_MODE"
}

# 是否与快照一致。输出 yes / no / unknown
#
# 只 fork 一次 ucmode：用 list --tsv 一次拿到全部显示器，再跟快照对。
# 这个函数在守候循环里每轮都跑，省下的 fork 就是省下的唤醒延迟。
mode_ok() {
  local b; b=$(mode_bin) || { echo unknown; return; }
  [ -f "$UC_MODE" ] || { echo unknown; return; }
  local cur; cur=$("$b" list --tsv 2>/dev/null)
  [ -z "$cur" ] && { echo unknown; return; }
  awk -F'\t' '
    NR == FNR {
      if ($1 !~ /^#/ && NF >= 5) want[$1] = $2 "\t" $3 "\t" $4 "\t" $5
      next
    }
    {
      if (!($1 in want)) next
      seen++
      if ($2 "\t" $3 "\t" $4 "\t" $5 != want[$1]) bad = 1
    }
    END {
      if (seen == 0) { print "unknown"; exit }
      print (bad ? "no" : "yes")
    }
  ' "$UC_MODE" <(printf '%s\n' "$cur")
}

# 把掉档的模式拉回快照。拉回几台就记在 MODE_FIXED 里
mode_assert() {
  MODE_FIXED=0
  local b; b=$(mode_bin) || return 2
  local lines; lines=$(mode_lines) || return 2
  [ -z "$lines" ] && return 2
  local uuid w h hz pw rc cur
  while IFS=$'\t' read -r uuid w h hz pw; do
    [ -z "$uuid" ] && continue
    "$b" check "$uuid" "$w" "$h" "$hz" "$pw" >/dev/null 2>&1
    rc=$?
    [ "$rc" = "0" ] && continue
    [ "$rc" = "2" ] && continue
    cur=$("$b" info "$uuid" 2>/dev/null)
    if "$b" set "$uuid" "$w" "$h" "$hz" "$pw" >/dev/null 2>&1; then
      printf "  %s  模式掉档（%s）→ %sx%s@%sHz  %s✓%s\n" \
        "${uuid:0:8}" "${cur:-?}" "$w" "$h" "$hz" "$GRN" "$RST"
      MODE_FIXED=$((MODE_FIXED + 1))
    else
      printf "  %s  模式掉档（%s），拉回 %sx%s@%sHz 失败  %s✗%s\n" \
        "${uuid:0:8}" "${cur:-?}" "$w" "$h" "$hz" "$RED" "$RST"
    fi
  done <<EOF
$lines
EOF
  return 0
}

# 检查是否有配置的游戏进程在运行；命中则输出对应规则行
game_mode_active() {
  [ -f "$UC_GAME_MODE" ] || return 1
  local proc uuid w h hz scale
  while IFS=$'\t' read -r proc uuid w h hz scale; do
    case "$proc" in ''|'#'*) continue ;; esac
    [ -z "$uuid" ] && continue
    if pgrep -x "$proc" >/dev/null 2>&1; then
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$proc" "$uuid" "$w" "$h" "$hz" "${scale:-2}"
      return 0
    fi
  done < "$UC_GAME_MODE"
  return 1
}

# 切换到游戏模式分辨率（优先 ucmode-cgs 以支持系统隐藏的缩放 HiDPI 模式）
game_mode_apply() {
  local uuid="$1" w="$2" h="$3" hz="$4" scale="${5:-2}"
  local pw=$((w * scale))
  local b; b=$(mode_bin)
  if [ -n "$b" ] && "$b" check "$uuid" "$w" "$h" "$hz" "$pw" >/dev/null 2>&1; then
    return 0
  fi
  local cgs
  cgs=$(mode_cgs_bin)
  if [ -x "$cgs" ]; then
    "$cgs" set "$uuid" "$w" "$h" "$hz" "$scale" >/dev/null 2>&1 && return 0
  fi
  if [ -n "$b" ]; then
    "$b" set "$uuid" "$w" "$h" "$hz" "$pw" >/dev/null 2>&1 && return 0
  fi
  return 1
}

mode_save() {
  local b; b=$(mode_bin)
  if [ -z "$b" ]; then
    printf "%s✗%s 找不到 ucmode（应该在 ~/bin/ucmode）\n" "$RED" "$RST"
    return 1
  fi
  mkdir -p "$UC_CFG_DIR"
  local tmp; tmp=$(mktemp "${TMPDIR:-/tmp}/uc-mode.XXXXXX") || return 1
  "$b" list --tsv > "$tmp" 2>/dev/null
  if [ ! -s "$tmp" ]; then
    rm -f "$tmp"
    printf "%s✗%s 读不到显示器列表\n" "$RED" "$RST"
    return 1
  fi
  mv "$tmp" "$UC_MODE"
  printf "\n%s当前模式已记录%s\n\n" "$BOLD" "$RST"
  awk -F'\t' '{printf "  %s  %sx%s @ %sHz（像素宽 %s）\n", substr($1,1,8), $2, $3, $4, $5}' "$UC_MODE"
  printf "\n  %s以后掉档时守候会自动拉回；手动拉回用 %suc mode apply%s%s\n\n" \
    "$DIM" "$CYA" "$RST" "$DIM"
}

mode_show() {
  local b; b=$(mode_bin)
  printf "\n%s显示模式%s\n\n" "$BOLD" "$RST"
  if [ -z "$b" ]; then
    printf "  %s✗%s 找不到 ucmode\n" "$RED" "$RST"; return 1
  fi
  if [ -f "$UC_MODE" ]; then
    printf "  %s快照（%s）%s\n" "$DIM" "$UC_MODE" "$RST"
    awk -F'\t' '{printf "    %s  %sx%s @ %sHz（像素宽 %s）\n", substr($1,1,8), $2, $3, $4, $5}' "$UC_MODE"
  else
    printf "  %s还没有模式快照，执行 %suc mode save%s%s\n" "$DIM" "$CYA" "$RST" "$DIM"
  fi
  printf "\n  %s当前%s\n" "$DIM" "$RST"
  "$b" list 2>/dev/null | sed 's/^/    /'
  case "$(mode_ok)" in
    yes) printf "\n  %s✓%s 与快照一致\n" "$GRN" "$RST" ;;
    no)  printf "\n  %s!%s 与快照不一致，执行 %suc mode apply%s%s 拉回\n" \
           "$YEL" "$RST" "$CYA" "$RST" "$YEL" ;;
    *)   printf "\n  %s·%s 无法判断（没有快照或 ucmode 不可用）\n" "$DIM" "$RST" ;;
  esac
  echo
}


mode_apply() {
  local b; b=$(mode_bin)
  if [ -z "$b" ]; then printf "%s✗%s 找不到 ucmode\n" "$RED" "$RST"; return 1; fi
  if [ ! -f "$UC_MODE" ]; then
    printf "%s✗%s 还没有模式快照，先执行 %suc mode save%s\n" "$RED" "$RST" "$CYA" "$RST"
    return 1
  fi
  printf "\n%s检查显示模式…%s\n" "$CYA" "$RST"
  mode_assert
  if [ "${MODE_FIXED:-0}" -gt 0 ]; then
    printf "%s✓%s 已拉回 %s 台显示器\n\n" "$GRN" "$RST" "$MODE_FIXED"
  else
    printf "%s✓%s 全部与快照一致\n\n" "$GRN" "$RST"
  fi
}

mode_auto() {
  case "$1" in
    on)  rm -f "$UC_MODE_OFF"
         printf "%s✓%s 已开启守候时的模式守护\n" "$GRN" "$RST" ;;
    off) : > "$UC_MODE_OFF"
         printf "%s✓%s 已关闭守候时的模式守护\n" "$GRN" "$RST" ;;
    *)   if [ -f "$UC_MODE_OFF" ]; then printf "模式守护：已关闭\n"; else printf "模式守护：开启\n"; fi
         printf "用法：uc mode auto on|off\n" ;;
  esac
}

cmd_mode() {
  case "${1:-show}" in
    show|"") mode_show ;;
    save)    mode_save ;;
    apply)   mode_apply ;;
    auto)    mode_auto "${2:-}" ;;
    *)       printf "用法：uc mode [show|save|apply|auto on|off]\n" >&2; return 1 ;;
  esac
}

arrange_show() {
  local u; u=$(ucd_bin)
  if [ -z "$u" ]; then
    printf "%s✗%s 找不到 ucdisplay 组件\n" "$RED" "$RST"
    printf "  %s重新运行一次 install.sh 即可装上%s\n" "$DIM" "$RST"
    return 1
  fi

  echo
  printf "%s当前显示器排列%s\n\n" "$BOLD" "$RST"
  "$u" list | tail -n +2

  if [ ! -f "$UC_ARRANGE" ]; then
    echo
    printf "%s尚未保存快照%s\n" "$YEL" "$RST"
    printf "  %s把显示器摆成你想要的样式后，执行：%suc arrange save%s\n" "$DIM" "$CYA" "$RST$DIM"
    echo
    return 0
  fi

  echo
  local plan rc
  plan=$(arrange_plan); rc=$?
  if [ "$rc" = "2" ]; then
    printf "%s✗%s 读不到显示器数据，无法比对\n" "$RED" "$RST"
    printf "  %sucdisplay 可能失效：%s list --tsv%s\n" "$DIM" "$(ucd_bin)" "$RST"
    echo
    return 1
  fi
  if [ -z "$plan" ]; then
    printf "%s✓%s 与快照一致（快照时间 %s）\n" "$GRN" "$RST" "$(date -r "$UC_ARRANGE" '+%m-%d %H:%M')"
  else
    printf "%s⚠%s 与快照不一致（快照时间 %s）\n" "$YEL" "$RST" "$(date -r "$UC_ARRANGE" '+%m-%d %H:%M')"
    printf '%s\n' "$plan" | while IFS=$'\t' read -r uuid sx sy rest; do
      [ -z "$uuid" ] && continue
      printf "    %s  快照 (%s, %s)  当前 (%s)\n" "$uuid" "$sx" "$sy" "$rest"
    done
    printf "  %s→ 执行 %suc arrange apply%s%s 还原%s\n" "$DIM" "$CYA" "$RST" "$DIM" "$RST"
  fi

  if [ -f "$UC_NOAUTO" ]; then
    printf "  %s自动还原：已关闭%s\n" "$DIM" "$RST"
  else
    printf "  %s自动还原：开启（守候模式检测到重连后会自动贴回）%s\n" "$DIM" "$RST"
  fi

  printf "  %siPad 的逻辑位置不在显示器排列里，用 %suc ipad%s%s 看%s\n" "$DIM" "$CYA" "$RST" "$DIM" "$RST"
  echo
}


arrange_save() {
  local u; u=$(ucd_bin)
  if [ -z "$u" ]; then
    printf "%s✗%s 找不到 ucdisplay 组件，请重新运行 install.sh\n" "$RED" "$RST"
    return 1
  fi
  mkdir -p "$UC_CFG_DIR" || return 1
  if ! arrange_tsv > "$UC_ARRANGE"; then
    printf "%s✗%s 保存失败\n" "$RED" "$RST"
    return 1
  fi
  local n; n=$(wc -l < "$UC_ARRANGE" | tr -d ' ')
  printf "%s✓%s 已保存 %s 台显示器的排列 → %s\n" "$GRN" "$RST" "$n" "$UC_ARRANGE"
  printf "  %s以后排列被打乱时，执行 %suc arrange apply%s%s 即可贴回%s\n" "$DIM" "$CYA" "$RST" "$DIM" "$RST"
  printf "  %s只覆盖物理显示器。iPad 的逻辑位置改不了，见 %suc ipad%s%s%s\n" "$DIM" "$CYA" "$RST" "$DIM" "$RST"
}

arrange_apply() {
  local u; u=$(ucd_bin)
  if [ -z "$u" ]; then
    printf "%s✗%s 找不到 ucdisplay 组件，请重新运行 install.sh\n" "$RED" "$RST"
    return 1
  fi
  if [ ! -f "$UC_ARRANGE" ]; then
    printf "%s✗%s 还没有快照，先摆好位置再执行 %suc arrange save%s\n" "$RED" "$RST" "$CYA" "$RST"
    return 1
  fi

  local plan rc
  plan=$(arrange_plan); rc=$?
  if [ "$rc" = "2" ]; then
    printf "%s✗%s 读不到显示器数据，无法比对\n" "$RED" "$RST"
    printf "  %sucdisplay 可能失效：%s list --tsv%s\n" "$DIM" "$u" "$RST"
    return 1
  fi
  if [ -z "$plan" ]; then
    printf "%s✓%s 显示器排列与快照一致，无需调整\n" "$GRN" "$RST"
    return 0
  fi

  # 休眠时系统会拒绝调整排列，先把屏幕叫醒
  if [ "$(arrange_asleep)" = "yes" ]; then
    printf "%s·%s 显示器休眠中，先唤醒屏幕…\n" "$YEL" "$RST"
    caffeinate -u -t 3 >/dev/null 2>&1 &
    sleep 2
    if [ "$(arrange_asleep)" = "yes" ]; then
      printf "%s✗%s 屏幕仍未唤醒，点亮屏幕后重试\n" "$RED" "$RST"
      return 1
    fi
  fi

  printf "正在还原显示器排列…\n"
  arrange_restore
  printf "%s✓%s 已还原 %s 台\n" "$GRN" "$RST" "$ARRANGE_RESTORED"
}

# 只读诊断入口：解码通用控制配置里的边表
arrange_uc() {
  case "${1:-status}" in
    edges)   ucblob_edges ;;
    *)
      local f; f=$(ucblob_path)
      if [ -n "$f" ]; then
        printf "配置文件：%s\n" "$f"
        printf "修改时间：%s\n" "$(date -r "$f" '+%m-%d %H:%M:%S')"
      else
        printf "%s✗%s 找不到通用控制配置文件\n" "$RED" "$RST"
      fi
      printf "用法：uc arrange uc edges   解码「设备↔显示器」边表（只读）\n"
      printf "      %s这张表是连接事件历史，不是位置配置；iPad 位置看 %suc ipad%s%s\n" \
        "$DIM" "$CYA" "$RST" "$DIM" ;;
  esac
}

# 把 Configuration 里的「设备↔显示器」边表摊开成人能看的样子。
# 结构：heap 里若干 8 元列表
#   [时间戳微秒, 类型(0/1/3), 会话UUID, 设备UUID, 对端UUID, 显示器UUID, 边值, 边值]
# 边值是 16 位定点数：32767(0x7FFF) 表示「无 / 居中」，65535(0xFFFF) 表示满。
ucblob_edges() {
  local src="${1:-}"
  [ -z "$src" ] && src=$(ucblob_path)
  if [ -z "$src" ] || [ ! -f "$src" ]; then
    printf "%s✗%s 没有可解析的文件：%s\n" "$RED" "$RST" "${src:-（找不到通用控制配置）}"
    return 1
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    printf "%s·%s 需要 python3 才能解码边表\n" "$DIM" "$RST"
    return 1
  fi

  python3 - "$src" <<'PY'
import plistlib, sys, subprocess, re

path = sys.argv[1]
d = plistlib.load(open(path, 'rb'))
blob = d.get('Configuration')
if not blob:
    print('没有 Configuration 键'); sys.exit(1)
inner = plistlib.loads(blob)
heap = inner.get('heap', [])
print(f"结构版本 vers={inner.get('vers')}  节点 {len(heap)} 个")

rows = []
for node in heap:
    for item in node:
        if not isinstance(item, list) or len(item) != 8:
            continue
        ts, kind, sess, dev, peer, disp, e1, e2 = item
        if not isinstance(ts, int) or not isinstance(sess, str):
            continue
        rows.append((ts, kind, sess, dev, peer, disp, e1, e2))

if not rows:
    print('没找到边表条目'); sys.exit(0)

# 时间戳是「开机以来的单调时钟」，单位纳秒（可用最新一条和文件 mtime 交叉验证）
try:
    bt = subprocess.check_output(['sysctl', '-n', 'kern.boottime']).decode()
    boot = int(re.search(r'sec = (\d+)', bt).group(1))
except Exception:
    boot = None

def fmt_edge(v):
    if v == 32767: return '无'
    if v == 65535: return '满'
    return f'{v/65535*100:.0f}%'

def fmt_ts(us):
    s = us / 1e9
    if boot is None:
        return f'+{s:.0f}s'
    return f'开机后 {int(s)//60:02d}:{int(s)%60:02d}'

# 按「对端+显示器」分组，每组取最新 3 条
groups = {}
for r in rows:
    groups.setdefault((r[4], r[5]), []).append(r)

newest = max(r[0] for r in rows)
print()
for (peer, disp), items in sorted(groups.items(), key=lambda kv: -max(x[0] for x in kv[1])):
    items.sort(key=lambda x: -x[0])
    flag = '  ← 最新' if items[0][0] == newest else ''
    print(f"对端 {peer[:8]}  →  显示器 {disp[:8]}{flag}")
    for ts, kind, sess, dev, _p, _d, e1, e2 in items[:3]:
        print(f"    {fmt_ts(ts)}  type={kind}  设备{dev[:8]}  边={fmt_edge(e1)} / {fmt_edge(e2)}")

print()
print('提示：边值 0% / 100% 是贴着那条边的比例，32767(无) 表示该方向不接。')
PY
}

arrange_auto() {
  mkdir -p "$UC_CFG_DIR" 2>/dev/null
  case "$1" in
    on)
      rm -f "$UC_NOAUTO"
      printf "%s✓%s 已开启自动还原\n" "$GRN" "$RST" ;;
    off)
      : > "$UC_NOAUTO"
      printf "%s✓%s 已关闭自动还原（uc arrange apply 仍可手动还原）\n" "$GRN" "$RST" ;;
    *)
      if [ -f "$UC_NOAUTO" ]; then printf "自动还原：已关闭\n"; else printf "自动还原：开启\n"; fi
      printf "用法：uc arrange auto on|off\n" ;;
  esac
}

cmd_arrange() {
  local sub="${1:-show}" a
  # --with-uc 在 1.3.3 删了。老文档、老脚本、肌肉记忆都可能还带着它，
  # 不能静默忽略——那会让人以为「还原了 iPad 位置」，其实什么都没做。
  for a in "$@"; do
    if [ "$a" = "--with-uc" ]; then
      printf "%s·%s --with-uc 已移除：写回通用控制配置不会改变 iPad 位置，\n" "$YEL" "$RST"
      printf "  而且写回要重启通用控制，反而会把它重置回 (0,0)。\n"
      printf "  %s用 %suc ipad%s%s 看当前位置，在系统设置 → 显示器 → 排列里手动拖%s\n" \
        "$DIM" "$CYA" "$RST" "$DIM" "$RST"
      break
    fi
  done
  case "$sub" in
    show|"")  arrange_show ;;
    save)     arrange_save ;;
    apply)    arrange_apply ;;
    auto)     arrange_auto "${2:-}" ;;
    uc)       arrange_uc "${2:-status}" ;;
    *)
      printf "未知子命令：%s\n" "$1" >&2
      printf "用法：uc arrange [show|save|apply|auto on|off|uc edges]\n" >&2
      return 1 ;;
  esac
}

# ─────────────────────────── 修复 ───────────────────────────

# 重置通用控制，成功时输出新 pid（严格校验新 PID != 旧 PID，避免假成功）
reset_uc() {
  local pid new i
  pid=$(uc_pid)
  [ -n "$pid" ] && kill -9 "$pid" 2>/dev/null
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    sleep 0.3
    new=$(uc_pid)
    if [ -n "$new" ] && [ "$new" != "$pid" ]; then
      echo "$new"
      return 0
    fi
  done
  # 系统没自动拉起就手动启动
  open "$UC_APP" 2>/dev/null
  for i in 1 2 3 4 5 6; do
    sleep 0.3
    new=$(uc_pid)
    if [ -n "$new" ] && [ "$new" != "$pid" ]; then
      echo "$new"
      return 0
    fi
  done
  return 1
}

rapport_pid() {
  pgrep -x rapportd 2>/dev/null | head -1
}

# 深度重置：先重置 rapportd（刷新 BLE/Bonjour 设备表），再重置 UniversalControl
reset_rapportd() {
  local pid new i
  pid=$(rapport_pid)
  [ -n "$pid" ] && kill -TERM "$pid" 2>/dev/null
  for i in 1 2 3 4 5 6 7 8 9 10; do
    sleep 0.3
    new=$(rapport_pid)
    if [ -n "$new" ] && [ "$new" != "$pid" ]; then
      echo "$new"
      return 0
    fi
  done
  [ -n "$pid" ] && kill -9 "$pid" 2>/dev/null
  for i in 1 2 3 4 5 6; do
    sleep 0.3
    new=$(rapport_pid)
    if [ -n "$new" ] && [ "$new" != "$pid" ]; then
      echo "$new"
      return 0
    fi
  done
  return 1
}

cmd_fix() {
  local deep=0
  case "${1:-}" in
    --deep|-d|deep) deep=1 ;;
  esac

  echo
  if [ "$deep" = "1" ]; then
    local rold rnew
    rold=$(rapport_pid)
    printf "深度重置：刷新 rapportd (%s)…" "${rold:-未运行}"
    rnew=$(reset_rapportd)
    if [ -n "$rnew" ]; then
      printf " %s✓%s 新 pid %s%s%s\n" "$GRN" "$RST" "$CYA" "$rnew" "$RST"
      sleep 1.2
    else
      printf " %s⚠%s 未能确认新 pid，继续重置通用控制\n" "$YEL" "$RST"
    fi
  fi

  local old; old=$(uc_pid)
  if [ -n "$old" ]; then
    printf "结束旧进程 %s…" "$old"
  else
    printf "通用控制未运行，正在启动…"
  fi

  local new; new=$(reset_uc)
  if [ -n "$new" ]; then
    printf " %s✓%s 新 pid %s%s%s\n" "$GRN" "$RST" "$CYA" "$new" "$RST"
  else
    printf " %s✗%s 失败\n" "$RED" "$RST"
    printf "  请手动执行：open \"%s\"\n" "$UC_APP"
    return 1
  fi

  if [ "$(awdl_state)" != "up" ]; then
    printf "  %s!%s awdl0 未就绪，建议关闭再打开 Wi-Fi\n" "$YEL" "$RST"
  fi

  local vpns; vpns=$(vpn_active)
  if [ -n "$vpns" ]; then
    printf "  %s!%s 注意：VPN「%s」正在运行，可能会再次断开\n" "$YEL" "$RST" "$vpns"
  fi

  if [ "$deep" = "0" ]; then
    local lh act_fail
    lh=$(uc_link_health 5)
    act_fail=$(echo "$lh" | cut -d'|' -f2)
    if [ "${act_fail:-0}" -gt 0 ] 2>/dev/null; then
      printf "  %s!%s 近期存在 -6727 握手失败，若仍连不上请执行 %suc fix --deep%s\n" "$YEL" "$RST" "$CYA" "$RST"
    fi
  fi

  printf "\n下一步：把鼠标推到屏幕边缘，或从「显示器」菜单里选「链接键盘和鼠标」。\n\n"
}

# ─────────────────────────── 守候 ───────────────────────────

cmd_watch() {
  local interval="${1:-15}"
  case "$interval" in ''|*[!0-9]*) interval=15 ;; esac
  [ "$interval" -lt 5 ] && interval=5

  local last_vpn="" last_aw=""
  local last; last=$(date +%s)
  local last_sig="" last_asleep=""
  local last_drift="" drift_since=0 last_cool=0
  local last_game=""
  local ucd_bad=0   # ucdisplay 读不到数据时置 1，只在状态翻转时记一次日志
  # 唤醒后先静默一段：显示链路要时间重训练，这段窗口里做什么都是错的
  local wake_until=0 wake_pending=0 wake_restore=0
  # 显示配置变动的 debounce
  local sig_pending="" sig_since=0 sig_from=""
  # 激进保活状态机：
  #   - 每轮用 lsof 极低开销检查 UniversalControl 的 ESTABLISHED TCP 流数（4=已连，0=已断）
  #   - 每 10 秒抽检近 20 秒日志，一旦 iPad 主动踢人（Disconnected）立刻捕获，不等 60s idle timeout
  #   - 断连后秒级自愈：先轻重置（~1s 恢复 bottom@0.51），失败升级深度重置（rapportd + UC）
  #   - 连续失败说明 iPad 可能锁屏/拿走，自动退避到 25s / 60s；一旦检测到 iPad BLE 唤醒立刻清退避
  local last_ka_log=0 ka_down_ticks=0 ka_fail_streak=0 last_ka_heal=0 ka_logged_up=0

  # 让 launchd 停止服务时能立刻退出，而不是等 sleep 跑完
  trap 'exit 0' TERM INT

  printf "%s通用控制守候已启动%s（每 %s 秒检查，⌃C 退出）\n" "$BOLD" "$RST" "$interval"
  printf "%s会在休眠唤醒后、以及环境异常时自动处理%s\n\n" "$DIM" "$RST"

  if [ -f "$UC_ARRANGE" ]; then
    if [ -f "$UC_NOAUTO" ]; then
      printf "%s显示器排列快照已加载，但自动还原已关闭%s\n\n" "$DIM" "$RST"
    else
      printf "%s显示器排列快照已加载，重连后会检查并贴回%s\n\n" "$DIM" "$RST"
    fi
  fi

  while true; do
    local now; now=$(date +%s)
    local gap=$((now - last))
    local ts; ts=$(date '+%H:%M:%S')

    # 休眠/唤醒检测：循环间隔远超预期，说明机器睡过。
    # 不立刻 reset —— 唤醒后头 30 秒显示链路还在重训练，这时候 kill 进程
    # 或提交显示配置事务，抓到的一定是降级状态。
    if [ "$gap" -gt $((interval * 3 + 10)) ]; then
      wake_until=$((now + 30))
      wake_pending=1
      printf "[%s] 检测到休眠唤醒（间隔 %s 秒），等 30 秒让显示链路稳定\n" "$ts" "$gap"
    fi
    if [ "$wake_pending" = "1" ] && [ "$now" -ge "$wake_until" ]; then
      printf "[%s] 稳定窗口已过，重置通用控制…" "$ts"
      local new; new=$(reset_uc)
      if [ -n "$new" ]; then printf " %s✓%s pid %s\n" "$GRN" "$RST" "$new"
      else printf " %s✗%s 失败\n" "$RED" "$RST"; fi
      wake_pending=0
      wake_restore=1   # 唤醒后排列基本一定乱，补一次对齐
    fi
    last=$now

    # 休眠状态只问一次，排列和模式两处共用
    local asleep="no"
    if [ -f "$UC_ARRANGE" ] || [ -f "$UC_MODE" ] || [ -f "$UC_GAME_MODE" ]; then
      asleep=$(arrange_asleep)
    fi

    # 游戏模式自动切档：检测到游戏启动时切低分辨率，运行期间暂停模式/排列守护，退出后立即拉回
    if [ -f "$UC_GAME_MODE" ] && [ ! -f "$UC_MODE_OFF" ] && [ "$wake_pending" != "1" ] && [ "$asleep" = "no" ]; then
      local cur_game; cur_game=$(game_mode_active)
      if [ -n "$cur_game" ]; then
        if [ "$cur_game" != "$last_game" ]; then
          local g_proc g_uuid g_w g_h g_hz g_scale g_tag
          IFS=$'\t' read -r g_proc g_uuid g_w g_h g_hz g_scale <<EOF
$cur_game
EOF
          g_tag="1x"; [ "${g_scale:-2}" != "1" ] && g_tag="HiDPI"
          printf "[%s] %s🎮%s 检测到游戏「%s」，切换 %s → %sx%s@%sHz %s…\n" \
            "$ts" "$CYA" "$RST" "$g_proc" "${g_uuid:0:8}" "$g_w" "$g_h" "$g_hz" "$g_tag"
          if game_mode_apply "$g_uuid" "$g_w" "$g_h" "$g_hz" "$g_scale"; then
            printf "[%s] %s✓%s 已切换至游戏分辨率（模式守护已暂停）\n" "$ts" "$GRN" "$RST"
          else
            printf "[%s] %s✗%s 游戏分辨率切换失败（模式守护仍暂停让路）\n" "$ts" "$RED" "$RST"
          fi
          last_game="$cur_game"
          last_drift=""; drift_since=0
        fi
      elif [ -n "$last_game" ]; then
        printf "[%s] %s🎮%s 游戏已退出，恢复常规显示模式…\n" "$ts" "$CYA" "$RST"
        last_game=""
        last_drift=""; drift_since=0
        if [ -f "$UC_MODE" ]; then
          mode_assert
          if [ "${MODE_FIXED:-0}" -gt 0 ]; then
            printf "[%s] %s✓%s 已恢复 %s 台显示器模式\n" "$ts" "$GRN" "$RST" "$MODE_FIXED"
          fi
        fi
      fi
    fi

    # 显示器排列：休眠时不碰；屏幕唤醒、显示组合变化、或偏移稳定超过 60 秒时贴回
    if [ -f "$UC_ARRANGE" ] && [ ! -f "$UC_NOAUTO" ] && [ -z "$last_game" ]; then
      local sig; sig=$(arrange_tsv 2>/dev/null | cut -f1 | paste -sd ',' -)
      local why=""

      if [ "$wake_restore" = "1" ]; then
        why="唤醒后对齐"
        wake_restore=0
      fi
      if [ "$last_asleep" = "yes" ] && [ "$asleep" = "no" ] && [ -z "$why" ]; then
        why="屏幕唤醒"
      fi

      # 显示配置变动要等它稳定 5 秒再动手：显示器刚上线那一刻链路和模式
      # 都还没协商完，此刻提交事务等于把降级状态拍照存档。
      if [ -n "$last_sig" ] && [ -n "$sig" ] && [ "$sig" != "$last_sig" ]; then
        sig_pending="$sig"; sig_since=$now; sig_from="$last_sig"
      elif [ -n "$sig_pending" ] && [ "$sig" != "$sig_pending" ]; then
        sig_pending=""
      fi
      if [ -n "$sig_pending" ] && [ $((now - sig_since)) -ge 5 ]; then
        why="显示配置变动（$sig_from → $sig_pending）"
        sig_pending=""
      fi

      # 偏移稳定 60 秒才动手：手动拖动的过程中坐标一直在变，不会误触
      if [ "$asleep" = "no" ]; then
        local dr drc
        dr=$(arrange_plan 2>/dev/null); drc=$?
        if [ "$drc" = "2" ]; then
          # 读不到显示器数据。不能当成「没有偏移」，否则 ucdisplay 挂了
          # 之后自动还原会静默失效，而日志里一片正常。
          dr=""
          if [ "$ucd_bad" = "0" ]; then
            printf "[%s] %s⚠%s 读不到显示器数据，自动还原暂停（ucdisplay 失效？）\n" "$ts" "$YEL" "$RST"
            ucd_bad=1
          fi
        else
          if [ "$ucd_bad" = "1" ]; then
            printf "[%s] %s✓%s 显示器数据恢复\n" "$ts" "$GRN" "$RST"
            ucd_bad=0
          fi
          dr=$(printf '%s\n' "$dr" | cut -f1,4 | paste -sd ';' -)
        fi
        if [ -n "$dr" ]; then
          if [ "$dr" != "$last_drift" ]; then last_drift="$dr"; drift_since=$now; fi
          if [ $((now - drift_since)) -ge 60 ] && [ -z "$why" ]; then
            why="排列偏离快照超过 60 秒"
          fi
        else
          last_drift=""; drift_since=$now
        fi
      fi

      if [ "$asleep" = "no" ] && [ -n "$why" ] && [ "$wake_pending" != "1" ]; then
        # 「偏移」这一路加冷却，避免还原后又立刻被还原导致来回跳
        local go=1
        if [ "$why" = "排列偏离快照超过 60 秒" ] && [ $((now - last_cool)) -lt 600 ]; then
          go=0
        fi
        if [ "$go" = "1" ]; then
          # 先看模式，再看排列。顺序反了就是把降级模式一起提交上去。
          if [ -f "$UC_MODE" ] && [ ! -f "$UC_MODE_OFF" ]; then
            mode_assert
            if [ "${MODE_FIXED:-0}" -gt 0 ]; then
              printf "[%s] %s✓%s 模式已拉回 %s 台，再对齐排列\n" "$ts" "$GRN" "$RST" "$MODE_FIXED"
              sleep 1
            fi
          fi
          local cur_arr; cur_arr=$(arrange_plan)
          if [ -n "$cur_arr" ]; then
            printf "[%s] %s%s%s，显示器排列被打乱，正在贴回快照…\n" "$ts" "$CYA" "$why" "$RST"
            arrange_restore
            if [ "${ARRANGE_RESTORED:-0}" -gt 0 ]; then
              printf "[%s] %s✓%s 已还原 %s 台显示器位置\n" "$ts" "$GRN" "$RST" "$ARRANGE_RESTORED"
              last_cool=$now
            else
              printf "[%s] %s✗%s 还原失败，可手动执行 %suc arrange apply%s\n" "$ts" "$RED" "$RST" "$CYA" "$RST"
            fi
            last_drift=""; drift_since=$now
          fi
        fi
      fi

      if [ -n "$sig" ]; then last_sig="$sig"; fi
      last_asleep="$asleep"
    fi

    # 模式守护与排列解耦：排列没乱、但模式掉档了，也要拉回来。
    # 每轮都查（mode_ok 只 fork 一次），掉档后一轮之内就能发现。
    if [ -f "$UC_MODE" ] && [ ! -f "$UC_MODE_OFF" ] && [ "$wake_pending" != "1" ] && [ -z "$last_game" ]; then
      if [ "$asleep" = "no" ] && [ "$(mode_ok)" = "no" ]; then
        printf "[%s] %s⚠%s 显示模式掉档，正在拉回…\n" "$ts" "$YEL" "$RST"
        mode_assert
        if [ "${MODE_FIXED:-0}" -gt 0 ]; then
          printf "[%s] %s✓%s 已拉回 %s 台显示器模式\n" "$ts" "$GRN" "$RST" "$MODE_FIXED"
        fi
      fi
    fi

    # 激进保活（游戏模式期间也照常运行，只对排列/模式让路）：
    if [ ! -f "$UC_NOKEEPALIVE" ] && [ "$wake_pending" != "1" ] && [ "$asleep" = "no" ]; then
      local ka_estab; ka_estab=$(uc_estab_count)
      local ka_ev="none"
      if [ "$ka_estab" -lt 4 ] 2>/dev/null || [ $((now - last_ka_log)) -ge 10 ]; then
        last_ka_log=$now
        local ka_win=20
        if [ "$last_ka_heal" -gt 0 ]; then
          local since_heal=$((now - last_ka_heal))
          [ "$since_heal" -lt "$ka_win" ] && ka_win=$since_heal
        fi
        if [ "$ka_win" -ge 1 ]; then
          ka_ev=$(uc_recent_event "$ka_win")
        fi
      fi

      # iPad 刚亮屏/恢复广播时立刻清掉退避冷却，第一时间抢连
      if [ "$ka_ev" = "ble_found" ] && [ "$ka_fail_streak" -ge 3 ]; then
        ka_fail_streak=0
        last_ka_heal=0
      fi

      local ka_need=""
      if [ "$ka_ev" = "dropped" ]; then
        ka_need="iPad 主动断链"
      elif [ "$ka_ev" = "failed" ]; then
        ka_need="握手失败(-6727)"
      elif [ "${ka_estab:-0}" -lt 4 ] 2>/dev/null; then
        ka_down_ticks=$((ka_down_ticks + 1))
        if [ "$ka_down_ticks" -ge 2 ]; then
          ka_need="TCP 活跃流归零(${ka_estab}/4)"
        fi
      else
        ka_down_ticks=0
        if [ "$ka_fail_streak" -gt 0 ] || [ "$ka_logged_up" = "0" ]; then
          [ "$ka_fail_streak" -gt 0 ] && printf "[%s] %s✓%s 通用控制链路已恢复在线（%s 条流）\n" "$ts" "$GRN" "$RST" "$ka_estab"
          ka_fail_streak=0
          ka_logged_up=1
        fi
      fi

      if [ -n "$ka_need" ]; then
        local ka_cd=12
        if [ "$ka_fail_streak" -eq 1 ]; then ka_cd=15
        elif [ "$ka_fail_streak" -ge 2 ] && [ "$ka_fail_streak" -le 3 ]; then ka_cd=25
        elif [ "$ka_fail_streak" -ge 4 ]; then ka_cd=60
        fi

        if [ $((now - last_ka_heal)) -ge "$ka_cd" ]; then
          local use_deep=0
          if [ "$ka_ev" = "failed" ] || [ $((ka_fail_streak % 2)) -eq 1 ]; then
            use_deep=1
          fi

          if [ "$use_deep" = "1" ]; then
            printf "[%s] %s↻%s [%s] 触发激进深度自愈（rapportd + UC，第 %s 次）…" \
              "$ts" "$CYA" "$RST" "$ka_need" $((ka_fail_streak + 1))
            local rnew unew
            rnew=$(reset_rapportd)
            sleep 1.0
            unew=$(reset_uc)
          else
            printf "[%s] %s↻%s [%s] 触发激进快速重连（第 %s 次）…" \
              "$ts" "$CYA" "$RST" "$ka_need" $((ka_fail_streak + 1))
            local unew
            unew=$(reset_uc)
          fi

          sleep 2.5
          local post_estab; post_estab=$(uc_estab_count)
          if [ -n "$unew" ] && [ "${post_estab:-0}" -ge 4 ] 2>/dev/null; then
            printf " %s✓%s 已重连 (pid %s · %s 条流)\n" "$GRN" "$RST" "$unew" "$post_estab"
            ka_fail_streak=0
            ka_down_ticks=0
            ka_logged_up=1
          else
            ka_fail_streak=$((ka_fail_streak + 1))
            ka_down_ticks=0
            printf " %s⚠%s pid=%s · 流=%s/4（iPad 可能息屏，%ss 后再试）\n" \
              "$YEL" "$RST" "${unew:-失败}" "${post_estab:-0}" \
              "$( [ "$ka_fail_streak" -eq 1 ] && echo 15 || { [ "$ka_fail_streak" -le 3 ] && echo 25 || echo 60; } )"
          fi
          last_ka_heal=$(date +%s)
          last_ka_log=$last_ka_heal
        fi
      fi
    fi

    # awdl0 状态变化
    local aw; aw=$(awdl_state)
    if [ "$aw" != "up" ] && [ "$last_aw" != "bad" ]; then
      printf "[%s] %s⚠%s awdl0 异常（%s）—— 通用控制会失效，关掉再打开 Wi-Fi\n" "$ts" "$YEL" "$RST" "$aw"
      last_aw="bad"
    elif [ "$aw" = "up" ] && [ "$last_aw" = "bad" ]; then
      printf "[%s] %s✓%s awdl0 已恢复\n" "$ts" "$GRN" "$RST"
      last_aw="ok"
    fi

    # VPN 变化
    local vpns; vpns=$(vpn_active)
    if [ -n "$vpns" ] && [ "$vpns" != "$last_vpn" ]; then
      printf "[%s] %s⚠%s 检测到 VPN「%s」，通用控制可能中断\n" "$ts" "$YEL" "$RST" "$vpns"
    elif [ -z "$vpns" ] && [ -n "$last_vpn" ]; then
      printf "[%s] %s✓%s VPN 已断开\n" "$ts" "$GRN" "$RST"
    fi
    last_vpn="$vpns"

    # 后台 sleep + wait，使上面的 trap 能立即生效
    sleep "$interval" &
    wait $! 2>/dev/null
  done
}

# ─────────────────────────── 日志 ───────────────────────────

cmd_log() {
  local mins="${1:-60}"
  case "$mins" in ''|*[!0-9]*) mins=60 ;; esac
  echo
  printf "%s最近 %s 分钟通用控制相关日志%s\n\n" "$BOLD" "$mins" "$RST"
  /usr/bin/log show --last "${mins}m" --predicate 'process == "UniversalControl"' --style compact 2>/dev/null | tail -40
  echo
}


# ─────────────────── 鼠标手感（iPad 侧） ───────────────────
#
# 通用控制下，鼠标在 iPad 上的手感**不由 Mac 决定**。
# Mac 只负责把指针/滚动事件转发过去，怎么解释这些事件是 iPadOS 的事。
#
# 苹果把鼠标设置散在三个地方，这是公认的痛点：
#   通用 → 触控板与鼠标          只有 3 项
#   无障碍 → 指针控制            滚动速度 / 跟踪速度 / 指针加速度 / 指针动画
#   无障碍 → 触控 → 辅助触控     指针设备 → 追踪灵敏度 / 自定义按钮
#
# 其中「滚动速度」默认只有滑条的 1/3，是最容易被漏掉、又最影响手感的一项。
# iPadOS 26 起「辅助功能」改名叫「无障碍」，路径按新名字写。

cmd_mouse() {
  echo
  printf "%s鼠标与滚动%s\n\n" "$BOLD" "$RST"

  # 自然滚动：键不存在时系统默认开启
  local nat
  nat=$(/usr/bin/defaults read -g com.apple.swipescrolldirection 2>/dev/null)
  if [ -z "$nat" ]; then
    printf "  %s自然滚动（Mac）：开启%s（默认）\n" "$GRN" "$RST"
  elif [ "$nat" = "1" ]; then
    printf "  %s自然滚动（Mac）：开启%s\n" "$GRN" "$RST"
  else
    printf "  %s自然滚动（Mac）：关闭%s\n" "$YEL" "$RST"
  fi

  local ms; ms=$(/usr/bin/defaults read -g com.apple.mouse.scaling 2>/dev/null)
  local ts; ts=$(/usr/bin/defaults read -g com.apple.trackpad.scaling 2>/dev/null)
  printf "  %s指针速度（Mac）：鼠标 %s · 触控板 %s%s\n" \
    "$DIM" "${ms:-默认}" "${ts:-默认}" "$RST"

  local ws; ws=$(/usr/bin/defaults read -g com.apple.scrollwheel.scaling 2>/dev/null)
  [ -n "$ws" ] && printf "  %s滚轮加速（Mac）：%s%s\n" "$DIM" "$ws" "$RST"

  echo
  printf "%s通用控制下，iPad 上的手感由 iPad 自己的设置决定%s\n" "$BOLD" "$RST"
  printf "  %sMac 这边怎么调都不影响 iPad，只影响 Mac 本地%s\n" "$DIM" "$RST"
  printf "  %s苹果把鼠标设置散在三个地方，按这个顺序调：%s\n\n" "$DIM" "$RST"

  printf "  %s①%s 设置 → 通用 → 触控板与鼠标\n" "$CYA" "$RST"
  printf "      %s自然滚动%s  和上面 Mac 的值保持一致，不一致就会反向\n" "$BOLD" "$RST"
  printf "      %s实测：Mac 开着自然滚动时，iPad 关掉才是同一个方向%s\n\n" "$DIM" "$RST"

  printf "  %s②%s 设置 → 无障碍（旧版叫「辅助功能」）→ 指针控制\n" "$CYA" "$RST"
  printf "      %s滚动速度%s    最容易被漏掉的一项。默认只有滑条的 1/3，\n" "$BOLD" "$RST"
  printf "                  %s拉到最右，滚一格才真的走得动%s\n" "$DIM" "$RST"
  printf "      %s跟踪速度%s    拉到最快\n" "$BOLD" "$RST"
  printf "      %s指针加速度%s  关掉。开着时滚轮会被叠一层非线性放大，一顿一顿\n" "$BOLD" "$RST"
  printf "      %s指针动画%s    关掉。光标就不会被 App 图标「吸」进去找不着\n\n" "$BOLD" "$RST"

  printf "  %s③%s 设置 → 无障碍 → 触控 → 辅助触控 → 指针设备\n" "$CYA" "$RST"
  printf "      %s追踪灵敏度%s  ② 调完还嫌慢的话，这里能再快一档\n" "$BOLD" "$RST"
  printf "      %s设备 → 点开你的鼠标 → 自定义按钮%s\n" "$BOLD" "$RST"
  printf "                  %s可以绑截屏、通知中心、控制中心、快捷指令%s\n\n" "$DIM" "$RST"

  printf "  %s④%s 还是不顺就换触控板\n" "$CYA" "$RST"
  printf "      %s滚轮是离散步进，iPadOS 不做插值；触控板走手势，原生处理%s\n" "$DIM" "$RST"
  echo
  printf "  %sApp Store 上没有能改这件事的软件——iPadOS 不开放系统级输入拦截，%s\n" "$DIM" "$RST"
  printf "  %s第三方 App 只能处理自己窗口里的输入，改不了全系统的鼠标行为。%s\n" "$DIM" "$RST"
  echo
}


# ─────────────────────── 守候服务 ───────────────────────

UC_PLIST="$HOME/Library/LaunchAgents/local.uc.watch.plist"
UC_WATCH_LOG="$HOME/Library/Logs/uc-watch.log"
UC_LABEL="local.uc.watch"

# 找到自己的绝对路径，launchd 里不能靠 PATH
uc_self() {
  local p="$0"
  case "$p" in
    /*) printf '%s' "$p" ;;
    *)  printf '%s/%s' "$(cd "$(dirname "$p")" && pwd)" "$(basename "$p")" ;;
  esac
}

cmd_keepalive() {
  mkdir -p "$UC_CFG_DIR" 2>/dev/null
  case "${1:-status}" in
    on)
      rm -f "$UC_NOKEEPALIVE"
      printf "%s✓%s 激进保活已开启（检测到断链/0流后 5~10 秒内自动拉回）\n" "$GRN" "$RST" ;;
    off)
      : > "$UC_NOKEEPALIVE"
      printf "%s✓%s 激进保活已暂停（排列/模式守护仍继续运行）\n" "$YEL" "$RST" ;;
    *)
      local estab; estab=$(uc_estab_count)
      if [ -f "$UC_NOKEEPALIVE" ]; then
        printf "激进保活：%s已暂停%s（当前活跃流：%s/4）\n" "$YEL" "$RST" "${estab:-0}"
      else
        printf "激进保活：%s开启%s（当前活跃流：%s/4）\n" "$GRN" "$RST" "${estab:-0}"
      fi
      printf "用法：uc keepalive on|off\n" ;;
  esac
}

cmd_agent() {
  case "${1:-status}" in
    on|install)
      local watch_sec="${2:-5}"
      case "$watch_sec" in ''|*[!0-9]*) watch_sec=5 ;; esac
      [ "$watch_sec" -lt 5 ] && watch_sec=5
      mkdir -p "$(dirname "$UC_PLIST")" "$(dirname "$UC_WATCH_LOG")"
      local self; self=$(uc_self)
      cat > "$UC_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$UC_LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$self</string>
        <string>watch</string>
        <string>$watch_sec</string>
    </array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>StandardOutPath</key><string>$UC_WATCH_LOG</string>
    <key>StandardErrorPath</key><string>$UC_WATCH_LOG</string>
</dict>
</plist>
EOF
      launchctl bootout "gui/$(id -u)/$UC_LABEL" 2>/dev/null
      sleep 0.5
      touch "$UC_WATCH_LOG"
      if launchctl bootstrap "gui/$(id -u)" "$UC_PLIST" 2>/dev/null; then
        printf "%s✓%s 守候服务已启动（每 %s 秒 · 日志：%s）\n" "$GRN" "$RST" "$watch_sec" "$UC_WATCH_LOG"
      else
        printf "%s·%s 已写入 %s，下次登录自动加载\n" "$YEL" "$RST" "$UC_PLIST"
        printf "  %s想马上生效：launchctl bootstrap gui/\$(id -u) \"%s\"%s\n" "$DIM" "$UC_PLIST" "$RST"
      fi
      ;;
    off|uninstall)
      launchctl bootout "gui/$(id -u)/$UC_LABEL" 2>/dev/null
      rm -f "$UC_PLIST"
      printf "%s✓%s 守候服务已移除\n" "$GRN" "$RST"
      ;;
    *)
      if [ -f "$UC_PLIST" ]; then
        printf "守候服务：已安装（%s）\n" "$UC_PLIST"
        if launchctl print "gui/$(id -u)/$UC_LABEL" >/dev/null 2>&1; then
          printf "  运行状态：%s运行中%s\n" "$GRN" "$RST"
          if [ -f "$UC_WATCH_LOG" ]; then
            printf "  日志：%s（%s）\n" "$UC_WATCH_LOG" "$(date -r "$UC_WATCH_LOG" '+%m-%d %H:%M')"
          else
            printf "  %s⚠%s 日志文件缺失（进程可能仍向已删除的旧文件写入），执行 %suc agent on%s 重建\n" \
              "$YEL" "$RST" "$CYA" "$RST"
          fi
        else
          printf "  运行状态：%s未运行%s\n" "$YEL" "$RST"
        fi
      else
        printf "守候服务：未安装\n"
        printf "  %s→ %suc agent on%s%s 装上，开机自动守候%s\n" "$DIM" "$CYA" "$RST" "$DIM" "$RST"
      fi
      printf "用法：uc agent on [秒]|off\n" ;;
  esac
}

# ─────────────────────────── 入口 ───────────────────────────

usage() {
  cat <<EOF

  ${BOLD}uc${RST} — 通用控制体检与自愈  v$VERSION

  ${BOLD}用法${RST}
    uc                      体检报告（含 5GHz/AWDL 信道、蓝牙丢包、近 30m 断链）
    uc rf [分]              射频与链路压测快照（调路由器/USB 前后对比）
    uc fix [--deep]         重置通用控制（--deep 同时刷新 rapportd 设备表）
    uc watch [秒]           守候模式（默认 5s 激进秒级自愈 + 排列/模式/游戏守护）
    uc keepalive on|off     开关激进保活（默认开启）
    uc agent on [秒]|off    开机自动守候的 launchd 服务（默认 5 秒）
    uc mouse                鼠标在 iPad 上的手感排查（滚轮反向 / 不顺）
    uc ipad                 iPad 的逻辑位置现在在哪（只读）
    uc arrange save         把当前显示器排列存成快照
    uc arrange apply        把排列贴回快照
    uc arrange              查看排列与快照的差异
    uc arrange auto off     关闭守候时的自动还原
    uc arrange uc edges     解码通用控制配置里的边表（只读）
    uc mode                 查看显示模式与快照的差异
    uc mode save            把当前显示模式存成快照
    uc mode apply           把显示模式贴回快照
    uc log [分]             查看最近日志（默认 60 分钟）

  ${BOLD}关于排列${RST}
    重连、唤醒、插拔显示器之后，macOS 常把副屏「重新居中」甚至丢到主屏外面。
    快照存在 ~/.config/uc/arrange.tsv，还原时按会话级提交，不落盘。

  ${BOLD}关于模式${RST}
    快照存在 ~/.config/uc/mode.tsv。排列还原走的是 CGCompleteDisplayConfiguration
    ——一次整份显示配置事务提交，会把各屏当下的模式一起捕获。所以在提交排列
    之前，守候会先确认模式没掉档，掉了先拉回。唤醒后也会先等 30 秒再动手，
    避开 4K@160Hz 链路重训练的窗口。

  ${BOLD}关于 iPad 的位置${RST}
    通用控制下的 iPad 不是显示器，没有 displayID，命令行改不了它的位置，
    也不该去写通用控制的配置文件——实测那里面只有连接历史，没有位置，
    写回还会重启进程把位置重置掉。用 uc ipad 看现状，然后在
    系统设置 → 显示器 → 排列里手动拖。

  ${BOLD}说明${RST}
    只使用系统真实机制，不模拟点击任何界面，不受 macOS 版本更新影响。
    结束 UniversalControl 进程后系统会自动拉起新进程，不会破坏功能。

EOF
}

case "${1:-check}" in
  check|"")  cmd_check ;;
  rf)        cmd_rf "$2" ;;
  fix|reset) cmd_fix "$2" ;;
  watch)     cmd_watch "$2" ;;
  keepalive) cmd_keepalive "$2" ;;
  mouse)     cmd_mouse ;;
  ipad)      ipad_position ;;
  agent)     shift; cmd_agent "$@" ;;
  arrange)   shift; cmd_arrange "$@" ;;
  mode)      shift; cmd_mode "$@" ;;
  log)       cmd_log "$2" ;;
  -h|--help|help) usage ;;
  -v|--version) echo "uc $VERSION" ;;
  *) printf "未知命令：%s\n" "$1" >&2; usage; exit 1 ;;
esac
