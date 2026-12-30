package io.github.qizhiyi.bypasstiles;

import android.service.quicksettings.Tile;

/**
 * 磁贴 2：立即旁路（唯一允许与总开关双向联动的磁贴）
 *   - 总开关关闭且已插电满足条件时仍可点：顺带开启总开关并锁定当前电量旁路；
 *   - 再次点击（或拔电/跌破安全线）时连带关闭总开关。
 */
public final class InstantBypassTileService extends BaseTileService {

    @Override
    protected String tileAction() {
        return "bypass_toggle";
    }

    @Override
    protected void render(Tile tile, TileBridge.State st) {
        if (!st.powered) {
            tile.setState(Tile.STATE_UNAVAILABLE);
            setSubtitleSafe(tile, "未插电");
            return;
        }
        if (st.enabled && "bypass".equals(st.overrideMode)) {
            tile.setState(Tile.STATE_ACTIVE);
            int lockCap = st.overrideCap > 0 ? st.overrideCap : st.cap;
            setSubtitleSafe(tile, st.overrideAutoEn ? ("联动 · " + lockCap + "%") : ("锁定 " + lockCap + "%"));
            return;
        }
        if (st.cap <= st.lowBattSafety) {
            tile.setState(Tile.STATE_UNAVAILABLE);
            setSubtitleSafe(tile, "≤" + st.lowBattSafety + "%保护");
            return;
        }
        if ("compat".equals(st.mode) && st.cap < 80) {
            tile.setState(Tile.STATE_UNAVAILABLE);
            setSubtitleSafe(tile, "需 ≥80%");
            return;
        }
        tile.setState(Tile.STATE_INACTIVE);
        if (!st.enabled) {
            setSubtitleSafe(tile, "点击联动开启");
        } else if ("full".equals(st.overrideMode)) {
            setSubtitleSafe(tile, "将切换旁路");
        } else {
            setSubtitleSafe(tile, "自动规则");
        }
    }
}
