#pragma once
#include <atomic>
#include <BLEDevice.h>
#include <BLEHIDDevice.h>
#include <BLESecurity.h>
#include <stdint.h>
#include <stddef.h>

class KeyPulse {
 public:
  enum State { offline, neutral, settling, idle, pressed, releasing, failed };
  State state = offline;
  uint32_t generation = 0, deadline = 0, retryAt = 0, lastPress = 0;
  bool hadPress = false;
  static bool due(uint32_t now, uint32_t at) { return int32_t(now-at) >= 0; }

  template<class Send> void tick(uint32_t now, bool usable, uint32_t gen, Send send) {
    if (!usable || gen != generation) {
      state = offline; generation = gen; hadPress = false;
      if (!usable) return;
    }
    if (state == offline) { state = neutral; retryAt = now; deadline = now+500; }
    if (state == neutral || state == releasing) {
      if (due(now, retryAt)) {
        if (send(uint8_t(0), generation)) {
          if (state == neutral) { state = settling; deadline = now+300; }
          else state = idle;
        } else if (due(now, deadline)) state = failed;
        else retryAt = now+20;
      }
    } else if (state == settling && due(now, deadline)) state = idle;
    else if (state == pressed && due(now, deadline)) {
      state = releasing; retryAt = now; deadline = now+500;
    }
  }
  bool ready(uint32_t now) const {
    return state == idle && (!hadPress || uint32_t(now-lastPress) >= 1500);
  }
  template<class Send> bool press(uint32_t now, bool usable, uint32_t gen, Send send) {
    if (!usable || gen != generation || !ready(now)) return false;
    if (!send(uint8_t(1), gen)) return false;
    lastPress = now; hadPress = true; deadline = now+80; state = pressed;
    return true;
  }
};

class CommandLine {
  char data[32] = {};
  size_t length = 0;
  bool invalid = false;
  uint32_t lastByte = 0;
 public:
  template<class Handle> void feed(char c, uint32_t now, Handle handle) {
    if ((length || invalid) && uint32_t(now-lastByte) > 500) invalid = true;
    lastByte = now;
    if (c == '\r') return;
    if (c == '\n') {
      if (!invalid && length) { data[length] = 0; handle(data); }
      length = 0; invalid = false; return;
    }
    if (c < 32 || c > 126 || length >= sizeof(data)-1) invalid = true;
    if (!invalid) data[length++] = c;
  }
};

#include <stdint.h>
#include <stddef.h>
#include <string.h>

static const uint8_t reportMap[] = {
  0x05,0x0c, 0x09,0x01, 0xa1,0x01, 0x85,0x01,
  0x15,0x00, 0x25,0x01, 0x09,0xcd, 0x09,0xb5, 0x09,0xb6,
  0x75,0x01, 0x95,0x03, 0x81,0x02,
  0x75,0x05, 0x95,0x01, 0x81,0x03, 0xc0,
  0x05,0x01,0x09,0x06,0xa1,0x01,0x85,0x02,
  0x05,0x07,0x19,0xe0,0x29,0xe7,0x15,0x00,0x25,0x01,
  0x75,0x01,0x95,0x08,0x81,0x02,
  0x75,0x08,0x95,0x01,0x81,0x01,
  0x05,0x08,0x19,0x01,0x29,0x05,0x75,0x01,0x95,0x05,0x91,0x02,
  0x75,0x03,0x95,0x01,0x91,0x01,
  0x05,0x07,0x19,0x00,0x29,0x65,0x15,0x00,0x25,0x65,
  0x75,0x08,0x95,0x06,0x81,0x00,0xc0
};

struct CommandReport { uint8_t id; size_t size; uint8_t data[8]; };
inline bool encodeCommand(const char *name, CommandReport &report) {
  report = {};
  if (!strcmp(name,"play")) {
    report.id=1; report.size=1; report.data[0]=1; return true;
  }
  if (!strcmp(name,"next") || !strcmp(name,"previous")) {
    report.id=1; report.size=1;
    report.data[0]=!strcmp(name,"next") ? 2 : 4; return true;
  }
  if (!strcmp(name,"left") || !strcmp(name,"right")) {
    report.id=2; report.size=8;
    report.data[2]=!strcmp(name,"right") ? 0x4f : 0x50;
    return true;
  }
  return false;
}

#include <Arduino.h>
#include <atomic>
#include <BLEUUID.h>
#include <esp_gattc_api.h>
#include <freertos/FreeRTOS.h>
#include <freertos/queue.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

