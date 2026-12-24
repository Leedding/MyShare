package cn.myshare.core;

import java.io.*;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.*;
import java.util.concurrent.*;
import javax.net.ssl.*;

/**
 * Pure-Java MyShare/1 TLS host enabling direct phone-to-phone transfers
 * (Android <-> Android, Android <-> iOS) using the exact same protocol as Mac Host.
 */
public final class MobileHost {
    public static final int MAX_PENDING = 500;
    private static final int MAX_SESSIONS = 12;

    public static final class PairedPhone {
        public final String id;
        public final String token;
        public final String name;

        public PairedPhone(String id, String token, String name) {
            this.id = (id == null || id.isEmpty()) ? token.substring(0, Math.min(16, token.length())) : id;
            this.token = token;
            this.name = (name == null || name.trim().isEmpty()) ? "手机" : name.trim();
        }

        boolean accepts(String candidate) {
            if (candidate == null || candidate.length() != 64) return false;
            return MessageDigest.isEqual(
                    candidate.getBytes(StandardCharsets.UTF_8),
                    token.getBytes(StandardCharsets.UTF_8)
            );
        }
    }

    public static final class DeviceSnapshot {
        public final String id;
        public final String name;
        public final boolean online;
        public final boolean active;

        DeviceSnapshot(String id, String name, boolean online, boolean active) {
            this.id = id;
            this.name = name;
            this.online = online;
            this.active = active;
        }
    }

    public static final class Status {
        public final boolean running;
        public final String pin;
        public final List<String> addresses;
        public final String activeId;
        public final String activeName;
        public final boolean online;
        public final boolean supportsText;
        public final int pairingRemaining;
        public final int pendingCount;
        public final List<DeviceSnapshot> devices;

        Status(boolean running, String pin, List<String> addresses, String activeId, String activeName,
               boolean online, boolean supportsText, int pairingRemaining, int pendingCount,
               List<DeviceSnapshot> devices) {
            this.running = running;
            this.pin = pin;
            this.addresses = addresses;
            this.activeId = activeId;
            this.activeName = activeName;
            this.online = online;
            this.supportsText = supportsText;
            this.pairingRemaining = pairingRemaining;
            this.pendingCount = pendingCount;
            this.devices = devices;
        }
    }

    public interface SendSource {
        String name();
        long length();
        InputStream open() throws IOException;
        String tag();
        String mimeType();
    }

    public interface ReceiveSink extends Wire.Sink {
        String savedTag();
        String savedMime();
    }

    public interface Callbacks {
        ReceiveSink createReceiveSink();
        void onStateChanged();
        void onEvent(String message);
        void onFileReceived(String phoneName, String name, long bytes, String savedTag, String mimeType, Wire.Batch batch);
        void onFileSent(String phoneName, String name, long bytes, String sourceTag, String mimeType, Wire.Batch batch);
        void onTextReceived(String phoneName, String text);
        void onTextSent(String phoneName, String text);
        Wire.Progress createProgress(boolean outgoing, Wire.Batch batch, String initialName);
        void onProgressComplete(boolean outgoing, Wire.Progress meter, boolean success);
        void requestApproval(String deviceName, String code, CompletableFuture<Boolean> decision);
        void onTransferActivity(boolean active);
    }

    private static final class PendingItem {
        final List<SendSource> files;
        final String text;
        PendingItem(List<SendSource> files, String text) { this.files = files; this.text = text; }
        int count() { return files != null ? files.size() : 1; }
    }

    private static final class OutboundTask {
        final SendSource file;
        final Wire.Batch batch;
        final long batchId;
        final String text;
        OutboundTask(SendSource file, Wire.Batch batch, long batchId) {
            this.file = file; this.batch = batch; this.batchId = batchId; this.text = null;
        }
        OutboundTask(String text) {
            this.file = null; this.batch = null; this.batchId = 0L; this.text = text;
        }
    }

    private static final class Outbox {
        final Wire wire;
        final boolean batches;
        final boolean supportsText;
        final LinkedList<OutboundTask> items = new LinkedList<>();
        OutboundTask inFlight;
        boolean userCancelled;
        boolean transferred;
        boolean closed;

        Outbox(Wire wire, boolean batches, boolean supportsText) {
            this.wire = wire;
            this.batches = batches;
            this.supportsText = supportsText;
        }
    }

    private final File configDir;
    private final int port;
    private final boolean loopback;
    private final Callbacks callbacks;
    private final LocalIdentity identity;
    private final File phonesFile;

    private final Object lock = new Object();
    private final List<PairedPhone> phones = new ArrayList<>();
    private String activePhoneId;
    private long nextBatchId = 1L;
    private long pairingUntilMs;
    private boolean pairingBusy;
    private boolean stopped;

    private final Map<SSLSocket, String> sessionOwners = new IdentityHashMap<>();
    private final Set<SSLSocket> sessions = Collections.newSetFromMap(new IdentityHashMap<>());
    private final Set<SSLSocket> incomingUploads = Collections.newSetFromMap(new IdentityHashMap<>());
    private final Map<String, Outbox> outboxes = new HashMap<>();
    private final Map<String, LinkedList<PendingItem>> pendingByPhone = new HashMap<>();

