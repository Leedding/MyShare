package cn.myshare.core;

import java.io.*;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.security.*;
import java.security.cert.*;
import java.security.spec.*;
import java.text.SimpleDateFormat;
import java.util.*;
import javax.net.ssl.*;

/**
 * Pure-Java EC P-256 self-signed X.509 v3 TLS identity for hosting MyShare/1 on Android
 * (zero external libraries, works identically on Android API 29+ and standard JVM 8+).
 */
public final class LocalIdentity {
    public final PrivateKey privateKey;
    public final X509Certificate certificate;
    public final String pin;
    public final SSLContext sslContext;

    private LocalIdentity(PrivateKey privateKey, X509Certificate certificate, String pin, SSLContext sslContext) {
        this.privateKey = privateKey;
        this.certificate = certificate;
        this.pin = pin;
        this.sslContext = sslContext;
    }

    public static synchronized LocalIdentity loadOrCreate(File directory) throws Exception {
        if (!directory.exists() && !directory.mkdirs() && !directory.isDirectory()) {
            throw new IOException("无法创建身份目录");
        }
        File keyFile = new File(directory, "host_key.der");
        File certFile = new File(directory, "host_cert.der");

        PrivateKey key;
        X509Certificate cert;
        if (keyFile.isFile() && certFile.isFile()) {
            byte[] keyBytes = readAll(keyFile);
            byte[] certBytes = readAll(certFile);
            KeyFactory kf = KeyFactory.getInstance("EC");
            key = kf.generatePrivate(new PKCS8EncodedKeySpec(keyBytes));
            cert = (X509Certificate) CertificateFactory.getInstance("X.509")
                    .generateCertificate(new ByteArrayInputStream(certBytes));
            cert.checkValidity();
        } else {
            KeyPairGenerator kpg = KeyPairGenerator.getInstance("EC");
            kpg.initialize(new ECGenParameterSpec("secp256r1"), new SecureRandom());
            KeyPair kp = kpg.generateKeyPair();
            byte[] certDer = buildSelfSignedX509(kp);
            cert = (X509Certificate) CertificateFactory.getInstance("X.509")
                    .generateCertificate(new ByteArrayInputStream(certDer));
            cert.verify(kp.getPublic());
            cert.checkValidity();
            key = kp.getPrivate();

            writePrivateFile(keyFile, key.getEncoded());
            writePrivateFile(certFile, certDer);
        }

        String pin = Wire.fingerprint(cert);
        SSLContext ctx = SSLContext.getInstance("TLS");
        final PrivateKey finalKey = key;
        final X509Certificate[] chain = new X509Certificate[]{cert};
        X509ExtendedKeyManager km = new X509ExtendedKeyManager() {
            private static final String ALIAS = "myshare";
            public String[] getClientAliases(String keyType, Principal[] issuers) { return null; }
            public String chooseClientAlias(String[] keyType, Principal[] issuers, Socket socket) { return null; }
            public String[] getServerAliases(String keyType, Principal[] issuers) { return new String[]{ALIAS}; }
            public String chooseServerAlias(String keyType, Principal[] issuers, Socket socket) { return ALIAS; }
            public String chooseEngineServerAlias(String keyType, Principal[] issuers, SSLEngine engine) { return ALIAS; }
            public X509Certificate[] getCertificateChain(String alias) { return ALIAS.equals(alias) ? chain : null; }
            public PrivateKey getPrivateKey(String alias) { return ALIAS.equals(alias) ? finalKey : null; }
        };
        ctx.init(new KeyManager[]{km}, null, new SecureRandom());
        return new LocalIdentity(key, cert, pin, ctx);
    }

    public static String peekPin(File directory) {
        File certFile = new File(directory, "host_cert.der");
        if (!certFile.isFile()) return "";
        try {
            byte[] certBytes = readAll(certFile);
            X509Certificate cert = (X509Certificate) CertificateFactory.getInstance("X.509")
                    .generateCertificate(new ByteArrayInputStream(certBytes));
            return Wire.fingerprint(cert);
        } catch (Exception e) {
            return "";
        }
    }

    private static byte[] buildSelfSignedX509(KeyPair kp) throws Exception {
        byte[] serialBytes = new byte[16];
        new SecureRandom().nextBytes(serialBytes);
        serialBytes[0] = (byte) ((serialBytes[0] & 0x7F) | 0x01);

        // OID 1.2.840.10045.4.3.2 (ecdsa-with-SHA256)
        byte[] sigAlg = derSeq(derOid(1, 2, 840, 10045, 4, 3, 2));
        // Subject & Issuer: CN=MyShare
        byte[] name = derSeq(derSet(derSeq(
                derOid(2, 5, 4, 3),
                derUtf8("MyShare")
        )));

        long now = System.currentTimeMillis();
        Date notBefore = new Date(now - 86400_000L);
        Date notAfter = new Date(now + 3650L * 86400_000L);
        byte[] validity = derSeq(derUtcTime(notBefore), derUtcTime(notAfter));

        byte[] spki = kp.getPublic().getEncoded();

        // v3 Extensions: BasicConstraints(CA:FALSE), KeyUsage(digitalSignature), ExtKeyUsage(serverAuth)
        byte[] extBasic = derSeq(
                derOid(2, 5, 29, 19),
                derBool(true),
                derOctet(derSeq())
        );
        byte[] extKeyUsage = derSeq(
                derOid(2, 5, 29, 15),
                derBool(true),
                derOctet(derTlv(0x03, new byte[]{0x07, (byte) 0x80}))
        );
        byte[] extEku = derSeq(
                derOid(2, 5, 29, 37),
                derOctet(derSeq(derOid(1, 3, 6, 1, 5, 5, 7, 3, 1)))
        );
        byte[] extensions = derExplicit(3, derSeq(extBasic, extKeyUsage, extEku));

        byte[] tbs = derSeq(
                derExplicit(0, derInt(new byte[]{2})), // X.509 v3
                derInt(serialBytes),
                sigAlg,
                name,
                validity,
                name,
                spki,
                extensions
        );

        Signature signer = Signature.getInstance("SHA256withECDSA");
        signer.initSign(kp.getPrivate());
        signer.update(tbs);
        byte[] sig = signer.sign();

        return derSeq(tbs, sigAlg, derBitString(sig));
    }

