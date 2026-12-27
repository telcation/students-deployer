package launcher;

import java.io.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.sql.*;
import java.util.*;
import java.util.stream.Stream;
import java.util.zip.*;
import org.apache.catalina.connector.Connector;
import org.apache.catalina.startup.Tomcat;

/**
 * Tomcat 用の war（JSP・サーブレット）を、java -jar app.jar だけで動かすための起動プログラム。
 * 受講者の war は変えずに、この jar の中の app.war として入れてある。
 *   --server.port=番号 --server.servlet.context-path=/b/期/番号/アプリ  （Spring Boot と同じ引数）
 */
public class Main {
    /** war のプログラムに固定で書かれている DB の場所 */
    static final String OLD_URL = "jdbc:h2:/var/lib/tomcat10/data/jewelry_db";
    /** 実際の DB（起動したフォルダー＝アプリのフォルダーの下） */
    static final Path DB = Path.of("data", "jewelry_db").toAbsolutePath();

    public static void main(String[] args) throws Exception {
        // journalctl で日本語が読めるように、出力を UTF-8 に固定する
        System.setOut(new PrintStream(new FileOutputStream(FileDescriptor.out), true, StandardCharsets.UTF_8));
        System.setErr(new PrintStream(new FileOutputStream(FileDescriptor.err), true, StandardCharsets.UTF_8));
        int port = 8080;
        String path = "";
        for (String a : args) {
            if (a.startsWith("--server.port=")) port = Integer.parseInt(a.substring(14));
            else if (a.startsWith("--server.servlet.context-path=")) path = a.substring(30);
        }
        Path file = Path.of(DB + ".mv.db");
        if (!Files.isRegularFile(file) || !Files.isWritable(file)) {
            System.err.println("データベースがないか、書き込めません: " + file);
            System.exit(1);
        }
        Class.forName("org.h2.Driver");
        // DriverManager は登録した順に試すので、H2 をいったん外し、置き換え役を先に登録する
        List<Driver> drivers = Collections.list(DriverManager.getDrivers());
        for (Driver d : drivers) DriverManager.deregisterDriver(d);
        DriverManager.registerDriver(new Relocate());
        for (Driver d : drivers) DriverManager.registerDriver(d);

        Path base = Files.createTempDirectory("jewelry-");
        Path app = Files.createDirectory(base.resolve("app"));
        unzip(app);

        Tomcat tomcat = new Tomcat();
        tomcat.setBaseDir(base.toString());
        Connector c = new Connector();
        c.setPort(port);
        c.setProperty("address", "127.0.0.1");
        c.setThrowOnFailure(true);
        tomcat.setConnector(c);
        tomcat.addWebapp(path, app.toString());
        Runtime.getRuntime().addShutdownHook(new Thread(() -> {
            try { tomcat.stop(); tomcat.destroy(); } catch (Exception e) { e.printStackTrace(); }
            delete(base);
        }));
        tomcat.start();
        if (!tomcat.getHost().findChildren()[0].getState().isAvailable()) {
            System.err.println("アプリを開始できませんでした");
            System.exit(1);
        }
        System.out.println("起動しました: 127.0.0.1:" + port + path + "/  DB " + file);
        tomcat.getServer().await();
    }

    static void unzip(Path to) throws IOException {
        try (InputStream in = Main.class.getResourceAsStream("/app.war"); ZipInputStream z = new ZipInputStream(in)) {
            for (ZipEntry e; (e = z.getNextEntry()) != null; ) {
                Path p = to.resolve(e.getName()).normalize();
                if (!p.startsWith(to)) throw new IOException("不正な名前: " + e.getName());
                if (e.isDirectory()) Files.createDirectories(p);
                else { Files.createDirectories(p.getParent()); Files.copy(z, p); }
            }
        }
    }

    static void delete(Path dir) {
        try (Stream<Path> s = Files.walk(dir)) {
            s.sorted(Comparator.reverseOrder()).forEach(p -> p.toFile().delete());
        } catch (IOException e) { /* 一時フォルダーなので、残っても害はない */ }
    }

    /** 固定の場所あての接続を、アプリのフォルダーの DB につなぎ替える。DB がなければ、空で作らずにエラーにする */
    static class Relocate implements Driver {
        public boolean acceptsURL(String u) { return u != null && u.startsWith(OLD_URL); }
        public Connection connect(String u, Properties p) throws SQLException {
            if (!acceptsURL(u)) return null;
            return DriverManager.getConnection("jdbc:h2:" + DB + u.substring(OLD_URL.length()) + ";IFEXISTS=TRUE", p);
        }
        public DriverPropertyInfo[] getPropertyInfo(String u, Properties p) { return new DriverPropertyInfo[0]; }
        public int getMajorVersion() { return 1; }
        public int getMinorVersion() { return 0; }
        public boolean jdbcCompliant() { return false; }
        public java.util.logging.Logger getParentLogger() throws SQLFeatureNotSupportedException { throw new SQLFeatureNotSupportedException(); }
    }
}
