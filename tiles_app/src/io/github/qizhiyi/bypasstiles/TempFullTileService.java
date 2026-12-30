package io.github.qizhiyi.bypasstiles;

import android.service.quicksettings.Tile;

/** 磁贴 3：临时充满（不联动总开关，与立即旁路互斥） */
public final class TempFullTileService extends BaseTileService {

    @Override
    protected String tileAction() {
        return "full_toggle";
    }

    @Override
    protected void render(Tile tile, TileBridge.State st) {
        if (!st.enabled) {
            tile.setState(Tile.STATE_UNAVAILABLE);
            setSubtitleSafe(tile, "总开关已关");
            return;
        }
        if (!st.powered) {
            tile.setState(Tile.STATE_UNAVAILABLE);
            setSubtitleSafe(tile, "未插电");
            return;
        }
        if ("full".equals(st.overrideMode)) {
            tile.setState(Tile.STATE_ACTIVE);
            setSubtitleSafe(tile, "拔电恢复");
        } else {
            tile.setState(Tile.STATE_INACTIVE);
            setSubtitleSafe(tile, "自动规则");
        }
    }
}
