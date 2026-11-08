#include "scd30_sensor.h"
#include "../protocol.h"

SCD30Sensor::SCD30Sensor(const char* sensorId, TwoWire& bus,
                         const char* co2Metric, const char* tempMetric, const char* humidityMetric,
                         uint32_t intervalMs, float tempOffsetC)
    : Sensor(sensorId, intervalMs), bus_(bus),
      co2Metric_(co2Metric), tempMetric_(tempMetric), humidityMetric_(humidityMetric),
      tempOffsetC_(tempOffsetC) {
  // 센서 자체 측정 주기 = poll 주기의 절반 (SCD30 허용 범위 2~1800초)
  // 같게 두면 타이밍이 조금만 어긋나도 새 값을 놓쳐 간격이 두 배로 벌어짐
  uint32_t sec = intervalMs / 2000;
  measureSec_ = sec < 2 ? 2 : (sec > 1800 ? 1800 : sec);
}

bool SCD30Sensor::begin() {
  // autoCalibrate=false, measBegin=true (연속 측정 시작)
  if (!scd_.begin(bus_, false, true)) {
    emitError(id(), "not_found", "no response at 0x61");
    return false;
  }
  scd_.setMeasurementInterval(measureSec_);
  scd_.setAutoSelfCalibration(false);
  // 센서가 측정 온도에서 이 값을 빼서 보고함 (양수만 허용, 습도도 함께 보정됨)
  if (tempOffsetC_ > 0.0f) scd_.setTemperatureOffset(tempOffsetC_);
  notReady_ = 0;
  Serial.printf("SCD30 '%s' found, interval %us, ASC off, temp offset %.2fC\n",
                id(), measureSec_, scd_.getTemperatureOffset());
  return true;
}

bool SCD30Sensor::read() {
  if (!scd_.dataAvailable()) {
    // 전원 직후나 주기가 살짝 어긋날 때는 정상적으로 없을 수 있음
    if (++notReady_ >= MAX_NOT_READY) {
      emitError(id(), "read_fail", "no new data for %u polls", notReady_);
      return false;                 // 다음 주기에 begin() 부터 다시
    }
    return true;
  }
  notReady_ = 0;

  if (!scd_.readMeasurement()) {
    emitError(id(), "read_fail", "I2C or CRC error");
    return false;
  }
  // readMeasurement() 한 번으로 세 값이 함께 갱신됨. 아래 get* 은 그 값을 돌려줌
  uint16_t co2 = scd_.getCO2();
  if (co2 == 0) return true;        // 측정 시작 직후 0 이 나오는 경우가 있어 버림

  if (co2Metric_)      emitReading(id(), co2Metric_, co2, 0);
  if (tempMetric_)     emitReading(id(), tempMetric_, scd_.getTemperature());
  if (humidityMetric_) emitReading(id(), humidityMetric_, scd_.getHumidity());
  return true;
}
