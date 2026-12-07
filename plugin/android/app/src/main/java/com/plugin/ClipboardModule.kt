package com.plugin

import android.content.ClipboardManager
import android.content.Context
import com.facebook.react.bridge.Promise
import com.facebook.react.bridge.ReactApplicationContext
import com.facebook.react.bridge.ReactContextBaseJavaModule
import com.facebook.react.bridge.ReactMethod

/**
 * Reads the system clipboard so long values (API tokens, ids) can be pasted into the UI without
 * retyping them on the soft keyboard. Named AppClipboard because React Native core has no
 * Clipboard module and the name is free.
 *
 * Android 10+ only lets the app with input focus read the clipboard. The plugin runs inside the
 * Supernote host process, and while a dialog is open the host app has focus, so a token copied
 * from another app (e.g. the browser) is still readable here. The OS shows its own "pasted from
 * clipboard" toast on the read; that is expected.
 */
class ClipboardModule(reactContext: ReactApplicationContext) :
    ReactContextBaseJavaModule(reactContext) {

  override fun getName(): String = "AppClipboard"

  /**
   * Always resolves (never rejects): resolves with the clipboard text, or null if the clipboard
   * is empty, holds no text, or the read was denied (no input focus, older Android quirk, ...).
   * The JS side treats null as "nothing to paste".
   */
  @ReactMethod
  fun readText(promise: Promise) {
    try {
      val cm = reactApplicationContext.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
      val clip = cm?.primaryClip
      if (clip == null || clip.itemCount == 0) {
        promise.resolve(null)
        return
      }
      // getItemAt(0) may be a URI/intent reference into another app; coerceToText resolves it.
      val text = clip.getItemAt(0)?.coerceToText(reactApplicationContext)?.toString()
      promise.resolve(text?.takeIf { it.isNotEmpty() })
    } catch (e: Throwable) {
      // SecurityException on Android 10+ when the app lacks focus; treat the same as "empty".
      promise.resolve(null)
    }
  }
}