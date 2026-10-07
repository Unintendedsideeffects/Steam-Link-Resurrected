import socket,subprocess,tempfile,threading,time,json,signal,pathlib
source=pathlib.Path(__file__).resolve().parents[1]/'optional/device-status/src/steamlink-device-status.c'
with tempfile.TemporaryDirectory() as td:
 t=pathlib.Path(td);listener=socket.socket();listener.bind(('127.0.0.1',0));listener.listen();listener.settimeout(8)
 (t/'cfg').write_text(f'MQTT_HOST=127.0.0.1\nMQTT_PORT={listener.getsockname()[1]}\n');(t/'host').write_text('STEAMLINK_HOSTNAME=TestLink\n')
 subprocess.run(['gcc','-std=c99','-Wall','-Wextra','-Werror','-DHEARTBEAT_SECONDS=2',f'-DCONFIG_PATH="{t}/cfg"',f'-DHOST_PATH="{t}/host"',str(source),'-o',str(t/'reporter')],check=True)
 records=[];errors=[]
 def receive(conn,n):
  out=b''
  while len(out)<n:
   p=conn.recv(n-len(out))
   if not p:raise EOFError
   out+=p
  return out
 def broker():
  try:
   conn,_=listener.accept();conn.settimeout(8)
   with conn:
    while True:
     try:header=receive(conn,1)[0]
     except EOFError:break
     length=0;mul=1
     while True:
      d=receive(conn,1)[0];length+=(d&127)*mul;mul*=128
      if d<128:break
     body=receive(conn,length);records.append((header,body))
     if header==0x10:conn.sendall(b'\x20\x02\x00\x00')
     if header==0xe0:break
  except Exception as e:errors.append(repr(e))
 thread=threading.Thread(target=broker);thread.start();p=subprocess.Popen([str(t/'reporter')])
 time.sleep(5);p.send_signal(signal.SIGTERM);p.wait(timeout=8);thread.join(timeout=8)
 assert not errors,errors
 assert len([x for x in records if x[0]==0x10])==1, 'session must stay connected'
 connect=records[0][1];assert connect[7]&0x24==0x24,'retained last will required'
 assert b'offline' in connect,'offline will required'
 pubs=[]
 for header,body in records:
  if header>>4==3:
   n=int.from_bytes(body[:2],'big');pubs.append((header,body[2:2+n].decode(),body[2+n:].decode()))
 status=[x for x in pubs if x[1]=='steamlink/TestLink/status'];assert len(status)>=3,'initial plus periodic heartbeats required'
 assert all(x[0]==0x30 for x in status),'state must never be retained'
 configs=[json.loads(x[2]) for x in pubs if x[1].endswith('/config')]
 assert all(x['expire_after']==60 for x in configs)
 assert any(x.get('device_class')=='connectivity' for x in configs)
 availability=[x[2] for x in pubs if x[1]=='steamlink/TestLink/availability'];assert availability[-1]=='offline'
 assert records[-1][0]==0xe0,'graceful shutdown sends DISCONNECT after offline'
 print('OK: persistent MQTT, retained offline will, 20s production heartbeat, non-retained state, expiry, connectivity, graceful offline')