    private static byte[] readAll(File f) throws IOException {
        try (FileInputStream in = new FileInputStream(f);
             ByteArrayOutputStream out = new ByteArrayOutputStream()) {
            byte[] buf = new byte[4096];
            for (int r; (r = in.read(buf)) != -1; ) out.write(buf, 0, r);
            return out.toByteArray();
        }
    }

    private static void writePrivateFile(File target, byte[] data) throws IOException {
        File tmp = new File(target.getParentFile(), target.getName() + ".tmp");
        try (FileOutputStream out = new FileOutputStream(tmp)) {
            out.write(data);
            out.getFD().sync();
        }
        tmp.setReadable(false, false);
        tmp.setReadable(true, true);
        tmp.setWritable(false, false);
        tmp.setWritable(true, true);
        if (!tmp.renameTo(target)) {
            try (FileOutputStream out = new FileOutputStream(target)) {
                out.write(data);
            }
            tmp.delete();
        }
        target.setReadable(false, false);
        target.setReadable(true, true);
        target.setWritable(false, false);
        target.setWritable(true, true);
    }

    // Minimal DER encoding primitives
    private static byte[] derTlv(int tag, byte[] content) {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        out.write(tag);
        int len = content.length;
        if (len < 0x80) {
            out.write(len);
        } else {
            byte[] buf = new byte[4];
            int count = 0;
            for (int v = len; v > 0; v >>>= 8) buf[count++] = (byte) (v & 0xFF);
            out.write(0x80 | count);
            for (int i = count - 1; i >= 0; i--) out.write(buf[i]);
        }
        out.write(content, 0, content.length);
        return out.toByteArray();
    }

    private static byte[] concat(byte[]... parts) {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        for (byte[] p : parts) out.write(p, 0, p.length);
        return out.toByteArray();
    }

    private static byte[] derSeq(byte[]... parts) { return derTlv(0x30, concat(parts)); }
    private static byte[] derSet(byte[]... parts) { return derTlv(0x31, concat(parts)); }
    private static byte[] derOctet(byte[] data) { return derTlv(0x04, data); }
    private static byte[] derBool(boolean v) { return derTlv(0x01, new byte[]{(byte) (v ? 0xFF : 0x00)}); }
    private static byte[] derExplicit(int tag, byte[] inner) { return derTlv(0xA0 | tag, inner); }
    private static byte[] derUtf8(String s) { return derTlv(0x0C, s.getBytes(StandardCharsets.UTF_8)); }

    private static byte[] derBitString(byte[] data) {
        byte[] prefixed = new byte[data.length + 1];
        prefixed[0] = 0;
        System.arraycopy(data, 0, prefixed, 1, data.length);
        return derTlv(0x03, prefixed);
    }

    private static byte[] derInt(byte[] raw) {
        int start = 0;
        while (start < raw.length - 1 && raw[start] == 0 && (raw[start + 1] & 0x80) == 0) start++;
        boolean pad = (raw[start] & 0x80) != 0;
        byte[] out = new byte[(raw.length - start) + (pad ? 1 : 0)];
        System.arraycopy(raw, start, out, pad ? 1 : 0, raw.length - start);
        return derTlv(0x02, out);
    }

    private static byte[] derOid(int... arcs) {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        out.write(arcs[0] * 40 + arcs[1]);
        for (int i = 2; i < arcs.length; i++) {
            int v = arcs[i];
            byte[] enc = new byte[5];
            int n = 0;
            enc[n++] = (byte) (v & 0x7F);
            v >>>= 7;
            while (v > 0) {
                enc[n++] = (byte) ((v & 0x7F) | 0x80);
                v >>>= 7;
            }
            for (int j = n - 1; j >= 0; j--) out.write(enc[j]);
        }
        return derTlv(0x06, out.toByteArray());
    }

    private static byte[] derUtcTime(Date date) {
        SimpleDateFormat fmt = new SimpleDateFormat("yyMMddHHmmss'Z'", Locale.ROOT);
        fmt.setTimeZone(TimeZone.getTimeZone("UTC"));
        return derTlv(0x17, fmt.format(date).getBytes(StandardCharsets.US_ASCII));
    }
}
