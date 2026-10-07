from pathlib import Path
import subprocess,tempfile,os
root=Path(__file__).resolve().parents[1]
source_dir=os.environ.get('STEAMLINK_SCANNER_SOURCE')
checkout=None
if source_dir:
 original=Path(source_dir)/'ble_scanner.cpp'
else:
 checkout=tempfile.TemporaryDirectory()
 tree=Path(checkout.name)/'source'
 subprocess.run(['git','clone','--filter=blob:none','--no-checkout','https://github.com/yinzara/esphome-linux.git',str(tree)],check=True)
 subprocess.run(['git','-C',str(tree),'checkout','--detach','ea405916751780f2611d97ea87c3c52afcd3021a'],check=True)
 for patch in ['gatt-ota','reliability','api-idle','scanner-idempotent','address-type','nanoleaf-scan','gatt-scan-coordination','gatt-timeout','2026.7.3']:
  subprocess.run(['git','-C',str(tree),'apply',str(root/'patches'/('esphome-linux-'+patch+'.patch'))],check=True)
 original=tree/'plugins/bluetooth_proxy/ble_scanner.cpp'
header=original.with_name('ble_scanner.h')
with tempfile.TemporaryDirectory() as td:
 t=Path(td);(t/'blepp').mkdir();(t/'ble_scanner.h').write_text(header.read_text())
 mock='''#pragma once
#include <vector>
#include <string>
#include <atomic>
#include <unistd.h>
extern std::atomic<bool> reading, raced;
namespace BLEPP {
enum LogLevel {Debug,Info,Warning,Error}; inline LogLevel log_level=Warning;
struct AdvertisingResponse {std::string address; int rssi; unsigned char address_type; std::vector<std::vector<unsigned char>> raw_packet;};
struct ScanParams {enum class ScanType {Active}; enum class FilterDuplicates {Off}; ScanType scan_type; FilterDuplicates filter_duplicates; int interval_ms,window_ms;};
class BLEClientTransport {public: const char* get_transport_name(){return "test";}};
inline BLEClientTransport* create_client_transport(){return new BLEClientTransport;}
class BLEScanner {public: BLEScanner(BLEClientTransport*){} void start(ScanParams){} void stop(){if(reading.load())raced=true;} std::vector<AdvertisingResponse> get_advertisements(int){reading=true;usleep(100000);reading=false;return {};}};
}
'''
 (t/'blepp/lescan.h').write_text(mock);(t/'blepp/bleclienttransport.h').write_text('#include "lescan.h"\n')
 (t/'main.cpp').write_text('''#include "ble_scanner.h"
#include <atomic>
#include <unistd.h>
std::atomic<bool> reading=false,raced=false;
int main(){auto*s=ble_scanner_init(nullptr,nullptr);if(!s||ble_scanner_start(s))return 3;while(!reading.load())usleep(1000);ble_scanner_stop(s);ble_scanner_free(s);return raced?1:0;}
''')
 (t/'original.cpp').write_text(original.read_text());(t/'fixed.cpp').write_text(original.read_text())
 subprocess.run(['patch',str(t/'fixed.cpp'),str(root/'patches/esphome-linux-scan-command-race.patch')],check=True,stdout=subprocess.DEVNULL)
 for name,expected in [('original',1),('fixed',0)]:
  subprocess.run(['g++','-std=c++17','-pthread','-I'+str(t),str(t/(name+'.cpp')),str(t/'main.cpp'),'-o',str(t/name)],check=True)
  r=subprocess.run([str(t/name)],stdout=subprocess.DEVNULL);assert r.returncode==expected,(name,r.returncode)
 print('OK: original stop overlaps HCI event reader; patched stop waits for reader exit')