    private SSLServerSocket serverSocket;
    private DatagramSocket discoverySocket;
    private Thread acceptThread;
    private Thread discoveryThread;
    private final ExecutorService workers = Executors.newCachedThreadPool(r -> {
        Thread t = new Thread(r, "myshare-host-worker");
        t.setDaemon(true);
        return t;
    });

    public MobileHost(File configDir, int port, boolean loopback, Callbacks callbacks) throws Exception {
        this.configDir = configDir;
        this.port = port;
        this.loopback = loopback;
        this.callbacks = callbacks;
        this.identity = LocalIdentity.loadOrCreate(configDir);
        this.phonesFile = new File(configDir, "host_phones.tsv");
        loadPhones();
    }

    public String pin() { return identity.pin; }

    public void start() throws IOException {
        InetAddress bindAddr = loopback ? InetAddress.getByName("127.0.0.1") : InetAddress.getByName("0.0.0.0");
        SSLServerSocketFactory factory = identity.sslContext.getServerSocketFactory();
        SSLServerSocket ss = (SSLServerSocket) factory.createServerSocket();
        ss.setReuseAddress(true);
        ss.bind(new InetSocketAddress(bindAddr, port), 16);
        configureTls(ss);

        synchronized (lock) {
            if (stopped) {
                try { ss.close(); } catch (IOException ignored) {}
                return;
            }
            serverSocket = ss;
        }

        startDiscovery(bindAddr);

        acceptThread = new Thread(this::acceptLoop, "myshare-host-accept");
        acceptThread.setDaemon(true);
        acceptThread.start();
        callbacks.onStateChanged();
    }

    private static void configureTls(SSLServerSocket ss) {
        try {
            String[] supported = ss.getSupportedProtocols();
            List<String> allowed = new ArrayList<>();
            for (String p : supported) {
                if ("TLSv1.2".equals(p) || "TLSv1.3".equals(p)) allowed.add(p);
            }
            if (!allowed.isEmpty()) ss.setEnabledProtocols(allowed.toArray(new String[0]));
        } catch (RuntimeException ignored) {}
    }

    private void startDiscovery(InetAddress bindAddr) {
        try {
            DatagramSocket ds = new DatagramSocket(null);
            ds.setReuseAddress(true);
            ds.bind(new InetSocketAddress(bindAddr, port));
            synchronized (lock) {
                if (stopped) { ds.close(); return; }
                discoverySocket = ds;
            }
            discoveryThread = new Thread(() -> discoveryLoop(ds), "myshare-host-discovery");
            discoveryThread.setDaemon(true);
            discoveryThread.start();
        } catch (IOException e) {
            callbacks.onEvent("自动发现监听不可用，请手动输入本机 IP");
        }
    }

    private void discoveryLoop(DatagramSocket ds) {
        byte[] query = Wire.FIND.getBytes(StandardCharsets.UTF_8);
        byte[] reply = (Wire.HERE + " " + identity.pin).getBytes(StandardCharsets.UTF_8);
        byte[] buf = new byte[128];
        while (true) {
            synchronized (lock) { if (stopped) return; }
            try {
                DatagramPacket pkt = new DatagramPacket(buf, buf.length);
                ds.receive(pkt);
                if (pkt.getLength() != query.length) continue;
                if (!Wire.local(pkt.getAddress())) continue;
                boolean match = true;
                for (int i = 0; i < query.length; i++) {
                    if (buf[i] != query[i]) { match = false; break; }
                }
                if (!match) continue;
                boolean shouldReply;
                synchronized (lock) {
                    shouldReply = !stopped && (!phones.isEmpty() || System.currentTimeMillis() < pairingUntilMs);
                }
                if (!shouldReply) continue;
                ds.send(new DatagramPacket(reply, reply.length, pkt.getAddress(), pkt.getPort()));
            } catch (IOException e) {
                synchronized (lock) { if (stopped) return; }
            }
        }
    }

    private void acceptLoop() {
        while (true) {
            SSLServerSocket ss;
            synchronized (lock) {
                if (stopped || serverSocket == null) return;
                ss = serverSocket;
            }
            try {
                SSLSocket client = (SSLSocket) ss.accept();
                if (!Wire.local(client.getInetAddress())) {
                    try { client.close(); } catch (IOException ignored) {}
                    continue;
                }
                boolean accepted;
                synchronized (lock) {
                    accepted = !stopped && sessions.size() < MAX_SESSIONS;
                    if (accepted) sessions.add(client);
                }
                if (!accepted) {
                    try { client.close(); } catch (IOException ignored) {}
                    continue;
                }
                workers.execute(() -> handleConnection(client));
            } catch (IOException e) {
                synchronized (lock) { if (stopped) return; }
            }
        }
    }

    public String activePhoneId() {
        synchronized (lock) {
            PairedPhone active = activePhoneLocked();
            return active == null ? null : active.id;
        }
    }

