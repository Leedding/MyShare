package cn.myshare.core;

import java.io.*;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.security.*;
import java.security.cert.X509Certificate;
import java.util.*;
import javax.net.ssl.*;

/** One TLS connection per upload, one persistent connection for downloads. */
public final class Wire implements Closeable {
    public static final int PORT = 45839;
    public static final String HELLO = "MyShare/1", FIND = "MyShare/1 find", HERE = "MyShare/1 here";
    public static final int PAIR=1, WATCH=2, UPLOAD=3, FILE=4, PING=5, OK=6, DENIED=7, ERROR=8;
    // New modes negotiate batch metadata and text transfer. Plain WATCH/UPLOAD retain the original framing.
    public static final int WATCH_BATCH=9, UPLOAD_BATCH=10, WATCH_V2=11, UPLOAD_TEXT=12, TEXT=13;
    public static final int MAX_TEXT_BYTES = 1048576;
    public static final long MIN_FREE_SPACE_BYTES = 1024L * 1024L * 1024L;
    private static final int BLOCK = 65536;

    /** Thrown when the remote peer explicitly rejects a transfer (ERROR / DENIED). */
    public static final class RejectedException extends IOException {
        public final int code;
        public RejectedException(int code, String message) {
            super(message);
            this.code = code;
        }
    }

    public static boolean hasEnoughSpace(long availableBytes, long requiredBytes) {
        if (availableBytes < MIN_FREE_SPACE_BYTES) return false;
        long needed = Math.max(0L, requiredBytes);
        return (availableBytes - MIN_FREE_SPACE_BYTES) >= needed;
    }
    private final SSLSocket socket;
    public final DataInputStream in;
    public final DataOutputStream out;
    public final String pin;
    private boolean batches;
    private boolean texts;

    public static final class Batch {
        public final int index, count;
        public final long offset, total;
        public Batch(int index, int count, long offset, long total) {
            this.index=index; this.count=count; this.offset=offset; this.total=total;
        }
        private void write(DataOutputStream out) throws IOException {
            out.writeInt(index); out.writeInt(count);
            out.writeLong(offset); out.writeLong(total);
        }
    }
    public Batch readBatch() throws IOException {
        if(!batches) return new Batch(1,1,0,-1);
        Batch b=new Batch(in.readInt(),in.readInt(),in.readLong(),in.readLong());
        if(b.index<1 || b.index>b.count || b.offset<0 || b.total < -1 || (b.total>=0 && b.offset>b.total))
            throw new IOException("批次信息异常");
        return b;
    }

    public Wire(SSLSocket socket, String pin) throws IOException {
        this.socket = socket;
        this.pin = pin;
        in = new DataInputStream(new BufferedInputStream(socket.getInputStream(), BLOCK));
        out = new DataOutputStream(new BufferedOutputStream(socket.getOutputStream(), BLOCK));
    }
    public void configure(boolean batches, boolean texts) {
        this.batches = batches;
        this.texts = texts;
    }
    public void timeout(int ms) throws IOException { socket.setSoTimeout(ms); }
    public void close() throws IOException { socket.close(); }
    public void reply(int code) throws IOException { out.writeByte(code); out.flush(); }
    public void check() throws IOException {
        int code = in.readUnsignedByte();
        if (code == DENIED) throw new RejectedException(DENIED, "未获授权，请检查两端配对状态");
        if (code == ERROR) throw new RejectedException(ERROR, "对方未能保存文件，请检查可用空间（需保留 1 GB 以上）和目录权限");
        if (code != OK) throw new IOException("连接响应异常");
    }

