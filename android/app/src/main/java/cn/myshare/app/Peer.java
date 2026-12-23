package cn.myshare.app;

import android.content.*;
import android.net.wifi.WifiManager;
import cn.myshare.core.Wire;
import java.io.*;
import java.net.*;
import java.util.*;
import static java.nio.charset.StandardCharsets.UTF_8;

final class Peer {
    static SharedPreferences prefs(Context c) { return c.getSharedPreferences("peer",Context.MODE_PRIVATE); }
    static String ip(Context c) { return prefs(c).getString("ip",""); }
    static boolean paired(Context c) { return prefs(c).contains("token"); }

    static String discover(Context c, String pin) throws IOException {
        WifiManager wifi = (WifiManager)c.getApplicationContext().getSystemService(Context.WIFI_SERVICE);
        WifiManager.MulticastLock lock=wifi==null?null:wifi.createMulticastLock("MyShare:discover");
        try(DatagramSocket socket=new DatagramSocket()) {
            if(lock!=null) lock.acquire();
            socket.setBroadcast(true);
            Set<InetAddress> targets=new LinkedHashSet<>();
            targets.add(InetAddress.getByName("255.255.255.255"));
            Enumeration<NetworkInterface> interfaces=NetworkInterface.getNetworkInterfaces();
            while(interfaces!=null && interfaces.hasMoreElements()) {
                NetworkInterface net=interfaces.nextElement();
                if (!net.isUp() || net.isLoopback()) continue;
                for(InterfaceAddress a:net.getInterfaceAddresses())
                    if(a.getBroadcast()!=null && Wire.local(a.getAddress())) targets.add(a.getBroadcast());
            }
            byte[] request=Wire.FIND.getBytes(UTF_8);
            for(InetAddress target:targets) try {
                socket.send(new DatagramPacket(request,request.length,target,Wire.PORT));
            } catch(IOException ignored) {}
            long end=android.os.SystemClock.elapsedRealtime()+1800;
            while(android.os.SystemClock.elapsedRealtime()<end) {
                DatagramPacket p=new DatagramPacket(new byte[128],128);
                socket.setSoTimeout(400);
                try { socket.receive(p); } catch(SocketTimeoutException e) { continue; }
                String s=new String(p.getData(),0,p.getLength(),UTF_8);
                if(Wire.local(p.getAddress()) && s.startsWith(Wire.HERE+" ") &&
                        (pin.isEmpty() || s.equals(Wire.HERE+" "+pin))) return p.getAddress().getHostAddress();
            }
            throw new IOException("没有发现 Mac，请检查局域网或输入 IP");
        } finally { if(lock!=null && lock.isHeld()) lock.release(); }
    }

    static Wire connect(Context c, int mode) throws Exception {
        SharedPreferences p=prefs(c);
        String pin=p.getString("pin",""), token=p.getString("token",""), host=ip(c);
        try { return Wire.connect(host,pin,mode,token); }
        catch(IOException first) {
            String next=discover(c,pin);
            if(next.equals(host)) throw first;
            Wire w=Wire.connect(next,pin,mode,token);
            if(pin.equals(p.getString("pin",""))) p.edit().putString("ip",next).apply();
            return w;
        }
    }

    static String error(Exception e) {
        if (e instanceof javax.net.ssl.SSLException) return "无法验证 Mac，请检查地址和配对";
        if (e instanceof SocketTimeoutException) return "连接超时，请检查两端网络";
        if (e instanceof SocketException || e instanceof EOFException) return "连接中断，请检查 Mac 是否在线";
        if (e instanceof SecurityException) return "无权读取文件，请重新选择";
        return e.getMessage()==null?"请检查网络和文件权限":e.getMessage();
    }
}