namespace ancs {
inline uint32_t read32(const uint8_t *p) {
  return uint32_t(p[0]) | (uint32_t(p[1])<<8) | (uint32_t(p[2])<<16) | (uint32_t(p[3])<<24);
}
inline void write32(uint8_t *p, uint32_t value) {
  for (unsigned i=0;i<4;i++) p[i]=uint8_t(value>>(8*i));
}
inline void labelRequest(uint32_t uid, uint8_t (&out)[6]) {
  out[0]=0; write32(out+1,uid); out[5]=6;
}
inline void answerRequest(uint32_t uid, uint8_t (&out)[6]) {
  out[0]=2; write32(out+1,uid); out[5]=0;
}
inline bool isAnswerLabel(const char *label) {

  return !strcmp(label,"Answer") || !strcmp(label,"Accept") ||
    !strcmp(label,"接听") || !strcmp(label,"接聽") || !strcmp(label,"接受");
}

struct Call { bool active=false, positive=false, requested=false; uint32_t uid=0, revision=0; };
class Calls {
  Call entries[4]{};
  bool overflow=false;
  uint8_t categoryCount=0;
  uint32_t revision=0;
public:
  void clear() { for (auto &entry:entries) entry={}; overflow=false; categoryCount=0; ++revision; }
  bool update(const uint8_t *data, size_t size) {
    if (size!=8 || data[0]>2) return false;
    uint32_t uid=read32(data+4);
    Call *existing=nullptr, *empty=nullptr;
    for (auto &entry:entries) {
      if (entry.active && entry.uid==uid) existing=&entry;
      if (!entry.active && !empty) empty=&entry;
    }
    if (data[2]==1) categoryCount=data[3];

    if (data[0]==2 || data[2]!=1) {
      if (existing) *existing={};
      return true;
    }
    Call *entry=existing?existing:empty;
    if (!entry) { overflow=true; return false; }
    bool requested=existing && existing->requested;
    *entry={true, bool(data[1]&8), requested, uid, ++revision};
    return true;
  }
  bool candidate(Call &out) const {
    if (overflow || categoryCount>1) return false;
    unsigned count=0;
    for (const auto &entry:entries) if (entry.active) { out=entry; ++count; }
    return count==1 && out.positive && !out.requested;
  }
  bool current(const Call &expected) const {
    Call now;
    return candidate(now) && now.uid==expected.uid && now.revision==expected.revision;
  }
  void markRequested(uint32_t uid) {
    for (auto &entry:entries) if (entry.active && entry.uid==uid) entry.requested=true;
  }
};

class AnswerPermit {
  Call checked{};
  bool valid=false;
public:
  void clear() { valid=false; }
  bool validate(const Calls &calls, const Call &call, const char *label) {
    checked=call; valid=calls.current(call) && isAnswerLabel(label);return valid;
  }
  bool ready(const Calls &calls) const { return valid && calls.current(checked); }
  bool consume(Calls &calls, uint32_t &uid) {
    if (!ready(calls)) return false;
    uid=checked.uid;calls.markRequested(uid);clear();return true;
  }
};

class LabelResponse {
  uint8_t bytes[104]{};
  size_t used=0;
  uint32_t expected=0;
  bool bad=false;
public:
  void reset(uint32_t uid) { used=0; expected=uid; bad=false; }
  bool append(const uint8_t *data, size_t size) {
    if (bad || size>sizeof(bytes)-used) { bad=true; return false; }
    memcpy(bytes+used,data,size); used+=size;
    if ((used>=1 && bytes[0]!=0) || (used>=5 && read32(bytes+1)!=expected) ||
        (used>=6 && bytes[5]!=6)) bad=true;
    if (used>=8) {
      size_t length=bytes[6] | (size_t(bytes[7])<<8);
      if (length>sizeof(bytes)-8 || used>length+8) bad=true;
      if (!bad && used==length+8 && memchr(bytes+8,0,length)) bad=true;
    }
    return !bad;
  }
  bool complete() const { return !bad && used>=8 && used==8+bytes[6]+(size_t(bytes[7])<<8); }
  bool copyLabel(char *out, size_t capacity) const {
    if (!complete() || capacity<=used-8) return false;
    memcpy(out,bytes+8,used-8); out[used-8]=0; return true;
  }
};
}


class AncsClient {
  enum Stage { Offline, Delay, Opening, Searching, Registering, Subscribing,
               Ready, Label, Action, Failed };
  struct Event {
    esp_gattc_cb_event_t type{};
    uint32_t epoch=0;
    uint16_t conn=0xffff, status=0, handle=0, end=0, length=0;
    esp_bt_uuid_t uuid{};
    uint8_t address[6]{}, bytes[244]{};
  };
  struct Characteristic { uint16_t handle=0, cccd=0; };
  static constexpr uint16_t APP_ID=0x53;
  QueueHandle_t queue=nullptr;
  std::atomic<bool> lost{false};
  std::atomic<esp_gatt_if_t> iface{ESP_GATT_IF_NONE};
  Stage stage=Offline;
  uint32_t epoch=UINT32_MAX, deadline=0;
  uint16_t conn=0xffff, first=0, last=0, gattFirst=0, gattLast=0;
  uint8_t peer[6]{};
  Characteristic data, source, control;
  Characteristic subscriptions[2]{};
  unsigned subscription=0, subscriptionCount=0;
  bool labelWritten=false, checked=false;
  ancs::Calls calls;
  ancs::Call lookup{};
  ancs::LabelResponse response;
  ancs::AnswerPermit permit;