    public Status status() {
        synchronized (lock) {
            PairedPhone active = activePhoneLocked();
            Outbox activeBox = active == null ? null : outboxes.get(active.id);
            List<DeviceSnapshot> list = new ArrayList<>();
            for (PairedPhone p : phones) {
                list.add(new DeviceSnapshot(
                        p.id,
                        p.name,
                        outboxes.containsKey(p.id),
                        active != null && p.id.equals(active.id)
                ));
            }
            long remainMs = pairingUntilMs - System.currentTimeMillis();
            int remaining = remainMs > 0 ? (int) Math.ceil(remainMs / 1000.0) : 0;
            int pending = active == null ? 0 : pendingCountLocked(active.id);
            return new Status(
                    !stopped && serverSocket != null,
                    identity.pin,
                    lanAddresses(),
                    active == null ? null : active.id,
                    active == null ? null : active.name,
                    activeBox != null,
                    activeBox == null || activeBox.supportsText,
                    remaining,
                    pending,
                    list
            );
        }
    }

    public void setPairing(boolean open) {
        synchronized (lock) {
            pairingUntilMs = open ? (System.currentTimeMillis() + 120_000L) : 0L;
        }
        callbacks.onStateChanged();
    }

    public void selectPhone(String id) {
        String selectedName = null;
        synchronized (lock) {
            for (PairedPhone p : phones) {
                if (p.id.equals(id)) {
                    if (!id.equals(activePhoneId)) {
                        activePhoneId = id;
                        savePhonesLocked();
                        selectedName = p.name;
                    }
                    break;
                }
            }
        }
        if (selectedName != null) {
            callbacks.onEvent("已切换接收端目标设备  ·  " + selectedName);
            callbacks.onStateChanged();
        }
    }

    public void removePhone(String id) {
        PairedPhone removed = null;
        List<SSLSocket> toClose = new ArrayList<>();
        synchronized (lock) {
            for (int i = 0; i < phones.size(); i++) {
                if (phones.get(i).id.equals(id)) {
                    removed = phones.remove(i);
                    break;
                }
            }
            if (removed == null) return;
            Outbox box = outboxes.remove(id);
            if (box != null) {
                box.userCancelled = true;
                box.closed = true;
                box.items.clear();
                closeQuietly(box.wire);
            }
            for (Map.Entry<SSLSocket, String> e : sessionOwners.entrySet()) {
                if (id.equals(e.getValue())) {
                    toClose.add(e.getKey());
                    incomingUploads.remove(e.getKey());
                }
            }
            pendingByPhone.remove(id);
            if (id.equals(activePhoneId)) {
                activePhoneId = phones.isEmpty() ? null : phones.get(0).id;
            }
            savePhonesLocked();
            lock.notifyAll();
        }
        for (SSLSocket s : toClose) closeQuietly(s);
        callbacks.onEvent("已移除配对手机  ·  " + removed.name);
        callbacks.onStateChanged();
    }

    public void revokeAll() {
        List<SSLSocket> toClose = new ArrayList<>();
        synchronized (lock) {
            phones.clear();
            activePhoneId = null;
            pairingUntilMs = 0L;
            pendingByPhone.clear();
            for (Outbox b : outboxes.values()) {
                b.userCancelled = true;
                b.closed = true;
                b.items.clear();
                closeQuietly(b.wire);
            }
            outboxes.clear();
            toClose.addAll(sessions);
            incomingUploads.clear();
            savePhonesLocked();
            lock.notifyAll();
        }
        for (SSLSocket s : toClose) closeQuietly(s);
        callbacks.onEvent("已清空本机接收端白名单");
        callbacks.onStateChanged();
    }

    public void clearPendingQueue() {
        int cleared;
        synchronized (lock) {
            PairedPhone active = activePhoneLocked();
            if (active == null) return;
            LinkedList<PendingItem> q = pendingByPhone.remove(active.id);
            cleared = countItems(q);
        }
        if (cleared > 0) callbacks.onEvent("已清空 " + cleared + " 个待发暂存项目");
        callbacks.onStateChanged();
    }

    public void cancelSending() {
        Outbox target = null;
        synchronized (lock) {
            PairedPhone active = activePhoneLocked();
            if (active != null) {
                target = outboxes.get(active.id);
                if (target != null) {
                    target.userCancelled = true;
                    target.items.clear();
                    lock.notifyAll();
                }
            }
        }
        if (target != null) {
            closeQuietly(target.wire);
            callbacks.onEvent("已取消发送，等待对方手机重连");
        }
    }

    public void cancelReceiving() {
        List<SSLSocket> targets;
        synchronized (lock) {
            targets = new ArrayList<>(incomingUploads);
            incomingUploads.clear();
        }
        if (targets.isEmpty()) return;
        for (SSLSocket s : targets) closeQuietly(s);
        callbacks.onEvent("已取消接收");
    }