    private RejectedException probeEarlyRejection() {
        try {
            socket.setSoTimeout(250);
            int code = in.read();
            if (code == DENIED) return new RejectedException(DENIED, "未获授权，请检查两端配对状态");
            if (code == ERROR) return new RejectedException(ERROR, "对方未能保存文件，请检查可用空间（需保留 1 GB 以上）和目录权限");
        } catch (IOException ignored) {}
        return null;
    }
    public static String fingerprint(X509Certificate cert) throws GeneralSecurityException {
        return hex(MessageDigest.getInstance("SHA-256").digest(cert.getEncoded()));
    }
    public static String random(int bytes) {
        byte[] b = new byte[bytes];
        new SecureRandom().nextBytes(b);
        return hex(b);
    }
    private static String hex(byte[] data) {
        StringBuilder s = new StringBuilder();
        for (byte b : data) s.append(String.format(Locale.ROOT,"%02X", b & 255));
        return s.toString();
    }
    public static String code(String pin, String nonce) {
        return pin.substring(0,4)+" "+pin.substring(4,8)+" "+pin.substring(8,12)+"  ·  "+nonce;
    }
    public static boolean local(InetAddress ip) {
        return ip instanceof Inet4Address && (ip.isSiteLocalAddress() || ip.isLinkLocalAddress() || ip.isLoopbackAddress());
    }
    public static InetAddress address(String host) throws IOException {
        if (!host.matches("[0-9]{1,3}(\\.[0-9]{1,3}){3}")) throw new IOException("请输入 Mac 的内网 IPv4 地址");
        InetAddress ip = InetAddress.getByName(host);
        if (!local(ip)) throw new IOException("仅支持内网 IPv4 地址");
        return ip;
    }
    public static Wire connect(String host, String pin, int mode, String token) throws Exception {
        return connect(host, PORT, pin, mode, token);
    }
    // A missing pin is permitted only on a new, explicitly requested pairing.
    public static Wire connect(String host, int port, String pin, int mode, String token) throws Exception {
        if (mode != PAIR && (pin == null || pin.length()!=64 || token == null || token.length()!=64))
            throw new IOException("请先配对");
        SSLContext context = SSLContext.getInstance("TLS");
        context.init(null, new TrustManager[]{new X509TrustManager() {
            public X509Certificate[] getAcceptedIssuers() { return new X509Certificate[0]; }
            public void checkClientTrusted(X509Certificate[] c, String t) throws java.security.cert.CertificateException {
                throw new java.security.cert.CertificateException();
            }
            public void checkServerTrusted(X509Certificate[] chain, String type) throws java.security.cert.CertificateException {
                try {
                    chain[0].checkValidity();
                    if (mode != PAIR && !fingerprint(chain[0]).equals(pin))
                        throw new java.security.cert.CertificateException("对方设备身份不符");
                } catch (GeneralSecurityException e) { throw new java.security.cert.CertificateException(e); }
            }
        }}, null);
        SSLSocket s = (SSLSocket) context.getSocketFactory().createSocket();
        try {
            s.connect(new InetSocketAddress(address(host), port), 3500);
            s.setTcpNoDelay(true);
            s.setSoTimeout(8000);
            s.startHandshake();
            String actual = fingerprint((X509Certificate) s.getSession().getPeerCertificates()[0]);
            if (mode != PAIR && !actual.equals(pin)) throw new IOException("对方设备身份不符");
            Wire w = new Wire(s,actual);
            w.out.writeUTF(HELLO);
            w.out.writeByte(mode);
            if (mode != PAIR) w.out.writeUTF(token);
            w.out.flush();
            w.batches=mode==WATCH_BATCH || mode==UPLOAD_BATCH || mode==WATCH_V2;
            w.texts=mode==WATCH_V2 || mode==UPLOAD_TEXT;
            try { w.check(); }
            catch(EOFException unsupported) {
                if(mode==UPLOAD_TEXT) throw new IOException("对方版本较旧，请升级后使用文本互传");
                if(mode==WATCH_V2) {
                    s.close();
                    return connect(host,port,pin,WATCH_BATCH,token);
                }
                if(!w.batches) throw unsupported;
                // Older host versions close an unknown mode before any file is sent.
                s.close();
                return connect(host,port,pin,mode==WATCH_BATCH?WATCH:UPLOAD,token);
            }
            w.timeout(mode == PAIR ? 95000 : 60000);
            return w;
        } catch(Exception e) { s.close(); throw e; }
    }