  static bool equal(const esp_bt_uuid_t &a, const char *text) {
    BLEUUID b(text); auto native=b.getNative();
    return a.len==native->len && a.len==ESP_UUID_LEN_128 &&
      !memcmp(a.uuid.uuid128,native->uuid.uuid128,16);
  }
  static bool due(uint32_t now, uint32_t at) { return int32_t(now-at)>=0; }
  const char *stageName() const {
    switch (stage) {
      case Offline:return "offline"; case Delay:return "delay";
      case Opening:return "opening"; case Searching:return "searching";
      case Registering:return "registering"; case Subscribing:return "subscribing";
      case Ready:return "ready"; case Label:return "label";
      case Action:return "action"; case Failed:return "failed";
    }
    return "unknown";
  }
  void trace(const char *step) const {
    Serial.printf("# ANCS_STEP %s stage=%s conn=%u subscription=%u/%u\n",
      step,stageName(),conn,subscription,subscriptionCount);
  }
  void clear() {
    calls.clear(); permit.clear(); checked=false; labelWritten=false;
    first=last=gattFirst=gattLast=0; data={};source={};control={};
    subscription=subscriptionCount=0;
  }
  void fail(const char *why, int code=0) {
    const char *failedAt=stageName();
    calls.clear();permit.clear();stage=Failed;
    Serial.printf("# ANCS_ERROR %s stage=%s code=%d; media keys remain available\n",why,failedAt,code);
  }
  bool check(esp_err_t rc) {
    if (rc==ESP_OK) return true;
    fail("request_not_started",int(rc));return false;
  }
  void search() {

    for (unsigned i=0;i<subscriptionCount;++i)
      esp_ble_gattc_unregister_for_notify(iface,peer,subscriptions[i].handle);
    clear();stage=Searching;deadline=millis()+15000;trace("discover_services");
    check(esp_ble_gattc_search_service(iface,conn,nullptr));
  }
  bool find(uint16_t start, uint16_t end, BLEUUID uuid, uint8_t property,
            Characteristic &out, bool needsCCCD=true) {
    if (!start || end<start) return false;
    esp_gattc_char_elem_t chr{};uint16_t count=1;
    if (esp_ble_gattc_get_char_by_uuid(iface,conn,start,end,*uuid.getNative(),&chr,&count)!=ESP_GATT_OK ||
        count!=1 || !(chr.properties & property)) return false;
    out.handle=chr.char_handle;
    if (!needsCCCD) return true;
    esp_gattc_descr_elem_t descriptor{};count=1;BLEUUID cccd(uint16_t(0x2902));
    if (esp_ble_gattc_get_descr_by_char_handle(iface,conn,out.handle,*cccd.getNative(),&descriptor,&count)!=ESP_GATT_OK || count!=1)
      return false;
    out.cccd=descriptor.handle;return true;
  }
  void subscribeNext() {
    if (subscription==subscriptionCount) {
      if (!source.handle || !data.handle || !control.handle) { fail("ANCS_unavailable_enable_notification_sharing");return; }
      stage=Ready;Serial.println("# ANCS_READY; waiting for incoming call");return;
    }
    stage=Registering;deadline=millis()+15000;trace("register_notify");
    check(esp_ble_gattc_register_for_notify(iface,peer,subscriptions[subscription].handle));
  }
  void discovered() {
    Serial.printf("# ANCS_SERVICES ancs=%u-%u gatt=%u-%u\n",first,last,gattFirst,gattLast);
    // Bluedroid subscribes to Service Changed during discovery and consumes
    // that CCCD's write callback internally. Waiting for it here would time out.
    // Service changes still reach us as ESP_GATTC_SRVC_CHG_EVT.
    bool haveAncs=find(first,last,BLEUUID("22eac6e9-24d6-4bb5-be44-b36ace7c7bfb"),ESP_GATT_CHAR_PROP_BIT_NOTIFY,data) &&
      find(first,last,BLEUUID("9fbf120d-6301-42d9-8c58-25e699a21dbd"),ESP_GATT_CHAR_PROP_BIT_NOTIFY,source) &&
      find(first,last,BLEUUID("69d1d8f3-45e1-49a8-9821-9bbdfdaad9d9"),ESP_GATT_CHAR_PROP_BIT_WRITE,control,false);
    if (haveAncs) { subscriptions[subscriptionCount++]=data;subscriptions[subscriptionCount++]=source; }
    else { data={};source={};control={}; }
    subscribeNext();
  }
  void process(const Event &e) {
    if (e.type!=ESP_GATTC_NOTIFY_EVT && e.type!=ESP_GATTC_SEARCH_RES_EVT)
      Serial.printf("# ANCS_EVENT type=%u stage=%s conn=%u status=%u handle=%u current=%u\n",
        unsigned(e.type),stageName(),e.conn,e.status,e.handle,unsigned(e.epoch==epoch));
    if (e.epoch!=epoch) return;
    if (e.type==ESP_GATTC_OPEN_EVT) {
      if (stage!=Opening || memcmp(e.address,peer,6)) return;
      if (e.status!=ESP_GATT_OK) { fail("open_failed",e.status);return; }
      conn=e.conn;search();return;
    }
    if (e.type==ESP_GATTC_SRVC_CHG_EVT) {
      if (memcmp(e.address,peer,6)) return;

      fail("service_changed_reconnect_required");
      esp_ble_gattc_cache_refresh(peer);return;
    }
    if (e.type==ESP_GATTC_REG_FOR_NOTIFY_EVT) {
      if (stage!=Registering || e.handle!=subscriptions[subscription].handle) return;
      if (e.status!=ESP_GATT_OK) { fail("notify_registration_failed",e.status);return; }
      stage=Subscribing;deadline=millis()+15000;trace("write_subscription");
      uint8_t value[2]={1,0};
      Serial.printf("# ANCS_SUBSCRIBE characteristic=%u cccd=%u\n",
        subscriptions[subscription].handle,subscriptions[subscription].cccd);
      check(esp_ble_gattc_write_char_descr(iface,conn,subscriptions[subscription].cccd,2,value,
                                         ESP_GATT_WRITE_TYPE_RSP,ESP_GATT_AUTH_REQ_NONE));return;
    }
    if (e.conn!=conn) return;
    if (e.type==ESP_GATTC_CLOSE_EVT || e.type==ESP_GATTC_DISCONNECT_EVT) { fail("client_disconnected");return; }
    if (stage==Failed || stage==Offline) return;
    if (e.type==ESP_GATTC_SEARCH_RES_EVT && stage==Searching) {
      if (equal(e.uuid,"7905f431-b5ce-4e99-a40f-4b1e122d00d0")) { first=e.handle;last=e.end; }
      if (e.uuid.len==ESP_UUID_LEN_16 && e.uuid.uuid.uuid16==0x1801) { gattFirst=e.handle;gattLast=e.end; }
    } else if (e.type==ESP_GATTC_SEARCH_CMPL_EVT && stage==Searching) {
      if (e.status!=ESP_GATT_OK) fail("discovery_failed",e.status);else discovered();
    } else if (e.type==ESP_GATTC_WRITE_DESCR_EVT && stage==Subscribing && e.handle==subscriptions[subscription].cccd) {
      if (e.status!=ESP_GATT_OK) fail("notification_permission_denied",e.status);
      else { ++subscription;subscribeNext(); }
    } else if (e.type==ESP_GATTC_WRITE_CHAR_EVT && e.handle==control.handle) {
      if (stage!=Label && stage!=Action) return;
      if (e.status!=ESP_GATT_OK) { fail("control_write_failed",e.status);return; }
      if (stage==Label) labelWritten=true;
      else { stage=Ready;Serial.println("# ANCS_ACTION accepted_by_iPhone; verify_call_connected"); }
    } else if (e.type==ESP_GATTC_NOTIFY_EVT) {

      if (e.handle==source.handle && (stage==Ready || stage==Label || stage==Action ||
          (stage==Subscribing && subscriptions[subscription].handle==source.handle))) {
        if (!calls.update(e.bytes,e.length)) { fail("invalid_call_event");return; }
        if (e.length==8 && e.bytes[2]==1) Serial.printf("# ANCS_CALL event=%u\n",e.bytes[0]);
      } else if (e.handle==data.handle && stage==Label) {
        if (!response.append(e.bytes,e.length)) fail("invalid_action_label");
      }
    }
  }
 public:
  bool begin() {
    queue=xQueueCreate(20,sizeof(Event));
    Serial.println("# ANCS_DIAGNOSTICS version=2");
    return queue && esp_ble_gattc_app_register(APP_ID)==ESP_OK;
  }
  void onEvent(esp_gattc_cb_event_t type, esp_gatt_if_t id, esp_ble_gattc_cb_param_t *p, uint32_t currentEpoch) {
    if (type==ESP_GATTC_REG_EVT) {
      if (p->reg.app_id==APP_ID && p->reg.status==ESP_GATT_OK) iface=id;
      return;
    }
    if (id!=iface && id!=ESP_GATT_IF_NONE) return;
    Event e;e.type=type;e.epoch=currentEpoch;
    switch (type) {
      case ESP_GATTC_OPEN_EVT: e.conn=p->open.conn_id;e.status=p->open.status;memcpy(e.address,p->open.remote_bda,6);break;
      case ESP_GATTC_SEARCH_RES_EVT: e.conn=p->search_res.conn_id;e.handle=p->search_res.start_handle;
        e.end=p->search_res.end_handle;e.uuid=p->search_res.srvc_id.uuid;break;
      case ESP_GATTC_SEARCH_CMPL_EVT: e.conn=p->search_cmpl.conn_id;e.status=p->search_cmpl.status;break;
      case ESP_GATTC_REG_FOR_NOTIFY_EVT: e.handle=p->reg_for_notify.handle;e.status=p->reg_for_notify.status;break;
      case ESP_GATTC_WRITE_CHAR_EVT: case ESP_GATTC_WRITE_DESCR_EVT:
        e.conn=p->write.conn_id;e.handle=p->write.handle;e.status=p->write.status;break;
      case ESP_GATTC_NOTIFY_EVT: e.conn=p->notify.conn_id;e.handle=p->notify.handle;e.length=p->notify.value_len;
        if (e.length>sizeof(e.bytes)) { lost=true;return; }
        memcpy(e.bytes,p->notify.value,e.length);break;
      case ESP_GATTC_SRVC_CHG_EVT: memcpy(e.address,p->srvc_chg.remote_bda,6);break;
      case ESP_GATTC_CLOSE_EVT: e.conn=p->close.conn_id;break;
      case ESP_GATTC_DISCONNECT_EVT: e.conn=p->disconnect.conn_id;break;
      default:return;
    }
    if (!queue || xQueueSend(queue,&e,0)!=pdTRUE) lost=true;
  }
  void poll(bool secure, uint32_t currentEpoch, const uint8_t *address, esp_ble_addr_type_t addressType) {
    if (!queue) return;
    if (epoch!=currentEpoch || !secure) {
      for (unsigned i=0;i<subscriptionCount;++i)
        esp_ble_gattc_unregister_for_notify(iface,peer,subscriptions[i].handle);
      if (conn!=0xffff) esp_ble_gattc_close(iface,conn);
      clear();conn=0xffff;epoch=currentEpoch;stage=Offline;memcpy(peer,address,6);
      Event discarded;while (xQueueReceive(queue,&discarded,0)==pdTRUE) {}
      lost=false;
      if (!secure) return;
    }
    if (stage==Offline && iface!=ESP_GATT_IF_NONE) { stage=Delay;deadline=millis()+1200; }
    if (lost.exchange(false)) { fail("event_queue_overflow");return; }
    Event e;for (unsigned i=0;i<20 && xQueueReceive(queue,&e,0)==pdTRUE;++i) process(e);
    uint32_t now=millis();
    if (stage==Delay && due(now,deadline)) {
      stage=Opening;deadline=now+15000;trace("open_client");
      Serial.printf("# ANCS_OPEN address_type=%u interface=%u\n",unsigned(addressType),unsigned(iface.load()));
      check(esp_ble_gattc_open(iface,peer,addressType,true));
    }
    if (stage==Label && labelWritten && response.complete()) {
      char label[97]{};
      if (!response.copyLabel(label,sizeof(label))) { fail("malformed_label");return; }
      permit.validate(calls,lookup,label);stage=Ready;
      Serial.printf("# ANCS_LABEL answer_available=%u\n",unsigned(permit.ready(calls)));
    }
    if (stage==Ready) {
      ancs::Call candidate;
      if (calls.candidate(candidate) && (!checked || candidate.uid!=lookup.uid || candidate.revision!=lookup.revision)) {

        lookup=candidate;checked=true;permit.clear();response.reset(lookup.uid);labelWritten=false;
        stage=Label;deadline=now+8000;uint8_t bytes[6];ancs::labelRequest(lookup.uid,bytes);
        check(esp_ble_gattc_write_char(iface,conn,control.handle,6,bytes,ESP_GATT_WRITE_TYPE_RSP,ESP_GATT_AUTH_REQ_NONE));
      }
    }
    if (stage!=Offline && stage!=Ready && stage!=Failed && due(now,deadline)) fail("operation_timeout");
  }
  bool ready() const { return stage==Ready || stage==Label || stage==Action; }
  bool available() const { return stage==Ready && !lost && permit.ready(calls); }
  bool answer(uint32_t currentEpoch, bool secure) {
    if (!secure || currentEpoch!=epoch || !available()) return false;
    uint32_t uid;
    if (!permit.consume(calls,uid)) return false;
    uint8_t bytes[6];ancs::answerRequest(uid,bytes);
    stage=Action;deadline=millis()+5000;
    return check(esp_ble_gattc_write_char(iface,conn,control.handle,6,bytes,ESP_GATT_WRITE_TYPE_RSP,ESP_GATT_AUTH_REQ_NONE));
  }
};


