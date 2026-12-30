package io.github.qizhiyi.bypasstiles;

import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.os.BatteryManager;
import android.os.Build;
import android.os.FileObserver;
import android.os.Handler;
import android.os.Looper;
import android.provider.Settings;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.util.HashMap;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.CopyOnWriteArraySet;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicLong;

/**
 * 伴生壳与 Root 守护进程的无权限私有沙盒通信层：
 *   - 仅读写本应用私有 files/ 目录，无需 Root 权限、无常驻后台服务。
 *   - 面板收起时零监听零耗电；展开时挂 FileObserver，点击后 50-150ms 同屏联动刷新全部可见磁贴。
 *   - 结合 Settings.Global.BOOT_COUNT 与点击回执校验，临时 Root 重启掉 Root 后立刻灰显防假状态。
 */
final class TileBridge {

    static final class State {
        boolean filePresent;
        boolean rootAlive;
        long bootCount;
        long ackSeq;
        String ackErr = "";
        boolean supported = true;
        boolean enabled;
        boolean effEnabled;
        String mode = "compat";
        boolean powered;
        int cap;
        String chargeStatus = "";
        boolean bypass;
        String overrideMode = "auto";
        int overrideCap;
        boolean overrideAutoEn;
        int lowBattSafety = 30;
        int enableThreshold = 80;
        boolean schedEnabled;
        String schedStart = "23:00";
        String schedEnd = "07:00";
        boolean schedActive;
        boolean tempProtect;
        int tempHigh = 42;
        int tempLow = 38;
        boolean thermalPaused;
        String appBypassPkg = "";
        boolean daemonAlive;
        long stateMtime;
    }

    private static final Handler MAIN = new Handler(Looper.getMainLooper());
    private static final ExecutorService EXEC = Executors.newSingleThreadExecutor();
    private static final Set<BaseTileService> ACTIVE_TILES = new CopyOnWriteArraySet<>();
    private static final AtomicLong SEQ = new AtomicLong(System.currentTimeMillis());
    private static final Object ACK_LOCK = new Object();

    private static FileObserver sObserver;
    private static volatile long sUnresponsiveSince = 0L;

    private TileBridge() {}

    static void register(BaseTileService tile) {
        ACTIVE_TILES.add(tile);
        ensureObserver(tile.getApplicationContext());
    }

    static void unregister(BaseTileService tile) {
        ACTIVE_TILES.remove(tile);
        if (ACTIVE_TILES.isEmpty()) {
            stopObserver();
        }
    }

    private static synchronized void ensureObserver(final Context appCtx) {
        if (sObserver != null) return;
        File filesDir = appCtx.getFilesDir();
        if (filesDir == null) return;
        if (!filesDir.exists()) filesDir.mkdirs();
        final int mask = FileObserver.MOVED_TO | FileObserver.CLOSE_WRITE;
        if (Build.VERSION.SDK_INT >= 29) {
            sObserver = new FileObserver(filesDir, mask) {
                @Override
                public void onEvent(int event, String path) {
                    handleFileEvent(appCtx, path);
                }
            };
        } else {
            @SuppressWarnings("deprecation")
            FileObserver legacy = new FileObserver(filesDir.getAbsolutePath(), mask) {
                @Override
                public void onEvent(int event, String path) {
                    handleFileEvent(appCtx, path);
                }
            };
            sObserver = legacy;
        }
        try {
            sObserver.startWatching();
        } catch (Throwable ignored) {
            sObserver = null;
        }
    }

    private static synchronized void stopObserver() {
        if (sObserver != null) {
            try {
                sObserver.stopWatching();
            } catch (Throwable ignored) {}
            sObserver = null;
        }
    }

    private static void handleFileEvent(Context appCtx, String path) {
        if (!"state.kv".equals(path)) return;
        sUnresponsiveSince = 0L;
        synchronized (ACK_LOCK) {
            ACK_LOCK.notifyAll();
        }
        refreshAllVisible(appCtx);
    }

    static void refreshAllVisible(final Context ctx) {
        if (ACTIVE_TILES.isEmpty()) return;
        final State st = readState(ctx);
        MAIN.post(new Runnable() {
            @Override
            public void run() {
                for (BaseTileService t : ACTIVE_TILES) {
                    try {
                        t.applyState(st);
                    } catch (Throwable ignored) {}
                }
            }
        });
    }

