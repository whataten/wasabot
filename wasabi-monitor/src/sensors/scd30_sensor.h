// SCD30 CO2 센서 (I2C, 주소 0x61 고정)
//
// - 클록 스트레칭이 최대 150ms 라 다른 센서와 같은 버스에 두면 안 됨 → 전용 버스(Wire1)
//   버스 타임아웃·클록은 main.cpp 의 setup() 에서 설정
// - 센서가 스스로 주기 측정(최소 2초)을 하고, 우리는 poll 때 "새 값이 있으면" 읽어 감
//   → 새 값이 아직 없으면 오류가 아님. 일정 횟수 연속으로 없을 때만 오류로 보고 재초기화
// - CO2 만 보냄. SCD30 의 온도·습도는 자체 발열 영향이 있어 SHT31 쪽을 씀
// - 자동 보정(ASC)은 끔: ASC 는 매일 1시간 이상 바깥 공기(약 400ppm)에 노출된다고 가정하는데,
//   밀폐된 재배 박스에서는 기준이 틀어질 수 있음
#pragma once
#include <Wire.h>
#include <SparkFun_SCD30_Arduino_Library.h>
#include "../sensor.h"

class SCD30Sensor : public Sensor {
public:
  SCD30Sensor(const char* sensorId, TwoWire& bus, const char* co2Metric, uint32_t intervalMs);

protected:
  bool begin() override;
  bool read() override;

private:
  static constexpr uint8_t MAX_NOT_READY = 6;   // poll 6번(기본 30초) 연속 새 값 없으면 오류

  SCD30 scd_;
  TwoWire& bus_;
  const char* co2Metric_;
  uint16_t measureSec_;
  uint8_t notReady_ = 0;
};
