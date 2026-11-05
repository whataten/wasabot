// 와사비 스마트팜 계측 펌웨어 — 시리얼 프로토콜 v1 (server/README.md 참고)
//   R,<sensor_id>,<metric>,<value>   측정값
//   E,<sensor_id>,<kind>,<message>   센서 오류
//   B,<fw_version>                   부팅
// 위 접두어가 없는 줄은 수집기가 무시하므로 디버그 출력으로 자유롭게 사용.

#include <Arduino.h>
#include <OneWire.h>
#include <DallasTemperature.h>

#define FW_VERSION      "0.2.0"
#define ONE_WIRE_PIN    4
#define SAMPLE_INTERVAL 5000   // ms
#define MAX_DS18B20     4

OneWire oneWire(ONE_WIRE_PIN);
DallasTemperature sensors(&oneWire);

// ROM ID → metric. 표에 없는 센서는 "temp" 로 보냄 (ROM 확인 후 여기에 추가)
struct RomMetric { const char* rom; const char* metric; };
const RomMetric ROM_MAP[] = {
  {"28E6E7A676250B8E", "water_temperature"},
  // {"28xxxxxxxxxxxxxx", "ambient_temp"},   // 센서 2 (ROM 미확인)
};

DeviceAddress addrs[MAX_DS18B20];
char ids[MAX_DS18B20][32];          // "ds18b20-<ROM>"
const char* metrics[MAX_DS18B20];
int nSensors = 0;

void romToHex(const DeviceAddress a, char* out) {
  for (int i = 0; i < 8; i++) sprintf(out + i * 2, "%02X", a[i]);
}

void scanSensors() {
  sensors.begin();
  sensors.setResolution(12);     // 0.0625℃, begin() 이후에 해야 적용됨
  nSensors = 0;
  int found = sensors.getDeviceCount();
  Serial.printf("found %d DS18B20 device(s)\n", found);

  for (int i = 0; i < found && nSensors < MAX_DS18B20; i++) {
    if (!sensors.getAddress(addrs[nSensors], i)) continue;
    char rom[17];
    romToHex(addrs[nSensors], rom);
    snprintf(ids[nSensors], sizeof(ids[0]), "ds18b20-%s", rom);
    metrics[nSensors] = "temp";
    for (const auto& m : ROM_MAP)
      if (strcmp(m.rom, rom) == 0) metrics[nSensors] = m.metric;
    Serial.printf("  [%d] ROM=%s metric=%s\n", nSensors, rom, metrics[nSensors]);
    nSensors++;
  }
  if (nSensors == 0) Serial.println("E,ds18b20,not_found,no device on 1-wire bus");
}

void setup() {
  Serial.begin(115200);
  delay(500);
  Serial.println();
  Serial.println("B," FW_VERSION);
  scanSensors();
}

void loop() {
  static uint32_t last = 0;
  if (millis() - last < SAMPLE_INTERVAL) { delay(10); return; }
  last = millis();

  if (nSensors == 0) {        // 센서가 없으면 매 주기 재탐색
    scanSensors();
    return;
  }

  sensors.requestTemperatures();   // 12bit 변환 최대 750ms
  for (int i = 0; i < nSensors; i++) {
    // -127(미연결)·85(변환 전) 도 그대로 보냄 → 수집기가 오류 이벤트로 처리
    float t = sensors.getTempC(addrs[i]);
    Serial.printf("R,%s,%s,%.4f\n", ids[i], metrics[i], t);
  }
}