    static State readState(Context ctx) {
        State st = new State();
        int curBoot = -1;
        try {
            curBoot = Settings.Global.getInt(ctx.getContentResolver(), Settings.Global.BOOT_COUNT, -1);
        } catch (Throwable ignored) {}

        File stateFile = new File(ctx.getFilesDir(), "state.kv");
        Map<String, String> kv = new HashMap<>();
        if (stateFile.isFile() && stateFile.canRead()) {
            st.filePresent = true;
            // 原地零 fork 写回约 420B；若极偶然撞上 5us 截断窗口则重试读完整 END=1 哨兵
            for (int attempt = 0; attempt < 4; attempt++) {
                kv.clear();
                st.stateMtime = stateFile.lastModified();
                try (BufferedReader br = new BufferedReader(
                        new InputStreamReader(new FileInputStream(stateFile), StandardCharsets.UTF_8))) {
                    String line;
                    while ((line = br.readLine()) != null) {
                        int idx = line.indexOf('=');
                        if (idx > 0) {
                            kv.put(line.substring(0, idx).trim(), line.substring(idx + 1).trim());
                        }
                    }
                } catch (Throwable ignored) {}
                if ("1".equals(kv.get("END")) || (!kv.isEmpty() && attempt >= 1)) {
                    break;
                }
                try {
                    Thread.sleep(3L);
                } catch (InterruptedException ignored) {
                    break;
                }
            }
        }

        st.bootCount = parseLong(kv.get("BOOT_COUNT"), -2L);
        st.ackSeq = parseLong(kv.get("ACK_SEQ"), 0L);
        st.ackErr = nonNull(kv.get("ACK_ERR"));
        st.supported = !"0".equals(kv.get("SUPPORTED"));
        st.enabled = "1".equals(kv.get("ENABLED"));
        st.effEnabled = "1".equals(kv.get("EFF_ENABLED"));
        st.mode = "precise".equals(kv.get("MODE")) ? "precise" : "compat";
        st.powered = "1".equals(kv.get("POWERED"));
        st.cap = parseInt(kv.get("CAP"), 0);
        st.chargeStatus = nonNull(kv.get("CHARGE_STATUS"));
        st.bypass = "1".equals(kv.get("BYPASS"));
        st.overrideMode = nonEmpty(kv.get("OVERRIDE"), "auto");
        st.overrideCap = parseInt(kv.get("OVERRIDE_CAP"), 0);
        st.overrideAutoEn = "1".equals(kv.get("OVERRIDE_AUTO_EN"));
        st.lowBattSafety = clamp(parseInt(kv.get("LOW_BATT_SAFETY"), 30), 10, 75);
        st.enableThreshold = clamp(parseInt(kv.get("ENABLE_THRESHOLD"), 80), 1, 100);
        st.schedEnabled = "1".equals(kv.get("SCHEDULE_ENABLED"));
        st.schedStart = nonEmpty(kv.get("SCHEDULE_START"), "23:00");
        st.schedEnd = nonEmpty(kv.get("SCHEDULE_END"), "07:00");
        st.schedActive = "1".equals(kv.get("SCHEDULE_ACTIVE"));
        st.tempProtect = "1".equals(kv.get("TEMP_PROTECT"));
        st.tempHigh = clamp(parseInt(kv.get("TEMP_HIGH"), 42), 35, 55);
        st.tempLow = clamp(parseInt(kv.get("TEMP_LOW"), 38), 30, 53);
        st.thermalPaused = "1".equals(kv.get("THERMAL_PAUSED"));
        st.appBypassPkg = nonNull(kv.get("APP_BYPASS_PKG"));
        st.daemonAlive = "1".equals(kv.get("DAEMON_ALIVE"));

        // 实时覆盖电池插拔与电量（零权限粘性广播）：即使总开关关闭、守护未运行时，插电也能秒级响应
        try {
            Intent bat = ctx.registerReceiver(null, new IntentFilter(Intent.ACTION_BATTERY_CHANGED));
            if (bat != null) {
                int plug = bat.getIntExtra(BatteryManager.EXTRA_PLUGGED, -1);
                if (plug >= 0) {
                    st.powered = plug != 0;
                }
                int level = bat.getIntExtra(BatteryManager.EXTRA_LEVEL, -1);
                int scale = bat.getIntExtra(BatteryManager.EXTRA_SCALE, 100);
                if (level >= 0 && scale > 0) {
                    st.cap = clamp((level * 100) / scale, 0, 100);
                }
                int bstat = bat.getIntExtra(BatteryManager.EXTRA_STATUS, -1);
                if (bstat == BatteryManager.BATTERY_STATUS_FULL) {
                    st.chargeStatus = "Full";
                } else if (bstat == BatteryManager.BATTERY_STATUS_CHARGING) {
                    st.chargeStatus = "Charging";
                } else if (bstat == BatteryManager.BATTERY_STATUS_DISCHARGING) {
                    st.chargeStatus = "Discharging";
                }
            }
        } catch (Throwable ignored) {}

        boolean bootMatch = st.filePresent && curBoot >= 0 && st.bootCount == curBoot;
        if (sUnresponsiveSince > 0L && st.stateMtime >= sUnresponsiveSince) {
            sUnresponsiveSince = 0L;
        }
        st.rootAlive = bootMatch && (sUnresponsiveSince == 0L);
        return st;
    }

