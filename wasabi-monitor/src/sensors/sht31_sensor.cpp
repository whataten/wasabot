#include "sht31_sensor.h"
#include "../protocol.h"

SHT31Sensor::SHT31Sensor(const char* sensorId, TwoWire& bus, uint8_t address,
                         const char* tempMetric, const char* humidityMetric, uint32_t intervalMs)
    : Sensor(sensorId, intervalMs), sht_(&bus), address_(address),
      tempMetric_(tempMetric), humidityMetric_(humidityMetric) {}

bool SHT31Sensor::begin() {
  if (!sht_.begin(address_)) {
    emitError(id(), "not_found", "no response at 0x%02X", address_);
    return false;
  }
  sht_.heater(false);
  Serial.printf("SHT31 '%s' found at 0x%02X\n", id(), address_);
  return true;
}

bool SHT31Sensor::read() {
  float t, h;
  if (!sht_.readBoth(&t, &h) || isnan(t) || isnan(h)) {
    emitError(id(), "read_fail", "CRC or I2C error");
    return false;                   // 다음 주기에 begin() 부터 다시
  }
  emitReading(id(), tempMetric_, t);
  emitReading(id(), humidityMetric_, h);
  return true;
}
