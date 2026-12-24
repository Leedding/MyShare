import cn.myshare.core.LocalIdentity;
import cn.myshare.core.MobileHost;
import cn.myshare.core.Wire;
import java.io.*;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.util.*;
import java.util.concurrent.*;

public final class TestMobileHost {
    private static void check(boolean cond, String msg) {
        if (!cond) throw new AssertionError("ASSERTION FAILED: " + msg);
    }

    private static boolean waitUntil(long timeoutMs, Callable<Boolean> pred) throws Exception {
        long end = System.currentTimeMillis() + timeoutMs;
        while (System.currentTimeMillis() < end) {
            if (Boolean.TRUE.equals(pred.call())) return true;
            Thread.sleep(30);
        }
        return Boolean.TRUE.equals(pred.call());
    }

    private static final class FolderSink implements MobileHost.ReceiveSink {
        private final File dir;
        private File temp, dest;
        FolderSink(File dir) { this.dir = dir; }
        public OutputStream open(String name) throws IOException {
            dir.mkdirs();
            temp = new File(dir, ".part-" + UUID.randomUUID());
            dest = new File(dir, name);
            return new FileOutputStream(temp);
        }
        public void commit() throws IOException {
            if (!temp.renameTo(dest)) throw new IOException("rename failed");
        }
        public void abort() { if (temp != null) temp.delete(); }
        public String savedTag() { return dest == null ? null : dest.getAbsolutePath(); }
        public String savedMime() { return "application/octet-stream"; }
    }

    private static MobileHost.SendSource fileSource(File f) {
        return new MobileHost.SendSource() {
            public String name() { return f.getName(); }
            public long length() { return f.length(); }
            public InputStream open() throws IOException { return new FileInputStream(f); }
            public String tag() { return f.getAbsolutePath(); }
            public String mimeType() { return "application/octet-stream"; }
        };
    }

    private static final class TestCallbacks implements MobileHost.Callbacks {
        final File inbox;
        final List<String> receivedTexts = Collections.synchronizedList(new ArrayList<>());
        final List<String> receivedFiles = Collections.synchronizedList(new ArrayList<>());
        final List<String> sentFiles = Collections.synchronizedList(new ArrayList<>());
        final List<String> sentTexts = Collections.synchronizedList(new ArrayList<>());
        volatile boolean autoApprove = true;
        volatile String lastCode = "";

        TestCallbacks(File inbox) { this.inbox = inbox; }
        public MobileHost.ReceiveSink createReceiveSink() { return new FolderSink(inbox); }
        public void onStateChanged() {}
        public void onEvent(String message) {}
        public void onFileReceived(String phoneName, String name, long bytes, String savedTag, String mimeType, Wire.Batch batch) {
            receivedFiles.add(name);
        }
        public void onFileSent(String phoneName, String name, long bytes, String sourceTag, String mimeType, Wire.Batch batch) {
            sentFiles.add(name);
        }
        public void onTextReceived(String phoneName, String text) { receivedTexts.add(text); }
        public void onTextSent(String phoneName, String text) { sentTexts.add(text); }
        public Wire.Progress createProgress(boolean outgoing, Wire.Batch batch, String initialName) {
            return (bytes, total) -> {};
        }
        public void onProgressComplete(boolean outgoing, Wire.Progress meter, boolean success) {}
        public void requestApproval(String deviceName, String code, CompletableFuture<Boolean> decision) {
            lastCode = code;
            decision.complete(autoApprove);
        }
        public void onTransferActivity(boolean active) {}
    }

    private static String udpDiscover(int port) throws IOException {
        try (DatagramSocket s = new DatagramSocket()) {
            s.setSoTimeout(1500);
            byte[] q = Wire.FIND.getBytes(StandardCharsets.UTF_8);
            s.send(new DatagramPacket(q, q.length, InetAddress.getByName("127.0.0.1"), port));
            DatagramPacket p = new DatagramPacket(new byte[256], 256);
            s.receive(p);
            return new String(p.getData(), 0, p.getLength(), StandardCharsets.UTF_8);
        }
    }