    public interface Progress {
        void update(long bytes, long total);
        default void started(String name, long total) { update(0,total); }
        default void finishing(long bytes, long total) {}
    }
    public interface Sink {
        default void checkSpace(long requiredBytes) throws IOException {}
        OutputStream open(String name) throws IOException;
        void commit() throws IOException;
        void abort();
    }
    public static String safeName(String raw) {
        String name = raw.replaceAll("[\\p{Cntrl}/\\\\:*?\"<>|\\u202a-\\u202e\\u2066-\\u2069]", "_")
                .trim().replaceFirst("^[. ]+", "");
        if (name.isEmpty()) return "file";
        if (name.getBytes(StandardCharsets.UTF_8).length <= 200) return name;
        int dot=name.lastIndexOf('.');
        String ext=dot>0 && name.length()-dot<=16 ? name.substring(dot) : "";
        return name.substring(0,name.offsetByCodePoints(0,Math.min(32,name.codePointCount(0,name.length()))))+ext;
    }
    public void send(String name, long length, InputStream source, Progress progress) throws IOException {
        send(name,length,source,new Batch(1,1,0,length),progress);
    }
    public void send(String name, long length, InputStream source, Batch batch, Progress progress) throws IOException {
        byte[] buf = new byte[BLOCK];
        long n = 0;
        try {
            out.writeByte(FILE);
            if(batches) batch.write(out);
            out.writeUTF(safeName(name));
            out.writeLong(length);
            progress.update(0,length);
            for (int r; (r=source.read(buf))!=-1;) {
                if (r==0) continue;
                out.writeInt(r);
                out.write(buf,0,r);
                n+=r;
                progress.update(n,length);
            }
            out.writeInt(0);
            out.flush();
        } catch (IOException writeErr) {
            RejectedException rejected = probeEarlyRejection();
            if (rejected != null) throw rejected;
            throw writeErr;
        }
        progress.finishing(n,length);
        check();
    }
    public boolean supportsText() { return texts; }
    public void sendText(String content) throws IOException {
        byte[] payload = content.getBytes(StandardCharsets.UTF_8);
        if (payload.length == 0) throw new IOException("发送内容不能为空");
        if (payload.length > MAX_TEXT_BYTES) throw new IOException("文本内容超过 1 MB 上限");
        out.writeByte(TEXT);
        out.writeInt(payload.length);
        out.write(payload);
        out.flush();
        check();
    }
    public String receiveText() throws IOException {
        int len = in.readInt();
        if (len <= 0 || len > MAX_TEXT_BYTES) {
            try { reply(ERROR); } catch(IOException ignored) {}
            throw new IOException("文本长度异常");
        }
        byte[] payload = new byte[len];
        in.readFully(payload);
        reply(OK);
        return new String(payload, StandardCharsets.UTF_8);
    }
    public String receive(Sink sink, Progress progress) throws IOException {
        return receive(sink, progress, new Batch(1, 1, 0, -1));
    }
    public String receive(Sink sink, Progress progress, Batch batch) throws IOException {
        String name = safeName(in.readUTF());
        long total = in.readLong(), n = 0;
        long batchRemaining = (batch != null && batch.total >= 0 && batch.offset >= 0 && batch.total >= batch.offset)
                ? (batch.total - batch.offset) : -1L;
        long requiredBytes = Math.max(batchRemaining, total);
        byte[] buf = new byte[BLOCK];
        try {
            sink.checkSpace(requiredBytes);
            progress.started(name,total);
            try (OutputStream dest = sink.open(name)) {
                for (int len; (len=in.readInt())!=0;) {
                    if (len<0 || len>BLOCK || (total>=0 && n>total-len))
                        throw new IOException("文件长度异常");
                    in.readFully(buf,0,len);
                    dest.write(buf,0,len);
                    n+=len;
                    progress.update(n,total);
                }
                if (total>=0 && n!=total) throw new IOException("文件未传完");
            }
            progress.finishing(n,total);
            sink.commit();
        } catch(IOException | RuntimeException e) {
            sink.abort();
            try { reply(ERROR); } catch(IOException ignored) {}
            throw e;
        }
        reply(OK);
        return name;
    }
}
