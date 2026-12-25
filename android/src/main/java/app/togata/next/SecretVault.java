package app.togata.next;

import android.content.Context;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.MethodChannel;
import java.nio.ByteBuffer;
import java.security.KeyStore;
import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;

/** Encrypts translation settings with a key bound to this Android installation. */
public final class SecretVault {
    private static final String ALIAS = "app.togata.next.translation.v1";
    private static final int LIMIT = 1024 * 1024;
    private SecretVault() {}

    public static void register(BinaryMessenger messenger, Context context) {
        new MethodChannel(messenger, "app.togata.next/secrets").setMethodCallHandler((call, result) -> {
            if (!call.method.equals("encrypt") && !call.method.equals("decrypt")) {
                result.notImplemented();
                return;
            }
            if (!(call.arguments instanceof byte[])) {
                result.error("vault", "无效的翻译配置。", null);
                return;
            }
            byte[] input = (byte[]) call.arguments;
            if (input.length == 0 || input.length > LIMIT) {
                result.error("vault", "翻译配置为空或过大。", null);
                return;
            }
            try {
                KeyStore store = KeyStore.getInstance("AndroidKeyStore");
                store.load(null);
                boolean encrypt = call.method.equals("encrypt");
                if (!store.containsAlias(ALIAS)) {
                    if (!encrypt) throw new IllegalStateException("Missing key");
                    KeyGenerator generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore");
                    generator.init(new KeyGenParameterSpec.Builder(ALIAS,
                            KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                            .build());
                    generator.generateKey();
                }
                SecretKey key = (SecretKey) store.getKey(ALIAS, null);
                Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
                if (encrypt) {
                    cipher.init(Cipher.ENCRYPT_MODE, key);
                    byte[] iv = cipher.getIV();
                    byte[] encrypted = cipher.doFinal(input);
                    ByteBuffer output = ByteBuffer.allocate(1 + iv.length + encrypted.length);
                    output.put((byte) 1).put(iv).put(encrypted);
                    result.success(output.array());
                } else {
                    if (input.length < 30 || input[0] != 1) throw new IllegalArgumentException("Invalid data");
                    byte[] iv = new byte[12];
                    System.arraycopy(input, 1, iv, 0, iv.length);
                    cipher.init(Cipher.DECRYPT_MODE, key, new GCMParameterSpec(128, iv));
                    result.success(cipher.doFinal(input, 13, input.length - 13));
                }
            } catch (Exception ex) {
                result.error("vault", "无法安全读取或保存翻译配置，请重新设置。", null);
            }
        });
    }
}