    private static void runSelfTest() throws Exception {
        Path root = Files.createTempDirectory("myshare-mobilehost-test-");
        File hostCfg = root.resolve("host-cfg").toFile();
        File hostInbox = root.resolve("host-inbox").toFile();
        File clientInbox = root.resolve("client-inbox").toFile();
        int port = 45869;

        TestCallbacks cb = new TestCallbacks(hostInbox);
        MobileHost host = new MobileHost(hostCfg, port, true, cb);
        host.start();
        try {
            // 1. Identity persistence & reload pin stability
            String firstPin = host.pin();
            check(firstPin.matches("[0-9A-F]{64}"), "Host pin is 64-hex: " + firstPin);
            check(LocalIdentity.peekPin(hostCfg).equals(firstPin), "peekPin matches");

            // 2. UDP discovery responds when pairing open
            host.setPairing(true);
            String discReply = udpDiscover(port);
            check(discReply.equals(Wire.HERE + " " + firstPin), "Discovery reply matches pin: " + discReply);

            // 3. Pair Android client <-> Android MobileHost
            String token;
            try (Wire w = Wire.connect("127.0.0.1", port, null, Wire.PAIR, null)) {
                check(w.pin.equals(firstPin), "TLS leaf pin matches");
                w.out.writeUTF("Xiaomi 14");
                w.out.flush();
                String nonce = w.in.readUTF();
                check(waitUntil(2000, () -> !cb.lastCode.isEmpty()), "Host invoked approval callback");
                check(Wire.code(w.pin, nonce).equals(cb.lastCode), "Pair verification codes match");
                w.reply(Wire.OK);
                w.check();
                token = w.in.readUTF();
                check(token.matches("[0-9A-F]{64}"), "Issued 64-hex token");
            }
            check(host.status().devices.size() == 1, "1 phone in host whitelist");

            // 4. Open WATCH_V2 client channel + verify online
            List<String> clientReceivedTexts = Collections.synchronizedList(new ArrayList<>());
            List<String> clientReceivedFiles = Collections.synchronizedList(new ArrayList<>());
            Wire watchWire = Wire.connect("127.0.0.1", port, firstPin, Wire.WATCH_V2, token);
            Thread watchReader = new Thread(() -> {
                try {
                    while (true) {
                        int code = watchWire.in.readUnsignedByte();
                        if (code == Wire.PING) watchWire.reply(Wire.OK);
                        else if (code == Wire.FILE) {
                            watchWire.readBatch();
                            String name = watchWire.receive(new FolderSink(clientInbox), (b, t) -> {});
                            clientReceivedFiles.add(name);
                        } else if (code == Wire.TEXT) {
                            clientReceivedTexts.add(watchWire.receiveText());
                        }
                    }
                } catch (IOException ignored) {}
            });
            watchReader.setDaemon(true);
            watchReader.start();
            check(waitUntil(3000, () -> host.status().online), "MobileHost sees client online");

            // 5. Client -> MobileHost file + text
            File upFile = root.resolve("手机A照片 📷.bin").toFile();
            byte[] upBytes = new byte[192 * 1024 + 77];
            for (int i = 0; i < upBytes.length; i++) upBytes[i] = (byte) ((i * 29) & 0xFF);
            Files.write(upFile.toPath(), upBytes);

            try (Wire w = Wire.connect("127.0.0.1", port, firstPin, Wire.UPLOAD_BATCH, token);
                 InputStream in = new FileInputStream(upFile)) {
                w.send(upFile.getName(), upFile.length(), in, new Wire.Batch(1, 1, 0, upFile.length()), (b, t) -> {});
            }
            check(waitUntil(4000, () -> cb.receivedFiles.contains("手机A照片 📷.bin")), "Host received file");
            check(Arrays.equals(Files.readAllBytes(new File(hostInbox, "手机A照片 📷.bin").toPath()), upBytes),
                    "Client -> Host bytes match");

            try (Wire w = Wire.connect("127.0.0.1", port, firstPin, Wire.UPLOAD_TEXT, token)) {
                w.sendText("安卓A发来的文本 🚀");
            }
            check(waitUntil(3000, () -> cb.receivedTexts.contains("安卓A发来的文本 🚀")), "Host received text");

            // 6. MobileHost -> Client file + text
            File downFile = root.resolve("手机B回传 📄.txt").toFile();
            byte[] downBytes = "Hello from Android MobileHost!".getBytes(StandardCharsets.UTF_8);
            Files.write(downFile.toPath(), downBytes);
            check(!host.enqueueFiles(Collections.singletonList(fileSource(downFile)), null), "Immediate send when online");
            check(waitUntil(4000, () -> clientReceivedFiles.contains("手机B回传 📄.txt")), "Client received file");
            check(Arrays.equals(Files.readAllBytes(new File(clientInbox, "手机B回传 📄.txt").toPath()), downBytes),
                    "Host -> Client bytes match");

            check(!host.sendText("安卓B发来的回复 🎉", null), "Immediate text send when online");
            check(waitUntil(3000, () -> clientReceivedTexts.contains("安卓B发来的回复 🎉")), "Client received text");

            // 7. Sudden disconnect auto-requeue + offline pending queue + auto-resume
            watchWire.close();
            Thread.sleep(250);
            // Send right after sudden disconnect (before 20s PING): must auto-requeue cleanly
            host.sendText("断线续发消息", null);
            check(waitUntil(4000, () -> !host.status().online && host.status().pendingCount == 1),
                    "Sudden disconnect auto-requeued pending item");
            // Also stage another item while known offline
            check(host.sendText("离线暂存消息", null), "Queued while offline");
            check(host.status().pendingCount == 2, "Pending count == 2");

            Wire watchWire2 = Wire.connect("127.0.0.1", port, firstPin, Wire.WATCH_V2, token);
            Thread watchReader2 = new Thread(() -> {
                try {
                    while (true) {
                        int code = watchWire2.in.readUnsignedByte();
                        if (code == Wire.PING) watchWire2.reply(Wire.OK);
                        else if (code == Wire.TEXT) clientReceivedTexts.add(watchWire2.receiveText());
                    }
                } catch (IOException ignored) {}
            });
            watchReader2.setDaemon(true);
            watchReader2.start();
            check(waitUntil(4000, () -> clientReceivedTexts.contains("断线续发消息")
                    && clientReceivedTexts.contains("离线暂存消息")), "Offline pending auto-resumed");
            check(host.status().pendingCount == 0, "Pending count drained");

            // 8. Regression for Bug #2: Fast reconnect while msg1 is unacked in-flight & msg2 is queued
            // Open a stalled watch socket (does NOT read/ACK msg1)
            Wire stalledWatch = Wire.connect("127.0.0.1", port, firstPin, Wire.WATCH_V2, token);
            watchWire2.close();
            Thread.sleep(150);
            host.sendText("快速重连消息1", null);
            host.sendText("快速重连消息2", null);
            Thread.sleep(150); // msg1 is in-flight unacked on stalledWatch; msg2 is queued in old.items

            // Same phone quickly establishes a new WATCH_V2 connection while stalledWatch is still open
            List<String> reconnectReceived = Collections.synchronizedList(new ArrayList<>());
            Wire fastReconnectWatch = Wire.connect("127.0.0.1", port, firstPin, Wire.WATCH_V2, token);
            Thread fastReader = new Thread(() -> {
                try {
                    while (true) {
                        int code = fastReconnectWatch.in.readUnsignedByte();
                        if (code == Wire.PING) fastReconnectWatch.reply(Wire.OK);
                        else if (code == Wire.TEXT) reconnectReceived.add(fastReconnectWatch.receiveText());
                    }
                } catch (IOException ignored) {}
            });
            fastReader.setDaemon(true);
            fastReader.start();
            host.sendText("快速重连消息3", null);
            check(waitUntil(5000, () -> reconnectReceived.contains("快速重连消息1")
                    && reconnectReceived.contains("快速重连消息2")
                    && reconnectReceived.contains("快速重连消息3")),
                    "Fast reconnect preserved in-flight & queued tasks: " + reconnectReceived);
            check(reconnectReceived.indexOf("快速重连消息1") < reconnectReceived.indexOf("快速重连消息2"),
                    "Fast reconnect preserved FIFO order: " + reconnectReceived);
            stalledWatch.close();

            // 9. Regression for Bug #1: Switching active phone while send is queued must not misroute
            host.setPairing(true);
            String tokenB;
            try (Wire w = Wire.connect("127.0.0.1", port, null, Wire.PAIR, null)) {
                w.out.writeUTF("Phone B");
                w.out.flush();
                w.in.readUTF();
                w.reply(Wire.OK);
                w.check();
                tokenB = w.in.readUTF();
            }
            check(host.status().devices.size() == 2, "2 phones in host whitelist");
            List<MobileHost.PairedPhone> coldSaved = MobileHost.loadSavedPhones(hostCfg);
            check(coldSaved.size() == 2, "Cold-start loadSavedPhones reads 2 phones");
            String phoneAId = host.status().devices.get(0).id;
            String phoneBId = host.status().devices.get(1).id;

            List<String> phoneBReceived = Collections.synchronizedList(new ArrayList<>());
            Wire watchB = Wire.connect("127.0.0.1", port, firstPin, Wire.WATCH_V2, tokenB);
            Thread readerB = new Thread(() -> {
                try {
                    while (true) {
                        int code = watchB.in.readUnsignedByte();
                        if (code == Wire.PING) watchB.reply(Wire.OK);
                        else if (code == Wire.TEXT) phoneBReceived.add(watchB.receiveText());
                    }
                } catch (IOException ignored) {}
            });
            readerB.setDaemon(true);
            readerB.start();
            check(waitUntil(3000, () -> host.status().devices.stream().allMatch(d -> d.online)),
                    "Both Phone A and Phone B online");

            host.selectPhone(phoneAId);
            String pinnedTarget = host.activePhoneId();
            check(phoneAId.equals(pinnedTarget), "Pinned target is Phone A");
            // Simulate user switching active phone to B before queued upload executes
            host.selectPhone(phoneBId);
            check(phoneBId.equals(host.activePhoneId()), "Active phone switched to Phone B");
            host.sendText("仅发给A的定向消息", pinnedTarget);
            check(waitUntil(4000, () -> reconnectReceived.contains("仅发给A的定向消息")),
                    "Phone A received pinned message after switching to Phone B");
            Thread.sleep(300);
            check(!phoneBReceived.contains("仅发给A的定向消息"),
                    "Phone B must NOT receive Phone A's message");
            watchB.close();
            fastReconnectWatch.close();

            // 10. Regression for Scheme B 1 GiB space check & peer-rejection non-retry / non-blocking
            long oneGiB = 1024L * 1024L * 1024L;
            check(!Wire.hasEnoughSpace(oneGiB - 1, 0), "Less than 1 GiB rejected");
            check(Wire.hasEnoughSpace(oneGiB, 0), "Exact 1 GiB reserve accepted for 0-byte");
            check(!Wire.hasEnoughSpace(oneGiB + 500_000_000L - 1, 500_000_000L), "Batch + 1 GiB boundary rejected");
            check(Wire.hasEnoughSpace(oneGiB + 500_000_000L, 500_000_000L), "Batch + 1 GiB boundary accepted");

            host.selectPhone(phoneAId);
            File rej1 = root.resolve("大视频1.mp4").toFile();
            File rej2 = root.resolve("大视频2.mp4").toFile();
            Files.write(rej1.toPath(), "video-one".getBytes(StandardCharsets.UTF_8));
            Files.write(rej2.toPath(), "video-two".getBytes(StandardCharsets.UTF_8));

            final int[] fileOfferCount = new int[]{0};
            Wire rejectWatch = Wire.connect("127.0.0.1", port, firstPin, Wire.WATCH_V2, token);
            Thread rejectReader = new Thread(() -> {
                try {
                    int code = rejectWatch.in.readUnsignedByte();
                    if (code == Wire.FILE) {
                        fileOfferCount[0]++;
                        rejectWatch.readBatch();
                        // Simulate receiver pre-flight space check rejecting immediately with ERROR
                        rejectWatch.in.readUTF();
                        rejectWatch.in.readLong();
                        rejectWatch.reply(Wire.ERROR);
                    }
                } catch (IOException ignored) {}
            });
            rejectReader.setDaemon(true);
            rejectReader.start();
            check(waitUntil(3000, () -> host.status().online), "Reject watch online");

            // Enqueue a 2-file batch AND an independent follow-up text
            host.enqueueFiles(Arrays.asList(fileSource(rej1), fileSource(rej2)), phoneAId);
            host.sendText("拒收后的后续文本", phoneAId);
            check(waitUntil(4000, () -> fileOfferCount[0] == 1 && !host.status().online),
                    "Host saw explicit ERROR rejection and stopped watch");
            rejectWatch.close();

            // Reconnect cleanly: rejected batch [rej1, rej2] must NOT be resent, while follow-up text MUST arrive!
            List<String> afterRejectFiles = Collections.synchronizedList(new ArrayList<>());
            List<String> afterRejectTexts = Collections.synchronizedList(new ArrayList<>());
            Wire cleanWatch = Wire.connect("127.0.0.1", port, firstPin, Wire.WATCH_V2, token);
            Thread cleanReader = new Thread(() -> {
                try {
                    while (true) {
                        int code = cleanWatch.in.readUnsignedByte();
                        if (code == Wire.PING) cleanWatch.reply(Wire.OK);
                        else if (code == Wire.FILE) {
                            Wire.Batch b = cleanWatch.readBatch();
                            afterRejectFiles.add(cleanWatch.receive(new FolderSink(clientInbox), (n, t) -> {}, b));
                        } else if (code == Wire.TEXT) {
                            afterRejectTexts.add(cleanWatch.receiveText());
                        }
                    }
                } catch (IOException ignored) {}
            });
            cleanReader.setDaemon(true);
            cleanReader.start();
            check(waitUntil(4000, () -> afterRejectTexts.contains("拒收后的后续文本")),
                    "Follow-up independent text delivered after batch rejection");
            Thread.sleep(300);
            check(afterRejectFiles.isEmpty(), "Rejected batch must NOT auto-resend on reconnect: " + afterRejectFiles);
            cleanWatch.close();

            // 11. Remove phone immediately revokes access
            host.removePhone(phoneAId);
            host.removePhone(phoneBId);
            check(host.status().devices.isEmpty(), "Whitelist empty after remove");
            boolean rejected = false;
            try (Wire w = Wire.connect("127.0.0.1", port, firstPin, Wire.UPLOAD_TEXT, token)) {
                w.sendText("should fail");
            } catch (IOException expected) {
                rejected = true;
            }
            check(rejected, "Removed phone rejected on reconnect");

            System.out.println("ANDROID MOBILEHOST <-> ANDROID CLIENT INTEROP PASSED");
        } finally {
            host.stop();
        }
    }