#if !defined(CONFIG_BLUEDROID_ENABLED) || !defined(CONFIG_IDF_TARGET_ESP32)
#error "Use the classic ESP32 / ESP-WROOM-32 target with Bluedroid."
#endif

namespace PhoneBLE {
BLEServer *server = nullptr;
BLEHIDDevice *hid = nullptr;
BLECharacteristic *report = nullptr;
BLECharacteristic *keyboardReport = nullptr;
BLEDescriptor *cccd = nullptr;
BLEDescriptor *keyboardCCCD = nullptr;
std::atomic<bool> connected{false}, encrypted{false}, subscribed{false}, suspended{false};
std::atomic<bool> keyboardSubscribed{false};
std::atomic<bool> advertiseAgain{false};
std::atomic<uint8_t> protocol{1};
std::atomic<uint16_t> connection{0xffff};
std::atomic<uint32_t> generation{0};
std::atomic<esp_gatt_if_t> interfaceID{ESP_GATT_IF_NONE};
esp_bd_addr_t peer = {};
std::atomic<esp_ble_addr_type_t> peerType{BLE_ADDR_TYPE_PUBLIC};
AncsClient ancsClient;
KeyPulse pulse;
CommandReport requested = {};
CommandLine commands;
uint32_t lastStatus = 0;
bool disconnectRequested = false;

bool usable() {
  return connected && encrypted && subscribed && keyboardSubscribed && !suspended && protocol == 1;
}
bool sendReport(BLECharacteristic *target, uint8_t id, uint8_t *bytes, size_t size, uint32_t expectedGeneration) {
  if (!usable() || generation != expectedGeneration || interfaceID == ESP_GATT_IF_NONE) return false;

  target->setValue(bytes, size);
  esp_err_t rc = esp_ble_gatts_send_indicate(interfaceID.load(), connection.load(),
                                           target->getHandle(), size, bytes, false);
  Serial.printf("# HID_QUEUE report=%u value=%u rc=%d generation=%lu\n", id,
    unsigned(id==1 ? bytes[0] : bytes[2]), int(rc), (unsigned long)expectedGeneration);
  return rc == ESP_OK;
}
bool send(uint8_t pressed, uint32_t expectedGeneration) {
  if (pressed) return sendReport(requested.id==1 ? report : keyboardReport, requested.id,
    requested.data, requested.size, expectedGeneration);

  uint8_t zero[8] = {};
  bool mediaOK=sendReport(report,1,zero,1,expectedGeneration);
  bool keyboardOK=sendReport(keyboardReport,2,zero,8,expectedGeneration);
  return mediaOK && keyboardOK;
}

class ServerEvents : public BLEServerCallbacks {
  void onConnect(BLEServer *s, esp_ble_gatts_cb_param_t *p) override {

    if (connected && p->connect.conn_id==connection && !memcmp(peer,p->connect.remote_bda,sizeof(peer))) return;
    if (connected) { s->disconnect(p->connect.conn_id); return; }
    memcpy(peer, p->connect.remote_bda, sizeof(peer));
    peerType=p->connect.ble_addr_type;
    connection = p->connect.conn_id;
    encrypted = false; subscribed = false; keyboardSubscribed = false; suspended = false; protocol = 1;
    ++generation; connected = true;
    Serial.println("# PHONE_EVENT connected; waiting for encryption and subscription");
  }
  void onDisconnect(BLEServer *, esp_ble_gatts_cb_param_t *p) override {
    if (p->disconnect.conn_id != connection) return;
    connected = false; encrypted = false; subscribed = false; keyboardSubscribed = false;
    connection = 0xffff; ++generation; advertiseAgain = true;
    Serial.printf("# PHONE_EVENT disconnected reason=%u\n", p->disconnect.reason);
  }
};
class SecurityEvents : public BLESecurityCallbacks {
  bool onSecurityRequest() override { return true; }
  uint32_t onPassKeyRequest() override { return 0; }
  void onPassKeyNotify(uint32_t key) override { Serial.printf("# PHONE_PAIR passkey=%06lu\n", (unsigned long)key); }
  bool onConfirmPIN(uint32_t) override { return false; }
  void onAuthenticationComplete(esp_ble_auth_cmpl_t result) override {
    Serial.printf("# PHONE_AUTH_EVENT success=%u reason=%u peer_match=%u\n", unsigned(result.success),
                  result.fail_reason, unsigned(!memcmp(peer, result.bd_addr, sizeof(peer))));
    if (!connected || memcmp(peer, result.bd_addr, sizeof(peer))) return;
    encrypted = result.success;
    Serial.printf("# PHONE_AUTH success=%u reason=%u\n", unsigned(result.success), result.fail_reason);
  }
};
class ProtocolEvents : public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic *c) override {
    String v = c->getValue();
    if (v.length() == 1 && uint8_t(v[0]) <= 1) protocol = uint8_t(v[0]);
  }
};
class ControlEvents : public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic *c) override {
    String v = c->getValue();
    if (v.length() == 1 && uint8_t(v[0]) <= 1) suspended = v[0] == 0;
  }
};
void gattsEvent(esp_gatts_cb_event_t event, esp_gatt_if_t iface, esp_ble_gatts_cb_param_t *p) {
  if (event == ESP_GATTS_REG_EVT && p->reg.status == ESP_GATT_OK) interfaceID = iface;
  // Notification completion is a stack result, not confirmation of a phone action.
  if (event == ESP_GATTS_CONF_EVT && connected && p->conf.conn_id == connection) {
    Serial.printf("# HID_TX_RESULT handle=%u status=%u conn=%u iface=%u\n",
      p->conf.handle, unsigned(p->conf.status), p->conf.conn_id, unsigned(iface));
  }
  if (event == ESP_GATTS_CONGEST_EVT && connected && p->congest.conn_id == connection) {
    Serial.printf("# HID_CONGESTED value=%u conn=%u\n",
      unsigned(p->congest.congested), p->congest.conn_id);
  }
  if (event == ESP_GATTS_WRITE_EVT && connected && p->write.conn_id == connection &&
      !p->write.is_prep && p->write.offset == 0 && p->write.len == 2) {
    bool enabled = (p->write.value[0] & 1) != 0;
    if (cccd && p->write.handle == cccd->getHandle()) {
      subscribed=enabled; Serial.printf("# PHONE_SUB media=%u\n", unsigned(enabled));
    } else if (keyboardCCCD && p->write.handle == keyboardCCCD->getHandle()) {
      keyboardSubscribed=enabled; Serial.printf("# PHONE_SUB keyboard=%u\n", unsigned(enabled));
    }
  }
}
void status() {
  Serial.printf("# PHONE connected=%u encrypted=%u subscribed=%u suspended=%u protocol=%u ready=%u generation=%lu media_sub=%u keyboard_sub=%u firmware=3 ancs_ready=%u answer_available=%u\n",
    unsigned(connected.load()), unsigned(encrypted.load()), unsigned(subscribed && keyboardSubscribed),
    unsigned(suspended.load()), unsigned(protocol.load()), unsigned(usable() && pulse.ready(millis())),
    (unsigned long)generation.load(), unsigned(subscribed.load()), unsigned(keyboardSubscribed.load()),
    unsigned(ancsClient.ready()),unsigned(ancsClient.available()));
}
void command(const char *line) {
  if (!strcmp(line, "status")) { status(); return; }
  if (!strcmp(line, "answer")) {
    bool accepted=usable() && pulse.ready(millis()) && ancsClient.answer(generation.load(),connected && encrypted);
    Serial.printf("# PHONE_COMMAND answer=%s; verify the action on the iPhone\n",accepted ? "queued" : "unavailable");
    status();return;
  }
  CommandReport candidate;
  if (!encodeCommand(line,candidate)) { Serial.println("# PHONE_COMMAND rejected=unknown"); return; }
  bool accepted=false;
  if (usable() && pulse.ready(millis())) {
    requested=candidate;
    accepted=pulse.press(millis(), usable(), generation.load(), send);
  }
  Serial.printf("# PHONE_COMMAND %s=%s; verify the action on the iPhone\n", line, accepted ? "queued" : "rejected");
  status();
}
void begin() {
  BLEDevice::init("StitchSense Apron");
  BLEDevice::setCustomGattsHandler(gattsEvent);
  BLEDevice::setCustomGattcHandler([](esp_gattc_cb_event_t event, esp_gatt_if_t id, esp_ble_gattc_cb_param_t *p) {
    ancsClient.onEvent(event,id,p,generation.load());
  });
  if (!ancsClient.begin()) Serial.println("# ANCS_ERROR initialization_failed");
  BLEDevice::setSecurityCallbacks(new SecurityEvents());
  BLESecurity::setEncryptionLevel(ESP_BLE_SEC_ENCRYPT);

  BLESecurity::setAuthenticationMode(true, false, true);
  BLESecurity::setCapability(ESP_IO_CAP_NONE);
  BLESecurity::setInitEncryptionKey();
  BLESecurity::setRespEncryptionKey();
  server = BLEDevice::createServer();
  server->setCallbacks(new ServerEvents());
  hid = new BLEHIDDevice(server);
  hid->manufacturer()->setValue("StitchSense");
  hid->hidInfo(0, 2);

  hid->pnp(0x02, 0xffff, 0x0200, 0x0201);
  report = hid->inputReport(1);

  report->getDescriptorByUUID(BLEUUID(uint16_t(0x2908)))->setAccessPermissions(ESP_GATT_PERM_READ);
  cccd = report->getDescriptorByUUID(BLEUUID(uint16_t(0x2902)));
  cccd->setAccessPermissions(ESP_GATT_PERM_READ | ESP_GATT_PERM_WRITE);
  uint8_t zero = 0; report->setValue(&zero, 1);
  keyboardReport=hid->inputReport(2);
  keyboardReport->getDescriptorByUUID(BLEUUID(uint16_t(0x2908)))->setAccessPermissions(ESP_GATT_PERM_READ);
  keyboardCCCD=keyboardReport->getDescriptorByUUID(BLEUUID(uint16_t(0x2902)));
  keyboardCCCD->setAccessPermissions(ESP_GATT_PERM_READ | ESP_GATT_PERM_WRITE);
  uint8_t keyboardZero[8]={}; keyboardReport->setValue(keyboardZero,8);
  BLECharacteristic *ledOutput=hid->outputReport(2);
  ledOutput->getDescriptorByUUID(BLEUUID(uint16_t(0x2908)))->setAccessPermissions(ESP_GATT_PERM_READ);
  ledOutput->setValue(&zero,1);
  hid->protocolMode()->setCallbacks(new ProtocolEvents());
  hid->hidControl()->setCallbacks(new ControlEvents());
  hid->reportMap(const_cast<uint8_t *>(reportMap), sizeof(reportMap));
  hid->startServices();
  BLEAdvertising *advertising = BLEDevice::getAdvertising();
  BLEAdvertisementData advertisement, scanResponse;
  advertisement.setFlags(0x06);advertisement.setAppearance(0x03c1);
  advertisement.setCompleteServices(BLEUUID(uint16_t(0x1812)));

  uint8_t solicitation[]={0x11,0x15,0xd0,0x00,0x2d,0x12,0x1e,0x4b,0x0f,0xa4,
    0x99,0x4e,0xce,0xb5,0x31,0xf4,0x05,0x79};
  advertisement.addData(reinterpret_cast<char *>(solicitation),sizeof(solicitation));
  scanResponse.setName("StitchSense Apron");
  advertising->setAdvertisementData(advertisement);advertising->setScanResponseData(scanResponse);
  advertising->start();
  Serial.println("# PHONE_ADVERTISING StitchSense Apron; six gesture commands via USB");
}
void poll() {
  if (advertiseAgain.exchange(false)) { disconnectRequested = false; BLEDevice::startAdvertising(); }
  pulse.tick(millis(), usable(), generation.load(), send);
  ancsClient.poll(connected && encrypted,generation.load(),peer,peerType.load());
  if (pulse.state == KeyPulse::failed && connected && !disconnectRequested) {
    disconnectRequested = true;
    Serial.println("# PHONE_EVENT release_failed; disconnecting to clear held key");
    server->disconnect(connection.load());
  }

  for (int i=0; i<32 && Serial.available(); ++i) commands.feed(char(Serial.read()), millis(), command);
  if (uint32_t(millis()-lastStatus) >= 1000) { lastStatus = millis(); status(); }
}
}

