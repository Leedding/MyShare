package cn.myshare.mac;

import cn.myshare.core.Wire;
import java.io.*;
import java.net.*;
import java.nio.file.*;
import java.util.*;
import java.util.concurrent.*;
import static java.nio.charset.StandardCharsets.UTF_8;

public final class Integration {
    static final String IP="127.0.0.1";
    String pin,token;
    TestServer server;
    static final Wire.Progress progress=(n,t)->{};
    // A minimal phone-side sink; avoid depending on Mac filesystem implementation details.
    static final class Receiver implements Wire.Sink {
        final ByteArrayOutputStream contents=new ByteArrayOutputStream();
        boolean committed;
        public OutputStream open(String name) { return contents; }
        public void commit() { committed=true; }
        public void abort() { throw new AssertionError("unexpected abort"); }
        void verify(Path source) throws IOException {
            check(committed && Arrays.equals(contents.toByteArray(),Files.readAllBytes(source)),"download content");
        }
    }
    static void check(boolean value,String message) {
        if(!value) throw new AssertionError(message);
    }
    interface Action { void run() throws Exception; }
    static void denied(Action a) throws Exception {
        try { a.run(); throw new AssertionError("unexpected authorization"); }
        catch(IOException expected) { System.out.println("Rejected as expected: "+expected.getMessage()); }
    }
    void pair() throws Exception {
        try(Wire w=Wire.connect(IP,null,Wire.PAIR,null)) {
            pin=w.pin;
            w.out.writeUTF("测试手机"); w.out.flush();
            String code=Wire.code(pin,w.in.readUTF());
            w.reply(Wire.OK);
            w.check();
            check(code.equals(server.request("code")),"pair verification codes");
            token=w.in.readUTF();
        }
    }
    void upload(String name,byte[] data,long length) throws Exception {
        try(Wire w=Wire.connect(IP,pin,Wire.UPLOAD,token)) {
            w.send(name,length,new ByteArrayInputStream(data),progress);
        }
    }
    static void discovery() throws Exception {
        try(DatagramSocket d=new DatagramSocket()) {
            d.setSoTimeout(2000);
            byte[] request=Wire.FIND.getBytes(UTF_8);
            d.send(new DatagramPacket(request,request.length,InetAddress.getByName(IP),Wire.PORT));
            DatagramPacket answer=new DatagramPacket(new byte[200],200);
            d.receive(answer);
            check(new String(answer.getData(),0,answer.getLength(),UTF_8).startsWith(Wire.HERE+" "),"discovery");
        }
    }
    void batchTest(TestServer h,Path folder) throws Exception {
        h.request("steps");
        String[] names={"春天 🌷.jpg","empty.txt","sample.bin"};
        int[] lengths={132190,0,897625};
        long total=Arrays.stream(lengths).sum(),offset=0;
        List<String> sources=new ArrayList<>();
        for(int i=0;i<names.length;i++) {
            byte[] data=new byte[lengths[i]];
            new Random(i).nextBytes(data);
            try(Wire w=Wire.connect(IP,pin,Wire.UPLOAD_BATCH,token)) {
                w.send(names[i],data.length,new ByteArrayInputStream(data),
                    new Wire.Batch(i+1,names.length,offset,total),progress);
            }
            Path file=folder.resolve(names[i]);
            check(Arrays.equals(data,Files.readAllBytes(file)),"batch upload content");
            offset+=data.length;
            sources.add(file.toString());
        }
        String steps=h.request("steps");
        for(int i=1;i<=names.length;i++)
            for(String stage:List.of("moving","saving","complete"))
                check(steps.contains("down:"+i+"/3:"+stage),"missing upload stage "+steps);
        try(Wire w=Wire.connect(IP,pin,Wire.WATCH_BATCH,token)) {
            h.request("send "+String.join("\t",sources));
            offset=0;
            for(int i=0;i<names.length;i++) {
                check(w.in.readUnsignedByte()==Wire.FILE,"batch marker");
                Wire.Batch b=w.readBatch();
                check(b.index==i+1 && b.count==3 && b.offset==offset && b.total==total,"batch headers");
                Receiver sink=new Receiver();
                String name=w.receive(sink,progress);
                check(name.equals(names[i]),"order");
                sink.verify(Path.of(sources.get(i)));
                check(h.request("sent").equals(sources.get(i)),"preview path");
                offset+=lengths[i];
            }
            steps=h.request("steps");
            for(int i=1;i<=names.length;i++)
                for(String stage:List.of("moving","saving","complete"))
                    check(steps.contains("up:"+i+"/3:"+stage),"missing download stage "+steps);
            w.timeout(200);
        }
        System.out.println("BIDIRECTIONAL BATCH AND PROGRESS PASSED");
    }
    void textAndFolderTest(TestServer h,Path root) throws Exception {
        String sample="你好 MyShare 🚀\n第二行 https://example.com/?a=1&b=2";
        try(Wire w=Wire.connect(IP,pin,Wire.UPLOAD_TEXT,token)) {
            w.sendText(sample);
        }
        String gotB64=h.request("receivedText");
        String got=new String(Base64.getDecoder().decode(gotB64),UTF_8);
        check(sample.equals(got),"upload text content");

        Path dir=Files.createDirectory(root.resolve("相册目录"));
        Files.writeString(dir.resolve("readme.txt"),"folder payload",UTF_8);
        try(Wire w=Wire.connect(IP,pin,Wire.WATCH_V2,token)) {
            String outbound="来自 Mac 的剪贴板 🍎\n多行内容";
            h.request("text "+Base64.getEncoder().encodeToString(outbound.getBytes(UTF_8)));
            check(w.in.readUnsignedByte()==Wire.TEXT,"text marker");
            check(outbound.equals(w.receiveText()),"download text content");
            String sentB64=h.request("sentText");
            check(outbound.equals(new String(Base64.getDecoder().decode(sentB64),UTF_8)),"sent text echo");

            h.request("send "+dir);
            check(w.in.readUnsignedByte()==Wire.FILE,"folder zip marker");
            Wire.Batch b=w.readBatch();
            check(b.index==1 && b.count==1,"folder zip batch");
            Receiver sink=new Receiver();
            String zipName=w.receive(sink,progress);
            check(zipName.equals("相册目录.zip"),"folder zip name: "+zipName);
            byte[] zipBytes=sink.contents.toByteArray();
            check(sink.committed && zipBytes.length>30 && zipBytes[0]=='P' && zipBytes[1]=='K',"valid zip archive");
            check(h.request("sent").equals(dir.toString()),"folder sent source path");
            w.timeout(200);
        }
        System.out.println("TEXT TRANSFER AND FOLDER ZIP PASSED");
    }
    void test() throws Exception {
        Path root=Files.createTempDirectory(Path.of(".build"),"test-").toAbsolutePath();
        Path config=root.resolve("cfg"), folder=root.resolve("mac"), phone=root.resolve("phone");

        try(TestServer h=new TestServer(config,folder)) {
            server=h;
            denied(this::pair);
            h.request("pair");
            discovery();
            denied(this::pair);
            h.request("approve");
            pair();
            denied(this::pair);
            denied(()->Wire.connect(IP,pin,Wire.UPLOAD,Wire.random(32)));
            denied(()->Wire.connect(IP,Wire.random(32),Wire.UPLOAD,token));
        }
        try(TestServer h=new TestServer(config,folder)) {
            server=h;
            check(h.request("name").equals("测试手机"),"identity after restart");
            byte[] data=new byte[20*1024*1024+567];
            new Random(44).nextBytes(data);
            String name="照片 🌲.jpg";
            upload(name,data,data.length);
            check(folder.resolve(name).equals(Path.of(h.request("received"))),"received preview path");
            upload(name,new byte[0],-1);
            check(folder.resolve("照片 🌲 (1).jpg").equals(Path.of(h.request("received"))),"renamed preview path");
            check(Arrays.equals(data,Files.readAllBytes(folder.resolve(name))),"upload content");
            check(Files.size(folder.resolve("照片 🌲 (1).jpg"))==0,"duplicate name");
            upload("../../escape",new byte[]{7},-1);
            check(!Files.exists(root.resolve("escape")),"unsafe filename");
            denied(()->upload("truncated",new byte[]{1},70));
            try(Wire w=Wire.connect(IP,pin,Wire.UPLOAD,token)) {
                w.out.writeByte(Wire.FILE); w.out.writeUTF("aborted"); w.out.writeLong(-1);
                w.out.writeInt(128); w.out.writeByte(2); w.out.flush();
            }
            Thread.sleep(250);
            try(var files=Files.list(folder)) { check(files.count()==3,"partial file cleanup"); }
            batchTest(h,folder);
            textAndFolderTest(h,root);
            try(Wire w=Wire.connect(IP,pin,Wire.WATCH,token)) {
                Path source=folder.resolve(name);
                h.request("send "+source+"\t"+source);
                for(int i=0;i<2;i++) {
                    check(w.in.readUnsignedByte()==Wire.FILE,"download marker");
                    Receiver sink=new Receiver();
                    w.receive(sink,progress);
                    sink.verify(source);
                    check(source.equals(Path.of(h.request("sent"))),"sent preview source");
                }
                long start=System.nanoTime();
                h.request("revoke");
                check(System.nanoTime()-start<1_000_000_000L,"revocation must return within 1 second");
                check(h.request("connected").equals("false"),"revocation");
                denied(()->Wire.connect(IP,pin,Wire.WATCH,token));
            }
        }
        // Reproduce the old Java app's on-disk pairing, independently of the Swift implementation.
        Path legacy=Files.createDirectory(root.resolve("old"));
        Path store=legacy.resolve("identity.p12");
        Process keytool=new ProcessBuilder(System.getProperty("java.home")+"/bin/keytool","-genkeypair",
            "-alias","myshare","-keyalg","EC","-groupname","secp256r1","-validity","3650","-dname","CN=MyShare",
            "-storetype","PKCS12","-keystore",store.toString(),"-storepass","MyShareLocal").start();
        check(keytool.waitFor()==0,"legacy certificate");
        byte[] identity=Files.readAllBytes(store);
        java.security.KeyStore ks=java.security.KeyStore.getInstance(store.toFile(),"MyShareLocal".toCharArray());
        pin=Wire.fingerprint((java.security.cert.X509Certificate)ks.getCertificate("myshare"));
        token=Wire.random(32);
        String phoneText=token+"\n测试手机\n";
        Files.writeString(legacy.resolve("phone"),phoneText);
        try(TestServer h=new TestServer(legacy,folder);
            Wire w=Wire.connect(IP,pin,Wire.WATCH,token)) {
            check(h.request("connected").equals("true"),"legacy automatic sign-in");
            upload("existing.txt",new byte[]{1,2,3},3);
            check(Files.size(folder.resolve("existing.txt"))==3,"legacy upload");
            check(Arrays.equals(identity,Files.readAllBytes(store)) &&
                Files.readString(legacy.resolve("phone")).equals(phoneText),"existing credentials changed");
            System.out.println("LEGACY PAIRING PASSED");
            w.timeout(30000);
            check(w.in.readUnsignedByte()==Wire.PING,"idle connection heartbeat");
            w.reply(Wire.OK);
            Path source=folder.resolve("existing.txt");
            h.request("send "+source+"\t"+source);
            for(int i=0;i<2;i++) {
                check(w.in.readUnsignedByte()==Wire.FILE,"delivery after heartbeat");
                Receiver sink=new Receiver();
                w.receive(sink,progress);
                sink.verify(source);
            }
            w.timeout(200);
            System.out.println("KEEPALIVE AND DELIVERY PASSED");
        }
        try(var paths=Files.walk(root)) {
            for(Path path:paths.sorted(Comparator.reverseOrder()).toList()) Files.delete(path);
        }
        System.out.println("ALL PASSED");
    }
    public static void main(String[] args) throws Exception { new Integration().test(); }
}
