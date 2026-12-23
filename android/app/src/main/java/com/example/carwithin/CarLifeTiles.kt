package com.example.carwithin

import android.app.PendingIntent
import android.content.Intent
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService

// Separate actions stay unambiguous even when System UI has cached a tile.
internal class StartCarLifeTile : CarLifeTile(CarLifeShortcut.START)
internal class StopCarLifeTile : CarLifeTile(CarLifeShortcut.STOP)

internal abstract class CarLifeTile(private val command: CarLifeShortcut) : TileService() {
    override fun onStartListening() {
        super.onStartListening()
        qsTile?.apply {
            state = Tile.STATE_INACTIVE
            contentDescription = NiuLoc.tr(label)
            updateTile()
        }
    }

    override fun onClick() {
        super.onClick()
        if (isLocked) unlockAndRun { launchShortcut() } else launchShortcut()
    }

    @Suppress("DEPRECATION")
    private fun launchShortcut() {
        // Use the private shortcut activity, not the preview-only desktop widget path.
        val intent = Intent(this, CarLifeShortcutActivity::class.java)
            .setAction(command.id)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_MULTIPLE_TASK)
        if (Build.VERSION.SDK_INT >= 34) {
            startActivityAndCollapse(PendingIntent.getActivity(this, 0, intent, PendingIntent.FLAG_IMMUTABLE))
        } else {
            startActivityAndCollapse(intent)
        }
    }
}
