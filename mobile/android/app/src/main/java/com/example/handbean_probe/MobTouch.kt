package com.example.handbean_probe

import android.os.SystemClock
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import org.json.JSONObject

private object MobTouchKey
private data class TouchConfig(val handle: Int, val throttleMs: Int, val delta: Double)
private class TouchPointer(val token: Int, var x: Double, var y: Double)

@Composable
internal fun Modifier.mobTouch(props: Map<String, Any?>): Modifier {
    val handle = intProp(props, "on_touch") ?: return this
    val moves = props["touch_moves"] as? JSONObject
    val config by rememberUpdatedState(
        TouchConfig(handle, moves?.optInt("throttle_ms", 16) ?: -1, moves?.optDouble("delta", 1.0) ?: 0.0)
    )

    // Observe the initial pass without consuming, so taps and ancestor scrolling
    // still work. Compose keeps each pointer on the path hit on down.
    return pointerInput(MobTouchKey) {
        val pointers = mutableMapOf<Long, TouchPointer>()
        try {
            awaitPointerEventScope {
                while (true) {
                    val event = awaitPointerEvent(PointerEventPass.Initial)
                    val w = size.width.toDp().value.toDouble()
                    val h = size.height.toDp().value.toDouble()
                    for (change in event.changes) {
                        val id = change.id.value
                        val x = change.position.x.toDp().value.toDouble()
                        val y = change.position.y.toDp().value.toDouble()
                        val ts = change.uptimeMillis
                        if (change.pressed && !change.previousPressed) {
                            val cfg = config
                            val token = MobBridge.nativeTouchDown(cfg.handle, id, x, y, w, h, ts, cfg.throttleMs, cfg.delta)
                            if (token >= 0) pointers[id] = TouchPointer(token, x, y)
                        } else if (change.pressed && change.position != change.previousPosition) {
                            val pointer = pointers[id] ?: continue
                            pointer.x = x
                            pointer.y = y
                            MobBridge.nativeTouchMove(pointer.token, x, y, w, h, ts)
                        } else if (!change.pressed && change.previousPressed) {
                            val pointer = pointers.remove(id) ?: continue
                            // Compose sends an already consumed lift on cancellation.
                            MobBridge.nativeTouchEnd(pointer.token, change.isConsumed, x, y, w, h, ts)
                        }
                    }
                }
            }
        } finally {
            val w = size.width.toDp().value.toDouble()
            val h = size.height.toDp().value.toDouble()
            val ts = SystemClock.uptimeMillis()
            for (pointer in pointers.values) {
                MobBridge.nativeTouchEnd(pointer.token, true, pointer.x, pointer.y, w, h, ts)
            }
        }
    }
}
