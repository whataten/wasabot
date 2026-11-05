#include "ds18b20_sensor.h"
#include "../protocol.h"

static void romToHex(const DeviceAddress a, char* out) {
  for (int i = 0; i < 8; i++) sprintf(out + i * 2, "%02X", a[i]);
}

DS18B20Sensor::DS18B20Sensor(uint8_t pin, const DsProbe* probes, size_t probeCount, uint32_t intervalMs)
    : Sensor("ds18b20", intervalMs), wire_(pin), bus_(&wire_), probes_(probes), probeCount_(probeCount) {}

bool DS18B20Sensor::begin() {
  bus_.begin();
  bus_.setResolution(12);           // 0.0625℃. begin() 이후에 해야 적용됨
  found_ = 0;

  int n = bus_.getDeviceCount();
  Serial.printf("found %d DS18B20 device(s)\n", n);

  for (int i = 0; i < n && found_ < MAX_PROBES; i++) {
    if (!bus_.getAddress(addr_[found_], i)) continue;

    char rom[17];
    romToHex(addr_[found_], rom);
    snprintf(sensorId_[found_], sizeof(sensorId_[0]), "ds18b20-%s", rom);

    metric_[found_] = "temp";       // 표에 없으면 기본값
    for (size_t p = 0; p < probeCount_; p++)
      if (strcmp(probes_[p].rom, rom) == 0) metric_[found_] = probes_[p].metric;

    Serial.printf("  [%d] ROM=%s metric=%s\n", found_, rom, metric_[found_]);
    found_++;
  }

  if (found_ == 0) {
    emitError(id(), "not_found", "no device on 1-wire bus");
    return false;
  }
  return true;
}

bool DS18B20Sensor::read() {
  bus_.requestTemperatures();       // 12bit 변환 최대 750ms (그동안 다른 센서는 대기)
  for (int i = 0; i < found_; i++) {
    emitReading(sensorId_[i], metric_[i], bus_.getTempC(addr_[i]), 4);
  }
  return true;
}
