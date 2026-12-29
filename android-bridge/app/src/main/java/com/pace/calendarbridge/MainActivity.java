package com.pace.calendarbridge;

import android.Manifest;
import android.app.Activity;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.os.Bundle;
import android.text.InputType;
import android.view.View;
import android.widget.ArrayAdapter;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.Spinner;
import android.widget.TextView;

import java.lang.ref.WeakReference;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;

public final class MainActivity extends Activity {
    private static final ExecutorService WORKER = Executors.newSingleThreadExecutor();
    private static final AtomicBoolean RUNNING = new AtomicBoolean();
    private static WeakReference<MainActivity> current = new WeakReference<>(null);
    private CalendarGateway gateway;
    private Spinner calendarPicker;
    private EditText tokenInput;
    private TextView status;
    private Button permissionButton;
    private Button syncButton;
    private long receiverId = -1;
    private String installationId;

    @Override
    public void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        current = new WeakReference<>(this);
        gateway = new CalendarGateway(getContentResolver(), getPackageName());
        SharedPreferences preferences = getSharedPreferences("bridge", MODE_PRIVATE);
        installationId = preferences.getString("installation_id", null);
        if (installationId == null) {
            installationId = UUID.randomUUID().toString();
            if (!preferences.edit().putString("installation_id", installationId).commit()) {
                throw new IllegalStateException("无法保存安装标识");
            }
        }

        LinearLayout layout = new LinearLayout(this);
        layout.setOrientation(LinearLayout.VERTICAL);
        int padding = (int) (20 * getResources().getDisplayMetrics().density);
        layout.setPadding(padding, padding, padding, padding);
        TextView explanation = new TextView(this);
        explanation.setText("Pace 系统日历联调\n选择安卓来源日历并同步到 Windows，Windows 日程写入独立的“Pace Windows 接收”日历。\n重复日程、会议及取消日程会跳过。本轮保留已接收日程，删除传播待后续接入。");
        layout.addView(explanation);
        permissionButton = new Button(this);
        permissionButton.setText("授权并读取日历");
        permissionButton.setOnClickListener(view -> requestPermissions(
                new String[]{Manifest.permission.READ_CALENDAR, Manifest.permission.WRITE_CALENDAR}, 1));
        layout.addView(permissionButton);
        calendarPicker = new Spinner(this);
        layout.addView(calendarPicker);
        tokenInput = new EditText(this);
        tokenInput.setHint("输入本机服务的 Bearer token");
        tokenInput.setSingleLine(true);
        tokenInput.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
        tokenInput.setSaveEnabled(false);
        tokenInput.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        layout.addView(tokenInput);
        syncButton = new Button(this);
        syncButton.setText("同步一次");
        syncButton.setOnClickListener(view -> synchronize());
        layout.addView(syncButton);
        status = new TextView(this);
        status.setText("通过 USB 连接电脑，并执行 adb reverse tcp:8765 tcp:8765。");
        layout.addView(status);
        setContentView(layout);
        refreshCalendars();
    }

    private boolean hasPermissions() {
        return checkSelfPermission(Manifest.permission.READ_CALENDAR) == PackageManager.PERMISSION_GRANTED
                && checkSelfPermission(Manifest.permission.WRITE_CALENDAR) == PackageManager.PERMISSION_GRANTED;
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(requestCode, permissions, results);
        refreshCalendars();
    }

    private void refreshCalendars() {
        syncButton.setEnabled(false);
        if (!hasPermissions()) {
            permissionButton.setEnabled(true);
            status.setText("需要日历读写权限才能同步。");
            return;
        }
        try {
            receiverId = gateway.ensureLocalCalendar("pace_windows_received", "Pace Windows 接收");
            long sourceId = gateway.ensureLocalCalendar("pace_android_source", "Pace Android 来源");
            List<CalendarGateway.CalendarChoice> choices = gateway.sourceCalendars(receiverId);
            calendarPicker.setAdapter(new ArrayAdapter<>(this,
                    android.R.layout.simple_spinner_dropdown_item, choices));
            for (int index = 0; index < choices.size(); index++) {
                if (choices.get(index).id == sourceId) {
                    calendarPicker.setSelection(index);
                }
            }
            permissionButton.setEnabled(false);
            syncButton.setEnabled(!RUNNING.get() && !choices.isEmpty());
        } catch (Exception exception) {
            status.setText("无法准备系统日历，请检查权限与设备日历服务。");
        }
    }

    private void synchronize() {
        if (!hasPermissions()) {
            refreshCalendars();
            return;
        }
        Object selected = calendarPicker.getSelectedItem();
        if (!(selected instanceof CalendarGateway.CalendarChoice)) {
            status.setText("请选择来源日历。");
            return;
        }
        String token = tokenInput.getText().toString().trim();
        if (token.isEmpty() || token.contains("\r") || token.contains("\n")) {
            status.setText("请输入有效的服务 token。");
            return;
        }
        if (!RUNNING.compareAndSet(false, true)) {
            return;
        }
        long sourceCalendarId = ((CalendarGateway.CalendarChoice) selected).id;
        String sourceId = "android:" + installationId + ":" + sourceCalendarId;
        syncButton.setEnabled(false);
        calendarPicker.setEnabled(false);
        status.setText("正在同步…");
        WORKER.execute(() -> {
            String message;
            try {
                CalendarGateway.Snapshot snapshot = gateway.snapshot(sourceCalendarId, receiverId);
                SyncClient.Response response = new SyncClient().sync(token, sourceId, snapshot.events);
                int received = gateway.applyReceived(receiverId, response.events);
                message = "同步完成。发送 " + snapshot.events.size() + " 条，跳过 " + snapshot.skipped
                        + " 条，Windows 更新 " + response.outlookUpdated + " 条，安卓接收更新 " + received + " 条。";
            } catch (java.io.IOException exception) {
                message = "网络同步失败，请确认 USB 转发、服务和 token 后重试。";
                if (exception.getMessage() != null && exception.getMessage().startsWith("服务拒绝同步")) {
                    message = exception.getMessage();
                }
            } catch (org.json.JSONException | IllegalArgumentException exception) {
                message = "日程数据格式无效，本轮未完成。请检查来源日程或服务响应后重试。";
            } catch (Exception exception) {
                message = "日历读写失败。请确认权限后重试，同步标识会复用已有接收记录。";
            }
            RUNNING.set(false);
            MainActivity active = current.get();
            if (active != null) {
                String result = message;
                active.runOnUiThread(() -> {
                    active.status.setText(result);
                    active.calendarPicker.setEnabled(true);
                    active.syncButton.setEnabled(active.hasPermissions() && active.receiverId >= 0);
                });
            }
        });
    }
}
