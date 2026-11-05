// DS18B20 방수 온도 프로브 (1-Wire)
//
// 한 핀에 여러 개가 붙고, 검색 순서가 ROM ID 에 따라 정해지므로
// "어느 프로브가 무엇을 재는지" 를 ROM ID → metric 표(DsProbe 배열)로 지정한다.
// 표에 없는 프로브는 metric "temp" 로 보낸다 (부팅 시 디버그 줄에 ROM 이 찍히니 확인 후 표에 추가).
//
// sensor_id 는 "ds18b20-<ROM>" (프로브마다 다름). 버스 전체 오류는 "ds18b20".
// -127(미연결)·85(변환 전) 도 그대로 보냄 → 수집기가 걸러서 오류 이벤트로 기록.
#pragma once
#include <OneWire.h>
#include <DallasTemperature.h>
#include "../sensor.h"

struct DsProbe {
  const char* rom;      // 16자리 HEX, 예: "28E6E7A676250B8E"
  const char* metric;   // 예: "water_temperature"
};

class DS18B20Sensor : public Sensor {
public:
  static constexpr int MAX_PROBES = 8;

  DS18B20Sensor(uint8_t pin, const DsProbe* probes, size_t probeCount, uint32_t intervalMs);

protected:
  bool begin() override;
  bool read() override;

private:
  OneWire wire_;
  DallasTemperature bus_;
  const DsProbe* probes_;
  size_t probeCount_;

  // begin() 에서 찾은 프로브
  int found_ = 0;
  DeviceAddress addr_[MAX_PROBES];
  char sensorId_[MAX_PROBES][32];   // "ds18b20-<ROM>"
  const char* metric_[MAX_PROBES];
};
