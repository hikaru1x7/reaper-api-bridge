"""REAPER native Python bridge entry point (Windows x64, ASCII-only).

Runs inside REAPER's embedded Python interpreter on demand; nothing stays loaded
after the deferred slot cleanup finishes. Implementation modules live under the
sibling `native_bridge/` package:
  - reaper_api.py : Win32 prototypes, plugin_getapi lookup, ExtState helpers
  - popup.py      : headless popup menu interception (TrackPopupMenu IAT hook)
  - ccall.py      : typed C++ SDK function dispatcher
  - osc.py        : single-transaction local OSC handler
  - audio.py      : raw config reader, source peaks, preview playback, audio hook
  - internal.py   : self-cleaning probes for extension-author SDK functions
"""
import importlib
import os
import sys
import time

_BASE_DIR = sys.path[0] if sys.path else os.path.dirname(os.path.abspath(__file__))
if _BASE_DIR and _BASE_DIR not in sys.path:
    sys.path.insert(0, _BASE_DIR)

for _mod_name in (
    'native_bridge.reaper_api',
    'native_bridge.popup',
    'native_bridge.ccall',
    'native_bridge.osc',
    'native_bridge.audio',
    'native_bridge.internal',
):
    _mod = sys.modules.get(_mod_name)
    if _mod is not None:
        _path = getattr(_mod, '__file__', None)
        if _path and os.path.exists(_path):
            _mtime = os.path.getmtime(_path)
            if getattr(_mod, '_loaded_mtime', None) != _mtime:
                importlib.reload(_mod)
                _mod._loaded_mtime = _mtime

from native_bridge.audio import audio_request, cfg_get, peaks_request, preview_request
from native_bridge.ccall import ccall_request
from native_bridge.internal import internal_request
from native_bridge.osc import osc_request
from native_bridge.popup import Popup
from native_bridge.reaper_api import DeleteExtState, NS, ext, set_ext
for _mod_name in (
    'native_bridge.reaper_api',
    'native_bridge.popup',
    'native_bridge.ccall',
    'native_bridge.osc',
    'native_bridge.audio',
    'native_bridge.internal',
):
    _mod = sys.modules.get(_mod_name)
    if _mod is not None and getattr(_mod, '_loaded_mtime', None) is None and getattr(_mod, '__file__', None):
        _mod._loaded_mtime = os.path.getmtime(_mod.__file__)

SYNC_HANDLERS = {
    'inspect': lambda payload: 'ready',
    'ccall': ccall_request,
    'osc': osc_request,
    'cfg_get': cfg_get,
    'peaks': peaks_request,
    'preview': preview_request,
    'audio': audio_request,
    'internal': internal_request,
}


def main():
    request = ext('request')
    if request:
        nonce, kind, payload = request.split('\n', 2)
        DeleteExtState(NS, b'request', False)
        try:
            handler = SYNC_HANDLERS[kind]
            reply = 'ok\n' + handler(payload)
        except Exception as error:
            reply = 'error\n' + repr(error)[:1500]
        set_ext('reply', nonce + '\n' + reply)
        return

    alive = ext('popup_alive')
    if ext('popup_request') and not (alive and time.time() - int(alive) <= 1):
        Popup().run()


# REAPER marks a project dirty after a non-deferred ReaScript exits. Ending with
# one deferred line avoids spurious dirty marks. Entry slots (a/b/p) stay marked
# busy until that deferred cleanup runs; slot c is the non-deferred fallback.
SLOT = globals().get('SLOT', 'a')
if SLOT != 'c':
    set_ext('busy_' + SLOT, '1')
try:
    main()
except Exception as error:
    set_ext('error', repr(error)[:1500])
finally:
    if SLOT != 'c':
        try:
            RPR_defer("DeleteExtState(NS, b'busy_%s', False)" % SLOT)
        except Exception:
            DeleteExtState(NS, ('busy_' + SLOT).encode(), False)