    /** Returns true if queued for later (peer offline), false if dispatched immediately. */
    public boolean enqueueFiles(List<SendSource> files, String targetPhoneId) throws IOException {
        if (files == null || files.isEmpty()) return false;
        synchronized (lock) {
            PairedPhone target = resolveTargetLocked(targetPhoneId);
            if (target == null) throw new IOException("尚未有已配对的手机");
            Outbox box = outboxes.get(target.id);
            if (box == null) {
                if (totalPendingLocked() + files.size() > MAX_PENDING) {
                    throw new IOException("待发队列已满（上限 " + MAX_PENDING + " 个项目）");
                }
                enqueuePendingLocked(target.id, new ArrayList<>(files), null, false);
                callbacks.onEvent("对方手机暂未在线，已暂存 " + files.size() + " 个文件，上线后自动发送");
                callbacks.onStateChanged();
                return true;
            }
            if (box.items.size() + files.size() > MAX_PENDING) {
                throw new IOException("发送队列已满，请分批发送");
            }
            addPreparedFilesLocked(box, files);
            lock.notifyAll();
            callbacks.onEvent("待发送  ·  " + files.size() + " 个文件");
            return false;
        }
    }

    /** Returns true if queued for later (peer offline), false if dispatched immediately. */
    public boolean sendText(String text, String targetPhoneId) throws IOException {
        if (text == null || text.trim().isEmpty()) throw new IOException("发送内容不能为空");
        if (text.getBytes(StandardCharsets.UTF_8).length > Wire.MAX_TEXT_BYTES) {
            throw new IOException("文本内容超过 1 MB 上限");
        }
        synchronized (lock) {
            PairedPhone target = resolveTargetLocked(targetPhoneId);
            if (target == null) throw new IOException("尚未有已配对的手机");
            Outbox box = outboxes.get(target.id);
            if (box == null) {
                if (totalPendingLocked() + 1 > MAX_PENDING) {
                    throw new IOException("待发队列已满（上限 " + MAX_PENDING + " 个项目）");
                }
                enqueuePendingLocked(target.id, null, text, false);
                callbacks.onEvent("对方手机暂未在线，已暂存文本，上线后自动发送");
                callbacks.onStateChanged();
                return true;
            }
            if (!box.supportsText) throw new IOException("对方版本较旧，不支持文本互传");
            if (box.items.size() >= MAX_PENDING) throw new IOException("发送队列已满，请稍后再试");
            box.items.addLast(new OutboundTask(text));
            lock.notifyAll();
            return false;
        }
    }

    public void stop() {
        List<SSLSocket> toClose;
        SSLServerSocket ss;
        DatagramSocket ds;
        synchronized (lock) {
            if (stopped) return;
            stopped = true;
            pairingUntilMs = 0L;
            ss = serverSocket;
            ds = discoverySocket;
            serverSocket = null;
            discoverySocket = null;
            for (Outbox b : outboxes.values()) {
                b.userCancelled = true;
                b.closed = true;
                b.items.clear();
                closeQuietly(b.wire);
            }
            outboxes.clear();
            toClose = new ArrayList<>(sessions);
            sessions.clear();
            sessionOwners.clear();
            incomingUploads.clear();
            lock.notifyAll();
        }
        closeQuietly(ss);
        if (ds != null) ds.close();
        for (SSLSocket s : toClose) closeQuietly(s);
        workers.shutdownNow();
        callbacks.onStateChanged();
    }