    // Helper mode: run a live Android MobileHost on loopback for Swift iOS ShareClient to test against
    private static void runServeMode(int port, File cfgDir, File inboxDir, File outboundFile) throws Exception {
        TestCallbacks cb = new TestCallbacks(inboxDir);
        MobileHost host = new MobileHost(cfgDir, port, true, cb);
        host.start();
        host.setPairing(true);
        System.out.println("READY " + host.pin());
        System.out.flush();

        // Wait until a client connects, send outboundFile + text once online, then wait for stdin EOF
        if (waitUntil(15000, () -> host.status().online)) {
            if (outboundFile != null && outboundFile.isFile()) {
                host.enqueueFiles(Collections.singletonList(fileSource(outboundFile)), null);
            }
            host.sendText("Android主机发给iOS的文本 🤖->🍎", null);
        }
        // Keep alive until parent closes stdin
        BufferedReader br = new BufferedReader(new InputStreamReader(System.in));
        while (br.readLine() != null) {}
        host.stop();
    }

    // Helper mode: run a live Android Wire client against a Swift iOS PhoneHost
    private static void runClientMode(int port, File inboxDir, File uploadFile) throws Exception {
        String disc = udpDiscover(port);
        check(disc.startsWith(Wire.HERE + " "), "Android discovered iOS PhoneHost: " + disc);
        String pin = disc.substring(Wire.HERE.length() + 1).trim();

        String token;
        try (Wire w = Wire.connect("127.0.0.1", port, null, Wire.PAIR, null)) {
            check(w.pin.equals(pin), "iOS PhoneHost TLS pin matches discovery");
            w.out.writeUTF("Pixel 9 Pro");
            w.out.flush();
            String nonce = w.in.readUTF();
            check(nonce.matches("[0-9A-F]{6}"), "Valid nonce");
            w.reply(Wire.OK);
            w.check();
            token = w.in.readUTF();
            check(token.matches("[0-9A-F]{64}"), "Valid token");
        }

        List<String> recFiles = Collections.synchronizedList(new ArrayList<>());
        List<String> recTexts = Collections.synchronizedList(new ArrayList<>());
        try (Wire watch = Wire.connect("127.0.0.1", port, pin, Wire.WATCH_V2, token)) {
            Thread reader = new Thread(() -> {
                try {
                    while (true) {
                        int code = watch.in.readUnsignedByte();
                        if (code == Wire.PING) watch.reply(Wire.OK);
                        else if (code == Wire.FILE) {
                            watch.readBatch();
                            recFiles.add(watch.receive(new FolderSink(inboxDir), (b, t) -> {}));
                        } else if (code == Wire.TEXT) {
                            recTexts.add(watch.receiveText());
                        }
                    }
                } catch (IOException ignored) {}
            });
            reader.setDaemon(true);
            reader.start();

            // Send file & text from Android client to iOS PhoneHost
            try (Wire up = Wire.connect("127.0.0.1", port, pin, Wire.UPLOAD_BATCH, token);
                 InputStream in = new FileInputStream(uploadFile)) {
                up.send(uploadFile.getName(), uploadFile.length(), in,
                        new Wire.Batch(1, 1, 0, uploadFile.length()), (b, t) -> {});
            }
            try (Wire upText = Wire.connect("127.0.0.1", port, pin, Wire.UPLOAD_TEXT, token)) {
                upText.sendText("Android客户端发给iOS主机的文本 🤖->🍎");
            }

            // Wait for iOS PhoneHost to push file & text back to Android client
            check(waitUntil(8000, () -> !recFiles.isEmpty() && !recTexts.isEmpty()),
                    "Android client received file & text from iOS PhoneHost");
            System.out.println("CLIENT_OK " + recFiles.get(0) + "|" + recTexts.get(0));
            System.out.flush();
        }
    }

    public static void main(String[] args) throws Exception {
        if (args.length > 0 && "--serve".equals(args[0])) {
            int port = Integer.parseInt(args[1]);
            File cfg = new File(args[2]);
            File inbox = new File(args[3]);
            File outFile = args.length > 4 ? new File(args[4]) : null;
            runServeMode(port, cfg, inbox, outFile);
        } else if (args.length > 0 && "--client".equals(args[0])) {
            int port = Integer.parseInt(args[1]);
            File inbox = new File(args[2]);
            File upFile = new File(args[3]);
            runClientMode(port, inbox, upFile);
        } else {
            runSelfTest();
        }
    }
}