    static void sendAction(final Context ctx, final String action) {
        final Context appCtx = ctx.getApplicationContext();
        EXEC.execute(new Runnable() {
            @Override
            public void run() {
                ensureObserver(appCtx);
                long seq = SEQ.incrementAndGet();
                try {
                    File cmdDir = new File(appCtx.getFilesDir(), "cmd");
                    if (!cmdDir.exists()) cmdDir.mkdirs();
                    File tmp = new File(cmdDir, "req.tmp");
                    File dst = new File(cmdDir, "req");
                    String payload = "seq=" + seq + "\nact=" + action + "\n";
                    try (FileOutputStream fos = new FileOutputStream(tmp)) {
                        fos.write(payload.getBytes(StandardCharsets.UTF_8));
                    }
                    if (!tmp.renameTo(dst)) {
                        try (FileOutputStream fos = new FileOutputStream(dst)) {
                            fos.write(payload.getBytes(StandardCharsets.UTF_8));
                        }
                        tmp.delete();
                    }
                } catch (Throwable ignored) {
                    refreshAllVisible(appCtx);
                    return;
                }

                // 等待常驻零 fork 哨兵写回 state.kv（常规 10-30ms，FileObserver 瞬时唤醒，单调 >= 判定防并发覆盖）
                long deadline = System.currentTimeMillis() + 2500L;
                boolean acked = false;
                while (System.currentTimeMillis() < deadline) {
                    State st = readState(appCtx);
                    if (st.ackSeq >= seq) {
                        acked = true;
                        break;
                    }
                    long rem = deadline - System.currentTimeMillis();
                    if (rem <= 0L) break;
                    synchronized (ACK_LOCK) {
                        try {
                            ACK_LOCK.wait(Math.min(15L, rem));
                        } catch (InterruptedException ignored) {
                            break;
                        }
                    }
                }

                if (acked) {
                    sUnresponsiveSince = 0L;
                } else {
                    sUnresponsiveSince = System.currentTimeMillis();
                }
                refreshAllVisible(appCtx);
            }
        });
    }

    private static int parseInt(String s, int def) {
        if (s == null || s.isEmpty()) return def;
        try {
            return Integer.parseInt(s);
        } catch (NumberFormatException e) {
            return def;
        }
    }

    private static long parseLong(String s, long def) {
        if (s == null || s.isEmpty()) return def;
        try {
            return Long.parseLong(s);
        } catch (NumberFormatException e) {
            return def;
        }
    }

    private static int clamp(int v, int min, int max) {
        return v < min ? min : (v > max ? max : v);
    }

    private static String nonNull(String s) {
        return s == null ? "" : s;
    }

    private static String nonEmpty(String s, String def) {
        return (s == null || s.isEmpty()) ? def : s;
    }
}
