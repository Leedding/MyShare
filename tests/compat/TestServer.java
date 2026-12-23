package cn.myshare.mac;

import cn.myshare.core.Wire;
import java.io.*;
import java.nio.file.Path;
import java.util.concurrent.TimeUnit;
import static java.nio.charset.StandardCharsets.UTF_8;

final class TestServer implements AutoCloseable {
    private final Process process;
    private final BufferedReader reader;
    private final PrintWriter writer;
    TestServer(Path config,Path folder) throws IOException {
        process=new ProcessBuilder(System.getProperty("test.server"),config.toString(),folder.toString(),
                Integer.toString(Wire.PORT)).redirectError(ProcessBuilder.Redirect.INHERIT).start();
        reader=process.inputReader(UTF_8);
        writer=new PrintWriter(process.getOutputStream(),true,UTF_8);
        if (!"READY".equals(reader.readLine())) throw new IOException("Swift listener did not start");
    }
    String request(String command) throws IOException {
        writer.println(command);
        String answer=reader.readLine();
        if (answer==null) throw new EOFException("Swift server stopped");
        return answer;
    }
    public void close() throws Exception {
        writer.println("stop");
        if(!process.waitFor(3,TimeUnit.SECONDS)) process.destroyForcibly();
        if(process.exitValue()!=0) throw new IOException("Swift test host failed");
    }
}
