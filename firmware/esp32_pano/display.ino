// ======================================================
// OLED SSD1306 (128x64, I2C)
// ======================================================

#include <Wire.h>
#include <Adafruit_GFX.h>
#include <Adafruit_SSD1306.h>

#define SCREEN_WIDTH 128
#define SCREEN_HEIGHT 64
#define OLED_RESET -1

Adafruit_SSD1306 display(SCREEN_WIDTH, SCREEN_HEIGHT, &Wire, OLED_RESET);

void setupDisplay() {
  Wire.begin(oledSda, oledScl);
  Wire.setClock(400000);
  if (!display.begin(SSD1306_SWITCHCAPVCC, 0x3C)) {
    return;
  }
  display.clearDisplay();
  display.setTextColor(WHITE);
  display.setTextSize(1);
  display.setCursor(30, 8);
  display.print("OpenPano Rig");
  display.setCursor(44, 24);
  display.print("v2.0");
  display.display();
}

void updateDisplay(int tAngle, bool bMoving, bool clientConnected) {
  display.clearDisplay();
  display.setTextSize(1);
  display.setTextColor(WHITE);
  display.setCursor(0, 0);
  display.print(clientConnected ? "WiFi: connected" : "WiFi: waiting");
  display.setCursor(0, 16);
  display.print("T: ");
  display.print(tAngle);
  display.print(" deg");
  display.setCursor(0, 28);
  display.print("B: ");
  display.print(bMoving ? "moving" : "stop");
  display.display();
}
