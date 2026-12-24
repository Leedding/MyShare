package cn.myshare.app;

import android.content.*;
import android.net.wifi.WifiManager;
import cn.myshare.core.LocalIdentity;
import cn.myshare.core.Wire;
import org.json.*;
import java.io.*;
import java.net.*;
import java.util.*;
import static java.nio.charset.StandardCharsets.UTF_8;

final class Peer {
    private static final String KEY_DEVICES="devices_json";
    private static final String KEY_ACTIVE="active_pin";

    static final class Device {
        final String pin;
        final String token;
        final String ip;
        final String name;

        Device(String pin,String token,String ip,String name) {
            this.pin=pin==null?"":pin;
            this.token=token==null?"":token;
            this.ip=ip==null?"":ip;
            this.name=(name==null || name.trim().isEmpty())?defaultName(this.ip):name.trim();
        }

        static String defaultName(String ip) {
            return (ip==null || ip.trim().isEmpty())?"我的设备":"设备 ("+ip.trim()+")";
        }
    }

    static SharedPreferences prefs(Context c) { return c.getSharedPreferences("peer",Context.MODE_PRIVATE); }

    static synchronized List<Device> list(Context c) {
        SharedPreferences p=prefs(c);
        ArrayList<Device> out=new ArrayList<>();
        String raw=p.getString(KEY_DEVICES,"");
        if(!raw.isEmpty()) {
            try {
                JSONArray arr=new JSONArray(raw);
                for(int i=0;i<arr.length();i++) {
                    JSONObject o=arr.optJSONObject(i);
                    if(o==null) continue;
                    String pin=o.optString("pin","");
                    String token=o.optString("token","");
                    String ip=o.optString("ip","");
                    String name=o.optString("name","");
                    if(!pin.isEmpty() && !token.isEmpty()) {
                        out.add(new Device(pin,token,ip,name));
                    }
                }
            } catch(JSONException ignored) {}
        }
        if(out.isEmpty() && p.contains("token") && p.contains("pin")) {
            String pin=p.getString("pin","");
            String token=p.getString("token","");
            String ip=p.getString("ip","");
            if(!pin.isEmpty() && !token.isEmpty()) {
                out.add(new Device(pin,token,ip,"我的 Mac"));
            }
        }
        return out;
    }

    static synchronized Device active(Context c) {
        List<Device> devices=list(c);
        if(devices.isEmpty()) return null;
        String activePin=prefs(c).getString(KEY_ACTIVE,"");
        if(!activePin.isEmpty()) {
            for(Device d:devices) if(d.pin.equals(activePin)) return d;
        }
        return devices.get(0);
    }

    static String ip(Context c) {
        Device d=active(c);
        return d==null?"":d.ip;
    }

    static String activeName(Context c) {
        Device d=active(c);
        return d==null?"设备":d.name;
    }

    static String activePin(Context c) {
        Device d=active(c);
        return d==null?"":d.pin;
    }

    static synchronized Device byPin(Context c,String pin) {
        if(pin==null || pin.isEmpty()) return null;
        for(Device d:list(c)) if(d.pin.equals(pin)) return d;
        return null;
    }

    static boolean paired(Context c) { return active(c)!=null; }

    private static boolean saveLocked(Context c,List<Device> devices,String activePin,Boolean enabled) {
        SharedPreferences.Editor ed=prefs(c).edit();
        if(devices.isEmpty()) {
            ed.remove(KEY_DEVICES).remove(KEY_ACTIVE).remove("pin").remove("token").remove("ip");
            if(enabled!=null) ed.putBoolean("enabled",enabled);
            return ed.commit();
        }
        Device chosen=null;
        for(Device d:devices) if(d.pin.equals(activePin)) { chosen=d; break; }
        if(chosen==null) chosen=devices.get(0);
        JSONArray arr=new JSONArray();
        for(Device d:devices) {
            try {
                JSONObject o=new JSONObject();
                o.put("pin",d.pin);
                o.put("token",d.token);
                o.put("ip",d.ip);
                o.put("name",d.name);
                arr.put(o);
            } catch(JSONException ignored) {}
        }
        ed.putString(KEY_DEVICES,arr.toString())
          .putString(KEY_ACTIVE,chosen.pin)
          .putString("pin",chosen.pin)
          .putString("token",chosen.token)
          .putString("ip",chosen.ip);
        if(enabled!=null) ed.putBoolean("enabled",enabled);
        return ed.commit();
    }

    static synchronized boolean addOrUpdate(Context c,String pin,String token,String ip,String name,boolean setActive) {
        List<Device> devices=new ArrayList<>(list(c));
        String cleanedName=name==null?"":name.trim();
        boolean replaced=false;
        for(int i=0;i<devices.size();i++) {
            Device existing=devices.get(i);
            if(existing.pin.equals(pin)) {
                String finalName=cleanedName.isEmpty()?existing.name:cleanedName;
                devices.set(i,new Device(pin,token,ip,finalName));
                replaced=true;
                break;
            }
        }
        if(!replaced) {
            String fallback=cleanedName.isEmpty()?(devices.isEmpty()?"我的 Mac":Device.defaultName(ip)):cleanedName;
            devices.add(new Device(pin,token,ip,fallback));
        }
        String nextActive=setActive?pin:prefs(c).getString(KEY_ACTIVE,pin);
        return saveLocked(c,devices,nextActive,true);
    }

