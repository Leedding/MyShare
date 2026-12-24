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
    String pairDevice(String deviceName) throws Exception {
        try(Wire w=Wire.connect(IP,null,Wire.PAIR,null)) {
            pin=w.pin;
            w.out.writeUTF(deviceName); w.out.flush();
            String code=Wire.code(pin,w.in.readUTF());
            w.reply(Wire.OK);
            w.check();
            check(code.equals(server.request("code")),"pair verification codes");
            return w.in.readUTF();
        }
    }
    void pair() throws Exception {
        token=pairDevice("测试手机");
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
    void offlineQueueTest(TestServer h,Path root) throws Exception {
        // Offline pending queue + auto-resume when phone reconnects
        check(h.request("connected").equals("false"),"expected offline before staging");
        Path stagedFile=root.resolve("离线暂存.txt");
        Files.writeString(stagedFile,"offline queued payload",UTF_8);
        String stagedText="离线暂存文本消息";
        h.request("send "+stagedFile);
        h.request("text "+Base64.getEncoder().encodeToString(stagedText.getBytes(UTF_8)));
        check(h.request("pending").equals("2"),"pending count should be 2");
        try(Wire w=Wire.connect(IP,pin,Wire.WATCH_V2,token)) {
            check(w.in.readUnsignedByte()==Wire.FILE,"staged file marker");
            Wire.Batch b=w.readBatch();
            check(b.index==1 && b.count==1,"staged file batch");
            Receiver sink=new Receiver();
            String fname=w.receive(sink,progress);
            check(fname.equals("离线暂存.txt"),"staged file name");
            sink.verify(stagedFile);
            check(h.request("sent").equals(stagedFile.toString()),"staged file sent event");
            check(w.in.readUnsignedByte()==Wire.TEXT,"staged text marker");
            check(stagedText.equals(w.receiveText()),"staged text content");
            String sentB64=h.request("sentText");
            check(stagedText.equals(new String(Base64.getDecoder().decode(sentB64),UTF_8)),"staged text echo");
            check(h.request("pending").equals("0"),"pending count drained");
            w.timeout(200);
        }
        // Offline pending queue + auto-resume after sudden disconnect (250ms broken pipe race)
        Path pipeFile=root.resolve("断网续发.txt");
        Files.writeString(pipeFile,"auto-requeue after sudden disconnect",UTF_8);
        String pipeText="断网续发文本";
        Wire dropped=Wire.connect(IP,pin,Wire.WATCH_V2,token);
        dropped.close();
        Thread.sleep(250);
        h.request("send "+pipeFile);
        h.request("text "+Base64.getEncoder().encodeToString(pipeText.getBytes(UTF_8)));
        boolean requeued=false;
        for(int attempt=0;attempt<50;attempt++) {
            if(h.request("connected").equals("false") && h.request("pending").equals("2")) {
                requeued=true;
                break;
            }
            Thread.sleep(50);
        }
        check(requeued,"sudden disconnect should transition offline and requeue both items");
        try(Wire w=Wire.connect(IP,pin,Wire.WATCH_V2,token)) {
            check(w.in.readUnsignedByte()==Wire.FILE,"requeued file marker");
            Wire.Batch b=w.readBatch();
            check(b.index==1 && b.count==1,"requeued file batch");
            Receiver sink=new Receiver();
            String fname=w.receive(sink,progress);
            check(fname.equals("断网续发.txt"),"requeued file name");
            sink.verify(pipeFile);
            check(h.request("sent").equals(pipeFile.toString()),"requeued file sent event");
            check(w.in.readUnsignedByte()==Wire.TEXT,"requeued text marker");
            check(pipeText.equals(w.receiveText()),"requeued text content");
            String sentB64=h.request("sentText");
            check(pipeText.equals(new String(Base64.getDecoder().decode(sentB64),UTF_8)),"requeued text echo");
            check(h.request("pending").equals("0"),"requeued pending drained");
            w.timeout(200);
        }
        System.out.println("OFFLINE QUEUE AND AUTO-RESUME PASSED");
    }
    private Wire watchPhone() throws Exception {
        Wire w=Wire.connect(IP,pin,Wire.WATCH_V2,token);
        w.timeout(5000);
        return w;
    }

    private void queueText(String text) throws IOException {
        server.request("text "+Base64.getEncoder().encodeToString(text.getBytes(UTF_8)));
    }

    private void expectText(Wire w,String expected) throws IOException {
        check(w.in.readUnsignedByte()==Wire.TEXT && expected.equals(w.receiveText()),"expected text: "+expected);
        check(expected.equals(new String(Base64.getDecoder().decode(server.request("sentText")),UTF_8)),
                "unexpected or missing text completion: "+expected);
    }

    private void readWithoutAck(Wire w,Path file,int index,int count) throws IOException {
        check(w.in.readUnsignedByte()==Wire.FILE,"expected file "+file);
        Wire.Batch batch=w.readBatch();
        check(batch.index==index && batch.count==count,"original batch boundary lost");
        check(w.in.readUTF().equals(file.getFileName().toString()),"unexpected file");
        check(w.in.readLong()==Files.size(file),"unexpected size");
        for(int n;(n=w.in.readInt())!=0;) w.in.skipNBytes(n);
    }

    void queueHandoffTest(Path root) throws Exception {
        // Pause after the offline list has been claimed but before packaging starts.
        // A second and third watch must be able to connect while that worker is busy.
        Path dir=Files.createDirectory(root.resolve("重连文件夹"));
        Files.writeString(dir.resolve("note.txt"),"queued before reconnect");
        server.request("send "+dir);
        queueText("离线消息");
        server.request("pausePreparation");
        try(Wire first=watchPhone()) {
            check(server.request("awaitPreparation").equals("OK"),"preparation did not start");
            try(Wire second=watchPhone(); Wire current=watchPhone()) {
                queueText("重连后新增");
                server.request("resumePreparation");
                check(current.in.readUnsignedByte()==Wire.FILE,"staged ZIP must precede new sends");
                current.readBatch();
                Receiver zip=new Receiver();
                check(current.receive(zip,progress).equals("重连文件夹.zip") && zip.committed,"staged ZIP lost");
                check(server.request("sent").equals(dir.toString()),"wrong folder completion");
                expectText(current,"离线消息");
                expectText(current,"重连后新增");

                queueText("未确认");
                queueText("排队中");
                check(current.in.readUnsignedByte()==Wire.TEXT,"missing unacked text");
                check("未确认".equals(new String(current.in.readNBytes(current.in.readInt()),UTF_8)),"wrong head");
                try(Wire fresh=watchPhone()) {
                    queueText("新连接");
                    expectText(fresh,"未确认");
                    expectText(fresh,"排队中");
                    expectText(fresh,"新连接");
                    check(server.request("pending").equals("0"),"stuck after rapid reconnect");
                }
            }
        } finally {
            server.request("resumePreparation");
        }
        System.out.println("MAC RAPID RECONNECT AND STAGED ZIP PASSED");
    }

    void rejectionIsolationTest(Path root) throws Exception {
        Path a=Files.writeString(root.resolve("refused.txt"),"a");
        Path b=Files.writeString(root.resolve("same-batch.txt"),"b");
        Path c=Files.writeString(root.resolve("independent.txt"),"c");
        try(Wire old=watchPhone()) {
            server.request("send "+a+"\t"+b);
            readWithoutAck(old,a,1,2);
            server.request("send "+c);
            queueText("拒收后的独立消息");
            // Lose the connection before the ACK, leaving adjacent file batches.
        }
        for(int i=0;i<100 && !server.request("pending").equals("4");i++) Thread.sleep(30);
        check(server.request("pending").equals("4"),"disconnect lost queued items");
        try(Wire w=watchPhone()) {
            readWithoutAck(w,a,1,2);
            w.reply(Wire.ERROR);
            String failed=server.request("failedBatch");
            check(failed.equals(token.substring(0,16)+"|"+a+"\t"+b),"wrong rejected batch: "+failed);
        }
        try(Wire fresh=watchPhone()) {
            queueText("拒收后新增");
            check(fresh.in.readUnsignedByte()==Wire.FILE,"independent file missing");
            check(fresh.readBatch().count==1,"independent batch merged");
            Receiver sink=new Receiver();
            check(fresh.receive(sink,progress).equals(c.getFileName().toString()),"replayed rejected file");
            sink.verify(c);
            check(server.request("sent").equals(c.toString()),"independent file completion");
            expectText(fresh,"拒收后的独立消息");
            expectText(fresh,"拒收后新增");
            check(server.request("pending").equals("0"),"queue stuck after rejection");
        }
        System.out.println("MAC REJECTION ISOLATION PASSED");
    }

    void multiDeviceTest(TestServer h,Path root,Path folder) throws Exception {
        // Multi-device whitelist: add second phone, verify per-device retry isolation, revoke in-flight upload
        String firstId=token.substring(0,16);
        h.request("pair");
        h.request("approve");
        String token2=pairDevice("备用手机");
        String secondId=token2.substring(0,16);
        check(h.request("name").equals("备用手机"),"new device becomes active");
        String devices=h.request("devices");
        check(devices.contains(firstId+":测试手机") && devices.contains(secondId+":备用手机"),"both devices in whitelist: "+devices);

        // Both phones can upload independently
        try(Wire w=Wire.connect(IP,pin,Wire.UPLOAD,token2)) {
            w.send("from-phone2.txt",3,new ByteArrayInputStream(new byte[]{4,5,6}),progress);
        }
        check(Arrays.equals(new byte[]{4,5,6},Files.readAllBytes(folder.resolve("from-phone2.txt"))),"phone2 upload");

        // Switch active to Phone 1; simulate Phone 1 rejecting a save -> failedBatch tagged with firstId.
        // Switching active to Phone 2 and retrying with targetPhoneId=firstId must NOT deliver to Phone 2!
        h.request("select "+firstId);
        Path retryFile=root.resolve("定向重试.txt");
        Files.writeString(retryFile,"retry strictly to phone 1",UTF_8);
        try(Wire w1=Wire.connect(IP,pin,Wire.WATCH_V2,token);
            Wire w2=Wire.connect(IP,pin,Wire.WATCH_V2,token2)) {
            h.request("send "+retryFile);
            check(w1.in.readUnsignedByte()==Wire.FILE,"phone1 file marker");
            w1.readBatch();
            // Drain file frames on phone 1 and reply Wire.ERROR (disk full / peer rejected)
            w1.in.readUTF();
            w1.in.readLong();
            while(true) {
                int len=w1.in.readInt();
                if(len==0) break;
                w1.in.readFully(new byte[len]);
            }
            w1.reply(Wire.ERROR);
            String failed=h.request("failedBatch");
            check(failed.equals(firstId+"|"+retryFile),"failedBatch must carry target phoneId: "+failed);

            // Switch active device to Phone 2, then retry explicitly targeting firstId
            h.request("select "+secondId);
            check(h.request("name").equals("备用手机"),"active is now phone 2");
            h.request("sendTo "+firstId+"\t"+retryFile);

            // Phone 2 must NOT receive Phone 1's retried file
            w2.timeout(250);
            boolean phone2GotData=false;
            try { w2.in.readUnsignedByte(); phone2GotData=true; } catch(SocketTimeoutException expected) {}
            check(!phone2GotData,"phone 2 must not receive phone 1's retried file");
        }
        // Phone 1 reconnects and receives its targeted retry
        try(Wire w1Again=Wire.connect(IP,pin,Wire.WATCH_V2,token)) {
            check(w1Again.in.readUnsignedByte()==Wire.FILE,"phone1 retry delivery marker");
            w1Again.readBatch();
            Receiver sink=new Receiver();
            check(w1Again.receive(sink,progress).equals("定向重试.txt"),"phone1 retry file name");
            sink.verify(retryFile);
            check(h.request("sent").equals(retryFile.toString()),"phone1 retry sent event");
            w1Again.timeout(200);
        }

        // Removing a whitelisted device must abort its in-flight upload and never save the file
        byte[] inflightPayload=new byte[256*1024];
        new Random(99).nextBytes(inflightPayload);
        try(Wire wInflight=Wire.connect(IP,pin,Wire.UPLOAD,token2)) {
            wInflight.out.writeByte(Wire.FILE);
            wInflight.out.writeUTF("revoked-inflight.bin");
            wInflight.out.writeLong(inflightPayload.length);
            wInflight.out.writeInt(32768);
            wInflight.out.write(inflightPayload,0,32768);
            wInflight.out.flush();
            Thread.sleep(150);

            // Revoke phone 2 while upload is halfway through
            h.request("remove "+secondId);
            boolean uploadFailed=false;
            try {
                for(int off=32768;off<inflightPayload.length;off+=32768) {
                    int n=Math.min(32768,inflightPayload.length-off);
                    wInflight.out.writeInt(n);
                    wInflight.out.write(inflightPayload,off,n);
                }
                wInflight.out.writeInt(0);
                wInflight.out.flush();
                wInflight.check();
            } catch(IOException expected) {
                uploadFailed=true;
            }
            check(uploadFailed,"in-flight upload from removed device must fail");
        }
        Thread.sleep(150);
        check(!Files.exists(folder.resolve("revoked-inflight.bin")),"removed device's in-flight file must not be saved");

        denied(()->Wire.connect(IP,pin,Wire.UPLOAD,token2));
        check(h.request("name").equals("测试手机"),"first device still paired");
        System.out.println("MULTI-DEVICE WHITELIST PASSED");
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
            queueHandoffTest(root);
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
            offlineQueueTest(h,root);
            rejectionIsolationTest(root);
            batchTest(h,folder);
            textAndFolderTest(h,root);
            multiDeviceTest(h,root,folder);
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