    private void handleConnection(SSLSocket socket) {
        try {
            socket.setTcpNoDelay(true);
            socket.setSoTimeout(15_000);
            socket.startHandshake();
            Wire wire = new Wire(socket, identity.pin);
            String hello = wire.in.readUTF();
            if (!Wire.HELLO.equals(hello)) return;
            int mode = wire.in.readUnsignedByte();
            if (mode == Wire.PAIR) {
                handlePair(wire);
                return;
            }
            String candidate = wire.in.readUTF();
            PairedPhone matched;
            synchronized (lock) {
                matched = matchPhoneLocked(candidate);
                if (matched != null) sessionOwners.put(socket, matched.id);
            }
            if (matched == null) {
                wire.reply(Wire.DENIED);
                return;
            }
            wire.timeout(60_000);
            if (mode == Wire.WATCH || mode == Wire.WATCH_BATCH || mode == Wire.WATCH_V2) {
                boolean batches = (mode == Wire.WATCH_BATCH || mode == Wire.WATCH_V2);
                boolean texts = (mode == Wire.WATCH_V2);
                wire.configure(batches, texts);
                handleWatch(wire, matched.id, matched.name, batches, texts);
            } else if (mode == Wire.UPLOAD || mode == Wire.UPLOAD_BATCH) {
                boolean batches = (mode == Wire.UPLOAD_BATCH);
                wire.configure(batches, false);
                synchronized (lock) { incomingUploads.add(socket); }
                if (!isAuthorized(matched.id)) {
                    wire.reply(Wire.DENIED);
                    return;
                }
                wire.reply(Wire.OK);
                int type = wire.in.readUnsignedByte();
                if (type != Wire.FILE) return;
                Wire.Batch batch = wire.readBatch();
                callbacks.onTransferActivity(true);
                Wire.Progress meter = callbacks.createProgress(false, batch, "");
                ReceiveSink rawSink = callbacks.createReceiveSink();
                Wire.Sink guardedSink = new Wire.Sink() {
                    public void checkSpace(long requiredBytes) throws IOException {
                        if (!isAuthorized(matched.id)) throw new IOException("设备已移除");
                        rawSink.checkSpace(requiredBytes);
                    }
                    public OutputStream open(String name) throws IOException {
                        if (!isAuthorized(matched.id)) throw new IOException("设备已移除");
                        return rawSink.open(name);
                    }
                    public void commit() throws IOException {
                        if (!isAuthorized(matched.id)) throw new IOException("设备已移除");
                        rawSink.commit();
                    }
                    public void abort() { rawSink.abort(); }
                };
                final long[] bytesReceived = new long[]{0};
                Wire.Progress trackingMeter = new Wire.Progress() {
                    public void started(String name, long total) { meter.started(name, total); }
                    public void update(long bytes, long total) {
                        bytesReceived[0] = bytes;
                        meter.update(bytes, total);
                    }
                    public void finishing(long bytes, long total) {
                        bytesReceived[0] = bytes;
                        meter.finishing(bytes, total);
                    }
                };
                try {
                    String savedName = wire.receive(guardedSink, trackingMeter, batch);
                    callbacks.onFileReceived(matched.name, savedName, bytesReceived[0],
                            rawSink.savedTag(), rawSink.savedMime(), batch);
                    callbacks.onProgressComplete(false, meter, true);
                } catch (Exception e) {
                    callbacks.onProgressComplete(false, meter, false);
                    callbacks.onEvent("接收中断  ·  " + (e.getMessage() == null ? "连接中断" : e.getMessage()));
                } finally {
                    callbacks.onTransferActivity(false);
                }
            } else if (mode == Wire.UPLOAD_TEXT) {
                if (!isAuthorized(matched.id)) {
                    wire.reply(Wire.DENIED);
                    return;
                }
                wire.reply(Wire.OK);
                int type = wire.in.readUnsignedByte();
                if (type != Wire.TEXT) return;
                try {
                    String text = wire.receiveText();
                    if (!isAuthorized(matched.id)) return;
                    callbacks.onTextReceived(matched.name, text);
                } catch (Exception e) {
                    callbacks.onEvent("接收文本失败  ·  " + (e.getMessage() == null ? "连接中断" : e.getMessage()));
                }
            }
        } catch (Exception ignored) {
            // Unauthenticated or dropped connection
        } finally {
            synchronized (lock) {
                sessions.remove(socket);
                sessionOwners.remove(socket);
                incomingUploads.remove(socket);
            }
            closeQuietly(socket);
        }
    }

    private void handlePair(Wire wire) throws Exception {
        synchronized (lock) {
            if (pairingBusy || System.currentTimeMillis() >= pairingUntilMs) {
                wire.reply(Wire.DENIED);
                return;
            }
            pairingBusy = true;
        }
        try {
            wire.reply(Wire.OK);
            String rawName = Wire.safeName(wire.in.readUTF());
            if (rawName.length() > 60) rawName = rawName.substring(0, 60);
            String nonce = Wire.random(3);
            wire.out.writeUTF(nonce);
            wire.out.flush();
            String code = Wire.code(identity.pin, nonce);

            CompletableFuture<Boolean> decision = new CompletableFuture<>();
            callbacks.requestApproval(rawName, code, decision);
            boolean approved;
            try {
                approved = Boolean.TRUE.equals(decision.get(90, TimeUnit.SECONDS));
            } catch (Exception e) {
                approved = false;
            }
            if (!approved) {
                wire.reply(Wire.DENIED);
                return;
            }
            wire.timeout(90_000);
            wire.check();
            String token = Wire.random(32);
            PairedPhone phone = new PairedPhone(null, token, rawName);
            boolean saved;
            synchronized (lock) {
                if (!stopped && System.currentTimeMillis() < pairingUntilMs) {
                    phones.add(phone);
                    activePhoneId = phone.id;
                    savePhonesLocked();
                    pairingUntilMs = 0L;
                    saved = true;
                } else {
                    saved = false;
                }
            }
            if (!saved) {
                wire.reply(Wire.DENIED);
                return;
            }
            wire.out.writeByte(Wire.OK);
            wire.out.writeUTF(token);
            wire.out.flush();
            callbacks.onEvent("已加入接收端白名单  ·  " + rawName);
            callbacks.onStateChanged();
        } finally {
            synchronized (lock) { pairingBusy = false; }
        }
    }

