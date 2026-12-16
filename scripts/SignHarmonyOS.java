import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import com.ohos.entity.Mode;
import com.ohos.entity.SignAppParameters;
import com.ohos.entity.SignCode;
import com.ohos.entity.VerifyAppParameters;
import com.ohos.entity.VerifyProfileParameters;
import com.ohos.hapsigntool.HapSignTool;
import com.ohos.hapsigntool.error.ERROR;
import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.io.PrintStream;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Instant;
import java.util.Arrays;
import java.util.zip.ZipFile;

// Run with the DevEco SDK jar. Its CLI requires a TTY for hidden input, so use the
// Java API to also support passwords piped directly from a credential manager.
class SignHarmonyOS {
    public static void main(String[] args) throws Exception {
        Path key = Path.of(args[0]), stage = Path.of(args[1]);
        var console = System.console();
        // SDK logs include the signer's identity and local paths.
        System.setOut(new PrintStream(stage.resolve("sdk.log").toFile()));
        var profile = checkProfile(key, stage);
        String bundle = profile.getAsJsonObject("bundle-info").get("bundle-name").getAsString();
        var hap = manifest(args[2], "module.json").getAsJsonObject("app");
        var pack = manifest(args[3], "pack.info").getAsJsonObject("summary");
        if (hap.get("debug").getAsBoolean() || !bundle.equals(hap.get("bundleName").getAsString())
                || !bundle.equals(pack.getAsJsonObject("app").get("bundleName").getAsString())) {
            throw new IllegalArgumentException("请检查发布构建模式和 Profile 包名。");
        }
        String api = pack.getAsJsonArray("modules").get(0).getAsJsonObject()
                .getAsJsonObject("apiVersion").get("compatible").getAsString();
        char[] password = console == null ? readPassword() : console.readPassword("签名密钥库密码：");
        if (password == null || password.length == 0) throw new IllegalArgumentException("缺少签名密码。");
        try {
            sign(key, password, api, args[2], stage.resolve("Memolight-signed.hap"));
            sign(key, password, api, args[3], stage.resolve("Memolight-signed.app"));
        } finally {
            Arrays.fill(password, '\0');
        }
    }

    private static char[] readPassword() throws Exception {
        String line = new BufferedReader(new InputStreamReader(System.in)).readLine();
        return line == null ? null : line.toCharArray();
    }

    private static JsonObject manifest(String file, String name) throws Exception {
        try (var zip = new ZipFile(file); var in = zip.getInputStream(zip.getEntry(name))) {
            return JsonParser.parseReader(new InputStreamReader(in)).getAsJsonObject();
        }
    }

    private static JsonObject checkProfile(Path key, Path stage) throws Exception {
        var check = new VerifyProfileParameters();
        check.setInFile(key + ".p7b");
        Path result = stage.resolve("profile.json");
        check.setOutFile(result.toString());
        if (HapSignTool.verifyProfile(check).getErrCode() != ERROR.SUCCESS_CODE) {
            throw new IllegalArgumentException("Profile 验签失败。");
        }
        var report = JsonParser.parseString(Files.readString(result)).getAsJsonObject();
        var profile = report.getAsJsonObject("content");
        var validity = profile.getAsJsonObject("validity");
        long now = Instant.now().getEpochSecond();
        if (!report.get("verifiedPassed").getAsBoolean() || !profile.get("type").getAsString().equals("release")
                || !profile.get("app-distribution-type").getAsString().equals("app_gallery")
                || now < validity.get("not-before").getAsLong() || now >= validity.get("not-after").getAsLong()) {
            throw new IllegalArgumentException("请使用有效的应用市场发布 Profile。");
        }
        return profile;
    }

    private static void sign(Path key, char[] password, String api, String input, Path output) throws Exception {
        var sign = new SignAppParameters();
        sign.setMode(Mode.LOCAL_SIGN);
        sign.setKeyStoreFile(key + ".p12");
        sign.setKeyAlias(key.getFileName().toString());
        sign.setKeystorePwd(password.clone());
        sign.setKeyPwd(password.clone());
        sign.setAppCertFile(key + ".cer");
        sign.setProfileFile(key + ".p7b");
        sign.setSignAlg("SHA256withECDSA");
        sign.setSignCode(SignCode.OPEN);
        sign.setCompatibleVersion(api);
        sign.setInFile(input);
        sign.setOutFile(output.toString());
        var result = HapSignTool.signApp(sign);
        if (result.getErrCode() != ERROR.SUCCESS_CODE) {
            throw new IllegalStateException("签名失败 " + result.getErrCode());
        }
        var verify = new VerifyAppParameters();
        verify.setInFile(output.toString());
        verify.setOutCertChain(output + ".cer");
        verify.setOutProfile(output + ".p7b");
        if (HapSignTool.verifyApp(verify).getErrCode() != ERROR.SUCCESS_CODE
                || Files.mismatch(Path.of(key + ".p7b"), Path.of(output + ".p7b")) != -1) {
            throw new IllegalStateException(output.getFileName() + " 验签或 Profile 校验失败。");
        }
    }
}
