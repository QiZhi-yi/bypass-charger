package io.github.qizhiyi.bypasstiles;

import android.os.Build;
import android.service.quicksettings.Tile;
import android.service.quicksettings.TileService;

abstract class BaseTileService extends TileService {

    protected abstract String tileAction();

    protected abstract void render(Tile tile, TileBridge.State st);

    @Override
    public void onStartListening() {
        super.onStartListening();
        TileBridge.register(this);
        applyState(TileBridge.readState(this));
    }

    @Override
    public void onStopListening() {
        TileBridge.unregister(this);
        super.onStopListening();
    }

    @Override
    public void onClick() {
        super.onClick();
        TileBridge.State st = TileBridge.readState(this);
        if (!st.rootAlive) {
            // 可能是临时 Root 刚刚重新激活，先发一次轻量探测刷新
            TileBridge.sendAction(this, "refresh");
            return;
        }
        Tile tile = getQsTile();
        if (tile != null && tile.getState() == Tile.STATE_UNAVAILABLE) {
            applyState(st);
            return;
        }
        TileBridge.sendAction(this, tileAction());
    }

    final void applyState(TileBridge.State st) {
        Tile tile = getQsTile();
        if (tile == null) return;
        if (!st.rootAlive) {
            tile.setState(Tile.STATE_UNAVAILABLE);
            setSubtitleSafe(tile, st.filePresent ? "需激活Root" : "服务未就绪");
            tile.updateTile();
            return;
        }
        if (!st.supported) {
            tile.setState(Tile.STATE_UNAVAILABLE);
            setSubtitleSafe(tile, "机型不支持");
            tile.updateTile();
            return;
        }
        render(tile, st);
        tile.updateTile();
    }

    protected static void setSubtitleSafe(Tile tile, CharSequence subtitle) {
        if (Build.VERSION.SDK_INT >= 29) {
            tile.setSubtitle(subtitle);
        }
    }
}