    private void handleWatch(Wire wire, String phoneId, String phoneName, boolean batches, boolean supportsText) throws IOException {
        Outbox box = new Outbox(wire, batches, supportsText);
        Outbox old = null;
        int carriedCount = 0;
        synchronized (lock) {
            if (stopped || !isAuthorizedLocked(phoneId)) return;
            old = outboxes.put(phoneId, box);
            if (activePhoneId == null) activePhoneId = phoneId;
            if (old != null) {
                old.closed = true;
                if (!old.userCancelled && !old.transferred) {
                    old.transferred = true;
                    if (old.inFlight != null) {
                        if (old.inFlight.text == null || box.supportsText) {
                            box.items.addLast(old.inFlight);
                            carriedCount++;
                        }
                        old.inFlight = null;
                    }
                    for (OutboundTask t : old.items) {
                        if (t.text == null || box.supportsText) {
                            box.items.addLast(t);
                            carriedCount++;
                        }
                    }
                    old.items.clear();
                } else {
                    old.inFlight = null;
                    old.items.clear();
                }
            }
            lock.notifyAll();
        }
        if (old != null) closeQuietly(old.wire);

        try {
            wire.reply(Wire.OK);
            callbacks.onStateChanged();

            // Flush any pending offline items for this phone (placed ahead of newer items, after carried in-flight)
            synchronized (lock) {
                if (outboxes.get(phoneId) == box) {
                    LinkedList<PendingItem> staged = pendingByPhone.remove(phoneId);
                    if (staged != null && !staged.isEmpty()) {
                        int count = countItems(staged);
                        callbacks.onEvent(phoneName + " 已上线，自动发送暂存的 " + count + " 个项目");
                        for (PendingItem item : staged) {
                            if (item.text != null) {
                                if (box.supportsText) box.items.addLast(new OutboundTask(item.text));
                            } else if (item.files != null && !item.files.isEmpty()) {
                                addPreparedFilesLocked(box, item.files);
                            }
                        }
                    } else if (carriedCount > 0) {
                        callbacks.onEvent(phoneName + " 已重连，继续发送未完成的 " + carriedCount + " 个项目");
                    }
                }
            }
            callbacks.onStateChanged();

            while (true) {
                OutboundTask next = null;
                synchronized (lock) {
                    if (stopped || box.closed || outboxes.get(phoneId) != box) return;
                    if (box.items.isEmpty()) {
                        try { lock.wait(20_000L); } catch (InterruptedException e) { return; }
                    }
                    if (stopped || box.closed || outboxes.get(phoneId) != box) return;
                    if (!box.items.isEmpty()) {
                        next = box.items.removeFirst();
                        box.inFlight = next;
                    }
                }

                if (next == null) {
                    wire.timeout(12_000);
                    wire.reply(Wire.PING);
                    wire.check();
                    continue;
                }

                if (next.file != null) {
                    callbacks.onTransferActivity(true);
                    Wire.Batch b = next.batch != null ? next.batch : new Wire.Batch(1, 1, 0, next.file.length());
                    Wire.Progress meter = callbacks.createProgress(true, b, next.file.name());
                    final long[] sentBytes = new long[]{Math.max(0, next.file.length())};
                    Wire.Progress tracking = new Wire.Progress() {
                        public void started(String name, long total) { meter.started(name, total); }
                        public void update(long bytes, long total) {
                            sentBytes[0] = bytes;
                            meter.update(bytes, total);
                        }
                        public void finishing(long bytes, long total) {
                            sentBytes[0] = bytes;
                            meter.finishing(bytes, total);
                        }
                    };
                    wire.timeout(60_000);
                    try (InputStream in = next.file.open()) {
                        if (in == null) throw new IOException("无法打开文件：" + next.file.name());
                        wire.send(next.file.name(), next.file.length(), in, b, tracking);
                        synchronized (lock) {
                            if (box.inFlight == next) box.inFlight = null;
                        }
                        callbacks.onFileSent(phoneName, next.file.name(), sentBytes[0],
                                next.file.tag(), next.file.mimeType(), b);
                        callbacks.onProgressComplete(true, meter, true);
                    } catch (Wire.RejectedException rejected) {
                        callbacks.onProgressComplete(true, meter, false);
                        int droppedRest = 0;
                        synchronized (lock) {
                            if (box.inFlight == next) box.inFlight = null;
                            if (next.batchId > 0) {
                                Iterator<OutboundTask> it = box.items.iterator();
                                while (it.hasNext()) {
                                    if (it.next().batchId == next.batchId) {
                                        it.remove();
                                        droppedRest++;
                                    }
                                }
                            }
                        }
                        String suffix = droppedRest > 0 ? "（已中止同批其余 " + droppedRest + " 个文件）" : "";
                        callbacks.onEvent("发送失败  ·  " + next.file.name() + "  " + rejected.getMessage() + suffix);
                        throw rejected;
                    } catch (IOException e) {
                        callbacks.onProgressComplete(true, meter, false);
                        throw e;
                    } finally {
                        callbacks.onTransferActivity(false);
                    }
                } else if (next.text != null) {
                    wire.timeout(30_000);
                    try {
                        wire.sendText(next.text);
                        synchronized (lock) {
                            if (box.inFlight == next) box.inFlight = null;
                        }
                        callbacks.onTextSent(phoneName, next.text);
                    } catch (Wire.RejectedException rejected) {
                        synchronized (lock) {
                            if (box.inFlight == next) box.inFlight = null;
                        }
                        callbacks.onEvent("发送文本失败  ·  " + rejected.getMessage());
                        throw rejected;
                    }
                }
            }
        } finally {
            int requeued = 0;
            synchronized (lock) {
                if (outboxes.get(phoneId) == box) outboxes.remove(phoneId);
                boolean stillPaired = !stopped && isAuthorizedLocked(phoneId);
                if (!box.userCancelled && !box.transferred && stillPaired) {
                    List<OutboundTask> remaining = new ArrayList<>();
                    if (box.inFlight != null) {
                        remaining.add(box.inFlight);
                        box.inFlight = null;
                    }
                    remaining.addAll(box.items);
                    box.items.clear();
                    Outbox newer = outboxes.get(phoneId);
                    if (newer != null && newer != box && !newer.closed) {
                        for (int idx = remaining.size() - 1; idx >= 0; idx--) {
                            OutboundTask t = remaining.get(idx);
                            if (t.text == null || newer.supportsText) {
                                newer.items.addFirst(t);
                                requeued++;
                            }
                        }
                        lock.notifyAll();
                    } else {
                        requeued = requeueTasksLocked(phoneId, remaining);
                    }
                } else {
                    box.inFlight = null;
                    box.items.clear();
                }
            }
            if (requeued > 0) {
                callbacks.onEvent("连接已断开，已将 " + requeued + " 个项目转入待发队列，上线后自动续发");
            }
            callbacks.onStateChanged();
        }
    }

