# ESP32-S3 硬件键鼠桥接方案（`uc-bridge`）

当你的桌面已经满足以下特征时，纯软件给苹果通用控制“续命”就到了物理天花板：
- iPad 固定摆放在显示器下方（不需要频繁移动）
- 桌面存在 USB 3.x 硬盘盒 + 多个 2.4GHz 接收器 + 蓝牙耳机（BLE 广播天然易被挤占）
- 使用第三方滚轮鼠标（iPadOS 无法通过软件修复离散滚轮手感）

本目录提供一套**完全绕开 Apple 通用控制 / BLE / AWDL / Rapport** 的硬件级桥接原型：Mac 通过 `CGEventTap` 捕获键鼠事件，经串口以 `921600 bps` 发给 **ESP32-S3**，再由 ESP32-S3 通过**原生有线 USB-HID**（零无线干扰、1–2ms 延迟）直接输入给 iPad。

---

## 一、推荐 BOM 选型（总成本约 ¥55～85）

| 器件 | 推荐型号 | 参考价 | 选型要点 |
|---|---|---|---|
| **主控板** | **ESP32-S3-DevKitC-1**（N8R2 或 N16R8，**双 Type-C 口**） | ¥22～28 | 必须选带**两个 Type-C 口**的版本：一个标注 `UART/COM`（板载 CH343/CP2102）接 Mac；另一个标注 `USB`（原生 USB-OTG）接 iPad。不要买单口 ESP32-C3（无原生 USB-HID 只能走 BLE）。 |
| **iPad 端充电透传** | 迷你 Type-C PD 透传拓展坞（如绿联/倍思 2 合 1 或 4 合 1，带 PD 充电口 + USB 数据口） | ¥30～50 | 让 iPad 原来插着的充电线继续供电，同时把 ESP32-S3 的 `USB` 口接进来，iPadOS 无需任何 App 即原生识别为有线键鼠。 |
| **短数据线 × 2** | 0.3m～0.5m Type-C 数据线（支持 USB 2.0 数据即可） | ¥8～15 | 一根接 Mac ↔ ESP32 `UART` 口，一根接 ESP32 `USB` 口 ↔ iPad 拓展坞。 |

> 如果你暂时不想给 iPad 加拓展坞，也可以只买板子用 `BLE-HID` 无线模式（把板子贴在 iPad 支架背面 5cm 处避开 Mac mini 的 USB 3.x 噪声）；但有线 `USB-HID` 是零丢包、零延迟、零断连的终极形态。

---

## 二、桌面接线拓扑

```text
[Mac mini]
   │  (USB-C 数据线 → ESP32 的 UART/COM 口，921600bps)
   ▼
[ESP32-S3 双 Type-C]
   │  (USB-C 数据线 ← ESP32 的原生 USB-OTG 口)
   ▼
[迷你 PD 透传拓展坞] ◄── 原有 iPad 充电线（PD 供电）
   │
   ▼
[iPad（固定在主屏正下方）]
```

**优势对比通用控制：**
1. **0 断连**：不依赖蓝牙、不依赖 AWDL、不依赖 iCloud / Rapport / Shadowrocket 分流。
2. **边缘永不漂移**：由 Mac 端 `uc-bridge` 直接把穿越区锁定在**主屏底边中间 60%**（正好对应你主屏正下方的 iPad），绝不再重置回 `(0, 0)`。
3. **硬件级修复滚轮手感**：支持 `--scroll-mult 3` 滚轮倍增与 `--invert-scroll` 方向翻转，在发给 iPad 前完成事件重构。
4. **通用剪贴板保留**：Apple 通用剪贴板走独立 Handoff 服务，关掉通用控制后依然可以 Mac ↔ iPad 复制粘贴。

---

## 三、串口二进制协议（v1，定长 10 字节）

波特率：`921600` · `8N1` · 无流控。

| Byte 0 | Byte 1 | Byte 2 | Byte 3..8 | Byte 9 |
|---|---|---|---|---|
| `0xAA` | `0x55` | `type` | `payload[6]` | `xor(Byte 2..8)` |

| `type` | 含义 | `payload[6]` 定义 |
|---|---|---|
| `0x01` | 鼠标相对移动与滚轮 | `[buttons, dx_i8, dy_i8, wheel_i8, hwheel_i8, 0]` |
| `0x02` | 键盘 6KRO HID 报告 | `[modifiers, k0, k1, k2, k3, k4]`（标准 USB HID Usage ID） |
| `0x03` | 媒体/系统键 | `[cc_lo, cc_hi, 0, 0, 0, 0]`（如 Home / 切应用 / 音量） |
| `0x04` | 全部释放（切回 Mac / 紧急复位） | 全 0 |
| `0x05` | 心跳 PING | `[seq, 0, 0, 0, 0, 0]`（ESP32 回发 `type=0x85` PONG） |

**防粘键硬件看门狗**：若 ESP32 超过 `500ms` 未收到 Mac 端任何帧或心跳，自动释放全部按下中的按键与鼠标键，确保 iPad 不会卡死在某个长按键上。

---

## 四、烧录与运行

### 1. 烧录 ESP32-S3 固件

固件位置：[uc_hid_bridge.ino](firmware/uc_hid_bridge/uc_hid_bridge.ino)

使用 Arduino IDE 2.x（安装 `esp32` 板卡包 ≥ 3.0.0）或 `arduino-cli`：
- 开发板：**ESP32S3 Dev Module**
- **USB Mode**：选择 **`USB-OTG (TinyUSB)`**（非常关键！）
- **USB CDC On Boot**：选择 **`Disabled`**（让 `Serial` 走板载 UART/CH343 口与 Mac 通信，原生 USB 口专供 HID 给 iPad）
- 把 Mac 接到板子标注 **`UART` / `COM`** 的 Type-C 口，选择对应端口烧录即可。

### 2. 编译与运行 Mac 端守护进程

```sh
cd /Volumes/SKhynix512/Projects/uc-control/hardware/mac
swiftc -O -o uc-bridge uc-bridge.swift \
  -framework CoreGraphics -framework ApplicationServices -framework AppKit

# 无硬件先做干跑自测（验证边缘穿越与快捷键捕获）
./uc-bridge --dry-run

# 接上 ESP32-S3 后运行（自动识别串口，滚轮 3 倍速，方向按需加 --invert-scroll）
./uc-bridge --scroll-mult 3 --invert-scroll
```

- **切到 iPad**：鼠标推到**主屏底边**，或按 **`⌃⌥I`**
- **切回 Mac**：按 **`⌃⌥I`**，或连按 **3 次 `Esc`**（紧急脱出）
- 首次运行需在「系统设置 → 隐私与安全性 → 辅助功能」勾选你的终端（或后续集成后的 `UCMenu.app`）。
