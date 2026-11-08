// 와사비 스마트팜 계측 펌웨어
//
// 파일 구성
//   main.cpp                 ← 핀맵 · 센서 목록 (평소에는 이 파일 위쪽만 수정)
//   protocol.h               시리얼 출력 형식 (R/E/B 줄)
//   sensor.h                 센서 공통 틀 (주기 · 재탐색 · 실패 복구)
//   sensors/<센서>_sensor.*  센서별 드라이버
//
// 새 센서 추가 방법
//   1) sensors/ 에 드라이버 작성: Sensor 를 상속해 begin() / read() 구현
//      (sensors/sht31_sensor.* 가 가장 단순한 예)
//   2) 필요하면 platformio.ini 의 lib_deps 에 라이브러리 추가
//   3) 아래 [핀맵] 에 핀/주소, [센서 목록] 에 객체 한 줄 + SENSORS[] 에 등록
//   4) metric 이름은 Grafana 와 맞출 것: 온도는 *_temperature, 그 외 humidity, co2 …
//      (대시보드 현재값 칸은 metric 이름으로 찾음: server/grafana/provisioning/dashboards/wasabot.json)

#include <Arduino.h>
#include <Wire.h>
#include "protocol.h"
#include "sensor.h"
#include "sensors/ds18b20_sensor.h"
#include "sensors/sht31_sensor.h"
#include "sensors/scd30_sensor.h"

#define FW_VERSION "0.5.0"

// =============================================================================
// [핀맵]
// =============================================================================
constexpr uint8_t PIN_ONE_WIRE = 4;        // DS18B20 (터미널블록 모듈에 4.7k 풀업 내장)

constexpr uint8_t I2C0_SDA = 21;           // Wire  : SHT31-D
constexpr uint8_t I2C0_SCL = 22;
constexpr uint8_t I2C1_SDA = 18;           // Wire1 : SCD30 전용
constexpr uint8_t I2C1_SCL = 19;           //   클록 스트레칭이 길어 다른 센서와 같은 버스에 두면 안 됨

constexpr uint32_t SAMPLE_MS = 5000;       // 기본 측정 주기

// =============================================================================
// [센서 목록]  sensor_id · metric 이름은 그대로 DB 에 저장됨
// =============================================================================

// DS18B20: 여러 개가 GPIO4 한 핀을 공유 → ROM ID 로 어떤 프로브인지 지정
//   표에 없는 프로브는 metric "temp" 로 보냄. 부팅 로그의 ROM 을 보고 여기에 추가
const DsProbe DS18B20_PROBES[] = {
  {"28E6E7A676250B8E", "water_temperature"},
  // {"28xxxxxxxxxxxxxx", "ambient_temperature"},   // 2번 프로브 (ROM 미확인)
};
DS18B20Sensor ds18b20(PIN_ONE_WIRE, DS18B20_PROBES,
                      sizeof(DS18B20_PROBES) / sizeof(DS18B20_PROBES[0]), SAMPLE_MS);

// SHT31-D: I2C-0, 주소 0x44 (ADR 미연결)
SHT31Sensor sht31("sht31", Wire, 0x44, "air_temperature", "humidity", SAMPLE_MS);

// SCD30: I2C-1(전용), 주소 0x61 고정. CO2 만 보냄 (온습도는 SHT31 사용)
SCD30Sensor scd30("scd30", Wire1, "co2", SAMPLE_MS);

// 여기 등록된 순서대로 측정
Sensor* SENSORS[] = {
  &ds18b20,
  &sht31,
  &scd30,
};

// =============================================================================

void setup() {
  Serial.begin(115200);
  delay(500);
  Serial.println();
  emitBoot(FW_VERSION);

  Wire.begin(I2C0_SDA, I2C0_SCL);
  Wire.setTimeOut(50);                     // ms. 센서가 없을 때 오래 막히지 않게
  // SCD30 전용 버스: 클록 스트레칭(최대 150ms)을 기다릴 수 있게 타임아웃을 넉넉히,
  // 클록은 SCD30 권장(최대 100kHz)보다 낮게
  Wire1.begin(I2C1_SDA, I2C1_SCL, 50000);
  Wire1.setTimeOut(200);
}

void loop() {
  uint32_t now = millis();
  for (Sensor* s : SENSORS) s->poll(now);  // 각 센서가 자기 주기에만 실제로 측정
  delay(10);
}
