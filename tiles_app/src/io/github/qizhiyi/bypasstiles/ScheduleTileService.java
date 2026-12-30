package io.github.qizhiyi.bypasstiles;

import android.service.quicksettings.Tile;

/** 磁贴 4：定时旁路（不联动总开关，总开关开启时无论是否插电均可切换） */
public final class ScheduleTileService extends BaseTileService {

    @Override
    protected String tileAction() {
        return "sched_toggle";
    }

    @Override
    protected void render(Tile tile, TileBridge.State st) {
        if (!st.enabled) {
            tile.setState(Tile.STATE_UNAVAILABLE);
            setSubtitleSafe(tile, "总开关已关");
            return;
        }
        if (st.schedEnabled) {
            tile.setState(Tile.STATE_ACTIVE);
            setSubtitleSafe(tile, st.schedStart + "-" + st.schedEnd);
        } else {
            tile.setState(Tile.STATE_INACTIVE);
            setSubtitleSafe(tile, "已关闭");
        }
    }
}
