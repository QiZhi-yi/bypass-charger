package io.github.qizhiyi.bypasstiles;

import android.service.quicksettings.Tile;

/** 磁贴 5：高温旁路保护（不联动总开关，总开关开启时无论是否插电均可切换） */
public final class ThermalTileService extends BaseTileService {

    @Override
    protected String tileAction() {
        return "temp_toggle";
    }

    @Override
    protected void render(Tile tile, TileBridge.State st) {
        if (!st.enabled) {
            tile.setState(Tile.STATE_UNAVAILABLE);
            setSubtitleSafe(tile, "总开关已关");
            return;
        }
        if (st.tempProtect) {
            tile.setState(Tile.STATE_ACTIVE);
            setSubtitleSafe(tile, st.thermalPaused ? "降温旁路中" : ("≥" + st.tempHigh + "°C暂停"));
        } else {
            tile.setState(Tile.STATE_INACTIVE);
            setSubtitleSafe(tile, "已关闭");
        }
    }
}
