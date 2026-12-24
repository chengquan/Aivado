# 一个进程一个串口从头到尾:探loader → 灌权重 → 灌程序 → G跳转 → 等READY → 发prompt → 抓TRAP
# 复用send_image的cmd_load逻辑,ser对象全程不关闭,彻底避免僵尸+重开串口
import serial, struct, time, sys
CHUNK = 8192
def expect_k(ser, what):
    r = ser.read(1)
    if r != b'K':
        print(f'[!] {what} 没收到K,收到{r!r}'); ser.close(); sys.exit(1)
def cmd_load(ser, path, addr):
    data = open(path,'rb').read()
    print(f'[load] {path} → 0x{addr:08X} ({len(data)}字节)')
    t0=time.time(); off=0
    while off < len(data):
        seg = data[off:off+CHUNK]
        ser.write(b'R'+struct.pack('<II',addr+off,len(seg)))
        ser.write(seg)
        ser.write(struct.pack('<I', sum(seg)&0xFFFFFFFF))
        expect_k(ser, f'段0x{addr+off:08X}')
        off += len(seg)
    print(f'  完成 {time.time()-t0:.0f}s')

ser = serial.Serial('COM4', 1000000, timeout=10)
ser.reset_input_buffer()
# 探loader
ser.timeout=0.3; time.sleep(0.3); ser.reset_input_buffer(); ser.timeout=2
ser.write(b'T'+struct.pack('<II',0x80000000,16)); ser.flush()
if ser.read(1)!=b'K':
    print('[!] loader未应答'); ser.close(); sys.exit(1)
print('[loader在线] 开始灌...')
ser.timeout=10
cmd_load(ser, 'ts_weights_prune.bin', 0x82000000)
cmd_load(ser, 'ts_pfrow.bin', 0x80000000)
# G跳转(同一个ser)
print('[G跳转启动程序]')
ser.write(b'G'+struct.pack('<I',0x80000000)); ser.flush()
ser.timeout=0.5; buf=b''; t0=time.time()
while time.time()-t0<45:
    d=ser.read(512)
    if d: buf+=d; sys.stdout.write(d.decode('utf-8','replace')); sys.stdout.flush()
    if b'<<READY>>' in buf: break
if b'<<READY>>' not in buf:
    print(f'\n[!] 没等到READY 收到{len(buf)}字节:{buf[-100:]!r}'); ser.close(); sys.exit(1)
print('\n[READY] 发prompt')
ser.reset_input_buffer()
ids=([7454,2402,257,640,11,257,3797]*45)[:300]; gen=100
pkt=b'\xA5\x5A'+struct.pack('<HH',len(ids),gen)+b''.join(struct.pack('<i',i) for i in ids)
ser.write(pkt); ser.flush()
buf=b''; last=time.time()
while time.time()-last<25:
    d=ser.read(256)
    if d:
        last=time.time(); sys.stdout.write(d.decode('utf-8','replace')); sys.stdout.flush(); buf+=d
        if b'<<DONE>>' in buf[-40:]: break
        if b'TRAP' in buf[-80:]: time.sleep(0.5); sys.stdout.write(ser.read(600).decode('utf-8','replace')); break
if b'<<DONE>>' not in buf and b'TRAP' not in buf:
    print(f'\n[STALLED] 最后:{buf[-60:]!r}')
ser.close()
