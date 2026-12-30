package io.github.qizhiyi.bypasstiles;

import android.service.quicksettings.Tile;

/** 磁贴 1：旁路模块总开关（最高总闸） */
public final class MasterTileService extends BaseTileService {

    @Override
    protected String tileAction() {
        return "master_toggle";
    }

    @Override
    protected void render(Tile tile, TileBridge.State st) {
        if (!st.enabled) {
            tile.setState(Tile.STATE_INACTIVE);
            setSubtitleSafe(tile, "已关闭");
            return;
        }
        tile.setState(Tile.STATE_ACTIVE);
        if (!st.powered) {
            setSubtitleSafe(tile, "未插电");
        } else if ("full".equals(st.overrideMode)) {
            setSubtitleSafe(tile, "临时充满");
        } else if ("bypass".equals(st.overrideMode)) {
            setSubtitleSafe(tile, st.overrideAutoEn ? "联动旁路" : "立即旁路");
        } else if (st.thermalPaused) {
            setSubtitleSafe(tile, "高温保护");
        } else if (!st.appBypassPkg.isEmpty()) {
            setSubtitleSafe(tile, "应用旁路");
        } else if (!st.effEnabled) {
            setSubtitleSafe(tile, "定时外");
        } else if (st.bypass) {
            setSubtitleSafe(tile, "旁路中");
        } else if ("Full".equalsIgnoreCase(st.chargeStatus)) {
            setSubtitleSafe(tile, "已充满");
        } else {
            setSubtitleSafe(tile, "充电中");
        }
    }
}