    private int requeueTasksLocked(String phoneId, List<OutboundTask> tasks) {
        if (tasks.isEmpty()) return 0;
        List<PendingItem> coalesced = new ArrayList<>();
        List<SendSource> fileGroup = new ArrayList<>();
        for (OutboundTask t : tasks) {
            if (t.file != null) {
                fileGroup.add(t.file);
            } else if (t.text != null) {
                if (!fileGroup.isEmpty()) {
                    coalesced.add(new PendingItem(new ArrayList<>(fileGroup), null));
                    fileGroup.clear();
                }
                coalesced.add(new PendingItem(null, t.text));
            }
        }
        if (!fileGroup.isEmpty()) coalesced.add(new PendingItem(fileGroup, null));

        int add = countItems(coalesced);
        if (add <= 0 || totalPendingLocked() + add > MAX_PENDING) return 0;
        LinkedList<PendingItem> q = pendingByPhone.get(phoneId);
        if (q == null) {
            q = new LinkedList<>();
            pendingByPhone.put(phoneId, q);
        }
        for (int i = coalesced.size() - 1; i >= 0; i--) {
            q.addFirst(coalesced.get(i));
        }
        return add;
    }

    private void addPreparedFilesLocked(Outbox box, List<SendSource> files) {
        long batchId = nextBatchId++;
        long total = 0;
        for (SendSource s : files) {
            long len = s.length();
            if (total < 0 || len < 0 || len > Long.MAX_VALUE - total) total = -1;
            else total += len;
        }
        long offset = 0;
        for (int i = 0; i < files.size(); i++) {
            SendSource s = files.get(i);
            Wire.Batch b = new Wire.Batch(i + 1, files.size(), offset, total);
            box.items.addLast(new OutboundTask(s, b, batchId));
            if (s.length() > 0 && offset <= Long.MAX_VALUE - s.length()) offset += s.length();
        }
    }

    private void enqueuePendingLocked(String phoneId, List<SendSource> files, String text, boolean front) {
        LinkedList<PendingItem> q = pendingByPhone.get(phoneId);
        if (q == null) {
            q = new LinkedList<>();
            pendingByPhone.put(phoneId, q);
        }
        PendingItem item = new PendingItem(files, text);
        if (front) q.addFirst(item); else q.addLast(item);
    }

    private boolean isAuthorized(String phoneId) {
        synchronized (lock) { return !stopped && isAuthorizedLocked(phoneId); }
    }

    private boolean isAuthorizedLocked(String phoneId) {
        for (PairedPhone p : phones) if (p.id.equals(phoneId)) return true;
        return false;
    }

    private PairedPhone activePhoneLocked() {
        if (activePhoneId != null) {
            for (PairedPhone p : phones) if (p.id.equals(activePhoneId)) return p;
        }
        return phones.isEmpty() ? null : phones.get(0);
    }

    private PairedPhone resolveTargetLocked(String explicitId) {
        if (explicitId != null && !explicitId.isEmpty()) {
            for (PairedPhone p : phones) if (p.id.equals(explicitId)) return p;
            return null;
        }
        return activePhoneLocked();
    }

    private PairedPhone matchPhoneLocked(String candidate) {
        PairedPhone matched = null;
        for (PairedPhone p : phones) {
            if (p.accepts(candidate)) matched = p;
        }
        return matched;
    }