#include <cstddef>
#include <cstdint>

namespace SensorRecovery {
constexpr uint8_t IdentityRegister = 0x75;
constexpr uint8_t ExpectedIdentity = 0x68;
constexpr uint8_t PowerRegister = 0x6B;
constexpr uint8_t ResetValue = 0x80;
constexpr uint8_t SampleRateRegister = 0x19;
constexpr uint8_t SampleRegister = 0x3B;
constexpr size_t SampleBytes = 14;
constexpr uint32_t SettleMs = 150;
constexpr uint32_t RetryMs = 1000;
constexpr uint8_t FailureLimit = 3;

struct Setting { uint8_t reg; uint8_t value; };
constexpr Setting Settings[] = {
    {PowerRegister, 0x01}, {0x6C, 0x00}, {0x1A, 0x03},
    {SampleRateRegister, 19}, {0x1B, 0x08}, {0x1C, 0x08}
};

enum class State {
    Probe, Reset, WaitReset, Configure, WaitSettle,
    VerifyConfig, VerifyPower, Ready, RetryWait
};

class Sensor {
public:
    explicit Sensor(uint8_t address) : address_(address) {}
    uint8_t address() const { return address_; }
    State state() const { return state_; }
    bool ready() const { return state_ == State::Ready; }
    uint32_t initializations() const { return initializations_; }

