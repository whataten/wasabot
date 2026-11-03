#include <Arduino.h>
#include <OneWire.h>
#include <DallasTemperature.h>

#define ONE_WIRE_PIN 4

OneWire oneWire(ONE_WIRE_PIN);
DallasTemperature sensors(&oneWire);

void printAddress(DeviceAddress addr) {
  for (uint8_t i = 0; i < 8; i++) {
    if (addr[i] < 16) Serial.print("0");
    Serial.print(addr[i], HEX);
  }
}

void setup() {
  Serial.begin(115200);
  delay(1000);
  sensors.begin();

  int n = sensors.getDeviceCount();
  Serial.printf("found %d DS18B20 device(s)\n", n);

  DeviceAddress addr;
  for (int i = 0; i < n; i++) {
    if (sensors.getAddress(addr, i)) {
      Serial.printf("  [%d] ROM = ", i);
      printAddress(addr);
      Serial.println();
    }
  }
}

void loop() {
  sensors.requestTemperatures();
  int n = sensors.getDeviceCount();
  for (int i = 0; i < n; i++) {
    Serial.printf("  [%d] %.2f C\n", i, sensors.getTempCByIndex(i));
  }
  Serial.println();
  delay(2000);
}