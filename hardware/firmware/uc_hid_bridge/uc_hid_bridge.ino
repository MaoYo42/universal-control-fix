// uc_hid_bridge.ino — ESP32-S3 有线 USB-HID 键鼠桥接固件（面向 Mac -> iPad）
//
// 编译设置（Arduino IDE 2.x / esp32 core >= 3.0）：
//   Board:            ESP32S3 Dev Module
//   USB Mode:         USB-OTG (TinyUSB)
//   USB CDC On Boot:  Disabled  (让 HardwareSerial Serial 走板载 UART 口接 Mac)
//
// 接线：
//   ESP32-S3 [UART/COM 口] <---> Mac mini (921600 bps 串口协议)
//   ESP32-S3 [USB-OTG 口]  <---> iPad (通过迷你 PD 透传 Hub，原装识别为有线键鼠)

#if !ARDUINO_USB_MODE
#error "请在 Arduino IDE 中设置 Tools -> USB Mode -> USB-OTG (TinyUSB)"
#endif

#include "USB.h"
#include "USBHIDMouse.h"
#include "USBHIDKeyboard.h"
#include "USBHIDConsumerControl.h"

static constexpr uint32_t UART_BAUD       = 921600;
static constexpr uint8_t  SYNC0           = 0xAA;
static constexpr uint8_t  SYNC1           = 0x55;
static constexpr size_t   FRAME_LEN       = 10;
static constexpr uint32_t WATCHDOG_MS     = 500;

static constexpr uint8_t  MSG_MOUSE       = 0x01;
static constexpr uint8_t  MSG_KEYBOARD    = 0x02;
static constexpr uint8_t  MSG_CONSUMER    = 0x03;
static constexpr uint8_t  MSG_RELEASE_ALL = 0x04;
static constexpr uint8_t  MSG_PING        = 0x05;
static constexpr uint8_t  MSG_PONG        = 0x85;

USBHIDMouse           Mouse;
USBHIDKeyboard        Keyboard;
USBHIDConsumerControl Consumer;

static uint8_t  rxBuf[FRAME_LEN];
static size_t   rxPos = 0;
static uint32_t lastFrameMs = 0;
static bool     anyInputHeld = false;
static uint8_t  lastMouseButtons = 0;

static uint8_t calcXor(const uint8_t *data, size_t len) {
  uint8_t x = 0;
  for (size_t i = 0; i < len; i++) x ^= data[i];
  return x;
}

static void releaseAllInputs() {
  if (!anyInputHeld && lastMouseButtons == 0) return;

  KeyReport emptyKey = {};
  Keyboard.sendReport(&emptyKey);

  if (lastMouseButtons != 0) {
    Mouse.release(MOUSE_ALL);
    lastMouseButtons = 0;
  }
  Consumer.release();
  anyInputHeld = false;
}

static void syncMouseButtons(uint8_t mask) {
  uint8_t diff = mask ^ lastMouseButtons;
  if (!diff) return;

  if (diff & 0x01) { if (mask & 0x01) Mouse.press(MOUSE_LEFT);     else Mouse.release(MOUSE_LEFT); }
  if (diff & 0x02) { if (mask & 0x02) Mouse.press(MOUSE_RIGHT);    else Mouse.release(MOUSE_RIGHT); }
  if (diff & 0x04) { if (mask & 0x04) Mouse.press(MOUSE_MIDDLE);   else Mouse.release(MOUSE_MIDDLE); }
  if (diff & 0x08) { if (mask & 0x08) Mouse.press(MOUSE_BACKWARD); else Mouse.release(MOUSE_BACKWARD); }
  if (diff & 0x10) { if (mask & 0x10) Mouse.press(MOUSE_FORWARD);  else Mouse.release(MOUSE_FORWARD); }

  lastMouseButtons = mask;
  if (mask != 0) anyInputHeld = true;
}

static void sendPong(uint8_t seq) {
  uint8_t tx[FRAME_LEN] = { SYNC0, SYNC1, MSG_PONG, seq, 0x01, 0, 0, 0, 0, 0 };
  tx[9] = calcXor(&tx[2], 7);
  Serial.write(tx, FRAME_LEN);
}

static void handleFrame(const uint8_t *f) {
  uint8_t type = f[2];
  const uint8_t *p = &f[3];
  lastFrameMs = millis();

  switch (type) {
    case MSG_MOUSE: {
      uint8_t buttons = p[0];
      int8_t  dx      = static_cast<int8_t>(p[1]);
      int8_t  dy      = static_cast<int8_t>(p[2]);
      int8_t  wheel   = static_cast<int8_t>(p[3]);
      int8_t  hwheel  = static_cast<int8_t>(p[4]);

      syncMouseButtons(buttons);
      if (dx != 0 || dy != 0 || wheel != 0 || hwheel != 0) {
        Mouse.move(dx, dy, wheel, hwheel);
      }
      break;
    }

    case MSG_KEYBOARD: {
      KeyReport report = {};
      report.modifiers = p[0];
      report.keys[0]   = p[1];
      report.keys[1]   = p[2];
      report.keys[2]   = p[3];
      report.keys[3]   = p[4];
      report.keys[4]   = p[5];
      report.keys[5]   = 0;
      Keyboard.sendReport(&report);

      bool held = (p[0] != 0) || (p[1] != 0) || (p[2] != 0) || (p[3] != 0) || (p[4] != 0) || (p[5] != 0);
      anyInputHeld = held || (lastMouseButtons != 0);
      break;
    }

    case MSG_CONSUMER: {
      uint16_t usage = static_cast<uint16_t>(p[0]) | (static_cast<uint16_t>(p[1]) << 8);
      if (usage != 0) {
        Consumer.press(usage);
        anyInputHeld = true;
      } else {
        Consumer.release();
      }
      break;
    }

    case MSG_RELEASE_ALL: {
      releaseAllInputs();
      break;
    }

    case MSG_PING: {
      sendPong(p[0]);
      break;
    }

    default:
      break;
  }
}

void setup() {
  Serial.setRxBufferSize(1024);
  Serial.begin(UART_BAUD);

  Mouse.begin();
  Keyboard.begin();
  Consumer.begin();
  USB.productName("UC-Bridge HID");
  USB.manufacturerName("uc-control");
  USB.begin();

  lastFrameMs = millis();
}

void loop() {
  while (Serial.available() > 0) {
    uint8_t b = static_cast<uint8_t>(Serial.read());

    if (rxPos == 0) {
      if (b == SYNC0) rxBuf[rxPos++] = b;
    } else if (rxPos == 1) {
      if (b == SYNC1) {
        rxBuf[rxPos++] = b;
      } else {
        rxPos = (b == SYNC0) ? 1 : 0;
        if (rxPos == 1) rxBuf[0] = SYNC0;
      }
    } else {
      rxBuf[rxPos++] = b;
      if (rxPos == FRAME_LEN) {
        uint8_t expected = calcXor(&rxBuf[2], 7);
        if (rxBuf[9] == expected) {
          handleFrame(rxBuf);
        }
        rxPos = 0;
      }
    }
  }

  // 防粘键看门狗：主机断开或崩溃超过 500ms 自动释放所有输入
  if (anyInputHeld && (millis() - lastFrameMs > WATCHDOG_MS)) {
    releaseAllInputs();
  }
}