    template<class Bus>
    void poll(Bus &bus) {
        switch (state_) {
        case State::Probe: {
            uint8_t id = 0;
            if (!bus.read(address_, IdentityRegister, &id, 1) || id != ExpectedIdentity) {
                retry(bus.now());
                return;
            }
            state_ = State::Reset;
            return;
        }
        case State::Reset:
            if (!bus.write(address_, PowerRegister, ResetValue)) {
                retry(bus.now());
                return;
            }
            deadline_ = bus.now() + SettleMs;
            state_ = State::WaitReset;
            return;
        case State::WaitReset:
            if (due(bus.now())) {
                setting_ = 0;
                state_ = State::Configure;
            }
            return;
        case State::Configure: {
            const Setting &setting = Settings[setting_];
            if (!bus.write(address_, setting.reg, setting.value)) {
                retry(bus.now());
                return;
            }
            if (++setting_ == sizeof(Settings) / sizeof(Settings[0])) {
                deadline_ = bus.now() + SettleMs;
                state_ = State::WaitSettle;
            }
            return;
        }
        case State::WaitSettle:
            if (due(bus.now())) state_ = State::VerifyConfig;
            return;
        case State::VerifyConfig: {
            uint8_t config[4] = {};
            if (!bus.read(address_, SampleRateRegister, config, sizeof(config))
                || config[0] != 19 || config[1] != 0x03
                || config[2] != 0x08 || config[3] != 0x08) {
                retry(bus.now());
                return;
            }
            state_ = State::VerifyPower;
            return;
        }
        case State::VerifyPower: {
            uint8_t power[2] = {};
            if (!bus.read(address_, PowerRegister, power, sizeof(power))
                || power[0] != 0x01 || power[1] != 0x00) {
                retry(bus.now());
                return;
            }
            consecutiveErrors_ = 0;
            ++initializations_;
            state_ = State::Ready;
            return;
        }
        case State::RetryWait:
            if (due(bus.now())) state_ = State::Probe;
            return;
        case State::Ready:
            return;
        }
    }

    template<class Bus>
    bool sample(Bus &bus, uint8_t (&raw)[SampleBytes]) {
        if (!ready()) return false;
        if (!bus.read(address_, SampleRegister, raw, SampleBytes)) {
            if (++consecutiveErrors_ >= FailureLimit) retry(bus.now());
            return false;
        }
        consecutiveErrors_ = 0;
        return true;
    }

private:
    bool due(uint32_t now) const { return int32_t(now - deadline_) >= 0; }
    void retry(uint32_t now) {
        deadline_ = now + RetryMs;
        state_ = State::RetryWait;
    }

    uint8_t address_;
    State state_ = State::Probe;
    uint8_t setting_ = 0;
    uint8_t consecutiveErrors_ = 0;
    uint32_t deadline_ = 0;
    uint32_t initializations_ = 0;
};
}