    static synchronized boolean setActive(Context c,String pin) {
        List<Device> devices=list(c);
        for(Device d:devices) {
            if(d.pin.equals(pin)) return saveLocked(c,devices,pin,null);
        }
        return false;
    }

    static synchronized boolean rename(Context c,String pin,String newName) {
        String trimmed=newName==null?"":newName.trim();
        if(trimmed.isEmpty()) return false;
        List<Device> devices=new ArrayList<>(list(c));
        boolean changed=false;
        for(int i=0;i<devices.size();i++) {
            Device d=devices.get(i);
            if(d.pin.equals(pin)) {
                devices.set(i,new Device(d.pin,d.token,d.ip,trimmed));
                changed=true;
                break;
            }
        }
        if(!changed) return false;
        return saveLocked(c,devices,prefs(c).getString(KEY_ACTIVE,""),null);
    }

    static synchronized void updateIp(Context c,String pin,String nextIp) {
        List<Device> devices=new ArrayList<>(list(c));
        boolean changed=false;
        for(int i=0;i<devices.size();i++) {
            Device d=devices.get(i);
            if(d.pin.equals(pin)) {
                devices.set(i,new Device(d.pin,d.token,nextIp,d.name));
                changed=true;
                break;
            }
        }
        if(changed) saveLocked(c,devices,prefs(c).getString(KEY_ACTIVE,""),null);
    }

    static synchronized boolean remove(Context c,String pin) {
        List<Device> devices=new ArrayList<>(list(c));
        boolean removed=false;
        for(int i=0;i<devices.size();i++) {
            if(devices.get(i).pin.equals(pin)) {
                devices.remove(i);
                removed=true;
                break;
            }
        }
        if(!removed) return false;
        String currentActive=prefs(c).getString(KEY_ACTIVE,"");
        String nextActive=currentActive.equals(pin)?(devices.isEmpty()?"":devices.get(0).pin):currentActive;
        return saveLocked(c,devices,nextActive,devices.isEmpty()?false:null);
    }

    static synchronized void clearAll(Context c) {
        prefs(c).edit().clear().apply();
    }

    static String discover(Context c, String pin) throws IOException {
        String ownPin=LocalIdentity.peekPin(c.getApplicationContext().getFilesDir());
        List<String> found=discoverCandidates(c,pin,ownPin);
        if(found.isEmpty()) throw new IOException("没有发现对方设备，请检查局域网或输入 IP");
        return found.get(0);
    }

    static List<String> discoverCandidates(Context c, String pin, String excludePin) throws IOException {
        WifiManager wifi = (WifiManager)c.getApplicationContext().getSystemService(Context.WIFI_SERVICE);
        WifiManager.MulticastLock lock=wifi==null?null:wifi.createMulticastLock("MyShare:discover");
        LinkedHashSet<String> results=new LinkedHashSet<>();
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
            long windowMs=pin.isEmpty()?1200:1800;
            long end=android.os.SystemClock.elapsedRealtime()+windowMs;
            while(android.os.SystemClock.elapsedRealtime()<end) {
                DatagramPacket p=new DatagramPacket(new byte[128],128);
                socket.setSoTimeout(350);
                try { socket.receive(p); } catch(SocketTimeoutException e) {
                    if(pin.isEmpty() && !results.isEmpty()) break;
                    continue;
                }
                String s=new String(p.getData(),0,p.getLength(),UTF_8);
                if(!Wire.local(p.getAddress()) || !s.startsWith(Wire.HERE+" ")) continue;
                String replyPin=s.substring(Wire.HERE.length()+1).trim();
                if(excludePin!=null && !excludePin.isEmpty() && excludePin.equalsIgnoreCase(replyPin)) continue;
                if(!pin.isEmpty()) {
                    if(pin.equalsIgnoreCase(replyPin)) {
                        results.add(p.getAddress().getHostAddress());
                        break;
                    }
                } else {
                    results.add(p.getAddress().getHostAddress());
                }
            }
            if(results.isEmpty()) throw new IOException("没有发现对方设备，请检查局域网或输入 IP");
            return new ArrayList<>(results);
        } finally { if(lock!=null && lock.isHeld()) lock.release(); }
    }

    static Wire connect(Context c, int mode) throws Exception {
        Device d=active(c);
        if(d==null) throw new IOException("尚未配对设备");
        return connect(c,d.pin,mode);
    }

    static Wire connect(Context c, String pin, int mode) throws Exception {
        Device d=byPin(c,pin);
        if(d==null) throw new IOException("目标设备已不在白名单中");
        String token=d.token, host=d.ip;
        try { return Wire.connect(host,d.pin,mode,token); }
        catch(IOException first) {
            String next=discover(c,d.pin);
            if(next.equals(host)) throw first;
            Wire w=Wire.connect(next,d.pin,mode,token);
            updateIp(c,d.pin,next);
            return w;
        }
    }

    static String error(Exception e) {
        if (e instanceof javax.net.ssl.SSLException) return "无法验证对方设备，请检查地址和配对";
        if (e instanceof SocketTimeoutException) return "连接超时，请检查两端网络";
        if (e instanceof SocketException || e instanceof EOFException) return "连接中断，请检查对方设备是否在线";
        if (e instanceof SecurityException) return "无权读取文件，请重新选择";
        return e.getMessage()==null?"请检查网络和文件权限":e.getMessage();
    }
}
