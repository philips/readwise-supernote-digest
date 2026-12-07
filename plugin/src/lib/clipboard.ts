import {NativeModules} from 'react-native';

/**
 * Reads the system clipboard via the AppClipboard native module (see
 * android/app/src/main/java/com/plugin/ClipboardModule.kt).
 *
 * Resolves with the clipboard text, or null when there is nothing to paste: empty clipboard,
 * non-text content, missing native module (e.g. a JS bundle deployed without the matching native
 * build), or Android denying the read because the app lacks input focus. Never rejects.
 */
export function getClipboardText(): Promise<string | null> {
  const {AppClipboard} = NativeModules;
  if (!AppClipboard || typeof AppClipboard.readText !== 'function') {
    return Promise.resolve(null);
  }
  return AppClipboard.readText().catch(() => null as string | null);
}
