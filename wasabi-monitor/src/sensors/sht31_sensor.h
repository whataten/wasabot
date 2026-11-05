// SHT31-D 온습도 센서 (I2C)
//
// I2C 주소: ADR 핀 미연결(보드 풀다운) = 0x44, ADR 을 3V3 에 연결 = 0x45
//           → 같은 버스에 최대 2개까지 붙일 수 있음 (각각 다른 sensor_id 로 등록)
// 내장 히터는 끔 (켜 두면 온도가 실제보다 높게 나옴)
#pragma once
#include <Wire.h>
#include <Adafruit_SHT31.h>
#include "../sensor.h"

class SHT31Sensor : public Sensor {
public:
  SHT31Sensor(const char* sensorId, TwoWire& bus, uint8_t address,
              const char* tempMetric, const char* humidityMetric, uint32_t intervalMs);

protected:
  bool begin() override;
  bool read() override;

private:
  Adafruit_SHT31 sht_;
  uint8_t address_;
  const char* tempMetric_;
  const char* humidityMetric_;
};
