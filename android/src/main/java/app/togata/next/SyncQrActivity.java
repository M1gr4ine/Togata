package app.togata.next;

import android.Manifest;
import android.app.Activity;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.os.Bundle;
import android.view.MenuItem;
import android.view.WindowManager;
import com.google.zxing.BarcodeFormat;
import com.journeyapps.barcodescanner.CameraPreview;
import com.journeyapps.barcodescanner.DecoratedBarcodeView;
import com.journeyapps.barcodescanner.DefaultDecoderFactory;
import java.util.Collections;

/**
 * 标题：同步二维码扫码页
 * 功能：在前台使用相机识别二维码，向应用入口返回扫码结果。
 * 作者：Togata contributors
 * 创建日期：2026-12-28 14:04:06
 */
public final class SyncQrActivity extends Activity {
    static final int CAMERA_DENIED = RESULT_FIRST_USER;
    static final int CAMERA_UNAVAILABLE = RESULT_FIRST_USER + 1;
    static final int MANUAL_INPUT = RESULT_FIRST_USER + 2;
    static final String SCAN_TEXT = "app.togata.scanText";
    private static final int CAMERA_PERMISSION = 1;
    private static final String PERMISSION_REQUESTED = "permissionRequested";

    private DecoratedBarcodeView scanner;
    private boolean permissionRequested;
    private boolean resumed;
    private boolean previewing;

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        permissionRequested = state != null && state.getBoolean(PERMISSION_REQUESTED);
        // The live preview may contain a sync credential.
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON | WindowManager.LayoutParams.FLAG_SECURE);
        getActionBar().setDisplayHomeAsUpEnabled(true);

        setContentView(R.layout.sync_qr);
        findViewById(R.id.sync_qr_manual).setOnClickListener(view -> finishScan(MANUAL_INPUT, null));
        scanner = findViewById(R.id.sync_qr_camera);
        scanner.setStatusText(getString(R.string.sync_qr_prompt));
        scanner.setDecoderFactory(new DefaultDecoderFactory(Collections.singletonList(BarcodeFormat.QR_CODE)));
        scanner.getBarcodeView().addStateListener(new CameraPreview.StateListener() {
            @Override public void previewSized() {}
            @Override public void previewStarted() {}
            @Override public void previewStopped() {}
            @Override public void cameraClosed() {}

            @Override public void cameraError(Exception failure) {
                finishScan(failure instanceof SecurityException ? CAMERA_DENIED : CAMERA_UNAVAILABLE, null);
            }
        });
    }

    @Override protected void onResume() {
        super.onResume();
        resumed = true;
        if (isFinishing()) return;
        if (checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            startPreview();
        } else if (!permissionRequested) {
            permissionRequested = true;
            requestPermissions(new String[]{Manifest.permission.CAMERA}, CAMERA_PERMISSION);
        }
    }

    @Override protected void onPause() {
        resumed = false;
        if (previewing) {
            previewing = false;
            scanner.getBarcodeView().stopDecoding();
            scanner.pause();
        }
        super.onPause();
    }

    @Override protected void onSaveInstanceState(Bundle state) {
        super.onSaveInstanceState(state);
        state.putBoolean(PERMISSION_REQUESTED, permissionRequested);
    }

    @Override public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grants) {
        super.onRequestPermissionsResult(requestCode, permissions, grants);
        if (requestCode != CAMERA_PERMISSION) return;
        permissionRequested = false;
        if (grants.length == 0) {
            finishScan(RESULT_CANCELED, null);
        } else if (grants[0] != PackageManager.PERMISSION_GRANTED) {
            finishScan(CAMERA_DENIED, null);
        } else if (resumed && !isFinishing()) {
            startPreview();
        }
    }

    @Override public boolean onOptionsItemSelected(MenuItem item) {
        if (item.getItemId() != android.R.id.home) return super.onOptionsItemSelected(item);
        finish();
        return true;
    }

    private void startPreview() {
        if (previewing) return;
        previewing = true;
        scanner.decodeSingle(barcode ->
            finishScan(RESULT_OK, new Intent().putExtra(SCAN_TEXT, barcode.getText())));
        scanner.resume();
    }

    private void finishScan(int status, Intent data) {
        if (isFinishing()) return;
        setResult(status, data);
        finish();
    }
}