    private int pendingCountLocked(String phoneId) {
        return countItems(pendingByPhone.get(phoneId));
    }

    private int totalPendingLocked() {
        int sum = 0;
        for (LinkedList<PendingItem> q : pendingByPhone.values()) sum += countItems(q);
        return sum;
    }

    private static int countItems(List<PendingItem> list) {
        if (list == null) return 0;
        int sum = 0;
        for (PendingItem i : list) sum += i.count();
        return sum;
    }

    public static List<PairedPhone> loadSavedPhones(File configDir) {
        List<PairedPhone> out = new ArrayList<>();
        if (configDir == null) return out;
        File file = new File(configDir, "host_phones.tsv");
        if (!file.isFile()) return out;
        try (BufferedReader br = new BufferedReader(new InputStreamReader(
                new FileInputStream(file), StandardCharsets.UTF_8))) {
            br.readLine(); // skip header
            String line;
            while ((line = br.readLine()) != null) {
                String[] parts = line.split("\t", 3);
                if (parts.length < 3) continue;
                String id = parts[0].trim();
                String token = parts[1].trim();
                String name = parts[2].trim();
                if (token.matches("[0-9A-F]{64}") && !name.isEmpty()) {
                    out.add(new PairedPhone(id, token, name));
                }
            }
        } catch (IOException ignored) {}
        return out;
    }

    private void loadPhones() {
        synchronized (lock) {
            phones.clear();
            activePhoneId = null;
            if (!phonesFile.isFile()) return;
            try (BufferedReader br = new BufferedReader(new InputStreamReader(
                    new FileInputStream(phonesFile), StandardCharsets.UTF_8))) {
                String header = br.readLine();
                if (header != null && header.startsWith("v1\t")) {
                    String act = header.substring(3).trim();
                    if (!act.isEmpty()) activePhoneId = act;
                }
                String line;
                while ((line = br.readLine()) != null) {
                    String[] parts = line.split("\t", 3);
                    if (parts.length < 3) continue;
                    String id = parts[0].trim();
                    String token = parts[1].trim();
                    String name = parts[2].trim();
                    if (token.matches("[0-9A-F]{64}") && !name.isEmpty()) {
                        phones.add(new PairedPhone(id, token, name));
                    }
                }
                if (activePhoneId == null && !phones.isEmpty()) activePhoneId = phones.get(0).id;
            } catch (IOException ignored) {}
        }
    }

    private void savePhonesLocked() {
        if (phones.isEmpty()) {
            if (phonesFile.exists()) phonesFile.delete();
            return;
        }
        StringBuilder sb = new StringBuilder();
        sb.append("v1\t").append(activePhoneId == null ? "" : activePhoneId).append('\n');
        for (PairedPhone p : phones) {
            String cleanName = p.name.replace('\t', ' ').replace('\r', ' ').replace('\n', ' ').trim();
            sb.append(p.id).append('\t').append(p.token).append('\t').append(cleanName).append('\n');
        }
        File tmp = new File(configDir, phonesFile.getName() + ".tmp");
        try {
            try (FileOutputStream out = new FileOutputStream(tmp)) {
                out.write(sb.toString().getBytes(StandardCharsets.UTF_8));
                out.getFD().sync();
            }
            tmp.setReadable(false, false);
            tmp.setReadable(true, true);
            tmp.setWritable(false, false);
            tmp.setWritable(true, true);
            if (!tmp.renameTo(phonesFile)) {
                try (FileOutputStream out = new FileOutputStream(phonesFile)) {
                    out.write(sb.toString().getBytes(StandardCharsets.UTF_8));
                }
                tmp.delete();
            }
        } catch (IOException ignored) {}
    }

    public static List<String> lanAddresses() {
        List<String[]> found = new ArrayList<>();
        try {
            Enumeration<NetworkInterface> nets = NetworkInterface.getNetworkInterfaces();
            while (nets != null && nets.hasMoreElements()) {
                NetworkInterface net = nets.nextElement();
                if (!net.isUp() || net.isLoopback()) continue;
                Enumeration<InetAddress> addrs = net.getInetAddresses();
                while (addrs.hasMoreElements()) {
                    InetAddress a = addrs.nextElement();
                    if (a instanceof Inet4Address && Wire.local(a) && !a.isLoopbackAddress()) {
                        found.add(new String[]{net.getName(), a.getHostAddress()});
                    }
                }
            }
        } catch (SocketException ignored) {}
        found.sort((a, b) -> {
            boolean aw = a[0].startsWith("wlan") || a[0].startsWith("en");
            boolean bw = b[0].startsWith("wlan") || b[0].startsWith("en");
            return aw == bw ? a[0].compareTo(b[0]) : (aw ? -1 : 1);
        });
        List<String> out = new ArrayList<>();
        for (String[] pair : found) {
            if (!out.contains(pair[1])) out.add(pair[1]);
            if (out.size() >= 3) break;
        }
        return out;
    }

    private static void closeQuietly(Closeable c) {
        if (c != null) try { c.close(); } catch (IOException ignored) {}
    }
}
