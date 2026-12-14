#include <Wire.h>
#include "Apron.h"
constexpr uint32_t SAMPLE_MS=20;
SensorRecovery::Sensor sensors[]={SensorRecovery::Sensor(0x68),SensorRecovery::Sensor(0x69)};
uint16_t sequence[2]={};
uint32_t nextSample=0;
bool busReady=false;
uint32_t nextBusRetry=0;
uint8_t recoveryIndex=0;
bool writeRegister(uint8_t address, uint8_t reg, uint8_t value) {
  Wire.beginTransmission(address);
  Wire.write(reg);
  Wire.write(value);
  return Wire.endTransmission() == 0;
}

bool readRegisters(uint8_t address, uint8_t reg, uint8_t *data, size_t count) {
  Wire.beginTransmission(address);
  Wire.write(reg);
  if (Wire.endTransmission(false) != 0) return false;
  if (Wire.requestFrom(address, count, true) != count) {
    while (Wire.available()) Wire.read();
    return false;
  }
  for (size_t i = 0; i < count; ++i) data[i] = Wire.read();
  return true;
}

int16_t signedWord(const uint8_t *data) {
  return static_cast<int16_t>((uint16_t(data[0]) << 8) | data[1]);
}

struct SensorBus {
  uint32_t now() const { return millis(); }
  bool write(uint8_t address, uint8_t reg, uint8_t value) {
    return writeRegister(address,reg,value);
  }
  bool read(uint8_t address, uint8_t reg, uint8_t *data, size_t count) {
    return readRegisters(address,reg,data,count);
  }
} sensorBus;

void startBus() {
  busReady=Wire.begin(21,22,100000);
  if (busReady) Wire.setTimeOut(25);
  nextBusRetry=millis()+SensorRecovery::RetryMs;
  Serial.printf("# I2C ready=%u\n",unsigned(busReady));
}

void pollSensorRecovery() {
  if (!busReady) {
    if (int32_t(millis()-nextBusRetry)>=0) startBus();
    return;
  }
  auto &sensor=sensors[recoveryIndex];
  recoveryIndex=(recoveryIndex+1)%2;
  bool wasReady=sensor.ready();
  sensor.poll(sensorBus);
  if (!wasReady && sensor.ready()) {
    Serial.printf("# READY,0x%02X;initializations=%lu\n",sensor.address(),
      (unsigned long)sensor.initializations());
  }
}

void setup() {
  Serial.setTxBufferSize(1024);
  Serial.begin(115200);
  delay(300);
  Serial.println("# BOOT StitchSense USB+Phone v3; 50 Hz per sensor; raw counts");
  startBus();
  PhoneBLE::begin();
  nextSample=millis();
}
void loop() {
  PhoneBLE::poll();
  uint32_t now=millis();
  if(int32_t(now-nextSample)<0) { pollSensorRecovery(); delay(1); return; }
  nextSample+=SAMPLE_MS;
  if(int32_t(now-nextSample)>=0) nextSample=now+SAMPLE_MS;
  for(uint8_t i=0;i<2;++i) {
    PhoneBLE::poll();
    auto &sensor=sensors[i];
    uint16_t seq=sequence[i]++;
    if(!sensor.ready()) continue;
    uint8_t raw[SensorRecovery::SampleBytes]; uint32_t sampleTime=millis();
    if(!sensor.sample(sensorBus,raw)) {
      if(!sensor.ready()) Serial.printf("# SENSOR_RECOVERING,0x%02X\n",sensor.address());
      continue;
    }
    Serial.printf("D,%lu,0x%02X,%u,%d,%d,%d,%d,%d,%d\n",(unsigned long)sampleTime,
      sensor.address(),unsigned(seq),int(signedWord(raw)),int(signedWord(raw+2)),
      int(signedWord(raw+4)),int(signedWord(raw+8)),int(signedWord(raw+10)),int(signedWord(raw+12)));
  }
}
