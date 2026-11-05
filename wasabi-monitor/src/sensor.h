// 모든 센서 드라이버의 공통 틀.
//
// 각 센서는 begin() 과 read() 두 개만 구현하면 되고,
// "언제 읽을지 / 없으면 다시 찾기 / 실패하면 다시 초기화" 는 여기 poll() 이 공통으로 처리한다.
//
//   begin() : 장치를 찾고 초기화. 성공하면 true. 실패하면 emitError 로 알리고 false
//             → false 면 다음 주기에 다시 begin() (나중에 꽂아도 자동 인식)
//   read()  : 측정해서 emitReading 으로 출력. 실패하면 emitError 후 false
//             → false 면 다음 주기에 begin() 부터 다시 (배선 흔들림 등 복구)
#pragma once
#include <Arduino.h>

class Sensor {
public:
  Sensor(const char* id, uint32_t intervalMs) : id_(id), intervalMs_(intervalMs) {}
  virtual ~Sensor() = default;

  const char* id() const { return id_; }

  // loop() 에서 매번 호출. 자기 주기가 됐을 때만 실제로 동작
  void poll(uint32_t nowMs) {
    if (started_ && nowMs - lastMs_ < intervalMs_) return;
    started_ = true;
    lastMs_ = nowMs;

    if (!ready_) {
      ready_ = begin();
      if (!ready_) return;
    }
    ready_ = read();
  }

protected:
  virtual bool begin() = 0;
  virtual bool read() = 0;

private:
  const char* id_;
  uint32_t intervalMs_;
  uint32_t lastMs_ = 0;
  bool started_ = false;
  bool ready_ = false;
};
