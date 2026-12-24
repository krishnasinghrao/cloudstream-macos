#!/bin/bash
sw_vers; mkdir -p /tmp/sb && cd /tmp/sb
cat > C.java <<'J'
import java.net.*;
public class C { public static void main(String[] a) throws Exception {
  int p=Integer.parseInt(a[0]);
  for (String h : new String[]{"127.0.0.1","::1"}) {
    try (Socket s=new Socket(Proxy.NO_PROXY)) { s.connect(new InetSocketAddress(InetAddress.getByName(h),p),3000); System.out.println(h+" connected"); }
    catch (Exception e) { System.out.println(h+" "+e); } }
  try (Socket s=new Socket(new Proxy(Proxy.Type.SOCKS,new InetSocketAddress("127.0.0.1",p)))) { s.connect(new InetSocketAddress("1.1.1.1",443),3000); System.out.println("socks connected"); }
  catch (Exception e) { System.out.println("socks "+e); }
}}
J
J=$JAVA_HOME_17_arm64; [ -n "$J" ] || J=$(/usr/libexec/java_home -v 17+); JB=$J/bin/java; $J/bin/javac C.java; $JB -version 2>&1 | head -1
python3 - <<'P' &
import socket,threading,time
s=socket.socket(socket.AF_INET6); s.setsockopt(socket.IPPROTO_IPV6,socket.IPV6_V6ONLY,0); s.bind(("::",45671)); s.listen(50)
threading.Thread(target=lambda:[s.accept() for _ in iter(int,1)],daemon=True).start(); time.sleep(100)
P
sleep 2
D='(deny network-outbound (remote tcp "*:*") (remote udp "*:*"))'
base='(version 1)(allow default)'
run(){ echo "== $1"; sandbox-exec -p "$2" $JB $3 -cp . C 45671; sandbox-exec -p "$2" python3 -c "
import socket
for f,h in((socket.AF_INET,'127.0.0.1'),(socket.AF_INET6,'::1'),(socket.AF_INET6,'::ffff:127.0.0.1')):
  s=socket.socket(f)
  try: s.connect((h,45671)); print('py',h,'connected')
  except Exception as e: print('py',h,e)
"; }
run "app rules" "$base$D(allow network-outbound (remote tcp \"localhost:45671\"))"
run "app rules, IPv4 stack" "$base$D(allow network-outbound (remote tcp \"localhost:45671\"))" -Djava.net.preferIPv4Stack=true
run "app rules + unix lines" "$base$D(allow network-outbound (remote tcp \"localhost:45671\"))(deny network-outbound (remote unix-socket))(allow network-outbound (remote unix-socket (path-literal \"/private/var/run/mDNSResponder\")))"
run "deny default" "(version 1)(deny default)(import \"system.sb\")(allow process*)(allow file*)(allow sysctl*)(allow mach*)(allow ipc*)(allow system-socket)$D(allow network-outbound (remote tcp \"localhost:45671\"))"
run "remote ip localhost" "$base$D(allow network-outbound (remote ip \"localhost:45671\"))"
run "no deny" "$base"
true
