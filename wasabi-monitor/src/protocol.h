// 시리얼 프로토콜 v1 출력 함수 (형식은 server/README.md 참고)
//   R,<sensor_id>,<metric>,<value>   측정값
//   E,<sensor_id>,<kind>,<message>   센서 오류
//   B,<fw_version>                   부팅
// 이 접두어가 없는 줄은 수집기가 무시하므로, 디버그 출력은 Serial.printf 로 자유롭게 사용.
#pragma once
#include <Arduino.h>
#include <stdarg.h>

inline void emitBoot(const char* fwVersion) {
  Serial.printf("B,%s\n", fwVersion);
}

inline void emitReading(const char* sensorId, const char* metric, float value, uint8_t decimals = 2) {
  Serial.printf("R,%s,%s,%.*f\n", sensorId, metric, decimals, value);
}

// kind: not_found, read_fail 등. message 는 printf 형식
inline void emitError(const char* sensorId, const char* kind, const char* fmt, ...) {
  char msg[160];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(msg, sizeof(msg), fmt, ap);
  va_end(ap);
  Serial.printf("E,%s,%s,%s\n", sensorId, kind, msg);
}
